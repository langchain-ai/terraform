"""Container logs read straight from the Kubernetes API (pods/log), for clusters
whose cloud keeps no searchable log store smithtop can ask."""

from __future__ import annotations

import hashlib
import json
from collections.abc import Callable
from concurrent.futures import ThreadPoolExecutor
from typing import Any

import requests

from ..errors import NotAvailable, PanelFailed, check_status, printable
from .base import LogBatch, LogEntry

KubeGet = Callable[..., dict[str, Any]]
KubeText = Callable[[str, str, dict], str]


class Skipped(Exception):
    """One container whose log the API refuses to give (400: not started yet, or no
    such container; 404: pod gone). Not a failure of the panel."""


def body(send: Callable[[], Any], what: str, secrets: list[str | None]) -> str:
    """One container's log text. 400 and 404 are Skipped, 401 and 403 fail the panel
    (the identity cannot read logs at all), and a 5xx or a transport error is
    PanelFailed, which `read` marks as an incomplete batch and not an empty log."""
    try:
        resp = send()
    except requests.RequestException as e:
        raise PanelFailed(f"{what}: {type(e).__name__}") from None
    if resp.status_code in (400, 404):
        raise Skipped
    check_status(resp, what, secrets)
    # pods/log is text/plain with no charset, so requests decodes it as Latin-1 and the
    # 0x85 byte inside a UTF-8 "…" became a line break.
    return resp.content.decode("utf-8", errors="replace")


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

    def one(job: tuple[str, str, str]) -> tuple[tuple[str, str, str], str | None, bool]:
        ns, pod, container = job
        try:
            return job, text(f"/api/v1/namespaces/{ns}/pods/{pod}/log", "Kubernetes pod logs",
                             {"container": container, "sinceTime": since, "timestamps": "true",
                              "tailLines": tail}), False
        except (Skipped, NotAvailable):
            return job, None, False
        except PanelFailed:
            return job, None, True

    out = LogBatch()
    with ThreadPoolExecutor(max_workers=8) as pool:
        for (ns, pod, container), text_, failed in pool.map(one, jobs):
            if failed:
                out.complete = False
            if text_ is None:
                continue
            lines = text_.splitlines()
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
    text = printable(text)  # a container's output reaches the terminal: no escapes
    if not stamp.endswith("Z") or "T" not in stamp:
        return None
    whole, _, frac = stamp[:-1].partition(".")
    when = f"{whole}.{(frac + '000000')[:6]}Z" if frac else f"{whole}Z"
    payload = None
    if text.startswith("{"):
        try:
            payload = printable(json.loads(text))  # "\u001b" decodes to ESC
        except ValueError:
            payload = None
    digest = hashlib.sha1(f"{pod}/{container}/{stamp}/{text}".encode()).hexdigest()[:16]
    return LogEntry(time=when, namespace=ns, pod=pod, container=container, severity="DEFAULT",
                    text=None if isinstance(payload, dict) else text,
                    json=payload if isinstance(payload, dict) else None, id=digest)
