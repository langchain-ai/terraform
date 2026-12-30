"""Tabbed screen layout, the refresh and key loop, and the --check report."""

from __future__ import annotations

import os
import select
import sys
import time
from collections.abc import Callable
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
from dataclasses import dataclass, field
from datetime import datetime
from typing import Any

from rich import box
from rich.align import Align
from rich.console import Console, ConsoleOptions, Group, RenderableType, RenderResult
from rich.layout import Layout
from rich.live import Live
from rich.padding import Padding
from rich.rule import Rule
from rich.table import Table
from rich.text import Text

from . import __version__, fmt, theme
from .cloud import make_adapter
from .cloud.base import CloudAdapter
from .cloud.panels import build_cloud_panels
from .cluster import ClusterPage, sections
from .config import Config
from .glance import RANGES, GlancePage, Sort, View, range_action, sort_action, span_text
from .kube import Discovery
from .langsmith import Windowed, build_langsmith_panels
from .panel import Panel, PanelResult, backoff, run_panel, run_panels
from .theme import (
    ACCENT,
    BOLD_FAIL,
    BRAND,
    CHIP,
    CHIP_WARN,
    FAIL,
    FAINT,
    G_OK,
    HEAD,
    KEY,
    LABEL,
    MARK,
    MARK_WIDTH,
    OK,
    STATUS_STYLE,
    TAB_ON,
    TEXT,
    WARN,
    grounded,
    terminal_ground,
)

# Each tab's page: everything at a glance, the infrastructure under the install, then
# LangSmith and SmithDB in depth.
TABS: list[tuple[str, str]] = [
    ("Glance", "glance"),
    ("Cluster", "cluster"),
    ("LangSmith", "langsmith"),
]
# Columns and rows from which the header grows into the k9s-style block with the mark. It
# was 170 by 50, which no laptop terminal reaches: the logo header never showed.
TALL = (120, 40)
FACTS_WIDTH = 100  # the tall header's facts column: a long adapter line is cut, not the keys
# Shown on the glance page, so the Cluster tab doesn't repeat them.
GLANCE_KEYS = {"ls_vitals", "cluster_resources", "nodes", "k8s_pods", "pod_metrics", "pod_activity", "log_rate",
               "ls_health", "ls_rate", "ls_activity", "ls_errors", "datastores", "storage", "k8s_events",
               "k8s_scaling", "k8s_workloads"}


def tab_index(name: str) -> int:
    for i, (title, _) in enumerate(TABS):
        if title.lower().startswith(name.lower()):
            return i
    raise ValueError(f"no tab {name!r}; tabs: {', '.join(t for t, _ in TABS)}")


def build_panels(cfg: Config, *, ls_session: Any = None,
                 adapter: CloudAdapter | None = None) -> tuple[list[Panel], CloudAdapter]:
    """Every panel, sharing one cloud adapter and one discovery of the install."""
    adapter = adapter or make_adapter(cfg)
    discovery = Discovery(adapter.kube_get, cfg.langsmith_version, located=cfg.datastores,
                          url_override=cfg.langsmith_url)

    def cluster_version() -> str:
        inst = discovery.peek()
        return inst.version if inst else ""

    # cfg.langsmith_url is the URL the operator confirmed; K can set it while panels run.
    panels = build_langsmith_panels(cfg.langsmith,
                                    lambda: cfg.langsmith_url or discovery.get().langsmith_url,
                                    cluster_version, session=ls_session,
                                    pinned=lambda: bool(cfg.langsmith_url))
    return build_cloud_panels(adapter, discovery) + panels, adapter


