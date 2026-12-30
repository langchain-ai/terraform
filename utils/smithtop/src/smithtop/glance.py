"""The glance page: the whole install on one screen.

  ┌ CPU chart ───────────┐┌ memory chart ─────────┐┌ summary ───────┐
  │ usage over time, with requests and limits     ││ nodes, pods,   │
  │ marked, against what the nodes can give       ││ LangSmith, ... │
  └──────────────────────┘└───────────────────────┘└────────────────┘
  every pod: state, CPU trend, CPU and memory used / requested / limit,
  network, restarts, age, and what it is doing (from its logs)
  the latest warning events

Everything shrinks to fit: columns drop out on narrow terminals, pods go into
two columns on wide ones, and what still doesn't fit is counted, not scrolled.
"""

from __future__ import annotations

import math
import re
import time
from collections.abc import Callable, Sequence
from dataclasses import dataclass, field
from datetime import UTC, datetime
from typing import Any

from rich.console import Console, ConsoleOptions, Group, RenderableType, RenderResult
from rich.segment import Segment
from rich.text import Text

from . import fmt, health
from .activity import Activity
from .charts import TimeChart, level_style, resource_bar, sample_step, spark
from .cloud.base import (
    STARTING_REASONS,
    ClusterResources,
    NodeInfo,
    PodHistory,
    PodInfo,
    ResourceHistory,
    Scaling,
    starting,
    unhealthy,
)
from .panel import Lines, PanelResult, box, retry_note
from .rollout import Rollout, describe, pod_roles, rollouts
from .theme import (
    ACCENT,
    BOLD_FAIL,
    BOLD_OK,
    BOLD_WARN,
    CHART_MEM,
    CHART_NET,
    CHIP,
    FAIL,
    FAINT,
    G_FAIL,
    G_OK,
    G_PENDING,
    HEAD,
    LABEL,
    LEVEL_GLYPH,
    LEVEL_STYLE,
    MARK_LIMIT,
    MARK_REQUEST,
    MARK_ROLLOUT,
    MARK_SCALE,
    OK,
    TAB_ON,
    WARN,
)

RANGES = (3600, 1800, 900, 300)  # seconds the glance page's charts can span (t cycles them)
SUMMARY_WIDTH = 42


def epoch_series(series: Sequence[tuple[str, float]]) -> list[tuple[float, float]]:
    out = []
    for t, v in series:
        dt = fmt.parse_time(t)
        if dt:
            out.append((dt.timestamp(), v))
    return out


# ------------------------------------------------------------------ cluster


def span_text(seconds: float) -> str:
    m = round(seconds / 60)
    return f"{m // 60}h" if m >= 60 and m % 60 == 0 else f"{m}m"


WINDOWS = (60, 360, 1440, 10080)  # minutes the LangSmith panels can read: 1h, 6h, 24h, 7d


@dataclass
class WindowPick:
    """The window the LangSmith panels read (runs, errors, instance health).

    A wide window is a big query, so changing it takes two keys: T chooses
    (and steps on; ←/→ too), which reads nothing, and Enter applies; Esc keeps
    the one applied."""
    applied: int = WINDOWS[0]
    pending: int | None = None

    def _step(self, by: int) -> int:
        at = self.pending if self.pending is not None else self.applied
        if at in WINDOWS:
            return WINDOWS[(WINDOWS.index(at) + by) % len(WINDOWS)]
        wider = [w for w in WINDOWS if w > at]
        return (wider[0] if wider else WINDOWS[0]) if by > 0 else (
            [w for w in WINDOWS if w < at] or [WINDOWS[-1]])[-1]

    def act(self, action: str) -> str:
        """"" when the action isn't the picker's, "held" when it only changed
        the choice, "apply" when Enter set a different window."""
        if action == "window:pick":
            self.pending = self._step(1)
            return "held"
        if self.pending is None:
            return ""
        if action in ("next", "right", "prev", "left"):
            self.pending = self._step(1 if action in ("next", "right") else -1)
            return "held"
        if action == "enter":
            changed, self.applied, self.pending = self.pending != self.applied, self.pending, None
            return "apply" if changed else "held"
        if action == "esc":
            self.pending = None
            return "held"
        return ""

    def chip(self, words: bool = True) -> Text:
        """The window as the header shows it; while choosing, what Enter would do."""
        t = Text(no_wrap=True)
        t.append("  LangSmith " if words else "  ", style=LABEL)
        if self.pending is None:
            t.append(f" {fmt.window(self.applied)} ", style=CHIP)
            t.append(" T", style=LABEL)
            return t
        t.append(f" {fmt.window(self.applied)} → {fmt.window(self.pending)} ",
                 style=TAB_ON)
        t.append(" Enter apply · Esc cancel" if words else " ⏎/Esc", style=HEAD)
        return t


def range_action(span: float, action: str) -> float:
    """range:next steps to the next shorter range (wrapping), range:prev back."""
    i = RANGES.index(span) if span in RANGES else 0
    if action == "range:next":
        return RANGES[(i + 1) % len(RANGES)]
    if action == "range:prev":
        return RANGES[(i - 1) % len(RANGES)]
    return span


def _chart_parts(h: ResourceHistory, full: float | None, show: Callable, now: float,
                 span: float, height: int, marks: Sequence[float | tuple[float, str]] = ()
                 ) -> tuple[Text, RenderableType, float | None]:
    """(what the title says, the chart, percent of the nodes' room in use)."""
    usage = epoch_series(h.usage)
    req = h.requests[-1][1] if h.requests else None
    lim = h.limits[-1][1] if h.limits else None
    used = usage[-1][1] if usage else None
    full = full or h.allocatable or lim or 0
    title = Text(no_wrap=True, overflow="ellipsis")
    pct = None
    if used is not None and full:
        pct = used / full * 100
        title.append(f"{pct:.0f}%", style="bold " + level_style(pct))
        title.append(f" {show(used)}/{show(full)}")
    else:
        title.append("no data", style=LABEL)
    if req is not None and full:
        title.append(f"  req {show(req)} {req / full * 100:.0f}%", style=MARK_REQUEST)
    if lim is not None and full:
        title.append(f"  lim {show(lim)} {lim / full * 100:.0f}%",
                     style=LABEL if lim <= full else BOLD_WARN)
    refs = [(v, s) for v, s in ((req, MARK_REQUEST), (lim, MARK_LIMIT)) if v]
    chart = TimeChart(usage, now=now, span=span, full=full, height=max(2, height),
                      refs=refs, marks=marks)
    return title, chart, pct


def _chart(name: str, h: ResourceHistory, full: float | None, show: Callable, now: float,
           span: float, height: int) -> RenderableType:
    title, chart, _ = _chart_parts(h, full, show, now, span, height - 1)
    return Group(Text.assemble((f"{name} ", "bold"), title), chart)


def _pct_level(pct: float | None) -> str:
    return "ok" if pct is None else "fail" if pct >= 90 else "warn" if pct >= 70 else "ok"


def cluster_charts(res: ClusterResources, nodes: list[NodeInfo] | None, now: float,
                   span: float = RANGES[0], height: int = 8) -> RenderableType:
    """CPU above memory, for a detail view; the glance page puts them side by side."""
    cpu_full, mem_full = _allocatable(nodes)
    return Group(_chart("CPU", res.cpu, cpu_full, fmt.cpu_short, now, span, height),
                 _chart("MEM", res.memory, mem_full, fmt.bytes_short, now, span, height))


def _allocatable(nodes: list[NodeInfo] | None) -> tuple[float | None, float | None]:
    if not nodes:
        return None, None
    cpu = sum(n.cpu_allocatable or 0 for n in nodes if n.ready) or None
    mem = sum(n.mem_allocatable or 0 for n in nodes if n.ready) or None
    return cpu, mem


# --------------------------------------------------------------------- pods


def _crashing(p: PodInfo) -> bool:
    """A restart or a reason beyond starting up. A rollout lasts as long as
    updated < desired, indefinitely with maxUnavailable=0, so a new pod that
    crashloops there must not hide among the pods a rollout is replacing."""
    return bool(p.restarts) or p.reason not in STARTING_REASONS


def _glyph(p: PodInfo, role: str = "") -> Text:
    if role == "old":
        return Text("↻", style=LABEL)
    if role in ("new", "starting") and unhealthy(p) and p.phase != "Failed" and not _crashing(p):
        return Text("◌" if p.phase == "Pending" else "◐", style=ACCENT)
    if p.phase == "Succeeded":
        return Text("○", style=LABEL)
    if p.reason or p.phase == "Failed":
        return Text("✖", style=BOLD_FAIL)
    if p.phase == "Pending":
        return Text("◌", style=WARN)
    if p.ready < p.containers:
        return Text("◐", style=WARN)
    return Text("●", style=OK)


POD_HASH = re.compile(r"^(.*?)-(?:[a-z0-9]{6,10}-)?([a-z0-9]{5})$")


def short_name(p: PodInfo, multi_ns: bool) -> tuple[str, str]:
    """(base, suffix): the namespace prefix dropped and the generated hash split off."""
    name = p.name
    if name.startswith(p.namespace + "-") and len(name) > len(p.namespace) + 4:
        name = name[len(p.namespace) + 1:]
    m = POD_HASH.match(name)
    base, suffix = (m.group(1), m.group(2)) if m else (name, "")
    if multi_ns:
        base = f"{p.namespace}/{base}"
    return base, suffix


def _fit(base: str, suffix: str, width: int) -> Text:
    room = width - (len(suffix) + 1 if suffix else 0)
    if len(base) > room:
        base = base[: max(1, room - 1)] + "…"
    t = Text(base)
    if suffix:
        t.append(" " + suffix, style=LABEL)
    t.pad_right(width - len(t))
    t.truncate(width)
    return t


@dataclass
class Column:
    key: str
    title: str
    width: int
    justify: str = "left"


NAME_MAX = 64  # widest pod name column; longer names are cut


def _columns(width: int, name_w: int) -> tuple[list[Column], int]:
    """Columns that fit, and the width left for "doing".

    When short of room the sparklines, network and age go first, then names
    shorten (they are worth more than the exact numbers), then the numbers go;
    the bars stay."""
    cols = [Column("st", "", 1), Column("name", "pod", name_w),
            Column("spark", "cpu", 10), Column("cpu_bar", "cpu", 10),
            Column("cpu_use", "used", 5, "right"), Column("cpu_req", "req", 5, "right"),
            Column("cpu_lim", "lim", 5, "right"), Column("mspark", "mem", 10),
            Column("mem_bar", "memory", 10), Column("mem_use", "used", 6, "right"),
            Column("mem_req", "req", 6, "right"), Column("mem_lim", "lim", 6, "right"),
            Column("net", "net ↓ ↑", 11, "right"),
            Column("rst", "rst", 3, "right"), Column("age", "age", 4, "right")]
    min_doing = 20 if width < 140 else 30

    def spare() -> int:
        return width - sum(c.width + 1 for c in cols)
    for drop in ("mspark", "spark", "net", "age"):
        if spare() >= min_doing:
            break
        cols = [c for c in cols if c.key != drop]
    if spare() < min_doing:
        cols[1].width = max(14, cols[1].width - (min_doing - spare()))
    for drop in ("cpu_lim", "mem_lim", "cpu_req", "mem_req", "rst", "cpu_use", "mem_use"):
        if spare() >= min_doing:
            break
        cols = [c for c in cols if c.key != drop]
    return cols, max(0, spare())


