import base64
from datetime import UTC, datetime

import pytest

from smithtop.cloud.kubeconfig import KubeCredentials, load
from smithtop.cloud.openshift import OpenShiftAdapter
from smithtop.config import Config
from smithtop.errors import NoAccess, NotAvailable, NotConfigured
from smithtop.kube import list_workloads

from .conftest import FakeResponse, FakeSession

TOKEN = "sha256~test-token-do-not-print"
SERVER = "https://api.okd.example.test:6443"
NOW = datetime(2026, 12, 18, 15, 0, tzinfo=UTC)


def kubeconfig(tmp_path, user: str) -> str:
    ca = base64.b64encode(b"-----BEGIN CERTIFICATE-----\n").decode()
    path = tmp_path / "kubeconfig"
    path.write_text(f"""
clusters:
- name: gke
  cluster: {{server: https://203.0.113.23}}
- name: okd
  cluster: {{server: {SERVER}, certificate-authority-data: {ca}}}
contexts:
- name: gke-ctx
  context: {{cluster: gke, user: someone}}
- name: okd-ctx
  context: {{cluster: okd, user: reader}}
users:
- name: someone
  user: {{token: other}}
- name: reader
  user: {user}
""")
    return str(path)


def test_the_context_for_the_endpoint_is_chosen(tmp_path):
    creds = load("api.okd.example.test:6443", kubeconfig(tmp_path, f"{{token: {TOKEN}}}"))
    assert (creds.context, creds.token, creds.server) == ("okd-ctx", TOKEN, SERVER)
    assert open(creds.verify).read().startswith("-----BEGIN CERTIFICATE")  # CA data to a file
    assert TOKEN not in repr(creds)
    assert load("api.okd.example.test", kubeconfig(tmp_path, f"{{token: {TOKEN}}}")).token


@pytest.mark.parametrize("user,match", [
    ("{exec: {command: oc}}", "plugin"),
    ("{}", "no token or client certificate"),
])
def test_unusable_credentials_say_why(tmp_path, user, match):
    with pytest.raises(NotConfigured, match=match):
        load("api.okd.example.test:6443", kubeconfig(tmp_path, user))


def test_no_context_for_the_endpoint(tmp_path):
    with pytest.raises(NotConfigured, match="no context"):
        load("api.other.test:6443", kubeconfig(tmp_path, f"{{token: {TOKEN}}}"))


def adapter(session, token=TOKEN):
    cfg = Config(cloud="openshift", cluster_endpoint="api.okd.example.test:6443")
    creds = KubeCredentials(server=SERVER, context="okd", user="reader", verify=True, token=token)
    return OpenShiftAdapter(cfg, credentials=creds, session=session, now=lambda: NOW)


def prometheus(session, results_by_query):
    session.add("GET", "/routes/thanos-querier",
                (200, {"spec": {"host": "thanos-querier-openshift-monitoring.apps.okd.test"}}))

    def answer(method, url, kw):
        query = kw["params"]["query"]
        for fragment, result in results_by_query.items():
            if fragment in query:
                return FakeResponse(200, {"status": "success", "data": {"result": result}})
        return FakeResponse(200, {"status": "success", "data": {"result": []}})
    session.add("GET", "thanos-querier-openshift-monitoring.apps.okd.test/api/v1/", answer)
    return session


def test_cluster_charts_come_from_prometheus():
    t0 = NOW.timestamp() - 120
    usage = [{"metric": {}, "values": [[t0, "1.5"], [t0 + 60, "2.0"], [t0 + 120, "NaN"]]}]
    s = prometheus(FakeSession(), {
        "container_cpu_usage_seconds_total": usage,
        'kube_node_status_allocatable{resource="cpu"}': [{"metric": {}, "value": [t0, "12"]}],
    })
    res = adapter(s).cluster_resources(10)
    assert res.cpu.usage == [("2026-12-18T14:58:00Z", 1.5), ("2026-12-18T14:59:00Z", 2.0)]
    assert res.cpu.allocatable == 12.0
    prom_calls = [kw for _, url, kw in s.calls if "/api/v1/" in url]
    assert prom_calls and all("thanos" in url for _, url, _ in s.calls if "/api/v1/q" in url)


def test_pod_history_is_keyed_by_namespace_and_pod():
    t0 = NOW.timestamp() - 60
    s = prometheus(FakeSession(), {
        "container_cpu_usage_seconds_total": [
            {"metric": {"namespace": "langsmith", "pod": "backend-1"}, "values": [[t0, "0.25"]]}],
        "container_network_receive": [
            {"metric": {"namespace": "langsmith", "pod": "backend-1"}, "value": [t0, "2048"]}],
    })
    h = adapter(s).pod_history(["langsmith"], 15)
    assert h.cpu[("langsmith", "backend-1")] == [("2026-12-18T14:59:00Z", 0.25)]
    assert h.rx[("langsmith", "backend-1")] == 2048.0


def test_prometheus_needs_a_token():
    with pytest.raises(NoAccess, match="bearer tokens"):
        adapter(prometheus(FakeSession(), {}), token=None).cluster_resources(10)


def test_pod_logs_become_log_entries():
    s = FakeSession()
    s.add("GET", "/namespaces/langsmith/pods", (200, {"items": [
        {"metadata": {"name": "backend-1"}, "spec": {"containers": [{"name": "app"}]}}]}))

    def logs(method, url, kw):
        r = FakeResponse(200)
        r.text = ('2026-12-18T14:59:01.123456789Z {"level": "info", "msg": "GET /ok 200"}\n'
                  "2026-12-18T14:59:02.5Z plain line\n")
        return r
    s.add("GET", "/pods/backend-1/log", logs)
    batch = adapter(s).recent_logs(["langsmith"], "2026-12-18T14:58:00Z")
    assert [e.time for e in batch] == ["2026-12-18T14:59:02.500000Z", "2026-12-18T14:59:01.123456Z"]
    assert batch[1].json == {"level": "info", "msg": "GET /ok 200"} and batch[0].text == "plain line"
    assert batch.complete
    log_call = next(kw for _, url, kw in s.calls if url.endswith("/log"))
    assert log_call["params"]["sinceTime"] == "2026-12-18T14:58:00Z"


def test_kube_reads_go_to_the_api_server_and_the_rest_report_unavailable():
    s = FakeSession()
    s.add("GET", "/apis/apps/v1/namespaces/langsmith/deployments", (200, {"items": []}))
    s.add("GET", "/apis/apps/v1/namespaces/langsmith/statefulsets", (200, {"items": []}))
    a = adapter(s)
    assert list_workloads(a.kube_get, ["langsmith"]) == []
    assert s.calls[0][1].startswith(SERVER)
    with pytest.raises(NotAvailable):
        a.log_history(["langsmith"])
    assert a.bucket_metrics([]) == {}
