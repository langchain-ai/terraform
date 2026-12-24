"""The three setup steps that used to be friction: the operating system's trust store,
finding the kubeconfig the install modules wrote, and adding the API key from the dashboard."""

import io
import re
import time

import pytest
from rich.console import Console

from smithtop import demo
from smithtop.cli import enter_key
from smithtop.cloud.kubeconfig import stray
from smithtop.config import Config
from smithtop.connections import Store
from smithtop.dashboard import Runtime, _tab_bar, key_missing, parse_keys, render_screen
from smithtop.glance import verdict
from smithtop.langsmith import build_langsmith_panels
from smithtop.panel import PanelResult, run_panels

from .conftest import FakeResponse, FakeSession, write_kubeconfig
from .test_connections import conn_env, kube, run

GOOD = "lsv2_pt_good_key_never_printed_9876"
BAD = "lsv2_pt_bad_key_never_printed_5555"


@pytest.fixture(autouse=True)
def home(tmp_path, monkeypatch):
    monkeypatch.setenv("HOME", str(tmp_path / "home"))
    monkeypatch.setenv("SMITHTOP_HOME", str(tmp_path / "root"))
    monkeypatch.delenv("KUBECONFIG", raising=False)


# ------------------------------------------------------------------ trust store

def test_main_hands_tls_trust_to_the_operating_system(tmp_path, monkeypatch):
    calls = []
    monkeypatch.setattr("truststore.inject_into_ssl", lambda: calls.append(1))
    run(tmp_path, "ls")
    assert calls == [1]


# ------------------------------------------------------------------ finding the kubeconfig

def test_stray_finds_what_the_modules_write_and_never_the_customers_own_file(tmp_path):
    kube_dir = tmp_path / "home" / ".kube"
    write_kubeconfig(kube_dir / "langsmith-eks", server="https://eks.example.test", context="eks")
    write_kubeconfig(kube_dir / "lab.yaml", server="https://192.0.2.7:6443", context="lab")
    write_kubeconfig(kube_dir / "config", context="theirs", current=False)  # no current-context
    (kube_dir / "notes.yaml").write_text("just: notes\n")
    (kube_dir / "other-file").write_text("not a kubeconfig")
    (kube_dir / "cache").mkdir()
    write_kubeconfig(kube_dir / "cache" / "x.yaml", context="cached")
    found = stray(home=tmp_path / "home", env={})
    assert [(c.path.name, c.context, c.host) for c in found] == [
        ("lab.yaml", "lab", "192.0.2.7"), ("langsmith-eks", "eks", "eks.example.test")]


def test_stray_stays_out_when_kubectl_has_somewhere_to_point(tmp_path):
    kube_dir = tmp_path / "home" / ".kube"
    write_kubeconfig(kube_dir / "langsmith-eks", context="eks")
    home = tmp_path / "home"
    assert stray("somefile", env={}, home=home) == []                  # --kubeconfig
    assert stray(env={"KUBECONFIG": "/x"}, home=home) == []            # $KUBECONFIG
    write_kubeconfig(kube_dir / "config", context="theirs")
    assert stray(env={}, home=home) == []                              # a current-context
    write_kubeconfig(kube_dir / "config", context="theirs", current=False)
    assert stray(env={}, home=home, context="theirs") == []            # --context it holds
    assert len(stray(env={}, home=home)) == 1


def test_one_discovered_kubeconfig_is_used_and_named(tmp_path, monkeypatch):
    kube(tmp_path, context="lab", name="langsmith-lab")
    seen = {}
    monkeypatch.setattr("smithtop.cli.build_panels", lambda cfg: ([], object()))
    monkeypatch.setattr("smithtop.cli.run_dashboard",
                        lambda runtimes, **kw: seen.update({rt.name: rt for rt in runtimes}))
    code, out, _ = run(tmp_path, "--once")
    assert code == 0 and "using ~/.kube/langsmith-lab (no current context in $KUBECONFIG or ~/.kube/config)" in out
    assert seen["lab"].cfg.kubeconfig.endswith("langsmith-lab")


def test_several_without_a_terminal_are_listed_with_the_line_that_picks_one(tmp_path):
    kube(tmp_path, context="a", name="langsmith-a", server="https://192.0.2.1:6443")
    kube(tmp_path, context="b", name="b.yaml", server="https://192.0.2.2:6443")
    code, out, _ = run(tmp_path, "--once")
    assert code == 2
    assert "langsmith-a" in out and "b.yaml" in out and "192.0.2.2" in out
    assert "export KUBECONFIG=~/.kube/" in out


