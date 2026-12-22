"""GCP adapter: GKE plus Cloud Monitoring, read-only.

Inputs: the cluster's control-plane endpoint and a service account. The
service account's email gives the project; the cluster whose endpoint matches
is found with clusters.list, which also gives its CA. Credentials are
Application Default Credentials impersonating that service account, so there
is no key file and no kubeconfig. The Kubernetes API accepts the same Google
access token.

Datastores are only looked up when the cluster names them: a Cloud SQL Auth
Proxy sidecar's instance, or a host IP in plain config that matches a Cloud SQL
or Memorystore instance. Buckets come from the install's settings.

Roles (from the published role definitions):
  roles/container.viewer    clusters.list, pods/deployments/statefulSets/configMaps/
                            events. No GKE role grants metrics.k8s.io, so pod CPU and
                            memory come from Cloud Monitoring instead of `kubectl top`.
  roles/monitoring.viewer   every metric.
  roles/logging.viewer      optional: container logs, for what each pod is doing.
  roles/cloudsql.viewer     only to match a Postgres host IP to a Cloud SQL instance.
  roles/redis.viewer        only to match a Redis host IP to a Memorystore instance.
The caller needs roles/iam.serviceAccountTokenCreator on the service account.
"""

from __future__ import annotations

import atexit
import base64
import os
import re
import tempfile
import threading
from collections.abc import Callable
from datetime import UTC, datetime, timedelta
from typing import Any

from .. import fmt
from ..config import Config
from ..errors import NoAccess, NotAvailable, NotConfigured, PanelError, PanelFailed, request_json
from .base import CloudAdapter, ClusterResources, LogBatch, LogEntry, LogHistory, PodHistory, PodUsage, ResourceHistory

SCOPES = ["https://www.googleapis.com/auth/cloud-platform",
          "https://www.googleapis.com/auth/userinfo.email"]
GKE_API = "https://container.googleapis.com/v1"
MONITORING_API = "https://monitoring.googleapis.com/v3"
SQLADMIN_API = "https://sqladmin.googleapis.com/v1"
REDIS_API = "https://redis.googleapis.com/v1"
LOGGING_API = "https://logging.googleapis.com/v2"

CONTAINER_VIEWER = "roles/container.viewer"
MONITORING_VIEWER = "roles/monitoring.viewer"
LOGGING_VIEWER = "roles/logging.viewer"
SA_PROJECT = re.compile(r"@([a-z][a-z0-9-]+)\.iam\.gserviceaccount\.com$")


def google_session(cfg: Config) -> tuple[Any, str | None]:
    """An AuthorizedSession on ADC (impersonating cfg.service_account) and ADC's project."""
    import google.auth
    from google.auth import exceptions as gexc
    from google.auth import impersonated_credentials
    from google.auth.transport.requests import AuthorizedSession

    try:
        creds, adc_project = google.auth.default(scopes=SCOPES)
    except gexc.DefaultCredentialsError:
        raise NotConfigured("no Application Default Credentials: run "
                            "`gcloud auth application-default login`") from None
    if cfg.service_account:
        creds = impersonated_credentials.Credentials(
            source_credentials=creds, target_principal=cfg.service_account,
            target_scopes=SCOPES, lifetime=3600)
    return AuthorizedSession(creds), adc_project


def _label(ts: dict[str, Any], field: str) -> str:
    # "resource.label.pod_name" -> ts["resource"]["labels"]["pod_name"]
    scope, _, name = field.split(".", 2)
    return ((ts.get(scope) or {}).get("labels") or {}).get(name, "")


def _point_value(point: dict[str, Any]) -> float | None:
    v = point.get("value") or {}
    for key in ("doubleValue", "int64Value"):
        if key in v:
            return float(v[key])
    return None


def _namespace_filter(namespaces: list[str]) -> str:
    if not namespaces:
        return ""
    names = " OR ".join(f'"{n}"' for n in namespaces)
    return f" AND resource.labels.namespace_name=one_of({names.replace(' OR ', ', ')})"


