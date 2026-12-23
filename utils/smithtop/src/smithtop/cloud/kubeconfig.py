"""The cluster to read, found the way kubectl and k9s find it, and the one client
every adapter reads Kubernetes through.

Which file: an explicit path (--kubeconfig, or a connection's KUBECONFIG), else
$KUBECONFIG (a list of files, merged with the first one to define a name
winning, as kubectl merges them), else ~/.kube/config. Which context: an
explicit name (--context, or a connection's CONTEXT), else the merged
current-context. So `source set-kubeconfig.sh` from an install's module, then
`smithtop`, reads the cluster kubectl now points at.

When kubectl itself has nothing to point at (no --kubeconfig, no $KUBECONFIG, and
~/.kube/config missing or with no current-context), stray() finds the files the
install modules write in ~/.kube, one per cluster, so a person who never ran the
`source` step still gets their cluster.

Credentials, as kubectl takes them: a bearer token (inline, or a tokenFile read
again whenever it changes), a client certificate (inline or files; what k3s and
kubeadm write), or an exec plugin (aws eks get-token, gke-gcloud-auth-plugin,
kubelogin, oc), run without a terminal and its credential reused until it
expires. auth-provider entries, removed from kubectl in 1.26, are refused.

Inline certificate data is written to private temporary files, since requests
reads certificates only from files; they are removed when the process exits.
"""

from __future__ import annotations

import atexit
import base64
import json
import os
import subprocess
import tempfile
import threading
import time
from collections.abc import Callable
from dataclasses import dataclass, field
from datetime import datetime
from pathlib import Path, PurePosixPath, PureWindowsPath
from typing import Any
from urllib.parse import quote, urlsplit

import requests
from requests.adapters import HTTPAdapter
from requests.structures import CaseInsensitiveDict

from ..errors import NoAccess, NotConfigured, request_json

DEFAULT = "~/.kube/config"
EXEC_TIMEOUT = 60.0   # seconds an exec plugin may take; SSO refreshes can be slow
RENEW_EARLY = 60.0    # seconds before expiry an exec credential is fetched again
Run = Callable[..., subprocess.CompletedProcess]


@dataclass
class KubeCredentials:
    server: str                      # https://host:port
    context: str
    cluster: str                     # the kubeconfig's name for the cluster
    user: str
    file: Path                       # the kubeconfig file the context came from
    verify: bool | str               # a CA file, True for the system store, or False
    token: str | None = None
    token_file: Path | None = None
    cert: tuple[str, str] | None = None  # (certificate file, key file)
    exec: dict[str, Any] = field(default_factory=dict)  # the user's exec block
    base: Path = Path(".")           # relative paths in the user's entry are from here
    impersonate: tuple[tuple[str, str], ...] = ()  # Impersonate-* headers, repeated as kubectl does
    proxy: str = ""                  # the cluster's proxy-url; blank: the environment's proxies

    def __repr__(self) -> str:  # never show the token
        return f"KubeCredentials({self.server}, context={self.context}, user={self.user})"

    @property
    def host_port(self) -> tuple[str, int]:
        u = urlsplit(self.server)
        return (u.hostname or "").lower(), u.port or 443

    @property
    def login(self) -> str:
        """How this context signs in, for messages."""
        if self.exec:
            return f"exec plugin {Path(str(self.exec.get('command', '?'))).name}"
        if self.token or self.token_file:
            return "bearer token"
        return "client certificate"


def paths(explicit: str = "", env: dict[str, str] | None = None) -> list[Path]:
    env = os.environ if env is None else env
    if explicit:
        return [Path(explicit).expanduser()]
    if env.get("KUBECONFIG"):
        return [Path(p).expanduser() for p in env["KUBECONFIG"].split(os.pathsep) if p]
    return [Path(DEFAULT).expanduser()]


@dataclass(frozen=True)
class Candidate:
    """A kubeconfig file the install modules wrote: what a person needs to tell
    them apart, never what is in it."""
    path: Path
    context: str
    host: str


