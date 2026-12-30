"""Kubernetes reads and install discovery. Works the same on every cloud.

Everything here uses only read access that a viewer role grants: pods,
Deployments, StatefulSets, their ReplicaSets and ControllerRevisions,
ConfigMaps, Services, EndpointSlices and events. Secrets are never read, so
anything that lives only in a Secret (database connection strings, for one) is
reported as not visible, with at most a guess from the cluster's Services that
is labeled as one. A connection can name where such a datastore is.
"""

from __future__ import annotations

import re
from collections import Counter
from collections.abc import Callable, Iterable
from dataclasses import dataclass, field
from typing import Any
from urllib.parse import urlsplit

from .cloud.base import Autoscaler, EventInfo, NodeInfo, PodInfo, Scaling, WorkloadInfo
from .errors import NotAvailable, PanelError

# get(path, what, params) -> parsed JSON; raises PanelError.
KubeGet = Callable[..., dict]

BACKEND_IMAGE = re.compile(r"(^|/)langsmith-backend:")
SMITHDB_IMAGE = re.compile(r"(^|/)smithdb:")
DATASTORE_IMAGES = {
    "postgres": re.compile(r"(^|/)(postgres|postgresql|pgvector|cloudnative-pg)[^/]*:", re.I),
    "redis": re.compile(r"(^|/)(redis|valkey|redis-stack)[^/]*:", re.I),
    "clickhouse": re.compile(r"(^|/)clickhouse[^/]*:", re.I),
}
CLOUD_SQL_PROXY_IMAGE = re.compile(r"cloud-?sql-proxy", re.I)
INSTANCE_CONNECTION_NAME = re.compile(r"\b([a-z][a-z0-9-]*(?::[a-z0-9.-]+)?):([a-z0-9-]+):([a-z][a-z0-9-]*)\b")


@dataclass
class DatastoreRef:
    kind: str           # postgres | redis | clickhouse
    purpose: str        # "LangSmith", "SmithDB metastore", or the in-cluster workload name
    where: str          # in-cluster | managed | external | hidden
    namespace: str = ""
    workload: str = ""  # in-cluster workload name
    selector: dict[str, str] = field(default_factory=dict)  # its pods' labels
    host: str = ""      # external host, when the cluster shows it in plain text
    instance: str = ""  # managed instance id, e.g. a Cloud SQL "project:region:instance"
    note: str = ""
    guess: str = ""     # hidden: where it probably is (a namespace/Service), unconfirmed
    # in-cluster: the purpose this store probably serves, from a hidden one merged into it.
    # Still unconfirmed, so `smithtop add` asks about it as it does a hidden one.
    unconfirmed: str = ""


@dataclass
class BucketRef:
    engine: str  # GCS | S3 | AZURE
    name: str
    purpose: str


@dataclass
class Install:
    namespaces: list[str]
    version: str
    version_source: str
    langsmith_url: str = ""
    url_source: str = ""
    datastores: list[DatastoreRef] = field(default_factory=list)
    buckets: list[BucketRef] = field(default_factory=list)
    flags: dict[str, str] = field(default_factory=dict)
    notes: list[str] = field(default_factory=list)


# ------------------------------------------------------------------- reads

def list_pods(get: KubeGet, namespaces: Iterable[str]) -> list[PodInfo]:
    out = []
    for ns in namespaces:
        for item in get(f"/api/v1/namespaces/{ns}/pods", "Kubernetes pods list").get("items") or []:
            out.append(parse_pod(item))
    return out


_SUFFIX = {"Ki": 2**10, "Mi": 2**20, "Gi": 2**30, "Ti": 2**40, "Pi": 2**50, "Ei": 2**60,
           "n": 1e-9, "u": 1e-6, "m": 1e-3, "k": 1e3, "K": 1e3, "M": 1e6, "G": 1e9, "T": 1e12,
           "P": 1e15, "E": 1e18}


def parse_quantity(q: str | int | float | None) -> float | None:
    """A Kubernetes quantity ("250m", "1.5", "512Mi", "1G", "1e3") as a number."""
    if q is None or q == "":
        return None
    if isinstance(q, (int, float)):
        return float(q)
    m = re.fullmatch(r"\s*([+-]?[0-9.]+(?:[eE][+-]?\d+)?)\s*([A-Za-z]{0,2})\s*", str(q))
    if not m or (m.group(2) and m.group(2) not in _SUFFIX):
        return None
    return float(m.group(1)) * _SUFFIX.get(m.group(2), 1)


