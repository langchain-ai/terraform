"""Container logs read straight from the Kubernetes API (pods/log), for clusters
whose cloud keeps no searchable log store smithtop can ask."""

from __future__ import annotations

import hashlib
import json
from collections.abc import Callable
from concurrent.futures import ThreadPoolExecutor
from typing import Any

from .base import LogBatch, LogEntry

KubeGet = Callable[..., dict[str, Any]]
KubeText = Callable[[str, str, dict], str]


def read(get: KubeGet, text: KubeText, namespaces: list[str], since: str,
         until: str | None = None, pages: int = 3) -> LogBatch:
    """Each running container's lines since `since`, at most 100 × pages of them,
    newest first."""
    tail = 100 * pages
    jobs = []
    for ns in namespaces:
        data = get(f"/api/v1/namespaces/{ns}/pods", "Kubernetes pods list",
                   params={"fieldSelector": "status.phase=Running"})
        for item in data.get("items") or []:
            name = (item.get("metadata") or {}).get("name", "")
            for c in (item.get("spec") or {}).get("containers") or []:
                jobs.append((ns, name, c.get("name", "")))

    def one(job: tuple[str, str, str]) -> tuple[tuple[str, str, str], str]:
        ns, pod, container = job
        return job, text(f"/api/v1/namespaces/{ns}/pods/{pod}/log", "Kubernetes pod logs",
                         {"container": container, "sinceTime": since, "timestamps": "true",
                          "tailLines": tail})

    out = LogBatch()
    with ThreadPoolExecutor(max_workers=8) as pool:
        for (ns, pod, container), body in pool.map(one, jobs):
            lines = body.splitlines()
            if len(lines) >= tail:
                out.complete = False
            for line in lines:
                entry = entry_of(line, ns, pod, container)
                if entry and (until is None or entry.time <= until):
                    out.append(entry)
    out.sort(key=lambda e: e.time, reverse=True)
    return out


def entry_of(line: str, ns: str, pod: str, container: str) -> LogEntry | None:
    """A `kubectl logs --timestamps` line: an RFC 3339 time (to the nanosecond), a
    space, then the line as the container wrote it."""
    stamp, _, text = line.partition(" ")
    if not stamp.endswith("Z") or "T" not in stamp:
        return None
    whole, _, frac = stamp[:-1].partition(".")
    when = f"{whole}.{(frac + '000000')[:6]}Z" if frac else f"{whole}Z"
    payload = None
    if text.startswith("{"):
        try:
            payload = json.loads(text)
        except ValueError:
            payload = None
    digest = hashlib.sha1(f"{pod}/{container}/{stamp}/{text}".encode()).hexdigest()[:16]
    return LogEntry(time=when, namespace=ns, pod=pod, container=container, severity="DEFAULT",
                    text=None if isinstance(payload, dict) else text,
                    json=payload if isinstance(payload, dict) else None, id=digest)
