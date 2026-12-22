"""Find the cluster's own Prometheus and read it through the Kubernetes API.

Nothing here is configured: the Service is found from the labels the Prometheus
Operator and kube-prometheus-stack set, and read through the API server's
services/proxy, so it needs no route to the pod network and no second
credential. A cluster may have no Prometheus, or a login without that proxy
permission; both are ordinary answers, not faults.
"""

from __future__ import annotations

import time
from dataclasses import dataclass
from typing import Any

from .errors import NoAccess, NotAvailable, PanelError, PanelFailed
from .kube import KubeGet

# One call per selector: label selectors AND together and the Services differ in which they carry.
SELECTORS = ("app.kubernetes.io/name=prometheus", "operated-prometheus=true",
             "app=kube-prometheus-stack-prometheus")
PORT_NAMES = ("web", "http-web")
PORT_NUMBER = 9090


@dataclass(frozen=True)
class Prometheus:
    namespace: str
    service: str
    port: int


def _web_port(svc: dict[str, Any]) -> int | None:
    for p in (svc.get("spec") or {}).get("ports") or []:
        if p.get("name") in PORT_NAMES or p.get("port") == PORT_NUMBER:
            return int(p["port"])
    return None


def _langsmith_rule_namespaces(get: KubeGet) -> set[str]:
    """Namespaces holding a PrometheusRule the LangSmith chart installed. Empty when the
    Operator's CRDs are absent or unreadable: that only loses a tie-break."""
    try:
        items = get("/apis/monitoring.coreos.com/v1/prometheusrules",
                    "Kubernetes prometheusrules list").get("items") or []
    except PanelError:
        return set()
    return {(i.get("metadata") or {}).get("namespace", "") for i in items
            if any(str(g.get("name", "")).startswith("langsmith-")
                   for g in (i.get("spec") or {}).get("groups") or [])}


def find(get: KubeGet) -> Prometheus | None:
    """The Prometheus Service to read, or None. Raises NoAccess when Services cannot be listed."""
    found: dict[tuple[str, str], tuple[int, bool]] = {}
    for selector in SELECTORS:
        items = get("/api/v1/services", "Kubernetes services list",
                    params={"labelSelector": selector}).get("items") or []
        for s in items:
            meta = s.get("metadata") or {}
            port = _web_port(s)
            if port is None:
                continue
            headless = (s.get("spec") or {}).get("clusterIP") == "None"
            found.setdefault((meta.get("namespace", ""), meta.get("name", "")), (port, headless))
    if not found:
        return None
    # The headless prometheus-operated Service is the fallback: the stack's own is stabler.
    ranked = sorted(found, key=lambda k: (found[k][1], k))
    if len(ranked) > 1:
        ours = _langsmith_rule_namespaces(get)
        ranked.sort(key=lambda k: k[0] not in ours)  # stable: keeps the order above within a tie
    ns, name = ranked[0]
    return Prometheus(ns, name, found[(ns, name)][0])


class PrometheusClient:
    """Instant and range queries, and the rules, of one Prometheus."""

    def __init__(self, get: KubeGet, prom: Prometheus):
        self._get, self.prom = get, prom

    @property
    def where(self) -> str:
        return f"{self.prom.namespace}/{self.prom.service}"

    def _api(self, path: str, params: dict[str, Any] | None = None) -> Any:
        url = (f"/api/v1/namespaces/{self.prom.namespace}/services/"
               f"{self.prom.service}:{self.prom.port}/proxy/api/v1/{path}")
        what = f"Prometheus {path}"
        try:
            body = self._get(url, what, params=params)
        except NoAccess:
            raise NoAccess(f"no access: get services/proxy on {self.where}") from None
        except NotAvailable as e:
            raise NotAvailable(f"Prometheus {self.where} not reachable: {e}") from None
        except PanelFailed as e:
            if "HTTP 503" in str(e):  # the proxy has no ready pod behind the Service
                raise NotAvailable(f"Prometheus {self.where} has no ready pod") from None
            raise
        if body.get("status") != "success":
            raise PanelFailed(f"{what}: {body.get('error') or 'not a success'}")
        return body.get("data")

    def query(self, expr: str) -> list[dict[str, Any]]:
        return (self._api("query", {"query": expr}) or {}).get("result") or []

    def query_range(self, expr: str, minutes: int, step: int = 60,
                    now: float | None = None) -> list[dict[str, Any]]:
        end = time.time() if now is None else now
        return (self._api("query_range", {"query": expr, "start": end - minutes * 60,
                                          "end": end, "step": step}) or {}).get("result") or []

    def rules(self) -> list[dict[str, Any]]:
        """The alerting rule groups, as Prometheus returns them, each rule with its active alerts."""
        return (self._api("rules", {"type": "alert"}) or {}).get("groups") or []