def _resources(spec: dict[str, Any]) -> dict[str, float | None]:
    containers = spec.get("containers") or []
    out: dict[str, float | None] = {}
    for kind in ("requests", "limits"):
        for res in ("cpu", "memory"):
            values = [parse_quantity(((c.get("resources") or {}).get(kind) or {}).get(res))
                      for c in containers]
            known = [v for v in values if v is not None]
            if kind == "limits" and len(known) < len(values):
                out[f"{res}_{kind}"] = None  # one unlimited container makes the pod unlimited
            else:
                out[f"{res}_{kind}"] = sum(known) if known else None
    return out


def _init_reason(inits: list[dict[str, Any]]) -> str:
    """`Init:<reason>` for the first init container that is waiting on a failure or exited
    non-zero (kubectl's own wording); empty when they are running or done."""
    for cs in inits:
        state = cs.get("state") or {}
        waiting = (state.get("waiting") or {}).get("reason")
        done = state.get("terminated") or {}
        if waiting and waiting != "PodInitializing":
            return f"Init:{waiting}"
        if done and done.get("exitCode"):
            return f"Init:{done.get('reason') or 'Error'}"
    return ""


def parse_pod(item: dict[str, Any]) -> PodInfo:
    meta, spec, st = item.get("metadata", {}), item.get("spec", {}), item.get("status", {})
    statuses = st.get("containerStatuses") or []
    inits = st.get("initContainerStatuses") or []
    reason = _init_reason(inits)  # a stuck init container hides behind PodInitializing
    for cs in () if reason else statuses:
        state = cs.get("state") or {}
        waiting = (state.get("waiting") or {}).get("reason")
        terminated = (state.get("terminated") or {}).get("reason")
        if waiting or (terminated and terminated != "Completed"):
            reason = waiting or terminated
            break
    if meta.get("deletionTimestamp"):
        reason = "Terminating"
    return PodInfo(
        name=meta.get("name", "?"), namespace=meta.get("namespace", ""),
        phase=st.get("phase", "Unknown"),
        ready=sum(1 for cs in statuses if cs.get("ready")),
        containers=len(spec.get("containers") or []) or len(statuses),
        restarts=sum(int(cs.get("restartCount") or 0) for cs in statuses + inits),
        created=meta.get("creationTimestamp"), node=spec.get("nodeName", ""),
        reason=reason or st.get("reason", ""), labels=meta.get("labels") or {},
        oom_killed=any(((cs.get("lastState") or {}).get("terminated") or {}).get("reason")
                       == "OOMKilled" for cs in statuses + inits),
        owner=((meta.get("ownerReferences") or [{}])[0]).get("name", ""),
        cpu_request=(r := _resources(spec))["cpu_requests"], cpu_limit=r["cpu_limits"],
        mem_request=r["memory_requests"], mem_limit=r["memory_limits"])


def list_nodes(get: KubeGet) -> list[NodeInfo]:
    data = get("/api/v1/nodes", "Kubernetes nodes list")
    out = []
    for item in data.get("items") or []:
        st = item.get("status") or {}
        ready = any(c.get("type") == "Ready" and c.get("status") == "True"
                    for c in st.get("conditions") or [])
        alloc = st.get("allocatable") or {}
        meta = item.get("metadata") or {}
        out.append(NodeInfo(name=meta.get("name", "?"), ready=ready,
                            cpu_allocatable=parse_quantity(alloc.get("cpu")),
                            mem_allocatable=parse_quantity(alloc.get("memory")),
                            created=meta.get("creationTimestamp")))
    return out


def _helm(meta: dict[str, Any]) -> tuple[str, str, str]:
    """(release, chart, app version) from the labels and annotations Helm writes."""
    labels, notes = meta.get("labels") or {}, meta.get("annotations") or {}
    release = notes.get("meta.helm.sh/release-name") or (
        labels.get("app.kubernetes.io/instance")
        if labels.get("app.kubernetes.io/managed-by") == "Helm" else "")
    chart = labels.get("helm.sh/chart") or notes.get("helm.sh/chart") or ""
    return release or "", chart, labels.get("app.kubernetes.io/version", "")


def _created_by_name(get: KubeGet, path: str, what: str) -> dict[str, dict[str, Any]]:
    """name -> metadata for a list that helps date a rollout; empty if it can't be read."""
    try:
        data = get(path, what)
    except PanelError:  # dating rollouts is a nicety; the workloads still show
        return {}
    return {(i.get("metadata") or {}).get("name", ""): i.get("metadata") or {}
            for i in data.get("items") or []}


