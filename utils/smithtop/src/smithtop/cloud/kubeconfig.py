"""Credentials for a cluster from a kubeconfig, for clouds with no API of their own.

The context used is the one whose cluster server matches the connection's
endpoint, so a kubeconfig holding several clusters works without switching
contexts. Supported credentials: a bearer token (inline or tokenFile) and a
client certificate (inline data or files). Exec plugins are not run.

Inline certificate data is written to private temporary files, since requests
reads certificates only from files; they are removed when the process exits.
"""

from __future__ import annotations

import atexit
import base64
import os
import tempfile
from dataclasses import dataclass
from pathlib import Path
from typing import Any
from urllib.parse import urlsplit

from ..errors import NotConfigured

DEFAULT = "~/.kube/config"


@dataclass
class KubeCredentials:
    server: str                      # https://host:port
    context: str
    user: str
    verify: bool | str               # a CA file, True for the system store, or False
    token: str | None = None
    cert: tuple[str, str] | None = None  # (certificate file, key file)

    def __repr__(self) -> str:  # never show the token
        return f"KubeCredentials({self.server}, context={self.context}, user={self.user})"


def paths(explicit: str = "", env: dict[str, str] | None = None) -> list[Path]:
    env = os.environ if env is None else env
    if explicit:
        return [Path(explicit).expanduser()]
    if env.get("KUBECONFIG"):
        return [Path(p).expanduser() for p in env["KUBECONFIG"].split(os.pathsep) if p]
    return [Path(DEFAULT).expanduser()]


def _host_port(server: str) -> tuple[str, int]:
    u = urlsplit(server if "://" in server else f"https://{server}")
    return (u.hostname or "").lower(), u.port or 443


def _matches(server: str, endpoint: str) -> bool:
    host, port = _host_port(server)
    want_host, want_port = _host_port(endpoint)
    explicit_port = ":" in endpoint.split("://")[-1]
    return host == want_host and (port == want_port or not explicit_port)


def _private_file(data: bytes, suffix: str) -> str:
    fd, name = tempfile.mkstemp(prefix="smithtop-", suffix=suffix)
    with os.fdopen(fd, "wb") as f:
        f.write(data)
    os.chmod(name, 0o600)
    atexit.register(lambda: Path(name).unlink(missing_ok=True))
    return name


def _file_or_data(item: dict[str, Any], key: str, base: Path, suffix: str) -> str | None:
    if item.get(f"{key}-data"):
        return _private_file(base64.b64decode(item[f"{key}-data"]), suffix)
    if item.get(key):
        p = Path(item[key]).expanduser()
        return str(p if p.is_absolute() else base / p)
    return None


def load(endpoint: str, explicit: str = "", env: dict[str, str] | None = None
         ) -> KubeCredentials:
    """The credentials for the cluster at `endpoint`. Raises NotConfigured when
    no kubeconfig has a context for it, or its user has no usable credentials."""
    import yaml  # only OpenShift and other kubeconfig clusters need it

    clusters: dict[str, tuple[dict, Path]] = {}
    users: dict[str, tuple[dict, Path]] = {}
    contexts: list[tuple[str, dict]] = []
    read = []
    for path in paths(explicit, env):
        if not path.is_file():
            continue
        read.append(str(path))
        doc = yaml.safe_load(path.read_text()) or {}
        for c in doc.get("clusters") or []:
            clusters.setdefault(c.get("name"), (c.get("cluster") or {}, path.parent))
        for u in doc.get("users") or []:
            users.setdefault(u.get("name"), (u.get("user") or {}, path.parent))
        contexts += [(c.get("name"), c.get("context") or {}) for c in doc.get("contexts") or []]
    if not read:
        raise NotConfigured(f"no kubeconfig at {', '.join(str(p) for p in paths(explicit, env))}")

    for name, ctx in contexts:
        cluster, base = clusters.get(ctx.get("cluster"), ({}, Path(".")))
        if not cluster.get("server") or not _matches(cluster["server"], endpoint):
            continue
        user, ubase = users.get(ctx.get("user"), ({}, Path(".")))
        if user.get("exec") or user.get("auth-provider"):
            raise NotConfigured(f"kubeconfig context {name} logs in with a plugin, which "
                                "smithtop doesn't run; give it a token (oc login, or a "
                                "service account token)")
        token = user.get("token")
        if not token and user.get("tokenFile"):
            token = Path(user["tokenFile"]).expanduser().read_text().strip()
        cert = _file_or_data(user, "client-certificate", ubase, ".crt")
        key = _file_or_data(user, "client-key", ubase, ".key")
        if not token and not (cert and key):
            raise NotConfigured(f"kubeconfig context {name} has no token or client certificate")
        if cluster.get("insecure-skip-tls-verify"):
            verify: bool | str = False
        else:
            verify = _file_or_data(cluster, "certificate-authority", base, ".crt") or True
        return KubeCredentials(server=cluster["server"].rstrip("/"), context=name,
                               user=ctx.get("user", ""), verify=verify, token=token,
                               cert=(cert, key) if cert and key else None)
    raise NotConfigured(f"no context in {', '.join(read)} for a cluster at {endpoint}")
