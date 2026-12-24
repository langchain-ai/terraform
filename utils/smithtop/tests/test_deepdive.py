"""The LangSmith tab: rows from the catalog's own queries and levels, alerts on their rows, and a
layout that fits the screen it is given."""

import dataclasses

import pytest

from smithtop import catalog, deepdive, demo
from smithtop.deepdive import NO_DATA, render_langsmith
from smithtop.errors import NoAccess
from smithtop.panel import PanelResult, run_panels

from .test_vitals import NOW, Prom, rule

NS = ["langsmith"]


def sig(sid: str) -> str:
    return catalog.signal_query(sid, NS)


def trend(i: int) -> str:
    title, idx = deepdive.TRENDS[i][3:]
    return catalog.panel_queries(title, NS)[idx]


HEALTHY = {
    trend(0): [1.0, 2.0], trend(1): [0.5, 0.5], trend(2): [0.2, 0.3],
    sig("backlog-age"): [4.0, 5.0], sig("backlog-retries"): [0.0],
    sig("slow-writes"): [0.9], sig("redis-memory"): [41.0],
    sig("slow-queries"): [1.2], sig("query-failures"): [0.1],
}


def plain(lines) -> str:
    return "\n".join("".join(seg.text for seg in row) for row in lines.lines)


def rows(deep):
    return {r.label: r for s in deep.sections for r in s.rows}


def read(series=HEALTHY, rules=None):
    return deepdive.read(Prom(series, rules if rules is not None else []), NS, NOW)


def test_sections_exist_only_for_components_the_install_runs():
    deep = read()
    assert "Agents" not in {s.tab for s in deep.sections}  # no agent server answered
    r = rows(deep)
    assert "oldest task" in r and "ch parts" not in r and "cert expires in" not in r
    assert r["stopped"].value == "0"  # SmithDB runs, so no stuck compaction is a healthy zero
    assert all("Resources" != s.tab and "Scaling" != s.tab for s in deep.sections)


def test_levels_come_from_the_catalogs_warn_and_crit():
    r = rows(read({**HEALTHY, sig("backlog-age"): [700.0], sig("slow-queries"): [25.0]}))
    assert (r["oldest task"].state, r["oldest task"].word) == ("warn", "warn 10m")
    assert (r["p95"].state, r["p95"].word) == ("crit", "crit 20.0s")
    assert (r["redis memory"].state, r["redis memory"].word) == ("ok", "ok")


def test_a_level_reached_from_below_is_judged_and_worded_from_below():
    series = {**HEALTHY, sig("redis-hours-to-full"): [2.0]}
    row = rows(read(series))["redis full in"]
    assert catalog.signal("redis-hours-to-full").below
    assert (row.state, row.word) == ("crit", "crit <3.0h")


def test_a_firing_alert_is_on_its_row_and_the_box_is_red():
    rules = [{"name": "langsmith-write-path", "rules": [rule("backlog-age", "firing")]}]
    deep = read(rules=rules)
    row = rows(deep)["oldest task"]
    assert (row.state, row.word) == ("crit", "✖ BacklogAge")
    section = next(s for s in deep.sections if row in s.rows)
    assert section.state == "crit"
    lines = deepdive._boxes(deep, 70)
    assert next(level for title, level, _ in lines if "INGEST QUEUES" in title) == "fail"
    assert all(level == "ok" for title, level, _ in lines if "QUEUES" not in title)


def test_a_pending_alert_is_a_warning_with_the_warning_glyph():
    rules = [{"name": "langsmith-write-path", "rules": [rule("slow-writes", "pending", "warning")]}]
    row = rows(read(rules=rules))["write p50"]
    assert (row.state, row.word) == ("warn", "▲ SlowWrites")


def test_a_query_that_fails_is_no_data_and_never_a_healthy_zero():
    class Failing(Prom):
        def run(self, endpoint, expr, **params):
            if expr == sig("runs-lost"):  # zero_when_absent: an empty answer would be a zero
                from smithtop.errors import PanelFailed
                raise PanelFailed("bad query")
            return super().run(endpoint, expr, **params)
    assert catalog.signal("runs-lost").zero_when_absent
    deep = deepdive.read(Failing(HEALTHY, []), NS, NOW)
    r = rows(deep)
    assert (r["runs lost"].value, r["runs lost"].word) == (NO_DATA, "")
    assert rows(read())["runs lost"].value == "0"  # the same signal, merely empty, is healthy


def test_unreadable_rules_say_so_instead_of_showing_a_calm_screen():
    deep = deepdive.read(Prom(HEALTHY, None), NS, NOW)
    assert deep.alerts is None
    out = plain(render_langsmith({"ls_deep": PanelResult("ok", data=deep)}, 140, 40))
    assert "alert rules could not be read" in out


