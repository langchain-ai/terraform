"""Choosing one of a few options: arrow keys in a terminal, a number otherwise.

The terminal picker draws the options under the question, moves with ↑/↓ (or
k/j, or a digit), takes Enter, and cancels with Ctrl-C or Esc. Long options
are cut to the terminal's width. Without a terminal, the options are printed
numbered and the answer is read with the usual prompt, which also accepts an
option's exact text.

Screen draws full-screen menus (smithtop config, and the fleet view's list of
connections to show): a list to choose one item from, and a list to tick
several in.
"""

from __future__ import annotations

import os
import select
import shutil
import sys
from collections.abc import Callable, Iterator
from contextlib import contextmanager
from dataclasses import dataclass
from typing import Any

from rich.console import Console, ConsoleOptions, Group, RenderableType, RenderResult
from rich.live import Live
from rich.segment import Segment
from rich.text import Text

from .theme import ACCENT, FAINT, HEAD, LABEL, WARN, grounded, terminal_ground

# question, options, default index -> chosen index
Pick = Callable[[str, list[str], int], int]

UP, DOWN = ("\x1b[A", "k"), ("\x1b[B", "j")


def _fit(text: str, width: int) -> str:
    return text if len(text) <= width else text[:max(1, width - 1)] + "…"


def terminal_pick(question: str, options: list[str], default: int = 0) -> int:
    """Arrow-key menu on the controlling terminal. Raises KeyboardInterrupt on cancel."""
    import termios
    import tty

    fd = sys.stdin.fileno()
    out = sys.stdout
    width = shutil.get_terminal_size((80, 24)).columns - 4
    current = default
    out.write(f"{question}  (↑/↓, Enter)\n\x1b[?25l")

    def draw(first: bool) -> None:
        if not first:
            out.write(f"\x1b[{len(options)}A")
        for i, o in enumerate(options):
            line = _fit(o, width)
            out.write("\r\x1b[2K" + (f"\x1b[1;36m❯ {line}\x1b[0m" if i == current
                                     else f"  {line}") + "\n")
        out.flush()

    saved = termios.tcgetattr(fd)
    try:
        tty.setcbreak(fd)  # keys one at a time; Ctrl-C still interrupts
        draw(True)
        while True:
            key = os.read(fd, 3).decode(errors="ignore")
            if key in UP:
                current = (current - 1) % len(options)
            elif key in DOWN:
                current = (current + 1) % len(options)
            elif key.isdigit() and 1 <= int(key) <= len(options):
                current = int(key) - 1
            elif key in ("\r", "\n"):
                break
            elif key == "\x1b":  # Esc alone
                raise KeyboardInterrupt
            else:
                continue
            draw(False)
    finally:
        termios.tcsetattr(fd, termios.TCSADRAIN, saved)
        # Collapse the menu to one line: the question and what was chosen.
        out.write(f"\x1b[{len(options) + 1}A\r\x1b[J\x1b[?25h")
        out.flush()
    out.write(f"{question}: \x1b[1m{_fit(options[current], width)}\x1b[0m\n")
    out.flush()
    return current


def numbered_pick(ask: Callable[[str], str], show: Callable[[str], None]) -> Pick:
    """A picker that prints numbered options and reads the answer with `ask`."""
    def pick(question: str, options: list[str], default: int = 0) -> int:
        show(question)
        for i, o in enumerate(options, 1):
            show(f"  {i}. {o}")
        while True:
            answer = ask(f"{question} (1-{len(options)}) [{default + 1}]: ").strip()
            if not answer:
                return default
            if answer.isdigit() and 1 <= int(answer) <= len(options):
                return int(answer) - 1
            words = [o.split()[0] if o.split() else o for o in options]
            if answer in options or answer in words:
                return (options.index(answer) if answer in options
                        else words.index(answer))
            show(f"  a number from 1 to {len(options)}")
    return pick


def can_draw() -> bool:
    return sys.stdin.isatty() and sys.stdout.isatty() and os.name == "posix"


# ------------------------------------------------------------- full-screen menus

# Key bytes to the names the full-screen menus and the fleet view act on.
_KEYS = {"\x1b[A": "up", "\x1bOA": "up", "k": "up", "\x1b[B": "down", "\x1bOB": "down",
         "j": "down", "\x1b[C": "right", "\x1bOC": "right", "l": "right", "\x1b[D": "left",
         "\x1bOD": "left", "h": "left", "\r": "enter", "\n": "enter", " ": "space",
         "\x1b": "esc", "q": "q", "Q": "q", "a": "a", "\x1b[H": "home", "\x1b[F": "end",
         "g": "home", "G": "end", "r": "r", "R": "r", "u": "u", "U": "U", "v": "v",
         "V": "v", "c": "c", "C": "c", "T": "T"}


def key_name(chunk: str) -> str:
    """A key as the menus name it: up, down, left, right, enter, space, esc, q, a,
    home, end, r, u, U, v, c, T, a digit, or "" for anything else."""
    if chunk in _KEYS:
        return _KEYS[chunk]
    return chunk if chunk.isdigit() and len(chunk) == 1 else ""