def list_workloads(get: KubeGet, namespaces: Iterable[str]) -> list[WorkloadInfo]:
    out = []
    for ns in namespaces:
        # (Deployment, revision) -> its ReplicaSet's name and metadata
        replica_sets = {
            (((m.get("ownerReferences") or [{}])[0]).get("name"),
             (m.get("annotations") or {}).get("deployment.kubernetes.io/revision")): (n, m)
            for n, m in _created_by_name(get, f"/apis/apps/v1/namespaces/{ns}/replicasets",
                                         "Kubernetes replicasets list").items()}
        revisions = None  # ControllerRevisions, read only when there are StatefulSets
        for kind, path in (("Deployment", "deployments"), ("StatefulSet", "statefulsets")):
            data = get(f"/apis/apps/v1/namespaces/{ns}/{path}", f"Kubernetes {path} list")
            for item in data.get("items") or []:
                meta, spec, st = item.get("metadata", {}), item.get("spec", {}), item.get("status", {})
                name = meta.get("name", "?")
                release, chart, app_version = _helm(meta)
                w = WorkloadInfo(
                    kind=kind, name=name, namespace=ns,
                    desired=int(spec.get("replicas", 1) or 0),
                    ready=int(st.get("readyReplicas") or 0),
                    updated=int(st.get("updatedReplicas") or 0),
                    available=int(st.get("availableReplicas") or 0),
                    generation=int(meta.get("generation") or 0),
                    observed=int(st.get("observedGeneration") or 0),
                    release=release, chart=chart, app_version=app_version)
                if kind == "Deployment":
                    w.revision = (meta.get("annotations") or {}).get(
                        "deployment.kubernetes.io/revision", "")
                    if (name, w.revision) in replica_sets:
                        w.current, rs = replica_sets[(name, w.revision)]
                        w.started = rs.get("creationTimestamp")
                else:
                    w.revision = st.get("updateRevision", "")
                    if st.get("currentRevision") and st.get("currentRevision") != w.revision:
                        w.stale_revision = st["currentRevision"]
                    if revisions is None:
                        revisions = _created_by_name(
                            get, f"/apis/apps/v1/namespaces/{ns}/controllerrevisions",
                            "Kubernetes controllerrevisions list")
                    w.started = (revisions.get(w.revision) or {}).get("creationTimestamp")
                out.append(w)
    return out


def list_warning_events(get: KubeGet, namespaces: Iterable[str], limit: int = 10) -> list[EventInfo]:
    events = []
    for ns in namespaces:
        data = get(f"/api/v1/namespaces/{ns}/events", "Kubernetes events list",
                   params={"fieldSelector": "type=Warning"})
        for e in data.get("items") or []:
            obj = e.get("involvedObject") or {}
            when = (e.get("lastTimestamp") or e.get("eventTime")
                    or (e.get("metadata") or {}).get("creationTimestamp"))
            events.append(EventInfo(time=when,
                                    object=f"{obj.get('kind', '?').lower()}/{obj.get('name', '?')}",
                                    reason=e.get("reason", ""), message=e.get("message", ""),
                                    count=int(e.get("count") or 1)))
    events.sort(key=lambda e: e.time or "", reverse=True)
    return events[:limit]


# ------------------------------------------------------------- autoscaling

_NEW_SIZE = re.compile(r"New size: (\d+)(?:; reason: (.*))?")
_SCALED_RS = re.compile(r"Scaled (?:up|down) replica set (\S+) from (\d+) to (\d+)")
_METRIC_REASON = re.compile(r"(\w+) resource utilization.*?(above|below) target")


def _short_reason(text: str) -> str:
    """'cpu resource utilization (percentage of request) above target' -> 'cpu above target'."""
    m = _METRIC_REASON.search(text or "")
    if m:
        return f"{m.group(1)} {m.group(2)} target"
    return (text or "").strip().rstrip(".").lower()[:60]


def _event_time(e: dict[str, Any]) -> float | None:
    from . import fmt
    t = fmt.parse_time(e.get("lastTimestamp") or e.get("eventTime")
                       or (e.get("metadata") or {}).get("creationTimestamp"))
    return t.timestamp() if t else None


