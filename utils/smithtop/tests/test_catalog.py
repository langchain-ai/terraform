"""The vendored observability catalog: what smithtop reads from it exists, so a refresh
(`make catalog`) that renames a signal or a dashboard panel fails here, not on a cluster."""

import json
from importlib import resources

from smithtop import catalog, demo, vitals

NS = ["langsmith"]


def test_signals_carry_the_fields_smithtop_reads():
    raw = json.loads((resources.files(catalog.__package__) / "signals.json").read_text())["signals"]
    assert len(raw) > 40
    for s in raw:
        assert {"id", "title", "expr", "unit", "warn", "crit", "below", "zero_when_absent"} <= s.keys()
        assert "{ns}" in s["expr"] or s["id"] == "metrics-missing", s["id"]


def test_every_signal_and_panel_the_vitals_name_exists():
    for v in vitals.VITALS:
        for sid in [sid for sid, _ in v.shown] + list(v.alerts):
            assert sid in catalog.signals(), f"{v.label}: signal {sid}"
        if v.panel:
            assert len(catalog.panel_queries(v.panel, NS)) >= v.targets, f"{v.label}: panel {v.panel}"


def test_the_demos_rules_are_the_charts_signals():
    assert {sid for sid, _, _ in demo.RULES} <= catalog.signals().keys()


def test_namespaces_are_substituted_as_a_regex_and_nothing_is_left_over():
    exprs = [catalog.signal_query(s.id, ["a", "b"]) for s in catalog.signals().values()]
    for v in vitals.VITALS:
        if v.panel:
            exprs += catalog.panel_queries(v.panel, ["a", "b"])
    for e in exprs:
        assert "{ns}" not in e and "${" not in e and "$__" not in e, e
    assert 'namespace=~"a|b"' in catalog.signal_query("backlog-age", ["a", "b"])
    assert "[5m]" in catalog.panel_queries("Queries per second", NS)[0]


def test_levels_are_reached_at_or_above_the_value_and_at_or_below_when_marked():
    age = catalog.signal("backlog-age")
    assert [age.level(v) for v in (599, 600, 1800)] == ["", "warn", "crit"]
    cert = catalog.signal("certificate-expiry")  # days left: below
    assert [cert.level(v) for v in (30, 10, 5)] == ["", "warn", "crit"]


def test_the_source_is_pinned():
    text = (resources.files(catalog.__package__) / "SOURCE").read_text()
    assert "langchain-ai/helm" in text and "commit" in text