@dataclass
class Runtime:
    """One connection's dashboard: its config, adapter and panels, and what they
    last fetched. error says why it couldn't start (it then has no panels)."""

    name: str
    cfg: Config | None
    panels: list[Panel] = field(default_factory=list)
    adapter: CloudAdapter | None = None
    error: list[str] = field(default_factory=list)
    results: dict[str, PanelResult] = field(default_factory=dict)
    due: dict[str, float] = field(default_factory=dict)
    running: dict[str, Any] = field(default_factory=dict)
    view: View = field(default_factory=lambda: View())
    failures: dict[str, int] = field(default_factory=dict)  # failed fetches in a row, by panel

    def take(self, key: str, result: PanelResult, interval: float, now: float) -> None:
        """Keeps a finished fetch. A panel that keeps failing waits twice as long
        each time, up to MAX_BACKOFF, so a broken endpoint isn't asked every few
        seconds; one success puts it back on its interval. now is monotonic."""
        if result.ok or result.status == "not configured":  # the latter asks nothing
            self.failures.pop(key, None)
        else:
            n = self.failures[key] = self.failures.get(key, 0) + 1
            if interval != float("inf"):
                wait = backoff(n, interval)
                self.due[key] = max(self.due.get(key, 0.0), now + wait)
                result.retry_at = time.time() + (self.due[key] - now)
        self.results[key] = result

    def window(self) -> int | None:
        """The LangSmith window its panels read, in minutes."""
        for p in self.panels:
            if isinstance(p, Windowed):
                return p.minutes or (self.cfg.langsmith.window_minutes if self.cfg else None)
        return None

    def set_window(self, minutes: int) -> bool:
        """Points its windowed panels at minutes and reads them again now. Their
        last results stay until then: each says the window it covers.
        False when it already reads that window."""
        if self.window() == minutes:
            return False
        for p in self.panels:
            if isinstance(p, Windowed):
                p.minutes = minutes
                self.failures.pop(p.key, None)
                self.due[p.key] = 0.0
        return True

    def health(self) -> str:
        """The dot for its name in the switcher (see _DOT): fail when a panel it
        relies on failed, idle while nothing has come back, else ok. The config
        menu reads "fail"."""
        if self.error:
            return "fail"
        needed = [r for k, r in self.results.items()
                  if not next((p.optional for p in self.panels if p.key == k), False)]
        if not needed:
            return "idle"
        return "fail" if any(r.status in ("no access", "error") for r in needed) else "ok"


_DOT = {"fail": FAIL, "ok": OK, "idle": LABEL}  # Runtime.health() as a brand color


# A connection that isn't shown refreshes this many times slower.
BACKGROUND = 3.0


# Refresh rates u/U steps through, in seconds; 0 pauses (r still refreshes).
RATES = (2.0, 5.0, 10.0, 30.0, 60.0, 0.0)
BASE_RATE = 10.0  # the rate panels' own intervals are written for


def every(p: Panel, rate: float) -> float:
    """How often a panel refreshes at this rate: its own interval scaled by rate/10s,
    never more often than the rate itself; inf when paused."""
    if rate <= 0:
        return float("inf")
    return max(rate, (p.interval or BASE_RATE) * rate / BASE_RATE)


def rate_text(rate: float) -> str:
    if rate <= 0:
        return "paused"
    return f"{rate / 60:g}m" if rate >= 60 and rate % 60 == 0 else f"{rate:g}s"


def rate_action(rate: float, action: str, rates: tuple[float, ...] = RATES) -> float:
    """rate:next steps to the next slower rate, then paused (wrapping); rate:prev back."""
    if action not in ("rate:next", "rate:prev"):
        return rate
    steps = sorted({r for r in rates if r > 0} | ({rate} if rate > 0 else set())) + [0.0]
    i = steps.index(rate) if rate in steps else 0
    return steps[(i + (1 if action == "rate:next" else -1)) % len(steps)]


