from datetime import UTC, datetime

import pytest

from smithtop.cloud.gcp import GcpAdapter
from smithtop.cloud.panels import DatastoresPanel, EventsPanel, ObjectStoragePanel, PodsPanel, WorkloadsPanel
from smithtop.errors import NoAccess, NotAvailable, NotConfigured
from smithtop.kube import Discovery
from smithtop.panel import run_panel

from .conftest import FakeResponse, FakeSession
from .fake_cluster import K8S, cluster_session, kube_api, monitoring, ts
from .test_langsmith import text_of

NOW = datetime(2026, 12, 18, 12, 0, tzinfo=UTC)
POD_LABELS = {"namespace_name": "ls"}


def setup(cfg, session, tmp_path, context=None, **kw):
    """The context defaults to cfg's, which gcloud named: project proj, cluster prod."""
    api = kube_api(tmp_path, session, context=context or cfg.context)
    a = GcpAdapter(cfg, api, session=session, now=lambda: NOW, **kw)
    return a, Discovery(a.kube_get)


def test_gcloud_context_name_gives_project_and_cluster_without_a_call(cfg, tmp_path):
    s = cluster_session()
    a, _ = setup(cfg, s, tmp_path)
    a._resolve()
    assert (a.project, a.cluster) == ("proj", {"location": "us-central1", "name": "prod"})
    assert not any("container.googleapis.com" in url for _, url, _ in s.calls)
    assert "GKE proj/us-central1/prod" in a.describe()


def test_other_contexts_find_the_cluster_by_the_servers_host(cfg, tmp_path):
    s = cluster_session()
    a, _ = setup(cfg, s, tmp_path, context="lab")
    a._resolve()
    # The project comes from the service account's email; 10.0.0.1 is c1's private endpoint.
    assert "projects/proj/locations/-/clusters" in s.calls[0][1]
    assert (a.project, a.cluster["name"], a.cluster["location"]) == ("proj", "c1", "us-west2")


def test_no_cluster_has_the_servers_host(cfg, tmp_path):
    s = cluster_session()
    api = kube_api(tmp_path, s, server="https://198.51.100.4", context="lab")
    a = GcpAdapter(cfg, api, session=s)
    with pytest.raises(NotAvailable, match="198.51.100.4"):
        a._resolve()


def test_project_from_adc_without_sa(cfg, tmp_path):
    cfg.service_account = ""
    a, _ = setup(cfg, cluster_session(), tmp_path, context="lab", adc_project="proj")
    a._resolve()
    assert "own ADC credentials" in a.describe()


def test_no_project_to_list_clusters_in_says_what_to_give(cfg, tmp_path):
    cfg.service_account = ""
    a, _ = setup(cfg, cluster_session(), tmp_path, context="lab")
    with pytest.raises(NotConfigured, match="service account email"):
        a._resolve()


def test_no_container_access(cfg, tmp_path):
    s = FakeSession().add("GET", "container.googleapis.com",
                          (403, {"error": {"message": "Required container.clusters.list"}}))
    a, _ = setup(cfg, s, tmp_path, context="lab")
    with pytest.raises(NoAccess):
        a.pod_usage(["ls"])


def test_disabled_api_is_unavailable(cfg, tmp_path):
    s = FakeSession().add("GET", "container.googleapis.com", (403, {"error": {
        "message": "Kubernetes Engine API has not been used in project 1 before or it is disabled"}}))
    a, _ = setup(cfg, s, tmp_path, context="lab")
    with pytest.raises(NotAvailable):
        a.pod_usage(["ls"])


def test_kubernetes_reads_never_wait_on_the_cloud(cfg, tmp_path):
    # Cloud APIs refused, as when only a kubeconfig is at hand: workloads still read.
    s = cluster_session().add("GET", "container.googleapis.com", (403, {"error": {"message": "no"}}))
    a, d = setup(cfg, s, tmp_path, context="lab")
    r = run_panel(WorkloadsPanel(a, d))
    assert r.ok, r.message


