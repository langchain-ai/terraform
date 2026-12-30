"""What each pod is doing, read from its recent log lines.

Each line is interpreted, not shown raw: an HTTP request becomes "POST
/api/v1/runs/multipart 202", a queue job its function name, anything else its
message field. Only named fields are read, so headers, keys and payloads in a
structured log never reach the screen. Probes and metric scrapes count as
noise: a pod that only answers those is idle.

Formats understood: JSON with method/path/status (LangGraph API), Go
`http.{method,url,status_code}`, Cloud Logging `httpRequest`, nginx JSON
`request` lines, uvicorn and combined access lines, structlog console output,
`level=... msg=...`, Postgres and other `LEVEL: message` lines.
"""

from __future__ import annotations

import re
import time
from collections import Counter, deque
from collections.abc import Iterable
from dataclasses import dataclass
from typing import Any
from urllib.parse import urlsplit

from . import fmt
from .cloud.base import LogEntry
from .theme import FAIL, FAINT, LABEL, WARN

ANSI = re.compile(r"\x1b\[[0-9;]*[A-Za-z]")
ACCESS = re.compile(r'"?\b(GET|POST|PUT|PATCH|DELETE|HEAD|OPTIONS)\s+(\S+)\s+HTTP/[\d.]+"?\s+(\d{3})')
STRUCTLOG = re.compile(r"^\S*\s*\[\s*(\w+)\s*\]\s+(.+?)(?:\s{2,}\[|\s+\[[\w.]+\]|$)")
LOGFMT_MSG = re.compile(r'(?:^|\s)_?msg="([^"]*)"|(?:^|\s)_?msg=(\S+)')
OUTBOUND = re.compile(r'HTTP Request: (\w+) (\S+) "HTTP/[\d.]+ (\d{3})')
REDIS = re.compile(r"^\d+:[MSCX] \d+ \w+ \d{4} [\d:.]+ [*#.-] ")
LOGFMT_LEVEL = re.compile(r"\blevel=(\w+)")
PREFIX = re.compile(
    r"^(?:\d{4}[-/]\d\d[-/]\d\d[T ][\d:.]+\s*(?:Z|UTC|[+-]\d\d:?\d\d)?\s*)?"  # timestamp
    r"(?:\[\d+\]\s*)?"                                                       # [pid]
    r"(?:\[?(DEBUG|INFO|NOTICE|LOG|WARN|WARNING|ERROR|FATAL|PANIC|CRITICAL)\]?[:\s]+)?",
    re.I)
IDS = re.compile(r"[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}"
                 r"|\b[0-9a-fA-F]{16,}\b|\b\d{2,}\b")
NOISE_PATH = re.compile(r"(^|/)(ok|health\w*|ready\w*|live\w*|metrics|ping|favicon\.ico|info)$")
NOISE_TEXT = re.compile(r"pool stats|submitted metadata|health ?check|heartbeat|"
                        r"probe|keepalive", re.I)
LEVELS = {"debug": -1, "info": 0, "notice": 0, "log": 0, "default": 0, "warn": 1, "warning": 1,
          "error": 2, "fatal": 2, "panic": 2, "critical": 2, "alert": 2, "emergency": 2}
MESSAGE_KEYS = ("event", "message", "msg", "_msg")


@dataclass
class Line:
    t: float           # epoch seconds
    key: str           # what to count it under, e.g. "POST /api/v1/runs/:id"
    text: str          # what to show
    kind: str          # http, job, event
    level: int = 0     # -1 debug, 0 info, 1 warning, 2 error
    status: int | None = None
    noise: bool = False


def route(path: str) -> str:
    """A path with its query dropped and ids replaced, so requests group."""
    path = urlsplit(path).path if "://" in path else path.split("?", 1)[0]
    return IDS.sub(":id", path) or "/"


def _level(*values: Any) -> int:
    for v in values:
        if isinstance(v, str) and v.lower() in LEVELS:
            return LEVELS[v.lower()]
    return 0


def _http(j: dict[str, Any]) -> tuple[str, str, int | None] | None:
    h = j.get("http")
    if isinstance(h, dict) and h.get("method"):
        return h["method"], str(h.get("url") or h.get("path") or "/"), _int(h.get("status_code"))
    h = j.get("httpRequest")
    if isinstance(h, dict) and (h.get("requestMethod") or h.get("method")):
        return (h.get("requestMethod") or h["method"],
                str(h.get("path") or h.get("requestUrl") or h.get("url") or "/"),
                _int(h.get("status") or h.get("statusCode") or j.get("status")))
    req = j.get("request")
    if isinstance(req, str) and (m := re.match(r"([A-Z]+) (\S+) HTTP", req)):
        return m.group(1), m.group(2), _int(j.get("status"))
    if isinstance(j.get("method"), str) and isinstance(j.get("path"), str):
        return j["method"], j["path"], _int(j.get("status") or j.get("status_code"))
    return None


