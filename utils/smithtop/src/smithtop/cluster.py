"""The Cluster tab: the infrastructure under the install, in boxes sized to their content.

The Glance tab is everything at a glance; this one is the layer beneath LangSmith: the
discovered install, its nodes, workloads, autoscalers, datastores as Kubernetes sees them,
warning events, and the Kubernetes signals (OOM kills, pods that cannot start). LangSmith's
own data is the LangSmith tab's.

Sections are boxes packed into as many columns as the width allows, each going to the
shortest column. A quiet install leaves little to show, so boxes stay small instead of
stretching to fill the screen. When a column is too tall, its tallest boxes are cut down
evenly, each ending with "... N more lines".
"""

from __future__ import annotations

from dataclasses import dataclass
from typing import Any

from rich.console import Console, ConsoleOptions, Group, RenderableType, RenderResult
from rich.segment import Segment
from rich.text import Text

from . import catalog
from .cloud.base import unhealthy
from .glance import stores_down
from .panel import Lines, Panel, PanelResult, box, retry_note
from .theme import BOLD_FAIL, BOLD_WARN, FAIL, G_FAIL, G_OK, G_WARN, LABEL, OK, STATUS_STYLE, WARN

# Section order, most used first; cloud panels not listed here or on the glance page follow.
CLUSTER_ORDER = ("discovery", "nodes", "k8s_workloads", "k8s_scaling", "datastores", "storage",
                 "k8s_events")
SIGNALS_KEY = "k8s_signals"  # not a panel: made from the pods and autoscalers already read
COL_MIN = 64   # narrowest column worth drawing; tables of names and numbers need about this
MAX_COLS = 3
GAP = 1        # columns between boxes
PAD = 4        # a box's borders and padding


def _extra(panel: Panel, result: PanelResult | None) -> Text:
    t = Text(no_wrap=True, overflow="ellipsis")
    if result is None:
        t.append("loading...", style=LABEL)
    elif not result.ok:
        # An optional panel the key can't open is a fact about the key, not a fault:
        # it read as a warning on a healthy install.
        t.append(result.status, style=LABEL if panel.optional
                 else STATUS_STYLE.get(result.status, FAIL))
    return t


def _body(panel: Panel, result: PanelResult | None) -> RenderableType:
    if result is None:
        return Text("")
    if not result.ok:  # the title names the status; the body says why
        t = Text(result.message or "", style=LABEL)
        if result.status == "no access" and panel.needs:
            t.append(f"\nneeds: {panel.needs}", style=LABEL if panel.optional else WARN)
        if note := retry_note(result):
            t.append(f"\n{note}", style=LABEL)
        return t
    try:
        return panel.render(result.data)
    except Exception as e:  # a render bug stays in its section
        return Text(f"render error: {type(e).__name__}: {e}"[:200], style=FAIL)


def level(key: str, result: PanelResult | None) -> str:
    """A section's border: what its data says, or what its failure says."""
    if result is None:
        return "ok"
    if not result.ok:
        return "ok" if result.status in ("unavailable", "not configured") else (
            "fail" if result.status == "error" else "warn")
    data = result.data
    if key == "nodes":
        return "fail" if any(not n.ready for n in data) else "ok"
    if key == "k8s_workloads":
        return "fail" if any(w.ready < w.desired and not w.rolling for w in data) else "ok"
    if key == "k8s_scaling":
        return "warn" if any(a.current >= a.max > 0 for a in data["autoscalers"]) else "ok"
    if key == "k8s_events":
        return "warn" if data else "ok"
    if key == "datastores":
        return "fail" if stores_down(data) else "ok"
    if key == "discovery":
        return "warn" if data.notes else "ok"
    return "ok"


@dataclass
class Section:
    title: str
    body: RenderableType
    level: str = "ok"
    extra: Text | str = ""


