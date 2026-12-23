"""The made-up clusters show only what their named sources can give: their numbers come from
canned Prometheus responses read by the real code, never from pre-shaped panel data."""


from smithtop import demo
from smithtop.panel import run_panels

from .test_theme import ran, screen


def test_the_healthy_install_reads_prometheus_and_a_workspace_key():
    rt = ran("test-prod-us")
    assert demo.SCENARIOS["test-prod-us"]["sources"] == "prometheus + workspace key"
    vitals = rt.results["ls_vitals"].data
    assert [r.label for r in vitals.rows][:3] == ["ingest", "trace reads", "ingest queue"]
    assert all(r.parts[0][0] != "no data" for r in vitals.rows)
    assert vitals.firing == []
    assert rt.results["ls_instance"].status == "no access"  # a workspace key is not an admin's
    assert "metrics: prometheus monitoring/kube-prometheus-stack-prometheus" in rt.adapter.describe()


def test_the_failing_install_has_the_charts_alerts_firing_through_the_rules_api():
    rt = ran("test-staging")
    firing = rt.results["ls_vitals"].data.firing
    assert [(a.signal, a.level) for a in firing][:2] == [("backlog-age", "crit"), ("ingest-api-errors", "crit")]
    out = screen(rt, 170, 50)
    assert "LANGSMITH ✖ backlog age" in out and "LangSmith alert: backlog age" in out


def test_an_admin_key_without_prometheus_fills_the_vitals_from_the_admin_api():
    rt = ran("test-eu-limits")
    assert rt.results["ls_vitals"].status == "unavailable" and rt.results["ls_instance"].ok
    out = screen(rt, 170, 50)
    assert "whole install (admin API)" in out
    assert "metrics: cloud monitoring" in rt.adapter.describe()


def test_metrics_server_only_has_minutes_of_history_not_an_hour():
    rt = ran("test-dev")
    usage = rt.results["cluster_resources"].data.cpu.usage
    assert 0 < len(usage) <= 6
    assert rt.results["ls_vitals"].status == "unavailable"
    assert "metrics: metrics-server, since start" in rt.adapter.describe()


def test_prometheus_gives_an_hour_from_the_first_frame_on_every_node():
    rt = demo.runtime("test-prod-us")
    results = run_panels(rt.panels, timeout=10)
    assert len(results["cluster_resources"].data.cpu.usage) >= 60
    assert all(len(n.cpu_hist) >= 60 for n in results["nodes"].data)
    assert [n.name for n in results["nodes"].data][0] == "rke2-prod-us-00"  # via node_uname_info
