"""The Core tab: is LangSmith itself healthy, not just the cluster under it.

What counts as unhealthy is not decided here. The LangSmith chart installs a
PrometheusRule (groups named langsmith-*, labels severity and signal) whose
thresholds, waits and advice belong to LangChain; this reads that rule set and
its alerts from the cluster's own Prometheus. With no Prometheus, no access, or
no chart rules, it reads the few facts Kubernetes itself holds, says so, and
shows every other signal as "no data": a signal nobody read is never "ok".
"""

from __future__ import annotations

import time
from collections.abc import Callable
from dataclasses import dataclass, field
from typing import Any

from rich.console import Group as RichGroup
from rich.console import RenderableType
from rich.text import Text

from . import fmt, theme
from .charts import SPARKS
from .cloud.base import CloudAdapter
from .errors import NoAccess, PanelError
from .kube import Discovery, list_autoscaling, list_workloads, parse_pod
from .panel import Panel, PanelResult, status_text
from .prometheus import Prometheus, PrometheusClient, find

CHART_GROUP_PREFIX = "langsmith-"  # the chart's PrometheusRule groups: langsmith-write-path, ...
CRITICAL = ("critical", "urgent")
SPARK_ROWS = 8        # firing rows that get a query_range; each is one more call
SPARK_MINUTES = 30
OOM_MINUTES = 30
LOOKUP_TTL = 300.0    # seconds a Prometheus lookup (found or not) is kept

RANK = {"crit": 0, "warn": 1, "pending": 2, "nodata": 3, "ok": 4}
GLYPH = {"crit": theme.G_FAIL, "warn": theme.G_WARN, "pending": theme.G_PENDING,
         "nodata": theme.G_NODATA, "ok": theme.G_OK}
STYLE = {"crit": theme.BOLD_FAIL, "warn": theme.WARN, "pending": theme.ACCENT, "nodata": theme.FAINT,
         "ok": theme.OK, "label": theme.LABEL, "faint": theme.FAINT}


@dataclass
class Row:
    name: str
    state: str        # crit, warn, pending, nodata or ok
    value: str = ""
    hint: str = ""
    severity: str = ""
    series: list[float] = field(default_factory=list)


@dataclass
class Group:
    name: str
    rows: list[Row]


@dataclass
class CoreData:
    source: str       # "prometheus" or "kubernetes"
    note: str         # where the rules came from, or why Prometheus was not read
    groups: list[Group]

    @property
    def counts(self) -> dict[str, int]:
        out = dict.fromkeys(RANK, 0)
        for g in self.groups:
            for r in g.rows:
                out[r.state] += 1
        return out


# --------------------------------------------------------------- Prometheus

def _number(raw: Any) -> float | None:
    try:
        return float(raw)
    except (TypeError, ValueError):
        return None


def _text(v: float) -> str:
    return fmt.num(v, 1) if abs(v) >= 1000 else f"{v:.3g}"


def _plain(note: str) -> str:
    """An annotation with no unrendered {{ template }}: the rule's own text is a template
    until an alert fills it in."""
    return "" if "{{" in note else note.strip()


def _row(rule: dict[str, Any]) -> Row:
    labels, notes = rule.get("labels") or {}, rule.get("annotations") or {}
    severity = labels.get("severity", "")
    alerts = rule.get("alerts") or []
    firing = [a for a in alerts if a.get("state") == "firing"]
    name = rule.get("name", "?")
    if alerts:
        shown = firing or alerts
        values = [v for a in shown if (v := _number(a.get("value"))) is not None]
        notes = shown[0].get("annotations") or notes
        state = ("crit" if severity in CRITICAL else "warn") if firing else "pending"
        value = _text(max(values)) if values else ""
        if len(shown) > 1:
            value += f" ×{len(shown)}"
    elif rule.get("health") == "err":
        state, value = "nodata", ""
        notes = {"description": f"rule not evaluating: {rule.get('lastError', '')}"}
    else:
        state, value = "ok", ""
    hint = _plain(notes.get("description", "")) or _plain(notes.get("summary", ""))
    return Row(name, state, value, hint, severity)


def _series(client: PrometheusClient, expr: str, now: float) -> list[float]:
    """The alert's own expression over the last half hour: its value while it held."""
    try:
        result = client.query_range(expr, SPARK_MINUTES, now=now)
    except PanelError:  # the sparkline is extra; the row stands without it
        return []
    best: list[float] = []
    for s in result:
        vals = [v for _, raw in s.get("values") or [] if (v := _number(raw)) is not None]
        if vals and (not best or vals[-1] > best[-1]):
            best = vals
    return best


