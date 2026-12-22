"""Whether to draw for a dark or a light background, decided once at start, the
same way on any terminal and any operating system.

In order:
1. SMITHTOP_THEME=dark or light, for a person who wants to choose.
2. The terminal's own background, asked with the OSC 11 query, which most
   terminals on macOS, Linux and Windows answer (iTerm2, Terminal.app, Ghostty,
   kitty, WezTerm, Alacritty, foot, GNOME Terminal, Konsole, Windows Terminal) and
   tmux answers for the terminal it runs in. A terminal that follows the system's
   appearance is followed with it. This comes first because it is what the
   colours are drawn on: a dark terminal on a light desktop needs the dark palette.
3. COLORFGBG, which rxvt, Konsole and others export.
4. The desktop's appearance: macOS's AppleInterfaceStyle; on Linux the
   freedesktop settings portal (GNOME, KDE and most others), then GNOME's and
   KDE's own settings; Windows's AppsUseLightTheme. Skipped over SSH, where the
   remote machine's desktop says nothing about the terminal in front of the person.
5. Dark, the brand's default.

Without a terminal on both stdin and stdout nothing is asked and the answer is
dark (or SMITHTOP_THEME), so piped output and tests are the same everywhere.
NO_COLOR (no-color.org) is honoured by Rich itself and turns colour off.
"""

from __future__ import annotations

import os
import re
import subprocess
import sys
from collections.abc import Callable, Mapping

QUERY_TIMEOUT = 0.15  # seconds a terminal gets to answer; one that never answers costs this once
_RGB = re.compile(r"rgb:([0-9a-fA-F]+)/([0-9a-fA-F]+)/([0-9a-fA-F]+)")


def luminance_dark(r: float, g: float, b: float) -> bool:
    """Whether a background of these 0..1 channels is dark (relative luminance under half)."""
    return 0.2126 * r + 0.7152 * g + 0.0722 * b < 0.5


def parse_osc11(reply: str) -> str | None:
    """dark or light from a terminal's OSC 11 reply (rgb:RRRR/GGGG/BBBB), else None."""
    m = _RGB.search(reply)
    if not m:
        return None
    channels = [int(h, 16) / (16 ** len(h) - 1) for h in m.groups()]
    return "dark" if luminance_dark(*channels) else "light"


def from_colorfgbg(value: str) -> str | None:
    """dark or light from COLORFGBG ("fg;bg", 0-6 and 8 are dark backgrounds), else None."""
    bg = value.split(";")[-1] if value else ""
    if not bg.isdigit():
        return None
    return "dark" if int(bg) in (0, 1, 2, 3, 4, 5, 6, 8) else "light"


def _ask_terminal() -> str | None:
    """The terminal's background, from OSC 11 on /dev/tty; None when it doesn't answer."""
    try:
        import select
        import termios
        import tty
    except ImportError:  # Windows: no termios; the system's setting decides
        return None
    try:
        fd = os.open("/dev/tty", os.O_RDWR | os.O_NOCTTY)
    except OSError:
        return None
    old = None
    try:
        old = termios.tcgetattr(fd)
        tty.setraw(fd)
        os.write(fd, b"\033]11;?\033\\")
        reply = b""
        while select.select([fd], [], [], QUERY_TIMEOUT)[0]:
            reply += os.read(fd, 64)
            if reply.endswith((b"\033\\", b"\a")):
                break
        return parse_osc11(reply.decode(errors="replace"))
    except OSError:
        return None
    finally:
        if old is not None:
            termios.tcsetattr(fd, termios.TCSADRAIN, old)
        os.close(fd)


def _run(cmd: list[str]) -> str | None:
    try:
        done = subprocess.run(cmd, capture_output=True, text=True, timeout=2)
    except (OSError, subprocess.TimeoutExpired):
        return None
    return done.stdout.strip() if done.returncode == 0 else ""


def _linux(run: Callable[[list[str]], str | None]) -> str | None:
    # The portal answers for whichever desktop runs: 1 prefers dark, 2 light, 0 no preference.
    out = run(["gdbus", "call", "--session", "--dest", "org.freedesktop.portal.Desktop",
               "--object-path", "/org/freedesktop/portal/desktop",
               "--method", "org.freedesktop.portal.Settings.Read",
               "org.freedesktop.appearance", "color-scheme"])
    if out and (m := re.search(r"uint32 (\d)", out)) and m.group(1) in "12":
        return "dark" if m.group(1) == "1" else "light"
    out = run(["gsettings", "get", "org.gnome.desktop.interface", "color-scheme"])
    if out and "default" not in out:
        return "dark" if "dark" in out else "light"
    for tool in ("kreadconfig6", "kreadconfig5"):
        out = run([tool, "--group", "General", "--key", "ColorScheme"])
        if out:
            return "dark" if "dark" in out.lower() else "light"
    return None


def _ask_system(platform: str = sys.platform, run: Callable[[list[str]], str | None] = _run,
                env: Mapping[str, str] | None = None) -> str | None:
    """The desktop's appearance setting, or None when there is none to read."""
    env = os.environ if env is None else env
    if env.get("SSH_CONNECTION") or env.get("SSH_TTY"):
        return None
    if platform == "darwin":
        # The key exists only in dark mode; reading it in light mode fails.
        out = run(["defaults", "read", "-g", "AppleInterfaceStyle"])
        return None if out is None else ("dark" if out.lower() == "dark" else "light")
    if platform.startswith("linux"):
        return _linux(run)
    if platform == "win32":
        out = run(["reg", "query", r"HKCU\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize",
                   "/v", "AppsUseLightTheme"])
        if out:
            return "light" if out.rstrip().endswith("0x1") else "dark"
    return None


def mode(env: Mapping[str, str] | None = None, terminal: bool | None = None,
         ask_terminal: Callable[[], str | None] = _ask_terminal,
         ask_system: Callable[[], str | None] = _ask_system) -> str:
    """dark or light, by the order in the module docstring."""
    env = os.environ if env is None else env
    chosen = (env.get("SMITHTOP_THEME") or "").strip().lower()
    if chosen in ("dark", "light"):
        return chosen
    if terminal is None:
        terminal = sys.stdin.isatty() and sys.stdout.isatty()
    if not terminal:
        return "dark"
    return (ask_terminal() or from_colorfgbg(env.get("COLORFGBG", "")) or ask_system()
            or "dark")
