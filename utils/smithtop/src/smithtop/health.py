"""LangSmith's own health series: ingest, trace reads, queues, SmithDB, Postgres, Redis.

Self-hosted LangSmith records its services every minute and serves rates and
quantiles at GET /api/v1/platform/ops/instance-admin/health, the data behind
Settings > Instance. Every request and job is counted, so the
numbers cover the whole install, unlike any sample of log lines.

Series ids are <component>.<name>[.<stat>][/<label>]: langsmith.ingest_requests.p99,
redis.memory_used_ratio, compaction.queue_jobs, smithdb.up/10.0.0.7. SmithDB
components are named after their role (ingest, query, compaction, ...), or
"smithdb" when one workload does everything, so SmithDB rows add up or take the
worst over every component that reports a series.
"""

from __future__ import annotations

from collections.abc import Callable
from dataclasses import dataclass, field
from typing import Any

from rich.text import Text

from . import fmt
from .charts import SPARKS, columns
from .theme import BOLD_FAIL, BOLD_WARN, FAIL, LABEL, OK, WARN

NOT_SMITHDB = {"langsmith", "postgres", "redis", "clickhouse", "migration"}


@dataclass
class InstanceHealth:
    names: dict[str, tuple[str, str]] = field(default_factory=dict)  # id -> (name, unit)
    points: dict[str, list[tuple[float, float]]] = field(default_factory=dict)  # oldest first

    @classmethod
    def parse(cls, body: dict[str, Any]) -> InstanceHealth:
        h = cls()
        for s in body.get("series") or []:
            if isinstance(s, dict) and s.get("id"):
                h.names[s["id"]] = (str(s.get("name") or s["id"]), str(s.get("unit") or ""))
        for p in body.get("data") or []:
            t = fmt.parse_time(p.get("timestamp")) if isinstance(p, dict) else None
            if t is None or not isinstance(p.get("value"), (int, float)):
                continue
            h.points.setdefault(str(p.get("series_id")), []).append((t.timestamp(), p["value"]))
        for pts in h.points.values():
            pts.sort()
        return h

    def name(self, sid: str) -> tuple[str, str]:
        """(name, unit) of a series; labeled ones are listed under their full id."""
        return self.names.get(sid) or self.names.get(sid.split("/")[0]) or (sid, "")

    def last(self, sid: str) -> float | None:
        pts = self.points.get(sid)
        return pts[-1][1] if pts else None

    def smithdb(self, name: str) -> list[str]:
        """Ids of a SmithDB series across components: name like "requests.rate"."""
        return sorted(s for s in self.points
                      if "/" not in s and s.split(".", 1)[0] not in NOT_SMITHDB
                      and s.split(".", 1)[-1] == name)

    def combined(self, ids: list[str], how: Callable[[list[float]], float] = sum
                 ) -> list[tuple[float, float]]:
        """Several series joined at each timestamp they share."""
        by_t: dict[float, list[float]] = {}
        for sid in ids:
            for t, v in self.points.get(sid, []):
                by_t.setdefault(t, []).append(v)
        return [(t, how(vs)) for t, vs in sorted(by_t.items())]

    def up(self) -> tuple[int, int] | None:
        """SmithDB pods up, of those scraped, in the newest snapshot."""
        latest: dict[str, tuple[float, float]] = {}
        for sid, pts in self.points.items():
            comp, _, rest = sid.partition(".")
            if comp not in NOT_SMITHDB and rest.startswith("up/") and pts:
                latest[sid] = pts[-1]
        if not latest:
            return None
        newest = max(t for t, _ in latest.values())
        now = [v for t, v in latest.values() if t >= newest - 90]
        return sum(1 for v in now if v > 0), len(now)


# ------------------------------------------------------------------ display

def per_second(v: float | None) -> str:
    if v is None:
        return "-"
    if v == 0:
        return "0/s"
    if v and v < 1:
        return f"{v * 60:.0f}/min" if v * 60 >= 1 else f"{v * 60:.1f}/min"
    return f"{v:.1f}/s" if v < 100 else f"{v:,.0f}/s"


