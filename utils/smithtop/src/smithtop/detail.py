"""The Detail tab: every panel the glance page doesn't show, sized to its content.

Panels are sections (a heading and what the panel renders) rather than fixed
boxes, packed into as many columns as the width allows, each section going to
the shortest column. A quiet install leaves little to show, so sections stay
small instead of stretching to fill the screen. When a column is too tall, its
tallest sections are cut down evenly, each ending with "… N more lines".
"""

from __future__ import annotations

from rich.console import Console, ConsoleOptions, RenderableType, RenderResult
from rich.segment import Segment
from rich.style import Style
from rich.text import Text

from .panel import Panel, PanelResult, retry_note
from .theme import FAIL, FAINT, HEAD, LABEL, STATUS_STYLE, WARN

# Section order, most used first; panels not listed here or on the glance page follow.
DETAIL_ORDER = ("ls_projects", "ls_feedback", "ls_slow", "ls_workspace", "ls_limits",
                "discovery", "k8s_workloads", "k8s_scaling")
COL_MIN = 90   # narrowest column worth drawing; tables of names and numbers need about this
MAX_COLS = 3
_RULE = Style(color=FAINT)
_GAP = " │ "  # between columns


def _heading(panel: Panel, result: PanelResult | None) -> Text:
    t = Text(no_wrap=True, overflow="ellipsis")
    t.append(panel.title.upper(), style=HEAD)
    if result is None:
        t.append("  loading…", style=LABEL)
    elif not result.ok:
        t.append(f"  {result.status}", style=STATUS_STYLE.get(result.status, FAIL))
    return t


def _body(panel: Panel, result: PanelResult | None) -> RenderableType:
    if result is None:
        return Text("")
    if not result.ok:  # the heading names the status; the body says why
        t = Text(result.message or "", style=LABEL)
        if result.status == "no access" and panel.needs:
            t.append(f"\nneeds: {panel.needs}", style=WARN)
        if note := retry_note(result):
            t.append(f"\n{note}", style=LABEL)
        return t
    try:
        return panel.render(result.data)
    except Exception as e:  # a render bug stays in its section
        return Text(f"render error: {type(e).__name__}: {e}"[:200], style=FAIL)


class DetailPage:
    """The Detail tab's body, fitted to the height and width it is given."""

    def __init__(self, items: list[tuple[Panel, PanelResult | None]]):
        self.items = items

    def __rich_console__(self, console: Console, options: ConsoleOptions) -> RenderResult:
        W = options.max_width
        H = options.height or console.height
        g = len(_GAP)
        k = max(1, min(MAX_COLS, (W + g) // (COL_MIN + g), len(self.items) or 1))
        col_w = (W - (k - 1) * g) // k
        widths = [col_w] * (k - 1) + [W - (k - 1) * (col_w + g)]

        def lines_of(thing: RenderableType, w: int) -> list[list[Segment]]:
            return console.render_lines(thing, options.update(width=w, height=None), pad=True)

        # Sections into the shortest column, in order.
        cols: list[list[list]] = [[] for _ in range(k)]
        heights = [0] * k
        for panel, result in self.items:
            i = min(range(k), key=lambda i: heights[i])
            body = lines_of(_body(panel, result), widths[i])
            cols[i].append([_heading(panel, result), body])
            heights[i] += (1 if heights[i] else 0) + 1 + len(body)  # gap, heading, body

        out_cols = [self._fit(console, options, col, w, H, lines_of)
                    for col, w in zip(cols, widths, strict=False)]
        for row in range(H):
            for c, (lines, w) in enumerate(zip(out_cols, widths, strict=False)):
                if c:
                    yield Segment(_GAP, _RULE)
                yield from (lines[row] if row < len(lines) else [Segment(" " * w)])
            yield Segment.line()

    @staticmethod
    def _fit(console: Console, options: ConsoleOptions, col: list[list], w: int, H: int,
             lines_of) -> list[list[Segment]]:
        """A column's lines, its tallest sections cut evenly until it fits in H."""
        keep = [len(body) for _, body in col]  # body lines shown per section

        def height(i: int) -> int:
            cut = keep[i] < len(col[i][1])
            return 1 + keep[i] + (1 if cut else 0)  # heading, kept lines, "… more"

        def total() -> int:
            return sum(height(i) for i in range(len(col))) + max(0, len(col) - 1)
        while total() > H:
            can = [i for i in range(len(col)) if keep[i] > 1]
            if not can:
                break
            keep[max(can, key=height)] -= 1  # a line at a time from the tallest, so cuts are shared
        lines: list[list[Segment]] = []
        for n, (head, body) in enumerate(col):
            if n:
                lines.append([Segment(" " * w)])
            lines += lines_of(head, w)[:1]
            lines += body[:keep[n]]
            if keep[n] < len(body):
                more = len(body) - keep[n]
                lines += lines_of(Text(f"… {more} more lines", style=LABEL), w)[:1]
        return lines[:H]
