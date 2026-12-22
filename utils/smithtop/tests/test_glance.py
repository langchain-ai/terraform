import re
from datetime import UTC

from rich.console import Console

from smithtop.activity import ActivityData, LogBook, interpret, summarize
from smithtop.charts import TimeChart, columns, nice_ceil, resource_bar
from smithtop.cloud.base import ClusterResources, LogEntry, LogHistory, NodeInfo, PodHistory, PodInfo, ResourceHistory
from smithtop.glance import (
    RANGES,
    Block,
    GlancePage,
    Sort,
    _node_block,
    _rows,
    _sum_series,
    choose_layout,
    name_width,
    pack,
    plan,
    pod_lines,
    pod_widths,
    range_action,
    sort_action,
    sort_rows,
)
from smithtop.kube import parse_pod, parse_quantity
from smithtop.panel import PanelResult
from smithtop.theme import FAIL, WARN

NOW = 1_800_000_000.0  # an epoch second


def iso(t: float) -> str:
    from datetime import datetime
    return datetime.fromtimestamp(t, UTC).strftime("%Y-%m-%dT%H:%M:%SZ")


def lines_of(renderable, width=60, height=6, styles=False):
    c = Console(record=True, width=width, height=height, color_system="truecolor")
    c.print(renderable, height=height)
    return c.export_text(styles=styles).splitlines()


# ------------------------------------------------------------------ charts


def test_chart_is_drawn_against_the_clock():
    # A spike 10 minutes ago, flat otherwise, the newest sample 2 minutes old.
    series = [(NOW - 1800 + i * 60, 90.0 if i == 20 else 10.0) for i in range(29)]
    span = 1800

    def spike_column(now):
        rows = lines_of(TimeChart(series, now=now, span=span, full=100), width=65)
        top = rows[0][5:]  # after the axis
        return next(i for i, ch in enumerate(top) if ch.strip())

    a = spike_column(NOW)
    b = spike_column(NOW + 300)  # five minutes later, no new data
    assert b < a  # the chart drifted left
    bottom = lines_of(TimeChart(series, now=NOW, span=span, full=100), width=65)[-1]
    assert bottom.endswith("·")  # the last two minutes are not reported yet, and shown so


def test_chart_marks_requests_and_scales_past_full():
    series = [(NOW - 600 + i * 60, 50.0) for i in range(11)]
    rows = lines_of(TimeChart(series, now=NOW, span=600, full=100, refs=[(80, "cyan")]),
                    width=40, height=5)
    assert any("╌" in r for r in rows[:2])  # requests at 80%, above the usage
    over = [(t, 150.0) for t, _ in series]
    rows = lines_of(TimeChart(over, now=NOW, span=600, full=100), width=40, height=5)
    assert rows[0].startswith("158%")  # the axis grows to fit usage past what nodes allocate


def test_resource_bar():
    def plain(*args):
        return resource_bar(*args, 10).plain

    assert plain(0.1, 0.5, 1.0) == "█░░░░·····"      # used, requested, limit
    assert plain(None, 0.5, 1.0) == "░░░░░·····"
    assert plain(0.6, 0.5, None).endswith("›")         # no limit
    assert plain(0.1, None, None).strip() == "no req/lim"
    assert FAIL in str(resource_bar(0.95, 0.5, 1.0, 10).spans[0].style)
    assert WARN in str(resource_bar(0.6, 0.5, 1.0, 10).spans[0].style)


# -------------------------------------------------------------------- plan