def _doc(path: Path) -> dict[str, Any]:
    import yaml

    try:
        if path.stat().st_size > 1_000_000:
            return {}
        doc = yaml.safe_load(path.read_text())
    except (OSError, UnicodeDecodeError, yaml.YAMLError):
        return {}
    return doc if isinstance(doc, dict) else {}


def _server_host(doc: dict[str, Any], context: str) -> str:
    ctx = next((c.get("context") or {} for c in doc.get("contexts") or []
                if isinstance(c, dict) and c.get("name") == context), {})
    cluster = next((c.get("cluster") or {} for c in doc.get("clusters") or []
                    if isinstance(c, dict) and c.get("name") == ctx.get("cluster")), {})
    return urlsplit(str(cluster.get("server") or "")).hostname or ""


def stray(explicit: str = "", env: dict[str, str] | None = None, home: Path | None = None,
          context: str = "") -> list[Candidate]:
    """The kubeconfigs in ~/.kube that kubectl doesn't read, when it has none to use.

    The modules write one file a cluster (~/.kube/langsmith-<cluster>), and the
    bare-metal repo writes ~/.kube/<cluster>.yaml; neither makes itself kubectl's
    current context until set-kubeconfig.sh is sourced, so smithtop reported
    "no kubeconfig" about a cluster that was installed and running. Empty when
    the person chose a file (explicit, $KUBECONFIG) or ~/.kube/config works (it
    has a current-context, or holds the context named). Never ~/.kube/config
    itself, which is the customer's own file, nor a folder such as cache/.
    """
    env = os.environ if env is None else env
    if explicit or env.get("KUBECONFIG"):
        return []
    kube = (home or Path.home()) / ".kube"
    main = _doc(kube / "config")
    named = any(isinstance(c, dict) and c.get("name") == context
                for c in main.get("contexts") or [])
    if main.get("current-context") or (context and named):
        return []
    found = []
    for p in sorted(kube.iterdir()) if kube.is_dir() else []:
        if p.name == "config" or not p.is_file():
            continue
        if not (p.name.startswith("langsmith-") or p.suffix in (".yaml", ".yml")):
            continue
        doc = _doc(p)
        if current := doc.get("current-context"):
            found.append(Candidate(p, str(current), _server_host(doc, str(current))))
    return found


def _private_file(data: bytes, suffix: str) -> str:
    fd, name = tempfile.mkstemp(prefix="smithtop-", suffix=suffix)
    with os.fdopen(fd, "wb") as f:
        f.write(data)
    atexit.register(lambda: Path(name).unlink(missing_ok=True))
    return name


def impersonation(user: dict[str, Any]) -> tuple[tuple[str, str], ...]:
    """The Impersonate-* headers kubectl sends for a user's as, as-groups, as-uid and
    as-user-extra; without them smithtop read as the login while kubectl acted as another
    identity, and showed no access (or too much)."""
    out: list[tuple[str, str]] = []
    if user.get("as"):
        out.append(("Impersonate-User", str(user["as"])))
    out += [("Impersonate-Group", str(g)) for g in user.get("as-groups") or []]
    if user.get("as-uid"):
        out.append(("Impersonate-Uid", str(user["as-uid"])))
    for key, values in (user.get("as-user-extra") or {}).items():
        name = quote(str(key).lower(), safe="!#$&'*+-.^_`|~")
        out += [(f"Impersonate-Extra-{name}", str(v)) for v in values or []]
    return tuple(out)


class _Impersonating(HTTPAdapter):
    """Adds the impersonation headers after requests has built the request: a header
    mapping holds one value a name, and kubectl repeats Impersonate-Group once per group."""

    def __init__(self, pairs: tuple[tuple[str, str], ...]):
        super().__init__()
        self._pairs = pairs

    def send(self, request: Any, **kwargs: Any) -> Any:
        pairs = self._pairs

        class Repeated(CaseInsensitiveDict):
            def items(self) -> Any:  # type: ignore[override]
                yield from super().items()
                yield from pairs
        request.headers = Repeated(request.headers)
        return super().send(request, **kwargs)


