"""The LangSmith tab: SmithDB and LangSmith health as a grid of boxes, every row a catalog signal
or dashboard panel with its trend, its value judged against the catalog's own levels and, when
the chart's alert for it is firing, that alert's name in red; the workspace below the grid.

smithtop writes no PromQL and no threshold here. What it decides is which catalog tabs show
(SHOWN), which dashboard panels lead which section (TRENDS) and how the boxes are laid out.
Which components an install has is learned from the catalog's own queries: a signal that
returns series is evidence for the components it `needs`, and a signal whose components have no
evidence is left out rather than shown as an empty row. A query Prometheus would not run is "no
data" on its row, never a healthy zero.
"""

from __future__ import annotations

import io
import re
import time
from collections.abc import Callable
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
from typing import Any

from rich.console import Console, RenderableType
from rich.segment import Segment
from rich.text import Text

from . import catalog, health, vitals
from .kube import Discovery
from .langsmith import (
    FeedbackPanel,
    HealthPanel,
    InstanceHealthPanel,
    ProjectsPanel,
    SlowestRunsPanel,
    UsageLimitsPanel,
    WorkspacePanel,
)
from .panel import Lines, Panel, PanelResult, box
from .prometheus import PrometheusClient
from .theme import ACCENT, BOLD_FAIL, BOLD_WARN, FAIL, G_FAIL, G_WARN, KEY, LABEL, OK, WARN
from .vitals import Alert, Points

SHOWN = ("Write path", "Read path", "Compaction", "Stores", "Agents", "Egress")  # Resources and Scaling: tab 2
# The Overview tab's trend panels, each leading the section it belongs to:
# (tab, section, label, dashboard panel, which of its queries).
TRENDS = (("Write path", "Ingest queues", "arriving", "Work arriving and work written", 0),
          ("Write path", "Ingest queues", "written", "Work arriving and work written", 1),
          ("Read path", "Queries", "queries", "Queries per second", 0))
SPLIT_OVER = 8      # a tab with more rows than this is drawn as one box per catalog section
LABEL_MAX = 24
WORKERS = 8
GAP = 1
NO_DATA = "no data"
HINT = ("LangSmith and SmithDB health needs the cluster's Prometheus (the chart's observability "
        "example) or an instance admin API key")

# What a missing feature would show, for the boxes drawn in its place when placeholders are on.
PROMETHEUS_SHOWS = ("write and read paths, compaction, stores, agents and egress, judged by the "
                    "chart's levels and alerts")
ADMIN_SHOWS = "ingest, trace reads, the ingest queue, SmithDB, Postgres and Redis, install-wide"
PLACEHOLDER_MIN = 30  # narrowest a placeholder beside another box is drawn; below it goes under

# Workspace boxes below the grid, in order: (panel key, box title, the panel class that draws it).
WORKSPACE: tuple[tuple[str, str, type[Panel]], ...] = (
    ("ls_health", "HEALTH", HealthPanel),
    ("ls_projects", "PROJECTS", ProjectsPanel),
    ("ls_slow", "SLOWEST RUNS", SlowestRunsPanel),
    ("ls_feedback", "FEEDBACK", FeedbackPanel),
    ("ls_workspace", "WORKSPACE", WorkspacePanel),
    ("ls_limits", "USAGE LIMITS", UsageLimitsPanel),
    ("ls_instance", "INSTANCE HEALTH", InstanceHealthPanel),
)

STATE_WORD = {"crit": BOLD_FAIL, "warn": BOLD_WARN, "ok": OK, "": LABEL}
STATE_LEVEL = {"crit": "fail", "warn": "warn", "ok": "ok", "": "ok"}


# ------------------------------------------------------------------ reading

@dataclass
class DeepRow:
    label: str
    trend: Points
    value: str
    state: str   # crit, warn, ok (judged against levels) or "" (the catalog gives it none)
    word: str    # what follows the value: ok, crit 30m, or the firing alert


@dataclass
class Section:
    tab: str
    name: str
    rows: list[DeepRow]

    @property
    def state(self) -> str:
        states = {r.state for r in self.rows}
        return "crit" if "crit" in states else "warn" if "warn" in states else "ok"


@dataclass
class Deep:
    sections: list[Section]
    alerts: list[Alert] | None   # None: the rules could not be read
    now: float
    where: str = ""


@dataclass(frozen=True)
class Meta:
    """What catalog.Signal does not carry: where a signal sits and what it needs."""
    signal: catalog.Signal
    tab: str
    section: str
    needs: tuple[str, ...]
    alert: str


