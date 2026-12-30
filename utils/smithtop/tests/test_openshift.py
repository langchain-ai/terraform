import base64
from datetime import UTC, datetime

import pytest

from smithtop.cloud.openshift import OpenShiftAdapter
from smithtop.config import Config
from smithtop.errors import NoAccess, NotAvailable
from smithtop.kube import list_workloads

from .conftest import FakeResponse, FakeSession
from .fake_cluster import kube_api

TOKEN = "sha256~test-token-do-not-print"
SERVER = "https://api.okd.example.test:6443"
NOW = datetime(2026, 12, 18, 15, 0, tzinfo=UTC)


def adapter(session, tmp_path, token=TOKEN):
    # No token: a client-certificate login, as the installer's kubeconfig has.
    pem = base64.b64encode(b"-----BEGIN CERTIFICATE-----\n").decode()
    user = {"token": token} if token else {"client-certificate-data": pem, "client-key-data": pem}
    api = kube_api(tmp_path, session, server=SERVER, context="okd", user=user)
    return OpenShiftAdapter(Config(cloud="openshift"), api, session=session, now=lambda: NOW)


def route(host, to="thanos-querier", admitted="True", served_host=None):
    """The thanos-querier route as the router leaves it: admitted for its host."""
    return {"spec": {"host": host, "to": {"kind": "Service", "name": to}},
            "status": {"ingress": [{"host": served_host or host, "routerName": "default",
                                    "conditions": [{"type": "Admitted", "status": admitted}]}]}}


def prometheus(session, results_by_query, host="thanos-querier-openshift-monitoring.apps.okd.test"):
    session.add("GET", "/ingresses/cluster", (200, {"spec": {"domain": "apps.okd.test"}}))
    session.add("GET", "/routes/thanos-querier", (200, route(host)))

    def answer(method, url, kw):
        query = kw["params"]["query"]
        for fragment, result in results_by_query.items():
            if fragment in query:
                return FakeResponse(200, {"status": "success", "data": {"result": result}})
        return FakeResponse(200, {"status": "success", "data": {"result": []}})
    session.add("GET", "thanos-querier-openshift-monitoring.apps.okd.test/api/v1/", answer)
    return session


def test_cluster_charts_come_from_prometheus(tmp_path):
    t0 = NOW.timestamp() - 120
    usage = [{"metric": {}, "values": [[t0, "1.5"], [t0 + 60, "2.0"], [t0 + 120, "NaN"]]}]
    s = prometheus(FakeSession(), {
        "container_cpu_usage_seconds_total": usage,
        'kube_node_status_allocatable{resource="cpu"}': [{"metric": {}, "value": [t0, "12"]}],
    })
    res = adapter(s, tmp_path).cluster_resources(10)
    assert res.cpu.usage == [("2026-12-18T14:58:00Z", 1.5), ("2026-12-18T14:59:00Z", 2.0)]
    assert res.cpu.allocatable == 12.0
    prom_calls = [kw for _, url, kw in s.calls if "/api/v1/" in url]
    assert prom_calls and all("thanos" in url for _, url, _ in s.calls if "/api/v1/q" in url)


def test_pod_history_is_keyed_by_namespace_and_pod(tmp_path):
    t0 = NOW.timestamp() - 60
    s = prometheus(FakeSession(), {
        "container_cpu_usage_seconds_total": [
            {"metric": {"namespace": "langsmith", "pod": "backend-1"}, "values": [[t0, "0.25"]]}],
        "container_network_receive": [
            {"metric": {"namespace": "langsmith", "pod": "backend-1"}, "value": [t0, "2048"]}],
    })
    h = adapter(s, tmp_path).pod_history(["langsmith"], 15)
    assert h.cpu[("langsmith", "backend-1")] == [("2026-12-18T14:59:00Z", 0.25)]
    assert h.rx[("langsmith", "backend-1")] == 2048.0


def test_prometheus_needs_a_token(tmp_path):
    with pytest.raises(NoAccess, match="bearer tokens"):
        adapter(prometheus(FakeSession(), {}), tmp_path, token=None).cluster_resources(10)


def test_prometheus_refuses_a_context_that_impersonates(tmp_path):
    s = prometheus(FakeSession(), {})
    api = kube_api(tmp_path, s, server=SERVER, context="okd", user={"token": TOKEN, "as": "reader"})
    a = OpenShiftAdapter(Config(cloud="openshift"), api, session=s, now=lambda: NOW)
    with pytest.raises(NotAvailable, match="impersonates"):
        a.cluster_resources(10)
    assert not any("thanos-querier-openshift" in url for _, url, _ in s.calls)


def test_the_token_goes_only_to_a_route_under_the_clusters_apps_domain(tmp_path):
    s = prometheus(FakeSession(), {}, host="thanos-querier.apps.okd.test.evil.example")
    a = adapter(s, tmp_path)
    with pytest.raises(NotAvailable, match="not under the cluster's apps domain"):
        a.prometheus().run("query", "up")
    assert not any("evil.example" in url for _, url, _ in s.calls)