def test_plan_fits_in_order():
    # Room for every pod and full-height charts.
    assert plan(60, 200, pods=20, grouped=12, events=5) == plan(60, 200, 20, 12, 5)
    p = plan(60, 200, pods=20, grouped=12, events=5)
    assert (p.top, p.group, p.two, p.events) == (14, False, False, 3)
    # Charts shrink before anything else gives way.
    p = plan(40, 200, pods=25, grouped=12, events=5)
    assert (p.top, p.group) == (9, False)
    # Then replicas fold (two columns need a wide terminal).
    p = plan(40, 200, pods=45, grouped=30, events=5)
    assert p.group and not p.two and p.top == 6 and p.rows == 30
    p = plan(40, 240, pods=45, grouped=30, events=5)
    assert p.two and not p.group
    # Then events drop; what's left over is counted, never scrolled.
    p = plan(30, 120, pods=45, grouped=30, events=5)
    assert p.group and p.events == 0 and p.rows == 21


# ---------------------------------------------------------------- activity


def entry(json=None, text=None, severity="INFO", pod="p", t=NOW - 5, i=""):
    return LogEntry(iso(t), "ls", pod, "c", severity, text, json, i)


def test_interprets_common_log_formats():
    cases = [
        ({"event": "POST /threads/search 200 5ms", "method": "POST",
          "path": "/threads/1f0c2a9e-0000-4000-8000-000000000000/runs", "status": 200},
         None, "POST /threads/:id/runs"),
        ({"http": {"method": "GET", "url": "http://svc:8080/api/v1/sessions?limit=5",
                   "status_code": 200}, "message": "request"}, None, "GET /api/v1/sessions"),
        ({"httpRequest": {"method": "GET", "path": "/v2/runs/123456", "header": {
            "authorization": "Bearer secret-token"}}, "msg": "audit"}, None, "GET /v2/runs/:id"),
        ({"request": "POST /api/v1/runs/multipart HTTP/1.1", "status": 202}, None,
         "POST /api/v1/runs/multipart"),
        ({"job_func_name": "persist_batched_runs", "api_key_short": "lsv2_pt_abc"}, None,
         "job persist_batched_runs"),
        ({"fields": {"message": "Flushed LSM segment"}}, None, "Flushed LSM segment"),
        ({"message": "Enqueuing Job<function=reconcile_projects, queue=host>"}, None,
         "enqueue reconcile_projects"),
        (None, 'INFO:     10.0.0.1:5 - "GET /api/v1/info HTTP/1.1" 200 OK', "GET /api/v1/info"),
        (None, "\x1b[2m2026-12-18T12:04:01Z\x1b[0m [\x1b[32minfo     \x1b[0m] Worker stats "
               "   [queue.metrics] k=v", "Worker stats"),
        (None, 'time=2026-12-18T12:08:33Z level=INFO _msg="License validated" x=1',
         "License validated"),
        (None, "2026/12/18 12:10:07 [INFO] reconciled 3 projects", "reconciled 3 projects"),
        (None, "1:M 18 Dec 2026 12:12:18.119 * Background saving terminated with success",
         "Background saving terminated with success"),
        (None, 'HTTP Request: POST https://beacon.example.com/v1/metadata "HTTP/1.1 200 OK"',
         "→ POST beacon.example.com/v1/metadata"),
    ]
    for j, text, expected in cases:
        line = interpret(entry(json=j, text=text))
        assert line is not None and line.text == expected, (j, text, line)
        assert "secret" not in line.text and "lsv2" not in line.text


def test_levels_noise_and_postgres_on_stderr():
    # GKE marks stderr as ERROR; the line's own level wins.
    pg = interpret(entry(text="2026-12-18 12:04:17.323 UTC [61] LOG:  checkpoint complete",
                         severity="ERROR"))
    assert pg.level == 0 and pg.text == "checkpoint complete"
    assert interpret(entry(json={"level": "error", "event": "Background run failed"})).level == 2
    assert interpret(entry(json={"method": "GET", "path": "/ok", "status": 200})).noise
    assert interpret(entry(text="2026/12/18 12:10:07 [DEBUG] beacon")).noise
    assert interpret(entry(json={"method": "GET", "path": "/x", "status": 503})).level == 2