def test_several_in_a_terminal_are_picked_from(tmp_path, monkeypatch):
    kube(tmp_path, context="a", name="langsmith-a", server="https://192.0.2.1:6443")
    kube(tmp_path, context="b", name="langsmith-b", server="https://192.0.2.2:6443")
    seen = {}
    monkeypatch.setattr("smithtop.cli.build_panels", lambda cfg: ([], object()))
    monkeypatch.setattr("smithtop.cli.run_dashboard",
                        lambda runtimes, **kw: seen.update({rt.name: rt for rt in runtimes}))
    code, out, asked = run(tmp_path, "--once", answers=["2"])
    assert code == 0 and list(seen) == ["b"] and "using ~/.kube/langsmith-b" in out
    assert any("which cluster" in q for q in asked)


def test_a_working_default_kubeconfig_is_never_second_guessed(tmp_path, monkeypatch):
    kube(tmp_path, context="theirs")
    kube(tmp_path, context="lab", name="langsmith-lab")
    seen = {}
    monkeypatch.setattr("smithtop.cli.build_panels", lambda cfg: ([], object()))
    monkeypatch.setattr("smithtop.cli.run_dashboard",
                        lambda runtimes, **kw: seen.update({rt.name: rt for rt in runtimes}))
    code, out, _ = run(tmp_path, "--once")
    assert code == 0 and list(seen) == ["theirs"] and "using" not in out


# ------------------------------------------------------------------ the key is information

def test_a_missing_key_is_neither_in_the_verdict_nor_a_warning():
    rt = demo.runtime("test-dev")  # a made-up lab with no API key
    rt.results = run_panels(rt.panels, timeout=10)
    assert any(r.status == "not configured" for r in rt.results.values())
    assert "key" not in verdict(rt.results, time.time()).plain
    healthy = {"k8s_pods": PanelResult("ok", data={"pods": []}),
               "ls_rate": PanelResult("not configured", message="optional: add a key")}
    assert verdict(healthy, time.time()).plain == "● all healthy"


def draw(renderable, width=200, height=60) -> str:
    c = Console(file=io.StringIO(), width=width, height=height, record=True)
    c.print(renderable, height=height)
    return c.export_text()


def test_the_langsmith_section_says_press_K_once_and_the_hint_is_only_there_without_a_key():
    rt = demo.runtime("test-dev")
    rt.results = run_panels(rt.panels, timeout=10)

    def page(ask_key):
        return draw(render_screen(rt.cfg, rt.panels, rt.results, rt.adapter, time.time(), 0,
                                  view=rt.view, ask_key=ask_key))
    out = page(True)
    assert out.count("add a workspace API key: press K") == 1
    assert "not configured" not in out and "K key" in out
    assert "K key" not in page(False)
    tall = draw(render_screen(rt.cfg, rt.panels, rt.results, rt.adapter, time.time(), 0,
                              view=rt.view, ask_key=True), width=200, height=60)
    assert re.search(r"<K>\s+add the API key", tall)


def test_capital_k_adds_the_key_and_k_still_scrolls():
    assert parse_keys(b"K") == ["key"] and parse_keys(b"k") == ["scroll:up"]
    bar = Console(record=True, width=250)
    bar.print(_tab_bar(0, ask_key=True))
    assert "K key" in bar.export_text()


# ------------------------------------------------------------------ pressing k

def ls_session():
    """An install that takes GOOD and refuses everything else."""
    def sessions(method, url, kw):
        if kw["headers"].get("x-api-key") == GOOD:
            return FakeResponse(200, [])
        return FakeResponse(401, {"detail": f"bad key {kw['headers'].get('x-api-key')}"})
    return FakeSession().add("GET", "/api/v1/sessions", sessions)


def runtime(tmp_path, connection=""):
    kc = kube(tmp_path)
    cfg = Config(kubeconfig=str(kc), context="lab")
    cfg.connection = connection
    cfg.langsmith.api_key = type(cfg.langsmith.api_key)(None)
    panels = build_langsmith_panels(cfg.langsmith, lambda: "https://ls.example.test",
                                    session=ls_session(), pinned=lambda: bool(cfg.langsmith_url))
    return Runtime("lab", cfg, panels)


