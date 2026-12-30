"""The fleet view: every shown connection on one page, one card each.

Each card has the connection's name and how it's doing, the cluster's CPU and
memory and the glance page's status rows, then LangSmith: up or down, and the
rows the API key can read, as in the glance page's LANGSMITH block. A connection fetches only what its
card shows; Enter opens its full dashboard. v picks which connections are
shown, and the choice is saved in the folder (see Store.hidden).
"""

from __future__ import annotations

import os
import select
import time
from collections.abc import Callable
from concurrent.futures import ThreadPoolExecutor

from rich import box
from rich.console import Console, ConsoleOptions, Group, RenderableType, RenderResult
from rich.live import Live
from rich.panel import Panel as Box
from rich.rule import Rule
from rich.segment import Segment
from rich.text import Text

from . import fmt, menu, theme
from . import health as health_mod
from .cloud.base import unhealthy
from .dashboard import BASE_RATE, Runtime, _raw_keys, every, rate_action, rate_text, run_dashboard
from .dashboard import where as cluster_where
from .glance import (
    RANGES,
    WindowPick,
    _allocatable,
    _cell,
    _ok,
    _status,
    langsmith_view,
    live_head,
    look,
    summary_lines,
    window_head,
)
from .panel import run_panel
from .theme import (
    ACCENT,
    BOLD_FAIL,
    BOLD_OK,
    CHIP,
    CHIP_WARN,
    FAIL,
    FAIL_EDGE,
    FAINT,
    G_FAIL,
    G_OK,
    HEAD,
    KEY,
    LABEL,
    LEVEL_GLYPH,
    LEVEL_STYLE,
    TEXT,
    WARN,
    grounded,
    terminal_ground,
)

# The panels a card shows: no logs and no per-pod metrics, which cost the most.
FLEET_KEYS = {"nodes", "k8s_pods", "k8s_workloads", "k8s_scaling", "ls_health", "ls_instance", "ls_vitals",
              "ls_rate", "ls_activity", "ls_limits", "ls_errors", "datastores", "k8s_events",
              "cluster_resources"}
CARD_W = 66   # the narrowest a card is drawn


def _percent(used: float | None, full: float | None) -> str:
    return f"{used / full * 100:.0f}%" if used is not None and full else "?"


def _usage(rt: Runtime) -> Text:
    """CPU and memory in use, as a share of what the ready nodes can give."""
    res = _ok(rt.results, "cluster_resources")
    t = Text(no_wrap=True, overflow="ellipsis")
    t.append(f"{'usage':<8}", style=LABEL)
    if res is None:
        r = rt.results.get("cluster_resources")
        t.append("loading" if r is None else r.status, style=LABEL)
        return t
    cpu_full, mem_full = _allocatable(_ok(rt.results, "nodes"))
    cpu = res.cpu.usage[-1][1] if res.cpu.usage else None
    mem = res.memory.usage[-1][1] if res.memory.usage else None
    t.append(f"cpu {_percent(cpu, cpu_full)}", style="bold")
    t.append(f" of {fmt.cpu_short(cpu_full)}" if cpu_full else "", style=LABEL)
    t.append(" · ")
    t.append(f"mem {_percent(mem, mem_full)}", style="bold")
    t.append(f" of {fmt.bytes_short(mem_full)}" if mem_full else "", style=LABEL)
    return t


