"""Cloud panels. They draw the discovered install through any CloudAdapter."""

from __future__ import annotations

import time
from datetime import UTC, datetime, timedelta
from typing import Any

from rich.console import Group, RenderableType
from rich.table import Table
from rich.text import Text

from .. import fmt, theme
from ..activity import ActivityData, LogBook
from ..deepdive import LangSmithDeepPanel
from ..errors import NoAccess, NotAvailable, PanelError
from ..kube import Discovery, list_autoscaling, list_nodes, list_pods, list_warning_events, list_workloads
from ..panel import Panel, table
from ..vitals import VitalsPanel
from .base import CloudAdapter, ClusterResources, LogHistory, NodeInfo, PodHistory, starting, unhealthy

# History each feed reads: the glance page's longest range (an hour) and a margin,
# so the range can be changed without waiting for data.
FETCH_MINUTES = 65


def _table(*columns: tuple[str, str], flex: int = 0) -> Table:
    return table(*columns, flex=flex)


class _CloudPanel(Panel):
    group = "cloud"
    method = "kube"

    def __init__(self, adapter: CloudAdapter, discovery: Discovery):
        self.adapter, self.discovery = adapter, discovery
        self.needs = adapter.needs.get(self.method, "")


class DiscoveryPanel(_CloudPanel):
    key, title, method = "discovery", "Discovered install", "kube"

    def fetch(self):
        return self.discovery.get()

    def render(self, inst) -> RenderableType:
        t = Table.grid(padding=(0, 1))
        t.add_column(style=theme.HEAD, no_wrap=True)
        t.add_column()
        t.add_row("cluster", self.adapter.describe())
        t.add_row("namespaces", ", ".join(inst.namespaces))
        t.add_row("version", f"{inst.version}  [{theme.LABEL}]({inst.version_source})[/]")
        t.add_row("URL", f"{inst.langsmith_url or '-'}  [{theme.LABEL}]({inst.url_source or 'not found'})[/]")
        if inst.flags:
            t.add_row("settings", ", ".join(f"{k}={v}" for k, v in sorted(inst.flags.items())))
        stores = _counts(f"{d.kind} {d.where}" for d in inst.datastores)
        t.add_row("datastores", stores or "-")
        t.add_row("buckets", ", ".join(f"{b.name} ({b.engine})" for b in inst.buckets) or "-")
        parts: list[RenderableType] = [t]
        parts += [Text(n, style=theme.WARN) for n in inst.notes]
        return Group(*parts)


def _counts(items) -> str:
    counts: dict[str, int] = {}
    for i in items:
        counts[i] = counts.get(i, 0) + 1
    return ", ".join(f"{n}× {k}" if n > 1 else k for k, n in counts.items())


class ClusterResourcesPanel(_CloudPanel):
    """Cluster CPU and memory: usage, requests and limits over time."""

    key, title, method = "cluster_resources", "Cluster CPU & memory", "cluster_resources"
    interval = 30.0

    def __init__(self, adapter: CloudAdapter, discovery: Discovery,
                 minutes: int = FETCH_MINUTES):
        super().__init__(adapter, discovery)
        self.minutes = minutes

    def fetch(self) -> ClusterResources:
        return self.adapter.cluster_resources(self.minutes)

    def render(self, data: ClusterResources) -> RenderableType:
        from ..glance import cluster_charts
        return cluster_charts(data, None, time.time())


class NodesPanel(_CloudPanel):
    key, title, method = "nodes", "Nodes", "kube"
    interval = 30.0

    def fetch(self) -> list[NodeInfo]:
        nodes = list_nodes(self.adapter.kube_get)
        try:  # usage over time is extra: nodes still show without metrics access
            hist = self.adapter.node_history(FETCH_MINUTES)
        except PanelError:
            hist = {}
        for n in nodes:
            n.cpu_hist, n.mem_hist = hist.get(n.name, ([], []))
        return nodes

    def render(self, nodes: list[NodeInfo]) -> RenderableType:
        t = _table(("node", "left"), ("ready", "left"), ("cpu", "right"), ("memory", "right"))
        for n in nodes:
            t.add_row(n.name, Text("yes" if n.ready else "NO", style=theme.OK if n.ready else theme.FAIL),
                      fmt.cpu_short(n.cpu_allocatable), fmt.bytes_short(n.mem_allocatable))
        return t


