import time

import pytest

from smithtop import catalog, vitals
from smithtop.errors import NoAccess, NotAvailable
from smithtop.glance import VITALS_HINT, langsmith_view, verdict
from smithtop.health import Row
from smithtop.panel import PanelResult, run_panel
from smithtop.theme import BOLD_FAIL, BOLD_WARN, FAIL, LABEL, WARN
from smithtop.vitals import Alert, Vitals

NS = ["langsmith"]
NOW = 1_800_000_000.0


def panel(title: str, i: int = 0) -> str:
    return catalog.panel_queries(title, NS)[i]


def signal(sid: str) -> str:
    return catalog.signal_query(sid, NS)


class Prom:
    """Canned Prometheus API answers: a list of values (oldest first) per expression."""

    where = "monitoring/prom"

    def __init__(self, series: dict[str, list[float]], rules=None):
        self.series, self._rules = series, rules

    def run(self, endpoint, expr, **params):
        values = self.series.get(expr)
        if values is None:
            return []
        n = len(values)
        return [{"metric": {"namespace": "langsmith"},
                 "values": [[params["end"] - 60 * (n - 1 - i), str(v)] for i, v in enumerate(values)]}]

    def rules(self):
        if self._rules is None:
            raise NotAvailable("no rules")
        return self._rules


HEALTHY = {
    panel("Work arriving and work written", 0): [1.0, 2.0, 2.0],
    panel("Work arriving and work written", 1): [0.5, 0.5, 0.5],
    panel("Queries per second", 0): [0.2, 0.3],
    panel("Ingestion tasks: pending, running, waiting for retry"): [10, 20, 30],
    panel("Redis memory, used and maximum", 0): [400.0, 410.0],
    panel("Redis memory, used and maximum", 1): [1000.0, 1000.0],
    signal("ingest-api-errors"): [0.3],
    signal("slow-queries"): [1.2],
    signal("backlog-age"): [4.0],
    signal("backlog-retries"): [0.0],
    signal("slow-writes"): [0.9],
    signal("smithdb-write-failures"): [0.0],
    signal("metastore-connections"): [35.0],
    signal("redis-memory"): [41.0],
}


def text(row: Row) -> str:
    return "".join(t for t, _ in row.parts)


def by_label(v: Vitals) -> dict[str, Row]:
    return {r.label: r for r in v.rows}


def rule(sid: str, state: str | None, severity="urgent", health="ok"):
    return {"name": sid, "type": "alerting", "labels": {"severity": severity, "signal": sid},
            "health": health, "alerts": [{"state": state}] if state else []}


def read(series=HEALTHY, rules=None) -> Vitals:
    return vitals.read(Prom(series, rules if rules is not None else []), NS, NOW)


def test_six_vitals_in_order_with_trends_and_values_from_the_catalogs_queries():
    v = read()
    assert [r.label for r in v.rows] == ["ingest", "trace reads", "ingest queue", "smithdb",
                                         "postgres", "redis"]
    rows = by_label(v)
    assert text(rows["ingest"]).startswith("2.0/s · 30/min written · 0.3% errors")
    assert text(rows["ingest queue"]) == "30 pending · 4s oldest · 0 retrying"
    assert text(rows["smithdb"]) == "900ms write p50 · 0.0% failed"
    assert text(rows["postgres"]) == "35% of connections"
    assert text(rows["redis"]) == "41% of maxmemory"
    assert len(rows["ingest"].trend) == 3 and rows["redis"].full == 1.0
    assert {r.color for r in v.rows} == {LABEL} and rows["ingest"].label_style == LABEL


def test_a_series_prometheus_lacks_is_no_data_never_zero():
    v = read({panel("Work arriving and work written", 0): [1.0]})
    rows = by_label(v)
    assert text(rows["ingest"]).startswith("1.0/s")
    for label in ("trace reads", "ingest queue", "smithdb", "postgres", "redis"):
        assert rows[label].parts == [("no data", LABEL)] and rows[label].trend == []


def test_an_empty_result_is_zero_only_where_the_catalog_says_so_and_no_data_elsewhere():
    series = {k: v for k, v in HEALTHY.items()
              if k not in (signal("ingest-api-errors"), signal("backlog-retries"))}
    rows = by_label(read(series))
    assert catalog.signal("ingest-api-errors").zero_when_absent
    assert "0.0% errors" in text(rows["ingest"])             # no 5xx at all: healthy
    assert not catalog.signal("backlog-retries").zero_when_absent
    assert text(rows["ingest queue"]).endswith("retrying no data")


@pytest.mark.parametrize("age,color,style", [(700.0, WARN, BOLD_WARN), (1900.0, FAIL, BOLD_FAIL)])
def test_a_row_takes_its_signals_level(age, color, style):
    row = by_label(read({**HEALTHY, signal("backlog-age"): [age]}))["ingest queue"]
    assert row.color == color and row.parts[0][1] == style and row.label_style == style


def test_a_firing_urgent_alert_colours_its_row_even_when_the_value_looks_fine():
    rules = [{"name": "langsmith-write-path", "rules": [rule("runs-lost", "firing")]},
             {"name": "node.rules", "rules": [rule("backlog-age", "firing")]}]  # not the chart's
    v = read(rules=rules)
    assert by_label(v)["ingest"].color == FAIL and "runs lost" in text(by_label(v)["ingest"])
    assert by_label(v)["ingest queue"].color == LABEL
    assert [(a.signal, a.level) for a in v.firing] == [("runs-lost", "crit")]


