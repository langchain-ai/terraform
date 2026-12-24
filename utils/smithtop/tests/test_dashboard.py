import time
from urllib.parse import urlsplit

from rich.console import Console

from smithtop.cloud.gcp import GcpAdapter
from smithtop.dashboard import TABS, build_panels, next_tab, parse_keys, render_screen, run_check
from smithtop.panel import Panel, run_panels

from .conftest import API_KEY, FakeSession
from .fake_cluster import cluster_session, kube_api
from .test_langsmith import base_session


def console() -> Console:
    return Console(record=True, width=200, height=50)


def all_tabs(c, *args) -> str:
    for t in range(len(TABS)):
        c.print(render_screen(*args, tab=t))
    return c.export_text()


def gcp_adapter(cfg, tmp_path, session) -> GcpAdapter:
    """The GKE adapter on cfg's gcloud-named context, reading through the fake session."""
    return GcpAdapter(cfg, kube_api(tmp_path, session, context=cfg.context), session=session)


def langsmith_ok() -> FakeSession:
    s = base_session()
    s.add("GET", "/api/v1/feedback", (200, []))
    s.add("GET", "/workspaces/current/stats", (200, {}))
    s.add("GET", "/workspaces/current/usage_limits", (200, {"in_reject_set": False}))
    s.add("POST", "/api/v2/runs/query", (200, {"items": []}))
    return s


def test_screen_renders_with_per_panel_failures(cfg, tmp_path):
    ls = base_session()  # no feedback/workspace routes: those 404
    ls.add("GET", "/workspaces/current/usage_limits", (403, {"detail": "Forbidden"}))
    gcp = cluster_session().add("GET", "monitoring.googleapis.com", (403, {"error": {"message": "no"}}))
    panels, adapter = build_panels(cfg, ls_session=ls, adapter=gcp_adapter(cfg, tmp_path, gcp))
    results = run_panels(panels, timeout=10)
    out = all_tabs(console(), cfg, panels, results, adapter, time.time())
    assert "v0.13.4" in out                   # LangSmith reached at the discovered URL
    assert any(urlsplit(w.strip(" ,)")).hostname == "ls.example.test"
               for w in out.split() if w.startswith("https://"))  # discovery panel
    assert "frontend-6c-xyz" in out           # pods drawn without metrics
    assert "logs" in out and "needs roles/monitoring.viewer" in out  # logs come from pods
    assert "GKE proj/us-central1/prod" in out
    assert ls.calls[0][1].startswith("https://ls.example.test/")


class Boom(Panel):
    key, title, group = "boom", "Boom", "cloud"

    def fetch(self):
        return 1

    def render(self, data):
        raise RuntimeError("render bug")


def test_render_bug_is_contained(cfg, tmp_path):
    panels = [Boom()]
    out = all_tabs(console(), cfg, panels, run_panels(panels),
                   gcp_adapter(cfg, tmp_path, FakeSession()))
    assert "render error: RuntimeError" in out  # a cloud panel no tab names still shows, in its own box


def test_check_exit_codes(cfg, tmp_path):
    gcp = cluster_session().add("GET", "monitoring.googleapis.com", (200, {}))
    gcp.add("GET", "sqladmin.googleapis.com", (200, {"items": []}))
    # Logs are optional: no access to them shows, but doesn't fail the check.
    gcp.add("POST", "logging.googleapis.com", (403, {"error": {"message": "no"}}))
    panels, adapter = build_panels(cfg, ls_session=langsmith_ok(),
                                   adapter=gcp_adapter(cfg, tmp_path, gcp))
    c = console()
    assert run_check(cfg, panels, adapter, c) == 0, c.export_text()
    assert "Every configured panel is reachable" in c.export_text()

    ls = langsmith_ok().add("GET", "/api/v1/feedback", (403, {"detail": "Forbidden"}))
    panels, adapter = build_panels(cfg, ls_session=ls, adapter=gcp_adapter(cfg, tmp_path, gcp))
    c = console()
    assert run_check(cfg, panels, adapter, c) == 1
    out = c.export_text()
    assert "no access" in out and "lsv2_" not in out