def _meta() -> list[Meta]:
    return [Meta(catalog.signal(s["id"]), s["tab"], s["section"], tuple(s["needs"]),
                 (s.get("alert") or "").removeprefix("LangSmith"))
            for s in catalog._load("signals.json")["signals"] if s["tab"] in SHOWN]


# Shorter than the catalog's titles, which are sentences for a dashboard; a signal without one
# (a chart refresh added it) falls back to its title up to the colon.
LABELS = {
    "runs-lost": "runs lost", "redis-evictions": "runs evicted", "feedback-lost": "feedback lost",
    "ingest-api-errors": "ingest 5xx", "ingest-api-latency": "ingest p99",
    "redis-memory": "redis memory", "redis-hours-to-full": "redis full in",
    "redis-cpu": "redis cpu", "redis-client-errors": "redis errors",
    "backlog-age": "oldest task", "backlog-retries": "retrying",
    "feedback-backlog-age": "oldest feedback", "smithdb-write-failures": "write failures",
    "slow-writes": "write p50", "object-store-latency": "object store",
    "segments-not-draining": "segments", "api-errors": "api 5xx", "query-failures": "failures",
    "slow-queries": "p95", "reads-refused": "refused", "admission-rejections": "rejected",
    "compaction-backlog": "pending", "compaction-oldest-age": "oldest", "compaction-stopped": "stopped",
    "compaction-failures": "failures", "compaction-workers-saturated": "workers busy",
    "compaction-skipped-capacity": "skipped", "clickhouse-parts": "ch parts",
    "metastore-connections": "connections", "metastore-cpu": "postgres cpu",
    "volume-used": "fullest volume", "object-store-errors": "store errors",
    "agent-run-wait": "run wait p95", "agent-workers-busy": "workers busy",
    "agent-api-errors": "api 5xx", "agent-db-errors": "db errors",
    "licence-check-failing": "licence check", "usage-reports-failing": "usage reports",
    "engine-licence-rejected": "licence refused", "tool-call-errors": "tool 5xx",
    "certificate-expiry": "cert expires in",
}


def _label(sig: catalog.Signal) -> str:
    return LABELS.get(sig.id) or re.sub(r"\s*\(.*?\)", "", sig.title.split(":")[0])


def _bound(sig: catalog.Signal, level: str) -> str:
    bound = sig.crit if level == "crit" else sig.warn
    return f"{level} {'<' if sig.below else ''}{vitals.show(sig, bound)}" if bound is not None else level


def _judge(m: Meta, points: Points | None, failed: bool, alerts: list[Alert]) -> DeepRow:
    sig = m.signal
    last = points[-1][1] if points else None
    if last is None and sig.zero_when_absent and not failed:
        last = 0.0
    mine = [a for a in alerts if a.signal == sig.id]
    worst = next((a for a in mine if a.level == "crit"), mine[0] if mine else None)
    level = sig.level(last) if last is not None else ""
    judged = sig.warn is not None or sig.crit is not None
    state = worst.level if worst else level or ("ok" if judged and last is not None else "")
    if worst:
        glyph = G_FAIL if worst.level == "crit" else G_WARN
        word = f"{glyph} {m.alert or worst.name}"
    elif level:
        word = _bound(sig, level)
    else:
        word = "ok" if state == "ok" else ""
    if last is None:
        return DeepRow(_label(sig), [], NO_DATA, state, word)
    return DeepRow(_label(sig), points or [], vitals.show(sig, last), state, word)