class PodMetricsPanel(_CloudPanel):
    """Per-pod CPU and memory over the last hour, and network now."""

    key, title, method = "pod_metrics", "Pod metrics", "pod_history"
    interval = 30.0

    def fetch(self) -> PodHistory:
        return self.adapter.pod_history(self.discovery.get().namespaces, FETCH_MINUTES)

    def render(self, data: PodHistory) -> RenderableType:
        return Text(f"{len(data.cpu)} pods with CPU history", style=theme.LABEL)


def _oldest(entries: list, default: float) -> float:
    times = [t.timestamp() for e in entries if (t := fmt.parse_time(e.time))]
    return min(times, default=default)


class LogRatePanel(_CloudPanel):
    """Log lines a minute over the last hour, from the cloud's own counts: reading
    an hour of entries would be far too many on a busy install."""

    key, title, method = "log_rate", "Log lines / minute", "log_history"
    interval = 30.0
    optional = True

    def fetch(self) -> LogHistory:
        return self.adapter.log_history(self.discovery.get().namespaces, FETCH_MINUTES)

    def render(self, data: LogHistory) -> RenderableType:
        last = data.lines[-1][1] if data.lines else 0
        return Text(f"{last:.0f} lines/min", style=theme.LABEL)


class PodActivityPanel(_CloudPanel):
    """What each pod is doing, from its last minute of container logs."""

    key, title, method = "pod_activity", "Pod activity (logs)", "recent_logs"
    interval = 10.0
    optional = True

    def __init__(self, adapter: CloudAdapter, discovery: Discovery, window: float = 60.0,
                 lookback: float = 300.0, clock=time.time):
        super().__init__(adapter, discovery)
        self.window, self.lookback, self.clock = window, lookback, clock
        self.book = LogBook(keep_seconds=FETCH_MINUTES * 60)

    def fetch(self) -> ActivityData:
        now = self.clock()
        namespaces = self.discovery.get().namespaces
        # The first read looks back a few minutes, so quiet pods show what they last did.
        oldest = datetime.fromtimestamp(now - max(self.window, self.lookback), UTC)
        since = fmt.rfc3339(oldest)
        first = not self.book.newest
        if not first:  # only what is new, with a little overlap for late entries
            newest = fmt.parse_time(self.book.newest)
            if newest and newest > oldest:
                since = fmt.rfc3339(newest - timedelta(seconds=15))
        batch = self.adapter.recent_logs(namespaces, since)
        self.book.add(batch)
        if first:  # counts are whole from where the first read reached
            self.book.covered_from = (oldest.timestamp() if batch.complete
                                      else _oldest(batch, now))
        return self.book.data(now, self.window)

    def render(self, data: ActivityData) -> RenderableType:
        t = _table(("pod", "left"), ("doing", "left"))
        for (_ns, pod), act in sorted(data.pods.items()):
            t.add_row(pod, Text(act.text, style=act.style))
        return t


class PodsPanel(_CloudPanel):
    key, title, method = "k8s_pods", "Pods", "kube"
    interval = 10.0

    def __init__(self, adapter: CloudAdapter, discovery: Discovery, usage: bool = True):
        super().__init__(adapter, discovery)
        self.usage = usage  # the glance page takes usage from PodMetricsPanel instead

    def fetch(self) -> dict[str, Any]:
        namespaces = self.discovery.get().namespaces
        pods = list_pods(self.adapter.kube_get, namespaces)
        usage, note = {}, ""
        try:
            if self.usage:
                usage = self.adapter.pod_usage(namespaces)
        except PanelError as e:
            # Pods still show; only the CPU and memory columns are missing.
            need = self.adapter.needs.get("pod_usage", "")
            note = f"CPU/memory: {e.status}" + (f" (needs {need})" if need else "")
        return {"pods": pods, "usage": usage, "note": note, "multi": len(namespaces) > 1}

    def render(self, data: dict[str, Any]) -> RenderableType:
        pods, usage = data["pods"], data["usage"]
        t = _table(("pod", "left"), ("state", "left"), ("ready", "right"),
                   ("restarts", "right"), ("cpu", "right"), ("mem", "right"), ("age", "right"))

        now = time.time()
        # Failing pods first, then starting ones, then by restarts.
        for p in sorted(pods, key=lambda p: (not unhealthy(p), starting(p, now), -p.restarts,
                                             p.name)):
            u = usage.get((p.namespace, p.name))
            name = f"{p.namespace}/{p.name}" if data["multi"] else p.name
            up = starting(p, now)
            state = (Text(f"starting ({p.reason or p.phase})", style=theme.ACCENT) if up else
                     Text(p.reason or p.phase, style=theme.BOLD_FAIL if unhealthy(p) else theme.OK))
            t.add_row(name, state,
                      f"{p.ready}/{p.containers}",
                      Text(str(p.restarts), style=theme.WARN if p.restarts else ""),
                      fmt.cores(u.cpu_cores) if u else "-",
                      fmt.size(u.memory_bytes) if u else "-",
                      fmt.ago(p.created))
        rising = sum(1 for p in pods if starting(p, now))
        bad = sum(1 for p in pods if unhealthy(p)) - rising
        head = Text(f"{len(pods)} pods, ", style=theme.LABEL)
        head.append(f"{bad} not ready", style=theme.BOLD_FAIL if bad else theme.OK)
        if rising:
            head.append(f", {rising} starting", style=theme.ACCENT)
        parts: list[RenderableType] = [head, t if pods else Text("no pods", style=theme.LABEL)]
        if data["note"]:
            parts.append(Text(data["note"], style=theme.WARN))
        return Group(*parts)