def signal_lines(results: dict[str, PanelResult]) -> Section | None:
    """The chart's Resources and Scaling signals that the pods and autoscalers already
    read can answer, judged by the catalog's own levels: no new query and no threshold
    of ours. None when neither panel answered."""
    pods_r, scale_r = results.get("k8s_pods"), results.get("k8s_scaling")
    if not ((pods_r and pods_r.ok) or (scale_r and scale_r.ok)):
        return None
    pods = (pods_r.data or {}).get("pods", []) if pods_r and pods_r.ok else []
    rows: list[tuple[str, float, str]] = []  # (what, value, catalog signal that judges it)
    if pods_r and pods_r.ok:
        # A container OOM-killed on its last run is usually running again, or backing off.
        rows.append(("OOMKilled", sum(1 for p in pods if p.reason == "OOMKilled" or p.oom_killed),
                     "oom-killed"))
        # Image-pull and config errors leave a scheduled pod Pending, so only a Pending pod with
        # no node is left to the next row.
        cannot_start = sum(1 for p in pods if unhealthy(p) and p.reason not in
                           ("", "ContainerCreating", "PodInitializing", "OOMKilled")
                           and not (p.phase == "Pending" and not p.node))
        rows.append(("pods that cannot start", cannot_start, "pods-not-starting"))
        rows.append(("pods waiting for a node",
                     sum(1 for p in pods if p.phase == "Pending" and not p.node),
                     "pods-unschedulable"))
        # The catalog judges restarts within 30 minutes, and a pod only counts them since it
        # started, so this one is shown but not judged.
        rows.append(("most restarts on one pod (since it started)",
                     max((p.restarts for p in pods), default=0), ""))
    if scale_r and scale_r.ok:
        rows.append(("autoscalers at their maximum",
                     sum(1 for a in scale_r.data["autoscalers"] if a.current >= a.max > 0),
                     "autoscaler-at-max"))
    lines, worst = [], "ok"
    for what, value, sid in rows:
        lvl = {"crit": "fail", "warn": "warn", "": "ok"}[catalog.signal(sid).level(value) if sid else ""]
        worst = "fail" if "fail" in (worst, lvl) else "warn" if "warn" in (worst, lvl) else "ok"
        glyph, style = {"ok": (G_OK, OK), "warn": (G_WARN, BOLD_WARN),
                        "fail": (G_FAIL, BOLD_FAIL)}[lvl] if sid else ("·", LABEL)
        lines.append(Text.assemble((f"{glyph} ", style), (f"{value:g}".rjust(3), style),
                                   (f"  {what}", "")))
    return Section("KUBERNETES SIGNALS", Text("\n").join(lines), worst,
                   Text("from the pods and autoscalers above, the chart's levels", style=LABEL))


class ClusterPage:
    """The Cluster tab's body, fitted to the height and width it is given."""

    def __init__(self, sections: list[Section]):
        self.sections = sections

    def __rich_console__(self, console: Console, options: ConsoleOptions) -> RenderResult:
        W = options.max_width
        H = options.height or console.height
        k = max(1, min(MAX_COLS, (W + GAP) // (COL_MIN + GAP), len(self.sections) or 1))
        col_w = (W - (k - 1) * GAP) // k
        widths = [col_w] * (k - 1) + [W - (k - 1) * (col_w + GAP)]

        def lines_of(thing: RenderableType, w: int, h: int | None = None) -> list[list[Segment]]:
            return console.render_lines(thing, options.update(width=w, height=h), pad=True)

        cols: list[list[tuple[Section, list[list[Segment]]]]] = [[] for _ in range(k)]
        heights = [0] * k
        for sec in self.sections:  # into the shortest column, in order
            i = min(range(k), key=lambda i: heights[i])
            body = lines_of(sec.body, widths[i] - PAD)
            cols[i].append((sec, body))
            heights[i] += 2 + len(body)
        out_cols = [self._fit(col, w, H, lines_of) for col, w in zip(cols, widths, strict=False)]
        for row in range(H):
            for c, (lines, w) in enumerate(zip(out_cols, widths, strict=False)):
                if c:
                    yield Segment(" " * GAP)
                yield from (lines[row] if row < len(lines) else [Segment(" " * w)])
            yield Segment.line()

    @staticmethod
    def _fit(col: list, w: int, H: int, lines_of: Any) -> list[list[Segment]]:
        """A column's lines, its tallest boxes cut evenly until it fits in H."""
        keep = [len(body) for _, body in col]  # body lines shown per section

        def height(i: int) -> int:
            cut = keep[i] < len(col[i][1])
            return 2 + keep[i] + (1 if cut else 0)  # borders, kept lines, "... more"

        while sum(height(i) for i in range(len(col))) > H:
            can = [i for i in range(len(col)) if keep[i] > 1]
            if not can:
                break
            keep[max(can, key=height)] -= 1  # a line at a time from the tallest: cuts are shared
        lines: list[list[Segment]] = []
        for n, (sec, body) in enumerate(col):
            shown: list[RenderableType] = [Lines(body[:keep[n]])]
            if keep[n] < len(body):
                shown.append(Text(f"... {len(body) - keep[n]} more lines", style=LABEL))
            lines += lines_of(box(sec.title, Group(*shown), sec.level, sec.extra,
                                  height=height(n)), w, height(n))
        return lines[:H]


def sections(panels: list[Panel], results: dict[str, PanelResult],
             on_glance: set[str]) -> list[Section]:
    """Every infrastructure panel as a section, the Kubernetes signals after the events.
    on_glance: panels the Glance tab already shows, which a catch-all must not repeat."""
    by_key = {p.key: p for p in panels}
    keys = [k for k in CLUSTER_ORDER if k in by_key]
    keys += [p.key for p in panels if p.group == "cloud" and p.key not in on_glance
             and p.key not in CLUSTER_ORDER]
    out = [Section(by_key[k].title.upper(), _body(by_key[k], results.get(k)),
                   level(k, results.get(k)), _extra(by_key[k], results.get(k))) for k in keys]
    if (sig := signal_lines(results)) is not None:
        out.append(sig)
    return out