def _metric_text(h: dict[str, Any]) -> str:
    """Current against target utilization for each Resource metric, e.g. 'cpu 30%/60%'."""
    targets = {}
    for m in (h.get("spec") or {}).get("metrics") or []:
        r = m.get("resource") or {}
        if r.get("name"):
            targets[r["name"]] = (r.get("target") or {}).get("averageUtilization")
    parts = []
    for m in (h.get("status") or {}).get("currentMetrics") or []:
        r = m.get("resource") or {}
        now = (r.get("current") or {}).get("averageUtilization")
        if r.get("name") and now is not None:
            goal = targets.get(r["name"])
            parts.append(f"{r['name']} {now}%" + (f"/{goal}%" if goal else ""))
    return " · ".join(parts)


def list_autoscaling(get: KubeGet, namespaces: Iterable[str]) -> tuple[list[Autoscaler],
                                                                          list[Scaling]]:
    """The autoscalers in these namespaces, and each change of size they still have
    an event for (Kubernetes keeps events about an hour), newest first."""
    scalers, scalings = [], []
    for ns in namespaces:
        items = get(f"/apis/autoscaling/v2/namespaces/{ns}/horizontalpodautoscalers",
                    "Kubernetes horizontalpodautoscalers list").get("items") or []
        target_of = {}
        for h in items:
            spec, st = h.get("spec") or {}, h.get("status") or {}
            target = (spec.get("scaleTargetRef") or {}).get("name", "?")
            target_of[h["metadata"]["name"]] = target
            scalers.append(Autoscaler(
                h["metadata"]["name"], ns, target, int(spec.get("minReplicas") or 1),
                int(spec.get("maxReplicas") or 0), int(st.get("currentReplicas") or 0),
                int(st.get("desiredReplicas") or 0), _metric_text(h)))
        if not items:
            continue
        rescales = get(f"/api/v1/namespaces/{ns}/events", "Kubernetes events list",
                       params={"fieldSelector": "reason=SuccessfulRescale"}).get("items") or []
        if not rescales:
            continue
        # The Deployment's own event says the size it scaled from.
        moves = []
        for e in get(f"/api/v1/namespaces/{ns}/events", "Kubernetes events list",
                     params={"fieldSelector": "reason=ScalingReplicaSet"}).get("items") or []:
            m = _SCALED_RS.search(e.get("message") or "")
            t = _event_time(e)
            if m and t:
                moves.append((t, (e.get("involvedObject") or {}).get("name", ""),
                              int(m.group(2)), int(m.group(3))))
        for e in rescales:
            m = _NEW_SIZE.search(e.get("message") or "")
            t = _event_time(e)
            if not m or t is None:
                continue
            target = target_of.get((e.get("involvedObject") or {}).get("name", ""), "?")
            to = int(m.group(1))
            before = next((b for when, name, b, after in moves
                           if name == target and after == to and abs(when - t) <= 15), None)
            scalings.append(Scaling(t, ns, target, to, before, _short_reason(m.group(2) or ""),
                                    int(e.get("count") or 1)))
    scalings.sort(key=lambda s: s.time, reverse=True)
    return scalers, scalings


# --------------------------------------------------------------- discovery

def _image_tag(image: str) -> str:
    image = image.split("@", 1)[0]
    tail = image.rsplit("/", 1)[-1]
    return tail.split(":", 1)[1] if ":" in tail else ""


def _containers(workload: dict[str, Any]) -> list[dict[str, Any]]:
    return ((workload.get("spec") or {}).get("template") or {}).get("spec", {}).get("containers") or []


class _Env:
    """Plain env values of one workload, its ConfigMaps, and which keys come from Secrets."""

    def __init__(self) -> None:
        self.plain: dict[str, str] = {}
        self.secret_ref: dict[str, str] = {}  # env name -> Secret name

    def add(self, get: KubeGet, ns: str, workload: dict[str, Any],
            cm_cache: dict[str, dict[str, str]]) -> None:
        for c in _containers(workload):
            for src in c.get("envFrom") or []:
                name = (src.get("configMapRef") or {}).get("name")
                if name:
                    if name not in cm_cache:
                        cm = get(f"/api/v1/namespaces/{ns}/configmaps/{name}",
                                 "Kubernetes configmap get")
                        cm_cache[name] = cm.get("data") or {}
                    for k, v in cm_cache[name].items():
                        self.plain.setdefault(k, v)
            for e in c.get("env") or []:
                ref = e.get("valueFrom") or {}
                if "value" in e:
                    self.plain[e["name"]] = e["value"]
                elif "secretKeyRef" in ref:
                    self.secret_ref[e["name"]] = ref["secretKeyRef"].get("name", "?")
                elif "configMapKeyRef" in ref:
                    cmr = ref["configMapKeyRef"]
                    name = cmr.get("name", "")
                    if name not in cm_cache:
                        cm = get(f"/api/v1/namespaces/{ns}/configmaps/{name}",
                                 "Kubernetes configmap get")
                        cm_cache[name] = cm.get("data") or {}
                    if cmr.get("key") in cm_cache[name]:
                        self.plain[e["name"]] = cm_cache[name][cmr["key"]]


