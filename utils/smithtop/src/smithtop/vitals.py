"""LangSmith's vitals from the cluster's Prometheus: ingest, trace reads, the ingest queue,
SmithDB writes, Postgres and Redis, each a sparkline, a value and a colour.

smithtop writes no PromQL and no threshold of its own. The trends are the chart's dashboard
panels' queries and the values and levels are the chart's signals (catalog/); the only thing
decided here is which rows to show and in what order, the VITALS table below. A row takes its
colour from the chart's alert for any of its signals when one is firing or pending (a firing
critical one is a failure, anything else a warning), else from its signals' value against their
levels. A series Prometheus does not have is "no data", never zero; the catalog's own
zero_when_absent says where an empty result is a healthy zero (no 5xx at all).
"""

from __future__ import annotations

import time
from collections.abc import Callable
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass, field
from typing import Any

from rich.console import RenderableType
from rich.text import Text

from . import catalog, fmt, health
from .errors import PanelError, PanelFailed
from .health import Row
from .kube import Discovery
from .panel import Panel
from .prometheus import PrometheusClient
from .theme import BOLD_FAIL, BOLD_WARN, FAIL, LABEL, WARN

CHART_GROUP_PREFIX = "langsmith-"  # the chart's PrometheusRule groups: langsmith-write-path, ...
MINUTES = 60
Points = list[tuple[float, float]]


@dataclass(frozen=True)
class Vital:
    label: str
    kind: str                       # rate, pending, memory (read off the panel) or signal
    panel: str | None               # the dashboard panel whose queries draw the trend
    targets: int                    # how many of the panel's leading queries are read
    shown: tuple[tuple[str, str], ...]  # (signal, phrase): value judged against the signal's levels
    alerts: tuple[str, ...] = ()    # other signals whose firing alert colours the row
    beside: str = ""                # phrase for the panel's second query, shown next to the first


# Which rows, in what order, and which chart panel and signals each is read from. Panel titles are
# those of catalog/grafana-dashboard.json, signal ids those of catalog/signals.json
# (tests/test_catalog.py fails when a refresh renames one).
VITALS = (
    Vital("ingest", "rate", "Work arriving and work written", 2,
          (("ingest-api-errors", "errors"),), ("runs-lost", "feedback-lost", "ingest-api-latency"),
          "written"),
    Vital("trace reads", "rate", "Queries per second", 1,
          (("slow-queries", "p95"),), ("query-failures", "reads-refused", "api-errors")),
    Vital("ingest queue", "pending", "Ingestion tasks: pending, running, waiting for retry", 1,
          (("backlog-age", "oldest"), ("backlog-retries", "retrying")), ("feedback-backlog-age",)),
    Vital("smithdb", "signal", None, 0,
          (("slow-writes", "write p50"), ("smithdb-write-failures", "failed")),
          ("segments-not-draining", "object-store-errors", "compaction-backlog",
           "compaction-oldest-age", "compaction-stopped", "compaction-failures",
           "compaction-workers-saturated")),
    Vital("postgres", "signal", None, 0, (("metastore-connections", "of connections"),),
          ("metastore-cpu",)),
    Vital("redis", "memory", "Redis memory, used and maximum", 2, (("redis-memory", ""),),
          ("redis-evictions", "redis-hours-to-full")),
)


@dataclass(frozen=True)
class Alert:
    signal: str
    state: str      # firing, pending, or broken (the rule fails to evaluate)
    severity: str   # the rule's label: the chart's urgent or non-urgent

    @property
    def name(self) -> str:
        return self.signal.replace("-", " ")

    @property
    def shown(self) -> str:
        """The name, saying when the alert is only pending or its rule can't be evaluated."""
        return self.name + {"pending": " (pending)", "broken": " (rule failing)"}.get(self.state, "")

    @property
    def level(self) -> str:
        """crit for a firing urgent (or critical) alert, else warn: a non-urgent one, one still
        pending, or a rule that can't be evaluated and so can't say whether it would fire."""
        urgent = self.severity in ("urgent", "critical")
        return "crit" if self.state == "firing" and urgent else "warn"