def test_no_access_to_prometheus_raises_for_the_panel_to_report():
    class Refused(Prom):
        def run(self, *a, **k):
            raise NoAccess("no access: get services/proxy on monitoring/prom")
    with pytest.raises(NoAccess):
        deepdive.read(Refused({}), NS, NOW)


def staging():
    rt = demo.runtime("test-staging")
    return run_panels(rt.panels, timeout=10)


@pytest.mark.parametrize("width,height", [(100, 30), (140, 45), (200, 55), (80, 24)])
def test_the_tab_fits_the_screen_it_is_given(width, height):
    out = render_langsmith(staging(), width, height)
    text = plain(out).split("\n")
    assert len(text) <= height and max(len(line) for line in text) <= width


def test_a_roomy_screen_shows_every_box_and_the_workspace_and_a_tight_one_says_what_it_cut():
    big = plain(render_langsmith(staging(), 200, 60))
    assert "✖ BacklogAge" in big and "PROJECTS" in big and "do not fit" not in big
    assert "WRITE PATH · INGEST QUEUES" in big and "COMPACTION" in big
    tight = plain(render_langsmith(staging(), 100, 30))
    assert "do not fit" in tight and "✖ BacklogAge" in tight  # the failing boxes are kept


def test_columns_follow_the_width():
    assert [deepdive._columns(w)[0] for w in (80, 139, 140, 199, 200)] == [1, 1, 2, 2, 3]


def test_without_prometheus_the_admin_api_fills_the_tab_and_without_either_one_line_says_what_would():
    rt = demo.runtime("test-eu-limits")
    results = run_panels(rt.panels, timeout=10)
    assert not results["ls_deep"].ok
    assert "INSTANCE · ADMIN API" in plain(render_langsmith(results, 140, 40))
    bare = {"ls_deep": results["ls_deep"]}
    out = plain(render_langsmith(bare, 140, 40))
    assert out.startswith(deepdive.HINT) and len(out.split("\n")) == 1



def test_placeholders_fill_the_space_beside_the_admin_box_and_move_nothing():
    results = run_panels(demo.runtime("test-eu-limits").panels, timeout=10)
    off = plain(render_langsmith(results, 160, 40)).split("\n")
    on = plain(render_langsmith(results, 160, 40, placeholders=True)).split("\n")
    assert "INSTANCE · ADMIN API" in on[0] and "PROMETHEUS · NOT CONNECTED" in on[0]
    assert "no Prometheus Service found" in "\n".join(on)
    assert [ln[:79] for ln in on] == [ln[:79] for ln in off]  # the admin box and workspace stay put
    assert on[8:] == off[8:]
    narrow = plain(render_langsmith(results, 120, 40, placeholders=True))
    assert "NOT CONNECTED" in narrow and "prometheus" in narrow


def test_without_either_feature_each_gets_a_placeholder_that_says_how_to_add_it():
    bare = {"ls_deep": PanelResult("unavailable", message="no Prometheus Service found"),
            "ls_instance": PanelResult("unavailable", message="this LangSmith version has no "
                                       "instance health API")}
    wide = plain(render_langsmith(bare, 160, 40, placeholders=True))
    assert "PROMETHEUS · NOT CONNECTED" in wide and "INSTANCE · ADMIN API · NO KEY" in wide
    assert "observability example" in wide
    assert "press K" not in wide  # a key would not help a version without the API
    assert "p hides these boxes" in wide
    narrow = plain(render_langsmith(bare, 100, 40, placeholders=True)).split("\n")
    assert sum("NOT CONNECTED" in ln for ln in narrow) == 1 and len(narrow) <= 8



def test_a_prometheus_without_langsmiths_series_gets_a_placeholder_in_the_free_column():
    results = staging()
    deep = results["ls_deep"].data
    stores = dataclasses.replace(deep, sections=[x for x in deep.sections if x.tab == "Stores"])
    results["ls_deep"] = PanelResult("ok", data=stores)
    off = plain(render_langsmith(results, 160, 45)).split("\n")
    on = plain(render_langsmith(results, 160, 45, placeholders=True)).split("\n")
    assert "STORES" in on[0] and "PROMETHEUS · NO LANGSMITH METRICS" in on[0]
    assert "PROMETHEUS" not in "\n".join(off)

def test_nothing_missing_draws_no_placeholder():
    results = staging()
    assert plain(render_langsmith(results, 160, 45, True)) == plain(render_langsmith(results, 160, 45))

def test_the_healthy_made_up_install_has_no_alert_on_the_tab():
    rt = demo.runtime("test-prod-us")
    out = plain(render_langsmith(run_panels(rt.panels, timeout=10), 150, 50))
    assert "✖" not in out and "firing" not in out
