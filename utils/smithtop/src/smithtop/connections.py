"""Saved connections: a folder of NAME.env files, one per install.

Each file holds what identifies an install and how to reach it, as KEY=VALUE
lines:

    CLOUD=gcp                         required
    CLUSTER_ENDPOINT=x.x.x.x         required
    SERVICE_ACCOUNT=, KUBECONFIG=, CA_BUNDLE=, LANGSMITH_VERSION=,
    POSTGRES=, REDIS=, SMITHDB_POSTGRES=, TUNNEL=, REFRESH_SECONDS=
    LANGSMITH_API_KEY=lsv2_...        this install's key, or
    LANGSMITH_API_KEY_CMD=...         a command that prints it, or
    LANGSMITH_API_KEY_ENV=NAME        the environment variable that holds it

A file counts as a connection only when it sets CLOUD and CLUSTER_ENDPOINT, so
other files in the folder are left alone. Relative paths are relative to the
file's folder. The files are read as data: nothing is put in the environment,
and the tunnel command is only shown, never run.

Which folder: --dir PATH, else the nearest .smithtop/ at or above the working
directory, else the root folder ($SMITHTOP_HOME, else
$XDG_CONFIG_HOME/smithtop, else ~/.config/smithtop). The active connection's
name is in the folder's `active` file, and the connections `smithtop fleet`
leaves out are in its `fleet-hidden` file.

A file that holds a key must be private, as ssh insists for its keys: readable
by its owner only, and, inside a git work tree, ignored by git.
"""

from __future__ import annotations

import os
import re
import shlex
import shutil
import subprocess
import tomllib
from dataclasses import dataclass, field, fields
from pathlib import Path

from .config import Secret

NAME = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_.-]{0,62}$")
SUFFIX = ".env"
ACTIVE = "active"
HIDDEN = "fleet-hidden"      # connections the fleet view leaves out, one name a line
LOCAL = ".smithtop"          # a project's own folder of connections
MARKER = ".smithtop-dir"     # makes any folder acceptable to --dir
OLD_FILE = "connections.toml"
# The line that sets each setting, where it isn't the setting's name in capitals.
KEYS = {"api_key": "LANGSMITH_API_KEY", "api_key_cmd": "LANGSMITH_API_KEY_CMD",
        "api_key_env": "LANGSMITH_API_KEY_ENV"}
PATHS = ("kubeconfig", "ca_bundle")
_LINE = re.compile(r"^\s*(?:export\s+)?([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.*?)\s*$")


class StoreError(Exception):
    """A connection that doesn't exist, can't be saved or is malformed."""


@dataclass
class Connection:
    cloud: str
    cluster_endpoint: str
    service_account: str = ""    # GCP: acted as; AWS: a profile name or role ARN
    kubeconfig: str = ""         # OpenShift: where its credentials are
    ca_bundle: str = ""          # PEM file for an install whose certificate is from a private CA
    langsmith_version: str = ""
    api_key_env: str = ""  # the variable holding this install's key, when the file has none
    postgres: str = ""     # namespace/name in the cluster, or a host
    redis: str = ""        # namespace/name in the cluster, or a host
    smithdb_postgres: str = ""  # SmithDB's metastore: namespace/name, or a host
    tunnel: str = ""       # the command that opens a tunnel to the cluster (shown, never run)
    refresh_seconds: str = ""  # the dashboard's starting refresh rate (u/U change it live)
    api_key_cmd: str = ""  # a command that prints this install's key
    api_key: Secret = field(default_factory=lambda: Secret(None), compare=False)
    path: Path | None = field(default=None, repr=False, compare=False)
    ignored: list[str] = field(default_factory=list, repr=False, compare=False)

    def settings(self) -> dict[str, str]:
        """The plain settings that are set; never the key itself."""
        return {s: getattr(self, s) for s in SETTINGS if getattr(self, s)}

    def key_source(self) -> str:
        """Where this connection's API key comes from, without the key."""
        if self.api_key:
            return "the file"
        if self.api_key_cmd:
            return "a command"
        return f"${self.api_key_env or 'LANGSMITH_API_KEY'}"


SETTINGS = [f.name for f in fields(Connection) if f.name not in ("api_key", "path", "ignored")]


def line_key(setting: str) -> str:
    return KEYS.get(setting, setting.upper())


_BY_LINE = {line_key(s): s for s in [*SETTINGS, "api_key"]}


def config_dir(env: dict[str, str] | None = None) -> Path:
    """The root folder of connections."""
    env = os.environ if env is None else env
    if env.get("SMITHTOP_HOME"):
        return Path(env["SMITHTOP_HOME"]).expanduser()
    base = Path(env["XDG_CONFIG_HOME"]).expanduser() if env.get("XDG_CONFIG_HOME") \
        else Path("~/.config").expanduser()
    return base / "smithtop"


