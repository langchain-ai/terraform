import io
import re

from rich.console import Console

from smithtop import menu
from smithtop.cloud.gcp import GcpAdapter
from smithtop.connections import Store
from smithtop.dashboard import Runtime, build_panels
from smithtop.fleet import FleetPage, move, run_fleet
from smithtop.glance import WindowPick
from smithtop.langsmith import Windowed
from smithtop.panel import Panel, PanelResult, run_panels

from .conftest import API_KEY
from .fake_cluster import cluster_session, kube_api
from .test_dashboard import langsmith_ok


def render(page, width=160) -> str:
    c = Console(file=io.StringIO(), width=width, height=60, record=True)
    c.print(page)
    return c.export_text()


def live_runtime(cfg, tmp_path, name="prod") -> Runtime:
    cfg.connection = name
    session = cluster_session()
    panels, adapter = build_panels(
        cfg, ls_session=langsmith_ok(),
        adapter=GcpAdapter(cfg, kube_api(tmp_path, session, context=cfg.context), session=session))
    rt = Runtime(name, cfg, panels, adapter)
    rt.results = run_panels(panels, timeout=10)
    return rt


def test_each_connection_is_a_card_with_its_status(cfg, tmp_path):
    down = Runtime("staging", None, error=["can't reach the cluster: timed out"])
    rt = live_runtime(cfg, tmp_path)
    rt.results["ls_errors"] = PanelResult("ok", data=[{
        "start_time": "1970-01-01T00:00:00Z", "project": "chat", "name": "agent",
        "error_preview": "ValueError:\n  bad tool call"}])
    out = render(FleetPage([rt, down], 0, 10.0, 1, 0.0))
    assert "smithtop fleet" in out and "2 shown · 1 hidden" in out
    assert "prod" in out and "gcp · gke_proj_us-central1_prod · 10.0.0.1" in out and "staging" in out
    assert "can't reach the cluster: timed out" in out
    assert "usage" in out and "nodes" in out and "3 · 1 failing" in out and "● up" in out
    assert "not running" in out
    assert "logs" not in out                     # the fleet view reads no logs
    assert "v show/hide" in out and API_KEY not in out
    assert "compact" not in out and "more row" not in out  # everything fits: no view key
    # LangSmith has a part of its own: the rows the key can read, and the latest failure.
    assert "LANGSMITH ● up" in out and "this key's workspace (2 projects)" in out
    assert re.search(r"errors +10% of runs", out) and "p99 12.0s" in out
    assert "chat/agent: ValueError: bad tool call" in out
    assert "┃ ls      ●" not in out and "/min ·" not in out  # not repeated in the status rows


def test_cards_wrap_into_columns_and_the_keys_move_between_them():
    page = FleetPage([Runtime(str(i), None, error=["x"]) for i in range(5)], 0, 10.0, 0, 0.0)
    assert page.columns(200) == 3 and page.columns(60) == 1
    assert move(0, "right", 5, 3) == 1 and move(1, "down", 5, 3) == 4
    assert move(4, "down", 5, 3) == 4 and move(0, "left", 5, 3) == 0


def test_with_everything_hidden_it_says_how_to_show_some():
    assert "press v to show some" in render(FleetPage([], 0, 10.0, 2, 0.0))


def test_v_picks_the_connections_shown_and_saves_them(tmp_path):
    for n in ("a", "b"):
        (tmp_path / f"{n}.env").write_text(f"CONTEXT={n}\n")
    store = Store(tmp_path)
    built = []

    def build(name):
        built.append(name)
        return Runtime(name, None, error=["down"])
    presses = iter([["v"], ["q"]])
    tick_frames = []
    tick = menu.Screen(keys=iter(["space", "enter"]), show=tick_frames.append)
    out = io.StringIO()
    result = run_fleet(["a", "b"], build, store.hidden(), store.set_hidden,
                       console=Console(file=out, width=160), screen=tick,
                       keys=lambda timeout: next(presses, ["q"]))
    assert result == "quit" and Store(tmp_path).hidden() == {"a"}
    assert (tmp_path / "fleet-hidden").read_text() == "a\n"
    assert built == ["a", "b"] and tick_frames
    # Next time a stays hidden and is never connected to.
    built.clear()
    run_fleet(["a", "b"], build, Store(tmp_path).hidden(), store.set_hidden,
              console=Console(file=io.StringIO()), keys=lambda timeout: ["q"])
    assert built == ["b"]


