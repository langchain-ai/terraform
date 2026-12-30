"""Cluster metrics from a Prometheus: the standard cAdvisor, node-exporter and
kube-state-metrics series every kube-prometheus-stack and OpenShift monitoring stack carries.

One piece for every adapter that can reach a Prometheus (the generic one through
services/proxy, OpenShift through its Thanos route), so history is there from the first
frame instead of building up from the samples taken since smithtop started.
"""

from __future__ import annotations

import math
from collections.abc import Callable
from datetime import UTC, datetime, timedelta
from typing import Any

from .. import fmt
from .base import ClusterResources, PodHistory, PodUsage, ResourceHistory

NICS = 'device=~"ens.*|eth.*|enp.*|eno.*"'  # the nodes' own interfaces, not pod and bridge ones
CONTAINERS = 'container!="",container!="POD"'

Run = Callable[..., list[dict[str, Any]]]  # PrometheusClient.run: (endpoint, expr, **params)
Series = list[tuple[str, float]]


class PromMetrics:
    def __init__(self, run: Run, now: Callable[[], datetime] = lambda: datetime.now(UTC)):
        self._run, self._now = run, now

    def _range(self, query: str, minutes: int, by: tuple[str, ...] = ()
               ) -> dict[tuple[str, ...], Series]:
        end = self._now()
        out: dict[tuple[str, ...], Series] = {}
        for r in self._run("query_range", query, start=(end - timedelta(minutes=minutes)).timestamp(),
                           end=end.timestamp(), step=60):
            key = tuple((r.get("metric") or {}).get(label, "") for label in by)
            points = []
            for t, v in r.get("values") or []:
                value = float(v)
                if not math.isnan(value):
                    points.append((fmt.rfc3339(datetime.fromtimestamp(float(t), UTC)), value))
            out[key] = points
        return out

    def _total(self, query: str, minutes: int) -> Series:
        return self._range(query, minutes).get((), [])

    def _instant(self, query: str, by: tuple[str, ...]) -> dict[tuple[str, ...], float]:
        out = {}
        for r in self._run("query", query):
            value = float((r.get("value") or [0, "nan"])[1])
            if not math.isnan(value):
                out[tuple((r.get("metric") or {}).get(label, "") for label in by)] = value
        return out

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
        # node-exporter's instance label is an address on a kube-prometheus-stack (a node name on
        # OpenShift): node_uname_info says which node each is, so the rows line up with NODES.
        names = {(m := r.get("metric") or {}).get("instance", ""): m.get("nodename", "")
                 for r in self._run("query", "node_uname_info")}
        cpu = self._range('sum by (instance) (rate(node_cpu_seconds_total'
                          '{mode!~"idle|iowait|steal"}[5m]))', minutes, ("instance",))
        mem = self._range("sum by (instance) (node_memory_MemTotal_bytes - "
                          "node_memory_MemAvailable_bytes)", minutes, ("instance",))
        return {names.get(k[0]) or k[0]: (cpu.get(k, []), mem.get(k, [])) for k in set(cpu) | set(mem)}

    def volume_usage(self, namespaces: list[str]) -> dict[tuple[str, str], float]:
        return self._instant(
            f"max by (namespace, pod) (kube_pod_spec_volumes_persistentvolumeclaims_info"
            f"{{{self._in(namespaces)}}} * on (namespace, persistentvolumeclaim) group_left() "
            f"(kubelet_volume_stats_used_bytes / kubelet_volume_stats_capacity_bytes))",
            ("namespace", "pod"))
