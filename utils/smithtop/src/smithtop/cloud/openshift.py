"""OpenShift and OKD: the generic Kubernetes adapter (kubeconfig context, pod
logs), with metrics from the cluster's own Prometheus.

  metrics             the Thanos querier route in openshift-monitoring, with
                      the kubeconfig's bearer token (cluster-monitoring-view)
  log lines a minute  not available: OpenShift keeps no counts without a log store
  managed datastores, buckets   no cloud API to ask, so not matched

Chosen when the API server serves route.openshift.io. Minimum access, as a
service account: the cluster-reader and cluster-monitoring-view cluster roles.
Client-certificate users (the installer's kubeconfig) can read the cluster but
not Prometheus, which only takes bearer tokens.
"""

from __future__ import annotations

import math
from collections.abc import Callable
from datetime import UTC, datetime, timedelta
from typing import Any

import requests

from .. import fmt
from ..config import Config
from ..errors import NoAccess, NotAvailable, request_json
from .base import ClusterResources, LogHistory, PodHistory, PodUsage, ResourceHistory
from .kubeconfig import KubeAPI
from .kubernetes import KubernetesAdapter

READER = "cluster role cluster-reader"
MONITORING = "cluster role cluster-monitoring-view, and a bearer token (not a client certificate)"
NICS = 'device=~"ens.*|eth.*|enp.*|eno.*"'  # the nodes' own interfaces, not pod and bridge ones
CONTAINERS = 'container!="",container!="POD"'