def test_keys_switch_tabs():
    assert parse_keys(b"\x1b[C\x1b[D\t\x1b[Z2qr") == ["next", "prev", "focus:next",
                                                        "focus:prev", "tab:1", "quit", "refresh"]
    assert parse_keys(b"\x1b[A\x1b[6~jG4") == ["scroll:up", "scroll:pgdn", "scroll:down",
                                                "scroll:end"]  # 4: past the last tab
    assert parse_keys(b"tTsScmna") == ["range:next", "range:prev", "sort:next", "sort:reverse",
                                       "sort:cpu", "sort:mem", "sort:name", "sort:auto"]
    last = len(TABS) - 1
    assert next_tab(0, "prev") == last and next_tab(last, "next") == 0
    assert next_tab(0, "tab:1") == 1 and next_tab(1, "refresh") == 1


def test_a_failing_panel_backs_off_and_recovers_on_success():
    from smithtop.dashboard import Runtime
    from smithtop.panel import MAX_BACKOFF, PanelResult, retry_note

    rt = Runtime("dev", None, due={"ls_feedback": 10.0})
    waits = []
    for _ in range(7):
        rt.take("ls_feedback", PanelResult("error", message="HTTP 500"), 10.0, now=0.0)
        waits.append(rt.due["ls_feedback"])
    assert waits[:4] == [20.0, 40.0, 80.0, 160.0] and waits[-1] == MAX_BACKOFF
    failed = rt.results["ls_feedback"]
    assert retry_note(failed, now=failed.retry_at - 90) == "next try in 1m30s"

    rt.due["ls_feedback"] = 10.0  # due again, as it is once a fetch is started
    rt.take("ls_feedback", PanelResult("ok", data=[]), 10.0, now=0.0)
    assert rt.due["ls_feedback"] == 10.0 and retry_note(rt.results["ls_feedback"]) == ""
    rt.take("ls_feedback", PanelResult("error"), 10.0, now=0.0)
    assert rt.due["ls_feedback"] == 20.0                          # counting starts over

    rt.take("ls_runs", PanelResult("not configured"), 10.0, now=0.0)
    assert "ls_runs" not in rt.due                                # asks nothing, so no backoff


def test_refresh_rates_scale_each_panels_interval_and_can_pause():
    from types import SimpleNamespace

    from smithtop.dashboard import every, rate_action, rate_text
    slow, plain = SimpleNamespace(interval=30.0), SimpleNamespace(interval=None)
    assert (every(slow, 10), every(plain, 10)) == (30.0, 10.0)   # as written at the base rate
    assert (every(slow, 2), every(plain, 2)) == (6.0, 2.0)       # five times as often
    assert every(slow, 0) == float("inf")                        # paused
    steps = [10.0]
    for _ in range(6):
        steps.append(rate_action(steps[-1], "rate:next"))
    assert steps == [10, 30, 60, 0, 2, 5, 10]                    # slower, paused, wraps round
    assert rate_action(15.0, "rate:prev") == 10.0                # a rate from -i joins the steps
    assert [rate_text(r) for r in (2, 60, 0)] == ["2s", "1m", "paused"]
    assert parse_keys(b"uU") == ["rate:next", "rate:prev"]


def test_tab_bar_names_the_section_the_keys_scroll():
    from rich.console import Console

    from smithtop.dashboard import _tab_bar
    from smithtop.glance import View

    def bar(view):
        c = Console(record=True, width=250)
        c.print(_tab_bar(0, view=view))
        return c.export_text()
    assert "nothing to scroll" in bar(View())
    v = View()
    v.record("pods", 20, 10, "PODS")
    v.record("events", 9, 5, "WARNING EVENTS")
    v.act("focus:next")
    v.act("scroll:down")
    assert "▶ WARNING EVENTS  ↑1 ↓8" in bar(v)


def test_several_connections_share_the_screen_and_one_that_fails_says_why(cfg, tmp_path):
    from smithtop.dashboard import Runtime, run_dashboard
    cfg.connection = "prod"
    panels, adapter = build_panels(cfg, ls_session=langsmith_ok(),
                                   adapter=gcp_adapter(cfg, tmp_path, cluster_session()))
    down = Runtime("staging", None, error=["can't reach the cluster: 10.9.9.9 timed out",
                                           "open it with:  make tunnel"])
    c = console()
    run_dashboard([Runtime("prod", cfg, panels, adapter), down], once=True, tab=0, console=c)
    out = c.export_text()
    assert "● prod" in out and "● staging" in out and "[/] connection" in out
    assert "staging isn't running" in out and "open it with:  make tunnel" in out
    assert "smithtop -C staging --check" in out
    assert API_KEY not in out


def test_brackets_switch_connections():
    assert parse_keys(b"[]") == ["conn:prev", "conn:next"]


def test_p_turns_the_placeholders_off_and_on():
    assert parse_keys(b"pP") == ["placeholders", "placeholders"]