@dataclass
class Vitals:
    rows: list[Row]
    alerts: list[Alert] | None   # None: the rules could not be read
    where: str = ""
    has_data: bool = True        # False: Prometheus answered, but has none of LangSmith's series
    firing: list[Alert] = field(init=False)

    def __post_init__(self) -> None:
        self.firing = sorted(self.alerts or [], key=lambda a: (a.level != "crit", a.signal))


def alerts(client: PrometheusClient) -> list[Alert] | None:
    """The chart's rules that are firing or pending, or that fail to evaluate; None when the
    rules cannot be read: a rule smithtop cannot see must never make a row look healthy."""
    try:
        groups = client.rules()
    except PanelError:
        return None
    out = []
    for g in groups:
        if not str(g.get("name", "")).startswith(CHART_GROUP_PREFIX):
            continue
        for rule in g.get("rules") or []:
            states = {a.get("state") for a in rule.get("alerts") or []}
            labels = rule.get("labels") or {}
            if not labels.get("signal"):
                continue
            if states & {"firing", "pending"}:
                out.append(Alert(labels["signal"], "firing" if "firing" in states else "pending",
                                 labels.get("severity", "")))
            elif rule.get("health") == "err":
                out.append(Alert(labels["signal"], "broken", labels.get("severity", "")))
    return out


@dataclass(frozen=True)
class Fetched:
    points: Points | None
    failed: bool   # Prometheus would not run the query, as against having no series for it


def fetch(client: PrometheusClient, expr: str, now: float, how: Callable[[list[float]], float]
          ) -> Fetched:
    """The expression over the window, its series joined at each timestamp by how. No points
    when Prometheus has no series or would not run it: unknown, never zero. failed tells the
    two apart, because only an empty answer can be a healthy zero (catalog zero_when_absent)."""
    try:
        result = client.run("query_range", expr, start=now - MINUTES * 60, end=now, step=60)
    except PanelFailed:
        return Fetched(None, True)
    by_t: dict[float, list[float]] = {}
    for s in result:
        for t, raw in s.get("values") or []:
            v = float(raw)
            if v == v:  # NaN: a division by a quiet minute
                by_t.setdefault(float(t), []).append(v)
    return Fetched([(t, how(vs)) for t, vs in sorted(by_t.items())] or None, False)


def _series(client: PrometheusClient, expr: str, now: float, how: Callable[[list[float]], float]
            ) -> Points | None:
    return fetch(client, expr, now, how).points


def _last(points: Points | None) -> float | None:
    return points[-1][1] if points else None


def show(sig: catalog.Signal, v: float) -> str:
    """v in the catalog's unit for sig."""
    if sig.unit == "percent":
        return f"{v:.1f}%" if v < 10 else f"{v:.0f}%"
    if sig.unit == "s":  # an age (backlog-age) reads as 12m, a latency as 1.2s
        return fmt.ago_seconds(v) if sig.id.endswith("age") else fmt.secs(v)
    if sig.unit == "h":
        return f"{v:.1f}h" if v < 10 else f"{v:.0f}h"
    if sig.unit == "bytes":
        return fmt.bytes_short(v)
    if sig.unit == "reqps":
        return health.per_second(v)
    return fmt.num(v, 1 if 0 < abs(v) < 10 and v != int(v) else 0)


STATE_TEXT = {"crit": BOLD_FAIL, "warn": BOLD_WARN, "": "bold"}
STATE_TREND = {"crit": FAIL, "warn": WARN, "": LABEL}
STATE_LABEL = {"crit": BOLD_FAIL, "warn": BOLD_WARN, "": LABEL}