class WorkloadsPanel(_CloudPanel):
    key, title, method = "k8s_workloads", "Deployments & StatefulSets", "kube"

    def fetch(self) -> list:
        return list_workloads(self.adapter.kube_get, self.discovery.get().namespaces)

    def render(self, items: list) -> RenderableType:
        """Workloads short of their replicas get a row each; the rest share a list."""
        if not items:
            return Text("none", style=theme.LABEL)

        def name(w) -> str:
            return f"{'sts/' if w.kind == 'StatefulSet' else ''}{w.name}"
        short = sorted((w for w in items if w.ready < w.desired or w.rolling), key=name)
        whole = sorted((w for w in items if w not in short), key=name)
        parts: list[RenderableType] = []
        if short:
            t = _table(("workload", "left"), ("ready", "right"), ("up-to-date", "right"),
                       ("available", "right"), ("state", "left"), ("chart", "left"))
            for w in short:
                state = (Text(f"rolling, began {fmt.ago(w.started)} ago", style=theme.ACCENT)
                         if w.rolling else Text("short of replicas", style=theme.FAIL))
                t.add_row(name(w), Text(f"{w.ready}/{w.desired}",
                                        style=theme.ACCENT if w.rolling else theme.BOLD_FAIL),
                          str(w.updated), str(w.available), state, w.chart)
            parts.append(t)
        charts = sorted({(w.release, w.chart) for w in items if w.release and w.chart})
        if charts:
            parts.append(Text(" · ".join(f"helm release {r}: chart {c}" for r, c in charts),
                              style=theme.LABEL))
        if whole:
            line = Text(f"{len(whole)} fully ready: ", style=theme.OK)
            for i, w in enumerate(whole):
                if i:
                    line.append(", ", style=theme.FAINT)
                line.append(name(w))
                if w.desired != 1:
                    line.append(f" {w.ready}/{w.desired}", style=theme.LABEL)
            parts.append(line)
        return Group(*parts)


class ScalingPanel(_CloudPanel):
    """Autoscalers and the replica changes they made, so a new pod has a cause."""

    key, title, method = "k8s_scaling", "Autoscaling", "kube"
    interval = 10.0

    def fetch(self) -> dict[str, Any]:
        scalers, scalings = list_autoscaling(self.adapter.kube_get,
                                             self.discovery.get().namespaces)
        return {"autoscalers": scalers, "scalings": scalings}

    def render(self, data: dict[str, Any]) -> RenderableType:
        scalers, scalings = data["autoscalers"], data["scalings"]
        if not scalers:
            return Text("no autoscalers", style=theme.LABEL)
        parts: list[RenderableType] = []
        if scalings:
            t = _table(("when", "right"), ("workload", "left"), ("replicas", "right"),
                       ("why", "left"), flex=3)
            for s in scalings[:8]:
                size = f"{s.before if s.before is not None else '?'} → {s.to}"
                t.add_row(f"{fmt.ago_seconds(time.time() - s.time)} ago", s.target,
                          Text(size, style=theme.ACCENT if s.up else theme.LABEL),
                          s.reason + (f" (×{s.count})" if s.count > 1 else ""))
            parts.append(t)
        else:
            parts.append(Text("no scaling in the last hour", style=theme.LABEL))
        t = _table(("autoscaler", "left"), ("replicas", "right"), ("range", "right"),
                   ("now / target", "left"), flex=0)
        for a in sorted(scalers, key=lambda a: a.target):
            at_max = a.current >= a.max > 0
            t.add_row(a.target, Text(f"{a.current}" + (f" → {a.desired}" if a.desired != a.current
                                                       else ""),
                                     style=theme.ACCENT if a.desired != a.current else
                                     theme.WARN if at_max else ""),
                      Text(f"{a.min}–{a.max}" + (" at max" if at_max else ""),
                           style=theme.WARN if at_max else ""), a.metrics or "-")
        parts.append(t)
        return Group(*parts)