class OpenShiftAdapter(KubernetesAdapter):
    name = "openshift"
    needs = {
        **KubernetesAdapter.needs,
        "kube": READER,
        "pod_usage": MONITORING,
        "pod_history": MONITORING,
        "cluster_resources": MONITORING,
        "node_history": MONITORING,
        "volume_usage": MONITORING,
        "recent_logs": f"{READER} (pods/log)",
        "log_history": "a log store; OpenShift keeps no log-line counts without one",
    }

    def __init__(self, cfg: Config, api: KubeAPI | None = None, session: Any = None,
                 now: Callable[[], datetime] = lambda: datetime.now(UTC),
                 timeout: float = 15.0):
        super().__init__(cfg, api)
        self._session = session or requests.Session()
        self._now, self._timeout = now, timeout
        self._prometheus: str | None = None

    # ------------------------------------------------------------- Prometheus

    def _prometheus_url(self) -> str:
        if self._prometheus is None:
            route = self.kube_get("/apis/route.openshift.io/v1/namespaces/openshift-monitoring/"
                                  "routes/thanos-querier", "OpenShift thanos-querier route")
            host = (route.get("spec") or {}).get("host")
            if not host:
                raise NotAvailable("the thanos-querier route has no host")
            self._prometheus = f"https://{host}"
        return self._prometheus

    def _prom(self, endpoint: str, query: str, **params: Any) -> list[dict[str, Any]]:
        token = self.api.token()
        if not token:
            raise NoAccess("Prometheus takes only bearer tokens: use a kubeconfig with a "
                           "service account token (cluster-monitoring-view)")
        # The route is served by the apps ingress, whose CA also signs the install's routes.
        url = f"{self._prometheus_url()}/api/v1/{endpoint}"
        try:
            data = request_json(self._session, "GET", url, what="OpenShift Prometheus",
                                params={"query": query, **params},
                                headers={"Authorization": f"Bearer {token}"},
                                verify=self.cfg.langsmith.verify(), timeout=self._timeout,
                                secrets=[token]) or {}
        except NoAccess as e:
            raise self.api.refused(e) from None
        return (data.get("data") or {}).get("result") or []

    def _range(self, query: str, minutes: int, by: tuple[str, ...] = ()
               ) -> dict[tuple[str, ...], list[tuple[str, float]]]:
        end = self._now()
        out: dict[tuple[str, ...], list[tuple[str, float]]] = {}
        for r in self._prom("query_range", query, start=(end - timedelta(minutes=minutes))
                            .timestamp(), end=end.timestamp(), step=60):
            key = tuple((r.get("metric") or {}).get(label, "") for label in by)
            points = []
            for t, v in r.get("values") or []:
                value = float(v)
                if not math.isnan(value):
                    points.append((fmt.rfc3339(datetime.fromtimestamp(float(t), UTC)),
                                   value))
            out[key] = points
        return out

    def _total(self, query: str, minutes: int) -> list[tuple[str, float]]:
        return self._range(query, minutes).get((), [])

    def _instant(self, query: str, by: tuple[str, ...]) -> dict[tuple[str, ...], float]:
        out = {}
        for r in self._prom("query", query):
            value = float((r.get("value") or [0, "nan"])[1])
            if not math.isnan(value):
                out[tuple((r.get("metric") or {}).get(label, "") for label in by)] = value
        return out

    # ------------------------------------------------------------- metrics

    def cluster_resources(self, minutes: int = 60) -> ClusterResources:
        def pods(resource: str, kind: str) -> str:  # summed over pods still running
            return (f'sum(kube_pod_container_resource_{kind}{{resource="{resource}"}} and on '
                    f'(namespace, pod) (kube_pod_status_phase{{phase=~"Pending|Running"}} == 1))')

        def allocatable(resource: str) -> float | None:
            v = self._instant(f'sum(kube_node_status_allocatable{{resource="{resource}"}})', ())
            return v.get(())

        cpu = ResourceHistory(
            usage=self._total(f"sum(rate(container_cpu_usage_seconds_total{{{CONTAINERS}}}[5m]))",
                              minutes),
            limits=self._total(pods("cpu", "limits"), minutes),
            requests=self._total(pods("cpu", "requests"), minutes),
            allocatable=allocatable("cpu"))
        mem = ResourceHistory(
            usage=self._total(f"sum(container_memory_working_set_bytes{{{CONTAINERS}}})", minutes),
            limits=self._total(pods("memory", "limits"), minutes),
            requests=self._total(pods("memory", "requests"), minutes),
            allocatable=allocatable("memory"))
        rx = self._total(f"sum(rate(node_network_receive_bytes_total{{{NICS}}}[5m]))", minutes)
        tx = self._total(f"sum(rate(node_network_transmit_bytes_total{{{NICS}}}[5m]))", minutes)
        return ClusterResources(cpu, mem, minutes, rx, tx)

    @staticmethod
    def _in(namespaces: list[str]) -> str:
        return f'namespace=~"{"|".join(namespaces)}"'

    def _pod_cpu(self, namespaces: list[str]) -> str:
        return (f"sum by (namespace, pod) (rate(container_cpu_usage_seconds_total"
                f"{{{self._in(namespaces)},{CONTAINERS}}}[5m]))")

    def _pod_mem(self, namespaces: list[str]) -> str:
        return (f"sum by (namespace, pod) (container_memory_working_set_bytes"
                f"{{{self._in(namespaces)},{CONTAINERS}}})")

    def pod_usage(self, namespaces: list[str]) -> dict[tuple[str, str], PodUsage]:
        by = ("namespace", "pod")
        cpu = self._instant(self._pod_cpu(namespaces), by)
        mem = self._instant(self._pod_mem(namespaces), by)
        return {k: PodUsage(cpu.get(k), mem.get(k)) for k in set(cpu) | set(mem)}

    def pod_history(self, namespaces: list[str], minutes: int = 15) -> PodHistory:
        by = ("namespace", "pod")
        net = "sum by (namespace, pod) (rate(container_network_{}_bytes_total{{{}}}[5m]))"
        return PodHistory(
            cpu=self._range(self._pod_cpu(namespaces), minutes, by),
            memory=self._range(self._pod_mem(namespaces), minutes, by),
            rx=self._instant(net.format("receive", self._in(namespaces)), by),
            tx=self._instant(net.format("transmit", self._in(namespaces)), by))

    def node_history(self, minutes: int = 30) -> dict[str, tuple[list, list]]:
        # node-exporter's instance label is the node's name on OpenShift.
        cpu = self._range('sum by (instance) (rate(node_cpu_seconds_total'
                          '{mode!~"idle|iowait|steal"}[5m]))', minutes, ("instance",))
        mem = self._range("sum by (instance) (node_memory_MemTotal_bytes - "
                          "node_memory_MemAvailable_bytes)", minutes, ("instance",))
        return {k[0]: (cpu.get(k, []), mem.get(k, [])) for k in set(cpu) | set(mem)}

    def volume_usage(self, namespaces: list[str]) -> dict[tuple[str, str], float]:
        return self._instant(
            f"max by (namespace, pod) (kube_pod_spec_volumes_persistentvolumeclaims_info"
            f"{{{self._in(namespaces)}}} * on (namespace, persistentvolumeclaim) group_left() "
            f"(kubelet_volume_stats_used_bytes / kubelet_volume_stats_capacity_bytes))",
            ("namespace", "pod"))

    # ------------------------------------------------------------- logs

    def log_history(self, namespaces: list[str], minutes: int = 60) -> LogHistory:
        raise NotAvailable("OpenShift keeps no log-line counts without a log store; the "
                           "logs chart counts the pod logs read since smithtop started")