class _LangSmith:
    """The card's LangSmith part, drawn to the card's width. part "live": up or
    down, version, and the live rows (see glance.LangSmithView). part "window":
    the totals over the window and the latest failed run in it."""

    def __init__(self, rt: Runtime, now: float, part: str = "live"):
        self.rt, self.now, self.part = rt, now, part

    def __rich_console__(self, console: Console, options: ConsoleOptions) -> RenderResult:
        r = self.rt.results
        view = langsmith_view(r, keyboard=False)
        if self.part == "window":
            yield from view.window_lines(options.max_width)
            errors = _ok(r, "ls_errors")
            if errors:
                e = errors[0]
                t = Text(no_wrap=True, overflow="ellipsis")
                t.append(f"{'latest error':<14}", style=LABEL)
                t.append(f"{fmt.ago(e.get('start_time'))} ago ", style=LABEL)
                t.append(f"{e.get('project', '?')}/{e.get('name', '?')}: ", style="bold")
                t.append(" ".join(str(e.get("error_preview") or e.get("error") or "").split()),
                         style=FAIL)
                yield t
            elif view.window:
                yield Text(f"{'latest error':<14}none", style=LABEL)
            return
        head = Text(no_wrap=True, overflow="ellipsis")
        head.append("LANGSMITH", style=HEAD)
        h = _ok(r, "ls_health")
        if h is None:
            s = _status(r, "ls_health")
            head.append(f" {s}", style=LABEL if s in ("loading", "not configured") else WARN)
            yield head
            return
        up = bool(h.get("ok"))
        head.append(f" {G_OK} up" if up else f" {G_FAIL} DOWN", style=BOLD_OK if up else BOLD_FAIL)
        head.append(f" {h.get('ms', 0):.0f}ms", style="")
        head.append(f" v{(h.get('info') or {}).get('version') or '?'}", style=LABEL)
        if view.scope.plain:
            head.append("  ")
            head.append_text(view.scope)
        yield head
        if h.get("tls") is False:
            yield Text("TLS not verified: trust the install's CA on this machine (the browser's store), or set CA_BUNDLE", style=WARN)
        yield from view.live_lines(self.now, RANGES[0], options.max_width)


def _section(title: Text) -> Rule:
    return Rule(title, align="left", style=FAINT)


def needs_a_look(rt: Runtime, now: float) -> list[tuple[str, str]]:
    """What a connection's status shows that needs a look: (text, fail|warn|info),
    worst first (see glance.look)."""
    if rt.error:
        return [(rt.error[0], "fail")]
    return look(rt.results, now, frozenset(p.key for p in rt.panels if p.optional))


def attention(rt: Runtime, now: float) -> str:
    """One word for how a connection is doing: fail, warn, ok, or idle while
    nothing has come back."""
    levels = {level for _, level in needs_a_look(rt, now)}
    if "fail" in levels:
        return "fail"
    if not rt.results:
        return "idle"
    return "warn" if "warn" in levels else "ok"


def where(rt: Runtime) -> str:
    return cluster_where(rt.cfg, rt.adapter)


def card(rt: Runtime, now: float, selected: bool) -> Box:
    """One connection: its name, what needs a look, its usage, and the glance
    page's status rows. The dot and border take the color of the worst thing."""
    level = attention(rt, now)
    title = Text()
    title.append(f"{LEVEL_GLYPH[level]} ", style=LEVEL_STYLE[level])
    title.append(f" {rt.name} ", style=CHIP if selected else f"bold {TEXT} on {FAINT}")
    if rt.cfg is not None:
        title.append(f"  {rt.cfg.cloud} · {where(rt)}", style=LABEL)
    title.append(" ")
    fetched = [r.fetched_at for r in rt.results.values()]
    age = Text("not running · Enter for why" if rt.error
               else f"updated {fmt.ago_seconds(now - max(fetched))} ago" if fetched
               else "connecting…", style=LABEL)
    attn = Text(no_wrap=True, overflow="ellipsis")
    for i, (text, lvl) in enumerate(needs_a_look(rt, now)):
        if i:
            attn.append(" · ", style=LABEL)
        elif level in ("fail", "warn"):  # a rollout alone is news, not a warning
            attn.append(f"{LEVEL_GLYPH[level]} ", style=LEVEL_STYLE[level])
        attn.append(text, style=LEVEL_STYLE[lvl])
    if rt.error:
        body: RenderableType = Group(*[Text(line, style=FAIL if i == 0 else "")
                                       for i, line in enumerate(rt.error)])
    else:
        # What's happening now, then what was totalled over the window, so a
        # number is never read as the other kind.
        top = [attn] if attn.plain else []
        view = langsmith_view(rt.results, keyboard=False)
        later = ([_section(window_head(view.minutes, "LangSmith runs · T to change")),
                  _LangSmith(rt, now, "window")]
                 if view.window or _ok(rt.results, "ls_errors") else [])
        body = Group(*top, _section(live_head(RANGES[0])), _usage(rt),
                     *summary_lines(rt.results, now, logs=False, langsmith=False),
                     _LangSmith(rt, now), *later)
    border = (ACCENT if selected else FAIL_EDGE if level == "fail"
              else WARN if level == "warn" else FAINT)
    return Box(body, title=title, title_align="left", subtitle=age, subtitle_align="right",
               box=box.HEAVY if selected else box.ROUNDED, border_style=border,
               padding=(0, 1))


