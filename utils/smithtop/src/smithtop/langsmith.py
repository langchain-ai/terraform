"""LangSmith API client and panels. These are the same on every cloud.

Endpoints and the permission each needs (a workspace Viewer has all of them):

  GET  /api/v1/ok, /api/v1/info              none
  GET  /api/v1/sessions                      projects:read
  POST /api/v1/runs/stats                    runs:read   (always asked with the sessions named)
  POST /api/v2/runs/query                    runs:read   (works without ClickHouse)
  GET  /api/v1/feedback                      feedback:read
  GET  /api/v1/workspaces/current/stats      workspaces:read
  GET  /api/v1/workspaces/current/usage_limits  workspaces:read
  GET  /api/v1/platform/ops/instance-admin/health  an instance admin's key with
                                             organization:installation-operations:manage
"""

from __future__ import annotations

import threading
import time
import warnings
from collections.abc import Callable
from concurrent.futures import ThreadPoolExecutor
from dataclasses import replace
from datetime import UTC, datetime, timedelta
from typing import Any

import requests
from rich.console import Group, RenderableType
from rich.table import Table
from rich.text import Text
from urllib3.exceptions import InsecureRequestWarning

from . import fmt, theme
from .config import LangSmithConfig, Secret
from .errors import NoAccess, NotAvailable, NotConfigured, PanelError, PanelFailed, TlsError, request_json
from .health import InstanceHealth
from .panel import Panel, table

VIEWER = "LangSmith workspace Viewer"


def _loopback(url: str) -> bool:
    """A port-forward or tunnel ends on this machine, so plain http there never
    crosses a network: the one place the key may go without TLS."""
    import ipaddress
    from urllib.parse import urlsplit

    host = urlsplit(url).hostname or ""
    if host == "localhost":
        return True
    try:
        return ipaddress.ip_address(host).is_loopback
    except ValueError:
        return False