class _TabBar:
    """The tab bar, in the widest form that fits: full words, then shorter hints,
    then the keys alone, so the controls are never cut off."""

    def __init__(self, tab: int, span: float, rate: float, view: View | None = None,
                 many: bool = False, back: bool = False, ask_key: bool = False):
        self.tab, self.span, self.rate, self.view, self.many = tab, span, rate, view, many
        self.back, self.ask_key = back, ask_key

    def form(self, level: int) -> Text:
        bar = Text(no_wrap=True, overflow="ellipsis")
        for i, (title, _) in enumerate(TABS):
            bar.append(f" {i + 1} {title} " if level < 2 else f" {i + 1} {title[0]} ",
                       style=TAB_ON if i == self.tab else LABEL)
            bar.append(" ")
        bar.append("  every " if level < 2 else " ", style=LABEL)
        bar.append(f" {rate_text(self.rate)} ", style=CHIP_WARN if self.rate <= 0 else CHIP)
        bar.append(" u/U", style=LABEL)
        if TABS[self.tab][1] == "glance":
            # One window for the page: the charts and LangSmith's run totals.
            bar.append("  window " if level < 2 else "  ", style=LABEL)
            for r in RANGES:
                if level < 1 or r == self.span:
                    bar.append(f" {span_text(r)} ", style=CHIP if r == self.span else LABEL)
            bar.append(" t/T", style=LABEL)
            bar.append("   " if level < 1 else "  ")  # three tab names no longer fit 120 columns
            where = self.view.where() if self.view else None
            if where:
                title, above, below = where
                bar.append(f" ▶ {title} ", style=CHIP)
                bar.append(f" {'↑' + str(above) if above else ''}"
                           f"{' ' if above and below else ''}{'↓' + str(below) if below else ''}",
                           style=ACCENT)
                bar.append("  Tab next ↑/↓ scroll  " if level < 1 else " Tab ↑/↓  ",
                           style=LABEL)
            else:
                bar.append("nothing to scroll  " if level < 1 else "", style=LABEL)
            hints = ((("s/S", " sort, "), ("c", " cpu "), ("m", " mem "), ("n", " name "),
                      ("a", " auto")) if level < 1 else (("s/S c m n a", " sort"),))
            for key, word in hints:
                bar.append(key, style=KEY)
                bar.append(word, style=LABEL)
        q = "q menu" if self.back else "q quit"
        bar.append("   ←/→ tabs · r refresh · " if level < 2 else "  ←/→ r ", style=LABEL)
        if self.ask_key:  # only while there is no key to add
            bar.append("K", style=KEY)
            bar.append(" key · " if level < 2 else " ", style=LABEL)
        bar.append(q if level < 2 else "q", style=LABEL)
        if self.many:
            bar.append(" · [/] connection" if level < 2 else " [ ]", style=LABEL)
        return bar

    def __rich_console__(self, console: Console, options: ConsoleOptions) -> RenderResult:
        for level in range(3):
            bar = self.form(level)
            if bar.cell_len <= options.max_width:
                break
        yield bar


def _tab_bar(tab: int, span: float = RANGES[0], rate: float = BASE_RATE,
             view: View | None = None, many: bool = False, back: bool = False,
             ask_key: bool = False) -> _TabBar:
    return _TabBar(tab, span, rate, view, many, back, ask_key)


# Feeds whose age the header shows, by panel key.
FRESHNESS = (("k8s_pods", "pods"), ("pod_metrics", "metrics"), ("pod_activity", "logs"),
             ("cluster_resources", "cluster"), ("ls_health", "langsmith"))


def _freshness(cfg: Config, by_key: dict[str, Panel], results: dict[str, PanelResult],
               now: float, rate: float | None = None, label: bool = True) -> Text:
    """How long since each main feed was last fetched: green while on schedule,
    yellow when a fetch is overdue, red when well overdue."""
    t = Text()
    if label:
        t.append(" updated ", style=LABEL)
    first = True
    for key, label in FRESHNESS:
        p = by_key.get(key)
        if p is None:
            continue
        if not first:
            t.append(" · ", style=FAINT)
        first = False
        r = results.get(key)
        t.append(f"{label} ", style=LABEL)
        if r is None:
            t.append("…", style=LABEL)
            continue
        age = max(0.0, now - r.fetched_at)
        due = every(p, cfg.refresh_seconds if rate is None else rate)
        style = OK if age <= due * 1.5 + 5 else (WARN if age <= due * 3 + 10 else BOLD_FAIL)
        if due == float("inf"):
            style = LABEL  # paused: age is expected to grow
        if not r.ok:
            style = WARN
        t.append(fmt.ago_seconds(age), style=style)
    return t


def where(cfg: Config, adapter: CloudAdapter | None) -> str:
    """The context and the API server's host. The server needs a built adapter, so a
    connection that failed to start shows its context alone."""
    creds = getattr(adapter, "creds", None)
    if creds is None:
        return cfg.context or "current context"
    # A connection named for its context read "reed-lab-nas  reed-lab-nas · priestess".
    if creds.context == cfg.connection:
        return creds.host_port[0]
    return f"{creds.context} · {creds.host_port[0]}"


def kind(adapter: CloudAdapter) -> str:
    """Which adapter reads the cluster and how it signs in, for the header's end: the
    context and server are already at its start, so describe() would say them twice."""
    creds = getattr(adapter, "creds", None)
    if creds is None or not adapter.name:
        return adapter.describe()
    return f"{adapter.name} · {creds.login}"


