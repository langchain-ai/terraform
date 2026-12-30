from datetime import UTC, timedelta

from rich.console import Console

from smithtop.langsmith import (
    ActivityPanel,
    FeedbackPanel,
    HealthPanel,
    LangSmithClient,
    ProjectDirectory,
    ProjectsPanel,
    RecentErrorsPanel,
    RunRatePanel,
    SlowestRunsPanel,
    UsageLimitsPanel,
    WorkspacePanel,
)
from smithtop.panel import run_panel

from .conftest import API_KEY, FakeResponse, FakeSession

P1, P2 = "11111111-1111-7111-8111-111111111111", "22222222-2222-7222-8222-222222222222"


def text_of(renderable) -> str:
    c = Console(record=True, width=200)
    c.print(renderable)
    return c.export_text()


def base_session() -> FakeSession:
    s = FakeSession()
    s.add("GET", "/api/v1/ok", (200, {"status": "ok"}))
    s.add("GET", "/api/v1/info", (200, {"version": "0.13.4",
                                        "instance_flags": {"smithdb_enabled": True}}))
    s.add("GET", "/api/v1/sessions", (200, [
        {"id": P1, "name": "chat", "last_run_start_time": "2026-12-20T10:00:00.123456"},
        {"id": P2, "name": "batch", "last_run_start_time": "2026-12-21T08:30:00Z"}]))

    def stats(method, url, kw):
        sid = kw["json"]["session"][0]
        return FakeResponse(200, {"run_count": 40 if sid == P1 else 10, "error_rate": 0.1,
                                  "latency_p50": 0.8, "latency_p99": 12.0,
                                  "total_tokens": 12000, "total_cost": 1.5})
    s.add("POST", "/api/v1/runs/stats", stats)
    return s


LS_URL = "https://ls.example.test"


def make(session, ls_cfg, url=LS_URL):
    client = LangSmithClient(ls_cfg, lambda: url, session=session, pinned=lambda: True)
    return client, ProjectDirectory(client)


def test_health_is_unauthenticated(ls_cfg):
    s = base_session()
    client, _ = make(s, ls_cfg)
    panel = HealthPanel(client, lambda: "0.13.5")
    r = run_panel(panel)
    assert r.ok
    assert all("x-api-key" not in kw["headers"] for _, _, kw in s.calls)
    assert s.calls[0][1] == LS_URL + "/api/v1/ok"
    out = text_of(panel.render(r.data))
    assert "0.13.4" in out and "cluster images: 0.13.5" in out


def test_tls_fallback_only_without_key(ls_cfg):
    import requests

    def flaky(method, url, kw):
        if kw["verify"] is not False:
            raise requests.exceptions.SSLError("self-signed")
        return FakeResponse(200, {"version": "1"})
    s = FakeSession().add("GET", "/api/v1/", flaky)
    client, _ = make(s, ls_cfg)
    r = run_panel(HealthPanel(client))
    assert r.ok and r.data["tls"] is False
    assert "TLS not verified" in text_of(HealthPanel(client).render(r.data))
    # With the key, nothing is retried unverified.
    r = run_panel(WorkspacePanel(client))
    assert r.status == "error" and "API key was not sent" in r.message
    assert not [kw for _, _, kw in s.calls if kw["verify"] is False and "x-api-key" in kw["headers"]]


def test_url_not_discovered(ls_cfg):
    client, _ = make(base_session(), ls_cfg, url="")
    assert run_panel(HealthPanel(client)).status == "unavailable"


def test_projects_stats_request_and_render(ls_cfg):
    s = base_session()
    client, projects = make(s, ls_cfg)
    panel = ProjectsPanel(client, projects)
    r = run_panel(panel)
    assert r.ok, r.message
    body = s.bodies("/api/v1/runs/stats")[0]
    # runs/stats is always asked with the sessions named.
    assert body["session"] in ([P1], [P2]) and body["is_root"] is True
    assert "start_time" in body
    out = text_of(panel.render(r.data))
    assert "10 most" not in out and "most recently" not in out  # two of two: nothing left out
    assert out.index("chat") < out.index("batch")  # busiest first
    assert "10.0%" in out and "$1.50" in out
    sent = s.calls[0][2]["headers"]
    assert sent["x-api-key"] == API_KEY