def on_path(name: str, env: dict[str, str] | None = None, windows: bool | None = None
            ) -> str | None:
    """A bare program name's full path from the absolute PATH entries only, or None.

    Windows runs a bare name from the working directory before PATH, so an exec plugin
    named `aws` would run an aws.exe planted in a cloned repository. shutil.which can add
    the working directory too, so the search is done here.
    """
    windows = os.name == "nt" if windows is None else windows
    if "/" in name or (windows and "\\" in name):
        return None
    env = os.environ if env is None else env
    exts = [""]
    if windows and not Path(name).suffix:
        exts = [e for e in env.get("PATHEXT", ".COM;.EXE;.BAT;.CMD").split(";") if e]
    flavour = PureWindowsPath if windows else PurePosixPath
    for d in env.get("PATH", "").split(";" if windows else ":"):
        if not d or not flavour(d).is_absolute():
            continue
        for ext in exts:
            p = Path(d) / f"{name}{ext}"
            if p.is_file():
                return str(p)
    return None


def _file_or_data(item: dict[str, Any], key: str, base: Path, suffix: str) -> str | None:
    if item.get(f"{key}-data"):
        return _private_file(base64.b64decode(item[f"{key}-data"]), suffix)
    if item.get(key):
        p = Path(item[key]).expanduser()
        return str(p if p.is_absolute() else base / p)
    return None


@dataclass
class Merged:
    """The kubeconfig files read, merged by name as kubectl merges them."""
    files: list[Path]
    current: str
    contexts: dict[str, tuple[dict, Path]]
    clusters: dict[str, tuple[dict, Path]]
    users: dict[str, tuple[dict, Path]]


def read(explicit: str = "", env: dict[str, str] | None = None) -> Merged:
    """Every kubeconfig file in play, merged. Raises NotConfigured when none exists."""
    import yaml

    m = Merged([], "", {}, {}, {})
    for path in paths(explicit, env):
        if not path.is_file():
            continue
        m.files.append(path)
        doc = yaml.safe_load(path.read_text()) or {}
        m.current = m.current or doc.get("current-context") or ""
        for kind, store in (("contexts", m.contexts), ("clusters", m.clusters),
                            ("users", m.users)):
            single = kind[:-1]
            for item in doc.get(kind) or []:
                if item.get("name"):
                    store.setdefault(item["name"], (item.get(single) or {}, path))
    if not m.files:
        where = ", ".join(str(p) for p in paths(explicit, env))
        raise NotConfigured(f"no kubeconfig at {where}: source your install's "
                            "set-kubeconfig.sh, or pass --kubeconfig")
    return m


def contexts(explicit: str = "", env: dict[str, str] | None = None) -> tuple[list[str], str]:
    """The context names in play and the current one, for add to offer."""
    m = read(explicit, env)
    return sorted(m.contexts), m.current


def load(explicit: str = "", context: str = "", env: dict[str, str] | None = None
         ) -> KubeCredentials:
    """The credentials for one context: the one named, else the current one."""
    m = read(explicit, env)
    files = ", ".join(str(p) for p in m.files)
    name = context or m.current
    if not name:
        raise NotConfigured(f"{files} sets no current-context: pass --context "
                            f"(one of {', '.join(sorted(m.contexts)) or 'none'})")
    if name not in m.contexts:
        raise NotConfigured(f"no context {name} in {files} "
                            f"(one of {', '.join(sorted(m.contexts)) or 'none'})")
    ctx, path = m.contexts[name]
    cluster, cbase = m.clusters.get(ctx.get("cluster", ""), ({}, path))
    if not cluster.get("server"):
        raise NotConfigured(f"kubeconfig context {name} names a cluster with no server")
    user, ubase = m.users.get(ctx.get("user", ""), ({}, path))
    if user.get("auth-provider"):
        raise NotConfigured(f"kubeconfig context {name} uses an auth-provider, which kubectl "
                            "dropped in 1.26: refresh the kubeconfig with your cloud's CLI")
    token_file = None
    if user.get("tokenFile"):
        p = Path(user["tokenFile"]).expanduser()
        token_file = p if p.is_absolute() else ubase.parent / p
    cert = _file_or_data(user, "client-certificate", ubase.parent, ".crt")
    key = _file_or_data(user, "client-key", ubase.parent, ".key")
    if not (user.get("token") or token_file or (cert and key) or user.get("exec")):
        raise NotConfigured(f"kubeconfig context {name} has no token, client certificate "
                            "or exec plugin")
    if cluster.get("tls-server-name"):
        raise NotConfigured(f"kubeconfig context {name} sets tls-server-name "
                            f"({cluster['tls-server-name']}): smithtop can't verify a server name "
                            "different from the address yet: use a kubeconfig whose server "
                            "matches its certificate")
    if cluster.get("insecure-skip-tls-verify"):
        from ..settings import insecure_tls

        if not insecure_tls(env):
            raise NotConfigured(f"kubeconfig context {name} turns off TLS checks "
                                "(insecure-skip-tls-verify). Add the cluster's CA to it, or "
                                "allow this in smithtop config > Settings.")
        verify: bool | str = False
    else:
        verify = _file_or_data(cluster, "certificate-authority", cbase.parent, ".crt") or True
    return KubeCredentials(server=cluster["server"].rstrip("/"), context=name,
                           cluster=ctx.get("cluster", ""), user=ctx.get("user", ""),
                           file=path, verify=verify, token=user.get("token"),
                           token_file=token_file, cert=(cert, key) if cert and key else None,
                           exec=user.get("exec") or {}, base=ubase.parent,
                           impersonate=impersonation(user),
                           proxy=str(cluster.get("proxy-url") or ""))


