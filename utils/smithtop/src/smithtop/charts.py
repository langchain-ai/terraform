"""Terminal charts drawn against the clock, and per-pod resource bars.

A chart covers a span of time (the glance page's range) in its columns, so
each column is a fixed slice of clock time, span / columns long, with slice
edges at whole multiples of that length since the epoch. A column holds the
mean of the samples in its slice, or, when the slice is shorter than the
series' sample interval, the sample still current at it. Either way a column's
value never changes once its slice has passed: as time goes on, the picture
steps left one column at a time. The rightmost column is the slice containing
now; past the newest sample (cloud metrics lag a minute or two) the right edge
is dotted, not guessed.
"""

from __future__ import annotations

import math
from collections.abc import Callable, Sequence
from statistics import median

from rich.console import Console, ConsoleOptions, RenderResult
from rich.segment import Segment
from rich.style import Style
from rich.text import Text

from .theme import CHART_CPU, FAIL, FAINT, LABEL, MARK_REQUEST, MARK_ROLLOUT, OK, WARN

BLOCKS = " ▁▂▃▄▅▆▇█"
SPARKS = "▁▂▃▄▅▆▇█"
Series = Sequence[tuple[float, float]]  # (epoch seconds, value), oldest first


def level_style(pct: float, warn: float = 70, crit: float = 90) -> str:
    return FAIL if pct >= crit else (WARN if pct >= warn else OK)


def sample_step(series: Series, default: float = 60.0) -> float:
    """The series' usual gap between samples, in whole seconds."""
    gaps = [b[0] - a[0] for a, b in zip(series, series[1:], strict=False) if b[0] > a[0]]
    return float(max(1, round(median(gaps)))) if gaps else default