class _Screen:
    """One tab, filling the screen. The header is two rows, or the k9s-style block
    (key/value facts, the key hints, the mark) from TALL up: a tall terminal can
    spare the rows and a short one cannot, so the size is read at draw time."""

    def __init__(self, header: Text, tall: Callable[[], RenderableType], bar: _TabBar,
                 body: RenderableType):
        self.header, self.tall, self.bar, self.body = header, tall, bar, body

    def __rich_console__(self, console: Console, options: ConsoleOptions) -> RenderResult:
        big = (options.max_width >= TALL[0]
               and (options.height or options.max_height) >= TALL[1])
        screen = Layout()
        top = ([Layout(self.tall(), size=len(MARK)), Layout(Rule(style=FAINT, characters="─"), size=1)]
               if big else [Layout(self.header, size=1)])
        screen.split_column(*top, Layout(self.bar, size=1), Layout(self.body))
        yield from console.render(screen, options)


def _ls_version(cfg: Config, results: dict[str, PanelResult]) -> str:
    r = results.get("ls_health")
    version = ((r.data or {}).get("info") or {}).get("version") if r and r.ok else None
    return version or cfg.langsmith_version or "?"


def _tall_header(cfg: Config, adapter: CloudAdapter, results: dict[str, PanelResult],
                 by_key: dict[str, Panel], now: float, rate: float, name: Text,
                 many: bool, ask_key: bool = False) -> RenderableType:
    """The k9s-style header: the facts about what is being watched on the left, the
    keys in the middle, the mark on the right. One row shorter than the mark would
    cut it, so it is exactly len(MARK) rows."""
    creds = getattr(adapter, "creds", None)
    facts = [name]
    for label, value in (("context", creds.context if creds else cfg.context or "current"),
                         ("server", creds.host_port[0] if creds else "-"),
                         ("adapter", adapter.describe()),
                         ("langsmith", f"v{_ls_version(cfg, results)}"),
                         ("refresh", rate_text(rate))):
        facts.append(Text.assemble((f"{label:<10}", LABEL), (value, TEXT), no_wrap=True,
                                   overflow="ellipsis"))
    fresh = Text(no_wrap=True, overflow="ellipsis")
    fresh.append(f"{'updated':<10}", style=LABEL)
    fresh.append(f"{datetime.fromtimestamp(now):%H:%M:%S}  ", style=TEXT)
    fresh.append_text(_freshness(cfg, by_key, results, now, rate, label=False))
    facts.append(fresh)
    hints = [(f"1-{len(TABS)}", "tab"), ("←/→", "next tab"), ("t/T", "window"), ("u/U", "refresh rate"),
             ("s/S", "sort pods"), ("Tab ↑/↓", "scroll a section"), ("p", "placeholders"),
             ("r", "refresh now"), ("q", "quit")]
    if many:
        hints.insert(-1, ("[/]", "connection"))
    if ask_key:
        hints.insert(-1, ("K", "add the API key"))
    keys = Table.grid(padding=(0, 1))
    keys.add_column(style=ACCENT, no_wrap=True)
    keys.add_column(style=LABEL, no_wrap=True)
    for key, what in hints:
        keys.add_row(Text(f"<{key}>"), Text(what))
    mark = Text("\n".join(MARK), style=BRAND, no_wrap=True)
    return _TallHeader(Group(*facts), keys, mark)


KEYS_WIDTH = 30
HEADER_GAP = 3


class _TallHeader:
    """Facts and keys side by side, the mark at the edge. Rich shrinks every column of a
    grid that is too wide, the mark's and the keys' included: at 120 columns it cut the
    mark. So the facts column takes only what the keys and the mark leave."""

    def __init__(self, facts: RenderableType, keys: RenderableType, mark: RenderableType):
        self.facts, self.keys, self.mark = facts, keys, mark

    def __rich_console__(self, console: Console, options: ConsoleOptions) -> RenderResult:
        room = options.max_width - KEYS_WIDTH - MARK_WIDTH - 2 * HEADER_GAP
        grid = Table.grid(expand=True, padding=(0, HEADER_GAP, 0, 0))
        grid.add_column(width=max(20, min(FACTS_WIDTH, room)), no_wrap=True, overflow="ellipsis")
        grid.add_column(ratio=1, min_width=KEYS_WIDTH, no_wrap=True)
        grid.add_column(width=MARK_WIDTH)
        grid.add_row(self.facts, self.keys, self.mark)
        yield grid


