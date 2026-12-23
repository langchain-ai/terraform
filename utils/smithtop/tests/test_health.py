import re
from datetime import UTC, datetime

from rich.console import Console

from smithtop import fmt, glance, health
from smithtop.health import InstanceHealth
from smithtop.langsmith import InstanceHealthPanel, LangSmithClient
from smithtop.panel import PanelResult, run_panel
from smithtop.theme import BOLD_FAIL

from .conftest import FakeSession

LS_URL = "https://ls.example.test"
NOW = datetime(2026, 12, 21, 12, 0, tzinfo=UTC).timestamp()


def at(minutes_ago: int) -> str:
    return fmt.rfc3339(datetime.fromtimestamp(NOW - minutes_ago * 60, UTC))


def body() -> dict:
    """A response shaped like the instance health API's: series, then points per minute."""
    series = {
        "langsmith.ingest_requests.rate": ("API ingest requests", "per_second"),
        "langsmith.ingest_requests.p99": ("API ingest latency p99", "seconds"),
        "langsmith.read_requests.rate": ("API trace reads", "per_second"),
        "langsmith.ingest_queue.pending": ("Ingest queue pending", "count"),
        "ingest.requests.rate": ("Requests", "per_second"),
        "query.requests.rate": ("Requests", "per_second"),
        "ingest.requests.error_rate": ("Request errors", "ratio"),
        "ingest.up": ("Up", "count"),
        "compaction.queue_jobs": ("Queued jobs", "count"),
        "compaction.oldest_pending_age_seconds": ("Oldest pending job age", "seconds"),
        "postgres.connections_ratio": ("Connections used", "ratio"),
        "redis.memory_used_ratio": ("Memory used of maxmemory", "ratio"),
        "redis.evicted_keys.rate": ("Evicted keys", "per_second"),
    }
    data = []
    for m in range(30, -1, -1):
        def point(sid, v, m=m):
            data.append({"series_id": sid, "timestamp": at(m), "value": v})
        point("langsmith.ingest_requests.rate", 40.0 + m)
        point("langsmith.ingest_requests.p99", 0.25)
        point("langsmith.read_requests.rate", 0.5)
        point("langsmith.ingest_queue.pending", 50.0 if m > 5 else 900.0)  # backing up
        point("ingest.requests.rate", 10.0)
        point("query.requests.rate", 5.0)
        point("ingest.requests.error_rate", 0.02)
        point("ingest.up/10.0.0.1", 1.0)
        point("ingest.up/10.0.0.2", 0.0)
        point("compaction.queue_jobs", 3.0)
        point("compaction.oldest_pending_age_seconds", 900.0)
        point("postgres.connections_ratio", 0.85)
        point("redis.memory_used_ratio", 0.3)
        point("redis.evicted_keys.rate", 2.0)
    return {"series": [{"id": k, "name": n, "unit": u} for k, (n, u) in series.items()],
            "data": data}


def text(lines) -> str:
    c = Console(record=True, width=160)
    for t in lines:
        c.print(t)
    return c.export_text()


def flat(s: str) -> str:
    """Text with trends and runs of spaces taken out, so asserts read values, not layout."""
    return re.sub(r" +", " ", re.sub("[▁▂▃▄▅▆▇█]", "", s))


def test_rows_add_up_smithdb_components_and_flag_trouble():
    h = InstanceHealth.parse(body())
    out = flat(text(health.lines(h, now=NOW, span=3600, width=160)))
    assert "ingest 40.0/s · p99 250ms" in out
    assert "trace reads 30/min" in out                  # under 1/s reads per minute
    assert "900 pending · growing" in out
    assert "smithdb 15.0/s · 2.0% errors · 1/2 pods up" in out   # ingest + query
    assert "3 queued · oldest 15m" in out
    assert "85% of connections" in out
    assert "30% of maxmemory · 2.0/s evicted" in out
    rows = {r.label: r for r in health.rows(h)}
    assert ("2.0% errors" in rows["smithdb"].parts[1][0]
            and rows["smithdb"].parts[1][1] == BOLD_FAIL)
    raw = text(health.lines(h, now=NOW, span=3600, width=160))
    assert "▁" in raw or "█" in raw                    # a trend fits beside each row


def test_panel_reads_the_last_hour_and_explains_refusals(ls_cfg):
    s = FakeSession().add("GET", "/instance-admin/health", (200, body()))
    panel = InstanceHealthPanel(LangSmithClient(ls_cfg, lambda: LS_URL, session=s,
                                                pinned=lambda: True),
                                clock=lambda: NOW)
    r = run_panel(panel)
    assert r.ok and r.data.last("langsmith.ingest_requests.rate") == 40.0
    params = s.calls[0][2]["params"]
    assert params == {"start": at(60), "end": at(0)}

    s.add("GET", "/instance-admin/health", (403, {"detail": "not an instance admin"}))
    r = run_panel(panel)
    assert r.status == "no access" and "isn't an instance admin's" in r.message
    assert "installation-operations:manage" in r.needs

    s.add("GET", "/instance-admin/health", (404, {"detail": "not found"}))
    assert "no instance health API" in run_panel(panel).message