class LangSmithClient:
    """Calls the LangSmith API at the URL discovery found in the cluster."""

    def __init__(self, cfg: LangSmithConfig, base_url: Callable[[], str], session: Any = None,
                 pinned: Callable[[], bool] = lambda: False):
        self.cfg = cfg
        self._base_url = base_url
        self._pinned = pinned  # whether the URL is the connection's own, not discovered
        self.session = session or requests.Session()
        # None until the first call; False when only unverified TLS worked.
        self.tls_verified: bool | None = None

    @property
    def _key(self) -> str | None:
        # Read each call: pressing K in the dashboard puts a key in cfg while panels run.
        return self.cfg.api_key.get()

    def url(self) -> str:
        """The install's URL as the cluster shows it; raises PanelError when it doesn't yet."""
        return (self._base_url() or "").rstrip("/")

    def check_key(self, key: str) -> str | None:
        """Why this install won't take the key, or None: one authenticated read through
        the same call as every panel, so the https and no-redirect rules still hold."""
        probe = LangSmithClient(replace(self.cfg, api_key=Secret(key)), self._base_url,
                                session=self.session, pinned=self._pinned)
        try:
            probe.get("/api/v1/sessions", params={"limit": 1})
        except NoAccess:
            return "LangSmith refused that key: is it a workspace key from this install?"
        except PanelError as e:
            return str(e)  # request_json already took the key out of it
        return None

    def call(self, method: str, path: str, *, auth: bool = True, **kwargs: Any) -> Any:
        base = (self._base_url() or "").rstrip("/")
        if not base:
            raise NotAvailable("the cluster does not show the LangSmith URL")
        headers = {"accept": "application/json"}
        if auth:
            if not self._key:
                raise NotConfigured(f"optional: add a workspace API key (K in the dashboard, "
                                    f"or {self.cfg.key_hint()}) to see this panel")
            if not self._pinned():
                # Anyone who can deploy to the cluster can name a URL, so the key goes only
                # to one the operator confirmed (add, edit or K save it in the connection).
                raise NotConfigured("the API key goes only to a URL you confirm: press K, or "
                                    "set the LangSmith URL with smithtop edit")
            if not base.startswith("https://") and not _loopback(base):
                raise PanelFailed(f"{method} {path.split('?')[0]}: the LangSmith URL is not "
                                  "https, so the API key was not sent")
            if not self._key.isascii():
                # requests encodes headers as Latin-1: a pasted "…" or smart quote raised
                # UnicodeEncodeError and the dashboard exited with a traceback.
                raise NotConfigured("the API key has characters outside ASCII (a pasted … or "
                                    "a curly quote?): set it again with K")
            headers["x-api-key"] = self._key
            kwargs["allow_redirects"] = False
        if _loopback(base):
            # requests honours HTTP_PROXY and ALL_PROXY even for localhost, and a port-forwarded
            # http:// install would hand its x-api-key to the proxy in the clear. A None entry
            # survives requests' merge with the environment and removes the proxy.
            kwargs["proxies"] = {"http": None, "https": None, "all": None}
        what = f"{method} {path.split('?')[0]}"

        def send(verify: bool | str) -> Any:
            return request_json(self.session, method, base + path, what=what,
                                secrets=[self._key], headers=headers,
                                timeout=self.cfg.timeout_seconds, verify=verify, **kwargs)

        try:
            out = send(self.cfg.verify())
            if self.tls_verified is None:
                self.tls_verified = True
            return out
        except TlsError:
            if auth:
                # The handshake failed before any header was sent; never retry with the key.
                raise TlsError(f"{what}: TLS certificate not trusted, so the API key was not "
                               "sent; trust the install's CA on this machine (the browser's store), "
                               "or give the connection a CA_BUNDLE") from None
        # Unauthenticated health reads only: fall back to an unverified connection.
        with warnings.catch_warnings():
            warnings.simplefilter("ignore", InsecureRequestWarning)
            out = send(False)
        self.tls_verified = False
        return out

    def get(self, path: str, **kwargs: Any) -> Any:
        return self.call("GET", path, **kwargs)

    def post(self, path: str, body: Any, **kwargs: Any) -> Any:
        return self.call("POST", path, json=body, **kwargs)

    def run_stats(self, project_id: str, start: datetime,
                  select: list[str] | None = None) -> dict[str, Any]:
        body: dict[str, Any] = {"session": [project_id], "start_time": fmt.rfc3339(start),
                                "is_root": True}
        if select:
            body["select"] = select
        return self.post("/api/v1/runs/stats", body) or {}

    def query_runs(self, project_ids: list[str], start: datetime, *, selects: list[str],
                   has_error: bool | None = None, is_root: bool | None = None,
                   page_size: int = 100) -> list[dict[str, Any]]:
        body: dict[str, Any] = {"project_ids": project_ids, "min_start_time": fmt.rfc3339(start),
                                "page_size": page_size, "selects": selects}
        if has_error is not None:
            body["has_error"] = has_error
        if is_root is not None:
            body["is_root"] = is_root
        return (self.post("/api/v2/runs/query", body) or {}).get("items") or []


class ProjectDirectory:
    """Tracing projects to show, shared by several panels and cached briefly."""

    def __init__(self, client: LangSmithClient, ttl: float = 60.0):
        self.client = client
        self.ttl = ttl
        self._lock = threading.Lock()
        self._cached: list[dict[str, Any]] | None = None
        self._at = 0.0
        # The API returns no total, so a full page is the only sign of projects left out.
        self.truncated = False

    def list(self) -> list[dict[str, Any]]:
        with self._lock:
            if self._cached is not None and time.monotonic() - self._at < self.ttl:
                return self._cached
            limit = max(1, min(self.client.cfg.max_projects, 100))
            # Sorted explicitly: without sort_by the API's default order decided,
            # silently, which ten projects were shown.
            found = self.client.get("/api/v1/sessions", params={
                "limit": limit, "reference_free": "true",
                "sort_by": "last_run_start_time", "sort_by_desc": "true",
            }) or []
            self.truncated = len(found) >= limit
            self._cached = [{"id": p["id"], "name": p.get("name") or p["id"],
                             "last_run": p.get("last_run_start_time")}
                            for p in found if p.get("id")]
            self._at = time.monotonic()
            return self._cached

    def names(self) -> dict[str, str]:
        return {p["id"]: p["name"] for p in self.list()}