def key_names(chunk: str) -> list[str]:
    """Every key in one read from the terminal, which can hold several presses."""
    names, i = [], 0
    sequences = sorted((k for k in _KEYS if len(k) > 1), key=len, reverse=True)
    while i < len(chunk):
        seq = next((k for k in sequences if chunk.startswith(k, i)), None)
        if seq:
            names.append(_KEYS[seq])
            i += len(seq)
        elif chunk[i] == "\x1b" and chunk[i + 1:i + 2] in ("[", "O"):
            j = i + 2  # an escape sequence the menus don't use: skip all of it
            while j < len(chunk) and not ("@" <= chunk[j] <= "~"):
                j += 1
            i = j + 1
        else:
            name = key_name(chunk[i])
            if name:
                names.append(name)
            i += 1
    return names


def terminal_keys(tick: float = 0.5) -> Iterator[str]:
    """Key names from the terminal, one per press, in cbreak mode while iterated;
    "tick" when no key came for `tick` seconds, so a menu can redraw."""
    import termios
    import tty

    fd = sys.stdin.fileno()
    saved = termios.tcgetattr(fd)
    try:
        tty.setcbreak(fd)
        while True:
            ready, _, _ = select.select([fd], [], [], tick)
            if not ready:
                yield "tick"
                continue
            yield from key_names(os.read(fd, 64).decode(errors="ignore"))
    finally:
        termios.tcsetattr(fd, termios.TCSADRAIN, saved)


@dataclass
class Item:
    """One line of a menu. A disabled item is a note or a gap the cursor skips."""

    label: str
    key: Any = None
    detail: str = ""        # columns after the label
    dot: str | None = None  # the style of a ● before the label; None for no dot
    hint: str = ""          # a dim note after the detail
    enabled: bool = True
    more: bool = False      # → opens its own actions
    dim: bool = False       # a secondary choice, drawn quieter


Show = Callable[[RenderableType], None]


class Screen:
    """Full-screen menus. keys and show are replaced in tests; by default they are
    the terminal's keys and a full-screen rich Live."""

    def __init__(self, keys: Iterator[str] | None = None, show: Show | None = None,
                 console: Console | None = None):
        self._keys, self._show, self.console = keys, show, console

    @contextmanager
    def _open(self):
        if self._show is not None:
            yield self._show, iter(self._keys or ())
            return
        keys = self._keys or terminal_keys()
        try:
            with terminal_ground(), Live(console=self.console or Console(), screen=True,
                                auto_refresh=False, transient=True) as live:
                yield (lambda r: live.update(grounded(r), refresh=True)), keys
        finally:
            if self._keys is None:
                keys.close()  # puts the terminal back

    def choose(self, title: str, items: list[Item] | Callable[[], list[Item]],
               current: int = 0, footer: str = "↑/↓ move · Enter choose · Esc back · q quit"
               ) -> tuple[str, Any, int]:
        """Returns (what, the item's key, its index): what is "open" (Enter), "more"
        (→ on an item with actions), "back" (Esc, ←) or "quit" (q).

        items may be a function, called on each redraw, for items whose details
        change while the menu is open (the terminal ticks twice a second).
        """
        get = items if callable(items) else (lambda: items)
        with self._open() as (show, keys):
            while True:
                items_now = get()
                live = [i for i, it in enumerate(items_now) if it.enabled]
                if not live:
                    raise ValueError("a menu needs an item to choose")
                current = current if current in live else live[0]
                show(_menu(title, items_now, current, footer))
                items = items_now
                key = next(keys, "esc")
                pos = live.index(current)
                if key == "up":
                    current = live[(pos - 1) % len(live)]
                elif key == "down":
                    current = live[(pos + 1) % len(live)]
                elif key == "home":
                    current = live[0]
                elif key == "end":
                    current = live[-1]
                elif key.isdigit() and 1 <= int(key) <= len(live):
                    current = live[int(key) - 1]
                elif key == "enter":
                    return "open", items[current].key, current
                elif key == "right" and items[current].more:
                    return "more", items[current].key, current
                elif key in ("esc", "left"):
                    return "back", None, current
                elif key == "q":
                    return "quit", None, current

    def browse(self, title: str, items: list[Item], side: Callable[[int], RenderableType],
               current: int = 0, footer: str = "↑/↓ move · Enter choose · Esc back"
               ) -> tuple[str, Any, int]:
        """choose, with the list in a column down the left and side(index) beside it, redrawn
        for the item under the cursor. Returns as choose does."""
        with self._open() as (show, keys):
            while True:
                show(_browse(title, items, current, footer, side(current)))
                key = next(keys, "esc")
                if key == "up":
                    current = (current - 1) % len(items)
                elif key == "down":
                    current = (current + 1) % len(items)
                elif key == "home":
                    current = 0
                elif key == "end":
                    current = len(items) - 1
                elif key == "enter":
                    return "open", items[current].key, current
                elif key in ("esc", "left"):
                    return "back", None, current
                elif key == "q":
                    return "quit", None, current

    def tick(self, title: str, items: list[Item], checked: set[int] | None = None,
             footer: str = "Space tick · a all/none · Enter start · Esc back"
             ) -> list[int] | None:
        """Several of items, ticked with Space. None when backed out of."""
        checked = set(checked or ())
        current, note = 0, ""
        with self._open() as (show, keys):
            while True:
                lines = [Item(("☑ " if i in checked else "☐ ") + it.label, it.key, it.detail,
                              it.dot, it.hint) for i, it in enumerate(items)]
                show(_menu(title, lines, current, footer, note))
                key, note = next(keys, "esc"), ""
                if key == "up":
                    current = (current - 1) % len(items)
                elif key == "down":
                    current = (current + 1) % len(items)
                elif key == "space":
                    checked ^= {current}
                elif key == "a":
                    checked = set() if len(checked) == len(items) else set(range(len(items)))
                elif key == "enter":
                    if checked:
                        return sorted(checked)
                    note = "tick at least one with Space"
                elif key in ("esc", "left", "q"):
                    return None

    def confirm(self, question: str, yes: str, no: str = "No, keep it") -> bool:
        what, key, _ = self.choose(question, [Item(no, False), Item(yes, True)],
                                   footer="↑/↓ move · Enter choose · Esc back")
        return what == "open" and bool(key)