def test_enter_opens_the_full_dashboard_and_q_there_comes_back(monkeypatch):
    opened = []

    def fake_dashboard(runtimes, **kw):
        opened.append((runtimes[0].name, kw["back"]))
        return "back"
    monkeypatch.setattr("smithtop.fleet.run_dashboard", fake_dashboard)
    presses = iter([["right", "enter"], ["q"]])
    result = run_fleet(["a", "b"], lambda n: Runtime(n, None, error=["x"]), set(),
                       lambda h: None, console=Console(file=io.StringIO(), width=160),
                       keys=lambda timeout: next(presses, ["q"]), back=True)
    assert opened == [("b", True)] and result == "back"


def test_hidden_names_ignore_connections_that_are_gone(tmp_path):
    (tmp_path / "a.env").write_text("CONTEXT=x\n")
    (tmp_path / "fleet-hidden").write_text("a\ngone\n")
    s = Store(tmp_path)
    assert s.hidden() == {"a"}
    s.set_hidden(set())
    assert not (tmp_path / "fleet-hidden").exists()


def test_hiding_never_writes_through_a_symlink(tmp_path):
    (tmp_path / "a.env").write_text("CONTEXT=x\n")
    victim = tmp_path / "victim"
    victim.write_text("keep\n")
    (tmp_path / "fleet-hidden").symlink_to(victim)
    s = Store(tmp_path)
    s.set_hidden({"a"})
    assert victim.read_text() == "keep\n"
    assert not (tmp_path / "fleet-hidden").is_symlink() and s.hidden() == {"a"}
    s.set_hidden(set())
    assert not (tmp_path / "fleet-hidden").exists()


def test_test_clusters_show_every_state_a_card_can_be_in():
    from smithtop import demo

    rts = [demo.runtime(n) for n in demo.names()]
    for rt in rts:
        if rt.panels:
            rt.results = run_panels(rt.panels, timeout=10)
    out = render(FleetPage(rts, 0, 10.0, 0, __import__("time").time()), width=200)
    for want in ("whole install", "rollout helm langsmith 0.18.30", "2 failing",
                 "ingest queue", "INGEST REJECTED", "scaled  ingest-queue 4→6",
                 "add a workspace API key", "can't reach the cluster", "latest error"):
        assert want in out, want

    # One color per card, from the worst thing it shows; a rollout alone isn't a warning.
    from smithtop.fleet import attention, needs_a_look
    now = __import__("time").time()
    levels = {rt.name: attention(rt, now) for rt in rts}
    assert levels == {"test-prod-us": "ok", "test-prod-eu": "ok", "test-staging": "fail",
                      "test-eu-limits": "fail", "test-dev": "fail", "test-edge": "fail"}
    staging = dict(needs_a_look(rts[2], now))
    assert staging["2 pods failing"] == "fail" and staging["LangSmith alert: backlog age"] == "fail"
    assert "✖ 2 pods failing" in out and "▲ rollout" not in out and "✖ rollout" not in out


def test_too_many_cards_scroll_to_the_selected_one_and_offer_the_compact_view():
    from smithtop import demo

    rts = [demo.runtime(n) for n in demo.names() * 2]
    for rt in rts:
        if rt.panels:
            rt.results = run_panels(rt.panels, timeout=10)
    now = __import__("time").time()

    def draw(page, width=200, height=50):
        c = Console(file=io.StringIO(), width=width, height=height, record=True)
        c.print(page)
        return c.export_text()

    top = draw(FleetPage(rts, 0, 10.0, 0, now))
    assert "c compact view" in top and "more cards below" in top and "above" not in top.splitlines()[2]
    last = draw(FleetPage(rts, 11, 10.0, 0, now))
    # The selected card shows whole; other columns may still run on below it.
    assert "more cards above" in last and "┏━ ✖  test-edge " in last
    edge = last.splitlines()
    top_line = next(i for i, line in enumerate(edge) if "┏━ ✖  test-edge " in line)
    assert any("┗━" in line for line in edge[top_line:])
    assert len(last.splitlines()) <= 50

    compact = FleetPage(rts, 3, 10.0, 0, now, compact=True)
    out = draw(compact)
    assert "c cards" in out and not compact.overflows
    lines = [line for line in out.splitlines() if re.search(r"[●▲✖] test-", line)]
    assert len(lines) == 12 and lines[3].startswith("❯ ✖ test-eu-limits")
    assert "INGEST REJECTED" in lines[3] and "can't reach the cluster" in lines[5]
    assert compact.columns(200) == 1  # ↑/↓ move a line at a time
    # A short screen scrolls the compact list too.
    short = draw(FleetPage(rts, 11, 10.0, 0, now, compact=True), height=8)
    assert "more lines above" in short and "❯ ✖ test-edge" in short