def render_screen(cfg: Config, panels: list[Panel], results: dict[str, PanelResult],
                  adapter: CloudAdapter, last_refresh: float | None = None,
                  tab: int = 0, sort: Sort = Sort(), span: float = RANGES[0],
                  rate: float | None = None, view: View | None = None,
                  switcher: list[tuple[str, str]] | None = None, back: bool = False,
                  ask_key: bool = False, placeholders: bool | None = None) -> _Screen:
    """One tab, filling the screen: a header, the tab bar, then the tab's panels.

    switcher, when several connections run, is each one's (name, style); the
    shown one is cfg.connection. ask_key: K adds the API key, which is missing.
    placeholders: whether the LangSmith tab draws boxes for missing features
    (default: cfg.placeholders).
    """
    placeholders = cfg.placeholders if placeholders is None else placeholders
    rate = cfg.refresh_seconds if rate is None else rate
    by_key = {p.key: p for p in panels}
    now = last_refresh or time.time()
    # Identity first and the adapter last: on a narrow terminal the end is cut, and
    # which cluster this is matters more than which cloud API reads it.
    header = _header(cfg.connection, switcher, where(cfg, adapter))
    header.append(f" {datetime.fromtimestamp(now):%H:%M:%S} ", style=f"bold {TEXT}")
    header.append_text(_freshness(cfg, by_key, results, now, rate))
    header.append(f"  {kind(adapter)}", style=LABEL)

    def tall() -> RenderableType:
        return _tall_header(cfg, adapter, results, by_key, now, rate,
                            _header(cfg.connection, switcher), bool(switcher), ask_key)
    _, spec = TABS[tab]
    if spec == "glance":
        optional = frozenset(p.key for p in panels if p.optional)
        return _Screen(header, tall,
                       _tab_bar(tab, span, rate, view, bool(switcher), back, ask_key),
                       GlancePage(results, now, sort, span, view, optional))
    bar = _tab_bar(tab, rate=rate, many=bool(switcher), back=back, ask_key=ask_key)
    if spec == "langsmith":
        return _Screen(header, tall, bar, _LangSmithTab(results, placeholders))
    return _Screen(header, tall, bar,
                   ClusterPage(sections(panels, results, GLANCE_KEYS)))


class _LangSmithTab:
    """The LangSmith tab: deepdive.py draws it at the size the screen gives it. The module is
    imported when drawn so the dashboard runs without it."""

    def __init__(self, results: dict[str, PanelResult], placeholders: bool = False):
        self.results, self.placeholders = results, placeholders

    def __rich_console__(self, console: Console, options: ConsoleOptions) -> RenderResult:
        try:
            from .deepdive import render_langsmith
        except ModuleNotFoundError as e:
            if e.name != f"{__package__}.deepdive":
                raise
            yield Text("langsmith tab not built yet", style=LABEL)
            return
        yield render_langsmith(self.results, options.max_width,
                               options.height or options.max_height, self.placeholders)


def _header(shown: str, switcher: list[tuple[str, str]] | None, at: str = "") -> Text:
    """smithtop, then the connection shown, or every connection with the shown one lit,
    then where it is (context and server) when that is given."""
    header = Text(no_wrap=True, overflow="ellipsis")
    header.append(" smithtop ", style=CHIP)
    if switcher:
        for name, style in switcher:
            if name == shown:
                header.append(f" {G_OK} {name} ", style=TAB_ON)
            else:
                header.append(" " + G_OK, style=_DOT.get(style, style))
                header.append(f" {name} ", style=LABEL)
    elif shown:
        header.append(f" {shown}", style=f"bold {TEXT}")
    if at:
        header.append(f"  {at}", style=TEXT if not (shown or switcher) else LABEL)
    return header


def splash(rt: Runtime) -> RenderableType:
    """What is drawn until the first panel answers: the mark, the name, and which
    cluster is being read. A cluster that is slow to answer used to leave a header
    over an empty page, which looked like a dead dashboard."""
    words = Text()
    words.append("smithtop", style=f"bold {TEXT}")
    words.append(f"  {__version__}\n\n", style=LABEL)
    if rt.cfg is not None:
        words.append(f"{rt.name}  " if rt.name else "", style=f"bold {TEXT}")
        words.append(f"{where(rt.cfg, rt.adapter)}\n", style=LABEL)
    words.append("reading the cluster…", style=LABEL)
    grid = Table.grid(padding=(0, 3))
    grid.add_column(no_wrap=True)
    grid.add_column(vertical="middle", no_wrap=True)
    grid.add_row(Text("\n".join(MARK), style=BRAND, no_wrap=True), words)
    return Align.center(grid, vertical="middle")


