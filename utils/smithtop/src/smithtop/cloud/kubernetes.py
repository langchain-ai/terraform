"""Any Kubernetes cluster, through its kubeconfig context: bare metal (k3s,
RKE2, kubeadm), AKS, and the base every cloud adapter adds its own metrics to.

  Kubernetes reads    the context's API server, signed as kubectl signs it
                      (kubeconfig.KubeAPI)
  CPU and memory      metrics-server (metrics.k8s.io), which reports only the
                      present: charts fill in from the samples taken since
                      smithtop started
  volumes             the kubelet's stats summary, through nodes/proxy (optional)
  what pods are doing pods/log, a few lines from each running container
  log lines a minute  not available: Kubernetes keeps no counts without a log store
  datastores, buckets no cloud API to ask, so not matched

Minimum access: the `view` ClusterRole bound cluster-wide, plus get/list on
nodes and on pods and nodes in metrics.k8s.io (README "Minimum access").
"""

from __future__ import annotations

import threading
import time
from collections import deque
from collections.abc import Callable
from concurrent.futures import ThreadPoolExecutor
from datetime import UTC, datetime
from typing import Any

from .. import fmt
from ..config import Config
from ..errors import NoAccess, NotAvailable
from ..kube import parse_quantity
from . import podlogs
from .base import CloudAdapter, ClusterResources, LogBatch, LogHistory, PodHistory, PodUsage, ResourceHistory
from .kubeconfig import KubeAPI, KubeCredentials, load

# Seconds between metrics-server reads, however many panels ask, and whatever the refresh
# rate: metrics-server itself refreshes about every 15 s, so reading faster repeats numbers.
SAMPLE_EVERY = 10.0
KEEP = 2 * 3600           # seconds of samples kept for the charts

VIEW = ("the view ClusterRole bound cluster-wide, plus get/list on nodes "
        "(README \"Minimum access\")")
METRICS = ("metrics-server in the cluster, and get/list on pods and nodes in "
           "metrics.k8s.io (README \"Minimum access\")")
KUBELET = "nodes/proxy get, for the kubelet's volume stats (optional)"


def _ago(minutes: int, now: float) -> float:
    return now - minutes * 60


def _stamp(t: float) -> str:
    return fmt.rfc3339(datetime.fromtimestamp(t, UTC))