def _cluster_endpoints(c: dict[str, Any]) -> dict[str, str]:
    """Every control-plane address a GKE cluster answers on, by kind."""
    pcc = c.get("privateClusterConfig") or {}
    cpe = c.get("controlPlaneEndpointsConfig") or {}
    ip = cpe.get("ipEndpointsConfig") or {}
    found = {
        "public": c.get("endpoint") or ip.get("publicEndpoint") or pcc.get("publicEndpoint"),
        "private": pcc.get("privateEndpoint") or ip.get("privateEndpoint"),
        "dns": (cpe.get("dnsEndpointConfig") or {}).get("endpoint"),
    }
    return {k: v for k, v in found.items() if v}


class GcpAdapter(CloudAdapter):
    name = "gcp"
    needs = {
        "resolve": f"{CONTAINER_VIEWER} (container.clusters.list)",
        "kube": CONTAINER_VIEWER,
        "pod_usage": MONITORING_VIEWER,
        "pod_history": MONITORING_VIEWER,
        "cluster_resources": MONITORING_VIEWER,
        "recent_logs": LOGGING_VIEWER,
        "log_history": MONITORING_VIEWER,
        "node_history": MONITORING_VIEWER,
        "managed_datastore": f"{MONITORING_VIEWER}; roles/cloudsql.viewer or roles/redis.viewer "
                             "to match a host IP",
        "bucket_metrics": MONITORING_VIEWER,
        # What matching one host IP to its managed instance needs, by kind.
        "managed_postgres": "roles/cloudsql.viewer",
        "managed_redis": "roles/redis.viewer",
    }

    def __init__(self, cfg: Config, session: Any = None, adc_project: str | None = None,
                 session_factory: Callable[[Config], tuple[Any, str | None]] = google_session,
                 now: Callable[[], datetime] = lambda: datetime.now(UTC),
                 timeout: float = 15.0):
        self.cfg = cfg
        self._session, self._adc_project = session, adc_project
        self._session_factory = session_factory
        self._now = now
        self._timeout = timeout
        self._lock = threading.Lock()
        self.project = ""
        self.cluster: dict[str, str] = {}  # name, location, endpoint_kind
        self._k8s: tuple[str, bool | str] | None = None

    # ------------------------------------------------------------- plumbing

    @property
    def session(self) -> Any:
        with self._lock:
            if self._session is None:
                self._session, self._adc_project = self._session_factory(self.cfg)
            return self._session

    def _req(self, method: str, url: str, what: str, **kwargs: Any) -> Any:
        from google.auth import exceptions as gexc

        kwargs.setdefault("timeout", self._timeout)
        session = self.session
        try:
            return request_json(session, method, url, what=what, **kwargs)
        except gexc.RefreshError as e:
            who = self.cfg.service_account or "your ADC identity"
            raise NoAccess(f"{what}: could not get a token for {who} (impersonation needs "
                           f"roles/iam.serviceAccountTokenCreator): {str(e)[:100]}") from None
        except gexc.GoogleAuthError as e:
            raise PanelFailed(f"{what}: {type(e).__name__}") from None

    def describe(self) -> str:
        who = self.cfg.service_account or "own ADC credentials"
        if self.cluster:
            return (f"GKE {self.project}/{self.cluster['location']}/{self.cluster['name']} "
                    f"via {self.cluster['endpoint_kind']} endpoint, as {who}")
        return f"GKE cluster at {self.cfg.cluster_endpoint}, as {who}"

    # ------------------------------------------------------------ Kubernetes

    def _resolve(self) -> tuple[str, bool | str]:
        with self._lock:
            if self._k8s:
                return self._k8s
        _ = self.session  # sets the ADC project
        m = SA_PROJECT.search(self.cfg.service_account or "")
        project = m.group(1) if m else (self._adc_project or "")
        if not project:
            raise NotConfigured("cannot tell the GCP project: give a service account email "
                                "(name@PROJECT.iam.gserviceaccount.com)")
        data = self._req("GET", f"{GKE_API}/projects/{project}/locations/-/clusters",
                         "GKE clusters.list") or {}
        want = self.cfg.cluster_endpoint.rsplit(":", 1)[0] \
            if self.cfg.cluster_endpoint.count(":") == 1 else self.cfg.cluster_endpoint
        for c in data.get("clusters") or []:
            for kind, addr in _cluster_endpoints(c).items():
                if addr != want:
                    continue
                verify: bool | str = True
                if kind != "dns":  # the DNS endpoint uses a public certificate
                    ca = (c.get("masterAuth") or {}).get("clusterCaCertificate")
                    if not ca:
                        raise PanelFailed("GKE cluster description has no CA certificate")
                    f = tempfile.NamedTemporaryFile("wb", suffix=".crt", delete=False)
                    f.write(base64.b64decode(ca))
                    f.close()
                    atexit.register(lambda p=f.name: os.path.exists(p) and os.unlink(p))
                    verify = f.name
                with self._lock:
                    self.project = project
                    self.cluster = {"name": c.get("name", "?"),
                                    "location": c.get("location", "?"), "endpoint_kind": kind}
                    self._k8s = (f"https://{addr}", verify)
                    return self._k8s
        raise NotAvailable(f"no GKE cluster in project {project} has endpoint "
                           f"{self.cfg.cluster_endpoint}")

    def kube_get(self, path: str, what: str, params: dict | None = None) -> dict[str, Any]:
        base, verify = self._resolve()
        return self._req("GET", base + path, what, params=params, verify=verify) or {}

    # ------------------------------------------------------- Cloud Monitoring

    def series(self, metric: str, resource: str, *, aligner: str, group_by: list[str],
               reducer: str = "REDUCE_SUM", extra_filter: str = "", minutes: int = 10,
               period: int = 60) -> dict[tuple[str, ...], float]:
        """Latest aligned value of a metric per group, from timeSeries.list."""
        self._resolve()
        end = self._now()
        flt = f'metric.type="{metric}" AND resource.type="{resource}"'
        if extra_filter:
            flt += f" AND {extra_filter}"
        params: dict[str, Any] = {
            "filter": flt,
            "interval.startTime": fmt.rfc3339(end - timedelta(minutes=minutes)),
            "interval.endTime": fmt.rfc3339(end),
            "aggregation.alignmentPeriod": f"{period}s",
            "aggregation.perSeriesAligner": aligner,
            "aggregation.crossSeriesReducer": reducer,
            "aggregation.groupByFields": group_by,
            "view": "FULL",
        }
        out: dict[tuple[str, ...], float] = {}
        url = f"{MONITORING_API}/projects/{self.project}/timeSeries"
        for _ in range(20):  # page limit
            data = self._req("GET", url, f"Cloud Monitoring {metric.split('/', 1)[-1]}",
                             params=params) or {}
            for ts in data.get("timeSeries") or []:
                points = ts.get("points") or []
                if points:  # newest point first
                    value = _point_value(points[0])
                    if value is not None:
                        out[tuple(_label(ts, g) for g in group_by)] = value
            token = data.get("nextPageToken")
            if not token:
                break
            params["pageToken"] = token
        return out

    def history(self, metric: str, resource: str, *, aligner: str, reducer: str = "REDUCE_SUM",
                extra_filter: str = "", minutes: int = 60,
                period: int = 60) -> list[tuple[str, float]]:
        """One series summed across everything matching, oldest point first."""
        return self.history_by(metric, resource, aligner=aligner, reducer=reducer,
                               extra_filter=extra_filter, minutes=minutes,
                               period=period).get((), [])

    def history_by(self, metric: str, resource: str, *, aligner: str, group_by: list[str] = (),
                   reducer: str = "REDUCE_SUM", extra_filter: str = "", minutes: int = 60,
                   period: int = 60) -> dict[tuple[str, ...], list[tuple[str, float]]]:
        """A series per group (labels in group_by order), oldest point first."""
        self._resolve()
        end = self._now()
        flt = f'metric.type="{metric}" AND resource.type="{resource}"'
        if extra_filter:
            flt += f" AND {extra_filter}"
        params: dict[str, Any] = {
            "filter": flt,
            "interval.startTime": fmt.rfc3339(end - timedelta(minutes=minutes)),
            "interval.endTime": fmt.rfc3339(end),
            "aggregation.alignmentPeriod": f"{period}s",
            "aggregation.perSeriesAligner": aligner,
            "aggregation.crossSeriesReducer": reducer,
            "view": "FULL",
        }
        if group_by:
            params["aggregation.groupByFields"] = list(group_by)
        points: dict[tuple[str, ...], dict[str, float]] = {}
        url = f"{MONITORING_API}/projects/{self.project}/timeSeries"
        for _ in range(20):
            data = self._req("GET", url, f"Cloud Monitoring {metric.split('/', 1)[-1]}",
                             params=params) or {}
            for ts in data.get("timeSeries") or []:
                group = points.setdefault(tuple(_label(ts, g) for g in group_by), {})
                for p in ts.get("points") or []:
                    value = _point_value(p)
                    when = (p.get("interval") or {}).get("endTime")
                    if value is not None and when:
                        group[when] = group.get(when, 0.0) + value
            token = data.get("nextPageToken")
            if not token:
                break
            params["pageToken"] = token
        return {k: sorted(v.items()) for k, v in points.items()}

    def cluster_resources(self, minutes: int = 60) -> ClusterResources:
        self._resolve()
        c = self._cluster_filter()
        mem_kind = ' AND metric.labels.memory_type="non-evictable"'

        def latest(series: list[tuple[str, float]]) -> float | None:
            return series[-1][1] if series else None

        cpu = ResourceHistory(
            usage=self.history("kubernetes.io/container/cpu/core_usage_time", "k8s_container",
                               aligner="ALIGN_RATE", extra_filter=c, minutes=minutes),
            limits=self.history("kubernetes.io/container/cpu/limit_cores", "k8s_container",
                                aligner="ALIGN_MEAN", extra_filter=c, minutes=minutes),
            requests=self.history("kubernetes.io/container/cpu/request_cores", "k8s_container",
                                  aligner="ALIGN_MEAN", extra_filter=c, minutes=minutes),
            allocatable=latest(self.history("kubernetes.io/node/cpu/allocatable_cores", "k8s_node",
                                            aligner="ALIGN_MEAN", extra_filter=c, minutes=10)))
        mem = ResourceHistory(
            usage=self.history("kubernetes.io/container/memory/used_bytes", "k8s_container",
                               aligner="ALIGN_MEAN", extra_filter=c + mem_kind, minutes=minutes),
            limits=self.history("kubernetes.io/container/memory/limit_bytes", "k8s_container",
                                aligner="ALIGN_MEAN", extra_filter=c, minutes=minutes),
            requests=self.history("kubernetes.io/container/memory/request_bytes",
                                  "k8s_container", aligner="ALIGN_MEAN", extra_filter=c,
                                  minutes=minutes),
            allocatable=latest(self.history("kubernetes.io/node/memory/allocatable_bytes",
                                            "k8s_node", aligner="ALIGN_MEAN",
                                            extra_filter=c, minutes=10)))
        net = {}
        for way in ("received", "sent"):
            try:
                net[way] = self.history(f"kubernetes.io/node/network/{way}_bytes_count",
                                        "k8s_node", aligner="ALIGN_RATE", extra_filter=c,
                                        minutes=minutes)
            except NotAvailable:
                net[way] = []
        return ClusterResources(cpu, mem, minutes, net["received"], net["sent"])

    def _cluster_filter(self) -> str:
        return (f'resource.labels.cluster_name="{self.cluster["name"]}" AND '
                f'resource.labels.location="{self.cluster["location"]}"')

    def pod_usage(self, namespaces: list[str]) -> dict[tuple[str, str], PodUsage]:
        self._resolve()
        by = ["resource.label.namespace_name", "resource.label.pod_name"]
        cpu = self.series("kubernetes.io/container/cpu/core_usage_time", "k8s_container",
                          aligner="ALIGN_RATE", group_by=by, extra_filter=self._cluster_filter())
        mem = self.series("kubernetes.io/container/memory/used_bytes", "k8s_container",
                          aligner="ALIGN_MEAN", group_by=by,
                          extra_filter=self._cluster_filter()
                          + ' AND metric.labels.memory_type="non-evictable"')
        keys = {k for k in set(cpu) | set(mem) if k[0] in namespaces}
        return {k: PodUsage(cpu.get(k), mem.get(k)) for k in keys}

    def pod_history(self, namespaces: list[str], minutes: int = 15) -> PodHistory:
        self._resolve()
        by = ["resource.label.namespace_name", "resource.label.pod_name"]
        c = self._cluster_filter() + _namespace_filter(namespaces)
        cpu = self.history_by("kubernetes.io/container/cpu/core_usage_time", "k8s_container",
                              aligner="ALIGN_RATE", group_by=by, extra_filter=c, minutes=minutes)
        mem = self.history_by("kubernetes.io/container/memory/used_bytes", "k8s_container",
                              aligner="ALIGN_MEAN", group_by=by, minutes=minutes,
                              extra_filter=c + ' AND metric.labels.memory_type="non-evictable"')
        rx = self.series("kubernetes.io/pod/network/received_bytes_count", "k8s_pod",
                         aligner="ALIGN_RATE", group_by=by, extra_filter=c, minutes=5)
        tx = self.series("kubernetes.io/pod/network/sent_bytes_count", "k8s_pod",
                         aligner="ALIGN_RATE", group_by=by, extra_filter=c, minutes=5)
        return PodHistory(cpu=cpu, memory=mem, rx=rx, tx=tx)

    def node_history(self, minutes: int = 30) -> dict[str, tuple[list, list]]:
        self._resolve()
        by = ["resource.label.node_name"]
        c = self._cluster_filter()
        cpu = self.history_by("kubernetes.io/node/cpu/core_usage_time", "k8s_node",
                              aligner="ALIGN_RATE", group_by=by, extra_filter=c, minutes=minutes)
        mem = self.history_by("kubernetes.io/node/memory/used_bytes", "k8s_node",
                              aligner="ALIGN_MEAN", group_by=by, minutes=minutes,
                              extra_filter=c + ' AND metric.labels.memory_type="non-evictable"')
        return {k[0]: (cpu.get(k, []), mem.get(k, [])) for k in set(cpu) | set(mem)}

    def log_history(self, namespaces: list[str], minutes: int = 60) -> LogHistory:
        self._resolve()
        c = self._cluster_filter() + _namespace_filter(namespaces)
        by = self.history_by("logging.googleapis.com/log_entry_count", "k8s_container",
                             aligner="ALIGN_RATE", group_by=["metric.label.severity"],
                             extra_filter=c, minutes=minutes)
        per_min = {sev: [(t, v * 60) for t, v in s] for (sev,), s in by.items()}

        def total(severities: list[str]) -> list[tuple[str, float]]:
            out: dict[str, float] = {}
            for sev in severities:
                for t, v in per_min.get(sev, []):
                    out[t] = out.get(t, 0.0) + v
            return sorted(out.items())
        errors = [s for s in per_min if s in ("ERROR", "CRITICAL", "ALERT", "EMERGENCY")]
        return LogHistory(lines=total(list(per_min)), errors=total(errors))

    def recent_logs(self, namespaces: list[str], since: str, until: str | None = None,
                    pages: int = 3) -> LogBatch:
        self._resolve()
        names = " OR ".join(f'"{n}"' for n in namespaces)
        flt = (f'resource.type="k8s_container" AND '
               f'resource.labels.cluster_name="{self.cluster["name"]}" AND '
               f'resource.labels.location="{self.cluster["location"]}" AND '
               f'resource.labels.namespace_name=({names}) AND timestamp>"{since}"')
        if until:
            flt += f' AND timestamp<="{until}"'
        body: dict[str, Any] = {"resourceNames": [f"projects/{self.project}"], "filter": flt,
                                "orderBy": "timestamp desc", "pageSize": 1000}
        out = LogBatch()
        for _ in range(pages):  # at most 1000 entries a page; the newest come first
            data = self._req("POST", f"{LOGGING_API}/entries:list", "Cloud Logging entries.list",
                             json=body) or {}
            for e in data.get("entries") or []:
                labels = (e.get("resource") or {}).get("labels") or {}
                out.append(LogEntry(
                    time=e.get("timestamp", ""), namespace=labels.get("namespace_name", ""),
                    pod=labels.get("pod_name", ""), container=labels.get("container_name", ""),
                    severity=e.get("severity", "DEFAULT"), text=e.get("textPayload"),
                    json=e.get("jsonPayload"), id=e.get("insertId", "")))
            token = data.get("nextPageToken")
            if not token:
                return out
            body["pageToken"] = token
        out.complete = False
        return out

    def volume_usage(self, namespaces: list[str]) -> dict[tuple[str, str], float]:
        self._resolve()
        vol = self.series("kubernetes.io/pod/volume/utilization", "k8s_pod",
                          aligner="ALIGN_MEAN", reducer="REDUCE_MAX",
                          group_by=["resource.label.namespace_name", "resource.label.pod_name"],
                          extra_filter=self._cluster_filter())
        return {k: v for k, v in vol.items() if k[0] in namespaces}

    # ------------------------------------------------------------ datastores

    def managed_datastore(self, ref) -> tuple[str, dict[str, str]]:
        """The managed instance behind a datastore: its name, state and metrics.

        state is "ok" when the instance reports itself serving (Cloud SQL
        RUNNABLE, Memorystore READY), else its own state in lower case.
        """
        self._resolve()
        if ref.kind == "postgres":
            if ref.instance:  # project:region:instance from a Cloud SQL proxy
                parts = ref.instance.split(":")
                inst = self._req("GET", f"{SQLADMIN_API}/projects/{parts[0]}/instances/"
                                 f"{parts[-1]}", "Cloud SQL instances.get") or {}
                return (f"Cloud SQL {parts[-1]}",
                        {**self._cloudsql_metrics(f"{parts[0]}:{parts[-1]}"),
                         "state": _serving(inst.get("state"), "RUNNABLE")})
            if ref.host:
                data = self._req("GET", f"{SQLADMIN_API}/projects/{self.project}/instances",
                                 "Cloud SQL instances.list") or {}
                for inst in data.get("items") or []:
                    if any(a.get("ipAddress") == ref.host for a in inst.get("ipAddresses") or []):
                        return (f"Cloud SQL {inst['name']}",
                                {**self._cloudsql_metrics(f"{self.project}:{inst['name']}"),
                                 "state": _serving(inst.get("state"), "RUNNABLE")})
                raise NotAvailable(f"{ref.host} is not a Cloud SQL instance in {self.project}")
        if ref.kind == "redis" and ref.host:
            data = self._req("GET", f"{REDIS_API}/projects/{self.project}/locations/-/instances",
                             "Memorystore instances.list") or {}
            for inst in data.get("instances") or []:
                if ref.host in (inst.get("host"), inst.get("readEndpoint")):
                    return (f"Memorystore {inst['name'].rsplit('/', 1)[-1]}",
                            {**self._redis_metrics(inst["name"]),
                             "state": _serving(inst.get("state"), "READY")})
            raise NotAvailable(f"{ref.host} is not a Memorystore instance in {self.project}")
        raise NotAvailable("no cloud resource to match")

    def _metric_set(self, queries: list[tuple[str, Callable[[], dict]]]) -> dict[str, float | None]:
        """Runs metric queries; returns the value of each, or None if it failed."""
        out: dict[str, float | None] = {}
        errors: list[PanelError] = []
        for key, fn in queries:
            try:
                out[key] = next(iter(fn().values()), None)
            except PanelError as e:
                errors.append(e)
                out[key] = None
        if errors and len(errors) == len(queries):
            raise errors[0]
        return out

    def _cloudsql_metrics(self, database_id: str) -> dict[str, str]:
        base = "cloudsql.googleapis.com/database/"
        flt = f'resource.labels.database_id="{database_id}"'

        def q(metric: str, reducer: str = "REDUCE_MEAN"):
            return lambda: self.series(base + metric, "cloudsql_database", aligner="ALIGN_MEAN",
                                       reducer=reducer, group_by=["resource.label.database_id"],
                                       extra_filter=flt)

        v = self._metric_set([("conns", q("postgresql/num_backends", "REDUCE_SUM")),
                              ("cpu", q("cpu/utilization")), ("mem", q("memory/utilization")),
                              ("disk", q("disk/utilization"))])
        return {"conns": fmt.num(v["conns"]), "cpu": fmt.pct(v["cpu"]),
                "mem": fmt.pct(v["mem"]), "disk": fmt.pct(v["disk"])}

    def _redis_metrics(self, instance_id: str) -> dict[str, str]:
        flt = f'resource.labels.instance_id="{instance_id}"'
        by = ["resource.label.instance_id"]
        v = self._metric_set([
            ("conns", lambda: self.series("redis.googleapis.com/clients/connected", "redis_instance",
                                          aligner="ALIGN_MEAN", group_by=by, extra_filter=flt)),
            ("mem", lambda: self.series("redis.googleapis.com/stats/memory/usage_ratio",
                                        "redis_instance", aligner="ALIGN_MEAN",
                                        reducer="REDUCE_MAX", group_by=by, extra_filter=flt)),
            ("cpu", lambda: self.series("redis.googleapis.com/stats/cpu_utilization",
                                        "redis_instance", aligner="ALIGN_RATE", group_by=by,
                                        extra_filter=flt)),
        ])
        return {"conns": fmt.num(v["conns"]), "cpu": fmt.cores(v["cpu"]),
                "mem": fmt.pct(v["mem"]), "disk": "-"}

    def bucket_metrics(self, buckets) -> dict[str, dict[str, str]]:
        self._resolve()
        out: dict[str, dict[str, str]] = {}
        for b in buckets:
            if b.engine != "GCS":
                continue
            flt = f'resource.labels.bucket_name="{b.name}"'
            by = ["resource.label.bucket_name"]
            size = self._metric_set([("bytes", lambda by=by, flt=flt: self.series(
                # Bucket size is sampled about once a day, so look back two days.
                "storage.googleapis.com/storage/total_bytes", "gcs_bucket", aligner="ALIGN_MEAN",
                group_by=by, extra_filter=flt, minutes=2 * 24 * 60, period=3600))])
            try:
                reqs = self.series("storage.googleapis.com/api/request_count", "gcs_bucket",
                                   aligner="ALIGN_SUM", group_by=by + ["metric.label.response_code"],
                                   extra_filter=flt, minutes=60, period=3600)
                total = sum(reqs.values())
                errors = sum(n for (_, code), n in reqs.items() if code != "OK")
                req_s, err_s = fmt.num(total), (fmt.pct(errors / total) if total else "-")
            except PanelError as e:
                req_s, err_s = e.status, "-"
            out[b.name] = {"size": fmt.size(size["bytes"]), "req": req_s, "err": err_s}
        return out


def _serving(state: str | None, serving: str) -> str:
    """ "ok" for an instance in its serving state, else that state ("maintenance")."""
    return "ok" if state == serving else (state or "unknown").lower().replace("_", " ")