def test_pods_with_usage(cfg, tmp_path):
    s = cluster_session().add("GET", "monitoring.googleapis.com", monitoring({
        "kubernetes.io/container/cpu/core_usage_time": [
            ts({**POD_LABELS, "pod_name": "ls-backend-7d-abc"}, 0.25),
            ts({"namespace_name": "other", "pod_name": "someone-else-1"}, 9.0)],
        "kubernetes.io/container/memory/used_bytes": [
            ts({**POD_LABELS, "pod_name": "ls-backend-7d-abc"}, 512 * 1024 * 1024)],
    }))
    a, d = setup(cfg, s, tmp_path)
    panel = PodsPanel(a, d)
    r = run_panel(panel)
    assert r.ok, r.message
    out = text_of(panel.render(r.data))
    assert "CrashLoopBackOff" in out and "250m" in out and "512.0MiB" in out
    assert "someone-else" not in out  # other namespaces are not LangSmith's
    assert out.index("backend") < out.index("frontend")  # unhealthy first
    params = next(kw["params"] for _, url, kw in s.calls if "monitoring" in url)
    assert 'resource.labels.cluster_name="prod"' in params["filter"]
    assert params["aggregation.groupByFields"] == ["resource.label.namespace_name",
                                                   "resource.label.pod_name"]


def test_pods_without_monitoring_access_still_show(cfg, tmp_path):
    s = cluster_session().add("GET", "monitoring.googleapis.com", (403, {"error": {"message": "no"}}))
    a, d = setup(cfg, s, tmp_path)
    panel = PodsPanel(a, d)
    r = run_panel(panel)
    assert r.ok
    out = text_of(panel.render(r.data))
    assert "ls-frontend-6c-xyz" in out and "no access" in out and "roles/monitoring.viewer" in out


def test_workloads_and_events(cfg, tmp_path):
    a, d = setup(cfg, cluster_session(), tmp_path)
    w = run_panel(WorkloadsPanel(a, d))
    out = text_of(WorkloadsPanel(a, d).render(w.data))
    assert "1/3" in out and "sts/ls-redis" in out
    e = run_panel(EventsPanel(a, d))
    assert [x.reason for x in e.data] == ["FailedScheduling", "BackOff"]


def test_datastores(cfg, tmp_path):
    s = cluster_session()
    s.add("GET", "monitoring.googleapis.com", monitoring({
        "kubernetes.io/container/cpu/core_usage_time": [ts({**POD_LABELS, "pod_name": "ls-redis-0"}, 0.1)],
        "kubernetes.io/pod/volume/utilization": [ts({**POD_LABELS, "pod_name": "ls-redis-0"}, 0.75)],
        "cloudsql.googleapis.com/database/postgresql/num_backends":
            [ts({"database_id": "proj:ls-pg"}, 42)],
        "cloudsql.googleapis.com/database/cpu/utilization": [ts({"database_id": "proj:ls-pg"}, 0.31)],
    }))
    # The SmithDB metastore IP is not a Cloud SQL instance this identity can see.
    s.add("GET", "sqladmin.googleapis.com", (200, {"items": [
        {"name": "unrelated", "ipAddresses": [{"ipAddress": "10.1.1.1"}]}]}))
    s.add("GET", "sqladmin.googleapis.com/v1/projects/proj/instances/ls-pg",
          (200, {"name": "ls-pg", "state": "RUNNABLE"}))
    a, d = setup(cfg, s, tmp_path)
    panel = DatastoresPanel(a, d)
    r = run_panel(panel)
    assert r.ok, r.message
    out = text_of(panel.render(r.data))
    rows = {row["name"]: row for row in r.data["rows"]}
    assert rows["LangSmith"]["state"] == "not visible"
    assert rows["LangSmith (ls-redis)"]["state"] == "1/1 ready"
    assert rows["LangSmith (ls-redis)"]["disk"] == "75.0%"
    proxy = rows["via ls-proxy proxy (Cloud SQL ls-pg)"]
    assert proxy["conns"] == "42" and proxy["cpu"] == "31.0%" and proxy["state"] == "ok"
    assert rows["SmithDB metastore"]["state"] == "no metrics"  # located, nothing to measure
    assert "ls-postgres-credentials" in out and "10.9.9.9 is not a Cloud SQL instance" in out
    # Only the discovered instance is queried.
    flts = [kw["params"]["filter"] for _, url, kw in s.calls if "cloudsql" in str(kw.get("params"))]
    assert flts and all('database_id="proj:ls-pg"' in f for f in flts)


