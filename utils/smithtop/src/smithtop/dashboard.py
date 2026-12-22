"""Tabbed screen layout, the refresh and key loop, and the --check report."""

from __future__ import annotations

import os
import select
import sys
import time
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
from dataclasses import dataclass, field
from datetime import datetime
from typing import Any

from rich import box
from rich.console import Console, ConsoleOptions, RenderResult
from rich.layout import Layout
from rich.live import Live
from rich.padding import Padding
from rich.table import Table
from rich.text import Text

from . import fmt
from .cloud import make_adapter
from .cloud.base import CloudAdapter
from .cloud.panels import build_cloud_panels
from .config import Config
from .detail import DETAIL_ORDER, DetailPage
from .glance import FOCUS_STYLE, RANGES, GlancePage, Sort, View, range_action, sort_action, span_text
from .kube import Discovery
from .langsmith import Windowed, build_langsmith_panels
from .panel import STATUS_STYLE, Panel, PanelResult, backoff, run_panel, run_panels

# Each tab's page: the glance page, or the Detail page of the panels it doesn't show.
TABS: list[tuple[str, str]] = [
    ("Glance", "glance"),  # everything at once
    ("Detail", "detail"),  # the rest, sized to their content
]
# Shown on the glance page, so the Detail tab doesn't repeat them.
GLANCE_KEYS = {"cluster_resources", "nodes", "k8s_pods", "pod_metrics", "pod_activity", "log_rate",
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
    discovery = Discovery(adapter.kube_get, cfg.langsmith_version, located=cfg.datastores)

    def cluster_version() -> str:
        inst = discovery.peek()
        return inst.version if inst else ""

    panels = build_langsmith_panels(cfg.langsmith, lambda: discovery.get().langsmith_url,
                                    cluster_version, session=ls_session)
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
        """A style for its name in the switcher: red when a panel it relies on
        failed, yellow while nothing has come back, else green."""
        if self.error:
            return "red"
        needed = [r for k, r in self.results.items()
                  if not next((p.optional for p in self.panels if p.key == k), False)]
        if not needed:
            return "grey50"
        return "red" if any(r.status in ("no access", "error") for r in needed) else "green"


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


def _keys(page: str) -> list[str]:
    return sorted(GLANCE_KEYS) if page == "glance" else list(DETAIL_ORDER)


class _TabBar:
    """The tab bar, in the widest form that fits: full words, then shorter hints,
    then the keys alone, so the controls are never cut off."""

    def __init__(self, tab: int, span: float, rate: float, view: View | None = None,
                 many: bool = False, back: bool = False):
        self.tab, self.span, self.rate, self.view, self.many = tab, span, rate, view, many
        self.back = back

    def form(self, level: int) -> Text:
        bar = Text(no_wrap=True, overflow="ellipsis")
        for i, (title, _) in enumerate(TABS):
            bar.append(f" {i + 1} {title} " if level < 2 else f" {i + 1} {title[0]} ",
                       style="bold black on cyan" if i == self.tab else "grey62")
            bar.append(" ")
        bar.append("  every " if level < 2 else " ", style="grey50")
        bar.append(f" {rate_text(self.rate)} ", style="bold black on yellow" if self.rate <= 0
                   else "bold black on magenta")
        bar.append(" u/U", style="grey42")
        if TABS[self.tab][1] == "glance":
            # One window for the page: the charts and LangSmith's run totals.
            bar.append("  window " if level < 2 else "  ", style="grey50")
            for r in RANGES:
                if level < 1 or r == self.span:
                    bar.append(f" {span_text(r)} ", style="bold black on magenta"
                               if r == self.span else "grey50")
            bar.append(" t/T", style="grey42")
            bar.append("   ", style="grey42")
            where = self.view.where() if self.view else None
            if where:
                title, above, below = where
                bar.append(f" ▶ {title} ", style=FOCUS_STYLE)
                bar.append(f" {'↑' + str(above) if above else ''}"
                           f"{' ' if above and below else ''}{'↓' + str(below) if below else ''}",
                           style="bold yellow")
                bar.append("  Tab next ↑/↓ scroll  " if level < 1 else " Tab ↑/↓  ",
                           style="grey42")
            else:
                bar.append("nothing to scroll  " if level < 1 else "", style="grey42")
            hints = ((("s/S", " sort, "), ("c", " cpu "), ("m", " mem "), ("n", " name "),
                      ("a", " auto")) if level < 1 else (("s/S c m n a", " sort"),))
            for key, word in hints:
                bar.append(key, style="bold grey62")
                bar.append(word, style="grey42")
        q = "q menu" if self.back else "q quit"
        bar.append(f"   ←/→ tabs · r refresh · {q}" if level < 2 else "  ←/→ r q",
                   style="grey42")
        if self.many:
            bar.append(" · [/] connection" if level < 2 else " [ ]", style="grey42")
        return bar

    def __rich_console__(self, console: Console, options: ConsoleOptions) -> RenderResult:
        for level in range(3):
            bar = self.form(level)
            if bar.cell_len <= options.max_width:
                break
        yield bar


def _tab_bar(tab: int, span: float = RANGES[0], rate: float = BASE_RATE,
             view: View | None = None, many: bool = False, back: bool = False) -> _TabBar:
    return _TabBar(tab, span, rate, view, many, back)


# Feeds whose age the header shows, by panel key.
FRESHNESS = (("k8s_pods", "pods"), ("pod_metrics", "metrics"), ("pod_activity", "logs"),
             ("cluster_resources", "cluster"), ("ls_health", "langsmith"))


def _freshness(cfg: Config, by_key: dict[str, Panel], results: dict[str, PanelResult],
               now: float, rate: float | None = None) -> Text:
    """How long since each main feed was last fetched: green while on schedule,
    yellow when a fetch is overdue, red when well overdue."""
    t = Text()
    t.append(" updated ", style="grey50")
    first = True
    for key, label in FRESHNESS:
        p = by_key.get(key)
        if p is None:
            continue
        if not first:
            t.append(" · ", style="grey35")
        first = False
        r = results.get(key)
        t.append(f"{label} ", style="grey62")
        if r is None:
            t.append("…", style="grey50")
            continue
        age = max(0.0, now - r.fetched_at)
        due = every(p, cfg.refresh_seconds if rate is None else rate)
        style = "green" if age <= due * 1.5 + 5 else ("yellow" if age <= due * 3 + 10
                                                       else "bold red")
        if due == float("inf"):
            style = "grey62"  # paused: age is expected to grow
        if not r.ok:
            style = "yellow"
        t.append(fmt.ago_seconds(age), style=style)
    return t


def render_screen(cfg: Config, panels: list[Panel], results: dict[str, PanelResult],
                  adapter: CloudAdapter, last_refresh: float | None = None,
                  tab: int = 0, sort: Sort = Sort(), span: float = RANGES[0],
                  rate: float | None = None, view: View | None = None,
                  switcher: list[tuple[str, str]] | None = None, back: bool = False) -> Layout:
    """One tab, filling the screen: a header, the tab bar, then the tab's panels.

    switcher, when several connections run, is each one's (name, style); the
    shown one is cfg.connection.
    """
    rate = cfg.refresh_seconds if rate is None else rate
    by_key = {p.key: p for p in panels}
    now = last_refresh or time.time()
    header = _header(cfg.connection, switcher)
    header.append(f" {datetime.fromtimestamp(now):%H:%M:%S} ", style="bold")
    header.append_text(_freshness(cfg, by_key, results, now, rate))
    header.append(f"  {adapter.describe()}", style="magenta")
    _, spec = TABS[tab]
    if spec == "glance":
        screen = Layout()
        screen.split_column(Layout(header, size=1),
                            Layout(_tab_bar(tab, span, rate, view, bool(switcher), back),
                                   size=1),
                            Layout(GlancePage(results, now, sort, span, view)))
        return screen
    # The Detail page: its own panels, then any panel no page names.
    keys = [k for k in DETAIL_ORDER if k in by_key]
    keys += [p.key for p in panels if p.key not in GLANCE_KEYS and p.key not in DETAIL_ORDER]
    screen = Layout()
    screen.split_column(Layout(header, size=1),
                        Layout(_tab_bar(tab, rate=rate, many=bool(switcher), back=back),
                               size=1),
                        Layout(DetailPage([(by_key[k], results.get(k)) for k in keys])))
    return screen


def _header(shown: str, switcher: list[tuple[str, str]] | None) -> Text:
    """smithtop, then the connection shown, or every connection with the shown one lit."""
    header = Text(no_wrap=True, overflow="ellipsis")
    header.append(" smithtop ", style="bold black on cyan")
    if switcher:
        for name, style in switcher:
            if name == shown:
                header.append(f" ● {name} ", style="bold black on magenta")
            else:
                header.append(" ●", style=style)
                header.append(f" {name} ", style="grey62")
    elif shown:
        header.append(f" {shown} ", style="bold black on magenta")
    return header


def render_failed(rt: Runtime, switcher: list[tuple[str, str]] | None = None,
                  back: bool = False) -> Layout:
    """A connection that couldn't start: why, and how to fix it."""
    header = _header(rt.name, switcher)
    body = Text()
    body.append(f"{rt.name} isn't running\n\n", style="bold red")
    for line in rt.error:
        body.append(line + "\n")
    body.append("\nrun ", style="grey50")
    body.append(f"smithtop -C {rt.name} --check", style="bold")
    body.append(f" for the details · [/] other connections · q {'menu' if back else 'quit'}",
                style="grey50")
    screen = Layout()
    screen.split_column(Layout(header, size=1), Layout(Padding(body, (1, 2))))
    return screen


# Key bytes to actions. Arrow keys and Shift-Tab arrive as escape sequences.
_SEQUENCES = {b"\x1b[C": "next", b"\x1b[D": "prev", b"\x1b[Z": "focus:prev", b"\x1bOC": "next",
              b"\x1bOD": "prev", b"\t": "focus:next", b"l": "next", b"h": "prev",
              b"\x1b[A": "scroll:up", b"\x1bOA": "scroll:up", b"k": "scroll:up",
              b"\x1b[B": "scroll:down", b"\x1bOB": "scroll:down", b"j": "scroll:down",
              b"\x1b[5~": "scroll:pgup", b"\x1b[6~": "scroll:pgdn", b" ": "scroll:pgdn",
              b"\x1b[H": "scroll:home", b"\x1b[1~": "scroll:home", b"\x1bOH": "scroll:home",
              b"g": "scroll:home", b"\x1b[F": "scroll:end", b"\x1b[4~": "scroll:end",
              b"\x1bOF": "scroll:end", b"G": "scroll:end",
              b"q": "quit", b"Q": "quit", b"\x03": "quit", b"r": "refresh", b"R": "refresh",
              b"s": "sort:next", b"S": "sort:reverse", b"c": "sort:cpu", b"m": "sort:mem",
              b"n": "sort:name", b"a": "sort:auto", b"t": "range:next", b"T": "range:prev",
              b"u": "rate:next", b"U": "rate:prev", b"]": "conn:next", b"[": "conn:prev"}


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
                  console: Console | None = None, back: bool = False) -> str:
    """Draws one or more connections; several share the screen, [ and ] switch.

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
        _live(runtimes, console, pool, tab or 0, back)
        return "back" if back else "quit"
    except KeyboardInterrupt:
        return "quit"
    finally:
        pool.shutdown(wait=False, cancel_futures=True)


def _switcher(runtimes: list[Runtime]) -> list[tuple[str, str]] | None:
    return [(rt.name, rt.health()) for rt in runtimes] if len(runtimes) > 1 else None


def _live(runtimes: list[Runtime], console: Console, pool: ThreadPoolExecutor,
          tab: int, back: bool = False) -> None:
    shown = 0
    first = next((rt.cfg for rt in runtimes if rt.cfg), None)
    sort, span = Sort(), RANGES[0]
    for rt in runtimes:  # the page's one window, whatever a fleet view had set
        rt.set_window(round(span / 60))
    rate = first.refresh_seconds if first else BASE_RATE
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

    def draw() -> Layout:
        rt = runtimes[shown]
        switcher = _switcher(runtimes)
        if rt.error:
            return render_failed(rt, switcher, back)
        return render_screen(rt.cfg, rt.panels, rt.results, rt.adapter, time.time(), tab, sort,
                             span, rate, rt.view, switcher, back)

    with _raw_keys() as fd, Live(draw(), console=console, screen=True,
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
    """Names the credentials the check runs as, in the cloud's own terms."""
    if cfg.cloud == "gcp":
        return f"service account={cfg.service_account or '(none: own ADC credentials)'}"
    if cfg.cloud == "aws":
        return f"aws profile={cfg.service_account or '(default: $AWS_PROFILE or SSO)'}"
    return f"kubeconfig={cfg.kubeconfig or '(default: $KUBECONFIG or ~/.kube/config)'}"