def _chart_groups(client: PrometheusClient, groups: list[dict[str, Any]],
                  now: float) -> list[Group]:
    out, sparks = [], 0
    for g in groups:
        if not str(g.get("name", "")).startswith(CHART_GROUP_PREFIX):
            continue
        rows = []
        for rule in g.get("rules") or []:
            if rule.get("type", "alerting") != "alerting":
                continue
            row = _row(rule)
            if row.state in ("crit", "warn", "pending") and sparks < SPARK_ROWS and rule.get("query"):
                row.series, sparks = _series(client, rule["query"], now), sparks + 1
            rows.append(row)
        out.append(Group(g["name"][len(CHART_GROUP_PREFIX):], sorted(rows, key=lambda r: RANK[r.state])))
    return out


# --------------------------------------------------------------- Kubernetes

def _oomkilled(item: dict[str, Any], now: float) -> bool:
    """A container killed for memory within the window, whether it still shows it or has restarted."""
    for cs in (item.get("status") or {}).get("containerStatuses") or []:
        for state in ((cs.get("lastState") or {}).get("terminated"),
                      (cs.get("state") or {}).get("terminated")):
            if not state or state.get("reason") != "OOMKilled":
                continue
            when = fmt.parse_time(state.get("finishedAt"))
            if when and now - when.timestamp() <= OOM_MINUTES * 60:
                return True
    return False


def _kube_groups(get: Callable[..., dict], namespaces: list[str], now: float) -> list[Group]:
    oom: list[str] = []
    stuck: dict[str, list[str]] = {"CrashLoopBackOff": [], "ImagePullBackOff": []}
    backend: list[str] = []
    for ns in namespaces:
        for item in get(f"/api/v1/namespaces/{ns}/pods", "Kubernetes pods list").get("items") or []:
            pod = parse_pod(item)
            if _oomkilled(item, now):
                oom.append(pod.name)
            reason = "ImagePullBackOff" if pod.reason == "ErrImagePull" else pod.reason
            if reason in stuck:
                stuck[reason].append(pod.name)
                if reason == "CrashLoopBackOff" and "platform-backend" in pod.name:
                    backend.append(pod.name)
    workloads = list_workloads(get, namespaces)
    no_ready = [w.name for w in workloads if w.kind == "StatefulSet" and w.desired and not w.ready]
    scalers, _ = list_autoscaling(get, namespaces)
    at_max = [a.target for a in scalers if a.current >= a.max > 0]

    def row(name: str, hits: list[str], state: str, hint: str) -> Row:
        names = ", ".join(sorted(hits)[:3]) + (f" +{len(hits) - 3}" if len(hits) > 3 else "")
        return Row(name, state if hits else "ok", str(len(hits)) if hits else "",
                   f"{names}: {hint}" if hits else "")

    pods = Group("pods", [
        row("OOMKilled", oom, "crit", f"killed for memory in the last {OOM_MINUTES} min; raise its limit"),
        row("CrashLoopBackOff", stuck["CrashLoopBackOff"], "crit", "read its logs"),
        row("ImagePullBackOff", stuck["ImagePullBackOff"], "crit", "image or registry credentials"),
    ])
    langsmith = Group("langsmith", [
        row("platform-backend crashing", backend, "crit",
            "check the licence key first, then its logs"),
        row("StatefulSet with no ready pod", no_ready, "crit", "a datastore is down"),
        row("HPA at max replicas", at_max, "warn", "scaling has no headroom left"),
    ])
    unread = Group("not read", [Row(
        "queues, ingestion, SmithDB, stores", "nodata", "",
        "needs Prometheus with the chart's alert rules; no data is not ok")])
    return [pods, langsmith, unread]


# -------------------------------------------------------------------- panel