class KubeAPI:
    """GETs on one cluster's API server, signing each request as kubectl would."""

    def __init__(self, creds: KubeCredentials, timeout: float = 15.0, run: Run = subprocess.run,
                 clock: Callable[[], float] = time.time, session: Any = None):
        self.creds = creds
        self._timeout, self._run, self._clock = timeout, run, clock
        if session is None:
            session = requests.Session()
            if creds.impersonate:
                session.mount("https://", _Impersonating(creds.impersonate))
                session.mount("http://", _Impersonating(creds.impersonate))
        self._session = session
        self._lock = threading.Lock()
        self._token: str | None = None
        self._cert: tuple[str, str] | None = creds.cert
        self._expires = 0.0        # when the exec credential lapses
        self._token_stamp = 0.0    # the token file's mtime when last read

    # ------------------------------------------------------------- credentials

    def _exec(self) -> None:
        """Runs the exec plugin, as client-go does: its env added, no terminal, and
        KUBERNETES_EXEC_INFO saying so."""
        spec = self.creds.exec
        command = str(spec.get("command") or "")
        windows = os.name == "nt"
        if ("/" in command or (windows and "\\" in command)) \
                and not Path(command).expanduser().is_absolute():
            command = str(self.creds.base / command)  # kubectl: relative to the kubeconfig
        elif windows and not Path(command).is_absolute():
            # A bare name left to Windows runs from the working directory first.
            found = on_path(command)
            if not found:
                raise NotConfigured(f"the kubeconfig's exec plugin {command!r} is not on "
                                    "PATH: install it, or give its full path")
            command = found
        info: dict[str, Any] = {"apiVersion": spec.get("apiVersion", ""),
                                "kind": "ExecCredential", "spec": {"interactive": False}}
        if spec.get("provideClusterInfo"):
            info["spec"]["cluster"] = {"server": self.creds.server}
        env = {**os.environ, **{e["name"]: e.get("value", "") for e in spec.get("env") or []
                                if e.get("name")},
               "KUBERNETES_EXEC_INFO": json.dumps(info)}
        what = Path(command).name or "the exec plugin"
        try:
            done = self._run([command, *[str(a) for a in spec.get("args") or []]],
                             capture_output=True, text=True, env=env,
                             stdin=subprocess.DEVNULL, timeout=EXEC_TIMEOUT)
        except FileNotFoundError:
            hint = spec.get("installHint") or f"install {what}, or refresh the kubeconfig"
            raise NotConfigured(f"the kubeconfig signs in with {what}, which isn't "
                                f"installed: {str(hint).strip().splitlines()[0]}") from None
        except (OSError, subprocess.TimeoutExpired) as e:
            raise NoAccess(f"{what} (the kubeconfig's login) failed: {type(e).__name__}") from None
        if done.returncode != 0:
            last = (done.stderr or "").strip().splitlines()[-1:] or ["no message"]
            raise NoAccess(f"{what} (the kubeconfig's login) failed: {last[0][:160]}. "
                           "Sign in to the cloud again (aws sso login, gcloud auth login, "
                           "az login), then restart smithtop")
        try:
            status = json.loads(done.stdout).get("status") or {}
        except ValueError:
            raise NoAccess(f"{what} printed no ExecCredential") from None
        self._token = status.get("token")
        if status.get("clientCertificateData") and status.get("clientKeyData"):
            self._cert = (_private_file(status["clientCertificateData"].encode(), ".crt"),
                          _private_file(status["clientKeyData"].encode(), ".key"))
        if not self._token and not self._cert:
            raise NoAccess(f"{what} returned neither a token nor a client certificate")
        stamp = status.get("expirationTimestamp")
        # No expiry: reused for the life of the process, as client-go does.
        self._expires = (datetime.fromisoformat(stamp.replace("Z", "+00:00")).timestamp()
                         if stamp else float("inf"))

    def _credential(self) -> tuple[dict[str, str], tuple[str, str] | None, list[str | None]]:
        with self._lock:
            if self.creds.exec:
                if self._clock() >= self._expires - RENEW_EARLY:
                    self._exec()
            elif self.creds.token_file:
                # Projected service-account tokens rotate in place; read the new one.
                try:
                    stamp = self.creds.token_file.stat().st_mtime
                    if stamp != self._token_stamp:
                        self._token = self.creds.token_file.read_text().strip()
                        self._token_stamp = stamp
                except OSError as e:
                    raise NotConfigured(f"can't read the kubeconfig's tokenFile "
                                        f"{self.creds.token_file}: {e.strerror}") from None
            else:
                self._token = self.creds.token
            token, cert = self._token, self._cert
        headers = {"Authorization": f"Bearer {token}"} if token else {}
        return headers, cert, [token]

    def _proxies(self) -> dict[str, str] | None:
        """The cluster's own proxy-url for its requests; None leaves the environment's."""
        p = self.creds.proxy
        return {"http": p, "https": p} if p else None

    def token(self) -> str | None:
        """The bearer token now in use, for services that take only that (Prometheus)."""
        return self._credential()[0].get("Authorization", "").removeprefix("Bearer ") or None

    def refused(self, e: NoAccess) -> NoAccess:
        """A 401 means the login itself lapsed, not that a role is missing."""
        if "HTTP 401" not in str(e):
            return e
        with self._lock:
            self._expires = 0.0  # an exec credential is fetched again next time
        fix = {"exec": "sign in to the cloud again (aws sso login, gcloud auth login, "
                       "az login)",
               "bearer token": "get a new token (oc login, or your install's set-kubeconfig.sh)",
               "client certificate": "the certificate expired or was revoked: copy the "
                                     "cluster's kubeconfig again"}
        kind = "exec" if self.creds.exec else self.creds.login
        return NoAccess(f"the API server refused the kubeconfig's {self.creds.login}: "
                        f"{fix[kind]}")

    # ------------------------------------------------------------- requests

    def get(self, path: str, what: str, params: dict | None = None) -> dict[str, Any]:
        headers, cert, secrets = self._credential()
        try:
            return request_json(self._session, "GET", self.creds.server + path, what=what,
                                params=params, headers=headers, cert=cert,
                                verify=self.creds.verify, timeout=self._timeout,
                                proxies=self._proxies(), secrets=secrets) or {}
        except NoAccess as e:
            raise self.refused(e) from None

    def send(self, path: str, params: dict) -> Callable[[], Any]:
        """The raw GET for a pod log, for podlogs.body to judge its status."""
        headers, cert, _ = self._credential()
        return lambda: self._session.request("GET", self.creds.server + path, params=params,
                                             headers=headers, cert=cert,
                                             verify=self.creds.verify, timeout=self._timeout,
                                             proxies=self._proxies())

    def secrets(self) -> list[str | None]:
        return [self._token]
