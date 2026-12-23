"""A made-up dashboard in any palette, for the Colours picker: every colour role a real screen
uses, in the place it is used, on the palette's own ground. It draws from the palette given,
never from theme.py's chosen one, so moving through the list shows each scheme as it would be.
"""

from __future__ import annotations

from rich import box as rich_box
from rich.console import Group, RenderableType
from rich.panel import Panel
from rich.table import Table
from rich.text import Text

from .theme import G_FAIL, G_NODATA, G_OK, G_PENDING, G_WARN, Ground

# Fixed shapes, so the preview is the same each time it is drawn.
CPU = "▂▃▃▄▅▅▆▇▆▅▄▄▅▆▇█▇▆▅▅"
MEM = "▄▄▄▄▅▅▅▅▅▆▆▆▆▆▆▆▇▇▇▇"
NET = "▁▂▁▃▂▄▃▂▅▃▂▄▆▃▂▃▅▂▃▂"


def mini_dashboard(p: dict[str, str], name: str = "") -> RenderableType:
    """The made-up dashboard in palette p, on p's ground, filling the width and height given."""
    head, label, text, faint = f"bold {p['ACCENT']}", p["LABEL"], p["TEXT"], p["FAINT"]
    chip = f"bold {p['ON_CHIP']} on {p['BRAND']}"
    tab_on = f"bold {p['INK']} on {p['ACCENT']}"
    chip_warn = f"bold {p['INK']} on {p['WARN']}"
    ok, warn, fail = p["OK"], f"bold {p['WARN']}", f"bold {p['FAIL']}"
    key = f"bold {text}"

    header = Text(no_wrap=True, overflow="ellipsis")
    header.append(" smithtop ", style=chip)
    header.append(f" {name or 'staging'} ", style=f"bold {text}")
    header.append("10:42:07 ", style=f"bold {text}")
    header.append("updated ", style=label)
    header.append("pods ", style=label)
    header.append("2s", style=ok)
    header.append(" · logs ", style=label)
    header.append("41s", style=p["WARN"])
    header.append(" · cluster ", style=label)
    header.append("3m", style=fail)

    tabs = Text(no_wrap=True, overflow="ellipsis")
    tabs.append(" 1 Glance ", style=tab_on)
    tabs.append("  2 Cluster   3 LangSmith  ", style=label)
    tabs.append(" 5s ", style=chip)
    tabs.append(" ", style=label)
    tabs.append(" paused ", style=chip_warn)
    tabs.append("  t/T", style=label)

    def edge(level: str) -> str:
        return {"ok": faint, "warn": p["WARN"], "fail": p["FAIL_EDGE"]}[level]

    def section(title: str, body: RenderableType, level: str = "ok", extra: Text | None = None
                ) -> Panel:
        t = Text(title, style=head)
        if extra is not None:
            t.append(" ")
            t.append_text(extra)
        return Panel(body, box=rich_box.ROUNDED, title=t, title_align="left", padding=(0, 1),
                     border_style=edge(level))

    nodes = Table.grid(padding=(0, 2))
    for _ in range(4):
        nodes.add_column(no_wrap=True)
    nodes.add_row(Text("node", style=head), Text("cpu", style=head), Text("mem", style=head),
                  Text("state", style=head))
    nodes.add_row(Text("pool-a-01", style=text), Text("42%", style="bold"), Text("61%"),
                  Text(f"{G_OK} ready", style=ok))
    nodes.add_row(Text("pool-a-02", style=text), Text("88%", style="bold"), Text("79%"),
                  Text(f"{G_WARN} pressure", style=warn))
    nodes.add_row(Text("pool-b-01", style=text), Text("-", style=label), Text("-", style=label),
                  Text(f"{G_FAIL} not ready", style=fail))

    charts = Text(no_wrap=True, overflow="crop")
    for word, line, colour in (("cpu", CPU, p["ACCENT"]), ("mem", MEM, p["CHART_MEM"]),
                               ("net", NET, p["CHART_NET"])):
        charts.append(f"{word:<4}", style=label)
        charts.append(line[:8], style=colour)
        charts.append("┊", style=p["MARK_ROLLOUT"])
        charts.append(line[8:14], style=colour)
        charts.append("┊", style=p["BRAND"])
        charts.append(line[14:], style=colour)
        charts.append("\n")
    charts.append("    ── request", style=p["ACCENT"])
    charts.append("  ── limit", style=label)

    queue = Text(no_wrap=True, overflow="ellipsis")
    queue.append("arriving  ", style=label)
    queue.append("1.2k/min\n", style="bold")
    queue.append("backlog   ", style=p["WARN"])
    queue.append("6m old  ", style="bold")
    queue.append(f"{G_WARN} warning", style=warn)
    alerts = Text(no_wrap=True, overflow="ellipsis")
    alerts.append("BacklogAge  ", style=p["FAIL"])
    alerts.append(f"{G_FAIL} firing\n", style=fail)
    alerts.append("slow-writes ", style=label)
    alerts.append(f"{G_PENDING} pending\n", style=label)
    alerts.append("egress      ", style=label)
    alerts.append(f"{G_NODATA} no data", style=label)

    hints = Text(no_wrap=True, overflow="ellipsis")
    for k, word in (("←/→", " tabs  "), ("r", " refresh  "), ("K", " key  "), ("q", " quit")):
        hints.append(k, style=key)
        hints.append(word, style=label)

    body = Group(
        header, tabs, Text(),
        section("NODES", nodes, extra=Text("3", style=label)),
        section("CLUSTER", charts),
        section("INGEST QUEUE", queue, "warn", Text("1 warning", style=warn)),
        section("ALERTS", alerts, "fail", Text("1 firing", style=fail)),
        Text("─" * 200, style=faint, no_wrap=True, overflow="crop"),
        hints,
    )
    return Ground(body, p["GROUND"], p["TEXT"])