def render_failed(rt: Runtime, switcher: list[tuple[str, str]] | None = None,
                  back: bool = False) -> Layout:
    """A connection that couldn't start: why, and how to fix it."""
    header = _header(rt.name, switcher)
    body = Text()
    body.append(f"{rt.name} isn't running\n\n", style=BOLD_FAIL)
    for line in rt.error:
        body.append(line + "\n")
    body.append("\nrun ", style=LABEL)
    body.append(f"smithtop -C {rt.name} --check", style="bold")
    body.append(f" for the details · [/] other connections · q {'menu' if back else 'quit'}",
                style=LABEL)
    screen = Layout()
    screen.split_column(Layout(header, size=1), Layout(Padding(body, (1, 2))))
    return screen


# Key bytes to actions. Arrow keys and Shift-Tab arrive as escape sequences.
_SEQUENCES = {b"\x1b[C": "next", b"\x1b[D": "prev", b"\x1b[Z": "focus:prev", b"\x1bOC": "next",
              b"\x1bOD": "prev", b"\t": "focus:next", b"l": "next", b"h": "prev",
              # K, not k: k is scroll-up beside j, as in vim, k9s and the menus.
              b"\x1b[A": "scroll:up", b"\x1bOA": "scroll:up", b"k": "scroll:up", b"K": "key",
              b"\x1b[B": "scroll:down", b"\x1bOB": "scroll:down", b"j": "scroll:down",
              b"\x1b[5~": "scroll:pgup", b"\x1b[6~": "scroll:pgdn", b" ": "scroll:pgdn",
              b"\x1b[H": "scroll:home", b"\x1b[1~": "scroll:home", b"\x1bOH": "scroll:home",
              b"g": "scroll:home", b"\x1b[F": "scroll:end", b"\x1b[4~": "scroll:end",
              b"\x1bOF": "scroll:end", b"G": "scroll:end",
              b"q": "quit", b"Q": "quit", b"\x03": "quit", b"r": "refresh", b"R": "refresh",
              b"s": "sort:next", b"S": "sort:reverse", b"c": "sort:cpu", b"m": "sort:mem",
              b"n": "sort:name", b"a": "sort:auto", b"t": "range:next", b"T": "range:prev",
              b"u": "rate:next", b"U": "rate:prev", b"]": "conn:next", b"[": "conn:prev",
              b"p": "placeholders", b"P": "placeholders"}


def parse_keys(data: bytes) -> list[str]:
    """Actions in a chunk read from the terminal: next, prev, quit, refresh, or tab:<n>."""
    actions, i = [], 0
    while i < len(data):
        for seq, action in _SEQUENCES.items():
            if data.startswith(seq, i):
                actions.append(action)
                i += len(seq)
                break
        else:
            ch = data[i:i + 1]
            if ch.isdigit() and 1 <= int(ch) <= len(TABS):
                actions.append(f"tab:{int(ch) - 1}")
            elif ch == b"\x1b" and data[i + 1:i + 2] == b"[":  # skip other sequences
                j = i + 2
                while j < len(data) and not (0x40 <= data[j] <= 0x7e):
                    j += 1
                i = j
            i += 1
    return actions


def next_tab(tab: int, action: str) -> int:
    if action == "next":
        return (tab + 1) % len(TABS)
    if action == "prev":
        return (tab - 1) % len(TABS)
    if action.startswith("tab:"):
        return int(action[4:])
    return tab


@contextmanager
def _raw_keys():
    """Puts stdin in cbreak mode so single key presses arrive; yields its fd or None."""
    if not sys.stdin.isatty():
        yield None
        return
    import termios
    import tty
    fd = sys.stdin.fileno()
    saved = termios.tcgetattr(fd)
    try:
        tty.setcbreak(fd)
        yield fd
    finally:
        termios.tcsetattr(fd, termios.TCSADRAIN, saved)