def _row(v: Vital, got: dict[str, Points | None], alerts: list[Alert]) -> Row:
    sigs = [(catalog.signal(sid), phrase) for sid, phrase in v.shown]
    panel = [got.get(f"{v.label}/{i}") for i in range(v.targets)]
    values = {}
    for sig, _ in sigs:
        last = _last(got.get(sig.id))
        values[sig.id] = 0.0 if last is None and sig.zero_when_absent else last

    if v.kind == "signal":
        trend, primary = got.get(sigs[0][0].id), values[sigs[0][0].id]
    elif v.kind == "memory":
        used, cap = panel[0] or [], dict(panel[1] or [])
        trend = [(t, u / cap[t]) for t, u in used if cap.get(t)] or None
        primary = _last(trend)
    else:
        trend, primary = panel[0], _last(panel[0])
    mine = [a for a in alerts if a.signal in {s for s, _ in v.shown} | set(v.alerts)]
    if primary is None:
        # A quiet primary series (no writes, so no write latency) must not hide a firing alert.
        if not mine:
            return Row(v.label, [("no data", LABEL)], [])
        state = "crit" if any(a.level == "crit" for a in mine) else "warn"
        return Row(v.label, [("no data", LABEL), (" · " + ", ".join(a.shown for a in mine),
                                                  STATE_TEXT[state])], [],
                   STATE_TREND[state], None, STATE_LABEL[state])
    levels = [sig.level(values[sig.id]) for sig, _ in sigs if values[sig.id] is not None]
    state = ("crit" if any(a.level == "crit" for a in mine) else "warn") if mine else (
        "crit" if "crit" in levels else "warn" if "warn" in levels else "")

    if v.kind == "rate":
        text = health.per_second(primary)
    elif v.kind == "pending":
        text = f"{fmt.num(primary)} pending"
    elif v.kind == "memory":
        text = f"{health.ratio(primary)} of maxmemory"
    else:
        text = show(sigs[0][0], primary) + f" {sigs[0][1]}"
    parts: list[tuple[str, str]] = [(text, STATE_TEXT[state])]
    if v.beside and (second := _last(panel[1])) is not None:
        parts.append((f" · {health.per_second(second)} {v.beside}", LABEL))
    for sig, phrase in sigs[1 if v.kind == "signal" else 0:]:
        if not phrase:
            continue
        own = values[sig.id]
        if own is None:
            parts.append((f" · {phrase} no data", LABEL))
        else:
            parts.append((f" · {show(sig, own)} {phrase}",
                          STATE_TEXT[sig.level(own)] if sig.level(own) else LABEL))
    if mine:
        parts.append((" · " + ", ".join(a.shown for a in mine), STATE_TEXT[state]))
    return Row(v.label, parts, trend or [], STATE_TREND[state],
               1.0 if v.kind == "memory" else None, STATE_LABEL[state])


def read(client: PrometheusClient, namespaces: list[str], now: float | None = None) -> Vitals:
    """The vitals' rows from client. Raises NoAccess or NotAvailable when it cannot be read at all."""
    now = time.time() if now is None else now
    jobs: dict[str, tuple[str, Callable[[list[float]], float]]] = {}
    for v in VITALS:
        if v.panel:
            for i, expr in enumerate(catalog.panel_queries(v.panel, namespaces)[:v.targets]):
                jobs[f"{v.label}/{i}"] = (expr, sum)
        for sid, _ in v.shown:
            jobs[sid] = (catalog.signal_query(sid, namespaces), max)
    with ThreadPoolExecutor(max_workers=6) as pool:
        futures = {k: pool.submit(_series, client, expr, now, how) for k, (expr, how) in jobs.items()}
        pending = pool.submit(alerts, client)
        got = {k: f.result() for k, f in futures.items()}
    found = pending.result()
    return Vitals([_row(v, got, found or []) for v in VITALS], found, client.where,
                  has_data=any(got.values()))


class VitalsPanel(Panel):
    """LangSmith's vitals from the cluster's Prometheus, with the chart's alerts over them."""

    key, title, group = "ls_vitals", "LangSmith vitals", "cloud"
    needs = "get services/proxy on the cluster's Prometheus Service (optional)"
    interval = 60.0
    optional = True

    def __init__(self, adapter: Any, discovery: Discovery,
                 clock: Callable[[], float] = time.time):
        self.adapter, self.discovery, self.clock = adapter, discovery, clock

    def fetch(self) -> Vitals:
        return read(self.adapter.prometheus(), self.discovery.get().namespaces, self.clock())

    def render(self, data: Vitals) -> RenderableType:
        lines: list[Any] = health.draw(data.rows, now=self.clock(), span=MINUTES * 60, width=100)
        return Text("\n").join(lines) if lines else Text("no vitals", style=LABEL)