def keys(*answers):
    replies = iter(answers)

    def secret(prompt):
        out.append(prompt)
        reply = next(replies)
        if isinstance(reply, BaseException):
            raise reply
        return reply
    out: list[str] = []
    return secret


def press(rt, store, secret, confirm=""):
    opened: list[str] = []
    buf = io.StringIO()
    done = enter_key(rt, store, Console(file=buf, width=200), secret, open_url=opened.append,
                     confirm=lambda prompt: confirm)
    return done, buf.getvalue(), opened


def test_k_saves_a_verified_key_in_a_new_private_connection(tmp_path):
    rt = runtime(tmp_path)
    store = Store(tmp_path / "root")
    assert key_missing(rt)
    done, out, opened = press(rt, store, keys(GOOD))
    assert done and opened == ["https://ls.example.test/settings"]
    f = tmp_path / "root" / "lab.env"
    text = f.read_text()
    assert f"LANGSMITH_API_KEY={GOOD}" in text and "CONTEXT=lab" in text
    assert f"KUBECONFIG={rt.cfg.kubeconfig}" in text
    assert f.stat().st_mode & 0o777 == 0o600
    assert GOOD not in out and "lab.env" in out
    # The running panels use it now, and it is saved for next time.
    assert not key_missing(rt) and rt.panels[0].client._key == GOOD
    assert Store(tmp_path / "root").for_context("lab", tmp_path / "home" / ".kube" / "config") == "lab"


def test_k_retries_a_refused_key_and_never_echoes_either(tmp_path):
    rt = runtime(tmp_path)
    done, out, _ = press(rt, Store(tmp_path / "root"), keys(BAD, GOOD))
    assert done and "refused" in out
    assert BAD not in out and GOOD not in out
    assert BAD not in (tmp_path / "root" / "lab.env").read_text()


def test_k_cancels_on_blank_or_interrupt_and_changes_nothing(tmp_path):
    for answer in ("", KeyboardInterrupt(), EOFError()):
        rt = runtime(tmp_path)
        done, out, _ = press(rt, Store(tmp_path / "root"), keys(answer))
        assert not done and "nothing changed" in out
        assert key_missing(rt) and not (tmp_path / "root").exists()


def test_k_adds_the_key_to_the_saved_connection_for_the_context(tmp_path):
    rt = runtime(tmp_path, connection="dev")
    conn_env(tmp_path / "root", "dev", "CONTEXT=lab\nLANGSMITH_API_KEY_ENV=OLD\nREDIS=10.0.0.5\n")
    done, _, _ = press(rt, Store(tmp_path / "root"), keys(GOOD))
    text = (tmp_path / "root" / "dev.env").read_text()
    assert done and f"LANGSMITH_API_KEY={GOOD}" in text and "REDIS=10.0.0.5" in text
    assert "OLD" not in text  # one source: the pasted key replaced the variable
    assert sorted(p.name for p in (tmp_path / "root").glob("*.env")) == ["dev.env"]


def test_k_does_not_overwrite_a_connection_of_that_name_for_another_cluster(tmp_path):
    rt = runtime(tmp_path)
    conn_env(tmp_path / "root", "lab", "CONTEXT=elsewhere\n")
    press(rt, Store(tmp_path / "root"), keys(GOOD))
    assert "CONTEXT=elsewhere" in (tmp_path / "root" / "lab.env").read_text()
    assert f"LANGSMITH_API_KEY={GOOD}" in (tmp_path / "root" / "lab-2.env").read_text()


def test_k_in_a_folder_found_from_the_working_directory_saves_in_the_root_folder(tmp_path):
    rt = runtime(tmp_path)
    press(rt, Store(tmp_path / "repo" / ".smithtop", trusted=False), keys(GOOD))
    assert (tmp_path / "root" / "lab.env").is_file()
    assert not (tmp_path / "repo").exists()
    # Pressed again from the same folder: the root's connection takes the new key, no lab-2.
    press(rt, Store(tmp_path / "repo" / ".smithtop", trusted=False), keys(GOOD))
    assert sorted(p.name for p in (tmp_path / "root").glob("*.env")) == ["lab.env"]


def test_k_without_a_known_url_skips_the_browser_and_says_so(tmp_path):
    rt = runtime(tmp_path)
    rt.panels[0].client._base_url = lambda: ""
    done, out, opened = press(rt, Store(tmp_path / "root"), keys())
    assert opened == [] and "set it with smithtop edit" in out and not done


