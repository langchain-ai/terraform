"""Made-up clusters for trying the fleet view: `smithtop fleet --test`.

Each one is a Runtime whose panels return invented data with a little noise,
so cards fill in, trends move and every state a card can be in shows up at
once: an admin key, a workspace key, no key, a rollout, failing pods, a
growing ingest queue, rejected ingest and a cluster that can't be reached.
Nothing here touches a cluster, LangSmith or the connections folder.

A scenario names its sources ("prometheus + workspace key", "admin key, no prometheus",
"metrics-server only, no key") and shows only what those sources give. The cluster's charts
and LangSmith's vitals are read by the real code (cloud/promsource.py, vitals.py) from canned
Prometheus API responses, so the screen cannot show a number a real Prometheus would not have
produced; the instance-admin series go through InstanceHealth.parse the same way.
"""

from __future__ import annotations

import math
import random
import time
from collections.abc import Callable
from datetime import UTC, datetime
from typing import Any

from rich.console import RenderableType
from rich.pretty import Pretty

from . import catalog, deepdive, fmt, vitals
from .cloud.base import (
    Autoscaler,
    ClusterResources,
    EventInfo,
    NodeInfo,
    PodInfo,
    ResourceHistory,
    Scaling,
    WorkloadInfo,
)
from .cloud.promsource import PromMetrics
from .config import Config
from .dashboard import Runtime
from .errors import NoAccess, NotAvailable, NotConfigured
from .health import InstanceHealth
from .panel import Panel

PREFIX = "test-"
GiB = 1024 ** 3


def is_demo(name: str) -> bool:
    return name in SCENARIOS


def names() -> list[str]:
    return list(SCENARIOS)


def runtime(name: str) -> Runtime:
    """The made-up connection called name."""
    s = SCENARIOS[name]
    cfg = Config(cloud=s["cloud"], context=s["context"])
    cfg.connection = name
    if s.get("unreachable"):
        return Runtime(name, cfg, error=[
            f"can't reach the cluster: {s['endpoint'].split(':')[0]} doesn't resolve",
            "if the cluster is private, open your tunnel first"])
    return Runtime(name, cfg, _panels(s), _Adapter(name, s))


class _Adapter:
    """Enough of a cloud adapter for the dashboard's header."""

    def __init__(self, name: str, s: dict[str, Any]):
        metrics = {"prometheus": f"prometheus {_Prom.where}", "cloud monitoring": "cloud monitoring",
                   "metrics-server": "metrics-server, since start"}[s["metrics"]]
        self.text = (f"made-up {s['cloud']} cluster for smithtop fleet --test · {s['sources']} "
                     f"· metrics: {metrics}")

    def describe(self) -> str:
        return self.text


def _real() -> dict[str, type[Panel]]:
    """Each real panel class by key: its title names the made-up panel, its render draws it."""
    out: dict[str, type[Panel]] = {}
    todo = list(Panel.__subclasses__())
    while todo:
        cls = todo.pop()
        todo += cls.__subclasses__()
        if cls.key and cls.title:
            out[cls.key] = cls
    return out


class _Panel(Panel):
    """A made-up panel. It draws as the real one does, so the Cluster tab and its screenshot
    show tables rather than Python reprs; the real renders of these panels read nothing
    from self."""

    def __init__(self, key: str, make: Callable[[float], Any], interval: float | None = None,
                 optional: bool = False):
        self.real = _real().get(key)
        self.key, self.title, self.make = key, self.real.title if self.real else key, make
        self.interval, self.optional = interval, optional

    def fetch(self) -> Any:
        return self.make(time.time())

    def render(self, data: Any) -> RenderableType:
        if self.real is None or self.key in ("discovery",):
            return Pretty(data, max_length=8)
        return self.real.render(self, data)