def test_an_idle_projects_name_reaches_the_terminal_without_its_escapes(ls_cfg):
    import io
    P3 = "33333333-3333-7333-8333-333333333333"
    s = base_session()
    s.add("GET", "/api/v1/sessions", (200, [
        {"id": P1, "name": "chat", "last_run_start_time": "2026-12-20T10:00:00Z"},
        {"id": P3, "name": "qu\x1b]52;c;cHduZWQ=\x07iet\x9b2J\x1b[31m"}]))

    def stats(method, url, kw):
        busy = kw["json"]["session"][0] == P1
        return FakeResponse(200, {"run_count": 40 if busy else 0, "error_rate": 0.0})
    s.add("POST", "/api/v1/runs/stats", stats)
    client, projects = make(s, ls_cfg)
    panel = ProjectsPanel(client, projects)
    r = run_panel(panel)
    assert r.ok, r.message
    buf = io.StringIO()
    Console(file=buf, width=200, force_terminal=True, color_system=None).print(
        panel.render(r.data))
    out = buf.getvalue()
    assert "1 idle: quiet" in out
    assert "\x1b" not in out and "\x07" not in out and "\x9b" not in out


def test_projects_all_forbidden_is_no_access(ls_cfg):
    s = base_session().add("POST", "/api/v1/runs/stats", (403, {"detail": "Forbidden"}))
    client, projects = make(s, ls_cfg)
    r = run_panel(ProjectsPanel(client, projects))
    assert r.status == "no access"


def test_one_project_failing_stays_in_its_row(ls_cfg):
    s = base_session()

    def stats(method, url, kw):
        if kw["json"]["session"] == [P2]:
            return FakeResponse(500, {"detail": "boom"})
        return FakeResponse(200, {"run_count": 3})
    s.add("POST", "/api/v1/runs/stats", stats)
    client, projects = make(s, ls_cfg)
    panel = ProjectsPanel(client, projects)
    r = run_panel(panel)
    assert r.ok
    assert "error" in text_of(panel.render(r.data))


def test_missing_key_is_not_configured(ls_cfg):
    from smithtop.config import Secret
    ls_cfg.api_key = Secret(None)
    client, _ = make(base_session(), ls_cfg)
    r = run_panel(WorkspacePanel(client))
    assert r.status == "not configured" and "LANGSMITH_API_KEY" in r.message
    assert run_panel(HealthPanel(client)).ok  # health needs no key


def test_key_is_redacted_from_errors(ls_cfg):
    s = base_session().add("GET", "/workspaces/current/stats",
                           (500, {"detail": f"bad key {API_KEY}"}))
    client, _ = make(s, ls_cfg)
    r = run_panel(WorkspacePanel(client))
    assert r.status == "error"
    assert API_KEY not in r.message and "***" in r.message


def test_run_rate_from_count_delta(ls_cfg):
    s = base_session()
    counts = {P1: 100, P2: 0}

    def stats(method, url, kw):
        return FakeResponse(200, {"run_count": counts[kw["json"]["session"][0]],
                                  "error_rate": 0.25 if counts[P1] > 100 else 0.0})
    s.add("POST", "/api/v1/runs/stats", stats)
    t = [1000.0]
    client, projects = make(s, ls_cfg)
    panel = RunRatePanel(client, projects, clock=lambda: t[0], wall=lambda: t[0])
    first = run_panel(panel)
    assert first.ok and first.data["total"] is None and first.data["history"] == []
    t[0] += 30
    counts[P1] += 60
    second = run_panel(panel)
    assert second.data["total"] == 120.0  # 60 runs in 30 s
    assert second.data["errors"] == 80.0  # 40 of the 160 runs failed, all in those 30 s
    assert second.data["history"] == [(1030.0, 120.0, 80.0)]
    assert "120.0" in text_of(panel.render(second.data))
    # Every count uses the same fixed start time.
    starts = {b["start_time"] for b in s.bodies("/api/v1/runs/stats")}
    assert len(starts) == 1


def test_recent_errors_uses_v2_query(ls_cfg):
    s = base_session().add("POST", "/api/v2/runs/query", (200, {"items": [
        {"id": "r1", "name": "age\x1b[2Jnt", "project_id": P1,
         "start_time": "2026-12-18T10:00:00Z",
         "error_preview": "ValueError: nope\x1b]52;c;cHduZWQ=\x07\x9b2J"}], "next_cursor": None}))
    client, projects = make(s, ls_cfg)
    panel = RecentErrorsPanel(client, projects)
    r = run_panel(panel)
    assert r.ok
    # Escape sequences from the install never reach the terminal.
    item = r.data[0]
    assert item["name"] == "agent" and "\x1b" not in item["error_preview"]
    assert "\x07" not in item["error_preview"] and "\x9b" not in item["error_preview"]
    body = s.bodies("/api/v2/runs/query")[0]
    assert body["has_error"] is True and set(body["project_ids"]) == {P1, P2}
    assert "ERROR_PREVIEW" in body["selects"]
    out = text_of(panel.render(r.data))
    assert "ValueError" in out and "chat" in out


