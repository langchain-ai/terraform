"""Small number and time formatters shared by the panels."""

from __future__ import annotations

from datetime import UTC, datetime


def num(v: float | int | None, digits: int = 0) -> str:
    if v is None:
        return "-"
    v = float(v)
    for unit, size in (("B", 1e9), ("M", 1e6), ("k", 1e3)):
        if abs(v) >= size:
            return f"{v / size:.1f}{unit}"
    return f"{v:.{digits}f}"


def pct(v: float | None, fraction: bool = True) -> str:
    if v is None:
        return "-"
    return f"{v * 100 if fraction else v:.1f}%"


def secs(v: float | None) -> str:
    if v is None:
        return "-"
    v = float(v)
    if v < 1:
        return f"{v * 1000:.0f}ms"
    if v < 120:
        return f"{v:.1f}s"
    return f"{v / 60:.1f}m"


def money(v: float | None) -> str:
    return "-" if v is None else f"${float(v):,.2f}"


def size(v: float | None) -> str:
    if v is None:
        return "-"
    v = float(v)
    for unit in ("B", "KiB", "MiB", "GiB", "TiB"):
        if abs(v) < 1024 or unit == "TiB":
            return f"{v:.0f}{unit}" if unit == "B" else f"{v:.1f}{unit}"
        v /= 1024
    return f"{v:.1f}TiB"


def cores(v: float | None) -> str:
    if v is None:
        return "-"
    return f"{v * 1000:.0f}m" if v < 1 else f"{v:.2f}"


def parse_time(s: str | None) -> datetime | None:
    if not s:
        return None
    try:
        dt = datetime.fromisoformat(s.replace("Z", "+00:00"))
    except ValueError:
        return None
    return dt if dt.tzinfo else dt.replace(tzinfo=UTC)


def ago(s: str | datetime | None, now: datetime | None = None) -> str:
    dt = parse_time(s) if isinstance(s, str) or s is None else s
    if dt is None:
        return "-"
    delta = ((now or datetime.now(UTC)) - dt).total_seconds()
    if delta < 60:
        return f"{max(delta, 0):.0f}s"
    if delta < 3600:
        return f"{delta / 60:.0f}m"
    if delta < 86400:
        return f"{delta / 3600:.0f}h"
    return f"{delta / 86400:.0f}d"


def rfc3339(dt: datetime) -> str:
    return dt.astimezone(UTC).strftime("%Y-%m-%dT%H:%M:%SZ")


def short(s: str | None, n: int = 60) -> str:
    if not s:
        return ""
    s = " ".join(str(s).split())
    return s if len(s) <= n else s[: n - 1] + "…"


def ago_seconds(s: float) -> str:
    """Compact age: 4s, 3m, 2h, 5d."""
    s = max(0, int(s))
    for unit, n in (("d", 86400), ("h", 3600), ("m", 60)):
        if s >= n:
            return f"{s // n}{unit}"
    return f"{s}s"


def window(minutes: float | None) -> str:
    """A window's length: 60m, 6h, 24h, 7d."""
    if minutes is None:
        return "?"
    m = int(minutes)
    if m >= 2 * 1440 and m % 1440 == 0:
        return f"{m // 1440}d"
    if m >= 60 and m % 60 == 0:
        return f"{m // 60}h"
    return f"{m}m"


def cpu_short(cores: float | None) -> str:
    """Cores in a few characters: 3m, 250m, 1.5, 12."""
    if cores is None:
        return "-"
    if cores < 1:
        return f"{cores * 1000:.0f}m"
    if cores < 10 and round(cores, 1) != round(cores):
        return f"{cores:.1f}"
    return f"{cores:.0f}"


def bytes_short(b: float | None) -> str:
    """Bytes in a few characters: 512K, 190M, 1.5G."""
    if b is None:
        return "-"
    for unit, n in (("T", 2**40), ("G", 2**30), ("M", 2**20), ("K", 2**10)):
        if b >= n:
            v = b / n
            return f"{v:.1f}{unit}" if v < 10 else f"{v:.0f}{unit}"
    return f"{b:.0f}B"