def pod_widths(name_w: int) -> tuple[int, int]:
    """(narrowest, widest) a pod column is worth drawing with names name_w wide:
    narrowest keeps whole names, bars and numbers; past widest the room is
    better spent on another column."""
    cols, _ = _columns(10_000, name_w)
    full = sum(c.width + 1 for c in cols)
    keep = sum(c.width + 1 for c in cols if c.key not in ("mspark", "spark", "net", "age"))
    return keep + 30, full + 120


def _labels(rows: list[_Row]) -> list[tuple[str, str]]:
    return [(r.base, f"×{len(r.pods)}" if len(r.pods) > 1 else r.suffix) for r in rows]


def name_width(rows: list[_Row]) -> int:
    """Wide enough for every name (base, a space, the suffix), up to NAME_MAX."""
    longest = max((len(b) + (len(x) + 1 if x else 0) for b, x in _labels(rows)), default=10)
    return max(12, min(NAME_MAX, longest))


def _cell(text: Text | str, width: int, justify: str = "left") -> Text:
    t = text if isinstance(text, Text) else Text(text)
    t = t.copy()
    t.truncate(width, overflow="ellipsis")
    pad = width - t.cell_len
    if pad > 0:
        if justify == "right":
            t = Text(" " * pad) + t
        else:
            t.pad_right(pad)
    return t


def _metrics_activity(cpu: float | None, rx: float | None, tx: float | None,
                      request: float | None) -> Activity:
    if cpu is None:
        return Activity("-", FAINT)
    net = (rx or 0) + (tx or 0)
    # Idle: under 5% of its request (at least 10m) and under 20 KB/s on the network.
    if cpu < max(0.01, 0.05 * (request or 0)) and net < 20_000:
        return Activity("idle", LABEL, idle=True)
    parts = [f"busy: cpu {fmt.cpu_short(cpu)}"]
    if request:
        parts[0] += f" ({cpu / request * 100:.0f}% of request)"
    if net >= 20_000:
        parts.append(f"net {fmt.bytes_short(net)}/s")
    return Activity(" · ".join(parts), LABEL)


@dataclass
class _Row:
    """One line of the pod stack: a pod, or healthy replicas of one workload folded together."""

    pods: list[PodInfo]
    base: str
    suffix: str
    cpu_hist: list[tuple[float, float]]
    mem_hist: list[tuple[float, float]]
    cpu: float | None
    mem: float | None
    rx: float | None
    tx: float | None

    @property
    def first(self) -> PodInfo:
        return self.pods[0]

    def total(self, attr: str, limit: bool = False) -> float | None:
        values = [getattr(p, attr) for p in self.pods]
        if limit and any(v is None for v in values):
            return None
        known = [v for v in values if v is not None]
        return sum(known) if known else None


def _sum_series(series: list[list[tuple[float, float]]]) -> list[tuple[float, float]]:
    """Parts of one whole (replicas, in and out) added up per sample interval.

    Parts are sampled at slightly different moments (a second or so apart), so
    samples are matched by the interval they fall in, not by exact time. The
    newest intervals that not every part has reported yet are left off, so a
    late part reads as "not yet", not as a dip."""
    series = [s for s in series if s]
    if len(series) <= 1:
        return list(series[0]) if series else []
    step = min(sample_step(s) for s in series)
    per: list[dict[float, float]] = []
    for one in series:
        slots: dict[float, float] = {}
        for t, v in one:
            slots[math.floor(t / step) * step] = v  # one per interval, the latest
        per.append(slots)
    lasts = [max(p) for p in per]
    # A part far behind the rest (a pod that stopped reporting) doesn't hold them back.
    cutoff = min((x for x in lasts if max(lasts) - x <= 5 * step), default=max(lasts))
    total: dict[float, float] = {}
    for slots in per:
        for t, v in slots.items():
            if t <= cutoff:
                total[t] = total.get(t, 0.0) + v
    return sorted(total.items())


def _rows(pods: list[PodInfo], metrics: PodHistory | None, group: bool) -> list[_Row]:
    multi = len({p.namespace for p in pods}) > 1
    groups: dict[tuple[str, str], list[PodInfo]] = {}
    singles: list[tuple[PodInfo, str, str]] = []
    for p in pods:
        base, suffix = short_name(p, multi)
        if group and not unhealthy(p) and suffix:
            groups.setdefault((p.namespace, base), []).append(p)
        else:
            singles.append((p, base, suffix))
    members = [(ps, base, "" if len(ps) > 1 else short_name(ps[0], multi)[1])
               for (_, base), ps in groups.items()]
    members += [([p], base, suffix) for p, base, suffix in singles]

    def m(attr: str, p: PodInfo) -> Any:
        return getattr(metrics, attr).get((p.namespace, p.name)) if metrics else None

    rows = []
    for ps, base, suffix in members:
        hists = [epoch_series(m("cpu", p) or []) for p in ps]
        mhists = [epoch_series(m("memory", p) or []) for p in ps]
        mems = [h[-1][1] if h else None for h in mhists]
        cpus = [h[-1][1] for h in hists if h]
        rxs = [v for p in ps if (v := m("rx", p)) is not None]
        txs = [v for p in ps if (v := m("tx", p)) is not None]
        rows.append(_Row(
            pods=ps, base=base, suffix=suffix or "",
            cpu_hist=_sum_series([h for h in hists if h]) if any(hists) else [],
            mem_hist=_sum_series([h for h in mhists if h]) if any(mhists) else [],
            cpu=sum(cpus) if cpus else None,
            mem=sum(v for v in mems if v is not None) if any(v is not None for v in mems)
            else None,
            rx=sum(rxs) if rxs else None, tx=sum(txs) if txs else None))
    return sorted(rows, key=lambda r: (not any(unhealthy(p) for p in r.pods), r.base, r.suffix))


SORTS = ("auto", "cpu", "mem", "net", "restarts", "age", "name")
_SORT_COLUMN = {"cpu": "cpu_use", "mem": "mem_use", "net": "net", "restarts": "rst",
                "age": "age", "name": "name"}
_SORT_SAYS = {"auto": ("problems first, then name", "reversed"),
              "cpu": ("highest first", "lowest first"),
              "mem": ("highest first", "lowest first"),
              "net": ("busiest first", "quietest first"),
              "restarts": ("most first", "fewest first"),
              "age": ("newest first", "oldest first"),
              "name": ("A→Z", "Z→A")}


@dataclass(frozen=True)
class Sort:
    """How the pod stack is ordered: a key from SORTS, and whether it is flipped."""

    key: str = "auto"
    reverse: bool = False

    def says(self) -> str:
        return f"{self.key}, {_SORT_SAYS[self.key][self.reverse]}"


def sort_action(sort: Sort, action: str) -> Sort:
    """sort:next cycles keys, sort:reverse flips, sort:<key> picks one (flips if current)."""
    if action == "sort:next":
        return Sort(SORTS[(SORTS.index(sort.key) + 1) % len(SORTS)])
    if action == "sort:reverse":
        return Sort(sort.key, not sort.reverse)
    if action.startswith("sort:") and action[5:] in SORTS:
        key = action[5:]
        return Sort(key, not sort.reverse) if key == sort.key else Sort(key)
    return sort


def _sort_value(r: _Row, key: str) -> Any:
    if key == "cpu":
        return r.cpu
    if key == "mem":
        return r.mem
    if key == "net":
        return None if r.rx is None else (r.rx or 0) + (r.tx or 0)
    if key == "restarts":
        return sum(p.restarts for p in r.pods)
    if key == "age":
        return max((p.created or "" for p in r.pods), default="") or None
    return (r.base, r.suffix)


def sort_rows(rows: list[_Row], sort: Sort) -> list[_Row]:
    """Rows in the order asked for; rows with no value for the key go last either way."""
    if sort.key == "auto":
        return list(reversed(rows)) if sort.reverse else list(rows)
    have = [r for r in rows if _sort_value(r, sort.key) is not None]
    rest = [r for r in rows if _sort_value(r, sort.key) is None]
    ascending = sort.key == "name"
    have.sort(key=lambda r: _sort_value(r, sort.key), reverse=ascending == sort.reverse)
    return have + rest


def _use_style(used: float | None, request: float | None, limit: float | None) -> str:
    """The color of a used figure: as its bar (red at 90% of the limit, yellow
    over the request), plain otherwise."""
    if used is None:
        return FAINT
    if limit and used >= 0.9 * limit:
        return BOLD_FAIL
    if request and used > request:
        return WARN
    return ""


def _row_activity(row: _Row, activity: dict[tuple[str, str], Activity] | None,
                  roles: dict[tuple[str, str], str] | None = None) -> Activity:
    p = row.first
    role = (roles or {}).get((p.namespace, p.name), "") if len(row.pods) == 1 else ""
    if role == "old":
        return Activity("old revision, being replaced by the rollout", LABEL)
    if role in ("new", "starting") and unhealthy(p):
        why = f" ({p.reason})" if p.reason else ""
        return Activity(f"{'new revision ' if role == 'new' else ''}starting{why}", ACCENT)
    if len(row.pods) == 1 and unhealthy(p) and p.reason:
        a = (activity or {}).get((p.namespace, p.name))
        return Activity(f"{p.reason} · {a.text}" if a and not a.idle else p.reason, BOLD_FAIL)
    if activity is None:
        return _metrics_activity(row.cpu, row.rx, row.tx, row.total("cpu_request"))
    acts = [activity.get((q.namespace, q.name)) for q in row.pods]
    acts = [a for a in acts if a]
    if not acts:
        return Activity("quiet", FAINT, idle=True)
    errors = [a for a in acts if a.errors]
    if errors:
        return max(errors, key=lambda a: a.errors)
    return max(acts, key=lambda a: (not a.idle, a.per_minute))


