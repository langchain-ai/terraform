"""The panel contract and the code that runs panels independently."""

from __future__ import annotations

import time
from abc import ABC, abstractmethod
from concurrent.futures import ThreadPoolExecutor
from concurrent.futures import TimeoutError as FutureTimeout
from dataclasses import dataclass, field
from typing import Any

from rich.console import RenderableType
from rich.table import Table
from rich.text import Text

from .errors import PanelError


@dataclass
class PanelResult:
    status: str  # "ok" or a PanelError.status
    data: Any = None
    message: str = ""
    seconds: float = 0.0
    fetched_at: float = field(default_factory=time.time)
    needs: str = ""  # when refused: the role or permission the panel needs
    retry_at: float | None = None  # when a failing panel asks again (epoch), if backing off

    @property
    def ok(self) -> bool:
        return self.status == "ok"


MAX_BACKOFF = 300.0  # seconds: the longest a failing panel waits before asking again


def backoff(failures: int, interval: float) -> float:
    """Seconds to wait after the failures-th failure in a row: twice the interval
    for the first, doubling each time, up to MAX_BACKOFF (never under the interval)."""
    return max(interval, min(MAX_BACKOFF, interval * 2 ** failures))


def retry_note(result: PanelResult | None, now: float | None = None) -> str:
    """ "next try in 40s" while a failing panel is backing off, else ""."""
    if result is None or result.ok or result.retry_at is None:
        return ""
    left = result.retry_at - (time.time() if now is None else now)
    return f"next try in {_short_seconds(left)}" if left > 0 else "trying again"


def _short_seconds(s: float) -> str:
    s = max(0, int(s))
    return f"{s // 60}m{s % 60:02d}s" if s >= 60 else f"{s}s"


class Panel(ABC):
    """One box on the screen. `fetch` raises PanelError; `render` draws data."""

    key: str = ""
    title: str = ""
    group: str = "langsmith"  # "langsmith" or "cloud"
    # What the credentials need for this panel, shown by --check and on "no access".
    needs: str = ""
    # Seconds between fetches; None means the configured refresh interval.
    interval: float | None = None
    # An optional panel shows "no access" but doesn't fail --check.
    optional: bool = False

    @abstractmethod
    def fetch(self) -> Any: ...

    @abstractmethod
    def render(self, data: Any) -> RenderableType: ...


def run_panel(panel: Panel) -> PanelResult:
    t0 = time.monotonic()
    try:
        data = panel.fetch()
    except PanelError as e:
        return PanelResult(e.status, message=str(e), seconds=time.monotonic() - t0,
                           needs=panel.needs if e.status == "no access" else "")
    except Exception as e:  # a bug or an unexpected payload stays in its panel
        return PanelResult("error", message=f"{type(e).__name__}: {e}"[:200],
                           seconds=time.monotonic() - t0)
    return PanelResult("ok", data=data, seconds=time.monotonic() - t0)


def run_panels(panels: list[Panel], timeout: float = 30.0,
               pool: ThreadPoolExecutor | None = None) -> dict[str, PanelResult]:
    """Fetches every panel in parallel; a slow panel times out on its own."""
    own = pool is None
    pool = pool or ThreadPoolExecutor(max_workers=max(4, len(panels)))
    try:
        futures = {p.key: pool.submit(run_panel, p) for p in panels}
        deadline = time.monotonic() + timeout
        out: dict[str, PanelResult] = {}
        for key, fut in futures.items():
            try:
                out[key] = fut.result(timeout=max(0.0, deadline - time.monotonic()))
            except FutureTimeout:
                out[key] = PanelResult("error", message=f"timed out after {timeout:.0f}s")
        return out
    finally:
        if own:
            pool.shutdown(wait=False, cancel_futures=True)


STATUS_STYLE = {
    "ok": "green",
    "no access": "bold yellow",
    "unavailable": "dim",
    "not configured": "dim",
    "error": "bold red",
}


def status_text(result: PanelResult, needs: str = "") -> Text:
    style = STATUS_STYLE.get(result.status, "red")
    t = Text(result.status.upper(), style=style)
    if result.message:
        t.append("\n" + result.message, style="dim")
    if result.status == "no access" and needs:
        t.append(f"\nneeds: {needs}", style="yellow")
    if note := retry_note(result):
        t.append(f"\n{note}", style="dim")
    return t


class _FlexTable(Table):
    """A table whose flex column's cells are cut with … rather than wrapped, and
    whose strings are literal text: a run named "[/INST] step" raised MarkupError
    at render time when a plain str cell was parsed as Rich markup."""

    flex = 0

    def add_row(self, *cells: Any, **kwargs: Any) -> None:
        cells = [Text(c) if isinstance(c, str) else c for c in cells]
        if self.flex < len(cells) and isinstance(cells[self.flex], (str, Text)):
            cell = cells[self.flex]
            cell = cell.copy() if isinstance(cell, Text) else Text(cell)
            cell.no_wrap, cell.overflow = True, "ellipsis"
            cells[self.flex] = cell
        super().add_row(*cells, **kwargs)


def table(*columns: tuple[str, str], header_style: str = "bold cyan", flex: int = 0) -> Table:
    """A borderless table at its natural width, so its numbers sit next to their
    names. When the width runs short, only the flex column (by default the first,
    a name) gives way; the others are never cut."""
    t = _FlexTable(box=None, pad_edge=False, header_style=header_style)
    t.flex = flex
    for i, (name, justify) in enumerate(columns):
        if i == flex:  # wrappable, so the table shrinks it first; its cells don't wrap
            t.add_column(name, justify=justify, overflow="ellipsis")
        else:
            t.add_column(name, justify=justify, no_wrap=True, min_width=len(name))
    return t