def ratio(v: float | None) -> str:
    return "-" if v is None else f"{v * 100:.1f}%" if v < 0.1 else f"{v * 100:.0f}%"


def spark_line(series: list[tuple[float, float]], *, now: float, span: float, width: int,
               color: str, full: float | None = None) -> Text:
    """One line in one color, scaled to full (ratios: 1) or else the series' own peak.

    A series that barely moves is drawn as a level mid-height line, so steady
    reads as steady rather than as a wall of full blocks.
    """
    cols = columns(series, now=now, span=span, cols=max(1, width))
    seen = [v for v in cols if v is not None]
    peak = full or max(seen, default=0) or 1
    flat = not full and seen and (max(seen) - min(seen)) <= 0.1 * peak
    resting = flat and max(seen) == 0  # nothing happening: a line along the bottom
    out = Text()
    for v in cols:
        if v is None:
            out.append(" ")
        else:
            level = 0 if resting else 3 if flat else max(0, min(7, int(v / peak * 7.99)))
            out.append(SPARKS[level], style=color)
    return out


@dataclass
class Row:
    label: str
    parts: list[tuple[str, str]]   # (text, style)
    trend: list[tuple[float, float]]
    color: str = LABEL  # trends stay quiet unless the row is a warning
    full: float | None = None  # the trend's top; None scales to the series' peak
    label_style: str = LABEL  # the label takes the row's state when an alert or a level says so


def _worst(h: InstanceHealth, name: str) -> float | None:
    vals = [v for sid in h.smithdb(name) if (v := h.last(sid)) is not None]
    return max(vals) if vals else None


def _total(h: InstanceHealth, name: str) -> float | None:
    vals = [v for sid in h.smithdb(name) if (v := h.last(sid)) is not None]
    return sum(vals) if vals else None


