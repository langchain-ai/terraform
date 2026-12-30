from datetime import UTC, datetime

from rich.console import Console

from smithtop.charts import TimeChart
from smithtop.cloud.base import PodInfo, WorkloadInfo, starting
from smithtop.glance import _workload_lines, summary_lines
from smithtop.kube import list_autoscaling
from smithtop.panel import PanelResult
from smithtop.theme import MARK_ROLLOUT, MARK_SCALE

NOW = 1_800_000_000.0
NS = "langsmith"


def iso(t: float) -> str:
    return datetime.fromtimestamp(t, UTC).strftime("%Y-%m-%dT%H:%M:%SZ")


def pod(name, age=30.0, ready=False, phase="Running", reason="", restarts=0):
    return PodInfo(name=name, namespace=NS, phase=phase, ready=1 if ready else 0, containers=1,
                   restarts=restarts, reason=reason, created=iso(NOW - age))


def test_a_young_pod_on_its_way_up_is_starting_not_failing():
    assert starting(pod("a"), NOW)                                     # not ready yet, 30s old
    assert starting(pod("b", phase="Pending", reason="ContainerCreating"), NOW)
    assert not starting(pod("c", ready=True), NOW)                     # already up
    assert not starting(pod("d", age=600), NOW)                        # too long to be starting
    assert not starting(pod("e", reason="ImagePullBackOff"), NOW)      # something went wrong
    assert not starting(pod("f", restarts=1), NOW)                     # crashed once already

    results = {"k8s_pods": PanelResult("ok", {"pods": [pod("new"), pod("old", ready=True),
                                                       pod("bad", reason="CrashLoopBackOff")]})}
    status = "\n".join(t.plain for t in summary_lines(results, NOW))
    assert "1 failing · 1 starting" in status


def autoscaling_cluster():
    hpa = {"metadata": {"name": "langsmith-platform-backend"},
           "spec": {"minReplicas": 1, "maxReplicas": 3,
                    "scaleTargetRef": {"kind": "Deployment", "name": "langsmith-platform-backend"},
                    "metrics": [{"type": "Resource", "resource": {
                        "name": "cpu", "target": {"averageUtilization": 50}}}]},
           "status": {"currentReplicas": 2, "desiredReplicas": 2, "currentMetrics": [
               {"type": "Resource", "resource": {"name": "cpu",
                                                 "current": {"averageUtilization": 31}}}]}}
    rescale = {"involvedObject": {"kind": "HorizontalPodAutoscaler",
                                  "name": "langsmith-platform-backend"},
               "lastTimestamp": iso(NOW - 300), "count": 1,
               "message": "New size: 2; reason: cpu resource utilization "
                          "(percentage of request) above target"}
    scaled = {"involvedObject": {"kind": "Deployment", "name": "langsmith-platform-backend"},
              "lastTimestamp": iso(NOW - 300),
              "message": "Scaled up replica set langsmith-platform-backend-689f9fc6b8 from 1 to 2"}
    events = {"reason=SuccessfulRescale": [rescale], "reason=ScalingReplicaSet": [scaled]}

    def get(path, what, params=None):
        if path.endswith("horizontalpodautoscalers"):
            return {"items": [hpa]}
        return {"items": events[params["fieldSelector"]]}
    return get


def test_autoscaler_changes_are_read_with_the_size_they_came_from():
    scalers, scalings = list_autoscaling(autoscaling_cluster(), [NS])
    [a] = scalers
    assert (a.target, a.min, a.max, a.current, a.metrics) == (
        "langsmith-platform-backend", 1, 3, 2, "cpu 31%/50%")
    [s] = scalings
    assert (s.target, s.before, s.to, s.reason, s.up) == (
        "langsmith-platform-backend", 1, 2, "cpu above target", True)
    assert s.time == NOW - 300


def test_a_scaling_explains_its_new_pod_in_the_summary_and_charts():
    scalers, scalings = list_autoscaling(autoscaling_cluster(), [NS])
    results = {"k8s_scaling": PanelResult("ok", {"autoscalers": scalers, "scalings": scalings})}
    status = "\n".join(t.plain for t in summary_lines(results, NOW))
    assert "scaled  platform-backend 1→2 · cpu above target · 5m ago ┊" in status

    short = WorkloadInfo(kind="Deployment", name="langsmith-platform-backend", namespace=NS,
                         desired=2, ready=1, updated=2, available=1)
    [line, *_] = _workload_lines([short], scalings, NOW)
    assert line.plain == "⇡ langsmith-platform-backend 1/2 scaling up"
    [line, *_] = _workload_lines([short], [], NOW)                     # no scaling to explain it
    assert line.plain.startswith("✖")

    series = [(NOW - 600 + i * 60, 10.0) for i in range(11)]
    chart = TimeChart(series, now=NOW, span=600, full=100, height=4,
                      marks=[(NOW - 300, MARK_SCALE), NOW - 120])
    c = Console(width=45)
    colors = {seg.style.color.name for seg in c.render(chart)
               if seg.text == "┊" and seg.style and seg.style.color}
    assert colors == {MARK_SCALE.lower(), MARK_ROLLOUT.lower()}   # a scaling, and a rollout, each in its color