def columns(series: Series, *, now: float, span: float, cols: int) -> list[float | None]:
    """One value per column across the last `span` seconds; see the module notes.

    A sample stands for its whole interval, so a column with no sample in its
    slice shows the one before, if that is at most 1.5 intervals old (sample
    times jitter); older than that is a gap."""
    step = span / cols
    end = (math.floor(now / step) + 1) * step
    start = end - cols * step
    hold = 1.5 * sample_step(series)
    sums, counts = [0.0] * cols, [0] * cols
    newest: list[tuple[float, float] | None] = [None] * cols
    last: tuple[float, float] | None = None  # the sample still current, for empty slices
    for t, v in series:
        if t < start:
            last = (t, v)
        elif t < end:
            i = min(cols - 1, int((t - start) // step))
            sums[i] += v
            counts[i] += 1
            newest[i] = (t, v)
    out: list[float | None] = []
    for i in range(cols):
        if counts[i]:
            out.append(sums[i] / counts[i])
            last = newest[i]
        elif last is not None and start + i * step - last[0] < hold:
            out.append(last[1])
        else:
            out.append(None)
    return out


def column_of(t: float, *, now: float, span: float, cols: int) -> int | None:
    """The column a moment falls in, as columns() lays them out, or None if off the chart."""
    step = span / cols
    end = (math.floor(now / step) + 1) * step
    start = end - cols * step
    return int((t - start) // step) if start <= t < end else None


def nice_ceil(v: float, binary: bool = False) -> float:
    """The next round number at or above v, so a data-scaled axis changes only
    when the data crosses one: 1, 2, 2.5, 5 × 10^n, or for binary (bytes) a
    power of two times 1024^n."""
    if v <= 0:
        return 1.0
    if binary:
        return 2.0 ** math.ceil(math.log2(v) - 1e-9)
    mag = 10 ** math.floor(math.log10(v))
    for m in (1, 2, 2.5, 5, 10):
        if v <= m * mag * (1 + 1e-9):
            return m * mag
    return 10 * mag


class TimeChart:
    """A filled area chart of one series, scaled so `full` is 100%.

    refs are horizontal markers, (value, style), drawn where the area is empty,
    e.g. the sum of requests. Rows above 70% and 90% of full turn yellow and red.
    marks are moments, e.g. a rollout starting, drawn as a dotted line through
    the empty part of their column: epoch seconds (a rollout), or (seconds, color).
    """

    AXIS = 5

    def __init__(self, series: Series, *, now: float, span: float, full: float | None,
                 height: int | None = None, refs: Sequence[tuple[float, str]] = (),
                 unit: Callable[[float], str] | None = None,
                 overlay: Series = (), color: str = CHART_CPU, binary: bool = False,
                 marks: Sequence[float | tuple[float, str]] = ()):
        """span is the seconds across the chart. full=None scales to the data,
        rounded up to a round number. With unit, the axis shows values, not
        percentages, and the area is one color; overlay (e.g. errors) is drawn
        in red over the area."""
        self.series, self.now, self.full, self.span = series, now, full, span
        self.binary = binary  # round the data-scaled axis in powers of two (bytes)
        self.height, self.refs = height, refs
        self.unit, self.overlay, self.color = unit, overlay, color
        self.marks = marks

    def __rich_console__(self, console: Console, options: ConsoleOptions) -> RenderResult:
        width = max(self.AXIS + 5, options.max_width)
        rows = max(2, self.height or options.height or 6)
        cols = width - self.AXIS
        values = columns(self.series, now=self.now, span=self.span, cols=cols)
        over = (columns(self.overlay, now=self.now, span=self.span, cols=cols)
                if self.overlay else [None] * cols)
        known = [v for v in values if v is not None]
        if self.full:
            full = self.full
            top = max(full, max(known, default=0.0) * 1.05)
        else:
            full = top = nice_ceil(max(known, default=0.0), self.binary)
        cell = top / rows
        ref_rows: dict[int, str] = {}
        for value, style in self.refs:
            if 0 < value <= top:
                ref_rows.setdefault(rows - 1 - min(rows - 1, int(value / cell)), style)
        last = max((c for c, v in enumerate(values) if v is not None), default=-1)
        marked: dict[int, Style] = {}
        for m in self.marks:  # a rollout wins a column it shares with a scaling
            t, color = m if isinstance(m, tuple) else (m, MARK_ROLLOUT)
            c = column_of(t, now=self.now, span=self.span, cols=cols)
            if c not in marked or color == MARK_ROLLOUT:
                marked[c] = Style(color=color)
        axis = Style(color=FAINT)
        for r in range(rows):
            if r == 0:
                label = self.unit(top) if self.unit else f"{top / full * 100:.0f}%"
            elif r == rows - 1:
                label = "0" if self.unit else "0%"
            elif rows >= 5 and r == rows // 2:
                label = self.unit(top / 2) if self.unit else f"{top / full * 50:.0f}%"
            else:
                label = ""
            yield Segment(f"{label:>{self.AXIS - 1}}│", axis)
            floor = (rows - 1 - r) * cell
            band = Style(color=self.color if self.unit
                         else level_style((floor + cell / 2) / full * 100))
            red = Style(color=FAIL)
            ref = Style.parse(ref_rows[r]) if r in ref_rows else None
            for c, v in enumerate(values):
                eighths = 0 if v is None else max(0, min(8, int(round((v - floor) / cell * 8))))
                o = over[c]
                o_eighths = 0 if not o else max(0, min(8, int(round((o - floor) / cell * 8))))
                if o_eighths and eighths == 8 and o_eighths < 8:
                    # errors under a full cell of the area: red on the area's color,
                    # so the area doesn't look cut off above the red
                    yield Segment(BLOCKS[o_eighths], Style(color=FAIL, bgcolor=band.color))
                elif o_eighths == 8:
                    yield Segment(" ", Style(bgcolor=FAIL))
                elif o_eighths:
                    yield Segment(BLOCKS[o_eighths], red)
                elif eighths == 8:
                    # a full cell is painted as background, which covers the
                    # terminal's line spacing; a █ glyph leaves a seam between rows
                    yield Segment(" ", Style(bgcolor=band.color))
                elif eighths:
                    yield Segment(BLOCKS[eighths], band)
                elif c in marked:
                    yield Segment("┊", marked[c])
                elif v is None and c > last and r == rows - 1:
                    yield Segment("·", Style(color=FAINT))  # not reported yet
                elif ref:
                    yield Segment("╌", ref)
                else:
                    yield Segment(" ")
            yield Segment.line()


def spark(series: Series, *, now: float, span: float, width: int, full: float) -> Text:
    """A one-line sparkline, scaled to full, against the clock like TimeChart."""
    out = Text()
    for v in columns(series, now=now, span=span, cols=width):
        if v is None:
            out.append(" ")
            continue
        frac = v / full if full else 0
        out.append(SPARKS[max(0, min(7, int(frac * 8)))], style=level_style(frac * 100))
    return out


def resource_bar(used: float | None, request: float | None, limit: float | None,
                 width: int) -> Text:
    """Used against requested against limit, in `width` cells.

    █ used (green within the request, yellow past it, red at 90% of the limit),
    ░ requested but unused, · up to the limit. With no limit the bar is scaled
    to twice the larger of used and requested and ends in ›.
    """
    bar = Text()
    if not limit and not request:
        return Text("no req/lim".center(width)[:width], style=FAINT)
    unlimited = not limit
    scale = limit or max(used or 0, request or 0) * 2 or 1.0
    cells = width - (1 if unlimited else 0)
    u = 0 if used is None else min(cells, round(used / scale * cells))
    if used and u == 0:
        u = 1
    q = 0 if not request else min(cells, round(request / scale * cells))
    if used is None:
        color = FAINT
    elif limit and used >= 0.9 * limit:
        color = FAIL
    elif request and used > request:
        color = WARN
    else:
        color = OK
    for i in range(cells):
        if i < u:
            bar.append("█", style=color)
        elif i < q:
            bar.append("░", style=MARK_REQUEST)
        else:
            bar.append("·", style=FAINT)
    if unlimited:
        bar.append("›", style=LABEL)
    return bar