def _host_of(uri: str) -> str:
    if "://" not in uri:
        return ""
    try:
        return urlsplit(uri).hostname or ""
    except ValueError:
        return ""


def _in_cluster_host(host: str) -> bool:
    """A Kubernetes service name or localhost, rather than an outside address."""
    return ".svc" in host or host == "localhost" or ("." not in host and not host[0].isdigit())


# ------------------------------------------------- datastores named or guessed

DATASTORE_PORTS = {5432: "postgres", 6379: "redis", 26379: "redis"}
DATASTORE_NAMES = {"postgres": re.compile(r"postgres|pgsql|alloydb|(^|-)pg(-|$)", re.I),
                   "redis": re.compile(r"redis|valkey", re.I)}
# Namespaces the platform owns; their databases are never LangSmith's.
SYSTEM_NAMESPACE = re.compile(r"^(kube-|openshift|gke-|gmp-|istio|cert-manager$|default$)")
_IN_CLUSTER = re.compile(r"^([a-z0-9][a-z0-9-]*)/([a-z0-9][a-z0-9.-]*)$")


# The datastores a connection can name: setting -> (kind, purpose, label).
LOCATIONS = {
    "postgres": ("postgres", "LangSmith", "LangSmith's Postgres"),
    "redis": ("redis", "LangSmith", "LangSmith's Redis"),
    "smithdb_postgres": ("postgres", "SmithDB metastore", "SmithDB's metastore Postgres"),
}


def location_key(ref: DatastoreRef) -> str:
    """The connection setting that names this datastore, or ""."""
    return next((k for k, (kind, purpose, _) in LOCATIONS.items()
                 if ref.kind == kind and (ref.unconfirmed or ref.purpose) == purpose), "")


@dataclass
class Candidate:
    kind: str      # postgres | redis
    location: str  # namespace/Service
    why: str       # "port 6379", "name"


def suggest_datastores(get: KubeGet) -> list[Candidate]:
    """Services that look like Postgres or Redis, outside the platform's namespaces.

    Only a guess: any app's database matches, so callers label the result as
    unconfirmed. Headless twins of a Service are left out.
    """
    items = get("/api/v1/services", "Kubernetes services list (all namespaces)").get("items") or []
    names = {(i["metadata"]["namespace"], i["metadata"]["name"]) for i in items}
    out = []
    for i in items:
        ns, name = i["metadata"]["namespace"], i["metadata"]["name"]
        if SYSTEM_NAMESPACE.match(ns):
            continue
        if name.endswith("-headless") and (ns, name.removesuffix("-headless")) in names:
            continue
        ports = [p.get("port") for p in (i.get("spec") or {}).get("ports") or []]
        kind = next((DATASTORE_PORTS[p] for p in ports if p in DATASTORE_PORTS), "")
        why = f"port {next(p for p in ports if p in DATASTORE_PORTS)}" if kind else ""
        if not kind:
            kind = next((k for k, rx in DATASTORE_NAMES.items() if rx.search(name)), "")
            why = "name"
        if kind:
            out.append(Candidate(kind, f"{ns}/{name}", why))
    return sorted(out, key=lambda c: (c.kind, c.location))


def parse_location(value: str) -> tuple[str, str, str]:
    """A saved location as ("in-cluster", namespace, name) or ("external", host, "").

    namespace/name is a workload or Service in the cluster; anything else is a
    host, with any scheme, port or user stripped. A Service DNS name
    (name.namespace.svc...) counts as in the cluster.
    """
    value = value.strip()
    m = _IN_CLUSTER.match(value)
    if m:
        return "in-cluster", m.group(1), m.group(2)
    host = _host_of(value) if "://" in value else value.rsplit("@", 1)[-1]
    if host.startswith("["):  # [ipv6]:port
        host = host[1:].split("]", 1)[0]
    elif host.count(":") == 1:  # host:port; more colons is a bare IPv6 address
        host = host.split(":", 1)[0]
    parts = host.split(".")
    if len(parts) >= 3 and parts[2] == "svc":
        return "in-cluster", parts[1], parts[0]
    return "external", host, ""


