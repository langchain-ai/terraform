from datetime import UTC, datetime

from rich.console import Console

from smithtop.charts import TimeChart
from smithtop.cloud.base import PodInfo
from smithtop.glance import pod_lines, summary_lines
from smithtop.kube import list_workloads
from smithtop.panel import PanelResult
from smithtop.rollout import pod_roles, rollouts

NOW = 1_800_000_000.0
NS = "langsmith"
HELM = {"labels": {"app.kubernetes.io/managed-by": "Helm", "app.kubernetes.io/instance": "langsmith",
                   "helm.sh/chart": "langsmith-0.18.28", "app.kubernetes.io/version": "0.18.1"},
        "annotations": {"meta.helm.sh/release-name": "langsmith"}}


def iso(t: float) -> str:
    return datetime.fromtimestamp(t, UTC).strftime("%Y-%m-%dT%H:%M:%SZ")


def deployment(name, revision, generation=2, observed=2, replicas=3, updated=3, ready=3):
    meta = {"name": name, "generation": generation, "labels": HELM["labels"],
            "annotations": {**HELM["annotations"], "deployment.kubernetes.io/revision": revision}}
    return {"metadata": meta, "spec": {"replicas": replicas},
            "status": {"observedGeneration": observed, "updatedReplicas": updated,
                       "readyReplicas": ready, "availableReplicas": ready}}


def replica_set(name, owner, revision, created):
    return {"metadata": {"name": name, "creationTimestamp": iso(created),
                         "ownerReferences": [{"name": owner}],
                         "annotations": {"deployment.kubernetes.io/revision": revision}}}


def cluster():
    data = {
        f"/apis/apps/v1/namespaces/{NS}/deployments": [
            deployment("langsmith-backend", "8", replicas=3, updated=1, ready=2),  # rolling
            deployment("langsmith-queue", "5")],                                    # rolled
        f"/apis/apps/v1/namespaces/{NS}/statefulsets": [],
        f"/apis/apps/v1/namespaces/{NS}/replicasets": [
            replica_set("langsmith-backend-new11", "langsmith-backend", "8", NOW - 120),
            replica_set("langsmith-backend-old22", "langsmith-backend", "7", NOW - 86400),
            replica_set("langsmith-queue-new33", "langsmith-queue", "5", NOW - 100)],
    }
    return lambda path, what, params=None: {"items": data[path]}


def pod(name, owner, ready=True, reason=""):
    return PodInfo(name=name, namespace=NS, phase="Running", ready=1 if ready else 0,
                   containers=1, restarts=0, reason=reason, owner=owner)


def test_workloads_carry_their_release_revision_and_when_it_began():
    by_name = {w.name: w for w in list_workloads(cluster(), [NS])}
    backend = by_name["langsmith-backend"]
    assert (backend.release, backend.chart, backend.current) == \
        ("langsmith", "langsmith-0.18.28", "langsmith-backend-new11")
    assert backend.started == iso(NOW - 120) and backend.rolling
    assert not by_name["langsmith-queue"].rolling


def test_a_helm_upgrade_is_one_rollout_and_its_pods_are_old_or_new():
    workloads = list_workloads(cluster(), [NS])
    (ro,) = rollouts(workloads, NOW)
    assert ro.release == "langsmith" and ro.chart == "langsmith-0.18.28"
    assert ro.started == NOW - 120 and [w.name for w in ro.rolling] == ["langsmith-backend"]
    pods = [pod("langsmith-backend-old22-aaaaa", "langsmith-backend-old22"),
            pod("langsmith-backend-new11-bbbbb", "langsmith-backend-new11", ready=False,
                reason="ContainerCreating"),
            pod("langsmith-queue-new33-ccccc", "langsmith-queue-new33")]
    roles = pod_roles(pods, workloads)
    assert roles == {(NS, "langsmith-backend-old22-aaaaa"): "old",
                     (NS, "langsmith-backend-new11-bbbbb"): "new"}  # queue is done rolling

    results = {"k8s_workloads": PanelResult("ok", workloads),
               "k8s_pods": PanelResult("ok", {"pods": pods})}
    status = "\n".join(t.plain for t in summary_lines(results, NOW))
    assert "0 failing · 2 in rollout" in status          # not counted as crashes
    assert "helm langsmith 0.18.28 · 1/2 updated · 2m ago" in status
    _, lines = pod_lines(pods, None, None, NOW, 250, roles=roles)
    text = "\n".join(line.plain for line in lines)
    assert "old revision, being replaced" in text and "new revision starting (ContainerCreating)" in text


def test_charts_mark_when_a_rollout_began():
    series = [(NOW - 600 + i * 60, 10.0) for i in range(11)]
    c = Console(record=True, width=45, color_system=None)
    c.print(TimeChart(series, now=NOW, span=600, full=100, height=4, marks=[NOW - 300]))
    rows = c.export_text().splitlines()
    assert sum("┊" in r for r in rows) >= 2
    assert len({r.index("┊") for r in rows if "┊" in r}) == 1  # one column, top to bottom
