"""Rollouts: workloads moving to a new revision, grouped by their Helm release.

A `helm upgrade` that changes resources, images or config gives every affected
Deployment a new ReplicaSet (and every StatefulSet a new revision). For a few
minutes, old pods are killed, new ones are pending, pulling or failing their
startup probes, and pods may wait for a node. Seen pod by pod, that looks like
a crash. These helpers say what is actually happening: which release rolled,
which chart it moved to, when, how far along it is, and which pods are the
old revision going away or the new one starting.

Helm keeps its own release history in Secrets, which smithtop never reads, so
releases are known from the labels Helm writes on each workload.
"""

from __future__ import annotations

from dataclasses import dataclass, field

from . import fmt
from .cloud.base import PodInfo, WorkloadInfo

GAP = 600  # workloads that start rolling within this many seconds are one rollout


@dataclass
class Rollout:
    release: str                 # "" when the workloads aren't from a Helm release
    started: float               # epoch seconds
    workloads: list[WorkloadInfo] = field(default_factory=list)

    @property
    def rolling(self) -> list[WorkloadInfo]:
        return [w for w in self.workloads if w.rolling]

    @property
    def done(self) -> bool:
        return not self.rolling

    def _common(self, attr: str) -> str:
        values = [getattr(w, attr) for w in self.workloads if getattr(w, attr)]
        return max(set(values), key=values.count) if values else ""

    @property
    def chart(self) -> str:
        return self._common("chart")

    @property
    def app_version(self) -> str:
        return self._common("app_version")


def _started(w: WorkloadInfo) -> float | None:
    t = fmt.parse_time(w.started)
    return t.timestamp() if t else None


def rollouts(workloads: list[WorkloadInfo], now: float, window: float = 3600) -> list[Rollout]:
    """Rollouts that started in the last `window` seconds, newest first.

    A workload counts when its current revision was created in the window, or
    when it is rolling now (whenever that began)."""
    by_release: dict[str, list[tuple[float, WorkloadInfo]]] = {}
    for w in workloads:
        t = _started(w)
        if t is not None and now - t <= window:
            by_release.setdefault(w.release, []).append((t, w))
        elif w.rolling:
            by_release.setdefault(w.release, []).append((t or now, w))
    out: list[Rollout] = []
    for release, items in by_release.items():
        items.sort(key=lambda x: x[0])
        current: Rollout | None = None
        last = 0.0
        for t, w in items:
            if current is None or t - last > GAP:
                current = Rollout(release, t)
                out.append(current)
            current.workloads.append(w)
            last = t
    out.sort(key=lambda r: r.started, reverse=True)
    return out


def pod_roles(pods: list[PodInfo], workloads: list[WorkloadInfo]) -> dict[tuple[str, str], str]:
    """For each pod of a rolling workload: "old" (the revision being replaced)
    or "new" (the revision taking over)."""
    deployments = {(w.namespace, w.name): w for w in workloads
                   if w.kind == "Deployment" and w.rolling}
    sets = {(w.namespace, w.name): w for w in workloads
            if w.kind == "StatefulSet" and w.rolling}
    roles: dict[tuple[str, str], str] = {}
    for p in pods:
        if not p.owner:
            continue
        key = (p.namespace, p.name)
        w = deployments.get((p.namespace, p.owner.rsplit("-", 1)[0]))
        if w and w.current:
            roles[key] = "new" if p.owner == w.current else "old"
            continue
        w = sets.get((p.namespace, p.owner))
        if w:
            rev = p.labels.get("controller-revision-hash", "")
            roles[key] = "old" if rev and rev == w.stale_revision else "new"
    return roles


def describe(r: Rollout) -> str:
    """The release and the chart it is on: "helm langsmith 0.18.28". The chart
    is the one deployed now, not necessarily a new one: a values-only upgrade
    (a resize, say) rolls pods without changing it."""
    if not r.release:
        return "workloads"
    chart = r.chart
    if chart.startswith(f"{r.release}-"):
        chart = chart[len(r.release) + 1:]
    return f"helm {r.release} {chart}".rstrip()