class EventsPanel(_CloudPanel):
    key, title, method = "k8s_events", "Warning events", "kube"

    def fetch(self) -> list:
        return list_warning_events(self.adapter.kube_get, self.discovery.get().namespaces)

    def render(self, items: list) -> RenderableType:
        if not items:
            return Text("no warning events", style=theme.OK)
        t = _table(("object", "left"), ("ago", "right"), ("reason", "left"), ("x", "right"),
                   ("message", "left"), flex=4)
        for e in items:
            t.add_row(fmt.short(e.object, 40), fmt.ago(e.time), Text(e.reason, style=theme.WARN),
                      str(e.count), fmt.short(e.message, 90))
        return t


def _owned(pod, ref) -> bool:
    """Whether a pod belongs to an in-cluster datastore's workload."""
    if ref.selector:
        return all(pod.labels.get(k) == v for k, v in ref.selector.items())
    return pod.name.startswith(ref.workload + "-")


class DatastoresPanel(_CloudPanel):
    """Postgres, Redis and ClickHouse the install uses or runs, wherever they are."""

    key, title, method = "datastores", "Datastores", "managed_datastore"

    def fetch(self) -> dict[str, Any]:
        inst = self.discovery.get()
        refs = inst.datastores
        notes: list[str] = []
        pods: dict[str, list] = {}
        usage, volumes = {}, {}
        in_cluster_ns = sorted({r.namespace for r in refs if r.where == "in-cluster" and r.namespace})
        if in_cluster_ns:
            for ns in in_cluster_ns:
                pods[ns] = list_pods(self.adapter.kube_get, [ns])
            # Apart, so a cluster with metrics-server but no volume source still shows
            # CPU and memory.
            try:
                usage = self.adapter.pod_usage(in_cluster_ns)
            except PanelError as e:
                notes.append(f"in-cluster CPU/memory: {e.status} "
                             f"(needs {self.adapter.needs.get('pod_usage', '')})")
            try:
                volumes = self.adapter.volume_usage(in_cluster_ns)
            except PanelError:
                pass  # disk stays "-": the Cluster tab says why volume use is missing
        rows = []
        for r in refs:
            row = {"name": r.purpose, "kind": r.kind, "where": r.where, "state": "-",
                   "conns": "-", "cpu": "-", "mem": "-", "disk": "-", "guess": r.guess,
                   "at": r.host or (f"{r.namespace}/{r.workload}" if r.namespace else "")}
            if r.where == "in-cluster":
                mine = [p for p in pods.get(r.namespace, []) if _owned(p, r)]
                if mine:
                    ready = sum(p.ready for p in mine)
                    total = sum(p.containers for p in mine)
                    row["state"] = f"{ready}/{total} ready"
                    cpu = [usage[(r.namespace, p.name)].cpu_cores for p in mine
                           if (r.namespace, p.name) in usage]
                    mem = [usage[(r.namespace, p.name)].memory_bytes for p in mine
                           if (r.namespace, p.name) in usage]
                    vol = [volumes[(r.namespace, p.name)] for p in mine
                           if (r.namespace, p.name) in volumes]
                    row["cpu"] = fmt.cores(sum(c for c in cpu if c)) if cpu else "-"
                    row["mem"] = fmt.size(sum(m for m in mem if m)) if mem else "-"
                    row["disk"] = fmt.pct(max(vol)) if vol else "-"
                else:
                    row["state"] = "no pods" if r.namespace else r.note or "-"
                    if r.note and r.namespace:
                        notes.append(f"{r.purpose} {r.kind}: {r.note}")
            elif r.where in ("managed", "external"):
                try:
                    name, metrics = self.adapter.managed_datastore(r)
                    row.update(metrics)
                    row["name"] = f"{r.purpose} ({name})"
                except NoAccess as e:
                    # Missing permission, not an outage: say which.
                    row["state"] = "no access"
                    row["needs"] = self.adapter.needs.get(f"managed_{r.kind}", "")
                    notes.append(f"{r.purpose} {r.kind} at {r.host or r.instance}: {e}")
                except NotAvailable as e:
                    # Located, but this cloud has nothing to measure it with.
                    row["state"] = "no metrics"
                    notes.append(f"{r.purpose} {r.kind} at {r.host or r.instance}: {e}")
                except PanelError as e:
                    row["state"] = e.status
                    notes.append(f"{r.purpose} {r.kind} at {r.host or r.instance}: {e}")
            else:
                row["state"] = "not visible"
                hint = (f"; probably {r.guess} (unconfirmed: save it with "
                        f"`smithtop add CONNECTION`)" if r.guess else
                        "; name it with `smithtop add CONNECTION`")
                notes.append(f"{r.purpose} {r.kind}: {r.note}{hint}")
            rows.append(row)
        return {"rows": rows, "notes": notes}

    def render(self, data: dict[str, Any]) -> RenderableType:
        rows = data["rows"]
        if not rows:
            body: RenderableType = Text("no datastores found", style=theme.LABEL)
        else:
            body = _table(("name", "left"), ("kind", "left"), ("where", "left"), ("at", "left"),
                          ("state", "left"), ("conns", "right"), ("cpu", "right"),
                          ("mem", "right"), ("disk", "right"))
            for r in sorted(rows, key=lambda r: (r["where"] == "in-cluster", r["kind"], r["name"])):
                style = theme.WARN if r["state"] in ("not visible", "no access", "unavailable") \
                    else (theme.BOLD_FAIL if r["state"].startswith("0/") else
                          theme.LABEL if r["state"] == "no metrics" else "")
                at = r.get("at") or (f"probably {r['guess']}?" if r.get("guess") else "-")
                body.add_row(r["name"], r["kind"], r["where"], at, Text(r["state"], style=style),
                             r["conns"], r["cpu"], r["mem"], r["disk"])
        return Group(body, *(Text(n, style=theme.WARN) for n in data["notes"]))


