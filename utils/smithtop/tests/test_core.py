from types import SimpleNamespace

from rich.console import Console

from smithtop.core import CorePanel, render_core
from smithtop.panel import PanelResult

from .conftest import FakeResponse, FakeSession
from .fake_cluster import K8S, NS, kube_api, pod, workload

NOW = 1_800_000_000.0
STACK = {"metadata": {"namespace": "monitoring", "name": "kube-prometheus-stack-prometheus"},
         "spec": {"clusterIP": "10.0.0.5", "ports": [{"name": "http-web", "port": 9090}]}}
PROXY = f"{K8S}/api/v1/namespaces/monitoring/services/kube-prometheus-stack-prometheus:9090/proxy/api/v1/"


def rule(name, severity="warning", alerts=(), health="ok", query="vector(1)"):
    return {"name": name, "query": query, "type": "alerting", "health": health,
            "labels": {"severity": severity, "signal": name.lower()},
            "annotations": {"summary": "{{ $value }} in {{ $labels.namespace }}",
                            "description": f"what to do about {name}"},
            "alerts": list(alerts)}


def alert(state, value, note="rendered text"):
    return {"state": state, "value": value, "labels": {},
            "annotations": {"description": note}}


RULES = {"status": "success", "data": {"groups": [
    {"name": "node.rules", "rules": [rule("NodeDown", "critical", [alert("firing", "1")])]},
    {"name": "langsmith-overview", "rules": [
        rule("LangSmithTargetsDown"),
        rule("LangSmithMetricsMissing", "critical", [alert("firing", "2e+00", "no metrics arrive")]),
    ]},
    {"name": "langsmith-write-path", "rules": [
        rule("LangSmithRunsLost", "critical"),
        rule("LangSmithRedisEvictions", "warning", [alert("firing", "3")]),
        rule("LangSmithQueueBacklog", "warning", [alert("pending", "9")]),
        rule("LangSmithBroken", "warning", health="err"),
    ]}]}}


def panel(tmp_path, session):
    get = kube_api(tmp_path, session).get
    disc = SimpleNamespace(get=lambda: SimpleNamespace(namespaces=[NS]))
    return CorePanel(SimpleNamespace(kube_get=get), disc, clock=lambda: NOW)


def with_prometheus(session, rules=RULES, status=200):
    session.add("GET", f"{K8S}/api/v1/services", lambda m, u, kw: FakeResponse(
        200, {"items": [STACK] if kw["params"]["labelSelector"] ==
              "app=kube-prometheus-stack-prometheus" else []}))
    session.add("GET", PROXY + "rules", (status, rules))
    session.add("GET", PROXY + "query_range", (200, {"status": "success", "data": {"result": [
        {"values": [[NOW - 60, "1"], [NOW, "3"]]}]}}))
    return session


def test_rules_become_rows_in_the_charts_order_and_only_the_charts_groups(tmp_path):
    data = panel(tmp_path, with_prometheus(FakeSession())).fetch()
    assert data.source == "prometheus"
    assert data.note == "6 rules from monitoring/kube-prometheus-stack-prometheus"
    assert [g.name for g in data.groups] == ["overview", "write-path"]  # node.rules is not ours
    overview = {r.name: r for r in data.groups[0].rows}
    assert overview["LangSmithMetricsMissing"].state == "crit"
    assert overview["LangSmithMetricsMissing"].value == "2"
    assert overview["LangSmithMetricsMissing"].hint == "no metrics arrive"  # the alert's rendered text
    assert overview["LangSmithTargetsDown"].state == "ok"
    assert [r.name for r in data.groups[0].rows][0] == "LangSmithMetricsMissing"  # firing first
    write = {r.name: r for r in data.groups[1].rows}
    assert write["LangSmithRedisEvictions"].state == "warn"
    assert write["LangSmithQueueBacklog"].state == "pending"
    assert write["LangSmithRunsLost"].state == "ok"
    assert write["LangSmithBroken"].state == "nodata"      # rule not evaluating is not ok
    assert write["LangSmithRunsLost"].hint == "what to do about LangSmithRunsLost"
    assert write["LangSmithRedisEvictions"].severity == "warning"
    assert write["LangSmithRedisEvictions"].series == [1.0, 3.0]  # the alert's own expression
    assert write["LangSmithRunsLost"].series == []


def test_403_on_the_proxy_falls_back_and_says_what_is_missing(tmp_path):
    s = with_prometheus(FakeSession(), status=403)
    kubernetes_facts(s)
    data = panel(tmp_path, s).fetch()
    assert data.source == "kubernetes"
    assert data.note == "no access: get services/proxy on monitoring/kube-prometheus-stack-prometheus"


def test_no_prometheus_service_falls_back(tmp_path):
    s = FakeSession().add("GET", f"{K8S}/api/v1/services", (200, {"items": []}))
    kubernetes_facts(s)
    data = panel(tmp_path, s).fetch()
    assert (data.source, data.note) == ("kubernetes", "no Prometheus Service found")


def test_prometheus_without_the_charts_rules_falls_back(tmp_path):
    only_node = {"status": "success", "data": {"groups": [{"name": "node.rules", "rules": []}]}}
    s = kubernetes_facts(with_prometheus(FakeSession(), rules=only_node))
    data = panel(tmp_path, s).fetch()
    assert data.source == "kubernetes"
    assert "install the chart's monitoring" in data.note


