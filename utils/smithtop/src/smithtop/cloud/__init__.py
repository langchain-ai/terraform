"""Adapters behind one interface (see base.CloudAdapter): the generic Kubernetes
adapter for any cluster, and the clouds that add their own metrics to it."""

from __future__ import annotations

from pathlib import Path

from ..config import CLOUDS, Config
from ..errors import PanelError
from .base import CloudAdapter
from .kubeconfig import KubeAPI, KubeCredentials, load

__all__ = ["CLOUDS", "detect", "known_cloud", "make_adapter"]


def known_cloud(c: KubeCredentials) -> str:
    """The cloud a context is on, from what its kubeconfig says, without the network:
    the API server's host, or the login gcloud writes. "" when it doesn't say."""
    from .gcp import GKE_CONTEXT

    host = c.host_port[0]
    if host.endswith(".eks.amazonaws.com"):
        return "aws"
    if host.endswith(".gke.goog") or GKE_CONTEXT.match(c.context) \
            or Path(str(c.exec.get("command", ""))).name == "gke-gcloud-auth-plugin":
        return "gcp"
    return ""


def detect(api: KubeAPI) -> str:
    """Which adapter fits, from facts about the cluster, never its name: what the
    kubeconfig says, else whether the API server serves OpenShift's routes."""
    if cloud := known_cloud(api.creds):
        return cloud
    try:
        groups = api.get("/apis", "Kubernetes API groups").get("groups") or []
    except PanelError:
        return "kubernetes"  # the panels say why the cluster can't be read
    if any(g.get("name") == "route.openshift.io" for g in groups):
        return "openshift"
    return "kubernetes"


def make_adapter(cfg: Config, api: KubeAPI | None = None) -> CloudAdapter:
    """The adapter for the kubeconfig context in cfg; CLOUD, when set, overrides detection."""
    api = api or KubeAPI(load(cfg.kubeconfig, cfg.context))
    cloud = cfg.cloud or detect(api)
    cfg.cloud = cloud
    if cloud == "aws":
        from .aws import AwsAdapter
        return AwsAdapter(cfg, api)
    if cloud == "gcp":
        from .gcp import GcpAdapter
        return GcpAdapter(cfg, api)
    if cloud == "openshift":
        from .openshift import OpenShiftAdapter
        return OpenShiftAdapter(cfg, api)
    from .kubernetes import KubernetesAdapter
    return KubernetesAdapter(cfg, api)