class ObjectStoragePanel(_CloudPanel):
    key, title, method = "storage", "Object storage", "bucket_metrics"

    def fetch(self) -> dict[str, Any]:
        buckets = self.discovery.get().buckets
        metrics: dict[str, dict[str, str]] = {}
        note = ""
        if buckets:
            try:
                metrics = self.adapter.bucket_metrics(buckets)
            except PanelError as e:
                note = f"metrics: {e.status} (needs {self.needs})"
        return {"buckets": buckets, "metrics": metrics, "note": note}

    def render(self, data: dict[str, Any]) -> RenderableType:
        if not data["buckets"]:
            return Text("no buckets in the install's settings", style=theme.LABEL)
        # S3 reports object counts; a column only when some bucket has one.
        objects = any("objects" in m for m in data["metrics"].values())
        cols = [("bucket", "left"), ("engine", "left"), ("used by", "left"), ("size", "right")]
        cols += [("objects", "right")] if objects else []
        t = _table(*cols, ("req/h", "right"), ("err%", "right"))
        for b in data["buckets"]:
            m = data["metrics"].get(b.name, {})
            cells = [b.name, b.engine, b.purpose, m.get("size", "-")]
            cells += [m.get("objects", "-")] if objects else []
            t.add_row(*cells, m.get("req", "-"), m.get("err", "-"))
        parts: list[RenderableType] = [t]
        if data["note"]:
            parts.append(Text(data["note"], style=theme.WARN))
        return Group(*parts)


def build_cloud_panels(adapter: CloudAdapter, discovery: Discovery) -> list[Panel]:
    return ([cls(adapter, discovery) for cls in (DiscoveryPanel, ClusterResourcesPanel, NodesPanel)]
            + [PodsPanel(adapter, discovery, usage=False)]
            + [cls(adapter, discovery) for cls in (PodMetricsPanel, LogRatePanel, PodActivityPanel,
                                                   WorkloadsPanel, ScalingPanel, EventsPanel,
                                                   DatastoresPanel,
                                                   ObjectStoragePanel)]
            + [VitalsPanel(adapter, discovery), LangSmithDeepPanel(adapter, discovery)])