def _window_start(cfg: LangSmithConfig, minutes: int | None = None) -> datetime:
    return datetime.now(UTC) - timedelta(minutes=minutes or cfg.window_minutes)


def window_interval(minutes: int, base: float = 60.0) -> float:
    """Seconds between reads of a window: base up to an hour, then slower as it
    widens (6h every 2m, 24h every 5m, 7d every 15m), since a wide window
    changes slowly and costs more to read."""
    if minutes <= 60:
        return base
    return max(base, 120.0 if minutes <= 360 else 300.0 if minutes <= 1440 else 900.0)


class Windowed:
    """A panel that totals runs over a window someone else can set (the
    dashboard's range, the fleet view's T); None means the connection's own
    window_minutes."""

    minutes: int | None = None
    base_interval: float | None = 60.0

    @property
    def interval(self) -> float | None:
        if self.minutes is None:
            return self.base_interval
        return window_interval(self.minutes, self.base_interval or 10.0)


def _table(*columns: tuple[str, str], flex: int = 0) -> Table:
    return table(*columns, flex=flex)


# ---------------------------------------------------------------- panels

class HealthPanel(Panel):
    key, title, needs = "ls_health", "LangSmith health", "network access to the LangSmith URL"
    interval = 10.0

    def __init__(self, client: LangSmithClient, cluster_version: Callable[[], str] = lambda: ""):
        self.client, self.cluster_version = client, cluster_version

    def fetch(self) -> dict[str, Any]:
        t0 = time.monotonic()
        ok = self.client.get("/api/v1/ok", auth=False)
        ms = (time.monotonic() - t0) * 1000
        info = self.client.get("/api/v1/info", auth=False) or {}
        return {"ok": ok, "ms": ms, "info": info, "tls": self.client.tls_verified,
                "cluster_version": self.cluster_version()}

    def render(self, data: dict[str, Any]) -> RenderableType:
        info = data["info"]
        t = Text()
        t.append("UP ", style=theme.BOLD_OK)
        t.append(f"{data['ms']:.0f}ms  ", style=theme.LABEL)
        api_version = info.get("version", "?")
        t.append(f"version {api_version}", style="bold")
        cv = data.get("cluster_version")
        if cv and cv not in ("unknown", api_version):
            t.append(f"  (cluster images: {cv})", style=theme.WARN)
        exp = info.get("license_expiration_time")
        if exp:
            t.append(f"  license until {exp[:10]}")
        if data.get("tls") is False:
            t.append("\nTLS not verified: trust the install's CA on this machine (the browser's store), or set CA_BUNDLE",
                     style=theme.WARN)
        flags = info.get("instance_flags") or {}
        on = sorted(k for k, v in flags.items() if v is True)
        if on:
            t.append("\nflags: " + ", ".join(on[:10]) + (" …" if len(on) > 10 else ""),
                     style=theme.LABEL)
        return t


