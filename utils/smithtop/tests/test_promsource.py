from datetime import UTC, datetime

from smithtop.cloud.kubernetes import KubernetesAdapter
from smithtop.cloud.promsource import PromMetrics

from .conftest import FakeSession
from .fake_cluster import K8S, kube_api

NOW = datetime(2026, 12, 18, 15, 0, tzinfo=UTC)
T0 = NOW.timestamp() - 120


def metrics(answers: dict[str, list]) -> tuple[PromMetrics, list[str]]:
    sent: list[str] = []

    def run(endpoint, expr, **params):
        sent.append(expr)
        for fragment, result in answers.items():
            if fragment in expr:
                return result
        return []
    return PromMetrics(run, lambda: NOW), sent


def test_cluster_charts_read_the_standard_series_and_drop_nan():
    usage = [{"metric": {}, "values": [[T0, "1.5"], [T0 + 60, "2.0"], [T0 + 120, "NaN"]]}]
    m, sent = metrics({"container_cpu_usage_seconds_total": usage,
                       'kube_node_status_allocatable{resource="cpu"}': [{"metric": {}, "value": [T0, "12"]}]})
    res = m.cluster_resources(10)
    assert res.cpu.usage == [("2026-12-18T14:58:00Z", 1.5), ("2026-12-18T14:59:00Z", 2.0)]
    assert res.cpu.allocatable == 12.0 and res.memory.usage == []
    assert any("kube_pod_container_resource_limits" in q for q in sent)


def test_node_history_is_keyed_by_node_name_through_node_uname_info():
    m, _ = metrics({
        "node_uname_info": [{"metric": {"instance": "10.0.0.5:9100", "nodename": "lab-01"}, "value": [T0, "1"]}],
        "node_cpu_seconds_total": [{"metric": {"instance": "10.0.0.5:9100"}, "values": [[T0, "0.5"]]},
                                   {"metric": {"instance": "10.0.0.9:9100"}, "values": [[T0, "0.1"]]}],
    })
    got = m.node_history(30)
    assert got["lab-01"][0] == [("2026-12-18T14:58:00Z", 0.5)]
    assert "10.0.0.9:9100" in got  # no uname row: the instance stands in


# ------------------------------------------------------ the adapter chooses its source

PROXY = f"{K8S}/api/v1/namespaces/monitoring/services/prom:9090/proxy/api/v1/"
SERVICE = {"metadata": {"namespace": "monitoring", "name": "prom"},
           "spec": {"clusterIP": "10.0.0.5", "ports": [{"name": "web", "port": 9090}]}}


def adapter(tmp_path, session, cfg):
    return KubernetesAdapter(cfg, kube_api(tmp_path, session), clock=lambda: NOW.timestamp())


def cluster(prometheus: bool | int):
    """prometheus: True serves it, False has no Service, 403 refuses the proxy."""
    s = FakeSession()
    s.add("GET", f"{K8S}/api/v1/services", (200, {"items": [SERVICE] if prometheus else []}))
    s.add("GET", f"{K8S}/apis/monitoring.coreos.com/v1/prometheusrules", (404, {}))
    s.add("GET", f"{K8S}/apis/metrics.k8s.io/v1beta1/pods", (200, {"items": []}))
    s.add("GET", f"{K8S}/apis/metrics.k8s.io/v1beta1/nodes", (200, {"items": []}))
    s.add("GET", f"{K8S}/api/v1/pods", (200, {"items": []}))
    s.add("GET", f"{K8S}/api/v1/nodes", (200, {"items": []}))
    if prometheus is True:
        s.add("GET", PROXY, (200, {"status": "success", "data": {"result": [
            {"metric": {}, "values": [[T0, "3.0"]]}]}}))
    elif prometheus:
        s.add("GET", PROXY, (prometheus, {"message": "forbidden"}))
    return s


def test_a_prometheus_it_can_read_gives_history_from_the_first_frame(cfg, tmp_path):
    a = adapter(tmp_path, cluster(True), cfg)
    res = a.cluster_resources(10)
    assert res.cpu.usage == [("2026-12-18T14:58:00Z", 3.0)]
    assert a.metrics_source() == "prometheus monitoring/prom"
    assert "metrics: prometheus monitoring/prom" in a.describe()


def test_without_a_prometheus_it_samples_metrics_server_and_says_so(cfg, tmp_path):
    a = adapter(tmp_path, cluster(False), cfg)
    assert a.metrics_source() == ""            # nothing looked up yet
    a.cluster_resources(10)
    assert a.metrics_source() == "metrics-server, since start"
    assert a.describe().endswith("metrics: metrics-server, since start")


def test_a_login_without_services_proxy_falls_back_to_metrics_server(cfg, tmp_path):
    a = adapter(tmp_path, cluster(403), cfg)
    a.cluster_resources(10)
    assert a.metrics_source() == "metrics-server, since start"


def test_a_query_prometheus_refuses_falls_back_for_that_call_and_keeps_prometheus(cfg, tmp_path):
    s = cluster(True)
    s.add("GET", PROXY, (400, {"message": "bad query"}))
    a = adapter(tmp_path, s, cfg)
    a.cluster_resources(10)
    # The vitals and alerts share the client, so one bad query must not take it away.
    assert a.prometheus() is not None and a.metrics_source().startswith("prometheus")


def test_a_prometheus_out_of_reach_is_not_asked_again_at_once(cfg, tmp_path):
    s = cluster(True)
    s.add("GET", PROXY, (403, {"message": "forbidden"}))
    a = adapter(tmp_path, s, cfg)
    a.cluster_resources(10)
    assert a.metrics_source() == "metrics-server, since start"
    asked = sum("/proxy/" in url for _, url, _ in s.calls)
    a.cluster_resources(10)
    assert sum("/proxy/" in url for _, url, _ in s.calls) == asked


def test_the_lookup_is_cached(cfg, tmp_path):
    s = cluster(True)
    a = adapter(tmp_path, s, cfg)
    a.cluster_resources(10)
    a.pod_usage(["ls"])
    assert sum(url.endswith("/api/v1/services") for _, url, _ in s.calls) == 3  # once per selector


def test_a_prometheus_without_container_series_leaves_pod_usage_to_metrics_server(cfg, tmp_path):
    s = cluster(True)
    s.add("GET", PROXY, (200, {"status": "success", "data": {"result": []}}))
    s.add("GET", f"{K8S}/apis/metrics.k8s.io/v1beta1/pods", (200, {"items": [
        {"metadata": {"namespace": "ls", "name": "backend-0"},
         "containers": [{"usage": {"cpu": "250m", "memory": "1Gi"}}]}]}))
    a = adapter(tmp_path, s, cfg)
    assert ("ls", "backend-0") in a.pod_usage(["ls"])

    assert a.cluster_resources(10).cpu.usage  # metrics-server's sample, not an empty chart