def pod_lines(pods: list[PodInfo], metrics: PodHistory | None,
              activity: dict[tuple[str, str], Activity] | None, now: float,
              width: int, group: bool = False, sort: Sort = Sort(),
              span: float = RANGES[0],
              roles: dict[tuple[str, str], str] | None = None) -> tuple[Text, list[Text]]:
    """A header and one line per pod (or per workload when grouped), `width` cells each."""
    rows = sort_rows(_rows(pods, metrics, group), sort)
    labels = _labels(rows)
    cols, doing_w = _columns(width, name_width(rows))
    for c in cols:
        if c.key in ("spark", "mspark"):
            c.title = f"{c.title} {span_text(span)}"
    name_w = next(c.width for c in cols if c.key == "name")
    header = Text(no_wrap=True)
    sorted_col = _SORT_COLUMN.get(sort.key)
    if sorted_col and not any(c.key == sorted_col for c in cols):
        sorted_col = {"cpu_use": "cpu_bar", "mem_use": "mem_bar"}.get(sorted_col)
    for c in cols:
        title = c.title
        if c.key == sorted_col:
            title = f"{title}{'▲' if sort.reverse else '▼'}"
        cell = _cell(title, c.width, c.justify)
        cell.stylize(f"reverse {HEAD}" if c.key == sorted_col else HEAD)
        header.append_text(cell)
        header.append(" ")
    header.append_text(_cell("doing" + ("" if activity is not None else " (from metrics)"),
                             doing_w))
    header.stylize(HEAD, len(header.plain) - doing_w)

    lines = []
    for r, (base, suffix) in zip(rows, labels, strict=False):
        p = r.first
        cpu_req, cpu_lim = r.total("cpu_request"), r.total("cpu_limit", limit=True)
        mem_req, mem_lim = r.total("mem_request"), r.total("mem_limit", limit=True)
        restarts = sum(q.restarts for q in r.pods)
        youngest = max((q.created or "" for q in r.pods), default="") or None
        name = _fit(base, suffix, name_w)
        if len(r.pods) > 1:
            name.stylize(ACCENT, len(name.plain.rstrip()) - len(suffix), len(name.plain.rstrip()))
        cells: dict[str, Text | str] = {
            "st": _glyph(p, (roles or {}).get((p.namespace, p.name), "")
                         if len(r.pods) == 1 else ""),
            "name": name,
            "cpu_bar": resource_bar(r.cpu, cpu_req, cpu_lim, 10),
            "cpu_use": Text(fmt.cpu_short(r.cpu), style=_use_style(r.cpu, cpu_req, cpu_lim)),
            "cpu_req": Text(fmt.cpu_short(cpu_req) if cpu_req else "-", style=LABEL),
            "cpu_lim": Text(fmt.cpu_short(cpu_lim) if cpu_lim else "∞", style=LABEL),
            "mem_bar": resource_bar(r.mem, mem_req, mem_lim, 10),
            "mem_use": Text(fmt.bytes_short(r.mem), style=_use_style(r.mem, mem_req, mem_lim)),
            "mem_req": Text(fmt.bytes_short(mem_req) if mem_req else "-", style=LABEL),
            "mem_lim": Text(fmt.bytes_short(mem_lim) if mem_lim else "∞", style=LABEL),
            "net": "-" if r.rx is None else f"{fmt.bytes_short(r.rx)} {fmt.bytes_short(r.tx)}",
            "rst": Text(str(restarts), style=WARN if restarts else FAINT),
            "age": Text(fmt.ago(youngest, datetime.fromtimestamp(now, UTC)),
                        style=LABEL),
        }
        if any(c.key == "spark" for c in cols):
            full = cpu_lim or (cpu_req or 0) * 2 or 1.0  # no request or limit: one core
            cells["spark"] = spark(r.cpu_hist, now=now, span=span, width=10, full=full)
        if any(c.key == "mspark" for c in cols):
            full = mem_lim or (mem_req or 0) * 2 or max((v for _, v in r.mem_hist), default=1)
            cells["mspark"] = spark(r.mem_hist, now=now, span=span, width=10,
                                    full=full)
        line = Text(no_wrap=True)
        for c in cols:
            line.append_text(_cell(cells[c.key], c.width, c.justify))
            line.append(" ")
        act = _row_activity(r, activity, roles)
        line.append_text(_cell(Text(act.text, style=act.style), doing_w))
        lines.append(line)
    return header, lines


@dataclass
class Plan:
    top: int        # lines for the charts and summary
    group: bool     # fold healthy replicas
    two: bool       # pods in two columns
    events: int     # warning event lines
    rows: int       # pod lines per column