def read(client: PrometheusClient, namespaces: list[str], now: float | None = None) -> Deep:
    """The tab's sections from client. Raises NoAccess or NotAvailable when it cannot be read at all."""
    now = time.time() if now is None else now
    metas = _meta()
    jobs: dict[str, tuple[str, Callable[[list[float]], float]]] = {
        m.signal.id: (catalog.signal_query(m.signal.id, namespaces), max) for m in metas}
    for i, (*_, panel, idx) in enumerate(TRENDS):
        jobs[f"trend/{i}"] = (catalog.panel_queries(panel, namespaces)[idx], sum)
    with ThreadPoolExecutor(max_workers=WORKERS) as pool:
        futures = {k: pool.submit(vitals.fetch, client, expr, now, how) for k, (expr, how) in jobs.items()}
        pending = pool.submit(vitals.alerts, client)
        got = {k: f.result() for k, f in futures.items()}
    found = pending.result()
    firing = found or []

    evidence = {need for m in metas if got[m.signal.id].points for need in m.needs}
    shown = {a.signal for a in firing}
    by_section: dict[tuple[str, str], list[DeepRow]] = {}
    for m in metas:
        f = got[m.signal.id]
        if not (f.points or m.signal.id in shown or set(m.needs) <= evidence):
            continue  # a component this install does not run
        by_section.setdefault((m.tab, m.section), []).append(_judge(m, f.points, f.failed, firing))
    for i, (tab, section, label, *_rest) in enumerate(TRENDS):
        if (points := got[f"trend/{i}"].points) and (tab, section) in by_section:
            led = sum(1 for t in TRENDS[:i] if t[:2] == (tab, section) and got[f"trend/{TRENDS.index(t)}"].points)
            by_section[(tab, section)].insert(
                led, DeepRow(label, points, health.per_second(points[-1][1]), "", ""))
    return Deep([Section(t, n, rows) for (t, n), rows in by_section.items()], found, now, client.where)


class LangSmithDeepPanel(Panel):
    """SmithDB and LangSmith health from the cluster's Prometheus, with the chart's alerts over it."""

    # LangSmith, not cloud: the Cluster tab lists every cloud panel Glance leaves out, and
    # this one is tab 3's.
    key, title, group = "ls_deep", "LangSmith and SmithDB", "langsmith"
    needs = "get services/proxy on the cluster's Prometheus Service (optional)"
    interval = 30.0
    optional = True

    def __init__(self, adapter: Any, discovery: Discovery, clock: Callable[[], float] = time.time):
        self.adapter, self.discovery, self.clock = adapter, discovery, clock

    def fetch(self) -> Deep:
        return read(self.adapter.prometheus(), self.discovery.get().namespaces, self.clock())

    def render(self, data: Deep) -> RenderableType:
        return Lines(_grid(data, 100, 1000)[0])


# ------------------------------------------------------------------ drawing

def _console(width: int) -> Console:
    return Console(width=width, file=io.StringIO(), force_terminal=True, color_system="truecolor",
                   legacy_windows=False)


def _lines(thing: RenderableType, width: int) -> list[list[Segment]]:
    c = _console(width)
    return c.render_lines(thing, c.options.update(width=width, height=None), pad=True)


def _box(title: str, rows: list[list[Segment]], width: int, level: str = "ok",
         extra: Text | str = "") -> list[list[Segment]]:
    return _lines(box(title, Lines(rows), level, extra), width)


def _row_lines(rows: list[DeepRow], inner: int, now: float) -> list[list[Segment]]:
    label_w = min(LABEL_MAX, max(len(r.label) for r in rows))
    value_w = max(len(r.value) for r in rows)
    spark = 10 if inner >= 48 else 8 if inner >= 38 else 0
    out = []
    for r in rows:
        t = Text(no_wrap=True, overflow="ellipsis")
        t.append(f"{r.label[:label_w]:<{label_w}}", style=vitals.STATE_LABEL.get(r.state, LABEL))
        t.append("  ")
        if spark:
            t.append_text(health.spark_line(r.trend, now=now, span=vitals.MINUTES * 60, width=spark,
                                            color=vitals.STATE_TREND.get(r.state, LABEL))
                          if len(r.trend) > 1 else Text(" " * spark))
            t.append("  ")
        t.append(f"{r.value:>{value_w}}", style=LABEL if r.value == NO_DATA else "bold")
        if r.word:
            t.append("  ")
            t.append(r.word, style=STATE_WORD[r.state if r.word != "ok" else "ok"])
        out.append(_lines(t, inner)[0])
    return out


def _boxes(deep: Deep, width: int) -> list[tuple[str, str, list[list[Segment]]]]:
    """(title, level, drawn lines) per box, in catalog order: a tab is one box, or one per
    section when it has many rows."""
    by_tab: dict[str, list[Section]] = {}
    for s in deep.sections:
        by_tab.setdefault(s.tab, []).append(s)
    out = []
    for tab, sections in by_tab.items():
        many = sum(len(s.rows) for s in sections) > SPLIT_OVER
        groups = [([s], f"{tab} · {s.name}") for s in sections] if many else [(sections, tab)]
        for part, title in groups:
            rows = [r for s in part for r in s.rows]
            level = STATE_LEVEL[max((s.state for s in part), key=("ok", "warn", "crit").index)]
            # A box with only a pending or warning alert said "1 firing".
            firing = sum(1 for r in rows if r.word[:1] == G_FAIL)
            warning = sum(1 for r in rows if r.word[:1] == G_WARN)
            note = Text()
            if firing:
                note.append(f"{firing} firing", style=BOLD_FAIL)
            if warning:
                note.append(f"{' · ' if firing else ''}{warning} warning", style=BOLD_WARN)
            lines = _box(title.upper(), _row_lines(rows, width - 4, deep.now), width, level,
                         note if firing or warning else "")
            out.append((title.upper(), level, lines))
    return out