def _short(rt: Runtime) -> list[Text]:
    """One connection as the compact view's cells: name, cluster, pods, LangSmith,
    runs, and what needs a look."""
    r, now = rt.results, time.time()
    level = attention(rt, now)
    name = Text.assemble((f"{LEVEL_GLYPH[level]} ", LEVEL_STYLE[level]), (rt.name, "bold"))
    if rt.error:
        return [name, Text(rt.cfg.cloud if rt.cfg else "", style=LABEL),
                Text(rt.error[0], style=FAIL), Text(), Text(), Text(), Text()]
    cloud = Text(rt.cfg.cloud if rt.cfg else "", style=LABEL)

    use = _usage(rt)
    cluster = use[8:]  # without its "usage" label

    pods = (_ok(r, "k8s_pods") or {}).get("pods")
    if pods is None:
        pod_text = Text(_status(r, "k8s_pods"), style=LABEL)
    else:
        bad = sum(1 for p in pods if unhealthy(p))
        pod_text = Text.assemble((f"{len(pods)} pods", ""),
                                 (f" · {bad} failing", BOLD_FAIL) if bad else ("", ""))

    h = _ok(r, "ls_health")
    if h is None:
        ls = Text(_status(r, "ls_health"), style=LABEL)
    else:
        up = bool(h.get("ok"))
        ls = Text.assemble((f"{G_OK} up" if up else f"{G_FAIL} DOWN", BOLD_OK if up else BOLD_FAIL),
                           (f" v{(h.get('info') or {}).get('version') or '?'}", LABEL))

    rate, act = _ok(r, "ls_rate") or {}, _ok(r, "ls_activity") or {}
    if rate.get("total") is not None or act:
        runs = Text()
        if rate.get("total") is not None:
            runs.append(f"{rate['total']:.0f}/min now", style="bold")
        err = act.get("error_rate")
        if err is not None or act.get("latency_p99") is not None:
            # The window's totals, marked as such so they aren't read as live.
            runs.append(f"{' · ' if runs.plain else ''}{fmt.window(act.get('minutes'))}:",
                        style=ACCENT)
        if err is not None:
            runs.append(f" {health_mod.ratio(err)} err",
                        style=FAIL if err >= 0.05 else LABEL)
        if act.get("latency_p99") is not None:
            runs.append(f" p99 {fmt.secs(act['latency_p99'])}", style=LABEL)
        if not act.get("run_count") and act.get("last_run_start_time"):
            runs = Text(f"idle · last run {fmt.ago(act['last_run_start_time'])} ago",
                        style=LABEL)
    else:
        s = _status(r, "ls_activity" if "ls_activity" in r else "ls_rate")
        runs = Text("no API key" if s == "not configured" else s, style=LABEL)

    notes = [(text, LEVEL_STYLE[level]) for text, level in needs_a_look(rt, now)]
    note = Text()
    for i, (text, style) in enumerate(notes):
        note.append(" · " if i else "", style=LABEL)
        note.append(text, style=style)
    return [name, cloud, cluster, pod_text, ls, runs, note]