def run_check(cfg: Config, panels: list[Panel], adapter: CloudAdapter,
              console: Console | None = None) -> int:
    """Fetches every panel once and reports what the credentials can reach.

    Exit code 0 when nothing came back "no access" or "error", else 1.
    """
    console = console or Console()
    console.print(f"[bold]inputs[/]       cloud={cfg.cloud}  cluster={cfg.cluster_endpoint}  "
                  f"{_identity(cfg)}  "
                  f"version={cfg.langsmith_version or '(detect)'}  "
                  f"[dim]{cfg.source or 'flags/environment'}[/]")
    console.print(f"[bold]extras[/]       LangSmith API key "
                  f"{'from ' + cfg.langsmith.api_key_source if cfg.langsmith.api_key else 'not set (workspace panels off)'}, "
                  f"CA bundle {cfg.langsmith.ca_bundle or 'not set'}")
    results = run_panels(panels, timeout=60)
    console.print(f"[bold]resolved[/]     {adapter.describe()}")
    t = Table(box=box.SIMPLE_HEAD, header_style="bold")
    for col in ("panel", "status", "time", "needs", "detail"):
        t.add_column(col, overflow="fold")
    for p in panels:
        r = results[p.key]
        t.add_row(p.title, Text(r.status, style=STATUS_STYLE.get(r.status, "red")),
                  f"{r.seconds:.1f}s", p.needs, r.message)
    console.print(t)
    optional = {p.key for p in panels if p.optional}
    bad = [k for k, r in results.items()
           if r.status in ("no access", "error") and k not in optional]
    if bad:
        console.print(f"[yellow]{len(bad)} panel(s) could not be reached.[/]")
    else:
        console.print("[green]Every configured panel is reachable.[/]")
    return 1 if bad else 0