def plan(height: int, width: int, pods: int, grouped: int, events: int,
         top_max: int = 14, top_min: int = 6) -> Plan:
    """How the glance page fits: charts give way first, then two columns (wide
    terminals), then folded replicas, then events; pods that still don't fit
    are counted on the last line. The pods sit in a box: two border rows."""
    events = min(events, 3)

    def fit(n: int, cols: int, ev: int) -> int | None:
        rows = -(-n // cols)
        top = height - 3 - ev - rows
        return min(top, top_max) if top >= top_min else None

    options = [(pods, 1, False, events)]
    if width >= 230:
        options.append((pods, 2, False, events))
    options += [(grouped, 1, True, events)]
    if width >= 230:
        options.append((grouped, 2, True, events))
    options += [(grouped, 2 if width >= 230 else 1, True, min(events, 1)),
                (grouped, 2 if width >= 230 else 1, True, 0)]
    for n, cols, group, ev in options:
        top = fit(n, cols, ev)
        if top is not None:
            return Plan(top, group, cols == 2, ev, height - 3 - ev - top)
    cols = 2 if width >= 230 else 1
    return Plan(top_min, True, cols == 2, 0, max(0, height - 3 - top_min))


# ------------------------------------------------------------------ summary


def _ok(results: dict[str, PanelResult], key: str) -> Any:
    r = results.get(key)
    return r.data if r and r.ok else None


def _status(results: dict[str, PanelResult], key: str) -> str:
    r = results.get(key)
    return "loading" if r is None else r.status


SCALE_RECENT = 1800.0  # seconds a scaling stays in the summary


def _scalings(results: dict[str, PanelResult], now: float, within: float) -> list[Scaling]:
    """Replica changes by an autoscaler in the last `within` seconds, newest first."""
    data = _ok(results, "k8s_scaling") or {}
    return [s for s in data.get("scalings") or [] if now - s.time <= within]


def _short_name(name: str) -> str:
    """A workload name without the release prefix every LangSmith one shares."""
    return name.removeprefix("langsmith-") or name


def _rollouts(results: dict[str, PanelResult], now: float) -> list[Rollout]:
    wl = _ok(results, "k8s_workloads")
    return rollouts(wl, now) if wl else []


def _failing_new(p: PodInfo, roles: dict[tuple[str, str], str]) -> bool:
    return roles.get((p.namespace, p.name)) == "new" and _crashing(p)


def _roles(results: dict[str, PanelResult], now: float | None = None) -> dict[tuple[str, str], str]:
    """old / new for pods in a rollout; starting for other young pods not ready yet."""
    wl = _ok(results, "k8s_workloads")
    pods = (_ok(results, "k8s_pods") or {}).get("pods") or []
    roles = pod_roles(pods, wl) if wl and pods else {}
    now = time.time() if now is None else now
    for p in pods:
        if (p.namespace, p.name) not in roles and starting(p, now):
            roles[(p.namespace, p.name)] = "starting"
    return roles


def queue_growing(inst: Any) -> bool:
    """The ingest queue is climbing: health.rows colours that row as a warning."""
    return inst is not None and any(row.label == "ingest queue" and row.color == WARN
                                    for row in health.rows(inst))


def look(results: dict[str, PanelResult], now: float,
         optional: frozenset[str] = frozenset()) -> list[tuple[str, str]]:
    """What the install's panels show that needs a look: (text, fail|warn|info),
    worst first. The glance verdict and the fleet card both read this, so the two
    never disagree about what is wrong. optional: panels whose failure isn't one."""
    r = results
    out: list[tuple[str, str]] = []

    def plural(n: int, noun: str) -> str:
        return f"{n} {noun}{'s' if n > 1 else ''}"
    h = _ok(r, "ls_health")
    if h is not None and not h.get("ok"):
        out.append(("LangSmith down", "fail"))
    pods = (_ok(r, "k8s_pods") or {}).get("pods") or []
    if failing := sum(1 for p in pods if unhealthy(p)):
        out.append((f"{plural(failing, 'pod')} failing", "fail"))
    if down_nodes := sum(1 for n in _ok(r, "nodes") or [] if not n.ready):
        out.append((f"{plural(down_nodes, 'node')} not ready", "fail"))
    if down := stores_down(_ok(r, "datastores") or {}):
        out.append((f"{plural(down, 'store')} down", "fail"))
    if (_ok(r, "ls_limits") or {}).get("in_reject_set"):
        out.append(("INGEST REJECTED", "fail"))
    broken = [k for k, res in r.items()
              if res.status in ("error", "no access") and k not in optional]
    if broken:
        out.append((f"{plural(len(broken), 'panel')} failing", "fail"))
    if queue_growing(_ok(r, "ls_instance")):
        out.append(("ingest queue growing", "warn"))
    vitals = _ok(r, "ls_vitals")
    for alert in vitals.firing if vitals is not None else []:
        out.append((f"LangSmith alert: {alert.shown}", "fail" if alert.level == "crit" else "warn"))
    err = (_ok(r, "ls_activity") or {}).get("error_rate")
    if err is not None and err >= 0.05:
        out.append((f"{health.ratio(err)} of runs failing", "warn"))
    for sc in _scalings(r, now, SCALE_RECENT)[:1]:
        out.append((f"scaled {_short_name(sc.target)} →{sc.to}", "warn"))
    events = _ok(r, "k8s_events")
    if events:
        out.append((f"{plural(len(events), 'warning event')}", "warn"))
    for ro in _rollouts(r, now)[:1]:
        if ro.rolling:
            out.append((f"rollout {len(ro.workloads) - len(ro.rolling)}/{len(ro.workloads)}",
                        "info"))
    return out


VERDICT_ITEMS = 2
# metrics-server refreshes about every 15 s and cloud monitoring every 60 s; older is stale.
METRICS_STALE = 180.0


def _worst(items: list[tuple[str, str]]) -> str:
    """The worst level among look()'s items that call for action: ok, warn or fail."""
    levels = {lvl for _, lvl in items}
    return "fail" if "fail" in levels else "warn" if "warn" in levels else "ok"


def stores_down(ds: dict[str, Any]) -> int:
    return sum(1 for d in ds.get("rows") or [] if re.match(r"0/\d+ ready|down", str(d.get("state"))))


def verdict(results: dict[str, PanelResult], now: float,
            optional: frozenset[str] = frozenset()) -> Text:
    """The STATUS heading's one line: what is wrong, worst first, in the colour of
    its level, or that nothing is. A failure used to be a plain row among a dozen."""
    if not results:
        return Text(f"{G_PENDING} waiting for the cluster", style=LABEL)
    items = [(text, lvl) for text, lvl in look(results, now, optional) if lvl != "info"]
    if not items:
        return Text(f"{G_OK} all healthy", style=OK)
    items.sort(key=lambda item: item[1] != "fail")  # stable: failures first, else as found
    worst = items[0][1]
    t = Text(f"{LEVEL_GLYPH[worst]} ", style=LEVEL_STYLE[worst])
    # A third item ran off STATUS's column as "5.7% of runs f…": two, then a count.
    for i, (text, lvl) in enumerate(items[:VERDICT_ITEMS]):
        if i:
            t.append(" · ", style=LABEL)
        t.append(text, style=LEVEL_STYLE[lvl])
    if len(items) > VERDICT_ITEMS:
        t.append(f" · +{len(items) - VERDICT_ITEMS} more", style=LABEL)
    return t


def summary_lines(results: dict[str, PanelResult], now: float,
                  logs: bool = True, langsmith: bool = True) -> list[Text]:
    """The status rows. logs False leaves out the pod-activity row (the fleet
    view doesn't read logs); langsmith False leaves out the ls, runs and limits
    rows (the fleet card has a LangSmith part of its own)."""
    out: list[Text] = []
    ros = _rollouts(results, now)
    roles = _roles(results, now)

    def row(label: str, *parts: tuple[str, str]) -> None:
        t = Text(no_wrap=True, overflow="ellipsis")
        t.append(f"{label:<8}", style=LABEL)
        for text, style in parts:
            t.append(text, style=style)
        out.append(t)

    def missing(key: str) -> tuple[str, str]:
        s = _status(results, key)
        return (s, LABEL if s in ("loading", "not configured") else WARN)

    nodes = _ok(results, "nodes")
    if nodes is not None:
        ready = sum(1 for n in nodes if n.ready)
        cpu, mem = _allocatable(nodes)
        row("nodes", (f"{ready}/{len(nodes)} ready", "" if ready == len(nodes) else BOLD_FAIL),
            (f" · {fmt.cpu_short(cpu)} cpu · {fmt.bytes_short(mem)}", ""))
    else:
        row("nodes", missing("nodes"))

    pods = (_ok(results, "k8s_pods") or {}).get("pods")
    if pods is not None:
        # Pods a rollout is replacing or starting aren't failing; they're counted apart.
        moving = sum(1 for p in pods if roles.get((p.namespace, p.name)) in ("old", "new")
                     and (unhealthy(p) or roles[(p.namespace, p.name)] == "old")
                     and not _failing_new(p, roles))
        rising = sum(1 for p in pods if roles.get((p.namespace, p.name)) == "starting")
        bad = sum(1 for p in pods if unhealthy(p) and ((p.namespace, p.name) not in roles
                                                       or _failing_new(p, roles)))
        restarts = sum(p.restarts for p in pods)
        row("pods", (f"{len(pods)}", "bold"), (" · ", ""),
            (f"{bad} failing", BOLD_FAIL if bad else ""),
            (f" · {rising} starting", ACCENT) if rising else ("", ""),
            (f" · {moving} in rollout", ACCENT) if moving else ("", ""),
            (f" · {restarts} restarts", WARN if restarts else LABEL))
    else:
        row("pods", missing("k8s_pods"))

    for i, ro in enumerate(ros[:2]):
        label = "rollout" if i == 0 else ""
        total, left = len(ro.workloads), len(ro.rolling)
        ago = fmt.ago_seconds(now - ro.started)
        if left:
            row(label, (describe(ro), HEAD),
                (f" · {total - left}/{total} updated · {ago} ago", ACCENT), (" ┊", MARK_ROLLOUT))
        else:
            row(label, (describe(ro), ""),
                (f" · {total} workloads done · {ago} ago", LABEL), (" ┊", MARK_ROLLOUT))

    for i, s in enumerate(_scalings(results, now, SCALE_RECENT)[:2]):
        size = f"{s.before}→{s.to}" if s.before is not None else f"→{s.to}"
        row("scaled" if i == 0 else "", (_short_name(s.target), ""),
            (f" {size}", ACCENT if s.up else CHART_MEM),
            (f" · {s.reason}" if s.reason else "", LABEL),
            (f" · {fmt.ago_seconds(now - s.time)} ago", LABEL), (" ┊", MARK_SCALE))

    if langsmith:
        h = _ok(results, "ls_health")
        if h is not None:
            version = (h.get("info") or {}).get("version") or "?"
            up = bool(h.get("ok"))
            inst = _ok(results, "ls_instance")
            ingest = inst.last("langsmith.ingest_requests.rate") if inst else None
            queued = inst.last("langsmith.ingest_queue.pending") if inst else None
            row("ls", (f"{G_OK} up" if up else f"{G_FAIL} DOWN", BOLD_OK if up else BOLD_FAIL),
                (f" {h.get('ms', 0):.0f}ms", ""), (f" v{version}", LABEL),
                (f" · ingest {health.per_second(ingest)}" if ingest is not None else "", ""),
                (f" · queue {fmt.num(queued)}" if queued is not None else "", ""),
                (" growing" if queued is not None and queue_growing(inst) else "", WARN))
            if h.get("tls") is False:
                row("", ("TLS not verified: trust the install's CA on this machine (the browser's store), or set CA_BUNDLE", WARN))
        else:
            row("ls", missing("ls_health"))

        # Live only, like every row here: runs and failures this minute.
        rate = _ok(results, "ls_rate")
        act = _ok(results, "ls_activity") or {}
        if rate is not None or act:
            total = rate.get("total") if rate else None
            failing = (rate or {}).get("errors") or 0
            parts = [("warming up" if total is None else f"{total:.1f}/min", "")]
            if total is not None:
                parts.append((f" · {failing:.1f}/min failing", FAIL if failing else ""))
            if not total and act.get("last_run_start_time"):
                # Quiet now: how long it's been quiet says more than "0 failing".
                parts[1:] = [(f" · last run {fmt.ago(act['last_run_start_time'])} ago", LABEL)]
            row("runs", *parts)
        elif _status(results, "ls_rate") != "not configured":  # no key: the LANGSMITH block says so
            row("runs", missing("ls_rate"))
        limits = _ok(results, "ls_limits")
        if limits and limits.get("in_reject_set"):
            row("limits", ("INGEST REJECTED", BOLD_FAIL),
                (f" · {limits.get('usage_limit_type') or 'limit'} hit", FAIL))

    ds = _ok(results, "datastores")
    if ds is not None:
        rows = ds.get("rows") or []
        good = sum(1 for r in rows if re.match(r"(\d+)/\1 ready|ok", str(r.get("state"))))
        hidden = sum(1 for r in rows if r.get("where") == "hidden")
        blind = sum(1 for r in rows if r.get("state") == "no metrics")
        denied = sum(1 for r in rows if r.get("state") == "no access")
        bad = len(rows) - good - hidden - blind - denied
        row("stores", (f"{good} ok", ""), (f" · {bad} down", BOLD_FAIL) if bad else ("", ""),
            (f" · {denied} no access", WARN) if denied else ("", ""),
            (f" · {blind} unmeasured", LABEL) if blind else ("", ""),
            (f" · {hidden} not visible", LABEL) if hidden else ("", ""))
    else:
        row("stores", missing("datastores"))

    events = _ok(results, "k8s_events")
    if events is not None:
        def during(e) -> bool:
            t = fmt.parse_time(e.time)
            return bool(t) and any(ro.started - 30 <= t.timestamp() <= ro.started + 900
                                   for ro in ros)
        in_rollout = sum(1 for e in events if during(e))
        row("events", (f"{len(events)} warnings", WARN if events else ""),
            (f" · {in_rollout} during a rollout", ACCENT) if in_rollout else ("", ""),
            (" · kept ~1h", LABEL))

    act = results.get("pod_activity")
    if not logs:
        pass
    elif act is None:
        row("logs", ("loading", LABEL))
    elif act.ok:
        busy = sum(1 for a in act.data.pods.values() if not a.idle)
        rate_lines = sum(a.per_minute for a in act.data.pods.values())
        row("logs", (f"live · {busy} busy · {rate_lines:.0f} lines/min", ""))
    else:
        row("logs", (f"needs {act.needs}" if act.needs else act.status, WARN))

    res = _ok(results, "cluster_resources")
    if res is not None and res.cpu.usage:
        newest = fmt.parse_time(res.cpu.usage[-1][0])
        if newest:
            # "0s behind" read as a fault on a healthy cluster; only a stale feed is news.
            age = now - newest.timestamp()
            row("metrics", ("current", LABEL) if age < METRICS_STALE
                else (f"{fmt.ago_seconds(age)} behind", WARN))
    return out


# ------------------------------------------------------------------- blocks

BOX_W = 4          # a box's two borders and its two padding columns
SIDE_W = 68        # width of a sidebar column: 64 columns of content in its box
POD_MIN_W = 120    # narrowest pod column worth drawing
POD_MAX_W = 200    # widest pod column worth drawing; more width goes to the sidebar
PODS_MIN = 8  # lines the pods keep (header, a few rows, legend) when the blocks under them need room
FEW = 5       # warning events and run errors shown at once; the rest scroll
PAIR_W = 130  # width under the pods from which LANGSMITH sits beside events and run errors
PAIR_LEFT = 86  # the most LANGSMITH takes then
AGO = Callable[[str | None], str]


@dataclass
class View:
    """Which section the scroll keys move, and how far each is scrolled.

    The live loop keeps one View across frames. Each frame records the sections
    that overflow (in screen order) and how far each can scroll, so the keys
    act on what is actually on screen.
    """

    focus: str = ""
    offsets: dict[str, int] = field(default_factory=dict)
    sections: list[str] = field(default_factory=list)   # scrollable, last frame
    limits: dict[str, int] = field(default_factory=dict)
    pages: dict[str, int] = field(default_factory=dict)
    titles: dict[str, str] = field(default_factory=dict)

    def where(self) -> tuple[str, int, int] | None:
        """(title, lines above, lines below) of the section the keys move, if any."""
        key = self.current()
        if not key:
            return None
        off = min(self.offsets.get(key, 0), self.limits.get(key, 0))
        return self.titles.get(key, key), off, self.limits.get(key, 0) - off

    def current(self) -> str:
        """The section the keys move: the chosen one, else the pods, else the first."""
        if self.focus in self.sections:
            return self.focus
        return "pods" if "pods" in self.sections else (self.sections[0] if self.sections else "")

    def act(self, action: str) -> bool:
        """Applies a focus or scroll action; False when it isn't one."""
        if action in ("focus:next", "focus:prev"):
            if self.sections:
                cur = self.current()
                i = self.sections.index(cur) if cur in self.sections else -1
                step = 1 if action == "focus:next" else -1
                self.focus = self.sections[(i + step) % len(self.sections)]
            return True
        if not action.startswith("scroll:"):
            return False
        key = self.current()
        if not key:
            return True
        page = max(1, self.pages.get(key, 10) - 1)
        moves = {"scroll:down": 1, "scroll:up": -1, "scroll:pgdn": page, "scroll:pgup": -page,
                 "scroll:home": -10**9, "scroll:end": 10**9}
        top = self.limits.get(key, 0)
        self.focus = key
        self.offsets[key] = max(0, min(top, self.offsets.get(key, 0) + moves[action]))
        return True

    def record(self, key: str, scroll_max: int, page: int, title: str = "") -> None:
        if scroll_max > 0 and key not in self.sections:
            self.sections.append(key)
            self.limits[key], self.pages[key] = scroll_max, page
            self.titles[key] = title or key
            self.offsets[key] = min(self.offsets.get(key, 0), scroll_max)


@dataclass
class Block:
    """A titled box of the sidebar or the space under the pods, drawn at any size."""

    key: str
    draw: Callable[[int, int], RenderableType]  # (width, height) -> its box, borders included
    natural: int        # lines it wants, its two border rows included
    min: int = 3
    max: int = 0        # 0: natural is the most it can use
    optional: bool = False
    # Scrolling, for blocks whose lines can outnumber their room: the page sets
    # offset and focused before drawing, and draw sets scroll_max (0: it all fits).
    offset: int = 0
    focused: bool = False
    scroll_max: int = 0
    title: str = ""     # its heading, set by draw, for the tab bar to name it
    parts: list[Block] = field(default_factory=list)  # a pair: [left, *stacked right]
    want_w: int = 0     # columns its lines need, when it can say (0: as many as it gets)
    footer: Text | None = None  # a last line the block always keeps
    level: str = "ok"   # ok, warn or fail: its border's colour

    @property
    def most(self) -> int:
        return self.max or self.natural


def _heading(name: str, extra: Text | str = "") -> Text:
    t = Text(no_wrap=True, overflow="ellipsis")
    t.append(name, style=HEAD)
    if extra:
        t.append(" ")
        t.append_text(extra if isinstance(extra, Text) else Text(extra, style=LABEL))
    return t


def _scrolled(blk: Block, name: str, extra: Text | str, body: list[Text],
              h: int) -> RenderableType:
    """A box h rows tall holding as much of body as fits, from blk.offset; sets blk.scroll_max.

    The title gives its own counts (extra), then, when not everything fits, which
    lines are showing and how many are above and below; it is drawn as a chip
    while the block has the scroll keys.
    """
    room = max(0, h - 2)  # the two border rows
    tail = [blk.footer] if blk.footer is not None and room > 1 else []
    room -= len(tail)  # a sticky last line: what the layout dropped outranks one more row
    blk.scroll_max = max(0, len(body) - room) if room else 0
    off = min(blk.offset, blk.scroll_max)
    blk.title = name
    head = Text(no_wrap=True, overflow="ellipsis")
    if extra:
        head.append_text(extra if isinstance(extra, Text) else Text(extra, style=LABEL))
    if blk.scroll_max:
        below = len(body) - off - room
        head.append(f" · showing {off + 1}-{off + room}", style=HEAD)
        arrows = " ".join(a for a in (f"↑{off}" if off else "", f"↓{below}" if below else "") if a)
        head.append(f" {arrows}", style=HEAD)
        head.append("  ↑/↓ scroll" if blk.focused else "  Tab to scroll", style=LABEL)
    return box(name, Group(*body[off: off + room], *tail), blk.level, head, height=h,
               focused=blk.focused)


def _text_block(key: str, name: str, lines: list[Text], extra: Text | str = "",
                optional: bool = False, wrap: bool = False, most: int = 0,
                level: str = "ok") -> Block:
    """most: the lines it shows at once, if capped; the rest scroll."""
    for t in lines:
        if not wrap:
            t.no_wrap, t.overflow = True, "ellipsis"
    shown = min(len(lines), most) if most else len(lines)
    blk = Block(key, lambda w, h: Text(""), shown + 2, min=min(shown + 2, 4),
                optional=optional, level=level)
    blk.draw = lambda w, h: _scrolled(blk, name, extra, lines, h)
    return blk


def _status_line(results: dict[str, PanelResult], key: str) -> Text:
    r = results.get(key)
    s = "loading" if r is None else r.status
    t = Text(s, style=LABEL if s in ("loading", "not configured") else WARN)
    if r is not None and r.message and s not in ("loading",):
        t.append(f" {fmt.short(r.message, 120)}", style=LABEL)
    if note := retry_note(r):
        t.append(f" · {note}", style=LABEL)
    return t


def _chart_block(key: str, name: str, title: Text,
                 chart: Callable[[int], RenderableType], level: str = "ok",
                 optional: bool = False) -> Block:
    def draw(w: int, h: int) -> RenderableType:
        return box(name, chart(max(2, h - 2)), level, title, height=h)
    return Block(key, draw, natural=10, min=6, max=15, optional=optional)


def blocks(results: dict[str, PanelResult], now: float, span: float = RANGES[0],
           optional: frozenset[str] = frozenset()) -> tuple[list[Block], list[Block]]:
    """(sidebar blocks in priority order, wide blocks for under the pods)."""
    r = results
    side: list[Block] = [_text_block("status", "STATUS", summary_lines(r, now),
                                     verdict(r, now, optional),
                                     level=_worst(look(r, now, optional)))]
    nodes = _ok(r, "nodes")
    if nodes:
        side.append(_node_block(nodes, now, span))
    cpu_full, mem_full = _allocatable(nodes)
    res = _ok(r, "cluster_resources")
    when = datetime.fromtimestamp(now, UTC)
    # ┊ where each rollout began and each autoscaler changed size
    marks = ([ro.started for ro in _rollouts(r, now)]
             + [(s.time, MARK_SCALE) for s in _scalings(r, now, span)])

    if res is not None:
        for name, hist, full, show in (("CPU", res.cpu, cpu_full, fmt.cpu_short),
                                       ("MEM", res.memory, mem_full, fmt.bytes_short)):
            def draw(w: int, h: int, name=name, hist=hist, full=full, show=show):
                title, chart, pct = _chart_parts(hist, full, show, now, span, h - 2, marks)
                return box(name, chart, _pct_level(pct), title, height=h)
            side.append(Block(name.lower(), draw, natural=10, min=6, max=15))
        if res.net_rx or res.net_tx:
            rx, tx = epoch_series(res.net_rx), epoch_series(res.net_tx)
            total = _sum_series([s for s in (rx, tx) if s]) if rx or tx else []

            net = Text(no_wrap=True, overflow="ellipsis")
            net.append(f"↓{fmt.bytes_short(rx[-1][1] if rx else None)}/s", style="bold")
            net.append(f" ↑{fmt.bytes_short(tx[-1][1] if tx else None)}/s", style="bold")
            net.append("  in+out, all nodes", style=LABEL)
            side.append(_chart_block("net", "NET", net, lambda h: TimeChart(
                total, now=now, span=span, full=None, height=h,
                unit=fmt.bytes_short, color=CHART_NET, binary=True, marks=marks)))
    else:
        side.append(_text_block("cpu", "CPU & MEM", [_status_line(r, "cluster_resources")]))


    act = _ok(r, "pod_activity")
    rate = _ok(r, "log_rate")
    if rate is not None and rate.lines:
        # The cloud's own counts cover the whole hour; every line, probes included.
        log_lines, log_errs, note = epoch_series(rate.lines), epoch_series(rate.errors), \
            "all lines, error = severity ≥ ERROR"
    elif act is not None and (act.events or act.errors):
        log_lines, log_errs, note = act.events, act.errors, "since start, probes excluded"
    else:
        log_lines = log_errs = []
        note = ""
    if log_lines:
        logs = Text(no_wrap=True, overflow="ellipsis")
        err = log_errs[-1][1] if log_errs else 0
        logs.append(f"{log_lines[-1][1]:.0f}/min", style="bold")
        logs.append(f" · {err:.0f} errors/min", style=BOLD_FAIL if err else OK)
        logs.append(f"  {note}", style=LABEL)
        side.append(_chart_block("logs", "LOGS", logs, lambda h: TimeChart(
            log_lines, now=now, span=span, full=None, height=h,
            unit=lambda v: f"{v:.0f}", overlay=log_errs, color=ACCENT, marks=marks)))

    if (ls_runs := _langsmith_block(r)) is not None:
        side.append(ls_runs)
    ds = _ok(r, "datastores")
    if ds is not None:
        side.append(_text_block("datastores", "DATASTORES", _datastore_lines(ds),
                                level="fail" if stores_down(ds) else "ok"))
    else:
        side.append(_text_block("datastores", "DATASTORES", [_status_line(r, "datastores")]))
    st = _ok(r, "storage")
    if st is not None:
        side.append(_text_block("storage", "BUCKETS", _bucket_lines(st), optional=True))
    wl = _ok(r, "k8s_workloads")
    if wl is not None:
        scalings = _scalings(r, now, SCALE_RECENT)
        growing = {sc.target for sc in scalings if sc.up}
        short = any(w.ready < w.desired and not w.rolling and w.name not in growing for w in wl)
        side.append(_text_block("workloads", "WORKLOADS", _workload_lines(wl, scalings, now),
                                optional=True, level="fail" if short else "ok"))

    # LangSmith first under the pods, then the cluster's warnings and the runs that
    # failed, each a few lines at a time (they scroll), so all three keep a place.
    wide: list[Block] = [_instance_block(r, now, span)]
    events = _ok(r, "k8s_events")
    if events:
        lines = []
        for e in events:
            t = Text()
            t.append(f"{fmt.ago(e.time, when):>4} ", style=LABEL)
            t.append(f"{e.reason} ", style=BOLD_WARN)
            t.append(f"{e.object}: ", style=ACCENT)
            t.append(" ".join(e.message.split()))
            if e.count > 1:
                t.append(f" ×{e.count}", style=LABEL)
            lines.append(t)
        wide.append(_text_block("events", "WARNING EVENTS", lines,
                                f"{len(events)} total · kept ~1h",  # Kubernetes' event TTL
                                most=FEW, level="warn"))
    errors = _ok(r, "ls_errors")
    if errors:
        lines = [Text.assemble((f"{fmt.ago(e.get('start_time'), when):>4} ", LABEL),
                               (f"{e.get('name', '?')} ", "bold"),
                               (" ".join(str(e.get("error_preview") or e.get("error") or "")
                                         .split()), FAIL))
                 for e in errors]
        m = (_ok(r, "ls_activity") or {}).get("minutes")
        wide.append(_text_block("run_errors", "RUN ERRORS", lines,
                                f"latest {len(errors)} in the last {fmt.window(m)}" if m
                                else f"latest {len(errors)} in the window", most=FEW,
                                level="warn"))
    return side, wide


def _node_block(nodes: list[NodeInfo], now: float, span: float) -> Block:
    # A DNS domain every name shares (EKS: .us-west-2.compute.internal) says nothing.
    domains = {n.name.partition(".")[2] for n in nodes}
    domain = next(iter(domains)) if len(domains) == 1 else ""
    names = [n.name.removesuffix(f".{domain}") if domain else n.name for n in nodes]
    prefix = names[0] if len(names) > 1 else ""
    for n in names[1:]:  # the start every name shares, dropped only when names are long
        while not n.startswith(prefix):
            prefix = prefix[:-1]
    prefix = prefix[: prefix.rfind("-") + 1] if "-" in prefix else ""
    if max(len(n) for n in names) <= 22:
        prefix = ""
    name_w = min(22, max(len(n) - len(prefix) for n in names))
    lines = []
    for n, short in sorted(zip(nodes, names, strict=False), key=lambda p: p[0].name):
        t = Text(no_wrap=True, overflow="ellipsis")
        t.append("● " if n.ready else "✖ ", style=OK if n.ready else BOLD_FAIL)
        t.append(f"{short[len(prefix):][-name_w:]:<{name_w}} ")
        joined = fmt.parse_time(n.created) if n.created else None
        if joined and now - joined.timestamp() < 3600:  # a node that just joined: its
            # image pulls show up as a burst of network traffic
            t.append(f"new {fmt.ago_seconds(now - joined.timestamp()):>3} ", style=HEAD)
        for hist, full, _show in ((n.cpu_hist, n.cpu_allocatable, fmt.cpu_short),
                                  (n.mem_hist, n.mem_allocatable, fmt.bytes_short)):
            series = epoch_series(hist)
            used = series[-1][1] if series else None
            t.append_text(spark(series, now=now, span=span, width=12, full=full or 1))
            pct = f"{used / full * 100:3.0f}%" if used is not None and full else "  - "
            t.append(f" {pct} ", style=level_style(used / full * 100) if used and full else "")
        lines.append(t)
    m = span_text(span)
    head = Text(f"{len(nodes)} · cpu {m} · mem {m}, % of allocatable", style=LABEL)
    return _text_block("nodes", "NODES", lines, head,
                       level="fail" if any(not n.ready for n in nodes) else "ok")


RATE_HISTORY = 2 * 3600  # seconds of per-minute run rates kept (langsmith.RunRatePanel.HISTORY)


# LIVE is freshness, not health: the accent, never the green of a state.
LIVE_STYLE, WINDOW_STYLE = HEAD, f"bold {LABEL}"


def live_head(span: float | None = None) -> Text:
    """The heading over what's happening now: the values are now, and the
    trends beside them (when span is given) cover the span before it."""
    t = Text.assemble(("LIVE", LIVE_STYLE), ("  now", LABEL), no_wrap=True,
                      overflow="ellipsis")
    if span:
        t.append(" · ", style=LABEL)
        t.append("▁▃▆", style=LABEL)
        t.append(f" trends over the last {span_text(span)}", style=LABEL)
    return t


def window_head(minutes: int | None, note: str = "") -> Text:
    """The heading over totals for the window."""
    return Text.assemble((f"LAST {fmt.window(minutes)}" if minutes else "WINDOW",
                          WINDOW_STYLE), (f"  {note}" if note else "", LABEL),
                         no_wrap=True, overflow="ellipsis")


VITALS_HINT = "vitals need the cluster's Prometheus or an instance admin key"
VITALS_UNSCRAPED = ("this Prometheus has none of LangSmith's series: it isn't scraping the install "
                    "(on OpenShift, turn on user workload monitoring), or add an instance admin key")


@dataclass
class LangSmithView:
    """LangSmith's health as this key sees it, split into what's live and what
    is totalled over the window, so the two are never mixed on one line.

    live: the whole install's vitals (ingest, trace reads, the ingest queue, SmithDB, Postgres,
    Redis) from the cluster's Prometheus, else from an instance admin's key, else one line
    saying what would fill them; then any workspace key's runs and failures a minute, projects
    sending and limits.
    window: the key's projects' root runs over the window, from /runs/stats."""
    install: list[health.Row]
    live: list[health.Row]
    window: list[health.Row]
    minutes: int | None   # the window those rows cover
    scope: Text           # what the rows cover, where the vitals came from, the firing alerts
    why: Text | None      # when there are no rows: what's missing
    admin: bool           # the instance health API answered
    hint: Text | None = None  # the vitals' absence, in one line

    def live_lines(self, now: float, span: float, width: int) -> list[Text]:
        """span is the trends' width: the instance rows read the last hour, and
        the per-minute rates are kept since smithtop started (RATE_HISTORY)."""
        if self.why is not None:
            return [self.why]
        # One draw, so every row's trend starts in the same column and spans the same time.
        body = health.draw(self.install + self.live, now=now, span=min(span, RATE_HISTORY),
                           width=width)
        if self.admin and not self.install:
            body.insert(0, Text("no snapshots in the last hour: is langsmith-queue running?",
                                style=WARN))
        if self.hint is not None:
            body.insert(0, self.hint)
        return body

    def window_lines(self, width: int) -> list[Text]:
        return health.draw(self.window, now=0.0, span=1.0, width=width)

    def lines(self, now: float, span: float, width: int) -> list[Text]:
        """Both, each under its heading."""
        if self.why is not None:
            return [self.why]
        out = [live_head(min(span, RATE_HISTORY)), *self.live_lines(now, span, width)]
        if self.window:
            out += [window_head(self.minutes, "this key's projects"), *self.window_lines(width)]
        return out

    def count(self) -> int:
        if self.why is not None:
            return 1
        return (1 + max(len(self.install), 1 if self.admin else 0) + len(self.live)
                + (self.hint is not None) + (1 + len(self.window) if self.window else 0))


def langsmith_view(r: dict[str, PanelResult], keyboard: bool = True) -> LangSmithView:
    """keyboard: the page has the K key; the fleet cards don't, and say where to find it."""
    vitals, inst = _ok(r, "ls_vitals"), _ok(r, "ls_instance")
    activity, rate, limits = _ok(r, "ls_activity"), _ok(r, "ls_rate"), _ok(r, "ls_limits")
    # A Prometheus that scrapes none of LangSmith's series has nothing to say over an admin key.
    if vitals is not None and not vitals.has_data and inst is not None and not vitals.firing:
        vitals = None
    # Prometheus first: it has the hour behind it and needs no admin key.
    install = vitals.rows if vitals is not None else health.rows(inst) if inst is not None else []
    live, window = health.workspace_rows(activity, rate, limits)
    why = None
    if vitals is None and inst is None and not live and not window:
        why = _status_line(r, "ls_activity" if "ls_activity" in r else "ls_rate")
        if "not configured" in why.plain or "ls_activity" not in r and "ls_rate" not in r:
            # Information, not a fault: the cluster side needs no key.
            why = Text("add a workspace API key: press K" if keyboard else
                       "add a workspace API key: Enter to open it, then K", style=LABEL)
    scope = []
    if vitals is not None:
        scope.append("whole install (prometheus)")
    elif inst is not None:
        scope.append("whole install (admin API)")
    if live or window:
        n = (activity or {}).get("projects")
        scope.append(f"this key's workspace ({n} projects)" if n else "this key's workspace")
    # The firing alerts lead: on a narrow block the heading is cut from the right.
    head = Text()
    for i, alert in enumerate(vitals.firing if vitals is not None else []):
        head.append(("✖ " if i == 0 else ", ") + alert.shown,
                    style=BOLD_FAIL if alert.level == "crit" else BOLD_WARN)
    head.append(("  " if head.plain else "") + " + ".join(scope), style=LABEL)
    hint = None
    if vitals is None and inst is None and why is None:
        hint = Text(VITALS_HINT, style=LABEL)
    elif vitals is not None and not vitals.has_data:
        hint = Text(VITALS_UNSCRAPED, style=LABEL)
    return LangSmithView(install, live, window, (activity or {}).get("minutes"), head, why,
                         inst is not None and vitals is None, hint)


def _langsmith_level(r: dict[str, PanelResult]) -> str:
    """The LANGSMITH block's border: only what is LangSmith's own (the verdict's
    other items, pods and nodes, colour their own blocks)."""
    own = [(text, lvl) for text, lvl in look(r, 0.0)
           if lvl != "info" and (text.startswith(("LangSmith", "INGEST", "ingest queue"))
                                 or "of runs failing" in text)]
    return _worst(own)


def _instance_block(r: dict[str, PanelResult], now: float, span: float) -> Block:
    """The LANGSMITH block: see LangSmithView."""
    view = langsmith_view(r)
    level = _langsmith_level(r)
    if view.why is not None:
        blk = _text_block("instance", "LANGSMITH", [view.why], optional=True, level=level)
        blk.want_w = 40  # the sentence in its box; the rest of the row goes to the events beside it
        return blk

    def draw(w: int, h_: int) -> RenderableType:
        return _scrolled(blk, "LANGSMITH", view.scope, view.lines(now, span, w - BOX_W), h_)
    count = view.count()
    # Not optional: with no room under the pods it goes into the sidebar, after the charts.
    blk = Block("instance", draw, natural=max(count, 1) + 2, min=min(count + 2, 4), level=level,
                want_w=max([t.cell_len for t in view.lines(now, span, PAIR_LEFT - BOX_W)]
                           + [len("LANGSMITH ") + view.scope.cell_len]) + 1 + BOX_W)
    return blk


def _langsmith_block(r: dict[str, PanelResult]) -> Block | None:
    """None without a key: the LANGSMITH block under the pods already says so, once."""
    lines: list[Text] = []
    rate = _ok(r, "ls_rate")
    if rate is not None:
        for name, per_min, count in rate.get("rows", [])[:6]:
            lines.append(Text.assemble((f"{'-' if per_min is None else f'{per_min:.1f}':>6}/m ",
                                        "bold"), (f"{fmt.num(count):>7} ", LABEL), name))
        extra = ("warming up" if rate.get("total") is None
                 else Text(f"{rate['total']:.1f} runs/min", style="bold"))
    else:
        status = _status_line(r, "ls_rate")
        if "not configured" in status.plain:
            return None
        lines.append(status)
        extra = ""
    return _text_block("langsmith", "LANGSMITH RUNS", lines, extra)


def _datastore_lines(ds: dict[str, Any]) -> list[Text]:
    out = []
    for row in ds.get("rows") or []:
        state = str(row.get("state", "-"))
        ok = bool(re.match(r"(\d+)/\1 ready|ok", state))
        hidden = row.get("where") == "hidden"
        blind = state == "no metrics"
        denied = state == "no access"
        glyph = ("○ ", LABEL) if hidden else ("◇ ", LABEL) if blind else (
            ("? ", WARN) if denied else ("● ", OK) if ok else ("✖ ", BOLD_FAIL))
        t = Text.assemble(glyph, (f"{row.get('kind', '?'):<9}", LABEL),
                          (fmt.short(str(row.get("name")), 30), ""))
        if hidden:
            t.append("  not visible", style=LABEL)
            if row.get("guess"):
                t.append(f" · probably {row['guess']}?", style=LABEL)
        elif blind:
            t.append(f"  at {row.get('at') or '?'} · no metrics", style=LABEL)
        elif denied:
            t.append(f"  at {row.get('at') or '?'} · no access"
                     + (f", needs {row['needs']}" if row.get("needs") else ""), style=WARN)
        else:
            t.append(f"  {state}", style=OK if ok else FAIL)
            for k in ("cpu", "mem", "disk", "conns"):
                if row.get(k) not in (None, "-"):
                    t.append(f" {k} {row[k]}", style=LABEL)
        out.append(t)
    return out or [Text("none found", style=LABEL)]


def _bucket_lines(st: dict[str, Any]) -> list[Text]:
    out = []
    for b in st.get("buckets") or []:
        name = getattr(b, "name", str(b))
        m = (st.get("metrics") or {}).get(name) or {}
        t = Text.assemble(("● ", OK), (fmt.short(name, 34), ""))
        for k, v in m.items():
            if v not in (None, "-", ""):
                t.append(f" {k} {v}", style=LABEL)
        out.append(t)
    if st.get("note"):
        out.append(Text(st["note"], style=WARN))
    return out or [Text("none configured", style=LABEL)]


def _workload_lines(items: list, scalings: Sequence[Scaling] = (),
                    now: float = 0.0) -> list[Text]:
    rolling = [w for w in items if w.rolling]
    # Short of replicas because an autoscaler just added some: on the way up, not failing.
    growing = {s.target for s in scalings if s.up}
    short = [w for w in items if w.ready < w.desired and not w.rolling]
    bad = [w for w in short if w.name not in growing]
    lines = [Text.assemble(("✖ ", BOLD_FAIL), (w.name, ""), (f" {w.ready}/{w.desired}", FAIL))
             for w in bad]
    lines += [Text.assemble(("⇡ ", ACCENT), (w.name, ""),
                            (f" {w.ready}/{w.desired} scaling up", ACCENT))
              for w in short if w.name in growing]
    lines += [Text.assemble(("↻ ", ACCENT), (w.name, ""),
                            (f" {w.updated}/{w.desired} updated", ACCENT)) for w in rolling]
    ok = [w for w in items if w.ready >= w.desired and not w.rolling]
    if ok:
        lines.append(Text(f"{len(ok)} of {len(items)} fully ready", style=OK))
    return lines or [Text("none", style=LABEL)]


def pack(side: list[Block], cols: int, height: int) -> list[list[tuple[Block, int]]]:
    """Blocks into columns, top to bottom. Charts grow into spare room and shrink
    when it's short; optional blocks go before anything is cut."""
    blocks = list(side)
    capacity = cols * height
    sizes = {id(b): b.natural for b in blocks}

    def total() -> int:
        return sum(sizes[id(b)] for b in blocks)
    while total() > capacity:  # shrink the biggest charts, then drop optional blocks
        growable = [b for b in blocks if b.max and sizes[id(b)] > b.min]
        if growable:
            b = max(growable, key=lambda b: sizes[id(b)])
            sizes[id(b)] -= 1
            continue
        optional = [b for b in blocks if b.optional]
        if not optional:
            break
        blocks.remove(optional[-1])
    grew = True
    while total() < capacity and grew:  # spare room: charts grow, one line at a time
        grew = False
        for b in blocks:
            if b.max and sizes[id(b)] < b.max and total() < capacity:
                sizes[id(b)] += 1
                grew = True
    out: list[list[tuple[Block, int]]] = [[] for _ in range(cols)]
    col, used = 0, 0
    for b in blocks:
        h = sizes[id(b)]
        if used + h > height and used and col + 1 < cols:
            col, used = col + 1, 0
        room = height - used
        if room < b.min:
            continue
        out[col].append((b, min(h, room)))
        used += min(h, room)
    # Whatever room is left in a column goes to its last block that can use it.
    for column in out:
        if column:
            spare = height - sum(h for _, h in column)
            b, h = column[-1]
            if spare > 0 and h < b.most:
                column[-1] = (b, min(b.most, h + spare))
    return out


@dataclass
class Layout:
    side_cols: int
    pod_cols: int
    group: bool
    pod_rows: int     # pod lines per column, not counting the header


def choose_layout(width: int, height: int, pods: int, grouped: int, side_lines: int,
                  side_min: int, pod_min: int = POD_MIN_W,
                  pod_max: int = POD_MAX_W) -> Layout | None:
    """Sidebar columns and pod columns for a wide screen, or None for the narrow page.

    The sidebar gets as many columns as its blocks fill (side_lines, charts at
    full height). Pods take the rest: whole if they fit, else with replicas
    folded; in one column, or more when one would be wider than pod_max
    (pod_widths gives pod_min and pod_max for the names at hand). Only when
    pods can't use more columns does the sidebar take extra width."""
    avail = width - BOX_W  # the pods' box takes its borders from what the pods can use
    if avail < SIDE_W + 1 + pod_min:
        return None
    want = max(1, -(-side_lines // height))
    for group, n in ((False, pods), (True, grouped)):
        for k in (1, 2, 3):
            rows = -(-n // k)
            if rows + 4 > height:  # header, legend and the pods' box
                continue
            room = (avail - (k * pod_min + k - 1)) // (SIDE_W + 1)
            if room < 1:
                break
            side = min(room, want)
            pods_w = avail - side * (SIDE_W + 1)
            more_cols = k < 3 and pods_w >= (k + 1) * (pod_min + 1) and n > 8 * (k + 1)
            if pods_w > k * (pod_max + 1) and more_cols:
                continue  # use the width for another pod column
            if pods_w > k * (pod_max + 1):  # pods can't use it: more sidebar
                side = min(room, -(-(avail - k * (pod_max + 1)) // (SIDE_W + 1)))
            return Layout(max(1, side), k, group, rows)
    k = max(1, min(3, (avail - SIDE_W - 1) // (pod_min + 1)))
    return Layout(1, k, True, height - 4)


# --------------------------------------------------------------------- page


HIDDEN_NAMES = {"nodes": "nodes", "cpu": "cpu chart", "mem": "mem chart",
                "net": "network chart", "logs": "log chart", "langsmith": "langsmith runs",
                "instance": "langsmith", "datastores": "datastores", "storage": "buckets",
                "workloads": "workloads", "events": "warning events", "run_errors": "run errors"}


def _hidden_note(wanted: list[str], placed: set[str]) -> Text | None:
    """Says what the layout dropped: without it a small terminal showed a calm
    page with the nodes, charts and datastores silently gone."""
    names = list(dict.fromkeys(HIDDEN_NAMES[k] for k in wanted
                               if k not in placed and k in HIDDEN_NAMES))
    if not names:
        return None
    if "cpu chart" in names and "mem chart" in names:
        names[names.index("cpu chart"):names.index("mem chart") + 1] = ["cpu/mem charts"]
    return Text(f"hidden at this size: {', '.join(names)}; enlarge the terminal", style=LABEL,
                no_wrap=True, overflow="ellipsis")


def _hstack(console: Console, options: ConsoleOptions,
            parts: list[tuple[RenderableType, int]], height: int) -> list[list[Segment]]:
    rendered = [console.render_lines(r, options.update(width=w, height=height), pad=True)
                for r, w in parts]
    lines = []
    for i in range(height):
        line: list[Segment] = []
        for (_, w), block in zip(parts, rendered, strict=False):
            line.extend(block[i] if i < len(block) else [Segment(" " * w)])
        lines.append(line)
    return lines


def _render(console: Console, options: ConsoleOptions, thing: RenderableType, w: int,
            h: int) -> list[list[Segment]]:
    if h <= 0:
        return []
    return console.render_lines(thing, options.update(width=w, height=h), pad=True)[:h]


class GlancePage:
    """The glance page body, fitted to the height and width it is given."""

    def __init__(self, results: dict[str, PanelResult], now: float, sort: Sort = Sort(),
                 span: float = RANGES[0], view: View | None = None,
                 optional: frozenset[str] = frozenset()):
        self.results, self.now, self.sort, self.span = results, now, sort, span
        self.view = view or View()
        self.optional = optional

    def __rich_console__(self, console: Console, options: ConsoleOptions) -> RenderResult:
        W = options.max_width
        H = options.height or console.height
        r, now = self.results, self.now
        pods_data = _ok(r, "k8s_pods")
        metrics = _ok(r, "pod_metrics")
        act = _ok(r, "pod_activity")
        activity = act.pods if act is not None else None
        pods = pods_data["pods"] if pods_data else []
        side, wide = blocks(r, now, self.span, self.optional)
        view = self.view
        focus = self.focus = view.current()  # fixed for the frame, before sections are re-recorded
        view.sections, view.limits, view.pages, view.titles = [], {}, {}, {}
        for b in side + wide:
            b.offset, b.focused = view.offsets.get(b.key, 0), b.key == focus
        grouped = len(_rows(pods, metrics, True)) if pods else 1
        side_lines = sum(b.natural for b in side)
        side_min = sum(b.natural for b in side if not b.optional)
        pod_min, pod_max = pod_widths(name_width(_rows(pods, metrics, False)) if pods else 32)
        lay = choose_layout(W, H, max(1, len(pods)), max(1, grouped), side_lines, side_min,
                            pod_min, pod_max)
        if lay is None:
            lines = self._narrow(console, options, W, H, side, wide, pods, metrics, activity)
        else:
            lines = self._wide(console, options, W, H, lay, side, wide, pods_data, pods,
                               metrics, activity)
        for segs in lines[:H]:
            yield from segs
            yield Segment.line()
        for _ in range(H - len(lines)):
            yield Segment(" " * W)
            yield Segment.line()

    def _pods(self, console, options, w: int, h: int, cols: int, group: bool, pods_data,
              pods, metrics, activity) -> list[list[Segment]]:
        """The pods' box in h lines. When the list doesn't fit, a window onto it that
        the scroll keys move, the rows showing named in the box's title."""
        focused = getattr(self, "focus", "") == "pods"
        if pods_data is None:
            return _render(console, options, box(
                "PODS", _status_line(self.results, "k8s_pods"), height=h), w, h)
        iw, ih = w - BOX_W, h - 2
        col_w = (iw - (cols - 1)) // cols
        header, rows = pod_lines(pods, metrics, activity, self.now, col_w, group=group,
                                 sort=self.sort, span=self.span, roles=_roles(self.results, self.now))
        per = max(1, ih - 2)  # less the header and the legend
        capacity = per * cols
        extra = Text(no_wrap=True, overflow="ellipsis")
        if len(rows) > capacity:
            top = len(rows) - capacity
            self.view.record("pods", top, capacity, "PODS")
            off = min(self.view.offsets.get("pods", 0), top)
            extra.append(f"{off + 1}-{off + capacity} of {len(rows)}", style=HEAD)
            if off == 0 and self.sort == Sort():
                extra.append(" · problems first", style=LABEL)
            extra.append("  ↑/↓ PgUp/PgDn scroll" if focused else "  Tab, then ↑/↓ to scroll",
                         style=LABEL)
            rows = rows[off: off + capacity]
        used = -(-len(rows) // cols) if rows else 0
        out = []
        for i in range(used + 1):
            line: list[Segment] = []
            for c in range(cols):
                text = header if i == 0 else (rows[c * used + i - 1]
                                              if c * used + i - 1 < len(rows)
                                              else Text(""))
                if c:
                    line.append(Segment(" "))
                cw = col_w if c < cols - 1 else iw - (cols - 1) * (col_w + 1)
                line.extend(_render(console, options, text, cw, 1)[0])
            out.append(line)
        out += _render(console, options, self._legend(group), iw, 1)
        return _render(console, options, box("PODS", Lines(out), self._pods_level(), extra,
                                             height=h, focused=focused), w, h)

    def _pods_level(self) -> str:
        pods = (_ok(self.results, "k8s_pods") or {}).get("pods") or []
        young = [p for p in pods if starting(p, self.now)]
        if any(unhealthy(p) and p not in young for p in pods):
            return "fail"
        return "warn" if young else "ok"

    def _legend(self, group: bool) -> Text:
        """One line under the pods, most important first, since narrow screens cut
        its end: the sort in force, folding, then what the bars and units mean.
        The keys themselves are on the tab bar, which always fits."""
        t = Text(no_wrap=True, overflow="ellipsis")
        t.append("sort ", style=LABEL)
        t.append(self.sort.says(), style=HEAD)
        if group:
            t.append("  │  ", style=FAINT)
            t.append("×N", style=ACCENT)
            t.append(" healthy replicas folded", style=LABEL)
        kinds = set(_roles(self.results, self.now).values())
        if kinds & {"old", "new"}:
            t.append("  │  ", style=FAINT)
            t.append("↻", style=LABEL)
            t.append(" old revision going  ", style=LABEL)
            t.append("◐", style=ACCENT)
            t.append(" new revision starting", style=LABEL)
        elif "starting" in kinds:
            t.append("  │  ", style=FAINT)
            t.append("◐", style=ACCENT)
            t.append(" starting", style=LABEL)
        t.append("  │  ", style=FAINT)
        t.append("█", style=OK)
        t.append(" used (", style=LABEL)
        t.append("within", style=OK)
        t.append(" request, ", style=LABEL)
        t.append("over", style=WARN)
        t.append(" it, ", style=LABEL)
        t.append("≥90% of limit", style=FAIL)
        t.append(") ", style=LABEL)
        t.append("░", style=MARK_REQUEST)
        t.append(" requested ", style=LABEL)
        t.append("·", style=LABEL)
        t.append(" room to limit ", style=LABEL)
        t.append("›", style=LABEL)
        t.append(" no limit", style=LABEL)
        t.append("  │  ", style=FAINT)
        t.append("cpu in cores, m = millicores (1000m = 1 core) · memory K/M/G = 1024ⁿ bytes",
                 style=LABEL)
        return t

    def _split(self, H: int, lay: Layout, wide: list[Block], pods_data, pods,
               metrics) -> tuple[int, dict[str, int]]:
        """Lines for the pods, and for each block placed under them.

        When everything fits, the pods take what they need and the blocks the
        rest. When it doesn't, the blocks come first: the pods shrink to as
        little as PODS_MIN lines and scroll, the blocks get each at least a few
        lines and then the rest they want, earlier ones first, and a block with
        no room goes to the sidebar.
        """
        rows = len(_rows(pods, metrics, lay.group)) if pods_data else 1
        pods_need = -(-rows // lay.pod_cols) + 4  # header, legend and the box's borders
        want = sum(b.natural for b in wide)
        room = H - pods_need
        if want > room:
            room = max(room, min(want, H - PODS_MIN))
        sizes: dict[str, int] = {}
        left = room
        for b in wide:  # first everyone's minimum, in order
            if left >= b.min:
                sizes[b.key] = b.min
                left -= b.min
        for b in wide:  # then the rest of what each wants, in order
            if b.key in sizes:
                more = min(b.natural - sizes[b.key], left)
                sizes[b.key] += more
                left -= more
        used = sum(sizes.values())
        return max(3, H - used), sizes

    @staticmethod
    def _paired(wide: list[Block], w: int) -> list[Block]:
        """With room, LANGSMITH on the left and the other blocks stacked on its
        right, as one block, so they take the height of the taller side and
        leave the pods the rest."""
        left = next((b for b in wide if b.key == "instance"), None)
        right = [b for b in wide if b is not left]
        if w < PAIR_W or left is None or not right:
            return wide
        r_nat = sum(b.natural for b in right)
        r_min = sum(b.min for b in right)
        return [Block("pair", lambda w_, h_: Text(""), max(left.natural, r_nat),
                      min=max(left.min, r_min), parts=[left, *right])]

    def _pair_lines(self, console, options, pair: Block, w: int, h: int
                    ) -> list[list[Segment]]:
        """The pair's two columns, h lines; the right column's blocks share h as
        _split shares the space under the pods: each its minimum, then the rest
        in order, no gap: each has its own border."""
        left, *right = pair.parts
        lw = min(left.want_w or PAIR_LEFT, PAIR_LEFT, w * 3 // 5)
        rw = w - lw - 1
        lines_l = _render(console, options, left.draw(lw, h), lw, h)
        self.view.record(left.key, left.scroll_max, h - 2, left.title)
        sizes: dict[str, int] = {}
        room = h
        for b in right:
            if room >= b.min:
                room -= b.min
                sizes[b.key] = b.min
        for b in right:
            if b.key in sizes:
                more = min(b.natural - sizes[b.key], room)
                sizes[b.key] += more
                room -= more
        lines_r: list[list[Segment]] = []
        for b in right:
            if b.key not in sizes:
                continue
            lines_r += _render(console, options, b.draw(rw, sizes[b.key]), rw, sizes[b.key])
            self.view.record(b.key, b.scroll_max, sizes[b.key] - 2, b.title)
        blank_r = [Segment(" " * rw)]
        return [lines_l[i] + [Segment(" ")]
                + (lines_r[i] if i < len(lines_r) else blank_r) for i in range(h)]

    def _wide(self, console, options, W, H, lay: Layout, side, wide, pods_data, pods, metrics,
              activity) -> list[list[Segment]]:
        side_w = lay.side_cols * (SIDE_W + 1)
        pods_w = W - side_w
        wide = self._paired(wide, pods_w)
        pods_h, sizes = self._split(H, lay, wide, pods_data, pods, metrics)
        wanted = [b.key for b in side] + [p.key for b in wide for p in (b.parts or [b])]
        # The sidebar is drawn first, so its sections come first for Tab.
        for b in wide:
            for part in (b.parts or [b]) if b.key not in sizes else []:
                if part.optional:
                    continue  # no room under the pods: after the charts
                at = max((i for i, s in enumerate(side) if s.key in ("cpu", "mem", "net")),
                         default=len(side) - 1) + 1
                side.insert(at, part)
        status, base = side[0], side[0].natural
        for attempt in range(2):  # the note is a line of STATUS: reserve it, then pack again
            columns = pack(side, lay.side_cols, H)
            placed = {b.key for column in columns for b, _ in column}
            placed |= {p.key for b in wide if b.key in sizes for p in (b.parts or [b])}
            note = _hidden_note(wanted, placed)
            if note is None or attempt:
                break
            status.natural = base + 1
        status.footer = note
        side_cols = []
        for column in columns:
            lines: list[list[Segment]] = []
            for b, h in column:
                lines += _render(console, options, b.draw(SIDE_W, h), SIDE_W, h)
                self.view.record(b.key, b.scroll_max, h - 2, b.title)
            side_cols.append(lines)
        pod_lines_ = self._pods(console, options, pods_w, pods_h, lay.pod_cols, lay.group,
                                pods_data, pods, metrics, activity)
        placed: list[list[Segment]] = []
        for b in wide:
            if b.key in sizes:
                h = sizes[b.key]
                if b.parts:
                    placed += self._pair_lines(console, options, b, pods_w, h)
                    continue
                placed += _render(console, options, b.draw(pods_w, h), pods_w, h)
                self.view.record(b.key, b.scroll_max, h - 2, b.title)
        left = pod_lines_ + placed
        out = []
        blank_side = [Segment(" " * SIDE_W)]
        for i in range(H):
            line: list[Segment] = []
            for c in side_cols:
                line.extend(c[i] if i < len(c) else blank_side)
                line.append(Segment(" "))
            line.extend(left[i] if i < len(left) else [Segment(" " * pods_w)])
            out.append(line)
        return out

    def _narrow(self, console, options, W, H, side, wide, pods, metrics, activity):
        grouped = len(_rows(pods, metrics, True)) if pods else 1
        fit = plan(H - 1, W, max(1, len(pods)), max(1, grouped), 0, top_max=12)  # 1: legend
        top = fit.top
        shown, x = [], 0  # a band across the top, in sidebar order, as many as fit
        for b in side:
            w = min(SIDE_W, W - x - 1)
            if w < 36:
                break
            shown.append((b, w))
            x += w + 1
        pods_data = _ok(self.results, "k8s_pods")
        lay = Layout(side_cols=0, pod_cols=1, group=fit.group, pod_rows=0)
        wanted = [b.key for b in side] + [p.key for b in wide for p in (b.parts or [b])]
        wide = self._paired(wide, W)
        pods_h, sizes = self._split(H - top, lay, wide, pods_data, pods, metrics)
        placed = {b.key for b, _ in shown}
        placed |= {p.key for b in wide if b.key in sizes for p in (b.parts or [b])}
        side[0].footer = _hidden_note(wanted, placed)
        parts: list[tuple[RenderableType, int]] = []
        for b, w in shown:
            parts += [(b.draw(w, top), w), (Text(" "), 1)]
            self.view.record(b.key, b.scroll_max, top - 2, b.title)
        out = _hstack(console, options, parts, top) if parts else []
        out += self._pods(console, options, W, pods_h, 1, fit.group, pods_data, pods, metrics,
                          activity)
        for b in wide:  # under the pods; here there's no sidebar to fall back to
            if b.key in sizes:
                if b.parts:
                    out += self._pair_lines(console, options, b, W, sizes[b.key])
                    continue
                out += _render(console, options, b.draw(W, sizes[b.key]), W, sizes[b.key])
                self.view.record(b.key, b.scroll_max, sizes[b.key] - 2, b.title)
        return out