class ProjectsPanel(Windowed, Panel):
    key, title = "ls_projects", "Projects (root runs in window)"
    needs = f"projects:read + runs:read ({VIEWER})"
    base_interval = None  # the refresh rate, until a window is set

    SELECT = ["run_count", "error_rate", "latency_p50", "latency_p99", "total_tokens",
              "total_cost"]

    def __init__(self, client: LangSmithClient, projects: ProjectDirectory):
        self.client, self.projects = client, projects

    def fetch(self) -> dict[str, Any]:
        projects = self.projects.list()
        start = _window_start(self.client.cfg, self.minutes)

        def one(p: dict[str, Any]) -> dict[str, Any]:
            try:
                return {**p, "stats": self.client.run_stats(p["id"], start, self.SELECT)}
            except PanelError as e:
                return {**p, "stats": None, "error": e.status, "exc": e}

        with ThreadPoolExecutor(max_workers=8) as pool:
            rows = list(pool.map(one, projects))
        if rows and all(r.get("exc") for r in rows):
            # Every project failed: show that as the panel's own status.
            raise rows[0]["exc"]
        rows.sort(key=lambda r: -((r.get("stats") or {}).get("run_count") or 0))
        return {"rows": rows, "more": self.projects.truncated}

    def render(self, data: dict[str, Any]) -> RenderableType:
        """Projects with runs (or a failed read) get a row; the idle ones share a line."""
        rows = data["rows"]
        if not rows:
            return Text("no tracing projects", style=theme.LABEL)
        t = _table(("project", "left"), ("runs", "right"), ("err%", "right"),
                   ("p50", "right"), ("p99", "right"), ("tokens", "right"), ("cost", "right"))
        idle = []
        for r in rows:
            s = r.get("stats")
            if s is None:
                t.add_row(r["name"], Text(r.get("error", "error"), style=theme.WARN),
                          "", "", "", "", "")
                continue
            if not s.get("run_count"):
                idle.append(r["name"])
                continue
            err = s.get("error_rate")
            t.add_row(r["name"], fmt.num(s.get("run_count")),
                      Text(fmt.pct(err), style=theme.FAIL if (err or 0) > 0.05 else ""),
                      fmt.secs(s.get("latency_p50")), fmt.secs(s.get("latency_p99")),
                      fmt.num(s.get("total_tokens")), fmt.money(s.get("total_cost")))
        parts: list[RenderableType] = [t] if t.row_count else [
            Text("no runs in the window", style=theme.LABEL)]
        if idle:
            line = Text(f"{len(idle)} idle: ", style=theme.LABEL)
            line.append(", ".join(idle), style=theme.LABEL)
            parts.append(line)
        if data["more"]:
            parts.append(Text(f"showing the {len(rows)} most recently active projects; "
                              "there may be more (max_projects)", style=theme.WARN))
        return Group(*parts)


class RunRatePanel(Panel):
    """Runs per minute from the change in counts between refreshes.

    Counts are taken from a fixed start time (when the dashboard started), so
    the difference between two refreshes is the number of new root runs. Runs
    that arrive late are counted in the refresh that first sees them.
    """

    key, title = "ls_rate", "Runs / minute"
    needs = f"runs:read ({VIEWER})"

    HISTORY = 2 * 3600  # seconds of rates kept for the trend lines

    def __init__(self, client: LangSmithClient, projects: ProjectDirectory,
                 clock=time.monotonic, wall=time.time):
        self.client, self.projects, self.clock, self.wall = client, projects, clock, wall
        self.anchor = datetime.now(UTC).replace(microsecond=0)
        self._prev: dict[str, tuple[float, int, float]] = {}  # id -> (when, runs, errored runs)
        self._history: list[tuple[float, float, float]] = []  # (epoch, runs/min, errors/min)

    def fetch(self) -> dict[str, Any]:
        projects = self.projects.list()

        def one(p: dict[str, Any]) -> tuple[str, tuple[int, float]]:
            s = self.client.run_stats(p["id"], self.anchor, ["run_count", "error_rate"])
            runs = int(s.get("run_count") or 0)
            return p["id"], (runs, runs * float(s.get("error_rate") or 0))

        with ThreadPoolExecutor(max_workers=8) as pool:
            counts = dict(pool.map(one, projects))
        now = self.clock()
        rates: dict[str, float | None] = {}
        errors: list[float] = []
        for pid, (count, errored) in counts.items():
            prev = self._prev.get(pid)
            if prev and now > prev[0]:
                rates[pid] = max(0, count - prev[1]) / (now - prev[0]) * 60
                errors.append(max(0.0, errored - prev[2]) / (now - prev[0]) * 60)
            else:
                rates[pid] = None
            self._prev[pid] = (now, count, errored)
        names = {p["id"]: p["name"] for p in projects}
        known = [r for r in rates.values() if r is not None]
        total = sum(known) if known else None
        if total is not None:
            at = self.wall()
            self._history = [h for h in self._history if h[0] >= at - self.HISTORY]
            self._history.append((at, total, sum(errors)))
        return {"total": total,
                "errors": sum(errors) if known else None,
                "rows": sorted(((names[k], v, counts[k][0]) for k, v in rates.items()),
                               key=lambda x: -(x[1] or 0)),
                "since": self.anchor,
                "history": list(self._history)}

    def render(self, data: dict[str, Any]) -> RenderableType:
        total = data["total"]
        head = Text()
        if total is None:
            head.append("warming up: rates appear after the second refresh", style=theme.LABEL)
        else:
            head.append(f"{total:.1f}", style="bold")
            head.append(" root runs/min across shown projects", style=theme.LABEL)
        t = _table(("project", "left"), ("/min", "right"), ("since start", "right"))
        for name, rate, count in data["rows"][:8]:
            t.add_row(name, "-" if rate is None else f"{rate:.1f}", fmt.num(count))
        return Group(head, t)