def test_scroll_shows_the_selected_card_with_as_little_scrolling_as_it_can():
    from smithtop.fleet import _scroll

    assert _scroll(30, (20, 30), 40) == (0, 30, False)      # it all fits
    assert _scroll(60, (0, 10), 30) == (0, 28, True)        # two lines go to the notes
    assert _scroll(60, (40, 50), 30) == (22, 28, True)      # just enough to show its end
    assert _scroll(60, (10, 50), 30) == (10, 28, True)      # too tall: its top shows


def test_fleet_test_adds_them_without_saving_them(tmp_path, monkeypatch):
    from smithtop import cli, demo
    from smithtop.connections import Connection

    store = Store(tmp_path)
    store.add("real", Connection(context="real"))
    seen = {}

    def fake_run_fleet(names, build, hidden, save_hidden, **kw):
        seen["names"] = names
        seen["built"] = build(demo.names()[0]).name
        save_hidden({"real", demo.names()[0]})
        return "quit"
    monkeypatch.setattr("smithtop.fleet.run_fleet", fake_run_fleet)
    assert cli.main(["--dir", str(tmp_path), "fleet", "--test"], store=store) == 0
    assert seen["names"] == ["real", *demo.names()] and seen["built"] == demo.names()[0]
    assert store.hidden() == {"real"}  # a hidden test cluster isn't written to the folder


class _Windowed(Windowed, Panel):
    key, title, needs = "ls_instance", "Instance health", ""

    def fetch(self):
        return {}

    def render(self, data):
        return ""


def test_T_chooses_a_langsmith_window_and_only_enter_applies_it(monkeypatch):
    monkeypatch.setattr("smithtop.fleet.run_dashboard", lambda *a, **kw: "back")
    panel = _Windowed()
    seen = []

    def presses():
        yield ["T", "T"]          # chooses 24h: nothing is read yet
        seen.append(panel.minutes)
        yield ["enter"]           # applies it, and doesn't open a dashboard
        seen.append(panel.minutes)
        yield ["T", "esc"]        # chooses again, then keeps 24h
        seen.append(panel.minutes)
        yield ["q"]
    it = presses()
    run_fleet(["a"], lambda n: Runtime(n, None, panels=[panel]), set(), lambda h: None,
              console=Console(file=io.StringIO(), width=160),
              keys=lambda timeout: next(it, ["q"]))
    assert seen == [60, 1440, 1440]


def test_the_header_shows_the_window_and_what_enter_would_do():
    page = FleetPage([], 0, 10.0, 0, 0.0, window=WindowPick())
    assert "LangSmith  1h" in render(page)
    page.window.act("window:pick")
    assert "1h → 6h  Enter apply · Esc cancel" in render(page)


def test_a_lone_connection_that_cant_start_is_a_card_not_the_end_of_the_fleet(
        tmp_path, monkeypatch):
    from smithtop import cli
    from smithtop.connections import Connection

    store = Store(tmp_path)
    store.add("only", Connection(context="only", api_key_cmd="make t"))
    store.connections["only"].trusted = False   # load_config refuses it
    built = {}
    monkeypatch.setattr("smithtop.fleet.run_fleet", lambda names, build, *a, **kw: (
        built.update(rt=build("only")), "quit")[1])
    assert cli.main(["fleet"], store=store) == 0
    assert built["rt"].cfg is None and "LANGSMITH_API_KEY_CMD" in built["rt"].error[0]


def test_a_card_opened_from_the_fleet_gets_the_key_action(monkeypatch):
    got = {}
    monkeypatch.setattr("smithtop.fleet.run_dashboard",
                        lambda runtimes, **kw: got.update(kw) or "back")
    presses = iter([["enter"], ["q"]])
    on_key = lambda rt: True  # noqa: E731
    run_fleet(["a"], lambda n: Runtime(n, None, error=["x"]), set(), lambda h: None,
              console=Console(file=io.StringIO(), width=160),
              keys=lambda timeout: next(presses, ["q"]), back=True, on_key=on_key)
    assert got["on_key"] is on_key