def rows(h: InstanceHealth) -> list[Row]:
    """What the glance page shows, most important first; series an install lacks are left out."""
    out: list[Row] = []
    dim = LABEL

    def latency(prefix: str) -> list[tuple[str, str]]:
        p50, p99 = h.last(f"{prefix}.p50"), h.last(f"{prefix}.p99")
        shown = " ".join(f"{q} {fmt.secs(v)}" for q, v in (("p50", p50), ("p99", p99))
                         if v is not None)
        return [(f" · {shown}", WARN if (p99 or 0) >= 5 else dim)] if shown else []

    for prefix, label in (("langsmith.ingest_requests", "ingest"),
                          ("langsmith.read_requests", "trace reads")):
        if f"{prefix}.rate" in h.points:
            out.append(Row(label, [(per_second(h.last(f"{prefix}.rate")), "bold")]
                           + latency(prefix), h.points[f"{prefix}.rate"]))
    if "langsmith.ingest_queue.pending" in h.points:
        pts = h.points["langsmith.ingest_queue.pending"]
        now = pts[-1][1]
        before = next((v for t, v in reversed(pts) if t <= pts[-1][0] - 600), None)
        growing = before is not None and now > max(before * 1.5, before + 100)
        out.append(Row("ingest queue", [
            (f"{fmt.num(now)} pending", BOLD_WARN if growing else "bold"),
            (" · growing" if growing else "", WARN)], pts,
            WARN if growing else LABEL))

    if ids := h.smithdb("requests.rate"):
        err = _worst(h, "requests.error_rate")
        p99 = _worst(h, "requests.p99")
        up = h.up()
        parts = [(per_second(_total(h, "requests.rate")), "bold")]
        if err is not None:
            parts.append((f" · {ratio(err)} errors", BOLD_FAIL if err >= 0.01 else dim))
        if p99 is not None:
            parts.append((f" · p99 {fmt.secs(p99)}", dim))
        if up:
            parts.append((f" · {up[0]}/{up[1]} pods up",
                          dim if up[0] == up[1] else BOLD_FAIL))
        out.append(Row("smithdb", parts, h.combined(ids)))
    if ids := h.smithdb("ingest_batch.rate"):
        p99 = _worst(h, "ingest_batch.p99")
        pending = _total(h, "pending_segment_entries")
        parts = [(f"{per_second(_total(h, 'ingest_batch.rate'))} batches", "bold")]
        if p99 is not None:
            parts.append((f" · p99 {fmt.secs(p99)}", dim))
        if pending is not None:
            parts.append((f" · {fmt.num(pending)} pending entries", dim))
        out.append(Row("  ingest", parts, h.combined(ids)))
    if ids := h.smithdb("admission_queue_length"):
        queued = _total(h, "admission_queue_length") or 0
        rejected = _total(h, "admission_rejections.rate") or 0
        out.append(Row("  queries", [
            (f"{fmt.num(queued)} waiting", BOLD_WARN if queued else "bold"),
            (f" · {per_second(rejected)} rejected" if rejected else "",
             BOLD_FAIL)], h.combined(ids), WARN if queued else LABEL))
    if ids := h.smithdb("queue_jobs"):
        oldest = _worst(h, "oldest_pending_age_seconds")
        failing = _total(h, "job_failures.rate") or 0
        used = _worst(h, "capacity_used_ratio")
        parts = [(f"{fmt.num(_total(h, 'queue_jobs'))} queued", "bold")]
        if oldest:
            parts.append((f" · oldest {fmt.ago_seconds(oldest)}",
                          WARN if oldest >= 600 else dim))
        if failing:
            parts.append((f" · {per_second(failing)} failing", BOLD_FAIL))
        if used is not None:
            parts.append((f" · workers {ratio(used)} busy", WARN if used >= 0.9 else dim))
        out.append(Row("  compaction", parts, h.combined(ids)))

    if "postgres.connections_ratio" in h.points or "postgres.size_bytes" in h.points:
        conns = h.last("postgres.connections_ratio")
        parts = []
        if conns is not None:
            parts.append((f"{ratio(conns)} of connections",
                          BOLD_WARN if conns >= 0.8 else "bold"))
        if (size := h.last("postgres.size_bytes")) is not None:
            parts.append(((" · " if parts else "") + f"{fmt.bytes_short(size)}", dim))
        out.append(Row("postgres", parts, h.points.get("postgres.connections_ratio")
                       or h.points.get("postgres.size_bytes", []),
                       full=1.0 if conns is not None else None))
    if any(s.startswith("redis.") for s in h.points):
        mem = h.last("redis.memory_used_ratio")
        evicted = h.last("redis.evicted_keys.rate") or 0
        refused = h.last("redis.rejected_connections.rate") or 0
        parts = [(f"{ratio(mem)} of maxmemory" if mem is not None
                  else fmt.bytes_short(h.last("redis.memory_bytes")),
                  BOLD_WARN if (mem or 0) >= 0.8 else "bold")]
        if (cmds := h.last("redis.commands.rate")) is not None:
            parts.append((f" · {per_second(cmds)} commands", dim))
        if evicted:
            parts.append((f" · {per_second(evicted)} evicted", BOLD_WARN))
        if refused:
            parts.append((f" · {per_second(refused)} refused", BOLD_FAIL))
        out.append(Row("redis", parts, h.points.get("redis.commands.rate")
                       or h.points.get("redis.memory_used_ratio")
                       or h.points.get("redis.memory_bytes", [])))
    return out