def _columns(width: int) -> tuple[int, int]:
    """(columns, each column's width): 1 below 140, 2 from 140, 3 from 200."""
    k = 3 if width >= 200 else 2 if width >= 140 else 1
    return k, (width - (k - 1) * GAP) // k


def _stack(heights: list[int], k: int) -> list[list[int]]:
    """Box indexes into k columns, each box to the shortest column so far, in order."""
    cols: list[list[int]] = [[] for _ in range(k)]
    tall = [0] * k
    for i, h in enumerate(heights):
        c = min(range(k), key=tall.__getitem__)
        cols[c].append(i)
        tall[c] += h
    return cols


def _join(columns: list[list[list[Segment]]], col_w: int, width: int) -> list[list[Segment]]:
    """Columns of drawn lines side by side."""
    height = max((len(c) for c in columns), default=0)
    blank = [Segment(" " * col_w)]
    out = []
    for y in range(height):
        row: list[Segment] = []
        for c, lines in enumerate(columns):
            row += [Segment(" " * GAP)] if c else []
            row += lines[y] if y < len(lines) else blank
        out.append(row)
    return out


def _note(text: str, width: int) -> list[Segment]:
    return _lines(Text(text, style=LABEL, no_wrap=True, overflow="ellipsis"), width)[0]


def _beside(left: list[list[Segment]], right: list[list[Segment]], left_w: int
            ) -> list[list[Segment]]:
    """Two blocks of drawn lines side by side, GAP apart; left is left_w wide."""
    out = []
    for y in range(max(len(left), len(right))):
        row = left[y] if y < len(left) else [Segment(" " * left_w)]
        out.append(row + [Segment(" " * GAP)] + (right[y] if y < len(right) else []))
    return out


@dataclass
class Missing:
    """A feature the tab cannot show: why, what it would show and how to add it."""
    title: str
    short: str  # its name in the one-column box
    why: str
    shows: str
    how: str


def _no_prometheus(deep: PanelResult | None) -> Missing:
    how = ("install the chart's observability example, or a Prometheus behind services/proxy "
           "(OpenShift: user workload monitoring)")
    if deep is None:
        why = "this connection does not read Prometheus"
    elif deep.ok:
        why = ("Prometheus answers, but has none of LangSmith's ingest or query metrics"
               if deep.data.sections else
               "Prometheus has none of the chart's LangSmith or SmithDB metrics")
        how = "scrape LangSmith: the chart's observability settings (OpenShift: user workload monitoring)"
    else:
        why = deep.message or deep.status
        if deep.status == "no access":
            how = "a role that can get services/proxy on the Prometheus Service"
    title = ("PROMETHEUS · NO LANGSMITH METRICS" if deep is not None and deep.ok
             else "PROMETHEUS · NOT CONNECTED")
    return Missing(title, "prometheus", why, PROMETHEUS_SHOWS, how)


def _no_admin(admin: PanelResult | None) -> Missing:
    how = "press K and paste an instance admin's API key"
    if admin is None:
        why = "this connection does not read the instance admin API"
    elif admin.ok:
        why = "the admin API has no health series yet"
        how = "wait a minute: the install records them every minute"
    else:
        why = (admin.message or admin.status).removeprefix("optional: ")
        if admin.status == "unavailable":
            how = "a self-hosted LangSmith version with the instance health API"
    return Missing("INSTANCE · ADMIN API · NO KEY", "admin key", why, ADMIN_SHOWS, how)


_HIDE = Text.assemble(("p", KEY), (" hides these boxes", LABEL))


def _placeholder(m: Missing, width: int, height: int | None = None) -> list[list[Segment]]:
    """A muted box where a missing feature would be: why, what it would show and how to add it.
    With height, exactly that many lines: the "p hides" line goes first when it is short."""
    inner = width - 4
    rows: list[list[Segment]] = []
    for word, text in (("", m.why), ("shows ", m.shows), ("add ", m.how)):
        rows += _lines(Text.assemble((word, ACCENT), (text, LABEL)), inner)
    hide = _lines(_HIDE, inner)
    if height is None:
        rows += hide
    else:
        body = max(height - 2, 1)
        rows = rows + hide if len(rows) < body else rows[:body]
        rows += [_lines(Text(""), inner)[0]] * (body - len(rows))
    return _box(m.title, rows, width, "off")