def test_summarize_says_what_a_pod_is_doing():
    def ls(*items):
        return [interpret(entry(json=j, t=NOW - age)) for j, age in items]

    busy = ls(*[({"method": "POST", "path": "/runs", "status": 202}, 5)] * 6,
              ({"method": "GET", "path": "/sessions", "status": 200}, 10))
    assert summarize(busy, NOW).text == "POST /runs 6/m · GET /sessions 1/m"
    probes = ls(({"method": "GET", "path": "/health", "status": 200}, 3))
    assert summarize(probes, NOW).text == "idle · probes only"
    old = ls(({"event": "Worker stats"}, 200))
    assert summarize(old, NOW).text == "idle · last Worker stats 3m"
    failing = ls(({"level": "error", "event": "Background run failed"}, 4))
    a = summarize(failing, NOW)
    assert a.errors == 1 and a.text.startswith("✖ 1 err: Background run failed")
    assert summarize([], NOW).text == "quiet"


def test_logbook_dedupes_overlapping_reads():
    book = LogBook()
    e = entry(json={"event": "tick"}, i="a1")
    book.add([e])
    book.add([e, entry(json={"event": "tock"}, i="a2", t=NOW - 1)])
    assert len(book.pods[("ls", "p")]) == 2
    assert book.summaries(NOW)[("ls", "p")].text.startswith("tock")


# ---------------------------------------------------------------- requests


def test_requests_and_limits_from_pod_spec():
    assert parse_quantity("250m") == 0.25 and parse_quantity("512Mi") == 512 * 2**20
    assert parse_quantity("1G") == 1e9 and parse_quantity("2") == 2 and parse_quantity("x") is None
    item = {"metadata": {"name": "p"}, "status": {}, "spec": {"containers": [
        {"resources": {"requests": {"cpu": "250m", "memory": "256Mi"},
                       "limits": {"cpu": "1", "memory": "1Gi"}}},
        {"resources": {"requests": {"cpu": "100m"}, "limits": {"memory": "512Mi"}}}]}}
    p = parse_pod(item)
    assert p.cpu_request == 0.35 and p.mem_request == 256 * 2**20
    assert p.cpu_limit is None  # the second container has no CPU limit
    assert p.mem_limit == 1.5 * 2**30


# -------------------------------------------------------------------- page


def test_glance_page_fits_and_shows_each_pod():
    times = [iso(NOW - 600 + i * 60) for i in range(9)]
    hist = ResourceHistory([(t, 2.0) for t in times], [(t, 8.0) for t in times],
                           requests=[(t, 4.0) for t in times])
    res = ClusterResources(hist, ResourceHistory([(t, 2**33) for t in times], []), 35)
    pods = [PodInfo(f"web-7d9f8b6c5d-{c * 5}", "Running", 1, 1, 0, namespace="ls",
                    cpu_request=0.5, cpu_limit=1.0, mem_request=2**28, mem_limit=2**29,
                    created=iso(NOW - 3600)) for c in "abcd"]
    pods.append(PodInfo("db-0", "Running", 0, 1, 4, namespace="ls", reason="CrashLoopBackOff"))
    metrics = PodHistory(cpu={("ls", p.name): [(t, 0.2) for t in times] for p in pods},
                         memory={("ls", p.name): [(times[-1], 2**27)] for p in pods})
    activity = {("ls", "web-7d9f8b6c5d-aaaaa"): summarize(
        [interpret(entry(json={"method": "GET", "path": "/", "status": 200}))], NOW)}
    results = {
        "cluster_resources": PanelResult("ok", res),
        "nodes": PanelResult("ok", [NodeInfo("n1", True, 16.0, 2**36)]),
        "k8s_pods": PanelResult("ok", {"pods": pods}),
        "pod_metrics": PanelResult("ok", metrics),
        "pod_activity": PanelResult("ok", ActivityData(activity, [], [])),
        "log_rate": PanelResult("ok", LogHistory([(t, 1500.0) for t in times],
                                                 [(t, 3.0) for t in times])),
    }
    rows = lines_of(GlancePage(results, NOW), width=200, height=30)
    out = "\n".join(rows)
    assert len(rows) == 30 and max(len(r) for r in rows) <= 200
    assert "CPU 12% 2/16" in out and "req 4 25%" in out
    assert "nodes   1/1 ready" in out
    assert rows.index(next(r for r in rows if "db-0" in r)) < rows.index(
        next(r for r in rows if "web" in r))  # problems first
    assert "CrashLoopBackOff" in out
    assert "GET / 1/m" in out and " 1h " in out
    assert re.search(r"200m +500m +1 ", out)  # used, requested, limit: their own columns
    assert "LOGS 1500/min · 3 errors/min" in "\n".join(
        lines_of(GlancePage(results, NOW), width=200, height=45))

    # Too short for every pod: healthy replicas fold into one line.
    rows = lines_of(GlancePage(results, NOW), width=150, height=13)
    out = "\n".join(rows)
    assert "web ×4" in out and re.search(r"800m +2 +4 ", out) and "db-0" in out


