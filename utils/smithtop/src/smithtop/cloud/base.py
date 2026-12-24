"""The interface every cloud adapter implements.

An adapter knows how to reach one cloud's Kubernetes API from the cluster
endpoint and service account, and how to read that cloud's metrics. What the
install contains is found by `kube.discover`, which is the same everywhere.
Each method raises a `PanelError` subclass (NoAccess, NotAvailable, ...) when
it cannot fetch, and the panel that called it shows that status on its own.

  GCP    GKE API + Kubernetes API   Cloud Monitoring (Cloud SQL, Memorystore, GCS)
  AWS    EKS API + Kubernetes API   metrics-server; CloudWatch (RDS / Aurora, ElastiCache, S3)
  Azure  AKS API + Kubernetes API   Azure Monitor (Postgres, Azure Cache, Blob)       not built
"""

from __future__ import annotations

from abc import ABC, abstractmethod
from dataclasses import dataclass, field
from typing import TYPE_CHECKING, Any

if TYPE_CHECKING:
    from ..kube import BucketRef, DatastoreRef


@dataclass
class PodInfo:
    name: str
    phase: str
    ready: int
    containers: int
    restarts: int
    created: str | None = None
    node: str = ""
    reason: str = ""  # e.g. CrashLoopBackOff, OOMKilled
    namespace: str = ""
    labels: dict[str, str] = field(default_factory=dict)
    # Summed over the pod's containers. A limit is None when any container has none.
    cpu_request: float | None = None   # cores
    cpu_limit: float | None = None
    mem_request: float | None = None   # bytes
    mem_limit: float | None = None
    owner: str = ""   # the ReplicaSet or StatefulSet that made the pod
    # A container's last run ended in an OOM kill, though it may be running again since.
    oom_killed: bool = False


def unhealthy(p: PodInfo) -> bool:
    if p.phase == "Succeeded":
        return False
    return bool(p.reason) or p.phase != "Running" or p.ready < p.containers


STARTING_GRACE = 180.0  # seconds a new pod may take to become ready before it counts as failing
STARTING_REASONS = {"", "ContainerCreating", "PodInitializing"}


def starting(p: PodInfo, now: float) -> bool:
    """A young pod still on its way up: not ready yet, but nothing has gone wrong.

    A crash, an image-pull error or a restart makes it failing however young it is.
    """
    if not unhealthy(p) or p.phase == "Failed" or p.restarts or p.reason not in STARTING_REASONS:
        return False
    created = _parse_time(p.created)
    return bool(created) and now - created.timestamp() < STARTING_GRACE


@dataclass
class NodeInfo:
    name: str
    ready: bool
    cpu_allocatable: float | None = None  # cores
    mem_allocatable: float | None = None  # bytes
    cpu_hist: list[tuple[str, float]] = field(default_factory=list)  # cores used
    mem_hist: list[tuple[str, float]] = field(default_factory=list)  # bytes used
    created: str | None = None  # RFC 3339


@dataclass
class PodHistory:
    """Per pod (namespace, name): CPU cores and memory bytes over time, and network now."""

    cpu: dict[tuple[str, str], list[tuple[str, float]]] = field(default_factory=dict)
    memory: dict[tuple[str, str], list[tuple[str, float]]] = field(default_factory=dict)
    rx: dict[tuple[str, str], float] = field(default_factory=dict)  # bytes/s
    tx: dict[tuple[str, str], float] = field(default_factory=dict)


@dataclass
class LogHistory:
    """Log lines a minute across the install, from the cloud's own counts: all of
    them, and those it logged at error severity or worse. Times are RFC 3339."""

    lines: list[tuple[str, float]] = field(default_factory=list)
    errors: list[tuple[str, float]] = field(default_factory=list)


class LogBatch(list):
    """Log entries, and whether they are all there were (False: cut at a page limit,
    so only the newest were read, or a container's log could not be read). A container
    the API refuses a log for (400, 404) is left out without making it incomplete."""

    complete: bool = True


@dataclass
class LogEntry:
    time: str          # RFC 3339
    namespace: str
    pod: str
    container: str
    severity: str      # DEFAULT, INFO, WARNING, ERROR, ...
    text: str | None = None
    json: dict[str, Any] | None = None
    id: str = ""


@dataclass
class PodUsage:
    cpu_cores: float | None = None
    memory_bytes: float | None = None


@dataclass
class WorkloadInfo:
    kind: str  # Deployment, StatefulSet
    name: str
    desired: int
    ready: int
    updated: int
    available: int
    namespace: str = ""
    generation: int = 0
    observed: int = 0            # the generation the controller has acted on
    release: str = ""            # Helm release, from the labels Helm writes
    chart: str = ""              # e.g. langsmith-0.18.28
    app_version: str = ""
    revision: str = ""           # Deployment: its ReplicaSet revision; StatefulSet: update revision
    current: str = ""            # Deployment: the ReplicaSet of the current revision
    stale_revision: str = ""     # StatefulSet: the revision pods are leaving, while rolling
    started: str | None = None   # when the current revision was created

    @property
    def rolling(self) -> bool:
        """The controller is still moving pods to the current revision."""
        return (self.observed < self.generation or self.updated < self.desired
                or bool(self.stale_revision))