def _placeholder_short(missing: list[Missing], width: int) -> list[list[Segment]]:
    """One box for the missing features where one column is all there is: a line or two each."""
    inner = width - 4
    rows: list[list[Segment]] = []
    for m in missing:
        rows += _lines(Text.assemble((m.short + "  ", ACCENT),
                                     (m.why, LABEL), ("  add ", ACCENT), (m.how, LABEL)), inner)
    return _box("NOT CONNECTED", rows + _lines(_HIDE, inner), width, "off")


def _missing_band(missing: list[Missing], width: int) -> list[list[Segment]]:
    """A placeholder for each missing feature, side by side and of one height when two columns
    fit, else one short box."""
    if _columns(width)[0] == 1:
        return _placeholder_short(missing, width)
    left_w = (width - GAP) // 2
    widths = (left_w, width - GAP - left_w)
    tall = max(len(_placeholder(m, w)) for m, w in zip(missing, widths, strict=True))
    left, right = (_placeholder(m, w, tall) for m, w in zip(missing, widths, strict=True))
    return _beside(left, right, left_w)


# Tabs whose rows only LangSmith's own metrics answer: without them Prometheus is not scraping it.
SCRAPED = ("Write path", "Read path")


def _missing(deep: PanelResult, admin: PanelResult | None) -> list[Missing]:
    """With a grid drawn: what is missing beside it, LangSmith's metrics and the admin API."""
    out = []
    if not any(sec.tab in SCRAPED for sec in deep.data.sections):
        out.append(_no_prometheus(deep))
    if admin is None or not admin.ok or not admin.data.points:
        out.append(_no_admin(admin))
    return out


def _grid_beside(deep: Deep, missing: list[Missing], width: int, height: int
                 ) -> list[list[Segment]] | None:
    """A grid of fewer boxes than columns, the free columns holding placeholders, or None
    when the grid fills its columns or the band would not fit height."""
    k, col_w = _columns(width)
    boxes = _boxes(deep, col_w)
    free = k - len(boxes)
    if not missing or free < 1:
        return None
    missing = missing[:free]
    tall = max([len(b[2]) for b in boxes] + [len(_placeholder(m, col_w)) for m in missing])
    if tall > height:
        return None
    return _join([b[2] for b in boxes] + [_placeholder(m, col_w, tall) for m in missing],
                 col_w, width)


def _grid(deep: Deep, width: int, height: int) -> tuple[list[list[Segment]], int]:
    """The boxes in columns and at most height lines, the healthiest boxes the first to go; what does
    not fit is named in one line. Also the height it would take with room to spare."""
    k, col_w = _columns(width)
    boxes = _boxes(deep, col_w)
    natural = max((sum(len(boxes[i][2]) for i in c) for c in _stack([len(b[2]) for b in boxes], k)),
                  default=0)
    keep = list(range(len(boxes)))
    dropped: list[str] = []

    def tall() -> int:
        cols = _stack([len(boxes[i][2]) for i in keep], k)
        return max((sum(len(boxes[keep[j]][2]) for j in c) for c in cols), default=0)
    room = height
    while keep and tall() > room:
        room = height - 1  # one line is the note
        gone = min(reversed(keep), key=lambda i: ("fail", "warn", "ok").index(boxes[i][1]) * -1)
        keep.remove(gone)
        dropped.append(boxes[gone][0])
    cols = _stack([len(boxes[i][2]) for i in keep], k)
    lines = _join([[ln for j in c for ln in boxes[keep[j]][2]] for c in cols], col_w, width)
    if dropped:
        lines.append(_note(f"{len(dropped)} more boxes do not fit, taller terminal shows them: "
                           + ", ".join(reversed(dropped)), width))
    return lines, natural