def _block(key, natural, chart=False, optional=False):
    return Block(key, lambda w, h: "", natural, min=5 if chart else 2,
                 max=14 if chart else 0, optional=optional)


def test_pack_shrinks_charts_then_drops_optional_blocks():
    side = [_block("cpu", 9, chart=True), _block("mem", 9, chart=True),
            _block("status", 4), _block("buckets", 6, optional=True)]
    cols = pack(side, 1, 16)
    placed = {b.key: h for b, h in cols[0]}
    assert "buckets" not in placed
    assert placed["status"] == 4
    assert placed["cpu"] >= 5 and placed["mem"] >= 5
    assert sum(placed.values()) <= 16


def test_pack_grows_charts_into_spare_room_and_spills_into_next_column():
    side = [_block("cpu", 9, chart=True), _block("mem", 9, chart=True), _block("status", 4)]
    one = {b.key: h for b, h in pack(side, 1, 40)[0]}
    assert one["cpu"] == 14 and one["mem"] == 14
    two = pack(side, 2, 20)
    assert two[0] and two[1]
    assert all(sum(h for _, h in c) <= 20 for c in two)


def test_choose_layout_narrow_and_wide():
    assert choose_layout(130, 40, 40, 25, 60, 20) is None
    one = choose_layout(200, 55, 40, 25, 60, 20)
    assert (one.side_cols, one.pod_cols) == (1, 1)
    wide = choose_layout(400, 85, 40, 25, 60, 20)
    assert wide.pod_cols == 2 and wide.side_cols == 1
    assert wide.pod_rows * wide.pod_cols >= 40   # nothing folded when it fits


def test_choose_layout_folds_replicas_before_overflowing():
    lay = choose_layout(200, 30, 40, 20, 30, 20)
    assert lay.group and lay.pod_rows + 1 <= 30


def test_columns_hold_still_and_step_left():
    # A value per minute, changing every minute: every column must keep its value
    # as the clock moves within a column, and move one column left after one.
    series = [(NOW - 3600 + i * 60, float(i % 7)) for i in range(61)]
    step = 3600 / 60
    a = columns(series, now=NOW, span=3600, cols=60)
    assert columns(series, now=NOW + step * 0.6, span=3600, cols=60) == a
    later = columns(series, now=NOW + step, span=3600, cols=60)
    assert later[:-2] == a[1:-1]


def test_columns_shorter_than_samples_repeat_them():
    series = [(NOW - 600 + i * 60, float(i)) for i in range(11)]
    cols = columns(series, now=NOW, span=300, cols=20)  # 15s columns, 60s samples
    known = [v for v in cols if v is not None]
    assert known == sorted(known) and len(set(known)) <= 6  # a staircase, in order