def run_dashboard(runtimes: list[Runtime], *, once: bool = False, tab: int | None = None,
                  console: Console | None = None, back: bool = False,
                  on_key: Callable[[Runtime], bool] | None = None) -> str:
    """Draws one or more connections; several share the screen, [ and ] switch.

    on_key, when given, is what K does on the shown connection (ask for its API key);
    it runs with the screen released and says whether a key was saved.

    Returns "back" when q left it (back: a menu opened it, and q returns there)
    and "quit" on q without a menu, Ctrl-C, or after --once.
    """
    console = console or Console()
    live = [rt for rt in runtimes if not rt.error]
    timeout = max([10.0] + [rt.cfg.refresh_seconds * 3 for rt in live])
    pool = ThreadPoolExecutor(max_workers=max(4, sum(len(rt.panels) for rt in live)))
    try:
        if once:
            # Piped output has no size: use $LINES when set, else 50.
            height = (console.size.height if console.is_terminal or os.environ.get("LINES")
                      else 50)
            for rt in runtimes:
                if rt.error:
                    console.print(render_failed(rt, _switcher(runtimes)), height=12)
                    continue
                rt.results = run_panels(rt.panels, timeout=timeout, pool=pool)
            for rt in live:
                for t in ([tab] if tab is not None else range(len(TABS))):
                    console.print(render_screen(rt.cfg, rt.panels, rt.results, rt.adapter,
                                                time.time(), t,
                                                switcher=_switcher(runtimes)), height=height)
            return "quit"
        _live(runtimes, console, pool, tab or 0, back, on_key)
        return "back" if back else "quit"
    except KeyboardInterrupt:
        return "quit"
    finally:
        pool.shutdown(wait=False, cancel_futures=True)


def _switcher(runtimes: list[Runtime]) -> list[tuple[str, str]] | None:
    return [(rt.name, rt.health()) for rt in runtimes] if len(runtimes) > 1 else None


def key_missing(rt: Runtime) -> bool:
    return rt.cfg is not None and not rt.cfg.langsmith.api_key


def frame(rt: Runtime, switcher: list[tuple[str, str]] | None, tab: int, sort: Sort,
          span: float, rate: float, back: bool, ask_key: bool = False,
          placeholders: bool | None = None) -> RenderableType:
    """What the live loop draws for the shown connection: why it isn't running, the
    splash until its first panel has answered, else the dashboard."""
    if rt.error:
        return render_failed(rt, switcher, back)
    if not rt.results:
        return splash(rt)
    return render_screen(rt.cfg, rt.panels, rt.results, rt.adapter, time.time(), tab, sort,
                         span, rate, rt.view, switcher, back, ask_key and key_missing(rt),
                         placeholders)


def _live(runtimes: list[Runtime], console: Console, pool: ThreadPoolExecutor,
          tab: int, back: bool = False, on_key: Callable[[Runtime], bool] | None = None) -> None:
    shown = 0
    first = next((rt.cfg for rt in runtimes if rt.cfg), None)
    sort, span = Sort(), RANGES[0]
    for rt in runtimes:  # the page's one window, whatever a fleet view had set
        rt.set_window(round(span / 60))
    rate = first.refresh_seconds if first else BASE_RATE
    placeholders = first.placeholders if first else True  # p turns them off and on
    for rt in runtimes:
        rt.due = {p.key: 0.0 for p in rt.panels}

    def pace(i: int) -> float:
        """The rate a connection refreshes at: the shown one at the rate, others slower."""
        return rate if i == shown or rate <= 0 else rate * BACKGROUND

    def fetch_due(force: bool = False) -> None:
        """Starts each panel whose interval has passed; slow panels don't hold up others."""
        now = time.monotonic()
        for i, rt in enumerate(runtimes):
            for p in rt.panels:
                fut = rt.running.get(p.key)
                if fut is not None:
                    if not fut.done():
                        continue
                    if not fut.cancelled():  # the fleet view's pool may have stopped
                        rt.take(p.key, fut.result(), every(p, pace(i)), now)
                    del rt.running[p.key]
                if (force and i == shown) or now >= rt.due[p.key]:
                    rt.due[p.key] = now + every(p, pace(i))
                    rt.running[p.key] = pool.submit(run_panel, p)

    def draw() -> RenderableType:
        return grounded(frame(runtimes[shown], _switcher(runtimes), tab, sort, span, rate, back,
                     on_key is not None, placeholders))

    def add_key(live: Live, fd: int | None) -> None:
        """Gives the terminal to on_key (a hidden prompt needs a normal line), then takes
        it back; the LangSmith panels are read again at once when a key was saved."""
        rt = runtimes[shown]
        if on_key is None or rt.error or rt.cfg is None:
            return
        live.stop()
        if fd is not None:
            import termios
            cooked = termios.tcgetattr(fd)
            cooked[3] |= termios.ICANON | termios.ECHO
            termios.tcsetattr(fd, termios.TCSADRAIN, cooked)
        try:
            saved = on_key(rt)
            if saved:
                time.sleep(1.5)  # long enough to read where it went before the screen returns
        finally:
            if fd is not None:
                import tty
                tty.setcbreak(fd)
            live.start(refresh=True)
        if saved:
            for p in rt.panels:
                if p.key.startswith("ls_"):
                    rt.due[p.key] = 0.0
            fetch_due()

    with terminal_ground(), _raw_keys() as fd, Live(draw(), console=console, screen=True,
                                 auto_refresh=False) as live:
        last_draw = 0.0
        while True:
            fetch_due()
            actions: list[str] = []
            if fd is not None:
                ready, _, _ = select.select([fd], [], [], 0.2)
                actions = parse_keys(os.read(fd, 64)) if ready else []
            else:
                time.sleep(0.2)
            if "quit" in actions:
                return
            if "refresh" in actions:
                fetch_due(force=True)
            for a in actions:
                if a == "key":
                    add_key(live, fd)
                    continue
                if a == "placeholders":
                    placeholders = not placeholders
                    continue
                if a in ("conn:next", "conn:prev"):
                    shown = (shown + (1 if a == "conn:next" else -1)) % len(runtimes)
                    # Bring the newly shown connection up to the full rate now.
                    now = time.monotonic()
                    rt = runtimes[shown]
                    for p in rt.panels:
                        rt.due[p.key] = min(rt.due[p.key], now + every(p, rate) / 2)
                    continue
                rt = runtimes[shown]
                if TABS[tab][1] == "glance" and not rt.error and rt.view.act(a):
                    continue
                if a.startswith("focus:"):  # Tab switches tabs where nothing scrolls
                    a = "next" if a == "focus:next" else "prev"
                tab = next_tab(tab, a)
                sort = sort_action(sort, a)
                new_span = range_action(span, a)
                if new_span != span:  # LangSmith's run totals follow the charts
                    span = new_span
                    for r in runtimes:
                        r.set_window(round(span / 60))
                new_rate = rate_action(rate, a)
                if new_rate != rate:
                    # A faster rate takes effect now; a slower one from the next fetch.
                    rate, now = new_rate, time.monotonic()
                    for i, r in enumerate(runtimes):
                        for p in r.panels:
                            r.due[p.key] = min(r.due[p.key], now + every(p, pace(i)))
            # Redraw every second so time-based charts drift left, and at once on a key.
            if actions or time.monotonic() - last_draw >= 1.0:
                live.update(draw(), refresh=True)
                last_draw = time.monotonic()