def _workspace(results: dict[str, PanelResult], width: int, height: int, skip: set[str]
               ) -> list[list[Segment]]:
    """The workspace panels' own renders in boxes, their bodies cut evenly to fit height."""
    k, col_w = _columns(width)
    inner = col_w - 4
    items: list[tuple[str, list[list[Segment]]]] = []
    for key, title, cls in WORKSPACE:
        r = results.get(key)
        if key in skip or (cls.optional and (r is None or not r.ok)):
            continue
        if r is None:  # not registered here, or not answered yet
            continue
        if not r.ok:
            body = Text(f"{r.status}: {r.message}" if r.message else r.status, style=WARN)
        else:
            try:  # these renders hold no state of their own, and results come without their panels
                body = cls.render(object.__new__(cls), r.data)
            except Exception as e:  # a render bug stays in its box
                body = Text(f"render error: {type(e).__name__}: {e}"[:200], style=FAIL)
        items.append((title, _lines(body, inner)))
    if not items:
        return []
    cols = _stack([len(b) + 2 for _, b in items], k)
    keep = [len(b) for _, b in items]  # body rows drawn per box

    def tall(c: list[int]) -> int:
        return sum(keep[i] + 2 + (keep[i] < len(items[i][1])) for i in c)
    for c in cols:
        while tall(c) > height:
            can = [i for i in c if keep[i] > 1]
            if not can:
                break
            keep[max(can, key=lambda i: keep[i])] -= 1
    drawn = []
    for c in cols:
        stack: list[list[Segment]] = []
        for i in c:
            title, body_rows = items[i]
            shown = body_rows[:keep[i]]
            if keep[i] < len(body_rows):
                shown.append(_lines(Text(f"… {len(body_rows) - keep[i]} more rows", style=LABEL),
                                    inner)[0])
            stack += _box(title, shown, col_w)
        drawn.append(stack[:height])
    return _join(drawn, col_w, width)


def render_langsmith(results: dict[str, PanelResult], width: int, height: int,
                     placeholders: bool = False) -> RenderableType:
    """The tab's body in at most height lines and width columns.

    placeholders: a missing Prometheus or admin key gets a box saying what it would show and
    how to add it. Off, the layout is the one without them."""
    deep = results.get("ls_deep")
    lines: list[list[Segment]] = []
    admin = results.get("ls_instance")
    used_admin = False
    beside = None
    if placeholders and deep is not None and deep.ok and deep.data.sections:
        beside = _grid_beside(deep.data, _missing(deep, admin), width,
                              max(height - min(max(8, height // 3), height), 1)
                              - (deep.data.alerts is None))
    if beside is not None:
        lines += beside
        if deep.data.alerts is None:
            lines.append(_note("the chart's alert rules could not be read: rows show values only, "
                               "a firing alert would not show", width))
    elif deep is not None and deep.ok and deep.data.sections:
        grid_room = height
        ws_floor = min(max(8, height // 3), height)
        natural = _grid(deep.data, width, 10_000)[1]
        grid_room = min(natural + (1 if deep.data.alerts is None else 0), max(height - ws_floor, 1))
        grid, _ = _grid(deep.data, width, grid_room - (deep.data.alerts is None))
        lines += grid
        if deep.data.alerts is None:
            lines.append(_note("the chart's alert rules could not be read: rows show values only, "
                               "a firing alert would not show", width))
    elif admin is not None and admin.ok and admin.data.points:
        used_admin = True
        k, col_w = _columns(width)
        rows = health.draw(health.rows(admin.data), now=time.time(), span=vitals.MINUTES * 60,
                           width=col_w - 4)
        admin_w = min(width, max(col_w, 60))
        drawn = _box("INSTANCE · ADMIN API", [_lines(t, col_w - 4)[0] for t in rows[:height - 2]],
                     admin_w)
        side = width - admin_w - GAP
        if placeholders and side >= PLACEHOLDER_MIN:
            drawn = _beside(drawn, _placeholder(_no_prometheus(deep), side, len(drawn)), admin_w)
        elif placeholders:
            drawn += _placeholder_short([_no_prometheus(deep)], width)
        lines += drawn
    elif placeholders:
        lines += _missing_band([_no_prometheus(deep), _no_admin(admin)], width)
    else:
        text = HINT
        if deep is not None and not deep.ok and deep.message:
            text += f" ({deep.message})"
        elif deep is not None and deep.ok:
            text = "Prometheus has none of the chart's LangSmith or SmithDB metrics: " \
                   "check the chart's observability settings"
        lines.append(_note(text, width))
    room = height - len(lines)
    if room >= 3:
        lines += _workspace(results, width, room, {"ls_instance"} if used_admin else set())
    elif any(k in results for k, *_ in WORKSPACE):
        lines.append(_note("workspace panels do not fit, taller terminal shows them", width))
    return Lines(lines[:height])