def kubernetes_facts(s):
    oom = pod("ls-smithdb-0")
    oom["status"]["containerStatuses"][0]["lastState"] = {"terminated": {
        "reason": "OOMKilled", "finishedAt": "2027-01-15T07:59:00Z"}}  # NOW is 2027-01-15T08:00Z
    old = pod("ls-old-0")
    old["status"]["containerStatuses"][0]["lastState"] = {"terminated": {
        "reason": "OOMKilled", "finishedAt": "2027-01-15T06:00:00Z"}}
    pods = [oom, old, pod("ls-platform-backend-1", waiting="CrashLoopBackOff", ready=False),
            pod("ls-web-1", waiting="ImagePullBackOff", ready=False)]
    s.add("GET", f"{K8S}/api/v1/namespaces/{NS}/pods", (200, {"items": pods}))
    s.add("GET", f"{K8S}/apis/apps/v1/namespaces/{NS}/deployments", (200, {"items": []}))
    s.add("GET", f"{K8S}/apis/apps/v1/namespaces/{NS}/statefulsets", (200, {"items": [
        workload("ls-postgres", ["postgres:16"], replicas=1, ready=0)]}))
    s.add("GET", f"{K8S}/apis/autoscaling/v2/namespaces/{NS}/horizontalpodautoscalers",
          (200, {"items": [{"metadata": {"name": "ls-backend"},
                            "spec": {"scaleTargetRef": {"name": "ls-backend"}, "maxReplicas": 3},
                            "status": {"currentReplicas": 3, "desiredReplicas": 3}}]}))
    s.add("GET", f"{K8S}/api/v1/namespaces/{NS}/events", (200, {"items": []}))
    return s


def test_fallback_rows_come_from_kubernetes_facts(tmp_path):
    s = kubernetes_facts(FakeSession().add("GET", f"{K8S}/api/v1/services", (200, {"items": []})))
    data = CorePanel(SimpleNamespace(kube_get=kube_api(tmp_path, s).get),
                     SimpleNamespace(get=lambda: SimpleNamespace(namespaces=[NS])),
                     clock=lambda: NOW).fetch()
    rows = {r.name: r for g in data.groups for r in g.rows}
    assert rows["OOMKilled"].state == "crit" and rows["OOMKilled"].value == "1"
    assert "ls-smithdb-0" in rows["OOMKilled"].hint and "ls-old-0" not in rows["OOMKilled"].hint
    assert rows["CrashLoopBackOff"].state == "crit"
    assert rows["ImagePullBackOff"].state == "crit"
    assert rows["platform-backend crashing"].state == "crit"
    assert "licence" in rows["platform-backend crashing"].hint
    assert rows["StatefulSet with no ready pod"].hint.startswith("ls-postgres")
    assert rows["HPA at max replicas"].state == "warn"
    assert rows["queues, ingestion, SmithDB, stores"].state == "nodata"
    assert "ok" not in {r.state for r in data.groups[-1].rows}


def test_a_clean_cluster_is_ok_but_the_unread_signals_stay_no_data(tmp_path):
    s = FakeSession().add("GET", f"{K8S}/api/v1/services", (200, {"items": []}))
    s.add("GET", f"{K8S}/api/v1/namespaces/{NS}/pods", (200, {"items": [pod("ls-a")]}))
    s.add("GET", f"{K8S}/apis/apps/v1/namespaces/{NS}/deployments", (200, {"items": []}))
    s.add("GET", f"{K8S}/apis/apps/v1/namespaces/{NS}/statefulsets", (200, {"items": []}))
    s.add("GET", f"{K8S}/apis/autoscaling/v2/namespaces/{NS}/horizontalpodautoscalers",
          (200, {"items": []}))
    data = panel(tmp_path, s).fetch()
    assert data.counts["ok"] == 6 and data.counts["nodata"] == 1
    text = _draw(data, 100, 30)
    assert "not read" in text and "? " in text


def _draw(data, width, height):
    console = Console(width=width, record=True, force_terminal=False, height=height)
    console.print(render_core({"core": PanelResult("ok", data=data)}, width, height))
    return console.export_text()


def test_render_leads_with_the_verdict_and_folds_ok_groups_when_short(tmp_path):
    data = panel(tmp_path, with_prometheus(FakeSession())).fetch()
    tall = _draw(data, 200, 55)
    assert tall.splitlines()[0].startswith("✖ 2 firing · ◐ 1 pending")
    assert "6 rules from monitoring/kube-prometheus-stack-prometheus" in tall.splitlines()[0]
    assert "OVERVIEW" in tall and "TargetsDown" in tall and "no metrics arrive" in tall
    data.groups[0].rows = [r for r in data.groups[0].rows if r.state == "ok"]
    short = _draw(data, 100, 10)
    assert "● overview: 1 ok" in short and "OVERVIEW" not in short
    assert "WRITE PATH" in short  # a group with something to say is never folded
    assert len(_draw(data, 100, 30).splitlines()[0]) <= 100


def test_a_panel_error_shows_its_status():
    out = render_core({"core": PanelResult("no access", message="no access: get services/proxy")},
                      100, 30)
    text = Console(width=100, record=True, force_terminal=False)
    text.print(out)
    assert "NO ACCESS" in text.export_text()