def _line(rt: Runtime, selected: bool, every_rt: list[Runtime], width: int) -> list[Segment]:
    """One connection on one line, in columns that line up down the page. When the
    width is short the cloud goes first, then the LangSmith version."""
    name, cloud, cluster, pods, ls, runs, note = _short(rt)
    name_w = min(28, max(len(r.name) for r in every_rt) + 4)  # "● ", the name, a gap
    wide = width >= 150
    if not wide:
        ls = ls[:4]  # "● up" without the version
    cols = [(Text("❯ " if selected else "  ", style=HEAD), 2),
            (name, name_w)] + ([(cloud, 10)] if wide else [])
    if rt.error:
        cols.append((cluster, max(10, width - sum(w for _, w in cols))))
    else:
        cols += [(cluster, 33), (pods, 22), (ls, 23 if wide else 6), (runs, 32)]
        cols.append((note, max(0, width - sum(w for _, w in cols))))
    if selected:
        name.stylize("underline", 2)
    t = Text(no_wrap=True, overflow="ellipsis")
    for text, w in cols:
        if w:
            t.append_text(_cell(text, w))
    return list(t.render(Console(width=width)))


class FleetPage:
    """The header, the cards in as many columns as fit (or one line each when
    compact), scrolled so the selected one shows, and the keys that apply."""

    def __init__(self, runtimes: list[Runtime], selected: int, rate: float, hidden: int,
                 now: float, back: bool = False, compact: bool = False,
                 window: WindowPick | None = None):
        self.runtimes, self.selected, self.rate = runtimes, selected, rate
        self.hidden, self.now, self.back, self.compact = hidden, now, back, compact
        self.window = window or WindowPick()
        self.overflows = False  # set while drawing: the cards don't all fit

    def columns(self, width: int) -> int:
        if self.compact:
            return 1
        return max(1, min(len(self.runtimes) or 1, width // CARD_W))

    def _lines(self, console: Console, options: ConsoleOptions
               ) -> tuple[list[list[Segment]], list[tuple[int, int]]]:
        """The body as lines, and the lines each connection takes (start, end).

        Cards go into columns in reading order (card i in column i % columns)
        and each column stacks its cards with no gap, so a short card doesn't
        leave space under it. The compact view is one line each."""
        width = options.max_width
        if self.compact:
            lines = [_line(rt, i == self.selected, self.runtimes, width)
                     for i, rt in enumerate(self.runtimes)]
            return lines, [(i, i + 1) for i in range(len(lines))]
        cols = self.columns(width)
        gap = 2  # columns apart; stacked cards get a blank line between them
        col_w = (width - gap * (cols - 1)) // cols
        stacks: list[list[list[Segment]]] = [[] for _ in range(cols)]
        spans: list[tuple[int, int]] = []
        for i, rt in enumerate(self.runtimes):
            stack = stacks[i % cols]
            if stack:
                stack.append([Segment(" " * col_w)])
            drawn = console.render_lines(card(rt, self.now, i == self.selected),
                                         options.update(width=col_w, height=None), pad=True)
            spans.append((len(stack), len(stack) + len(drawn)))
            stack.extend(drawn)
        blank = [Segment(" " * col_w)]
        out = []
        for row in range(max(len(st) for st in stacks)):
            line: list[Segment] = []
            for c, st in enumerate(stacks):
                if c:
                    line.append(Segment(" " * gap))
                line.extend(st[row] if row < len(st) else blank)
            out.append(line)
        return out, spans

    def __rich_console__(self, console: Console, options: ConsoleOptions) -> RenderResult:
        height = options.height or console.size.height
        head = Text(no_wrap=True, overflow="ellipsis")
        head.append(" smithtop fleet ", style=CHIP)
        head.append(f" {len(self.runtimes)} shown", style="bold")
        if self.hidden:
            head.append(f" · {self.hidden} hidden", style=LABEL)
        head.append(f"  {time.strftime('%H:%M:%S', time.localtime(self.now))}  ", style="bold")
        head.append(" every ", style=LABEL)
        head.append(f" {rate_text(self.rate)} ", style=CHIP_WARN if self.rate <= 0 else CHIP)
        head.append_text(self.window.chip())
        if not self.runtimes:
            yield head
            yield self._keys(False)
            yield Text("\n  every connection is hidden: press v to show some", style=WARN)
            return
        lines, spans = self._lines(console, options)
        top, room, self.overflows = _scroll(len(lines), spans[self.selected], height - 2)
        above = sum(1 for a, _ in spans if a < top)
        below = sum(1 for _, b in spans if b > top + room)
        noun = "line" if self.compact else "card"
        yield head
        yield self._keys(self.overflows or self.compact)
        if self.overflows:
            yield Text(f"  ↑ {above} more {noun}{'s' if above != 1 else ''} above" if above
                       else "", style=LABEL)
        for line in lines[top:top + room]:
            yield from line
            yield Segment.line()
        if self.overflows and below:
            yield Text(f"  ↓ {below} more {noun}{'s' if below != 1 else ''} below",
                       style=LABEL)

    def _keys(self, view_key: bool) -> Text:
        """The keys, with c only when switching views would help."""
        keys = Text(no_wrap=True, overflow="ellipsis", style=LABEL)
        keys.append(" ←/→/↑/↓ pick · Enter open its dashboard · v show/hide connections · ")
        if view_key:
            keys.append("c ", style=KEY)
            keys.append("cards" if self.compact else "compact view", style=LABEL)
            keys.append(" · ")
        keys.append(f"T LangSmith window · u/U rate · r refresh · "
                    f"q {'menu' if self.back else 'quit'}")
        return keys


def _scroll(total: int, span: tuple[int, int], room: int) -> tuple[int, int, bool]:
    """(the first line to draw, how many, whether some are left out), so the
    lines in span show. When they don't all fit, two lines go to the notes of
    what's above and below."""
    if total <= room:
        return 0, total, False
    room = max(1, room - 2)
    start, end = span
    top = max(0, min(start, end - room))  # as little scrolling as shows all of it
    return min(top, max(0, total - room)), room, True


def move(selected: int, key: str, count: int, cols: int) -> int:
    """The card a key moves to: ←/→ by one, ↑/↓ by a row, staying on the page."""
    step = {"left": -1, "right": 1, "up": -cols, "down": cols}.get(key, 0)
    if not step or not count:
        return selected
    to = selected + step
    return to if 0 <= to < count else selected


# A function that waits up to `timeout` seconds and returns the keys pressed.
Keys = Callable[[float], list[str]]


def _terminal(fd: int | None) -> Keys:
    def wait(timeout: float) -> list[str]:
        if fd is None:
            time.sleep(timeout)
            return []
        ready, _, _ = select.select([fd], [], [], timeout)
        return menu.key_names(os.read(fd, 64).decode(errors="ignore")) if ready else []
    return wait


def run_fleet(names: list[str], build: Callable[[str], Runtime], hidden: set[str],
              save_hidden: Callable[[set[str]], None], *, console: Console | None = None,
              screen: menu.Screen | None = None, rate: float = BASE_RATE,
              back: bool = False, keys: Keys | None = None,
              on_key: Callable[[Runtime], bool] | None = None) -> str:
    """Runs the fleet view until q ("back" when back, else "quit") or Ctrl-C ("quit").

    build makes a connection's runtime the first time it's shown; save_hidden
    keeps the names v leaves out.
    """
    console = console or Console()
    screen = screen or menu.Screen(console=console)
    runtimes: dict[str, Runtime] = {}
    pool = ThreadPoolExecutor(max_workers=8)
    selected, compact = 0, False
    window = WindowPick()  # one LangSmith window for every card; T then Enter changes it
    try:
        while True:
            shown = [n for n in names if n not in hidden]
            for n in shown:
                if n not in runtimes:
                    console.print(f"[{theme.LABEL}]connecting to {n}...[/]")
                    runtimes[n] = build(n)
            what, at, rate, compact = _loop([runtimes[n] for n in shown], pool, console,
                                            selected, rate, len(hidden), back, keys, compact,
                                            window)
            selected = at
            if what == "quit":
                return "quit"
            if what == "back":
                return "back"
            if what == "open":
                rt = runtimes[shown[at]]
                if run_dashboard([rt], console=console, back=True, on_key=on_key) == "quit":
                    return "quit"
            elif what == "pick":
                items = [menu.Item(n, n, (f"{runtimes[n].cfg.cloud} · "
                                          f"{where(runtimes[n])}"
                                          if n in runtimes and runtimes[n].cfg else ""))
                         for n in names]
                ticked = screen.tick("[bold]Connections the fleet view shows[/] "
                                     f"[{LABEL}](saved for next time)[/]", items,
                                     {i for i, n in enumerate(names) if n not in hidden},
                                     footer="Space show/hide · a all/none · Enter save · "
                                            "Esc back")
                if ticked is not None:
                    hidden = {n for i, n in enumerate(names) if i not in ticked}
                    save_hidden(hidden)
                    selected = 0
    except KeyboardInterrupt:
        return "quit"
    finally:
        pool.shutdown(wait=False, cancel_futures=True)


def _loop(runtimes: list[Runtime], pool: ThreadPoolExecutor, console: Console, selected: int,
          rate: float, hidden: int, back: bool, keys: Keys | None, compact: bool = False,
          window: WindowPick | None = None) -> tuple[str, int, float, bool]:
    """The page until a key leaves it: (what, the selected card, the rate, compact).

    window is changed in place by T and Enter, and put on every card's panels
    (again on coming back from a dashboard, which may have changed one)."""
    selected = min(selected, max(0, len(runtimes) - 1))
    window = window if window is not None else WindowPick()
    for rt in runtimes:
        rt.set_window(window.applied)
    for rt in runtimes:
        for p in rt.panels:
            if p.key in FLEET_KEYS:
                rt.due.setdefault(p.key, 0.0)

    def fetch_due(force: bool = False) -> None:
        now = time.monotonic()
        for rt in runtimes:
            for p in rt.panels:
                if p.key not in FLEET_KEYS:
                    continue
                fut = rt.running.get(p.key)
                if fut is not None:
                    if not fut.done():
                        continue
                    if not fut.cancelled():
                        rt.take(p.key, fut.result(), every(p, rate), now)
                    del rt.running[p.key]
                if force or now >= rt.due.get(p.key, 0.0):
                    rt.due[p.key] = now + every(p, rate)
                    rt.running[p.key] = pool.submit(run_panel, p)

    def page() -> FleetPage:
        return FleetPage(runtimes, selected, rate, hidden, time.time(), back, compact, window)

    with terminal_ground(), _raw_keys() as fd, Live(grounded(page()), console=console, screen=True,
                                 auto_refresh=False) as live:
        wait = keys or _terminal(fd)
        last = 0.0
        while True:
            fetch_due()
            pressed = wait(0.2)
            for key in pressed:
                picked = window.act("window:pick" if key == "T" else key)
                if picked == "apply":
                    for rt in runtimes:
                        rt.set_window(window.applied)
                if picked:
                    continue
                if key == "q":
                    return ("back" if back else "quit"), selected, rate, compact
                if key == "v":
                    return "pick", selected, rate, compact
                if key == "enter" and runtimes:
                    return "open", selected, rate, compact
                if key == "c":
                    compact = not compact
                if key == "r":
                    fetch_due(force=True)
                if key in ("u", "U"):
                    rate = rate_action(rate, "rate:next" if key == "u" else "rate:prev")
                    now = time.monotonic()  # a faster rate takes effect now
                    for rt in runtimes:
                        for p in rt.panels:
                            if p.key in rt.due:
                                rt.due[p.key] = min(rt.due[p.key], now + every(p, rate))
                selected = move(selected, key, len(runtimes),
                                page().columns(console.size.width))
            if pressed or time.monotonic() - last >= 1.0:
                live.update(grounded(page()), refresh=True)
                last = time.monotonic()