def test_external_redis_matched_to_memorystore(cfg, tmp_path):
    from smithtop.kube import DatastoreRef
    iid = "projects/proj/locations/us-west2/instances/ls-cache"
    s = cluster_session()
    s.add("GET", "redis.googleapis.com", (200, {"instances": [
        {"name": iid, "host": "10.2.2.2", "state": "READY"},
        {"name": iid + "-b", "host": "10.2.2.3", "state": "MAINTENANCE"}]}))
    s.add("GET", "monitoring.googleapis.com", monitoring({
        "redis.googleapis.com/clients/connected": [ts({"instance_id": iid}, 12)],
        "redis.googleapis.com/stats/memory/usage_ratio": [ts({"instance_id": iid}, 0.2)]}))
    a, _ = setup(cfg, s, tmp_path)
    name, m = a.managed_datastore(DatastoreRef("redis", "LangSmith", "external", host="10.2.2.2"))
    assert name == "Memorystore ls-cache" and m["conns"] == "12" and m["mem"] == "20.0%"
    assert m["state"] == "ok"
    # An instance that isn't serving says what it is doing instead.
    _, m = a.managed_datastore(DatastoreRef("redis", "LangSmith", "external", host="10.2.2.3"))
    assert m["state"] == "maintenance"


def test_buckets(cfg, tmp_path):
    s = cluster_session().add("GET", "monitoring.googleapis.com", monitoring({
        "storage.googleapis.com/storage/total_bytes": [ts({"bucket_name": "traces-bucket"}, 2.0 * 1024**3)],
        "storage.googleapis.com/api/request_count": [
            ts({"bucket_name": "traces-bucket"}, 90, {"response_code": "OK"}),
            ts({"bucket_name": "traces-bucket"}, 10, {"response_code": "NOT_FOUND"})],
    }))
    a, d = setup(cfg, s, tmp_path)
    panel = ObjectStoragePanel(a, d)
    r = run_panel(panel)
    assert r.data["metrics"]["traces-bucket"] == {"size": "2.0GiB", "req": "100", "err": "10.0%"}
    out = text_of(panel.render(r.data))
    assert "smithdb-bucket" in out and "SmithDB" in out
    # Each query names one discovered bucket; nothing else in the project is listed.
    flts = [kw["params"]["filter"] for _, url, kw in s.calls if "monitoring" in url]
    assert all('bucket_name="traces-bucket"' in f or 'bucket_name="smithdb-bucket"' in f
               for f in flts)


def test_monitoring_pagination(cfg, tmp_path):
    pages = iter([{"timeSeries": [ts({"pod_name": "a"}, 1.0)], "nextPageToken": "t"},
                  {"timeSeries": [ts({"pod_name": "b"}, 2.0)]}])
    s = cluster_session().add("GET", "monitoring.googleapis.com",
                              lambda m, u, kw: FakeResponse(200, next(pages)))
    a, _ = setup(cfg, s, tmp_path)
    out = a.series("x/y", "k8s_container", aligner="ALIGN_MEAN",
                   group_by=["resource.label.pod_name"])
    assert out == {("a",): 1.0, ("b",): 2.0}


