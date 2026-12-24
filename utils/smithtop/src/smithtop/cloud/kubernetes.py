"""Any Kubernetes cluster, through its kubeconfig context: bare metal (k3s,
RKE2, kubeadm), AKS, and the base every cloud adapter adds its own metrics to.

  Kubernetes reads    the context's API server, signed as kubectl signs it
                      (kubeconfig.KubeAPI)
  CPU, memory, network, volumes
                      the cluster's Prometheus when there is one smithtop can read
                      (services/proxy), with an hour of history from the first frame;
                      else metrics-server (metrics.k8s.io), which reports only the
                      present: charts fill in from the samples taken since smithtop
                      started; volumes then come from the kubelet's stats summary
                      only when turned on (smithtop config > Settings), since the
                      nodes/proxy it needs also allows exec in any pod
  what pods are doing pods/log, a few lines from each running container
  log lines a minute  not available: Kubernetes keeps no counts without a log store
  datastores, buckets no cloud API to ask, so not matched

Minimum access: the `view` ClusterRole bound cluster-wide, plus get/list on
nodes and on pods and nodes in metrics.k8s.io (or services/proxy on the
Prometheus Service) (README "Minimum access").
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
from ..errors import NoAccess, NotAvailable, PanelError
from ..kube import parse_quantity
from ..prometheus import PrometheusClient, find, proxied
from . import podlogs
from .base import CloudAdapter, ClusterResources, LogBatch, LogHistory, PodHistory, PodUsage, ResourceHistory
from .kubeconfig import KubeAPI, KubeCredentials, load
from .promsource import PromMetrics

# Seconds between metrics-server reads, however many panels ask, and whatever the refresh
# rate: metrics-server itself refreshes about every 15 s, so reading faster repeats numbers.
SAMPLE_EVERY = 10.0
KEEP = 2 * 3600           # seconds of samples kept for the charts
LOOKUP_TTL = 300.0        # seconds a Prometheus lookup (found or not) is kept

VIEW = ("the view ClusterRole bound cluster-wide, plus get/list on nodes "
        "(README \"Minimum access\")")
METRICS = ("services/proxy get on the cluster's Prometheus Service, or else metrics-server in the "
           "cluster and get/list on pods and nodes in metrics.k8s.io (README \"Minimum access\")")
KUBELET = ("the cluster's Prometheus (services/proxy get on its Service); else the kubelet's "
           "stats, off until turned on in smithtop config > Settings, which need nodes/proxy get: "
           "not read-only, it also allows exec in any pod")


def _ago(minutes: int, now: float) -> float:
    return now - minutes * 60


def _stamp(t: float) -> str:
    return fmt.rfc3339(datetime.fromtimestamp(t, UTC))



def _has_data(got: Any) -> bool:
    """Whether Prometheus answered with any series: the cluster charts hold their series in
    cpu and memory, the per-pod and per-node readings are plain mappings."""
    if got is None:
        return False
    if hasattr(getattr(got, "cpu", None), "usage"):
        return bool(got.cpu.usage or got.memory.usage)
    return bool(got)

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
        self._now: Callable[[], datetime] = lambda: datetime.fromtimestamp(self._clock(), UTC)
        self._api_lock = threading.Lock()
        self._sample_lock = threading.Lock()
        # (epoch, {(ns, pod): (cores, bytes)}), (epoch, {node: (cores, bytes)}),
        # (epoch, cpu used, mem used, cpu limits, mem limits, cpu requests, mem requests)
        self._pods: deque = deque()
        self._nodes: deque = deque()
        self._totals: deque = deque()
        self._sampled = 0.0
        self._allocatable: tuple[float | None, float | None] = (None, None)
        self._looked: tuple[float, PrometheusClient | None, PanelError | None] | None = None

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
        return f"{c.context} · {c.server} · {c.login}" + (f" · metrics: {m}" if (m := self.metrics_source()) else "")

    def kube_get(self, path: str, what: str, params: dict | None = None) -> dict[str, Any]:
        return self.api.get(path, what, params)

    def _kube_text(self, path: str, what: str, params: dict) -> str:
        try:
            return podlogs.body(self.api.send(path, params), what, self.api.secrets())
        except NoAccess as e:
            raise self.api.refused(e) from None

    # ------------------------------------------------------------ Prometheus

    # Overridden where the Prometheus is known (OpenShift) and a failure to read it is the answer.
    prometheus_fallback = True

    def prometheus(self) -> PrometheusClient:
        """The cluster's Prometheus through services/proxy, looked up at most every LOOKUP_TTL.
        Raises why there is none: no Service, no access, or not reachable."""
        now = self._clock()
        if self._looked is None or now - self._looked[0] > LOOKUP_TTL:
            try:
                prom = find(self.kube_get)
                self._looked = (now, proxied(self.kube_get, prom) if prom else None,
                                None if prom else NotAvailable("no Prometheus Service found"))
            except PanelError as e:
                self._looked = (now, None, e)
        _, client, why = self._looked
        if client is None:
            raise why or NotAvailable("no Prometheus")
        return client

    def metrics_source(self) -> str:
        """What the metrics came from, once known: it is the header's and the check's answer
        to "why are my charts empty at the start"."""
        if self._looked is None:
            return ""
        return f"prometheus {self._looked[1].where}" if self._looked[1] else "metrics-server, since start"

    def _prom_metrics(self) -> PromMetrics | None:
        try:
            run = self.prometheus().run
        except PanelError:
            if not self.prometheus_fallback:
                raise
            return None
        return PromMetrics(run, self._now)

    def _metric(self, name: str, *args: Any) -> Any:
        """A metric from Prometheus, else from metrics-server: when Prometheus can't be read, or
        answers with nothing (one that scrapes only applications has no container series)."""
        got = None
        if (metrics := self._prom_metrics()) is not None:
            try:
                got = getattr(metrics, name)(*args)
            except PanelError as e:
                if not self.prometheus_fallback:
                    raise
                if isinstance(e, (NoAccess, NotAvailable)):
                    # Prometheus itself is out of reach: don't ask again until the TTL. Any other
                    # failure (one query timing out) falls back for this call only, so the vitals
                    # and alerts that share the client keep it.
                    self._looked = (self._clock(), None, e)
            if _has_data(got):
                return got
        try:
            return getattr(self, f"_server_{name}")(*args)
        except PanelError:
            if got is not None:  # Prometheus's empty answer stands when the fallback can't help
                return got
            raise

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

    def _server_cluster_resources(self, minutes: int = 60) -> ClusterResources:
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

    def _server_pod_usage(self, namespaces: list[str]) -> dict[tuple[str, str], PodUsage]:
        self._sample()
        latest = self._pods[-1][1] if self._pods else {}
        return {k: PodUsage(cpu, mem) for k, (cpu, mem) in latest.items() if k[0] in namespaces}

    def _server_pod_history(self, namespaces: list[str], minutes: int = 15) -> PodHistory:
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

    def _server_node_history(self, minutes: int = 30) -> dict[str, tuple[list, list]]:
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

    def _server_volume_usage(self, namespaces: list[str]) -> dict[tuple[str, str], float]:
        """The fullest persistent volume of each pod, from each node's kubelet, when the
        settings allow it: the nodes/proxy it needs also allows exec, so it is opt-in."""
        if not self.cfg.kubelet_stats:
            raise NotAvailable("volume use needs the cluster's Prometheus; reading it from the "
                               "kubelet is off (smithtop config > Settings)")
        out: dict[tuple[str, str], float] = {}
        nodes = self.kube_get("/api/v1/nodes", "Kubernetes nodes list")
        names = [(n.get("metadata") or {}).get("name", "") for n in nodes.get("items") or []]

        def stats(name: str) -> dict[str, Any] | PanelError:
            try:
                return self.kube_get(f"/api/v1/nodes/{name}/proxy/stats/summary",
                                     "kubelet stats summary")
            except NoAccess:
                raise
            except PanelError as e:  # a NotReady node's kubelet: keep the other nodes' volumes
                return e

        try:
            with ThreadPoolExecutor(max_workers=4) as pool:
                got = list(pool.map(stats, names))
        except NoAccess:  # nodes/proxy is optional; the view ClusterRole never had it
            raise NotAvailable("kubelet stats summary: needs nodes/proxy get, which also "
                               "allows exec in any pod; prefer the cluster's Prometheus"
                               ) from None
        summaries = [g for g in got if not isinstance(g, PanelError)]
        if got and not summaries:
            raise got[0]  # type: ignore[misc]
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

    def cluster_resources(self, minutes: int = 60) -> ClusterResources:
        return self._metric("cluster_resources", minutes)

    def pod_usage(self, namespaces: list[str]) -> dict[tuple[str, str], PodUsage]:
        return self._metric("pod_usage", namespaces)

    def pod_history(self, namespaces: list[str], minutes: int = 15) -> PodHistory:
        return self._metric("pod_history", namespaces, minutes)

    def node_history(self, minutes: int = 30) -> dict[str, tuple[list, list]]:
        return self._metric("node_history", minutes)

    def volume_usage(self, namespaces: list[str]) -> dict[tuple[str, str], float]:
        return self._metric("volume_usage", namespaces)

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
