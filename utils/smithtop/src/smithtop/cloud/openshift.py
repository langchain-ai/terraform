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

from collections.abc import Callable
from datetime import UTC, datetime
from typing import Any
from urllib.parse import urlsplit

import requests

from ..config import Config
from ..errors import NoAccess, NotAvailable, PanelError, request_json
from ..prometheus import PrometheusClient
from .base import LogHistory
from .kubeconfig import KubeAPI
from .kubernetes import KubernetesAdapter

READER = "cluster role cluster-reader"
MONITORING = "cluster role cluster-monitoring-view, and a bearer token (not a client certificate)"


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

    prometheus_fallback = False  # metrics-server is not the answer here: the missing token is

    def _prometheus_url(self) -> str:
        if self._prometheus is None:
            route = self.kube_get("/apis/route.openshift.io/v1/namespaces/openshift-monitoring/"
                                  "routes/thanos-querier", "OpenShift thanos-querier route")
            host = str((route.get("spec") or {}).get("host") or "").lower().rstrip(".")
            if not host:
                raise NotAvailable("the thanos-querier route has no host")
            domain = self._apps_domain()
            if not domain or not (host == domain or host.endswith(f".{domain}")):
                # The bearer token goes to this host. A route pointed elsewhere would
                # hand it to whoever answers there.
                raise NotAvailable(f"the thanos-querier route's host {host} is not under the "
                                   f"cluster's apps domain ({domain or 'unknown'}), so the token "
                                   "was not sent")
            if why := _not_served(route, host):
                raise NotAvailable(f"the thanos-querier route {why}, so the token was not sent")
            self._prometheus = f"https://{host}"
        return self._prometheus

    def _apps_domain(self) -> str:
        """The domain the cluster serves routes under: the ingress config's (apps.X), or
        the API server's own (X, from api.X) when that config can't be read."""
        try:
            ingress = self.kube_get("/apis/config.openshift.io/v1/ingresses/cluster",
                                    "OpenShift ingress config")
            domain = str((ingress.get("spec") or {}).get("domain") or "")
        except PanelError:
            domain = ""
        if not domain:
            host = urlsplit(self.api.creds.server).hostname or ""
            domain = host[len("api."):] if host.startswith("api.") else ""
        return domain.lower().rstrip(".")

    def _prom_api(self, endpoint: str, params: dict[str, Any] | None = None) -> Any:
        if self.api.creds.impersonate:
            # The route checks the token alone, so it would read as the identity the context
            # impersonates from, not the one it impersonates.
            raise NotAvailable("the context impersonates another identity, which OpenShift's "
                               "Prometheus route can't honour: use a context that signs in as it")
        token = self.api.token()
        if not token:
            raise NoAccess("Prometheus takes only bearer tokens: use a kubeconfig with a "
                           "service account token (cluster-monitoring-view)")
        # The route is served by the apps ingress, whose CA also signs the install's routes.
        url = f"{self._prometheus_url()}/api/v1/{endpoint}"
        try:
            data = request_json(self._session, "GET", url, what="OpenShift Prometheus",
                                params=params, headers={"Authorization": f"Bearer {token}"},
                                verify=self.cfg.langsmith.verify(), timeout=self._timeout,
                                proxies=self.api._proxies(), secrets=[token]) or {}
        except NoAccess as e:
            raise self.api.refused(e) from None
        return data.get("data")

    def prometheus(self) -> PrometheusClient:
        return PrometheusClient(self._prom_api, "OpenShift thanos-querier")

    def metrics_source(self) -> str:
        return "prometheus (thanos-querier)"

    # ------------------------------------------------------------- logs

    def log_history(self, namespaces: list[str], minutes: int = 60) -> LogHistory:
        raise NotAvailable("OpenShift keeps no log-line counts without a log store; the "
                           "logs chart counts the pod logs read since smithtop started")


def _not_served(route: dict[str, Any], host: str) -> str:
    """Why the router may not send host's traffic to the thanos-querier Service, or "".

    A host under the apps domain can still be claimed first by a route in another namespace:
    the router then serves that route, and marks this one HostAlreadyClaimed. The router
    writes status, and editing it needs routes/status, which the edit role doesn't grant.
    """
    to = (route.get("spec") or {}).get("to") or {}
    if to.get("kind", "Service") != "Service" or to.get("name") != "thanos-querier":
        return "does not point at the thanos-querier Service"
    for ingress in (route.get("status") or {}).get("ingress") or []:
        if str(ingress.get("host") or "").lower().rstrip(".") != host:
            continue
        if any(c.get("type") == "Admitted" and c.get("status") == "True"
               for c in ingress.get("conditions") or []):
            return ""
    return f"is not admitted by the router for {host}"