def test_k_with_a_key_already_set_saves_only_the_url_and_keeps_the_key_source(tmp_path):
    # A key from a command, an env variable or a file waits for a confirmed URL: K confirms
    # it and asks for no new key, so a password-manager command is never replaced.
    from smithtop.connections import Connection
    rt = runtime(tmp_path, connection="lab")
    rt.cfg.langsmith.api_key = type(rt.cfg.langsmith.api_key)(GOOD)
    rt.cfg.langsmith.api_key_source = "LANGSMITH_API_KEY_CMD"
    store = Store(tmp_path / "root")
    store.add("lab", Connection(kubeconfig=rt.cfg.kubeconfig, context="lab",
                                api_key_cmd="op read op://vault/ls/key"))
    store.save()
    done, out, opened = press(rt, store, keys())  # keys(): any key prompt fails the test
    assert done and opened == [] and "LANGSMITH_API_KEY_CMD" in out
    saved = Store(tmp_path / "root").get("lab")
    assert saved.langsmith_url == "https://ls.example.test"
    assert saved.api_key_cmd == "op read op://vault/ls/key" and not saved.api_key.get()


def test_k_says_why_a_working_key_could_not_be_saved(tmp_path):
    import subprocess

    from smithtop.connections import Connection
    rt = runtime(tmp_path, connection="lab")
    store = Store(tmp_path / "root")
    store.add("lab", Connection(kubeconfig=rt.cfg.kubeconfig, context="lab"))
    store.save()
    subprocess.run(["git", "init", "-q", str(tmp_path / "root")], check=True)
    done, out, _ = press(rt, store, keys(GOOD))
    out = " ".join(out.split())  # the console wraps long lines
    assert not done and "git doesn't ignore it" in out and "StoreError" not in out
    assert GOOD not in out and rt.cfg.langsmith_url == ""


def test_k_sends_the_key_only_after_the_url_is_confirmed_and_saves_it(tmp_path):
    rt = runtime(tmp_path)
    store = Store(tmp_path / "root")
    done, out, opened = press(rt, store, keys(), confirm="n")
    assert not done and opened == [] and rt.panels[0].client.session.calls == []
    assert rt.cfg.langsmith_url == "" and "canceled" in out
    done, out, _ = press(rt, store, keys(GOOD))
    assert done and "https://ls.example.test" in out
    assert Store(tmp_path / "root").get("lab").langsmith_url == "https://ls.example.test"


def test_the_key_check_refuses_plain_http_and_a_redirect_without_sending_it(tmp_path):
    rt = runtime(tmp_path)
    client = rt.panels[0].client
    client._base_url = lambda: "http://ls.example.test"
    rt.cfg.langsmith_url = "http://ls.example.test"
    problem = client.check_key(GOOD)
    assert problem and "not https" in problem and GOOD not in problem
    assert client.session.calls == []


def test_a_main_without_a_dashboard_never_asks_for_a_key(tmp_path, monkeypatch):
    kube(tmp_path)
    seen = {}
    monkeypatch.setattr("smithtop.cli.build_panels", lambda cfg: ([], object()))
    monkeypatch.setattr("smithtop.cli.run_dashboard", lambda runtimes, **kw: seen.update(kw))
    assert run(tmp_path, "--once")[0] == 0
    assert callable(seen["on_key"])


@pytest.mark.parametrize("bad", ["lsv2_pt_abc…", "lsv2_pt_“abc", "lsv2 pt abc"])
def test_a_key_with_non_ascii_or_inner_spaces_is_refused_and_asked_again(bad):
    from smithtop.cli import ask_key
    answers = iter([bad, GOOD])
    buf = io.StringIO()
    assert ask_key(lambda _: next(answers), Console(file=buf, width=200)) == GOOD
    assert "plain ASCII" in buf.getvalue() and bad not in buf.getvalue()


def test_a_non_ascii_key_in_the_client_is_a_panel_error_not_a_traceback(ls_cfg):
    from dataclasses import replace

    from smithtop.config import Secret
    from smithtop.errors import NotConfigured
    from smithtop.langsmith import LangSmithClient
    client = LangSmithClient(replace(ls_cfg, api_key=Secret("lsv2_pt_abc…")),
                             lambda: "https://ls.example.test", session=FakeSession(),
                             pinned=lambda: True)
    with pytest.raises(NotConfigured, match="ASCII") as e:
        client.get("/api/v1/sessions")
    assert "abc" not in str(e.value)