def test_cluster_resources_history(cfg, tmp_path):
    from .fake_cluster import monitoring

    def pt(minute, value):
        return {"interval": {"endTime": f"2026-12-18T10:0{minute}:00Z"},
                "value": {"doubleValue": value}}

    def series(*points):
        return [{"resource": {"labels": {}}, "points": list(points)}]

    s = cluster_session().add("GET", "monitoring.googleapis.com", monitoring({
        # two containers' usage at the same minutes are summed per minute
        "kubernetes.io/container/cpu/core_usage_time": series(pt(2, 1.0), pt(1, 0.5))
        + series(pt(2, 1.0), pt(1, 0.5)),
        "kubernetes.io/container/cpu/limit_cores": series(pt(1, 4.0), pt(2, 4.0)),
        "kubernetes.io/node/cpu/allocatable_cores": series(pt(2, 3.0)),
        "kubernetes.io/container/memory/used_bytes": series(pt(1, 1.0)),
        "kubernetes.io/container/memory/limit_bytes": series(pt(1, 2.0)),
    }))
    res = setup(cfg, s, tmp_path)[0].cluster_resources(60)
    assert [v for _, v in res.cpu.percent_of_limits()] == [25.0, 50.0]  # oldest first
    assert res.cpu.allocatable == 3.0
    assert res.memory.percent_of_limits()[-1][1] == 50.0
    assert res.memory.allocatable is None
    filters = [kw["params"]["filter"] for m, u, kw in s.calls if "timeSeries" in u]
    assert all('cluster_name="prod"' in f for f in filters)
    assert any('memory_type="non-evictable"' in f for f in filters)


def test_pod_history_and_logs(cfg, tmp_path):
    def series(pod, *values):
        return {"resource": {"labels": {"namespace_name": "ls", "pod_name": pod}},
                "points": [{"interval": {"endTime": f"2026-12-18T10:0{i}:00Z"},
                            "value": {"doubleValue": v}} for i, v in enumerate(values)]}

    s = cluster_session().add("GET", "monitoring.googleapis.com", monitoring({
        "kubernetes.io/container/cpu/core_usage_time": [series("a", 0.1, 0.2),
                                                        series("b", 0.3)],
        "kubernetes.io/pod/network/received_bytes_count": [ts({**POD_LABELS, "pod_name": "a"},
                                                               100.0)],
        "logging.googleapis.com/log_entry_count": [
            {**series("a", 10.0, 20.0), "metric": {"labels": {"severity": "INFO"}}},
            {**series("a", 0.5, 0.0), "metric": {"labels": {"severity": "ERROR"}}}],
    }))
    a, _ = setup(cfg, s, tmp_path)
    h = a.pod_history(["ls"], 15)
    assert [v for _, v in h.cpu[("ls", "a")]] == [0.1, 0.2] and h.rx[("ls", "a")] == 100.0
    flt = next(kw["params"]["filter"] for _, u, kw in s.calls if "timeSeries" in u)
    assert 'namespace_name=one_of("ls")' in flt and 'cluster_name="prod"' in flt
    rate = a.log_history(["ls"], 65)
    assert [v for _, v in rate.lines] == [630.0, 1200.0]   # a minute, every severity
    assert [v for _, v in rate.errors] == [30.0, 0.0]


def test_pod_logs_come_from_the_kubernetes_api_not_cloud_logging(cfg, tmp_path):
    # Cloud Logging needed its own role and lagged; pods/log is what the view role has.
    s = cluster_session()
    s.add("GET", f"{K8S}/api/v1/namespaces/ls/pods", (200, {"items": [
        {"metadata": {"name": "a"}, "spec": {"containers": [{"name": "web"}]}}]}))
    r = FakeResponse(200)
    r.text = "2026-12-18T10:00:01Z hello\n"
    s.add("GET", "/pods/a/log", r)
    a, _ = setup(cfg, s, tmp_path)
    logs = a.recent_logs(["ls"], "2026-12-18T10:00:00Z")
    assert logs[0].pod == "a" and logs[0].container == "web" and logs.complete
    assert not any("logging.googleapis.com" in url for _, url, _ in s.calls)