def _wobble(base: float, spread: float, t: float, period: float = 600.0,
            seed: int = 0) -> float:
    """base, drifting by up to spread over time, plus a little noise."""
    return max(0.0, base * (1 + spread * math.sin(t / period + seed))
               + random.uniform(-0.03, 0.03) * base)


def _iso(t: float) -> str:
    return fmt.rfc3339(datetime.fromtimestamp(t, UTC))


def _series(now: float, f: Callable[[float], float], minutes: int = 60,
            step: int = 60) -> list[tuple[str, float]]:
    return [(_iso(t), f(t)) for t in (now - m * step for m in range(minutes, -1, -1))]


Sample = Callable[[float, float], float]  # (time, now) -> value


class _Prom:
    """A Prometheus that answers with canned API responses: vectors, matrices and the rules,
    in the JSON a real one returns, for the queries the real code sends (the cluster's from
    cloud/promsource.py, the vitals' from the chart's catalog). What no route matches is an
    empty result, as a Prometheus that lacks the metric gives."""

    where = "monitoring/kube-prometheus-stack-prometheus"

    def __init__(self, s: dict[str, Any], names: list[str]):
        self.s = s
        nodes, cpu_each, mem_each = s["nodes"], s["cpu_each"], s["mem_each"] * GiB
        load, seed = s["load"], sum(map(ord, s["endpoint"])) % 7
        full_cpu, full_mem = nodes * cpu_each, nodes * mem_each

        def cpu(t: float, now: float) -> float:
            return full_cpu * _wobble(load, 0.3, t, seed=seed)

        def mem(t: float, now: float) -> float:
            return full_mem * _wobble(load + 0.15, 0.05, t)

        def flat(v: float) -> Sample:
            return lambda t, now: v

        def per_node(f: Callable[[int], Sample]) -> list[tuple[dict[str, str], Sample]]:
            return [({"instance": _instance_of(i)}, f(i)) for i in range(nodes)]

        def node_cpu(i: int) -> Sample:
            return lambda t, now: cpu_each * _wobble(load, 0.3, t, seed=seed + i)

        def node_mem(i: int) -> Sample:
            return lambda t, now: mem_each * _wobble(load + 0.15, 0.05, t, seed=seed + i)

        self.routes: list[tuple[Callable[[str], bool], list[tuple[dict[str, str], Sample]]]] = [
            (lambda e: e.startswith("sum(rate(container_cpu_usage_seconds_total"), [({}, cpu)]),
            (lambda e: e.startswith("sum(container_memory_working_set_bytes"), [({}, mem)]),
            (lambda e: "resource_limits" in e and 'resource="cpu"' in e, [({}, flat(full_cpu * 0.9))]),
            (lambda e: "resource_requests" in e and 'resource="cpu"' in e, [({}, flat(full_cpu * 0.6))]),
            (lambda e: "resource_limits" in e and 'resource="memory"' in e, [({}, flat(full_mem * 0.9))]),
            (lambda e: "resource_requests" in e and 'resource="memory"' in e, [({}, flat(full_mem * 0.5))]),
            (lambda e: 'kube_node_status_allocatable{resource="cpu"}' in e, [({}, flat(full_cpu))]),
            (lambda e: 'kube_node_status_allocatable{resource="memory"}' in e, [({}, flat(full_mem))]),
            (lambda e: "node_network_receive_bytes_total" in e,
             [({}, lambda t, now: _wobble(nodes * 4e6, 0.4, t, 200))]),
            (lambda e: "node_network_transmit_bytes_total" in e,
             [({}, lambda t, now: _wobble(nodes * 2e6, 0.4, t, 200))]),
            (lambda e: e == "node_uname_info",
             [({"instance": _instance_of(i), "nodename": names[i]}, flat(1.0)) for i in range(nodes)]),
            (lambda e: "node_cpu_seconds_total" in e, per_node(node_cpu)),
            (lambda e: "node_memory_MemTotal_bytes" in e, per_node(node_mem)),
        ]
        if s["prometheus"]:
            self.routes += _vitals_routes(s)

    def _series(self, expr: str) -> list[tuple[dict[str, str], Sample]]:
        for match, series in self.routes:
            if match(expr):
                return series
        return []

    def run(self, endpoint: str, expr: str, **params: Any) -> list[dict[str, Any]]:
        series = self._series(expr)
        if endpoint == "query":
            now = float(params.get("time") or time.time())
            return [{"metric": labels, "value": [now, str(f(now, now))]} for labels, f in series]
        start, end, step = float(params["start"]), float(params["end"]), float(params["step"])
        stamps = [start + i * step for i in range(int((end - start) // step) + 1)]
        return [{"metric": labels, "values": [[t, str(f(t, end))] for t in stamps]}
                for labels, f in series]

    def rules(self) -> list[dict[str, Any]]:
        """The chart's rule groups; the scenario's firing alerts (by signal id) are in them."""
        firing = self.s.get("alerts", {})
        groups: dict[str, list[dict[str, Any]]] = {}
        for sid, group, severity in RULES:
            state = firing.get(sid)
            groups.setdefault(f"langsmith-{group}", []).append({
                "name": "LangSmith" + sid.title().replace("-", ""), "type": "alerting",
                "labels": {"severity": severity, "signal": sid},
                "alerts": [{"state": state, "labels": {}, "value": "1"}] if state else []})
        return [{"name": g, "rules": rules} for g, rules in groups.items()]


# (signal, the chart's rule group, severity): a sample of the rules the chart installs.
RULES = (("runs-lost", "write-path", "critical"), ("ingest-api-errors", "write-path", "critical"),
         ("backlog-age", "write-path", "critical"), ("backlog-retries", "write-path", "critical"),
         ("slow-writes", "write-path", "warning"), ("query-failures", "read-path", "critical"),
         ("slow-queries", "read-path", "warning"), ("redis-memory", "write-path", "critical"),
         ("metastore-connections", "stores", "critical"), ("pods-not-starting", "resources", "critical"))


def _instance_of(i: int) -> str:
    return f"10.0.0.{10 + i}:9100"


def _vitals_routes(s: dict[str, Any]) -> list[tuple[Callable[[str], bool], list[tuple[dict[str, str], Sample]]]]:
    """The queries the vitals panel sends (the chart's, by panel title and signal id) and the
    series a healthy install, or the scenario's trouble, gives for them."""
    ns = ["langsmith"]
    ingest = s["runs_per_min"] / 60 * 4  # several ingest requests per root run
    growing = s.get("queue_growing")

    def at(expr: str, f: Sample | None) -> tuple[Callable[[str], bool], list[tuple[dict[str, str], Sample]]]:
        # None: the metric is absent, as an install with no 5xx has no series of them
        return (lambda e: e == expr), ([] if f is None else [({"namespace": "langsmith"}, f)])

    def panel(title: str, i: int) -> str:
        return catalog.panel_queries(title, ns)[i]

    def ramp(top: float, minutes: float = 25) -> Sample:
        return lambda t, now: max(0.0, min(top, (t - (now - minutes * 60)) / (minutes * 60) * top))

    def noisy(base: float, spread: float, period: float = 300.0) -> Sample:
        return lambda t, now: _wobble(base, spread, t, period)

    redis_max = 2 * GiB
    return [
        at(panel("Work arriving and work written", 0), noisy(ingest, 0.3)),
        at(panel("Work arriving and work written", 1), noisy(ingest / 4, 0.3)),
        at(panel("Queries per second", 0), noisy(ingest / 8, 0.4, 400)),
        at(panel("Ingestion tasks: pending, running, waiting for retry", 0),
           (lambda t, now: 40 + ramp(5200)(t, now)) if growing else noisy(30, 0.5, 120)),
        at(panel("Redis memory, used and maximum", 0), noisy(0.41 * redis_max, 0.05, 900)),
        at(panel("Redis memory, used and maximum", 1), lambda t, now: float(redis_max)),
        at(catalog.signal_query("ingest-api-errors", ns), noisy(6, 0.2) if growing else None),
        at(catalog.signal_query("slow-queries", ns), noisy(12 if growing else 1.2, 0.2)),
        at(catalog.signal_query("backlog-age", ns), ramp(2400) if growing else noisy(4, 0.5)),
        at(catalog.signal_query("backlog-retries", ns), ramp(140) if growing else noisy(0.0, 0.0)),
        at(catalog.signal_query("slow-writes", ns), noisy(1.7 if growing else 0.9, 0.05)),
        at(catalog.signal_query("smithdb-write-failures", ns), noisy(1.2, 0.2) if growing else None),
        at(catalog.signal_query("metastore-connections", ns), noisy(35, 0.2, 700)),
        at(catalog.signal_query("redis-memory", ns), noisy(41, 0.05, 900)),
        # the rest of the write, read, compaction and store signals the LangSmith tab reads
        at(catalog.signal_query("ingest-api-latency", ns), noisy(0.4, 0.3)),
        at(catalog.signal_query("redis-hours-to-full", ns), noisy(60, 0.1, 900)),
        at(catalog.signal_query("redis-cpu", ns), noisy(12, 0.3)),
        at(catalog.signal_query("feedback-backlog-age", ns), noisy(3, 0.5)),
        at(catalog.signal_query("object-store-latency", ns), noisy(0.04, 0.3)),
        at(catalog.signal_query("segments-not-draining", ns), ramp(60) if growing else noisy(0.0, 0.0)),
        at(catalog.signal_query("api-errors", ns), noisy(0.4, 0.3)),
        at(catalog.signal_query("query-failures", ns), noisy(0.2, 0.3)),
        at(catalog.signal_query("compaction-backlog", ns), noisy(40, 0.4, 500)),
        at(catalog.signal_query("compaction-oldest-age", ns), noisy(90, 0.4, 500)),
        at(catalog.signal_query("compaction-failures", ns), noisy(1.0, 0.3)),
        at(catalog.signal_query("compaction-workers-saturated", ns), noisy(45, 0.3, 700)),
        at(catalog.signal_query("metastore-cpu", ns), noisy(22, 0.3, 700)),
        at(catalog.signal_query("volume-used", ns), noisy(48, 0.02, 3000)),
        at(catalog.signal_query("object-store-errors", ns), noisy(0.1, 0.3)),
    ]


def _panels(s: dict[str, Any]) -> list[Panel]:
    seed = sum(map(ord, s["endpoint"])) % 7
    nodes, cpu_each, mem_each = s["nodes"], s["cpu_each"], s["mem_each"] * GiB
    load = s["load"]
    names = [f"{s['node_prefix']}-{i:02d}" for i in range(nodes)]
    prom = _Prom(s, names)
    # Cloud monitoring keeps the hour; metrics-server gives a few minutes since smithtop started
    # (the real adapter has no more, so a cluster without a readable Prometheus shows no hour).
    minutes = 4 if s["metrics"] == "metrics-server" else 60

    def metrics(now: float) -> PromMetrics:
        return PromMetrics(prom.run, lambda: datetime.fromtimestamp(now, UTC))

    def node_list(now: float) -> list[NodeInfo]:
        out = []
        history = metrics(now).node_history(minutes) if s["metrics"] == "prometheus" else {}
        for i, name in enumerate(names):
            def cpu(t, i=i): return cpu_each * _wobble(load, 0.3, t, seed=seed + i)
            def mem(t, i=i): return mem_each * _wobble(load + 0.15, 0.05, t, seed=seed + i)
            cpus, mems = history.get(name) or (_series(now, cpu, minutes), _series(now, mem, minutes))
            out.append(NodeInfo(name, ready=i not in s.get("down", ()),
                                cpu_allocatable=cpu_each, mem_allocatable=mem_each,
                                cpu_hist=cpus, mem_hist=mems, created=_iso(now - 86400 * 5)))
        return out

    def resources(now: float) -> ClusterResources:
        if s["metrics"] == "prometheus":
            return metrics(now).cluster_resources(60)
        full_cpu, full_mem = nodes * cpu_each, nodes * mem_each
        cpu = ResourceHistory(_series(now, lambda t: full_cpu * _wobble(load, 0.3, t, seed=seed), minutes),
                              [], full_cpu, [(_iso(now), full_cpu * 0.6)])
        mem = ResourceHistory(_series(now, lambda t: full_mem * _wobble(load + 0.15, 0.05, t), minutes),
                              [], full_mem, [(_iso(now), full_mem * 0.5)])
        return ClusterResources(cpu, mem, 60)

    def pods(now: float) -> dict[str, Any]:
        out = []
        for i in range(s["pods"]):
            name = f"langsmith-{('backend', 'queue', 'platform-backend', 'frontend')[i % 4]}-{i:03d}"
            out.append(PodInfo(name, "Running", 1, 1, 0, _iso(now - 86400), namespace="langsmith"))
        for i in range(s.get("crashing", 0)):
            out.append(PodInfo(f"langsmith-ingest-queue-{i}", "Running", 0, 1, 12 + i,
                               _iso(now - 3600), reason="CrashLoopBackOff",
                               namespace="langsmith"))
        return {"pods": out}

    def workloads(now: float) -> list[WorkloadInfo]:
        roll = s.get("rollout")
        out = []
        for i, name in enumerate(("backend", "queue", "platform-backend", "frontend",
                                  "ingest-queue", "smithdb-query")):
            w = WorkloadInfo("Deployment", f"langsmith-{name}", 3, 3, 3, 3,
                             namespace="langsmith", generation=4, observed=4,
                             release="langsmith", chart=s["chart"],
                             started=_iso(now - 86400 * 3))
            if roll and i < 4:
                w.chart = roll["chart"]
                w.started = _iso(now - roll["ago"])
                if i >= roll["done"]:  # still replacing its pods
                    w.updated, w.ready, w.available = 1, 2, 2
            out.append(w)
        return out

    def scaling(now: float) -> dict[str, Any]:
        sc = s.get("scaled")
        return {"scalings": [Scaling(now - sc["ago"], "langsmith", sc["target"], sc["to"],
                                     sc["to"] - 2, "cpu above target")] if sc else [],
                # the Cluster tab reads the list: a made-up one that has scaled has run out of room
                "autoscalers": [Autoscaler(sc["target"], "langsmith", sc["target"], 2, sc["to"],
                                           sc["to"], sc["to"], "cpu 82%/60%")] if sc else []}

    def events(now: float) -> list[EventInfo]:
        return [EventInfo(_iso(now - 60 * (i + 1)), f"Pod/langsmith-ingest-queue-{i}",
                          "BackOff", "Back-off restarting failed container", 4)
                for i in range(s.get("crashing", 0) * 2)]

    def datastores(now: float) -> dict[str, Any]:
        rows = [{"kind": "postgres", "name": "postgres", "state": "ok", "where": "external",
                 "conns": "41", "cpu": "18%", "mem": "52%", "disk": "47%"},
                {"kind": "redis", "name": "redis", "state": "1/1 ready", "where": "in-cluster",
                 "conns": "-", "cpu": "-", "mem": "-", "disk": "-"}]
        if s.get("store_down"):
            rows[1]["state"] = "0/1 ready"
        return {"rows": rows, "notes": []}

    def health(now: float) -> dict[str, Any]:
        return {"ok": True, "ms": _wobble(s["ms"], 0.4, now, 60), "info": {"version": s["version"]}}

    panels: list[Panel] = [
        _Panel("nodes", node_list), _Panel("cluster_resources", resources, 30.0),
        _Panel("k8s_pods", pods), _Panel("k8s_workloads", workloads),
        _Panel("k8s_scaling", scaling), _Panel("k8s_events", events),
        _Panel("datastores", datastores, 30.0), _Panel("ls_health", health),
    ]
    if s["prometheus"]:
        panels.append(_Panel("ls_vitals", lambda now: vitals.read(prom, ["langsmith"], now), 60.0,
                             optional=True))
        panels.append(_Panel("ls_deep", lambda now: deepdive.read(prom, ["langsmith"], now), 30.0,
                             optional=True))
    else:
        def no_prometheus(now: float) -> Any:
            raise NotAvailable("no Prometheus Service found")
        panels.append(_Panel("ls_vitals", no_prometheus, 60.0, optional=True))
        panels.append(_Panel("ls_deep", no_prometheus, 30.0, optional=True))
    key = s.get("key")
    if key is None:
        def missing(now: float) -> Any:
            raise NotConfigured("optional: no API key in this made-up connection")
        for k in ("ls_rate", "ls_activity", "ls_errors", "ls_limits", "ls_projects", "ls_slow",
                  "ls_feedback", "ls_workspace"):
            panels.append(_Panel(k, missing))
        panels.append(_Panel("ls_instance", missing, 60.0, optional=True))
        return panels
    panels += _workspace(s)
    if key == "admin":
        panels.append(_Panel("ls_instance", lambda now: _instance(s, now), 60.0, optional=True))
    else:
        def not_admin(now: float) -> Any:
            raise NoAccess("this key isn't an instance admin's (HTTP 403)")
        panels.append(_Panel("ls_instance", not_admin, 60.0, optional=True))
    return panels


def _workspace(s: dict[str, Any]) -> list[Panel]:
    """The panels any workspace key reads: runs, errors, latency, usage, limits."""
    runs, err = s["runs_per_min"], s["error_rate"]
    projects = s["projects"]
    history: list[tuple[float, float, float]] = []

    def rate(now: float) -> dict[str, Any]:
        total = _wobble(runs, 0.35, now, 300)
        errors = total * _wobble(err, 0.5, now, 200)
        history.append((now, total, errors))
        del history[:-720]
        shares = [0.6, 0.25, 0.1, 0.05][:projects] + [0.0] * max(0, projects - 4)
        rows = sorted(((p, total * share, int(total * share * 60))
                       for p, share in zip(_project_names(projects), shares, strict=False)),
                      key=lambda r: -r[1])
        return {"total": total, "errors": errors, "rows": rows,
                "since": datetime.now(UTC), "history": list(history)}

    def activity(now: float) -> dict[str, Any]:
        count = int(runs * 60 * _wobble(1, 0.1, now))
        return {"projects": projects, "minutes": 60, "run_count": count,
                "error_rate": _wobble(err, 0.3, now, 900),
                "latency_p50": _wobble(s["p50"], 0.2, now), "latency_p99": _wobble(s["p99"], 0.3, now),
                "first_token_p50": _wobble(s["p50"] / 3, 0.2, now),
                "total_tokens": count * 1800, "total_cost": count * 0.004,
                "last_run_start_time": _iso(now - 2)}

    def errors(now: float) -> list[dict[str, Any]]:
        if not err:
            return []
        return [{"start_time": _iso(now - 40 - 90 * i), "project": _project_names(projects)[0],
                 "name": ("agent", "retriever", "summarize")[i % 3],
                 "error_preview": s.get("error", "TimeoutError: tool call exceeded 30s")}
                for i in range(3)]

    def limits(now: float) -> dict[str, Any]:
        if s.get("rejected"):
            return {"in_reject_set": True, "usage_limit_type": "monthly_traces",
                    "tenant_limit": 5_000_000}
        return {"in_reject_set": False}

    def project_rows(now: float) -> dict[str, Any]:
        shares = [0.6, 0.25, 0.1, 0.05] + [0.0] * projects
        rows = []
        for name, share in zip(_project_names(projects), shares, strict=False):
            count = int(runs * 60 * share)
            stats = {"run_count": count, "error_rate": _wobble(err, 0.4, now) if count else None,
                     "latency_p50": _wobble(s["p50"], 0.2, now), "latency_p99": _wobble(s["p99"], 0.3, now),
                     "total_tokens": count * 1800, "total_cost": count * 0.004}
            rows.append({"id": name, "name": name, "stats": stats})
        return {"rows": rows, "more": False}

    def slowest(now: float) -> list[dict[str, Any]]:
        return [{"latency_seconds": s["p99"] * (1 - i * 0.08), "project": _project_names(projects)[i % projects],
                 "name": ("agent", "retriever", "summarize")[i % 3], "status": "error" if i == 1 else "success",
                 "start_time": _iso(now - 120 * (i + 1))} for i in range(5)]

    def feedback(now: float) -> list[dict[str, Any]]:
        return [{"created_at": _iso(now - 300 * (i + 1)), "project": _project_names(projects)[i % projects],
                 "key": ("helpfulness", "correctness", "thumbs")[i % 3], "score": (1, 0, 1, 1)[i % 4],
                 "comment": ("great answer", "cited the wrong doc", "", "fast and right")[i % 4]}
                for i in range(4)]

    def objects(now: float) -> dict[str, Any]:
        return {"tracer_session_count": projects, "dataset_count": 12, "annotation_queue_count": 2,
                "repo_count": 9, "deployment_count": 3, "evaluator_count": 5}

    return [_Panel("ls_rate", rate), _Panel("ls_activity", activity, 60.0),
            _Panel("ls_errors", errors), _Panel("ls_limits", limits),
            _Panel("ls_projects", project_rows, 60.0), _Panel("ls_slow", slowest, 60.0),
            _Panel("ls_feedback", feedback, 60.0), _Panel("ls_workspace", objects, 60.0)]


def _project_names(n: int) -> list[str]:
    base = ["support-agent", "search", "evals-nightly", "summarizer", "triage", "playground"]
    return (base + [f"project-{i}" for i in range(n)])[:n]


def _instance(s: dict[str, Any], now: float) -> InstanceHealth:
    """The install-wide series an instance admin's key reads."""
    ingest = s["runs_per_min"] / 60 * 4  # several ingest requests per root run
    growing = s.get("queue_growing")
    series = {
        "langsmith.ingest_requests.rate": lambda t: _wobble(ingest, 0.3, t, 300),
        "langsmith.ingest_requests.p50": lambda t: _wobble(0.04, 0.2, t),
        "langsmith.ingest_requests.p99": lambda t: _wobble(0.3, 0.3, t),
        "langsmith.read_requests.rate": lambda t: _wobble(ingest / 8, 0.4, t, 400),
        "langsmith.ingest_queue.pending": (
            (lambda t: max(0.0, 40 + (t - (now - 1500)) / 60 * 180)) if growing
            else (lambda t: _wobble(30, 0.5, t, 120))),
        "smithdb.requests.rate": lambda t: _wobble(ingest * 1.5, 0.3, t, 300),
        "smithdb.requests.error_rate": lambda t: _wobble(0.002, 0.5, t),
        "smithdb.requests.p99": lambda t: _wobble(0.25, 0.3, t),
        "smithdb.up/10.0.0.11": lambda t: 1.0,
        "smithdb.up/10.0.0.12": lambda t: 1.0,
        "postgres.connections_ratio": lambda t: _wobble(0.35, 0.2, t),
        "postgres.size_bytes": lambda t: 42 * GiB,
        "redis.memory_used_ratio": lambda t: _wobble(0.4, 0.1, t),
        "redis.commands.rate": lambda t: _wobble(ingest * 20, 0.3, t),
    }
    body = {"series": [{"id": sid, "name": sid, "unit": ""} for sid in series],
            "data": [{"series_id": sid, "timestamp": ts, "value": v}
                     for sid, f in series.items() for ts, v in _series(now, f)]}
    return InstanceHealth.parse(body)


SCENARIOS: dict[str, dict[str, Any]] = {
    # sources: what the scenario's data comes from. metrics: the cluster charts' source;
    # prometheus: whether the vitals can be read; key: the LangSmith key (admin, workspace or none).
    f"{PREFIX}prod-us": dict(  # busy and healthy
        sources="prometheus + workspace key", metrics="prometheus", prometheus=True, key="workspace",
        cloud="kubernetes", context="rke2-prod-us", endpoint="203.0.113.10", node_prefix="rke2-prod-us", nodes=6,
        cpu_each=16, mem_each=64, load=0.45, pods=42, chart="langsmith-0.18.28", version="0.18.2026121400",
        ms=140, runs_per_min=320, error_rate=0.012, p50=1.4, p99=11, projects=6),
    f"{PREFIX}prod-eu": dict(  # a Helm upgrade halfway through
        sources="prometheus + workspace key", metrics="cloud monitoring", prometheus=True, key="workspace",
        cloud="gcp", context="gke_acme_europe-west1_prod-eu", endpoint="203.0.113.20", node_prefix="gke-prod-eu", nodes=4,
        cpu_each=16, mem_each=64, load=0.35, pods=30, chart="langsmith-0.18.28", version="0.18.2026121400",
        ms=180, runs_per_min=140, error_rate=0.02, p50=1.2, p99=9,
        projects=4, rollout={"chart": "langsmith-0.18.30", "ago": 240, "done": 2}),
    f"{PREFIX}staging": dict(  # crashing ingest queue and a growing backlog, the chart's alerts firing
        sources="prometheus + workspace key", metrics="prometheus", prometheus=True, key="workspace",
        cloud="openshift", context="staging", endpoint="api.staging.example.internal:6443",
        node_prefix="ocp-staging", nodes=3, cpu_each=8, mem_each=32, load=0.25, pods=18,
        crashing=2, chart="langsmith-0.18.30", version="0.18.2026121900", ms=260,
        runs_per_min=25, error_rate=0.07, p50=2.1, p99=34, projects=3, queue_growing=True,
        alerts={"backlog-age": "firing", "ingest-api-errors": "firing", "slow-writes": "pending"},
        error="ConnectionError: ingest queue unavailable"),
    f"{PREFIX}eu-limits": dict(  # ingest rejected at its usage limit, recently scaled up
        sources="admin key, no prometheus", metrics="cloud monitoring", prometheus=False, key="admin",
        cloud="gcp", context="gke_acme_europe-west4_eu-limits", endpoint="203.0.113.30", node_prefix="gke-eu-limits", nodes=3,
        cpu_each=8, mem_each=32, load=0.7, pods=20, chart="langsmith-0.18.28", version="0.18.2026121400",
        ms=210, runs_per_min=60, error_rate=0.0, p50=0.9, p99=4, projects=2,
        rejected=True, store_down=True,
        scaled={"ago": 300, "target": "langsmith-ingest-queue", "to": 6}),
    f"{PREFIX}dev": dict(  # a bare-metal k3s lab, no API key: the cluster side only
        sources="metrics-server only, no key", metrics="metrics-server", prometheus=False, key=None,
        cloud="kubernetes", context="k3s-lab", endpoint="203.0.113.40", node_prefix="lab-dev", nodes=2, cpu_each=4,
        mem_each=16, load=0.15, pods=14, chart="langsmith-0.18.30", version="0.18.2026121900",
        ms=90, down=(1,)),
    f"{PREFIX}edge": dict(  # can't be reached
        cloud="openshift", context="edge", endpoint="api.edge.example.internal:6443", unreachable=True),
}