class KubernetesAdapter(CloudAdapter):
    name = "kubernetes"
    needs = {
        "kube": VIEW,
        "pod_usage": METRICS,
        "pod_history": METRICS,
        "cluster_resources": METRICS,
        "node_history": METRICS,
        "volume_usage": KUBELET,
        "recent_logs": "pods/log get (the view ClusterRole has it)",
        "log_history": "a log store; Kubernetes keeps no log-line counts without one",
        "managed_datastore": "a cloud adapter (EKS or GKE)",
        "bucket_metrics": "a cloud adapter (EKS or GKE)",
    }

    def __init__(self, cfg: Config, api: KubeAPI | None = None,
                 clock: Callable[[], float] = time.time):
        self.cfg = cfg
        self._api = api
        self._clock = clock
        self._api_lock = threading.Lock()
        self._sample_lock = threading.Lock()
        # (epoch, {(ns, pod): (cores, bytes)}), (epoch, {node: (cores, bytes)}),
        # (epoch, cpu used, mem used, cpu limits, mem limits, cpu requests, mem requests)
        self._pods: deque = deque()
        self._nodes: deque = deque()
        self._totals: deque = deque()
        self._sampled = 0.0
        self._allocatable: tuple[float | None, float | None] = (None, None)

    # ------------------------------------------------------------- plumbing

    @property
    def api(self) -> KubeAPI:
        with self._api_lock:
            if self._api is None:
                self._api = KubeAPI(load(self.cfg.kubeconfig, self.cfg.context))
            return self._api

    @property
    def creds(self) -> KubeCredentials:
        return self.api.creds

    def describe(self) -> str:
        c = self.creds
        return f"{c.context} · {c.server} · {c.login}"

    def kube_get(self, path: str, what: str, params: dict | None = None) -> dict[str, Any]:
        return self.api.get(path, what, params)

    def _kube_text(self, path: str, what: str, params: dict) -> str:
        try:
            return podlogs.body(self.api.send(path, params), what, self.api.secrets())
        except NoAccess as e:
            raise self.api.refused(e) from None

    # ------------------------------------------------------- metrics-server

    def _sample(self) -> None:
        """Reads metrics-server and the pods' requests and limits, at most once every
        SAMPLE_EVERY seconds, keeping KEEP seconds of samples."""
        with self._sample_lock:
            now = self._clock()
            if self._pods and now - self._sampled < SAMPLE_EVERY:
                return
            pods = self.kube_get("/apis/metrics.k8s.io/v1beta1/pods", "metrics-server pods")
            nodes = self.kube_get("/apis/metrics.k8s.io/v1beta1/nodes", "metrics-server nodes")
            per_pod: dict[tuple[str, str], tuple[float, float]] = {}
            for item in pods.get("items") or []:
                meta = item.get("metadata") or {}
                cpu = mem = 0.0
                for c in item.get("containers") or []:
                    usage = c.get("usage") or {}
                    cpu += parse_quantity(usage.get("cpu")) or 0.0
                    mem += parse_quantity(usage.get("memory")) or 0.0
                per_pod[(meta.get("namespace", ""), meta.get("name", ""))] = (cpu, mem)
            per_node = {}
            for item in nodes.get("items") or []:
                usage = item.get("usage") or {}
                per_node[(item.get("metadata") or {}).get("name", "")] = (
                    parse_quantity(usage.get("cpu")) or 0.0,
                    parse_quantity(usage.get("memory")) or 0.0)
            totals = self._specs()
            self._pods.append((now, per_pod))
            self._nodes.append((now, per_node))
            self._totals.append((now, sum(v[0] for v in per_pod.values()),
                                 sum(v[1] for v in per_pod.values()), *totals))
            self._sampled = now
            for q in (self._pods, self._nodes, self._totals):
                while q and now - q[0][0] > KEEP:
                    q.popleft()

    def _specs(self) -> tuple[float, float, float, float]:
        """Summed CPU and memory limits and requests of the pods still running, and
        what the nodes can give (kept for cluster_resources)."""
        pods = self.kube_get("/api/v1/pods", "Kubernetes pods list (all namespaces)",
                             params={"fieldSelector": "status.phase!=Succeeded,"
                                                      "status.phase!=Failed"})
        sums = {"limits": [0.0, 0.0], "requests": [0.0, 0.0]}
        for item in pods.get("items") or []:
            for c in (item.get("spec") or {}).get("containers") or []:
                res = c.get("resources") or {}
                for kind in sums:
                    got = res.get(kind) or {}
                    sums[kind][0] += parse_quantity(got.get("cpu")) or 0.0
                    sums[kind][1] += parse_quantity(got.get("memory")) or 0.0
        nodes = self.kube_get("/api/v1/nodes", "Kubernetes nodes list")
        cpu = mem = 0.0
        for n in nodes.get("items") or []:
            alloc = (n.get("status") or {}).get("allocatable") or {}
            cpu += parse_quantity(alloc.get("cpu")) or 0.0
            mem += parse_quantity(alloc.get("memory")) or 0.0
        self._allocatable = (cpu or None, mem or None)
        return sums["limits"][0], sums["limits"][1], sums["requests"][0], sums["requests"][1]

    def cluster_resources(self, minutes: int = 60) -> ClusterResources:
        self._sample()
        since = _ago(minutes, self._clock())
        rows = [r for r in self._totals if r[0] >= since]

        def series(i: int) -> list[tuple[str, float]]:
            return [(_stamp(r[0]), r[i]) for r in rows]

        cpu = ResourceHistory(usage=series(1), limits=series(3), requests=series(5),
                              allocatable=self._allocatable[0])
        mem = ResourceHistory(usage=series(2), limits=series(4), requests=series(6),
                              allocatable=self._allocatable[1])
        return ClusterResources(cpu, mem, minutes)

    def pod_usage(self, namespaces: list[str]) -> dict[tuple[str, str], PodUsage]:
        self._sample()
        latest = self._pods[-1][1] if self._pods else {}
        return {k: PodUsage(cpu, mem) for k, (cpu, mem) in latest.items() if k[0] in namespaces}

    def pod_history(self, namespaces: list[str], minutes: int = 15) -> PodHistory:
        self._sample()
        since = _ago(minutes, self._clock())
        out = PodHistory()
        for t, per_pod in self._pods:
            if t < since:
                continue
            stamp = _stamp(t)
            for k, (cpu, mem) in per_pod.items():
                if k[0] in namespaces:
                    out.cpu.setdefault(k, []).append((stamp, cpu))
                    out.memory.setdefault(k, []).append((stamp, mem))
        return out

    def node_history(self, minutes: int = 30) -> dict[str, tuple[list, list]]:
        self._sample()
        since = _ago(minutes, self._clock())
        out: dict[str, tuple[list, list]] = {}
        for t, per_node in self._nodes:
            if t < since:
                continue
            stamp = _stamp(t)
            for name, (cpu, mem) in per_node.items():
                cpus, mems = out.setdefault(name, ([], []))
                cpus.append((stamp, cpu))
                mems.append((stamp, mem))
        return out

    def volume_usage(self, namespaces: list[str]) -> dict[tuple[str, str], float]:
        """The fullest persistent volume of each pod, from each node's kubelet."""
        out: dict[tuple[str, str], float] = {}
        nodes = self.kube_get("/api/v1/nodes", "Kubernetes nodes list")
        names = [(n.get("metadata") or {}).get("name", "") for n in nodes.get("items") or []]

        def stats(name: str) -> dict[str, Any]:
            return self.kube_get(f"/api/v1/nodes/{name}/proxy/stats/summary",
                                 "kubelet stats summary")

        try:
            with ThreadPoolExecutor(max_workers=4) as pool:
                summaries = list(pool.map(stats, names))
        except NoAccess:  # nodes/proxy is optional; the view ClusterRole never had it
            raise NotAvailable(f"kubelet stats summary: needs {self.needs['volume_usage']}"
                               ) from None
        for summary in summaries:
            for pod in summary.get("pods") or []:
                ref = pod.get("podRef") or {}
                key = (ref.get("namespace", ""), ref.get("name", ""))
                if key[0] not in namespaces:
                    continue
                for v in pod.get("volume") or []:
                    if not v.get("pvcRef") or not v.get("capacityBytes"):
                        continue
                    used = (v.get("usedBytes") or 0) / v["capacityBytes"]
                    out[key] = max(out.get(key, 0.0), used)
        return out

    # ------------------------------------------------------------- logs

    def log_history(self, namespaces: list[str], minutes: int = 60) -> LogHistory:
        raise NotAvailable("Kubernetes keeps no log-line counts without a log store; the "
                           "logs chart counts the pod logs read since smithtop started")

    def recent_logs(self, namespaces: list[str], since: str, until: str | None = None,
                    pages: int = 3) -> LogBatch:
        return podlogs.read(self.kube_get, self._kube_text, namespaces, since, until, pages)

    # ------------------------------------------------------------ no cloud

    def managed_datastore(self, ref) -> tuple[str, dict[str, str]]:
        raise NotAvailable("no cloud API to match a datastore to on this cluster")

    def bucket_metrics(self, buckets) -> dict[str, dict[str, str]]:
        return {}