def _int(v: Any) -> int | None:
    try:
        return int(v)
    except (TypeError, ValueError):
        return None


def _message(j: dict[str, Any]) -> str:
    for k in MESSAGE_KEYS:
        if isinstance(j.get(k), str) and j[k].strip():
            return j[k].strip()
    fields = j.get("fields")
    if isinstance(fields, dict) and isinstance(fields.get("message"), str):
        return fields["message"].strip()
    return ""


ENQUEUE = re.compile(r"Enqueuing Job<function=(\w+)")


def _clean(msg: str, n: int = 90) -> str:
    msg = " ".join(msg.split())
    if m := ENQUEUE.search(msg):
        msg = f"enqueue {m.group(1)}"
    return msg if len(msg) <= n else msg[: n - 1] + "…"


def interpret(e: LogEntry) -> Line | None:
    t = fmt.parse_time(e.time)
    when = t.timestamp() if t else time.time()
    j = e.json if isinstance(e.json, dict) else None
    if j is not None:
        # The line's own level wins: GKE marks everything on stderr as ERROR.
        level = _level(j.get("level"), j.get("severity"), j.get("levelname"), e.severity)
        if http := _http(j):
            method, path, status = http
            r = route(path)
            key = f"{method} {r}"
            return Line(when, key, key, "http", max(level, 2 if (status or 0) >= 500 else 0),
                        status, noise=bool(NOISE_PATH.search(r)))
        msg = _message(j)
        if m := OUTBOUND.search(msg):  # httpx, logged as JSON: a call this pod made
            u = urlsplit(m.group(2))
            key = f"→ {m.group(1)} {u.hostname or ''}{route(u.path)}"
            status = int(m.group(3))
            return Line(when, key, key, "http", max(level, 2 if status >= 500 else 0), status)
        if isinstance(j.get("job_func_name"), str):
            key = f"job {j['job_func_name']}"
            return Line(when, key, key, "job", level)
        if not msg:
            return None
        if isinstance(j.get("graph_id"), str):
            msg = f"{msg} ({j['graph_id']})"
        msg = _clean(msg)
        return Line(when, IDS.sub(":id", msg)[:60], msg, "event", level,
                    noise=level < 0 or bool(NOISE_TEXT.search(msg)))
    text = ANSI.sub("", e.text or "").strip()
    if not text:
        return None
    if m := OUTBOUND.search(text):  # httpx: a call this pod made
        u = urlsplit(m.group(2))
        key = f"→ {m.group(1)} {u.hostname or ''}{route(u.path)}"
        status = int(m.group(3))
        return Line(when, key, key, "http", 2 if status >= 500 else 0, status)
    text = REDIS.sub("", text)
    if m := ACCESS.search(text):
        r = route(m.group(2))
        key = f"{m.group(1)} {r}"
        status = int(m.group(3))
        return Line(when, key, key, "http", 2 if status >= 500 else _level(e.severity), status,
                    noise=bool(NOISE_PATH.search(r)))
    # A level written in the line wins over the entry's severity, which GKE
    # sets to ERROR for anything on stderr (Postgres logs everything there).
    inline = ""
    if m := STRUCTLOG.match(text):
        inline, text = m.group(1), m.group(2)
    elif m := LOGFMT_MSG.search(text):
        lm = LOGFMT_LEVEL.search(text)
        inline, text = (lm.group(1) if lm else ""), m.group(1) or m.group(2)
    else:
        m = PREFIX.match(text)
        inline = (m.group(1) or "") if m else ""
        text = text[m.end():] if m else text
    level = _level(inline) if inline.lower() in LEVELS else _level(e.severity)
    msg = _clean(text)
    if not msg:
        return None
    return Line(when, IDS.sub(":id", msg)[:60], msg, "event", level,
                noise=level < 0 or bool(NOISE_TEXT.search(msg)))


@dataclass
class Activity:
    text: str
    style: str = ""
    per_minute: float = 0.0   # meaningful lines a minute
    errors: int = 0
    idle: bool = False