def test_v2_not_implemented_is_unavailable(ls_cfg):
    s = base_session().add("POST", "/api/v2/runs/query", (501, {"detail": "SmithDB off"}))
    client, projects = make(s, ls_cfg)
    assert run_panel(RecentErrorsPanel(client, projects)).status == "unavailable"


def test_slowest_sorted_by_latency(ls_cfg):
    items = [{"id": str(i), "name": f"run{i}", "project_id": P1, "latency_seconds": lat,
              "status": "SUCCESS", "start_time": "2026-12-18T10:00:00Z"}
             for i, lat in enumerate([1.0, 30.0, None, 5.0])]
    s = base_session().add("POST", "/api/v2/runs/query", (200, {"items": items}))
    client, projects = make(s, ls_cfg)
    r = run_panel(SlowestRunsPanel(client, projects))
    assert [i["latency_seconds"] for i in r.data] == [30.0, 5.0, 1.0]
    assert s.bodies("/api/v2/runs/query")[0]["is_root"] is True


def test_feedback_workspace_limits(ls_cfg):
    s = base_session()
    s.add("GET", "/api/v1/feedback", (200, [{"key": "correctness", "score": 1, "session_id": P1,
                                             "comment": "good", "created_at": "2026-12-18T10:00:00Z"}]))
    s.add("GET", "/workspaces/current/stats", (200, {"dataset_count": 4, "tracer_session_count": 9,
                                                     "repo_count": 2, "annotation_queue_count": 1}))
    s.add("GET", "/workspaces/current/usage_limits", (200, {"in_reject_set": True,
                                                            "usage_limit_type": "monthly_traces",
                                                            "tenant_limit": 100000}))
    client, _ = make(s, ls_cfg)
    for panel, expect in ((FeedbackPanel(client, ProjectDirectory(client)), "correctness"),
                          (WorkspacePanel(client), "annotation queues"),
                          (UsageLimitsPanel(client), "INGEST REJECTED")):
        r = run_panel(panel)
        assert r.ok, r.message
        assert expect in text_of(panel.render(r.data))
    # The feedback list needs a filter: every project is asked for.
    sent = next(kw for _, u, kw in s.calls if u.endswith("/api/v1/feedback"))
    assert sent["params"]["session"] == [P1, P2]


def test_activity_is_one_call_over_every_project(ls_cfg):
    s = base_session()
    client, projects = make(s, ls_cfg)
    r = run_panel(ActivityPanel(client, projects))
    assert r.ok and r.data["projects"] == 2 and r.data["error_rate"] == 0.1
    assert r.data["latency_p99"] == 12.0 and r.data["minutes"] == ls_cfg.window_minutes
    assert r.data["last_run_start_time"].startswith("2026-12-21T08:30")
    (body,) = s.bodies("/api/v1/runs/stats")
    assert body["session"] == [P1, P2] and body["is_root"] is True and "latency_p99" in body["select"]
    assert "10.0%" in text_of(ActivityPanel(client, projects).render(r.data))


def test_activity_retries_without_selects_an_old_version_refuses(ls_cfg):
    s = base_session()

    def stats(method, url, kw):
        if "select" in kw["json"]:
            return FakeResponse(422, {"detail": "unknown select first_token_p50"})
        return FakeResponse(200, {"run_count": 5, "error_rate": 0.0})
    s.add("POST", "/api/v1/runs/stats", stats)
    client, projects = make(s, ls_cfg)
    r = run_panel(ActivityPanel(client, projects))
    assert r.ok and r.data["run_count"] == 5


def test_names_from_the_install_render_literally_not_as_markup():
    rows = {"rows": [{"name": "[bold]x", "stats": {"run_count": 3, "error_rate": 0.0}}],
            "more": False}
    err = [{"start_time": None, "project": "[red]p", "name": "[/INST] step",
            "error_preview": "[/] boom"}]
    slow = [{"latency_seconds": 1.0, "project": "p", "name": "[/INST] step", "status": "ok"}]
    fb = [{"project": "[/]", "key": "[b]k", "comment": "[/INST] hi"}]
    out = text_of(ProjectsPanel.render(None, rows))
    assert "[bold]x" in out
    out = text_of(RecentErrorsPanel.render(None, err))
    assert "[/INST] step" in out and "[red]p" in out and "[/] boom" in out
    assert "[/INST] step" in text_of(SlowestRunsPanel.render(None, slow))
    out = text_of(FeedbackPanel.render(None, fb))
    assert "[/INST] hi" in out and "[b]k" in out