ACTIVITY_SELECTS = ["run_count", "error_rate", "latency_p50", "latency_p99", "first_token_p50",
                    "total_tokens", "total_cost"]


class ActivityPanel(Windowed, Panel):
    """Root runs across the shown projects over the window: how many, how many
    failed, how slow, and what they used. Any workspace key reads it."""

    key, title = "ls_activity", "Workspace activity"
    needs = f"runs:read ({VIEWER})"

    def __init__(self, client: LangSmithClient, projects: ProjectDirectory):
        self.client, self.projects = client, projects

    def fetch(self) -> dict[str, Any]:
        projects = self.projects.list()
        minutes = self.minutes or self.client.cfg.window_minutes
        runs = [t for p in projects if (t := fmt.parse_time(p.get("last_run")))]
        out: dict[str, Any] = {"projects": len(projects), "minutes": minutes,
                               "last_run_start_time": max(runs).isoformat() if runs else None}
        if not projects:
            return out
        body: dict[str, Any] = {"session": [p["id"] for p in projects], "is_root": True,
                                "start_time": fmt.rfc3339(_window_start(self.client.cfg,
                                                                        minutes)),
                                "select": ACTIVITY_SELECTS}
        try:
            stats = self.client.post("/api/v1/runs/stats", body) or {}
        except PanelFailed as e:
            if "HTTP 400" not in str(e) and "HTTP 422" not in str(e):
                raise
            # Older versions refuse a select they don't know; they return everything without one.
            del body["select"]
            stats = self.client.post("/api/v1/runs/stats", body) or {}
        out.update({k: stats.get(k) for k in ACTIVITY_SELECTS})
        return out

    def render(self, d: dict[str, Any]) -> RenderableType:
        t = _table(("", "left"), ("", "right"))
        t.add_row("projects", str(d.get("projects", 0)))
        t.add_row(f"root runs ({fmt.window(d.get('minutes'))})", fmt.num(d.get("run_count")))
        t.add_row("error rate", fmt.pct(d.get("error_rate")))
        t.add_row("latency p50 / p99",
                  f"{fmt.secs(d.get('latency_p50'))} / {fmt.secs(d.get('latency_p99'))}")
        t.add_row("first token p50", fmt.secs(d.get("first_token_p50")))
        t.add_row("tokens", fmt.num(d.get("total_tokens")))
        t.add_row("cost", fmt.money(d.get("total_cost")))
        return t


ERROR_SELECTS = ["ID", "NAME", "PROJECT_ID", "START_TIME", "ERROR_PREVIEW", "RUN_TYPE"]
SLOW_SELECTS = ["ID", "NAME", "PROJECT_ID", "START_TIME", "LATENCY_SECONDS", "STATUS"]


class RecentErrorsPanel(Windowed, Panel):
    key, title = "ls_errors", "Recent errors"
    needs = f"runs:read ({VIEWER})"
    base_interval = None  # the refresh rate, until a window is set

    def __init__(self, client: LangSmithClient, projects: ProjectDirectory, limit: int = 8):
        self.client, self.projects, self.limit = client, projects, limit

    def fetch(self) -> list[dict[str, Any]]:
        names = self.projects.names()
        if not names:
            return []
        items = self.client.query_runs(list(names), _window_start(self.client.cfg, self.minutes),
                                       selects=ERROR_SELECTS, has_error=True,
                                       page_size=self.limit)
        for it in items:
            it["project"] = names.get(it.get("project_id"), "?")
        return items

    def render(self, items: list[dict[str, Any]]) -> RenderableType:
        if not items:
            return Text("no errors in window", style=theme.OK)
        t = _table(("ago", "right"), ("project", "left"), ("run", "left"), ("error", "left"),
                   flex=3)
        for it in items:
            t.add_row(fmt.ago(it.get("start_time")), it["project"], fmt.short(it.get("name"), 24),
                      Text(fmt.short(it.get("error_preview") or it.get("error"), 80), style=theme.FAIL))
        return t