def test_parts_sampled_a_second_apart_add_up():
    # Node rx and tx are sampled a second apart: summing must not zig-zag
    # between "rx only" and "tx only".
    rx = [(NOW - 600 + i * 60 + 10, 100.0) for i in range(10)]
    tx = [(NOW - 600 + i * 60 + 11, 50.0) for i in range(10)]
    total = _sum_series([rx, tx])
    assert {v for _, v in total} == {150.0}
    late = _sum_series([rx, tx[:-1]])  # tx's newest not in yet: not a dip
    assert {v for _, v in late} == {150.0} and len(late) == 9


def test_nice_scale():
    assert [nice_ceil(v) for v in (0.7, 1.3, 2.1, 3, 740_000)] == [1, 2, 2.5, 5, 1_000_000]
    assert nice_ceil(700_000, binary=True) == 2 ** 20   # 1.0M of bytes, not 977K


def test_sorting_pods():
    pods = [PodInfo(n, "Running", 1, 1, r, namespace="ls", created=iso(NOW - age))
            for n, r, age in (("a-0", 0, 300), ("b-0", 5, 60), ("c-0", 1, 900))]
    metrics = PodHistory(cpu={("ls", "a-0"): [(iso(NOW), 0.5)], ("ls", "b-0"): [(iso(NOW), 0.1)]},
                         memory={})
    rows = _rows(pods, metrics, False)

    def names(sort):
        return [r.first.name[0] for r in sort_rows(rows, sort)]
    assert names(Sort("cpu")) == ["a", "b", "c"]          # c has no data: last either way
    assert names(Sort("cpu", True)) == ["b", "a", "c"]
    assert names(Sort("restarts")) == ["b", "c", "a"]
    assert names(Sort("age")) == ["b", "a", "c"]          # newest first
    assert names(Sort("name", True)) == ["c", "b", "a"]
    s = sort_action(Sort(), "sort:cpu")
    assert s == Sort("cpu") and sort_action(s, "sort:cpu") == Sort("cpu", True)
    assert sort_action(Sort(), "sort:next") == Sort("cpu")


def test_range_cycles_through_every_range():
    seen, span = [], RANGES[0]
    for _ in RANGES:
        span = range_action(span, "range:next")
        seen.append(span)
    assert sorted(seen) == sorted(RANGES) and span == RANGES[0]
    assert range_action(RANGES[0], "range:prev") == RANGES[-1]


def test_logbook_counts_start_where_reading_was_complete():
    book = LogBook()
    book.covered_from = NOW - 600
    book.add([entry(json={"method": "GET", "path": "/x", "status": 200}, t=NOW - 300)])
    events, _ = book.rates(NOW)
    assert events[0][0] >= NOW - 600       # nothing before what was read in full
    assert sum(v for _, v in events) == 2  # one line in a 30s bucket: 2 a minute


def test_errors_over_a_full_area_keep_the_area_color_beneath():
    lines = [(NOW - 600 + i * 60, 1000.0) for i in range(11)]
    errs = [(t, 30.0) for t, _ in lines]
    c = Console(record=True, width=40, height=5, color_system="truecolor")
    c.print(TimeChart(lines, now=NOW, span=600, full=None, height=5, unit=str, overlay=errs),
            end="")
    bottom = [seg for seg in c._record_buffer if seg.text in "▁▂▃▄▅▆▇" and seg.style
              and seg.style.color and seg.style.color.name == FAIL.lower()]
    assert bottom and all(seg.style.bgcolor is not None for seg in bottom)
    # full cells are painted background, not █, so rows meet without a seam
    assert not any("█" in seg.text for seg in c._record_buffer)
    assert any(seg.text == " " and seg.style and seg.style.bgcolor for seg in c._record_buffer)


