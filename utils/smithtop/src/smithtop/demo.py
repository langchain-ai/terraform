"""Made-up clusters for trying the fleet view: `smithtop fleet --test`.

Each one is a Runtime whose panels return invented data with a little noise,
so cards fill in, trends move and every state a card can be in shows up at
once: an admin key, a workspace key, no key, a rollout, failing pods, a
growing ingest queue, rejected ingest and a cluster that can't be reached.
Nothing here touches a cluster, LangSmith or the connections folder.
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

from . import fmt
from .cloud.base import ClusterResources, EventInfo, NodeInfo, PodInfo, ResourceHistory, Scaling, WorkloadInfo
from .config import Config
from .dashboard import Runtime
from .errors import NotConfigured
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
        self.text = f"made-up {s['cloud']} cluster for smithtop fleet --test"

    def describe(self) -> str:
        return self.text


def _titles() -> dict[str, str]:
    """Each real panel's human title by key, so the Detail tab's headings read as
    they do on a real cluster rather than as keys (K8S_SCALING)."""
    out: dict[str, str] = {}
    todo = list(Panel.__subclasses__())
    while todo:
        cls = todo.pop()
        todo += cls.__subclasses__()
        if cls.key and cls.title:
            out[cls.key] = cls.title
    return out


class _Panel(Panel):
    def __init__(self, key: str, make: Callable[[float], Any], interval: float | None = None,
                 optional: bool = False):
        self.key, self.title, self.make = key, _titles().get(key, key), make
        self.interval, self.optional = interval, optional

    def fetch(self) -> Any:
        return self.make(time.time())

    def render(self, data: Any) -> RenderableType:
        return Pretty(data, max_length=8)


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


def _panels(s: dict[str, Any]) -> list[Panel]:
    seed = sum(map(ord, s["endpoint"])) % 7
    nodes, cpu_each, mem_each = s["nodes"], s["cpu_each"], s["mem_each"] * GiB
    load = s["load"]

    def node_list(now: float) -> list[NodeInfo]:
        out = []
        for i in range(nodes):
            def cpu(t, i=i): return cpu_each * _wobble(load, 0.3, t, seed=seed + i)
            def mem(t, i=i): return mem_each * _wobble(load + 0.15, 0.05, t, seed=seed + i)
            out.append(NodeInfo(f"{s['node_prefix']}-{i:02d}", ready=i not in s.get("down", ()),
                                cpu_allocatable=cpu_each, mem_allocatable=mem_each,
                                cpu_hist=_series(now, cpu), mem_hist=_series(now, mem),
                                created=_iso(now - 86400 * 5)))
        return out

    def resources(now: float) -> ClusterResources:
        full_cpu, full_mem = nodes * cpu_each, nodes * mem_each
        cpu = ResourceHistory(_series(now, lambda t: full_cpu * _wobble(load, 0.3, t, seed=seed)),
                              [], full_cpu, [(_iso(now), full_cpu * 0.6)])
        mem = ResourceHistory(_series(now, lambda t: full_mem * _wobble(load + 0.15, 0.05, t)),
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
                                     sc["to"] - 2, "cpu above target")] if sc else []}

    def events(now: float) -> list[EventInfo]:
        return [EventInfo(_iso(now - 60 * (i + 1)), f"Pod/langsmith-ingest-queue-{i}",
                          "BackOff", "Back-off restarting failed container", 4)
                for i in range(s.get("crashing", 0) * 2)]

    def datastores(now: float) -> dict[str, Any]:
        rows = [{"name": "postgres", "state": "ok", "where": "external"},
                {"name": "redis", "state": "1/1 ready", "where": "in-cluster"}]
        if s.get("store_down"):
            rows[1]["state"] = "0/1 ready"
        return {"rows": rows}

    def health(now: float) -> dict[str, Any]:
        return {"ok": True, "ms": _wobble(s["ms"], 0.4, now, 60), "info": {"version": s["version"]}}

    panels: list[Panel] = [
        _Panel("nodes", node_list), _Panel("cluster_resources", resources, 30.0),
        _Panel("k8s_pods", pods), _Panel("k8s_workloads", workloads),
        _Panel("k8s_scaling", scaling), _Panel("k8s_events", events),
        _Panel("datastores", datastores, 30.0), _Panel("ls_health", health),
        _Panel("core", lambda now: _core(s, now), 30.0, optional=True),
    ]
    key = s.get("key")
    if key is None:
        def missing(now: float) -> Any:
            raise NotConfigured("optional: no API key in this made-up connection")
        for k in ("ls_rate", "ls_activity", "ls_errors", "ls_limits"):
            panels.append(_Panel(k, missing))
        panels.append(_Panel("ls_instance", missing, 60.0, optional=True))
        return panels
    panels += _workspace(s)
    if key == "admin":
        panels.append(_Panel("ls_instance", lambda now: _instance(s, now), 60.0, optional=True))
    return panels


def _core(s: dict[str, Any], now: float) -> Any:
    """Made-up alert rules in the shape the chart's PrometheusRule gives the Core tab:
    the staging scenario's growing backlog fires, the rest of the install is quiet."""
    from .core import CoreData, Group, Row

    growing, crashing = s.get("queue_growing"), s.get("crashing", 0)

    def ok(name: str) -> Row:
        return Row(name, "ok")

    write = [
        Row("ingest backlog age", "crit", "31m", "the oldest ingest task waits past 30m: ingest "
            "workers are down or behind; check ingest-queue pods and their autoscaler",
            "critical", [60 * i for i in range(1, 32, 2)]) if growing else ok("ingest backlog age"),
        Row("ingest retries", "warn", "412", "ingest tasks are retrying: read the ingest-queue "
            "logs for the error they retry on", "warning",
            [20.0 * i for i in range(1, 22)]) if growing else ok("ingest retries"),
        ok("runs lost"), ok("redis evictions"), ok("smithdb write failures"),
        ok("smithdb write latency"),
    ]
    platform = [
        Row("pods restarting", "warn", f"{crashing * 12}", "containers restart in a loop: "
            "read the last logs of the restarting pods", "warning") if crashing
        else ok("pods restarting"),
        ok("pods out of memory"), ok("no pod available"), ok("autoscaler at max"),
    ]
    groups = [
        Group("langsmith-write-path", write),
        Group("langsmith-smithdb-drain", [ok("segments not draining"), ok("compaction backlog"),
                                          ok("compaction stopped")]),
        Group("langsmith-read-path", [ok("query failures"), ok("query latency p95"),
                                      ok("reads refused")]),
        Group("langsmith-stores", [ok("redis memory"), ok("metastore connections"),
                                   ok("fullest volume")]),
        Group("langsmith-platform", platform),
    ]
    return CoreData("prometheus", "made-up rules in the shape of the chart's langsmith-observability "
                    "PrometheusRule", groups)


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

    return [_Panel("ls_rate", rate), _Panel("ls_activity", activity, 60.0),
            _Panel("ls_errors", errors), _Panel("ls_limits", limits)]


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
    f"{PREFIX}prod-us": dict(  # busy, healthy, an admin key: both LangSmith parts
        cloud="gcp", context="gke_acme_us-central1_prod-us", endpoint="203.0.113.10", node_prefix="gke-prod-us", nodes=6, cpu_each=16,
        mem_each=64, load=0.45, pods=42, chart="langsmith-0.18.28", version="0.18.2026121400",
        ms=140, key="admin", runs_per_min=320, error_rate=0.012, p50=1.4, p99=11, projects=6),
    f"{PREFIX}prod-eu": dict(  # a Helm upgrade halfway through, a workspace key
        cloud="gcp", context="gke_acme_europe-west1_prod-eu", endpoint="203.0.113.20", node_prefix="gke-prod-eu", nodes=4, cpu_each=16,
        mem_each=64, load=0.35, pods=30, chart="langsmith-0.18.28", version="0.18.2026121400",
        ms=180, key="workspace", runs_per_min=140, error_rate=0.02, p50=1.2, p99=9,
        projects=4, rollout={"chart": "langsmith-0.18.30", "ago": 240, "done": 2}),
    f"{PREFIX}staging": dict(  # crashing ingest queue and a growing backlog, an admin key
        cloud="openshift", context="staging", endpoint="api.staging.example.internal:6443",
        node_prefix="ocp-staging", nodes=3, cpu_each=8, mem_each=32, load=0.25, pods=18,
        crashing=2, chart="langsmith-0.18.30", version="0.18.2026121900", ms=260, key="admin",
        runs_per_min=25, error_rate=0.07, p50=2.1, p99=34, projects=3, queue_growing=True,
        error="ConnectionError: ingest queue unavailable"),
    f"{PREFIX}eu-limits": dict(  # ingest rejected at its usage limit, recently scaled up
        cloud="gcp", context="gke_acme_europe-west4_eu-limits", endpoint="203.0.113.30", node_prefix="gke-eu-limits", nodes=3, cpu_each=8,
        mem_each=32, load=0.7, pods=20, chart="langsmith-0.18.28", version="0.18.2026121400",
        ms=210, key="workspace", runs_per_min=60, error_rate=0.0, p50=0.9, p99=4, projects=2,
        rejected=True, store_down=True,
        scaled={"ago": 300, "target": "langsmith-ingest-queue", "to": 6}),
    f"{PREFIX}dev": dict(  # a bare-metal k3s lab, no API key: the cluster side only
        cloud="kubernetes", context="k3s-lab", endpoint="203.0.113.40", node_prefix="lab-dev", nodes=2, cpu_each=4,
        mem_each=16, load=0.15, pods=14, chart="langsmith-0.18.30", version="0.18.2026121900",
        ms=90, key=None, down=(1,)),
    f"{PREFIX}edge": dict(  # can't be reached
        cloud="openshift", context="edge", endpoint="api.edge.example.internal:6443", unreachable=True),
}