def _menu(title: str, items: list[Item], current: int, footer: str, note: str = "") -> Group:
    width = max((len(it.label) for it in items), default=0)
    detail = max((len(it.detail) for it in items), default=0)
    head = Text.from_markup(title)
    head.no_wrap, head.overflow = True, "ellipsis"
    lines: list[RenderableType] = [head, Text()]
    for i, it in enumerate(items):
        line = Text(no_wrap=True, overflow="ellipsis")
        on = i == current
        line.append(" ❯ " if on else "   ", style=HEAD)
        if not it.enabled:
            line.append(it.label, style=FAINT)
            lines.append(line)
            continue
        if any(x.dot is not None for x in items):
            line.append("● " if it.dot is not None else "  ", style=it.dot or "")
        line.append(it.label, style=f"underline {HEAD}" if on
                    else LABEL if it.dim else "bold")
        line.append(" " * (width - len(it.label)))
        if it.detail:
            line.append("   " + it.detail.ljust(detail), style="" if on else LABEL)
        if it.hint:
            line.append("   " + it.hint, style=LABEL)
        if it.more:
            line.append("  →", style=ACCENT if on else FAINT)
        lines.append(line)
    lines.append(Text())
    if note:
        lines.append(Text(" " + note, style=WARN))
    lines.append(Text(" " + footer, style=LABEL))
    return Group(*lines)


SIDE_MAX = 80  # the widest the side is drawn: a preview stretched wider stops looking like one


class _Browse:
    """The browse screen: a title, the list down the left scrolled to keep the cursor in view,
    the side beside it filling the rest, and the footer."""

    def __init__(self, title: str, items: list[Item], current: int, footer: str,
                 side: RenderableType):
        self.title, self.items, self.current = title, items, current
        self.footer, self.side = footer, side

    def __rich_console__(self, console: Console, options: ConsoleOptions) -> RenderResult:
        width = options.max_width
        height = (options.height or console.height) - 3  # the title, a gap and the footer
        label_w = max(len(it.label) for it in self.items)
        detail_w = max(len(it.detail) for it in self.items)
        left = min(label_w + detail_w + 6, width // 2)
        side_w = min(width - left - 2, SIDE_MAX)
        first = min(max(0, self.current - height // 2), max(0, len(self.items) - height))
        shown = self.items[first:first + height]
        rows: list[Text] = []
        for i, it in enumerate(shown, start=first):
            line = Text(no_wrap=True, overflow="ellipsis")
            on = i == self.current
            line.append(" ❯ " if on else "   ", style=HEAD)
            line.append(it.label, style=f"underline {HEAD}" if on else "bold")
            line.append(" " * (label_w - len(it.label)))
            if it.detail:
                line.append(f"  {it.detail}", style=LABEL)
            rows.append(line)
        more = Text(no_wrap=True)
        if first or first + height < len(self.items):
            more.append(f"   {first + 1}-{first + len(shown)} of {len(self.items)}",
                        style=LABEL)
        side = console.render_lines(self.side, options.update(width=side_w, height=height),
                                    pad=True)
        head = Text.from_markup(self.title)
        head.no_wrap, head.overflow = True, "ellipsis"
        yield head
        yield Text()
        for y in range(height):
            cell = rows[y] if y < len(rows) else (more if y == len(rows) else Text())
            yield from console.render_lines(cell, options.update(width=left, height=1),
                                            pad=True)[0]
            yield Segment("  ")
            yield from side[y] if y < len(side) else [Segment(" " * side_w)]
            yield Segment.line()
        yield Text(" " + self.footer, style=LABEL)


def _browse(title: str, items: list[Item], current: int, footer: str,
            side: RenderableType) -> _Browse:
    return _Browse(title, items, current, footer, side)