def test_pending_and_warning_alerts_are_warnings_and_win_over_the_value():
    rules = [{"name": "langsmith-write-path", "rules": [
        rule("backlog-age", "pending"), rule("slow-writes", "firing", "non-urgent")]}]
    v = read({**HEALTHY, signal("backlog-age"): [1900.0]}, rules)
    rows = by_label(v)
    assert rows["ingest queue"].color == WARN and "(pending)" in text(rows["ingest queue"])
    assert rows["smithdb"].color == WARN
    assert {a.level for a in v.alerts} == {"warn"}


def test_a_rule_that_fails_to_evaluate_is_a_warning_not_silence():
    rules = [{"name": "langsmith-write-path", "rules": [rule("runs-lost", None, health="err")]}]
    v = read(rules=rules)
    assert [(a.signal, a.level, a.shown) for a in v.firing] == [
        ("runs-lost", "warn", "runs lost (rule failing)")]
    assert by_label(v)["ingest"].color == WARN


def test_a_quiet_series_keeps_its_rows_firing_alert():
    series = {k: v for k, v in HEALTHY.items() if k != signal("slow-writes")}
    v = read(series, [{"name": "langsmith-write-path",
                       "rules": [rule("smithdb-write-failures", "firing")]}])
    row = by_label(v)["smithdb"]
    assert row.color == FAIL and text(row) == "no data · smithdb write failures"


def test_a_prometheus_without_langsmith_series_gives_way_to_the_admin_api_or_says_why():
    from smithtop.demo import SCENARIOS, _instance
    from smithtop.glance import VITALS_UNSCRAPED
    empty = read({})
    assert not empty.has_data and read().has_data
    admin = _instance(SCENARIOS["test-eu-limits"], NOW)
    both = view(ls_vitals=empty, ls_instance=admin, **WORKSPACE)
    assert both.admin and "admin API" in both.scope.plain
    alone = view(ls_vitals=empty, **WORKSPACE)
    assert alone.hint is not None and alone.hint.plain == VITALS_UNSCRAPED


def test_unreadable_rules_leave_the_rows_and_say_so():
    v = vitals.read(Prom(HEALTHY, None), NS, NOW)
    assert v.alerts is None and v.firing == [] and len(v.rows) == 6


def test_no_access_to_prometheus_raises_for_the_panel_to_report():
    class Refused(Prom):
        def run(self, *a, **k):
            raise NoAccess("no access: get services/proxy on monitoring/prom")
    with pytest.raises(NoAccess):
        vitals.read(Refused({}), NS, NOW)


def test_the_panel_reads_the_adapters_prometheus_with_the_discovered_namespaces():
    class Adapter:
        def prometheus(self):
            return Prom({}, [])

    class Discovery:
        def get(self):
            return type("I", (), {"namespaces": NS})()

    assert run_panel(vitals.VitalsPanel(Adapter(), Discovery(), lambda: NOW)).ok

    class NoProm:
        def prometheus(self):
            raise NotAvailable("no Prometheus Service found")
    r = run_panel(vitals.VitalsPanel(NoProm(), Discovery()))
    assert r.status == "unavailable" and "no Prometheus" in r.message


# ------------------------------------------------ what the LANGSMITH block shows

def view(**results):
    return langsmith_view({k: PanelResult("ok", data=v) for k, v in results.items()})


WORKSPACE = {"ls_rate": {"total": 1.0, "errors": 0.0, "rows": [], "history": []},
             "ls_activity": {"projects": 2, "minutes": 60}}


def test_prometheus_comes_before_the_admin_api_and_the_header_names_the_source():
    from smithtop.demo import SCENARIOS, _instance
    admin = _instance(SCENARIOS["test-eu-limits"], NOW)
    v = read(rules=[{"name": "langsmith-write-path", "rules": [rule("backlog-age", "firing")]}])
    both = view(ls_vitals=v, ls_instance=admin, **WORKSPACE)
    assert both.install is v.rows and not both.admin
    assert "prometheus" in both.scope.plain and both.scope.plain.startswith("✖ backlog age")
    only_admin = view(ls_instance=admin, **WORKSPACE)
    assert only_admin.admin and "admin API" in only_admin.scope.plain


def test_with_neither_one_line_says_what_would_fill_the_vitals():
    v = view(**WORKSPACE)
    assert v.install == [] and v.hint is not None and v.hint.plain == VITALS_HINT
    assert VITALS_HINT in [t.plain for t in v.live_lines(NOW, 3600, 100)]
    assert view(ls_vitals=read(), **WORKSPACE).hint is None


def test_a_firing_alert_feeds_the_glance_verdict():
    v = read(rules=[{"name": "langsmith-write-path", "rules": [rule("backlog-age", "firing")]}])
    t = verdict({"ls_vitals": PanelResult("ok", data=v)}, time.time())
    assert t.plain == "✖ LangSmith alert: backlog age"
    pending = Vitals([], [Alert("slow-writes", "pending", "non-urgent")])
    assert "slow writes (pending)" in verdict({"ls_vitals": PanelResult("ok", data=pending)},
                                            time.time()).plain
