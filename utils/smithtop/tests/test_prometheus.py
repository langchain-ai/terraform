import pytest

from smithtop.errors import NoAccess, NotAvailable
from smithtop.prometheus import Prometheus, find, proxied

from .conftest import FakeResponse, FakeSession
from .fake_cluster import K8S, kube_api


def svc(ns, name, ports, cluster_ip="10.0.0.5"):
    return {"metadata": {"namespace": ns, "name": name},
            "spec": {"clusterIP": cluster_ip, "ports": ports}}


WEB = [{"name": "http-web", "port": 9090}]
STACK = svc("monitoring", "kube-prometheus-stack-prometheus", WEB)
OPERATED = svc("monitoring", "prometheus-operated", [{"name": "web", "port": 9090}], "None")


def api(tmp_path, session):
    return kube_api(tmp_path, session).get


def route_services(session, by_selector):
    session.add("GET", f"{K8S}/api/v1/services", lambda m, u, kw: FakeResponse(
        200, {"items": by_selector.get(kw["params"]["labelSelector"], [])}))


def test_finds_the_stack_service_over_the_headless_one(tmp_path):
    s = FakeSession()
    route_services(s, {"app=kube-prometheus-stack-prometheus": [STACK],
                       "operated-prometheus=true": [OPERATED]})
    assert find(api(tmp_path, s)) == Prometheus("monitoring", "kube-prometheus-stack-prometheus", 9090)


def test_none_when_no_service_carries_the_labels(tmp_path):
    s = FakeSession()
    route_services(s, {})
    assert find(api(tmp_path, s)) is None


def test_a_service_without_a_web_port_is_skipped(tmp_path):
    s = FakeSession()
    route_services(s, {"app.kubernetes.io/name=prometheus": [
        svc("monitoring", "prometheus-exporter", [{"name": "metrics", "port": 9100}])]})
    assert find(api(tmp_path, s)) is None


def test_several_prometheuses_prefer_the_namespace_with_langsmiths_rules(tmp_path):
    other = svc("team-b", "prometheus", WEB)
    s = FakeSession()
    route_services(s, {"app.kubernetes.io/name=prometheus": [other, STACK]})
    s.add("GET", f"{K8S}/apis/monitoring.coreos.com/v1/prometheusrules", (200, {"items": [
        {"metadata": {"namespace": "monitoring"}, "spec": {"groups": [{"name": "langsmith-stores"}]}},
        {"metadata": {"namespace": "team-b"}, "spec": {"groups": [{"name": "node.rules"}]}}]}))
    assert find(api(tmp_path, s)).namespace == "monitoring"


PROXY = f"{K8S}/api/v1/namespaces/monitoring/services/kube-prometheus-stack-prometheus:9090/proxy/api/v1/"
PROM = Prometheus("monitoring", "kube-prometheus-stack-prometheus", 9090)


def test_rules_read_through_the_services_proxy(tmp_path):
    s = FakeSession().add("GET", PROXY + "rules", (200, {"status": "success",
                                                         "data": {"groups": [{"name": "g"}]}}))
    assert proxied(api(tmp_path, s), PROM).rules() == [{"name": "g"}]
    assert s.calls[-1][2]["params"] == {"type": "alert"}


def test_403_names_the_permission_and_the_service(tmp_path):
    s = FakeSession().add("GET", PROXY, (403, {"message": "forbidden"}))
    with pytest.raises(NoAccess, match=r"get services/proxy on monitoring/kube-prometheus-stack"):
        proxied(api(tmp_path, s), PROM).rules()


@pytest.mark.parametrize("code", [404, 503])
def test_404_and_503_mean_not_available(tmp_path, code):
    s = FakeSession().add("GET", PROXY, (code, {"message": "x"}))
    with pytest.raises(NotAvailable):
        proxied(api(tmp_path, s), PROM).rules()


def test_a_query_sends_the_expression_untouched(tmp_path):
    s = FakeSession().add("GET", PROXY + "query_range",
                          (200, {"status": "success", "data": {"result": [{"values": []}]}}))
    got = proxied(api(tmp_path, s), PROM).run("query_range", "up == 0", start=1, end=2, step=60)
    p = s.calls[-1][2]["params"]
    assert got == [{"values": []}]
    assert p == {"query": "up == 0", "start": 1, "end": 2, "step": 60}