def test_long_pod_names_are_shown_whole_when_there_is_room():
    name = "agent-production-0a1b2-3c4d5e6f7a8b9c0d1e2f3a4b5c6d7e8f9a0bcd12q"
    pods = [PodInfo(name, "Running", 1, 1, 0, namespace="ls", cpu_request=1.0, cpu_limit=1.0)]
    header, rows = pod_lines(pods, None, None, NOW, 200)
    assert "agent-production-0a1b2-3c4d5e6f7a8b9c0d1e2f3a4b5c6d7e8f9a0b" in rows[0].plain
    lo, hi = pod_widths(name_width(_rows(pods, None, False)))
    assert lo < 200 < hi


def test_new_nodes_are_marked():
    nodes = [NodeInfo("pool-a-1", True, 8.0, 2**34, created=iso(NOW - 240)),
             NodeInfo("pool-a-2", True, 8.0, 2**34, created=iso(NOW - 86400))]
    out = "\n".join(lines_of(_node_block(nodes, NOW, 3600).draw(64, 4), width=64))
    assert "new  4m" in out and out.count("new") == 1


def test_node_names_drop_a_shared_domain_but_keep_short_names_whole():
    nodes = [NodeInfo("ip-10-0-11-101.us-west-2.compute.internal", True, 8.0, 2**34),
             NodeInfo("ip-10-0-2-202.us-west-2.compute.internal", True, 8.0, 2**34)]
    out = "\n".join(lines_of(_node_block(nodes, NOW, 3600).draw(64, 4), width=64))
    assert "ip-10-0-11-101 " in out and "ip-10-0-2-202 " in out and "internal" not in out


def test_blocks_under_the_pods_keep_room_and_each_section_scrolls():
    from smithtop.cloud.base import EventInfo
    from smithtop.glance import View
    pods = [PodInfo(f"svc{i:02d}-0", "Running", 1, 1, 0, namespace="ls") for i in range(60)]
    events = [EventInfo(iso(NOW - i), f"pod/x{i}", "BackOff", f"warning {i}")
              for i in range(30)]
    results = {"k8s_pods": PanelResult("ok", {"pods": pods}),
               "k8s_events": PanelResult("ok", events)}
    view = View()
    rows = lines_of(GlancePage(results, NOW, view=view), width=200, height=40)
    out = "\n".join(rows)
    assert "WARNING EVENTS 30 total · kept ~1h · showing 1-5 ↓25  Tab to scroll" in out
    assert "warning 0" in out and "warning 4" in out and "warning 5" not in out  # 5 at once
    assert "PODS 1-" in out and "of 60" in out
    assert view.sections[-2:] == ["pods", "events"]
    assert out.index("LANGSMITH") < out.index("WARNING EVENTS")    # LangSmith comes first
    # With room, side by side: LangSmith on the left, events on the right of the same lines.
    assert any("LANGSMITH" in r and "WARNING EVENTS" in r for r in rows)
    narrow = "\n".join(lines_of(GlancePage(results, NOW, view=View()), width=120, height=40))
    assert not any("LANGSMITH" in r and "WARNING EVENTS" in r for r in narrow.splitlines())
    first = next(r for r in rows if "svc00-0" in r)

    view.act("scroll:down")                             # the pods have focus first
    out = "\n".join(lines_of(GlancePage(results, NOW, view=view), width=200, height=40))
    assert "svc00-0" not in out and "svc01-0" in out and first

    view.act("focus:next")
    view.act("scroll:end")
    out = "\n".join(lines_of(GlancePage(results, NOW, view=view), width=200, height=40))
    assert "warning 29" in out and " WARNING EVENTS " in out and "↑" in out
    assert "Tab, then ↑/↓ to scroll" in out             # the pods no longer have focus
    view.act("scroll:home")
    assert view.offsets["events"] == 0


