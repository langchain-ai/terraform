"""Panel failure types and the HTTP helper that maps responses onto them.

Each panel fetches on its own. A fetch raises one of these errors and the
dashboard shows it in that panel only, so one missing permission never takes
the whole screen down.
"""

from __future__ import annotations

import json
import re
from collections.abc import Iterable
from typing import Any
from urllib.parse import urlsplit

import requests


class PanelError(Exception):
    """A panel could not fetch its data. `status` is shown in the panel."""

    status = "error"


class NoAccess(PanelError):
    """The credentials were refused (HTTP 401 or 403)."""

    status = "no access"


class NotAvailable(PanelError):
    """The endpoint or API is not there: 404, 501, or a disabled Google API."""

    status = "unavailable"


class NotConfigured(PanelError):
    """The config leaves out something this panel needs."""

    status = "not configured"


class PanelFailed(PanelError):
    """Anything else: 5xx, timeouts, TLS and connection errors, bad payloads."""

    status = "error"


class TlsError(PanelFailed):
    """The server's certificate could not be verified."""


# C0 and C1 controls but tab and newline. An install, a cloud API or a run's own
# error text could carry ESC or CSI sequences that move the cursor, retitle the
# window or set the clipboard (OSC 52) once Rich writes them to the terminal.
_CONTROL = re.compile(r"[\x00-\x08\x0b-\x1f\x7f-\x9f]")
# Whole sequences go first, so "\x1b[2J" leaves nothing behind, not "[2J": CSI (ESC [ or
# 0x9b), OSC (ESC ], ended by BEL or ESC \\), and two-character escapes.
_SEQUENCE = re.compile(r"(?:\x1b\[|\x9b)[0-?]*[ -/]*[@-~]|\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)?"
                       r"|\x1b[@-Z\\^_]")


def printable(value: Any) -> Any:
    """value with terminal escape sequences and control characters removed from every
    string in it."""
    if isinstance(value, str):
        return _CONTROL.sub("", _SEQUENCE.sub("", value))
    if isinstance(value, dict):
        return {printable(k): printable(v) for k, v in value.items()}
    if isinstance(value, list):
        return [printable(v) for v in value]
    return value


def redact(text: str, secrets: Iterable[str | None]) -> str:
    for s in secrets:
        if s and len(s) >= 4:
            text = text.replace(s, "***")
    return text


def _snippet(resp: Any) -> str:
    """A short, single-line excerpt of an error body."""
    try:
        body = resp.json()
    except Exception:
        body = None
    if isinstance(body, dict):
        err = body.get("error")
        if isinstance(err, dict) and err.get("message"):
            return str(err["message"])
        for key in ("detail", "message", "error"):
            if body.get(key):
                return body[key] if isinstance(body[key], str) else json.dumps(body[key])
    text = getattr(resp, "text", "") or ""
    return text if isinstance(text, str) else ""


def check_status(resp: Any, what: str, secrets: Iterable[str | None] = ()) -> None:
    code = resp.status_code
    if code < 400:
        return
    note = redact(printable(_snippet(resp)), secrets).replace("\n", " ").strip()[:160]
    msg = f"{what}: HTTP {code}" + (f" {note}" if note else "")
    if code == 403 and ("SERVICE_DISABLED" in note or "has not been used" in note
                        or "is disabled" in note):
        raise NotAvailable(f"{what}: Google API not enabled in this project")
    if code in (401, 403):
        raise NoAccess(msg)
    if code in (404, 501):
        raise NotAvailable(msg)
    raise PanelFailed(msg)


def request_json(session: Any, method: str, url: str, *, what: str,
                 secrets: Iterable[str | None] = (), **kwargs: Any) -> Any:
    """Sends one request and returns parsed JSON, raising a PanelError on failure."""
    secrets = list(secrets)
    try:
        resp = session.request(method, url, **kwargs)
    except requests.exceptions.SSLError:
        raise TlsError(f"{what}: TLS certificate could not be verified") from None
    except requests.exceptions.Timeout:
        raise PanelFailed(f"{what}: timed out") from None
    except requests.exceptions.ConnectionError:
        raise PanelFailed(f"{what}: connection failed") from None
    except requests.RequestException as e:
        raise PanelFailed(redact(f"{what}: {type(e).__name__}", secrets)) from None
    if kwargs.get("allow_redirects") is False and 300 <= resp.status_code < 400:
        # requests drops Authorization on a cross-host redirect but keeps x-api-key.
        host = urlsplit((getattr(resp, "headers", None) or {}).get("Location", "")).hostname
        raise PanelFailed(f"{what}: redirected to {host or 'another URL'}; "
                          "not followed, so the API key stays with the install")
    check_status(resp, what, secrets)
    if not getattr(resp, "content", b""):
        return None
    try:
        return printable(resp.json())
    except ValueError:
        raise PanelFailed(f"{what}: response was not JSON") from None