class SlowestRunsPanel(Windowed, Panel):
    key, title = "ls_slow", "Slowest root runs (latest page in window)"
    needs = f"runs:read ({VIEWER})"
    base_interval = None  # the refresh rate, until a window is set

    def __init__(self, client: LangSmithClient, projects: ProjectDirectory,
                 sample: int = 200, limit: int = 8):
        self.client, self.projects = client, projects
        self.sample, self.limit = sample, limit

    def fetch(self) -> list[dict[str, Any]]:
        names = self.projects.names()
        if not names:
            return []
        # v2 returns runs newest first with no latency sort, so take the latest
        # page and sort it here.
        items = self.client.query_runs(list(names), _window_start(self.client.cfg, self.minutes),
                                       selects=SLOW_SELECTS, is_root=True,
                                       page_size=self.sample)
        items = [i for i in items if i.get("latency_seconds") is not None]
        items.sort(key=lambda i: -float(i["latency_seconds"]))
        for it in items:
            it["project"] = names.get(it.get("project_id"), "?")
        return items[: self.limit]

    def render(self, items: list[dict[str, Any]]) -> RenderableType:
        if not items:
            return Text("no finished root runs in window", style=theme.LABEL)
        t = _table(("latency", "right"), ("project", "left"), ("run", "left"),
                   ("status", "left"), ("ago", "right"), flex=1)
        for it in items:
            st = (it.get("status") or "").lower()
            t.add_row(fmt.secs(it["latency_seconds"]), it["project"],
                      fmt.short(it.get("name"), 30),
                      Text(st, style=theme.FAIL if st == "error" else ""),
                      fmt.ago(it.get("start_time")))
        return t


class FeedbackPanel(Panel):
    """The newest feedback across the workspace's projects. The feedback list
    needs a run, key or project to filter on, so it asks for every project."""

    key, title = "ls_feedback", "Recent feedback"
    needs = f"feedback:read ({VIEWER})"

    def __init__(self, client: LangSmithClient, projects: ProjectDirectory, limit: int = 12):
        self.client, self.projects, self.limit = client, projects, limit

    def fetch(self) -> list[dict[str, Any]]:
        ids = [p["id"] for p in self.projects.list()]
        if not ids:
            return []
        items = self.client.get("/api/v1/feedback",
                                params={"session": ids, "limit": self.limit}) or []
        names = self.projects.names()
        return [{**f, "project": names.get(str(f.get("session_id")), "")} for f in items]

    def render(self, items: list[dict[str, Any]]) -> RenderableType:
        if not items:
            return Text("no feedback", style=theme.LABEL)
        t = _table(("ago", "right"), ("project", "left"), ("key", "left"), ("score", "right"),
                   ("comment", "left"), flex=4)
        for f in items:
            score = f.get("score")
            if score is None and f.get("value") is not None:
                score = f.get("value")
            t.add_row(fmt.ago(f.get("created_at")), fmt.short(f.get("project"), 24),
                      fmt.short(f.get("key"), 24),
                      fmt.short(str(score) if score is not None else "-", 8),
                      fmt.short(f.get("comment"), 160))
        return t


class WorkspacePanel(Panel):
    key, title = "ls_workspace", "Workspace objects"
    needs = f"workspaces:read ({VIEWER})"

    def __init__(self, client: LangSmithClient):
        self.client = client

    def fetch(self) -> dict[str, Any]:
        return self.client.get("/api/v1/workspaces/current/stats") or {}

    def render(self, s: dict[str, Any]) -> RenderableType:
        t = Text()
        for label, key in (("tracing projects", "tracer_session_count"),
                           ("datasets", "dataset_count"),
                           ("annotation queues", "annotation_queue_count"),
                           ("prompts", "repo_count"), ("deployments", "deployment_count"),
                           ("dashboards", "dashboards_count"), ("evaluators", "evaluator_count")):
            if key in s:
                if t:
                    t.append(" · ", style=theme.FAINT)
                n = s[key] or 0
                t.append(fmt.num(n), style="bold" if n else theme.LABEL)
                t.append(f" {label}", style="" if n else theme.LABEL)
        return t or Text("none", style=theme.LABEL)