def _identity(cfg: Config) -> str:
    """Names the cloud credentials the cloud metrics are read as, where there are any."""
    if cfg.cloud == "gcp":
        return f"  google={cfg.service_account or 'own ADC credentials'}"
    if cfg.cloud == "aws":
        return f"  aws={cfg.service_account or 'default profile'}"
    return ""


def run_check(cfg: Config, panels: list[Panel], adapter: CloudAdapter,
              console: Console | None = None) -> int:
    """Fetches every panel once and reports what the credentials can reach.

    Exit code 0 when nothing came back "no access" or "error", else 1.
    """
    console = console or Console()
    console.print(f"[bold]inputs[/]       context={cfg.context or '(current)'}  "
                  f"kubeconfig={cfg.kubeconfig or '$KUBECONFIG'}  cloud={cfg.cloud or '(detect)'}"
                  f"{_identity(cfg)}  version={cfg.langsmith_version or '(detect)'}  "
                  f"[{theme.LABEL}]{cfg.source or 'flags'}[/]")
    console.print(f"[bold]extras[/]       LangSmith API key "
                  f"{'from ' + cfg.langsmith.api_key_source if cfg.langsmith.api_key else 'not set (press K in the dashboard to add one)'}, "
                  f"CA bundle {cfg.langsmith.ca_bundle or 'not set'}")
    results = run_panels(panels, timeout=60)
    console.print(f"[bold]resolved[/]     {adapter.describe()}")
    t = Table(box=box.SIMPLE_HEAD, header_style=HEAD)
    for col in ("panel", "status", "time", "needs", "detail"):
        t.add_column(col, overflow="fold")
    for p in panels:
        r = results[p.key]
        t.add_row(p.title, Text(r.status, style=STATUS_STYLE.get(r.status, FAIL)),
                  f"{r.seconds:.1f}s", p.needs, Text(r.message))
    console.print(t)
    optional = {p.key for p in panels if p.optional}
    bad = [k for k, r in results.items()
           if r.status in ("no access", "error") and k not in optional]
    if bad:
        console.print(f"[{theme.WARN}]{len(bad)} panel(s) could not be reached.[/]")
    else:
        console.print(f"[{theme.OK}]Every configured panel is reachable.[/]")
    return 1 if bad else 0