def test_glance_shows_the_block_or_what_it_needs():
    h = InstanceHealth.parse(body())
    results = {"ls_instance": PanelResult("ok", data=h),
               "ls_health": PanelResult("ok", data={
                   "ok": True, "ms": 12, "info": {"version": "0.18"}})}
    _, wide = glance.blocks(results, NOW)
    block = next(b for b in wide if b.key == "instance")
    c = Console(record=True, width=150)
    c.print(block.draw(150, 20))
    drawn = c.export_text()
    assert "LANGSMITH" in drawn and "ingest queue" in drawn
    assert "ingest 40.0/s · queue 900" in text(glance.summary_lines(results, NOW))

    # A workspace key and no Prometheus: its own projects, and one line on what would fill the vitals.
    activity = {"projects": 3, "minutes": 60, "run_count": 1200, "error_rate": 0.02,
                "latency_p50": 0.8, "latency_p99": 9.5, "first_token_p50": 0.3,
                "total_tokens": 2_400_000, "total_cost": 4.2}
    rate = {"total": 20.0, "errors": 0.5, "rows": [("chat", 18.0, 900), ("batch", None, 0)],
            "history": [(NOW - 60 * m, 20.0 + m, 0.5) for m in range(30, -1, -1)]}
    mine = {"ls_instance": PanelResult("no access", message="x",
                                       needs="an instance admin's API key"),
            "ls_activity": PanelResult("ok", data=activity),
            "ls_rate": PanelResult("ok", data=rate),
            "ls_limits": PanelResult("ok", data={"in_reject_set": False})}
    _, wide = glance.blocks(mine, NOW)
    c = Console(record=True, width=150)
    c.print(next(b for b in wide if b.key == "instance").draw(150, 14))
    drawn = c.export_text()
    # Live values and window totals never share a line: each sits under its heading.
    live, window = map(flat, drawn.split("LAST 1h"))
    for want in ("this key's workspace (3 projects)", "LIVE", "runs 20.0/min",
                 "failing 0.5/min", "1 of 3 sending · busiest chat 18.0/min",
                 "within limits"):
        assert want in live
    for want in ("runs 1.2k", "errors 2.0% of runs · 24",
                 "p50 800ms · p99 9.5s", "first token 300ms", "tokens 2.4M · $4.20"):
        assert want in window
    assert "no access" not in drawn
    assert "vitals need the cluster's Prometheus or an instance admin key" in drawn
    assert "runs    20.0/min · 0.5/min failing" in text(glance.summary_lines(mine, NOW))

    # An admin key gets both: the install's rows, then its workspace's.
    both = dict(mine, ls_instance=results["ls_instance"])
    _, wide = glance.blocks(both, NOW)
    c = Console(record=True, width=150)
    c.print(next(b for b in wide if b.key == "instance").draw(150, 30))
    drawn = c.export_text()
    assert "whole install (admin API) + this key's workspace" in drawn
    assert drawn.index("ingest queue") < drawn.index("1 of 3 sending")
    # Install and workspace trends start in one column.
    inner = [line.removeprefix("│ ") for line in drawn.splitlines()]  # the box's border
    starts = {line.index(next(ch for ch in line[14:] if ch in "▁▂▃▄▅▆▇█"), 14)
              for line in inner
              if line.startswith(("ingest ", "runs ", "failing ")) and any(
                  ch in line for ch in "▁▂▃▄▅▆▇█")}
    assert len(starts) == 1, starts

    idle = dict(mine, ls_rate=PanelResult("ok", data={"total": 0.0, "rows": []}),
                ls_activity=PanelResult("ok", data={
                    "projects": 3, "minutes": 60, "run_count": 0,
                    "last_run_start_time": "2026-12-16T09:00:00Z"}))
    _, wide = glance.blocks(idle, NOW)
    c = Console(record=True, width=150)
    c.print(next(b for b in wide if b.key == "instance").draw(150, 14))
    assert "runs 0 · last run" in flat(c.export_text())
    assert "errors" not in c.export_text()
    assert "runs    0.0/min · last run" in text(glance.summary_lines(idle, NOW))

    rejected = dict(mine, ls_limits=PanelResult("ok", data={
        "in_reject_set": True, "usage_limit_type": "monthly_traces"}))
    assert "INGEST REJECTED · monthly_traces hit" in text(glance.summary_lines(rejected, NOW))


def test_idle_install_reads_as_idle():
    flat = [(NOW - 60 * m, 0.0) for m in range(30, -1, -1)]
    assert set(health.spark_line(flat, now=NOW, span=1800, width=20,
                                 color="grey50").plain) == {"▁"}
    assert health.per_second(0.0) == "0/s"
    h = InstanceHealth.parse({"series": [{"id": "smithdb.up/10.0.2.24", "name": "Up",
                                          "unit": "count"}], "data": []})
    assert h.name("smithdb.up/10.0.2.24") == ("Up", "count")