class UsageLimitsPanel(Panel):
    key, title = "ls_limits", "Usage limits"
    needs = f"workspaces:read ({VIEWER})"

    def __init__(self, client: LangSmithClient):
        self.client = client

    def fetch(self) -> dict[str, Any]:
        return self.client.get("/api/v1/workspaces/current/usage_limits") or {}

    def render(self, s: dict[str, Any]) -> RenderableType:
        t = Text()
        if s.get("in_reject_set"):
            t.append("INGEST REJECTED", style=theme.BOLD_FAIL)
            t.append(f"\nlimit hit: {s.get('usage_limit_type') or '?'}")
            if s.get("tenant_limit") is not None:
                t.append(f" ({fmt.num(s['tenant_limit'])})")
        else:
            t.append("within limits", style=theme.OK)
            if s.get("tenant_limit") is not None:
                t.append(f"\nlimit: {fmt.num(s['tenant_limit'])} "
                         f"({s.get('usage_limit_type') or 'unspecified'})", style=theme.LABEL)
        return t


ADMIN = ("an instance admin's API key (organization:installation-operations:manage, "
         "and an email in the install's instance admins)")


class InstanceHealthPanel(Panel):
    """LangSmith's own health series for the whole install, as Settings > Instance shows them.

    The install records them every minute, so the panel reads the last hour each
    minute. See health.py for what the series are.
    """

    key, title, needs = "ls_instance", "Instance health", ADMIN
    optional = True
    WINDOW = 3600  # seconds read: its values are the latest minute's, its trends this hour

    def __init__(self, client: LangSmithClient, clock=time.time):
        self.client, self.clock = client, clock

    def fetch(self) -> InstanceHealth:
        end = datetime.fromtimestamp(self.clock(), UTC).replace(microsecond=0)
        start = end - timedelta(seconds=self.WINDOW)
        try:
            body = self.client.get("/api/v1/platform/ops/instance-admin/health", params={
                "start": fmt.rfc3339(start), "end": fmt.rfc3339(end)})
        except NotConfigured:
            raise NotConfigured(f"optional: set {self.client.cfg.key_hint()} to an instance "
                                "admin's key for ingest, queue and SmithDB health") from None
        except NoAccess as e:
            raise NoAccess(f"this key isn't an instance admin's ({e})") from None
        except NotAvailable as e:
            raise NotAvailable("this LangSmith version has no instance health API, or the "
                               f"install isn't self-hosted ({e})") from None
        return InstanceHealth.parse(body or {})

    def render(self, data: InstanceHealth) -> RenderableType:
        t = _table(("series", "left"), ("now", "right"), ("unit", "left"))
        for sid in sorted(data.points):
            name, unit = data.name(sid)
            label = sid.split("/", 1)
            t.add_row(name + (f" ({label[1]})" if len(label) > 1 else ""),
                      f"{data.last(sid):.4g}", unit)
        return t if data.points else Text("no snapshots in the window: is the "
                                          "langsmith-queue running?", style=theme.WARN)


def build_langsmith_panels(cfg: LangSmithConfig, base_url: Callable[[], str],
                           cluster_version: Callable[[], str] = lambda: "",
                           session: Any = None,
                           pinned: Callable[[], bool] = lambda: False) -> list[Panel]:
    client = LangSmithClient(cfg, base_url, session=session, pinned=pinned)
    projects = ProjectDirectory(client)
    return [
        HealthPanel(client, cluster_version),
        InstanceHealthPanel(client),
        ProjectsPanel(client, projects),
        RunRatePanel(client, projects),
        ActivityPanel(client, projects),
        RecentErrorsPanel(client, projects),
        SlowestRunsPanel(client, projects),
        FeedbackPanel(client, projects),
        WorkspacePanel(client),
        UsageLimitsPanel(client),
    ]
