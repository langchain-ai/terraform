"""A mocked GKE cluster with a LangSmith install, served through FakeSession."""

from __future__ import annotations

import base64

from smithtop.cloud.kubeconfig import KubeAPI, load

from .conftest import FakeResponse, FakeSession, write_kubeconfig

K8S = "https://10.0.0.1"
NS = "ls"


def kube_api(tmp_path, session, server=K8S, context="lab", user=None) -> KubeAPI:
    """A KubeAPI for a one-context kubeconfig, reading through the fake session."""
    path = write_kubeconfig(tmp_path / "kubeconfig", server, context, user)
    return KubeAPI(load(str(path)), session=session)


def pod(name, ns=NS, image="docker.io/langchain/langsmith-backend:0.13.4", ready=True,
        restarts=0, waiting=None, labels=None):
    state = {"waiting": {"reason": waiting}} if waiting else {"running": {}}
    return {"metadata": {"name": name, "namespace": ns, "labels": labels or {},
                         "creationTimestamp": "2026-12-18T11:00:00Z"},
            "spec": {"containers": [{"image": image}]},
            "status": {"phase": "Running", "containerStatuses": [
                {"ready": ready, "restartCount": restarts, "state": state}]}}


def workload(name, images, env=None, env_from=None, replicas=1, ready=1, labels=None,
             extra_containers=None):
    containers = [{"image": i, "env": env or [], "envFrom": env_from or []} for i in images]
    containers += extra_containers or []
    return {"metadata": {"name": name},
            "spec": {"replicas": replicas, "selector": {"matchLabels": labels or {"app": name}},
                     "template": {"spec": {"containers": containers}}},
            "status": {"readyReplicas": ready, "updatedReplicas": replicas,
                       "availableReplicas": ready}}


def plain(k, v):
    return {"name": k, "value": v}


def secret(k, name):
    return {"name": k, "valueFrom": {"secretKeyRef": {"name": name, "key": "x"}}}


BACKEND_ENV = [
    secret("POSTGRES_DATABASE_URI", "ls-postgres-credentials"),
    plain("REDIS_DATABASE_URI", "redis://ls-redis.ls.svc.cluster.local:6379"),
    plain("BLOB_STORAGE_ENGINE", "GCS"),
    plain("S3_BUCKET_NAME", "traces-bucket"),
    plain("LANGSMITH_URL", "ls.example.test"),
]

PODS = [
    pod("ls-backend-7d-abc", waiting="CrashLoopBackOff", ready=False, restarts=7),
    pod("ls-frontend-6c-xyz", image="docker.io/langchain/langsmith-frontend:0.13.4"),
    pod("ls-redis-0", image="redis:7", labels={"app": "ls-redis"}),
    pod("someone-else-1", ns="other", image="nginx:1"),
]
DEPLOYMENTS = [
    workload("ls-backend", ["docker.io/langchain/langsmith-backend:0.13.4"], env=BACKEND_ENV,
             env_from=[{"configMapRef": {"name": "ls-config"}}], replicas=3, ready=1),
    workload("ls-smithdb", ["docker.io/langchain/smithdb:0.13.4"], env=[
        plain("SMITHDB__OBJECT_STORE__TYPE", "gcs"),
        plain("SMITHDB__OBJECT_STORE__GCS__BUCKET", "smithdb-bucket"),
        plain("SMITHDB__METASTORE__DEFAULT_URI", "postgres://"),
        plain("SMITHDB__METASTORE__HOST", "10.9.9.9")]),
    workload("ls-proxy", ["busybox:1"], extra_containers=[{
        "image": "gcr.io/cloud-sql-connectors/cloud-sql-proxy:2.8",
        "args": ["--private-ip", "proj:us-west2:ls-pg"]}]),
]
STATEFULSETS = [workload("ls-redis", ["redis:7"], labels={"app": "ls-redis"})]
CONFIGMAP = {"data": {"LANGSMITH_PUBLIC_API_ENDPOINT": "https://ls.example.test/api",
                      "CLICKHOUSE_QUERY_ENABLED": "false"}}

CLUSTERS = {"clusters": [
    {"name": "other", "location": "us-east1", "endpoint": "10.0.0.99"},
    {"name": "c1", "location": "us-west2", "endpoint": "203.0.113.1",
     "privateClusterConfig": {"privateEndpoint": "10.0.0.1"},
     "masterAuth": {"clusterCaCertificate": base64.b64encode(b"-----BEGIN CERT").decode()}},
]}


def monitoring(series_by_metric: dict):
    def handler(method, url, kw):
        flt = kw["params"]["filter"]
        for metric, series in series_by_metric.items():
            if f'metric.type="{metric}"' in flt:
                if isinstance(series, FakeResponse):
                    return series
                return FakeResponse(200, {"timeSeries": series})
        return FakeResponse(200, {})
    return handler


def ts(labels: dict, value, metric_labels=None):
    v = {"doubleValue": value} if isinstance(value, float) else {"int64Value": str(value)}
    return {"resource": {"labels": labels}, "metric": {"labels": metric_labels or {}},
            "points": [{"value": v}, {"value": {"doubleValue": -1.0}}]}


def cluster_session() -> FakeSession:
    s = FakeSession()
    s.add("GET", "container.googleapis.com/v1/projects/proj/locations/-/clusters", (200, CLUSTERS))
    s.add("GET", f"{K8S}/api/v1/pods", (200, {"items": PODS}))
    s.add("GET", f"{K8S}/api/v1/namespaces/{NS}/pods",
          (200, {"items": [p for p in PODS if p["metadata"]["namespace"] == NS]}))
    s.add("GET", f"{K8S}/apis/apps/v1/namespaces/{NS}/deployments", (200, {"items": DEPLOYMENTS}))
    s.add("GET", f"{K8S}/apis/apps/v1/namespaces/{NS}/statefulsets", (200, {"items": STATEFULSETS}))
    s.add("GET", f"{K8S}/api/v1/namespaces/{NS}/configmaps/ls-config", (200, CONFIGMAP))
    s.add("GET", f"{K8S}/api/v1/namespaces/{NS}/events", (200, {"items": [
        {"involvedObject": {"kind": "Pod", "name": "a"}, "reason": "BackOff", "message": "old",
         "lastTimestamp": "2026-12-18T10:00:00Z", "count": 2},
        {"involvedObject": {"kind": "Pod", "name": "b"}, "reason": "FailedScheduling",
         "message": "0/3 nodes", "lastTimestamp": "2026-12-18T11:59:00Z"}]}))
    return s