@pytest.mark.parametrize("served, why", [
    (route("evil.apps.okd.test", admitted="False"), "not admitted by the router"),
    (route("evil.apps.okd.test", served_host="thanos.apps.okd.test"), "not admitted by the router"),
    ({"spec": {"host": "evil.apps.okd.test", "to": {"kind": "Service", "name": "thanos-querier"}}},
     "not admitted by the router"),
    (route("evil.apps.okd.test", to="mine"), "does not point at the thanos-querier Service"),
])
def test_the_token_goes_only_to_a_host_the_router_serves_from_thanos_querier(tmp_path, served,
                                                                              why):
    # A host in the apps domain claimed first by another namespace's route is served there:
    # the router marks this route HostAlreadyClaimed (Admitted False).
    s = prometheus(FakeSession(), {})
    s.add("GET", "/routes/thanos-querier", (200, served))
    with pytest.raises(NotAvailable, match=why):
        adapter(s, tmp_path).prometheus().run("query", "up")
    assert not any("evil.apps" in url for _, url, _ in s.calls)


def test_without_the_ingress_config_the_api_servers_domain_is_used(tmp_path):
    s = prometheus(FakeSession(), {}, host="thanos-querier.apps.okd.example.test")
    s.add("GET", "/ingresses/cluster", (403, {}))
    assert adapter(s, tmp_path)._prometheus_url() == "https://thanos-querier.apps.okd.example.test"


def test_pod_logs_become_log_entries(tmp_path):
    s = FakeSession()
    s.add("GET", "/namespaces/langsmith/pods", (200, {"items": [
        {"metadata": {"name": "backend-1"}, "spec": {"containers": [{"name": "app"}]}}]}))

    def logs(method, url, kw):
        r = FakeResponse(200)
        r.text = ('2026-12-18T14:59:01.123456789Z {"level": "info", "msg": "GET /ok 200"}\n'
                  "2026-12-18T14:59:02.5Z plain line\n")
        return r
    s.add("GET", "/pods/backend-1/log", logs)
    batch = adapter(s, tmp_path).recent_logs(["langsmith"], "2026-12-18T14:58:00Z")
    assert [e.time for e in batch] == ["2026-12-18T14:59:02.500000Z", "2026-12-18T14:59:01.123456Z"]
    assert batch[1].json == {"level": "info", "msg": "GET /ok 200"} and batch[0].text == "plain line"
    assert batch.complete
    log_call = next(kw for _, url, kw in s.calls if url.endswith("/log"))
    assert log_call["params"]["sinceTime"] == "2026-12-18T14:58:00Z"


def test_kube_reads_go_to_the_api_server_and_the_rest_report_unavailable(tmp_path):
    s = FakeSession()
    s.add("GET", "/apis/apps/v1/namespaces/langsmith/deployments", (200, {"items": []}))
    s.add("GET", "/apis/apps/v1/namespaces/langsmith/statefulsets", (200, {"items": []}))
    a = adapter(s, tmp_path)
    assert list_workloads(a.kube_get, ["langsmith"]) == []
    assert s.calls[0][1].startswith(SERVER)
    with pytest.raises(NotAvailable):
        a.log_history(["langsmith"])
    assert a.bucket_metrics([]) == {}


def test_a_401_says_the_token_expired(tmp_path):
    s = FakeSession().add("GET", "/api/v1/pods", (401, {"message": "Unauthorized"}))
    with pytest.raises(NoAccess, match="oc login"):
        adapter(s, tmp_path).kube_get("/api/v1/pods", "pods")
    s = FakeSession().add("GET", "/api/v1/pods", (403, {"message": "forbidden"}))
    with pytest.raises(NoAccess) as e:
        adapter(s, tmp_path).kube_get("/api/v1/pods", "pods")
    assert "oc login" not in str(e.value)


def test_one_container_refused_a_log_does_not_lose_the_rest(tmp_path):
    s = FakeSession()
    s.add("GET", "/namespaces/langsmith/pods", (200, {"items": [
        {"metadata": {"name": "backend-1"},
         "spec": {"containers": [{"name": "app"}, {"name": "sidecar"}]}}]}))

    def logs(method, url, kw):
        if kw["params"]["container"] == "sidecar":
            return FakeResponse(400, {"message": "container not started"})
        r = FakeResponse(200)
        r.text = "2026-12-18T14:59:02Z plain line\n"
        return r
    s.add("GET", "/pods/backend-1/log", logs)
    batch = adapter(s, tmp_path).recent_logs(["langsmith"], "2026-12-18T14:58:00Z")
    assert len(batch) == 1 and batch.complete


def test_a_401_from_prometheus_says_the_token_expired(tmp_path):
    s = prometheus(FakeSession(), {}).add("GET", "thanos-querier-openshift-monitoring", (401, {}))
    with pytest.raises(NoAccess, match="oc login"):
        adapter(s, tmp_path).cluster_resources(10)