@dataclass
class Autoscaler:
    """A HorizontalPodAutoscaler and where it stands now."""
    name: str
    namespace: str
    target: str            # the workload it scales
    min: int
    max: int
    current: int
    desired: int
    metrics: str = ""      # e.g. "cpu 30%/60% · memory 10%/80%"


@dataclass
class Scaling:
    """One time an autoscaler changed a workload's replica count."""
    time: float            # epoch seconds
    namespace: str
    target: str
    to: int
    before: int | None     # from the Deployment's own event, when it is still kept
    reason: str            # e.g. "cpu above target"
    count: int = 1         # Kubernetes folds repeats into one event

    @property
    def up(self) -> bool:
        return self.before is None or self.to > self.before


@dataclass
class EventInfo:
    time: str | None
    object: str
    reason: str
    message: str
    count: int = 1


@dataclass
class ResourceHistory:
    """One resource (CPU in cores, or memory in bytes) across the whole cluster."""

    usage: list[tuple[str, float]]   # (RFC 3339 time, value), oldest first
    limits: list[tuple[str, float]]  # sum of container limits, same times where known
    allocatable: float | None = None  # what the nodes can give, latest value
    requests: list[tuple[str, float]] = field(default_factory=list)  # sum of container requests

    def percent_of_limits(self) -> list[tuple[str, float]]:
        """Usage as a percentage of limits at each time."""
        by_time = dict(self.limits)
        latest = self.limits[-1][1] if self.limits else None
        out = []
        for t, used in self.usage:
            limit = by_time.get(t, latest)
            if limit:
                out.append((t, used / limit * 100))
        return out


@dataclass
class ClusterResources:
    cpu: ResourceHistory
    memory: ResourceHistory
    minutes: int
    net_rx: list[tuple[str, float]] = field(default_factory=list)  # bytes/s into nodes
    net_tx: list[tuple[str, float]] = field(default_factory=list)


class CloudAdapter(ABC):
    """Read-only access to one cluster and its cloud's metrics."""

    name: str = ""
    # Role or permission each capability needs, keyed by method name.
    needs: dict[str, str] = {}

    @abstractmethod
    def describe(self) -> str:
        """One line naming the cluster once it is resolved, for the header."""

    @abstractmethod
    def kube_get(self, path: str, what: str, params: dict | None = None) -> dict[str, Any]:
        """GET on the cluster's Kubernetes API."""

    @abstractmethod
    def pod_usage(self, namespaces: list[str]) -> dict[tuple[str, str], PodUsage]:
        """CPU and memory per (namespace, pod)."""

    @abstractmethod
    def cluster_resources(self, minutes: int = 60) -> ClusterResources:
        """Cluster-wide CPU and memory use against limits, over the last `minutes`."""

    @abstractmethod
    def pod_history(self, namespaces: list[str], minutes: int = 15) -> PodHistory:
        """Per-pod CPU and memory over the last minutes, and network rates now."""

    @abstractmethod
    def log_history(self, namespaces: list[str], minutes: int = 60) -> LogHistory:
        """Log lines a minute (all, and error or worse) over the last minutes."""

    @abstractmethod
    def node_history(self, minutes: int = 30) -> dict[str, tuple[list, list]]:
        """Per node name: (CPU cores used, memory bytes used) over time, oldest first."""

    @abstractmethod
    def recent_logs(self, namespaces: list[str], since: str, until: str | None = None,
                    pages: int = 3) -> LogBatch:
        """Container log entries newer than an RFC 3339 time (and no newer than
        until), newest first, at most `pages` reads of them; the batch says
        whether that was all of them."""

    @abstractmethod
    def volume_usage(self, namespaces: list[str]) -> dict[tuple[str, str], float]:
        """Fullest volume's used fraction per (namespace, pod)."""

    @abstractmethod
    def managed_datastore(self, ref: DatastoreRef) -> tuple[str, dict[str, str]]:
        """(instance name, formatted metrics) for a managed or external datastore.

        Raises NotAvailable when the datastore cannot be matched to a cloud resource.
        """

    @abstractmethod
    def bucket_metrics(self, buckets: list[BucketRef]) -> dict[str, dict[str, str]]:
        """Formatted metrics per bucket name; buckets of another cloud are skipped."""

    def datastore_candidates(self) -> list[tuple[str, str]]:
        """(kind, host) of the managed Postgres and Redis near the cluster that the
        install might use, for add to offer when the cluster hides its datastores."""
        return []


def _parse_time(value: str | None):
    from ..fmt import parse_time
    return parse_time(value)