def locate(get: KubeGet, kind: str, purpose: str, value: str) -> DatastoreRef:
    """The datastore a connection names, resolved against the cluster."""
    where, a, b = parse_location(value)
    if where == "external":
        return DatastoreRef(kind, purpose, "external", host=a, note="named by the connection")
    ns, name = a, b
    for path in ("statefulsets", "deployments"):
        try:
            w = get(f"/apis/apps/v1/namespaces/{ns}/{path}/{name}", f"Kubernetes {path} get")
        except PanelError:
            continue
        return DatastoreRef(kind, purpose, "in-cluster", namespace=ns, workload=name,
                            selector=((w.get("spec") or {}).get("selector") or {})
                            .get("matchLabels") or {}, note="named by the connection")
    try:
        svc = get(f"/api/v1/namespaces/{ns}/services/{name}", "Kubernetes service get")
    except PanelError as e:
        return DatastoreRef(kind, purpose, "in-cluster", namespace=ns, workload=name,
                            note=f"{value}: {e}")
    spec = svc.get("spec") or {}
    if spec.get("selector"):
        return DatastoreRef(kind, purpose, "in-cluster", namespace=ns, workload=name,
                            selector=spec["selector"], note=f"Service {value}")
    if spec.get("externalName"):
        return DatastoreRef(kind, purpose, "external", host=spec["externalName"],
                            note=f"Service {value}")
    # A Service with no selector forwards to addresses someone listed by hand,
    # usually a database outside the cluster.
    try:
        slices = get(f"/apis/discovery.k8s.io/v1/namespaces/{ns}/endpointslices",
                     "Kubernetes endpointslices list",
                     params={"labelSelector": f"kubernetes.io/service-name={name}"})
    except PanelError:
        slices = {}
    hosts = [addr for sl in slices.get("items") or [] for ep in sl.get("endpoints") or []
             for addr in ep.get("addresses") or []]
    if hosts:
        return DatastoreRef(kind, purpose, "external", host=hosts[0],
                            note=f"Service {value} forwards to {', '.join(hosts)}")
    return DatastoreRef(kind, purpose, "in-cluster", namespace=ns, workload=name,
                        note=f"Service {value} has no selector or addresses")


def _apply_locations(get: KubeGet, inst: Install, located: dict[str, str]) -> None:
    """Puts the datastores a connection names in place of what discovery saw."""
    for key, value in located.items():
        if not value or key not in LOCATIONS:
            continue
        kind, purpose, _ = LOCATIONS[key]
        ref = locate(get, kind, purpose, value)
        inst.datastores = [d for d in inst.datastores if not (
            d.kind == kind and (d.purpose == purpose or d.purpose.startswith(f"{purpose} (")
                                or (d.where == "in-cluster" and ref.where == "in-cluster"
                                    and (d.namespace, d.workload) == (ref.namespace,
                                                                      ref.workload))))]
        inst.notes = [n for n in inst.notes if not n.startswith(f"{purpose} {kind}:")]
        inst.datastores.append(ref)


def _guess_hidden(get: KubeGet, inst: Install) -> None:
    """Guesses where each hidden datastore is, from the cluster's Services.

    A store the install already lists in the cluster is the guess's own row: the hidden
    row merges into it (named "LangSmith (langsmith-postgres)?"), so one database is not
    shown twice. Each Service is guessed for one store only, LangSmith's first, so the
    SmithDB metastore is never guessed to be the Postgres LangSmith already claimed.
    """
    hidden = [d for d in inst.datastores if d.where == "hidden" and not d.guess]
    if not hidden:
        return
    try:
        found = suggest_datastores(get)
    except PanelError:
        return
    listed = {(d.kind, f"{d.namespace}/{d.workload}"): d for d in inst.datastores
              if d.where == "in-cluster" and d.namespace and d.purpose == d.workload}
    taken: set[str] = set()
    for d in sorted(hidden, key=lambda d: d.purpose != "LangSmith"):
        mine = [c.location for c in found if c.kind == d.kind and c.location not in taken]
        if not mine:
            continue
        row = listed.get((d.kind, mine[0])) if len(mine) == 1 else None
        if row is not None:
            row.purpose, row.unconfirmed = f"{d.purpose} ({row.workload})?", d.purpose
            row.note = f"{d.note}: probably this one"
            inst.datastores.remove(d)
        else:
            d.guess = " or ".join(mine[:2]) + (f" (+{len(mine) - 2})" if len(mine) > 2 else "")
        taken.update(mine[:1])