def find_dir(given: str | None = None, cwd: Path | None = None,
             env: dict[str, str] | None = None) -> Path:
    """The folder to use: --dir, else the nearest .smithtop/ upwards, else the root."""
    root = config_dir(env)
    if given:
        d = Path(given).expanduser().resolve()
        if d.name != LOCAL and d != root.resolve() and not (d / MARKER).exists():
            raise StoreError(f"{d} isn't a smithtop folder: use one named {LOCAL}, the root "
                             f"folder ({root}), or put an empty {MARKER} file in it")
        return d
    here = (cwd or Path.cwd()).resolve()
    for d in (here, *here.parents):
        if (d / LOCAL).is_dir():
            return d / LOCAL
    return root


def _unquote(raw: str) -> str:
    if len(raw) >= 2 and raw[0] == raw[-1] and raw[0] in "'\"":
        body = raw[1:-1]
        return body if raw[0] == "'" else re.sub(r"\\(.)", r"\1", body)
    return re.sub(r"\s+#.*$", "", raw)  # an unquoted value ends at a comment


def _quote(value: str) -> str:
    if re.fullmatch(r"[A-Za-z0-9_./:@%+,=-]*", value):
        return value
    return '"' + value.replace("\\", "\\\\").replace('"', '\\"').replace("$", "\\$") + '"'


def parse(text: str) -> dict[str, str]:
    """KEY=VALUE lines; comments, blank lines and anything else are skipped."""
    out: dict[str, str] = {}
    for line in text.splitlines():
        if line.lstrip().startswith("#"):
            continue
        m = _LINE.match(line)
        if m:
            out[m.group(1)] = _unquote(m.group(2))
    return out


def read(path: Path) -> Connection | None:
    """The connection in a file, or None when it doesn't set CLOUD and CLUSTER_ENDPOINT."""
    values = parse(path.read_text(errors="replace"))
    if not values.get("CLOUD") or not values.get("CLUSTER_ENDPOINT"):
        return None
    conn = Connection(cloud="", cluster_endpoint="", path=path)
    for key, value in values.items():
        setting = _BY_LINE.get(key)
        if setting is None:
            conn.ignored.append(key)
        elif setting == "api_key":
            conn.api_key = Secret(value)
        else:
            if setting in PATHS and value:
                value = str((path.parent / Path(value).expanduser()).resolve())
            setattr(conn, setting, value)
    conn.cloud = conn.cloud.lower()
    return conn


def render(conn: Connection, old: str = "") -> str:
    """The file for a connection, keeping the old file's comments, order and other lines."""
    want = {line_key(s): v for s, v in conn.settings().items()}
    if conn.api_key:
        want["LANGSMITH_API_KEY"] = conn.api_key.get() or ""
    out, seen = [], set()
    for line in old.splitlines():
        m = None if line.lstrip().startswith("#") else _LINE.match(line)
        key = m.group(1) if m else None
        if key not in _BY_LINE:
            out.append(line)
        elif key in want and key not in seen:
            out.append(f"{key}={_quote(want[key])}")
            seen.add(key)
    if not old:
        out.append("# smithtop connection: KEY=VALUE lines (smithtop show lists them)")
    out += [f"{k}={_quote(v)}" for k, v in want.items() if k not in seen]
    return "\n".join(out).rstrip("\n") + "\n"


def exposed(path: Path) -> str | None:
    """Why a file holding a key isn't private enough to use, or None."""
    try:
        mode = path.stat().st_mode
    except OSError as e:
        return f"can't read {path}: {e.strerror}"
    if mode & 0o077:
        return f"{path} holds an API key but others can read it: chmod 600 '{path}'"
    git = shutil.which("git")
    if git:
        try:
            inside = subprocess.run([git, "-C", str(path.parent), "rev-parse",
                                     "--is-inside-work-tree"],
                                    capture_output=True, text=True, timeout=10)
            # A tracked file is never "ignored", so this refuses one git tracks too.
            if inside.returncode == 0 and inside.stdout.strip() == "true" and subprocess.run(
                    [git, "-C", str(path.parent), "check-ignore", "-q", path.name],
                    capture_output=True, timeout=10).returncode != 0:
                return (f"{path} holds an API key but git doesn't ignore it: add it to a "
                        f".gitignore (smithtop add writes one in a {LOCAL}/ folder)")
        except (OSError, subprocess.TimeoutExpired):
            pass
    return None


def run_key_command(cmd: str, cwd: Path | None = None, timeout: float = 30) -> str:
    """The key a LANGSMITH_API_KEY_CMD prints. Its output is never shown."""
    try:
        done = subprocess.run(shlex.split(cmd), capture_output=True, text=True,
                              timeout=timeout, cwd=cwd)
    except (OSError, ValueError, subprocess.TimeoutExpired) as e:
        raise StoreError(f"LANGSMITH_API_KEY_CMD failed to run: {type(e).__name__}") from None
    if done.returncode != 0:
        raise StoreError(f"LANGSMITH_API_KEY_CMD exited {done.returncode}")
    lines = done.stdout.strip().splitlines()
    if not lines:
        raise StoreError("LANGSMITH_API_KEY_CMD printed nothing")
    return lines[0].strip()


