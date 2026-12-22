"""Cloud adapters behind one interface (see base.CloudAdapter)."""

from __future__ import annotations

from ..config import Config
from .base import CloudAdapter


def make_adapter(cfg: Config) -> CloudAdapter:
    if cfg.cloud == "gcp":
        from .gcp import GcpAdapter
        return GcpAdapter(cfg)
    if cfg.cloud == "openshift":
        from .openshift import OpenShiftAdapter
        return OpenShiftAdapter(cfg)
    if cfg.cloud == "aws":
        from .aws import AwsAdapter
        return AwsAdapter(cfg)
    # Planned: see cloud/azure.py for the APIs and metrics it will use.
    raise NotImplementedError(f"the {cfg.cloud} adapter is not built yet")