def test_view_keeps_offsets_within_what_can_scroll():
    from smithtop.glance import View
    v = View()
    assert v.act("scroll:down") and v.offsets == {}     # nothing scrollable yet
    v.record("pods", 5, 10)
    v.act("scroll:pgdn")
    assert v.offsets["pods"] == 5                       # a page (9) clamps to the end
    v.record("events", 3, 4)
    v.act("focus:prev")
    assert v.current() == "events"
    w = View()
    w.record("status", 2, 5)
    w.record("pods", 9, 20)
    assert w.current() == "pods"                        # pods get the keys first
    assert not v.act("next")                            # tab switching isn't scrolling


def test_window_pick_reads_nothing_until_enter():
    from smithtop.glance import WindowPick
    w = WindowPick()
    assert w.act("sort:cpu") == ""                       # other keys aren't its
    assert w.act("window:pick") == "held" and (w.applied, w.pending) == (60, 360)
    assert w.act("right") == "held" and w.pending == 1440
    assert w.act("left") == "held" and w.pending == 360
    assert w.act("esc") == "held" and (w.applied, w.pending) == (60, None)
    assert w.act("right") == ""                          # arrows are free again
    for _ in range(3):
        w.act("window:pick")
    assert w.act("enter") == "apply" and (w.applied, w.pending) == (10080, None)
    for _ in range(4):
        w.act("window:pick")
    assert w.act("enter") == "held"                      # back where it was: no new read
    assert WindowPick(30).act("window:pick") == "held"   # a connection's own 30m steps to 1h


def _page_rows(pods, roles_results=None, w=120, h=10, cols=2):
    page = GlancePage({"k8s_pods": PanelResult("ok", {"pods": pods}), **(roles_results or {})}, NOW)
    c = Console(width=w, color_system=None)
    segs = page._pods(c, c.options, w, h, cols, False, {"pods": pods}, pods, None, None)
    return ["".join(s.text for s in line) for line in segs]


def test_two_column_pod_list_shows_every_pod_when_it_fits():
    # 9 pods in 2 columns at h=10 take 5 lines each; indexing by the 8 lines
    # of room dropped pods 5-7.
    pods = [PodInfo(f"svc{i}-0", "Running", 1, 1, 0, namespace="ls") for i in range(9)]
    out = "\n".join(_page_rows(pods))
    for i in range(9):
        assert f"svc{i}-0" in out


def test_crashlooping_new_pod_in_a_rollout_counts_as_failing(monkeypatch):
    from smithtop import glance
    old = PodInfo("web-aaaaaaaaaa-aaaaa", "Running", 1, 1, 0, namespace="ls")
    new = PodInfo("web-bbbbbbbbbb-bbbbb", "Running", 0, 1, 3, namespace="ls",
                  reason="CrashLoopBackOff")
    pulling = PodInfo("web-bbbbbbbbbb-ccccc", "Pending", 0, 1, 0, namespace="ls",
                      reason="ContainerCreating")
    roles = {("ls", old.name): "old", ("ls", new.name): "new", ("ls", pulling.name): "new"}
    monkeypatch.setattr(glance, "_roles", lambda results, now=None: roles)
    results = {"k8s_pods": PanelResult("ok", {"pods": [old, new, pulling]})}
    text = "\n".join(t.plain for t in glance.summary_lines(results, NOW, False, False))
    assert "1 failing" in text and "2 in rollout" in text  # the crasher is not "in rollout"
    assert glance._glyph(new, "new").plain == "✖"
    assert glance._glyph(pulling, "new").plain == "◌"


def test_run_errors_say_they_are_only_the_latest_page():
    pods = [PodInfo("a-0", "Running", 1, 1, 0, namespace="ls")]
    errs = [{"start_time": iso(NOW - 5), "name": "[/INST] step", "error_preview": "boom"}]
    results = {"k8s_pods": PanelResult("ok", {"pods": pods}),
               "ls_errors": PanelResult("ok", errs),
               "ls_activity": PanelResult("ok", {"minutes": 60})}
    out = "\n".join(lines_of(GlancePage(results, NOW), width=200, height=40))
    assert "RUN ERRORS latest 1 in the last 1h" in out and "[/INST] step" in out