def summarize(lines: Iterable[Line], now: float, window: float = 60.0) -> Activity:
    """One line on what a pod is doing, from its interpreted log lines."""
    lines = sorted(lines, key=lambda ln: ln.t)
    recent = [ln for ln in lines if now - ln.t <= window]
    real = [ln for ln in recent if not ln.noise]
    errors = [ln for ln in real if ln.level >= 2]
    per_min = 60.0 / window
    parts: list[str] = []
    if errors:
        parts.append(f"✖ {len(errors)} err: {errors[-1].text}")
    for kind in ("http", "job"):
        counts = Counter(ln.key for ln in real if ln.kind == kind)
        for key, n in counts.most_common(2):
            parts.append(f"{key} {n * per_min:.0f}/m")
    events = [ln for ln in real if ln.kind == "event" and ln.level < 2]
    if events:
        parts.append(f"{events[-1].text} {fmt.ago_seconds(now - events[-1].t)}")
    if parts:
        style = FAIL if errors else (WARN if any(ln.level == 1 for ln in real) else "")
        return Activity(" · ".join(parts), style, len(real) * per_min, len(errors))
    older = [ln for ln in lines if not ln.noise]
    if older:
        return Activity(f"idle · last {older[-1].text} {fmt.ago_seconds(now - older[-1].t)}",
                        LABEL, idle=True)
    if recent:
        return Activity("idle · probes only", LABEL, idle=True)
    return Activity("quiet", FAINT, idle=True)


@dataclass
class ActivityData:
    pods: dict[tuple[str, str], Activity]
    events: list[tuple[float, float]]   # (bucket middle, meaningful lines a minute), oldest first
    errors: list[tuple[float, float]]   # (bucket middle, error lines a minute)


class LogBook:
    """Recent interpreted lines per pod, fed incrementally from log reads.

    It also counts meaningful lines and errors across the install in 30-second
    buckets, for a chart; the bucket still filling is left out until it closes.
    """

    BUCKET = 30

    def __init__(self, keep_seconds: float = 3900, per_pod: int = 300):
        self.keep, self.per_pod = keep_seconds, per_pod
        self.pods: dict[tuple[str, str], deque[Line]] = {}
        self.buckets: dict[int, list[int]] = {}  # bucket start -> [lines, errors]
        self.seen: deque[str] = deque(maxlen=20000)
        self._seen_set: set[str] = set()
        self.newest = ""  # RFC 3339 time of the newest entry read
        self.covered_from: float | None = None  # counts are complete from here on

    def add(self, entries: Iterable[LogEntry]) -> None:
        for e in sorted(entries, key=lambda e: e.time):
            if e.id:
                if e.id in self._seen_set:
                    continue
                if len(self.seen) == self.seen.maxlen:
                    self._seen_set.discard(self.seen[0])
                self.seen.append(e.id)
                self._seen_set.add(e.id)
            self.newest = max(self.newest, e.time)
            line = interpret(e)
            if line:
                self.pods.setdefault((e.namespace, e.pod),
                                     deque(maxlen=self.per_pod)).append(line)
                if not line.noise:
                    b = self.buckets.setdefault(int(line.t // self.BUCKET) * self.BUCKET, [0, 0])
                    b[0] += 1
                    b[1] += line.level >= 2

    def rates(self, now: float) -> tuple[list[tuple[float, float]], list[tuple[float, float]]]:
        for start in [b for b in self.buckets if now - b > self.keep]:
            del self.buckets[start]
        if not self.buckets and self.covered_from is None:
            return [], []
        per_min = 60 / self.BUCKET
        if self.covered_from is not None:  # the first whole bucket read in full
            first = -(-int(self.covered_from) // self.BUCKET) * self.BUCKET
        else:
            first = min(self.buckets)
        closed = range(first, int(now // self.BUCKET) * self.BUCKET, self.BUCKET)
        lines = [(b + self.BUCKET / 2, self.buckets.get(b, [0, 0])[0] * per_min) for b in closed]
        errs = [(b + self.BUCKET / 2, self.buckets.get(b, [0, 0])[1] * per_min) for b in closed]
        return lines, errs

    def data(self, now: float, window: float = 60.0) -> ActivityData:
        lines, errs = self.rates(now)
        return ActivityData(self.summaries(now, window), lines, errs)

    def summaries(self, now: float, window: float = 60.0) -> dict[tuple[str, str], Activity]:
        out = {}
        for key, lines in list(self.pods.items()):
            while lines and now - lines[0].t > 900:
                lines.popleft()
            out[key] = summarize(lines, now, window)
        return out