class CorePanel(Panel):
    key, title, group = "core", "Core health", "cloud"
    needs = "get services/proxy on the cluster's Prometheus (optional)"
    interval = 30.0
    optional = True

    def __init__(self, adapter: CloudAdapter, discovery: Discovery,
                 clock: Callable[[], float] = time.time):
        self.adapter, self.discovery, self.clock = adapter, discovery, clock
        self._looked: tuple[float, Prometheus | None] | None = None

    def _prometheus(self) -> Prometheus | None:
        now = self.clock()
        if self._looked is None or now - self._looked[0] > LOOKUP_TTL:
            self._looked = (now, find(self.adapter.kube_get))
        return self._looked[1]

    def _read_prometheus(self, now: float) -> tuple[CoreData | None, str]:
        """The chart's rules from Prometheus, or None and the reason it could not be read."""
        try:
            prom = self._prometheus()
            if prom is None:
                return None, "no Prometheus Service found"
            client = PrometheusClient(self.adapter.kube_get, prom)
            groups = _chart_groups(client, client.rules(), now)
        except NoAccess as e:
            return None, str(e) if str(e).startswith("no access") else f"no access: {e}"
        except PanelError as e:
            self._looked = None  # look again next time: the Service may have moved
            return None, str(e)
        if not groups:
            return None, "Prometheus has no LangSmith alert rules: install the chart's monitoring"
        n = sum(len(g.rows) for g in groups)
        return CoreData("prometheus", f"{n} rules from {client.where}", groups), ""

    def fetch(self) -> CoreData:
        now = self.clock()
        data, why = self._read_prometheus(now)
        if data:
            return data
        groups = _kube_groups(self.adapter.kube_get, self.discovery.get().namespaces, now)
        return CoreData("kubernetes", why, groups)

    def render(self, data: CoreData) -> RenderableType:
        return render_core({self.key: PanelResult("ok", data=data)}, 100, 30)


# ------------------------------------------------------------------- render

def _verdict(data: CoreData) -> Text:
    c = data.counts
    firing = c["crit"] + c["warn"]
    t = Text()
    if firing:
        t.append(f"{GLYPH['crit']} {firing} firing", style=STYLE["crit"])
    if c["pending"]:
        t.append(" · " if t.plain else "").append(f"{GLYPH['pending']} {c['pending']} pending",
                                                  style=STYLE["pending"])
    if c["nodata"] and data.source == "kubernetes":
        t.append(" · " if t.plain else "").append(f"{GLYPH['nodata']} {c['nodata']} not read",
                                                  style=STYLE["nodata"])
    if not t.plain:
        t.append(f"{GLYPH['ok']} nothing firing", style=STYLE["ok"])
    source = data.note if data.source == "prometheus" else f"from Kubernetes only: {data.note}"
    t.append(f" · {source}", style=STYLE["faint"])
    return t


def _title(name: str) -> str:
    return name.replace("-", " ").upper()


def _short(name: str) -> str:
    return name[len("LangSmith"):] if name.startswith("LangSmith") and len(name) > 9 else name


def _spark(values: list[float], style: str) -> Text:
    top = max(values, default=0)
    cells = values[-10:]
    return Text("".join(SPARKS[min(7, int(v / top * 7.999))] if top > 0 else SPARKS[0]
                        for v in cells).ljust(10), style=style)


def _line(row: Row, name_w: int, spark_w: int, width: int) -> Text:
    style = STYLE[row.state]
    t = Text(f"{GLYPH[row.state]} ", style=style)
    t.append(_short(row.name)[:name_w].ljust(name_w), style=STYLE["label"] if row.state != "ok"
             else STYLE["faint"])
    t.append(f" {row.value:<8}", style=style)
    if spark_w:
        t.append(" ").append_text(_spark(row.series, style) if row.series else Text(" " * spark_w))
    room = width - t.cell_len - 1
    if row.hint and room > 8:
        t.append(" " + fmt.short(row.hint, room), style=STYLE["faint"])
    return t


def render_core(results: dict[str, PanelResult], width: int, height: int) -> RenderableType:
    result = results.get("core")
    if result is None:
        return Text("waiting for the first read", style=STYLE["faint"])
    if not result.ok:
        return status_text(result, CorePanel.needs)
    data: CoreData = result.data
    rows = [r for g in data.groups for r in g.rows]
    name_w = min(max((len(_short(r.name)) for r in rows), default=8), max(12, width // 3))
    spark_w = 11 if any(r.series for r in rows) else 0
    need = 2 + sum(len(g.rows) + 2 for g in data.groups)
    fold = need > height
    out: list[RenderableType] = [_verdict(data), Text("")]
    for g in data.groups:
        if fold and all(r.state == "ok" for r in g.rows):
            out.append(Text(f"{GLYPH['ok']} {g.name}: {len(g.rows)} ok", style=STYLE["faint"]))
            continue
        out.append(Text(_title(g.name), style=STYLE["label"]))
        out += [_line(r, name_w, spark_w, width) for r in g.rows]
        out.append(Text(""))
    return RichGroup(*out)