def workspace_rows(activity: dict[str, Any] | None, rate: dict[str, Any] | None,
                   limits: dict[str, Any] | None) -> tuple[list[Row], list[Row]]:
    """What any workspace key shows, as (live, window).

    live is what's happening now: runs and failures a minute (per-minute rates
    kept since smithtop started, which draw the trends), projects sending, and
    the ingest limit. window is the shown projects' root runs over the window,
    from /runs/stats: how many, how many failed, latency, tokens and cost."""
    live: list[Row] = []
    window: list[Row] = []
    dim = LABEL
    a = activity or {}
    history = (rate or {}).get("history") or []
    count = a.get("run_count")
    now_rate = (rate or {}).get("total")
    errs_now = (rate or {}).get("errors")
    if now_rate is not None:
        live.append(Row("runs", [(f"{now_rate:.1f}/min", "bold")],
                        [(t, r) for t, r, _ in history]))
    if now_rate is not None or errs_now is not None:
        live.append(Row("failing", [(f"{errs_now or 0:.1f}/min", BOLD_FAIL if errs_now
                                     else "bold")],
                        [(t, e) for t, _, e in history], FAIL if errs_now else LABEL))
    rows_ = (rate or {}).get("rows") or []
    if a.get("projects") or rows_:
        busy = [r for r in rows_ if r[1]]
        parts = [(f"{len(busy)} of {a.get('projects') or len(rows_)} sending", "bold")]
        if busy:
            parts.append((f" · busiest {busy[0][0]} {busy[0][1]:.1f}/min", dim))
        live.append(Row("projects", parts, []))
    if limits is not None:
        if limits.get("in_reject_set"):
            live.append(Row("limits", [("INGEST REJECTED", BOLD_FAIL),
                                       (f" · {limits.get('usage_limit_type') or 'limit'} hit",
                                        FAIL)], [], FAIL))
        else:
            cap = limits.get("tenant_limit")
            live.append(Row("limits", [("within limits", OK)]
                            + ([(f" · cap {fmt.num(cap)}", dim)] if cap is not None else []),
                            []))

    if count is not None:
        parts = [(fmt.num(count), "bold")]
        if not count and a.get("last_run_start_time"):
            parts.append((f" · last run {fmt.ago(a['last_run_start_time'])} ago", dim))
        window.append(Row("runs", parts, []))
    err = a.get("error_rate")
    if err is not None and count:
        bad = err >= 0.05
        window.append(Row("errors", [(f"{ratio(err)} of runs", BOLD_FAIL if bad else "bold"),
                                     (f" · {fmt.num(round(err * count))}", dim)], []))
    p50, p99, ttft = a.get("latency_p50"), a.get("latency_p99"), a.get("first_token_p50")
    if p50 is not None or p99 is not None:
        parts = [(" · ".join(f"{q} {fmt.secs(v)}" for q, v in (("p50", p50), ("p99", p99))
                             if v is not None), BOLD_WARN if (p99 or 0) >= 30 else "bold")]
        if ttft is not None:
            parts.append((f" · first token {fmt.secs(ttft)}", dim))
        window.append(Row("latency", parts, []))
    tokens, cost = a.get("total_tokens"), a.get("total_cost")
    if tokens or cost:
        parts = [(fmt.num(tokens), "bold")]
        if cost:
            parts.append((f" · {fmt.money(cost)}", dim))
        window.append(Row("tokens", parts, []))
    return live, window


def lines(h: InstanceHealth, *, now: float, span: float, width: int) -> list[Text]:
    """The rows as text: label, values, and the last hour's trend in what width is left."""
    return draw(rows(h), now=now, span=span, width=width)


def trend_width(width: int) -> int:
    """Columns for each row's trend at a width: shorter on narrow screens, none when tiny."""
    return 16 if width >= 80 else 10 if width >= 50 else 0


def draw(rows_: list[Row], *, now: float, span: float, width: int,
         trend: int | None = None) -> list[Text]:
    """Rows as text: label, the row's trend right beside it, then its values.

    The trend sits next to its own label rather than in a column far to the
    right, so each chart reads as that metric's. Rows without one leave the
    space blank, so every value starts in the same column. trend is the
    trend's width (default from trend_width), so several draws line up."""
    label_w = 14
    tw = trend_width(width) if trend is None else trend
    out = []
    for r in rows_:
        t = Text(no_wrap=True, overflow="ellipsis")
        t.append(f"{r.label:<{label_w}}", style=r.label_style)
        if tw:
            if len(r.trend) > 1:
                t.append_text(spark_line(r.trend, now=now, span=span, width=tw,
                                         color=r.color, full=r.full))
            else:
                t.append(" " * tw)
            t.append("  ")
        for text, style in r.parts:
            t.append(text, style=style)
        out.append(t)
    return out