def _private_write(path: Path, text: str) -> None:
    tmp = path.with_name(f".{path.name}.tmp")
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as f:
        f.write(text)
    os.chmod(tmp, 0o600)
    tmp.replace(path)


class Store:
    """The folder of NAME.env files. Changes are written by save()."""

    def __init__(self, directory: Path | None = None):
        self.path = directory or config_dir()
        self.active: str = ""
        self.connections: dict[str, Connection] = {}
        self.skipped: list[str] = []   # .env files that aren't connections
        self.migrated: list[str] = []
        self._changed: set[str] = set()
        self._removed: set[str] = set()
        self._active_changed = False
        if self.path.is_dir():
            self._load()
        if not self.connections and (self.path / OLD_FILE).is_file():
            self._migrate()

    def file(self, name: str) -> Path:
        return self.path / f"{name}{SUFFIX}"

    def _load(self) -> None:
        for p in sorted(self.path.glob(f"*{SUFFIX}")):
            name = p.name[:-len(SUFFIX)]
            conn = read(p) if p.is_file() and NAME.match(name) else None
            if conn is None:
                self.skipped.append(p.name)
            else:
                self.connections[name] = conn
        try:
            self.active = (self.path / ACTIVE).read_text().strip()
        except OSError:
            self.active = ""
        if self.active not in self.connections:
            self.active = ""

    def _migrate(self) -> None:
        """Turns the old connections.toml into NAME.env files, keeping it as .bak."""
        old = self.path / OLD_FILE
        try:
            data = tomllib.loads(old.read_text())
        except tomllib.TOMLDecodeError as e:
            raise StoreError(f"{old}: {e}") from None
        for name, body in (data.get("connections") or {}).items():
            body = {k: str(v) for k, v in body.items() if k in SETTINGS}
            if not NAME.match(name) or not body.get("cloud") or not body.get("cluster_endpoint"):
                continue
            self.connections[name] = Connection(**body)
            self._changed.add(name)
            self.migrated.append(name)
        active = str(data.get("active") or "")
        if active in self.connections:
            self.active, self._active_changed = active, True
        self.save()
        old.replace(old.with_name(OLD_FILE + ".bak"))

    def get(self, name: str) -> Connection:
        if name not in self.connections:
            known = ", ".join(sorted(self.connections)) or "none saved"
            raise StoreError(f"no connection named {name} in {self.path} ({known})")
        return self.connections[name]

    def add(self, name: str, conn: Connection, replace: bool = False) -> None:
        if not NAME.match(name):
            raise StoreError("a connection name is letters, digits, '.', '_' or '-', "
                             "starting with a letter or digit")
        if name in self.connections and not replace:
            raise StoreError(f"{name} already exists (add --replace to overwrite it)")
        old = self.connections.get(name)
        if old is not None:
            conn.path = old.path
        self.connections[name] = conn
        self._changed.add(name)
        self._removed.discard(name)
        if not self.active:
            self.use(name)

    def use(self, name: str) -> None:
        self.get(name)
        self.active, self._active_changed = name, True

    def remove(self, name: str) -> None:
        self.get(name)
        del self.connections[name]
        self._changed.discard(name)
        self._removed.add(name)
        if self.active == name:
            self.active, self._active_changed = "", True

    def _make_dir(self) -> None:
        new = not self.path.is_dir()
        self.path.mkdir(mode=0o700, parents=True, exist_ok=True)
        if new:
            os.chmod(self.path, 0o700)
        if self.path.name == LOCAL and not (self.path / ".gitignore").exists():
            # The folder holds keys: keep all of it out of git.
            (self.path / ".gitignore").write_text("# smithtop connections hold API keys\n*\n")

    def save(self) -> None:
        if self._changed or self._active_changed:
            self._make_dir()
        for name in sorted(self._changed):
            target = self.file(name)
            old = target.read_text() if target.is_file() else ""
            _private_write(target, render(self.connections[name], old))
            self.connections[name].path = target
        for name in self._removed:
            self.file(name).unlink(missing_ok=True)
        if self._active_changed:
            if self.active:
                (self.path / ACTIVE).write_text(self.active + "\n")
            else:
                (self.path / ACTIVE).unlink(missing_ok=True)
        self._changed.clear()
        self._removed.clear()
        self._active_changed = False

    def hidden(self) -> set[str]:
        """The connections the fleet view leaves out. New ones are shown."""
        try:
            lines = (self.path / HIDDEN).read_text().splitlines()
        except OSError:
            return set()
        return {n.strip() for n in lines if n.strip() in self.connections}

    def set_hidden(self, names: set[str]) -> None:
        names = {n for n in names if n in self.connections}
        if not names:
            (self.path / HIDDEN).unlink(missing_ok=True)
            return
        self._make_dir()
        (self.path / HIDDEN).write_text("".join(f"{n}\n" for n in sorted(names)))