def test_api_key_is_never_sent_to_http_or_followed_across_a_redirect(ls_cfg):
    s = base_session()
    client, _ = make(s, ls_cfg, url="http://ls.example.test")
    r = run_panel(WorkspacePanel(client))
    assert r.status == "error" and "not https" in r.message
    assert not s.calls

    s = FakeSession()

    def moved(method, url, kw):
        resp = FakeResponse(302)
        resp.headers = {"Location": "https://evil.example.net/steal"}
        return resp
    s.add("GET", "/workspaces/current/stats", moved)
    client, _ = make(s, ls_cfg)
    r = run_panel(WorkspacePanel(client))
    assert s.calls[0][2]["allow_redirects"] is False
    assert r.status == "error" and "evil.example.net" in r.message
    assert API_KEY not in r.message


def test_the_key_goes_only_to_a_url_the_operator_confirmed(ls_cfg):
    # Anyone who can deploy to the cluster can name a URL: discovery alone never gets the key.
    s = base_session()
    discovered = LangSmithClient(ls_cfg, lambda: LS_URL, session=s)
    r = run_panel(ProjectsPanel(discovered, ProjectDirectory(discovered)))
    assert r.status == "not configured" and "URL you confirm" in r.message
    assert not any("sessions" in url for _, url, _ in s.calls)
    assert run_panel(HealthPanel(discovered)).ok  # health sends no key
    pinned = LangSmithClient(ls_cfg, lambda: LS_URL, session=s, pinned=lambda: True)
    assert run_panel(ProjectsPanel(pinned, ProjectDirectory(pinned))).ok


def test_api_key_goes_over_plain_http_only_to_this_machine(ls_cfg):
    for url, sent in (("http://127.0.0.1:8080", True), ("http://localhost:1984", True),
                      ("http://[::1]:8080", True), ("http://10.0.0.5", False),
                      ("http://127.0.0.1.evil.example", False)):
        s = base_session()
        client, _ = make(s, ls_cfg, url=url)
        run_panel(WorkspacePanel(client))
        assert bool(s.calls) is sent, url


def test_projects_are_asked_newest_first_and_a_full_page_is_said(ls_cfg):
    s = base_session()
    ls_cfg.max_projects = 2  # the fake returns two: a full page
    client, projects = make(s, ls_cfg)
    panel = ProjectsPanel(client, projects)
    r = run_panel(panel)
    params = s.calls[0][2]["params"]
    assert params["sort_by"] == "last_run_start_time" and params["sort_by_desc"] == "true"
    assert r.data["more"] is True
    assert "showing the 2 most recently active projects" in text_of(panel.render(r.data))


def test_every_run_panel_follows_the_one_window(ls_cfg):
    from datetime import datetime
    s = base_session()
    s.add("POST", "/api/v2/runs/query", (200, {"items": []}))
    client, projects = make(s, ls_cfg)
    panels = [ProjectsPanel(client, projects), ActivityPanel(client, projects),
              RecentErrorsPanel(client, projects), SlowestRunsPanel(client, projects)]
    for p in panels:
        p.minutes = 360
        run_panel(p)
    starts = []
    for call in s.calls:
        body = call[2].get("json") or {}
        t = body.get("start_time") or body.get("min_start_time")
        if t:
            starts.append(datetime.fromisoformat(t.replace("Z", "+00:00")))
    assert len(starts) >= 4
    assert max(starts) - min(starts) < timedelta(seconds=30)
    assert abs((datetime.now(UTC) - min(starts)) - timedelta(minutes=360)) < timedelta(seconds=30)


def test_a_loopback_install_never_goes_through_an_environment_proxy(ls_cfg, monkeypatch):
    import requests
    from requests.adapters import HTTPAdapter

    monkeypatch.setenv("HTTP_PROXY", "http://proxy.example.test:3128")
    monkeypatch.setenv("http_proxy", "http://proxy.example.test:3128")
    monkeypatch.setenv("ALL_PROXY", "socks5://proxy.example.test:1080")
    seen = []

    def send(self, request, **kw):
        seen.append(kw.get("proxies"))
        r = requests.Response()
        r.status_code, r._content = 200, b"{}"
        return r
    monkeypatch.setattr(HTTPAdapter, "send", send)
    LangSmithClient(ls_cfg, lambda: "http://localhost:1984",
                    pinned=lambda: True).get("/api/v1/sessions")
    LangSmithClient(ls_cfg, lambda: "http://proxy-me.example.test").get("/api/v1/ok", auth=False)
    assert not seen[0]  # no proxy at all for the port-forward, with the key
    assert seen[1]["http"] == "http://proxy.example.test:3128"  # others still use theirs