def _backend_url(env: _Env) -> tuple[str, str]:
    """The install's own URL from one backend's settings, and the setting it came from."""
    pub = env.plain.get("LANGSMITH_PUBLIC_API_ENDPOINT", "")
    if pub:
        return re.sub(r"/api/?$", "", pub.rstrip("/")), "LANGSMITH_PUBLIC_API_ENDPOINT"
    url = env.plain.get("LANGSMITH_URL", "").rstrip("/")
    if url:
        return (url if "://" in url else f"https://{url}"), "LANGSMITH_URL"
    return "", ""


def discover(get: KubeGet, version_override: str = "",
             located: dict[str, str] | None = None, url_override: str = "") -> Install:
    """Finds the LangSmith install and what it uses, from the cluster alone.

    located names where the connection says datastores are, by LOCATIONS key
    ({"postgres": "ns/name" or host}); those replace what discovery saw.
    Datastores still hidden behind a Secret get a guess from the cluster's
    Services.

    The API key goes to the URL found here, so it is used only when every
    LangSmith backend in the cluster names the same one: a backend Deployment in
    any other namespace could otherwise send it to a host of its own.
    url_override (the connection's LANGSMITH_URL) replaces what discovery saw.
    """
    pods = get("/api/v1/pods", "Kubernetes pods list (all namespaces)").get("items") or []
    tags: Counter[str] = Counter()
    namespaces: set[str] = set()
    for p in pods:
        for c in (p.get("spec") or {}).get("containers") or []:
            if BACKEND_IMAGE.search(c.get("image", "")):
                namespaces.add(p["metadata"]["namespace"])
                tags[_image_tag(c["image"])] += 1
    if not namespaces:
        raise NotAvailable("no LangSmith backend pods (langsmith-backend image) in the cluster")

    if version_override:
        version, version_source = version_override, "config"
    elif tags:
        version, version_source = tags.most_common(1)[0][0] or "unknown", "backend image tag"
    else:
        version, version_source = "unknown", "not found"

    inst = Install(namespaces=sorted(namespaces), version=version, version_source=version_source)
    backend, smithdb = _Env(), _Env()
    cm_cache: dict[str, dict[str, str]] = {}
    seen_db_workloads: set[tuple[str, str]] = set()
    urls: dict[str, list[str]] = {}  # URL -> the backends that name it
    url_sources: dict[str, str] = {}

    for ns in inst.namespaces:
        workloads = []
        for path in ("deployments", "statefulsets"):
            workloads += get(f"/apis/apps/v1/namespaces/{ns}/{path}",
                             f"Kubernetes {path} list").get("items") or []
        for w in workloads:
            name = w.get("metadata", {}).get("name", "")
            images = [c.get("image", "") for c in _containers(w)]
            if any(BACKEND_IMAGE.search(i) for i in images) and name.endswith("-backend") \
                    and "platform" not in name and "host" not in name:
                backend.add(get, ns, w, cm_cache)
                own = _Env()
                own.add(get, ns, w, cm_cache)
                url, source = _backend_url(own)
                if url:
                    urls.setdefault(url, []).append(f"{ns}/{name}")
                    url_sources.setdefault(url, source)
            if any(SMITHDB_IMAGE.search(i) for i in images):
                smithdb.add(get, ns, w, cm_cache)
            for kind, pattern in DATASTORE_IMAGES.items():
                if any(pattern.search(i) for i in images) and (ns, name) not in seen_db_workloads:
                    seen_db_workloads.add((ns, name))
                    inst.datastores.append(DatastoreRef(
                        kind, name, "in-cluster", namespace=ns, workload=name,
                        selector=((w.get("spec") or {}).get("selector") or {})
                        .get("matchLabels") or {}))
            for c in _containers(w):
                if CLOUD_SQL_PROXY_IMAGE.search(c.get("image", "")):
                    text = " ".join((c.get("args") or []) + (c.get("command") or []))
                    for m in INSTANCE_CONNECTION_NAME.finditer(text):
                        inst.datastores.append(DatastoreRef(
                            "postgres", f"via {name} proxy", "managed", namespace=ns,
                            instance=m.group(0)))
    if not backend.plain and not backend.secret_ref:
        inst.notes.append("LangSmith backend Deployment not found; URL and datastores unknown")

    # LangSmith URL, from the install's own settings.
    if url_override:
        inst.langsmith_url, inst.url_source = url_override.rstrip("/"), "connection"
    elif len(urls) == 1:
        inst.langsmith_url, inst.url_source = next(iter(urls)), next(iter(url_sources.values()))
    elif urls:
        named = "; ".join(f"{', '.join(who)} name {url}" for url, who in sorted(urls.items()))
        inst.notes.append(f"LangSmith backends disagree on the URL ({named}), so the API key "
                          "is not sent: set LANGSMITH_URL in the connection to the right one")
    else:
        inst.notes.append("LangSmith URL not set in the backend's environment")

    for key in ("CLICKHOUSE_QUERY_ENABLED", "SMITHDB_QUERY_ENABLED", "BLOB_STORAGE_ENGINE",
                "FF_BLOB_STORAGE_ENABLED", "REDIS_CLUSTER_ENABLED", "BASIC_AUTH_ENABLED"):
        if key in backend.plain:
            inst.flags[key] = backend.plain[key]

    # Blob storage buckets.
    engine = backend.plain.get("BLOB_STORAGE_ENGINE", "S3").upper()
    names: dict[str, str] = {}
    for key in ("S3_BUCKET_NAME", "S3_RUN_MANIFEST_BUCKET_NAME", "AZURE_STORAGE_CONTAINER_NAME"):
        if backend.plain.get(key):
            names.setdefault(backend.plain[key], "LangSmith traces")
    for b, purpose in names.items():
        inst.buckets.append(BucketRef(engine, b, purpose))
    sm_type = smithdb.plain.get("SMITHDB__OBJECT_STORE__TYPE", "").upper()
    for k, v in smithdb.plain.items():
        if re.fullmatch(r"SMITHDB__OBJECT_STORE__\w+__(BUCKET|CONTAINER)", k) and v:
            if v not in names:
                inst.buckets.append(BucketRef(sm_type or engine, v, "SmithDB"))

    # The datastores LangSmith itself uses.
    def ref(kind: str, purpose: str, env: _Env, uri_key: str, host_key: str = "",
            iam_key: str = "") -> None:
        # An explicit host setting wins over a URI; a URI without a host says nothing.
        secret = env.secret_ref.get(host_key) if host_key else None
        host = "" if secret else (env.plain.get(host_key, "") if host_key else "")
        if not secret and not host:
            host = _host_of(env.plain.get(uri_key, ""))
            secret = None if host else env.secret_ref.get(uri_key)
        if secret:
            # Signing in with a cloud identity means a managed database: no in-cluster
            # Service can be it, so none is guessed.
            cloud = env.plain.get(iam_key, "").strip() if iam_key else ""
            inst.datastores.append(DatastoreRef(
                kind, purpose, "hidden",
                note=f"connection is in Secret {secret}, which a viewer role cannot read",
                guess=f"a managed database ({cloud} sign-in)" if cloud else ""))
        elif host and not _in_cluster_host(host):
            inst.datastores.append(DatastoreRef(kind, purpose, "external", host=host))
        elif host:
            short = host.split(".")[0]
            for d in inst.datastores:
                if d.where == "in-cluster" and d.kind == kind and short.startswith(d.workload):
                    d.purpose = f"{purpose} ({d.workload})"
                    return
            inst.datastores.append(DatastoreRef(kind, purpose, "in-cluster", workload=short,
                                                note=f"service {host} (no workload found)"))
        else:
            inst.notes.append(f"{purpose} {kind}: no connection setting found")

    if backend.plain or backend.secret_ref:
        ref("postgres", "LangSmith", backend, "POSTGRES_DATABASE_URI")
        ref("redis", "LangSmith", backend, "REDIS_DATABASE_URI")
    if smithdb.plain or smithdb.secret_ref:
        ref("postgres", "SmithDB metastore", smithdb, "SMITHDB__METASTORE__DEFAULT_URI",
            "SMITHDB__METASTORE__HOST", "SMITHDB__METASTORE__IAM_AUTH_PROVIDER")
    _apply_locations(get, inst, located or {})
    _guess_hidden(get, inst)
    return inst


class Discovery:
    """Runs `discover` once and caches it, so every panel sees the same install."""

    def __init__(self, get: KubeGet, version_override: str = "", ttl: float = 300.0,
                 clock: Callable[[], float] | None = None,
                 located: dict[str, str] | None = None, url_override: str = ""):
        import threading
        import time

        self._get, self._version, self._located = get, version_override, located or {}
        self._url = url_override
        self._ttl, self._clock = ttl, clock or time.monotonic
        self._lock = threading.Lock()
        self._install: Install | None = None
        self._at = 0.0

    def get(self) -> Install:
        with self._lock:
            if self._install is None or self._clock() - self._at > self._ttl:
                self._install = discover(self._get, self._version, self._located,
                                         self._url)
                self._at = self._clock()
            return self._install

    def peek(self) -> Install | None:
        return self._install
