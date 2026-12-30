"""Saved connections: a folder of NAME.env files, one per install, as k9s keeps
its settings per context.

Each file names a kubeconfig context and holds what smithtop can't learn from
the cluster, as KEY=VALUE lines:

    KUBECONFIG=~/.kube/langsmith-prod  the kubeconfig file (default $KUBECONFIG)
    CONTEXT=prod                       the context in it (default its current-context)
    CLOUD=, SERVICE_ACCOUNT=, CA_BUNDLE=, LANGSMITH_VERSION=,
    POSTGRES=, REDIS=, SMITHDB_POSTGRES=, TUNNEL=, REFRESH_SECONDS=
    LANGSMITH_API_KEY=lsv2_...        this install's key, or
    LANGSMITH_API_KEY_CMD=...         a command that prints it, or
    LANGSMITH_API_KEY_ENV=NAME        the environment variable that holds it

A file counts as a connection only when it sets KUBECONFIG or CONTEXT, so other
files in the folder are left alone. Relative paths are relative to the file's
folder. The files are read as data: nothing is put in the environment.

`smithtop` alone reads the context kubectl points at, and uses the settings of
the saved connection for that context, if there is one. `smithtop -C NAME` and
the fleet view read saved connections by name.

Two settings choose a command smithtop runs: LANGSMITH_API_KEY_CMD at startup and
KUBECONFIG (whose exec plugin signs in). Two more choose where an API key goes:
LANGSMITH_URL (the host it is sent to) and LANGSMITH_API_KEY_ENV (which variable
of this shell is sent). So all four are honoured only from a trusted folder: the
root folder, or one named with --dir. TUNNEL is never run, only shown
when the cluster doesn't answer, so it may come from any folder. A .smithtop/ found by walking up from the
working directory is not trusted, because a cloned repository could carry one.
Even then, the file and its folder must be owned by the current user and not
writable by group or others.

Which folder: --dir PATH, else the nearest .smithtop/ at or above the working
directory, else the root folder ($SMITHTOP_HOME, else
$XDG_CONFIG_HOME/smithtop, else ~/.config/smithtop). The connections `smithtop
fleet` leaves out are in the folder's `fleet-hidden` file.

A file that holds a key must be private, as ssh insists for its keys: readable
by its owner only, and, inside a git work tree, ignored by git.
"""

from __future__ import annotations

import os
import re
import shlex
import subprocess
import tempfile
from dataclasses import dataclass, field, fields
from pathlib import Path

from .config import Secret
from .errors import printable

NAME = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_.-]{0,62}$")
SUFFIX = ".env"
HIDDEN = "fleet-hidden"      # connections the fleet view leaves out, one name a line
LOCAL = ".smithtop"          # a project's own folder of connections
MARKER = ".smithtop-dir"     # makes any folder acceptable to --dir
# The line that sets each setting, where it isn't the setting's name in capitals.
KEYS = {"api_key": "LANGSMITH_API_KEY", "api_key_cmd": "LANGSMITH_API_KEY_CMD",
        "api_key_env": "LANGSMITH_API_KEY_ENV"}
PATHS = ("kubeconfig", "ca_bundle")
_LINE = re.compile(r"^\s*(?:export\s+)?([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.*?)\s*$")


class StoreError(Exception):
    """A connection that doesn't exist, can't be saved or is malformed."""


@dataclass
class Connection:
    kubeconfig: str = ""         # the kubeconfig file; blank: $KUBECONFIG, then ~/.kube/config
    context: str = ""            # the context in it; blank: its current-context
    cloud: str = ""              # kubernetes, aws, gcp or openshift; blank: detected
    service_account: str = ""    # cloud metrics: the GCP SA to act as; the AWS profile or role ARN
    ca_bundle: str = ""          # PEM file for an install whose certificate is from a private CA
    langsmith_version: str = ""
    langsmith_url: str = ""      # the install's URL; blank: the one its backends name
    api_key_env: str = ""  # the variable holding this install's key, when the file has none
    postgres: str = ""     # namespace/name in the cluster, or a host
    redis: str = ""        # namespace/name in the cluster, or a host
    smithdb_postgres: str = ""  # SmithDB's metastore: namespace/name, or a host
    tunnel: str = ""       # the command that opens a tunnel to the cluster: shown when it doesn't answer, never run
    refresh_seconds: str = ""  # the dashboard's starting refresh rate (u/U change it live)
    api_key_cmd: str = ""  # a command that prints this install's key
    placeholders: str = ""  # off: no boxes for missing features (p changes it live); blank: on
    api_key: Secret = field(default_factory=lambda: Secret(None), compare=False)
    path: Path | None = field(default=None, repr=False, compare=False)
    ignored: list[str] = field(default_factory=list, repr=False, compare=False)
    trusted: bool = field(default=True, repr=False, compare=False)  # its folder may run commands

    def matches(self, context: str, kubeconfig: Path) -> bool:
        """Whether this connection is for that context in that kubeconfig file. A k3s
        kubeconfig's context is always `default`, so the file decides between them.
        A connection without CONTEXT matches nothing here: after `kubectl config
        use-context other` it would have sent this install's saved API key to another
        install. It is reached by -C NAME only."""
        if self.context != context:
            return False
        if self.kubeconfig:
            return Path(self.kubeconfig).expanduser().resolve() == kubeconfig.resolve()
        return True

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


SETTINGS = [f.name for f in fields(Connection) if f.name not in ("api_key", "path", "ignored", "trusted")]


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


def trusted_folder(folder: Path, given: str | None, env: dict[str, str] | None = None) -> bool:
    """Whether a folder may supply commands to run: named with --dir, or the root.

    A .smithtop/ found by walking up from the working directory is not, since
    cloning a repository would otherwise run whatever its TUNNEL or
    LANGSMITH_API_KEY_CMD says.
    """
    return bool(given) or folder.resolve() == config_dir(env).resolve()


_CHOOSES = {"LANGSMITH_API_KEY_CMD": "chooses a command to run",
            "KUBECONFIG": "chooses a command to run (its exec plugin)",
            "LANGSMITH_URL": "chooses where the API key is sent",
            "LANGSMITH_API_KEY_ENV": "chooses which variable is sent as the API key"}


def command_refusal(conn: Connection) -> str | None:
    """Why this connection's trusted settings may not be used, or None: the commands
    (LANGSMITH_API_KEY_CMD, and the exec plugin of the KUBECONFIG it names) and where an
    API key goes (LANGSMITH_URL, LANGSMITH_API_KEY_ENV)."""
    which = [k for k, v in (("LANGSMITH_API_KEY_CMD", conn.api_key_cmd),
                            ("KUBECONFIG", conn.kubeconfig),
                            ("LANGSMITH_URL", conn.langsmith_url),
                            ("LANGSMITH_API_KEY_ENV", conn.api_key_env)) if v]
    if not which:
        return None
    where = conn.path or Path("this connection")
    named = " and ".join(which)
    what = ("choose a command to run or where an API key goes"
            if len(which) > 1 else _CHOOSES[which[0]])
    if not conn.trusted:
        return (f"{where} sets {named}, which {what}, and its folder was found "
                f"from the working directory, not chosen: pass --dir '{where.parent}' to "
                "trust it, or move the connection to the root folder")
    if conn.path is not None:
        for p in (conn.path, conn.path.parent):
            try:
                st = p.stat()
            except OSError as e:
                return f"can't read {p}: {e.strerror}"
            if st.st_uid != os.getuid() or st.st_mode & 0o022:
                return (f"{conn.path} sets {named}, which {what}, but {p} is "
                        "not owned by you or is writable by others: chmod go-w it")
    return None


def _unquote(raw: str) -> str:
    if raw[:1] in ("'", '"'):
        quote, i = raw[0], 1
        while i < len(raw) and raw[i] != quote:
            i += 2 if quote == '"' and raw[i] == "\\" else 1
        # Only a comment may follow the closing quote; else it isn't a quoted value.
        if i < len(raw) and re.fullmatch(r"\s*(#.*)?", raw[i + 1:]):
            body = raw[1:i]
            return body if quote == "'" else re.sub(r"\\(.)", r"\1", body)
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
            # A cloned repository's file is printed by show, --check and the menus: no
            # escape sequence in it reaches the terminal.
            out[m.group(1)] = printable(_unquote(m.group(2)))
    return out


def read(path: Path) -> Connection | None:
    """The connection in a file, or None when it sets neither KUBECONFIG nor CONTEXT."""
    values = parse(path.read_text(errors="replace"))
    if not values.get("KUBECONFIG") and not values.get("CONTEXT"):
        return None
    conn = Connection(path=path)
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
    return unignored(path)


def unignored(path: Path) -> str | None:
    """Why git could commit a key at path (tracked, or not ignored), or None. The file need
    not exist yet, so a key is checked before it is written."""
    from .cloud.kubeconfig import on_path  # here: importing cloud loads every adapter

    # Never from the working directory: on Windows a bare name is looked for there first,
    # and that can be the cloned repository holding this file.
    git = on_path("git")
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
    # A fixed temp name opened with O_TRUNC followed a planted symlink and wrote the
    # key through it; mkstemp creates a new 0600 file exclusively.
    fd, tmp = tempfile.mkstemp(dir=path.parent, prefix=f".{path.name}.", suffix=".tmp")
    try:
        with os.fdopen(fd, "w") as f:
            f.write(text)
        os.replace(tmp, path)
    except BaseException:
        Path(tmp).unlink(missing_ok=True)
        raise


class Store:
    """The folder of NAME.env files. Changes are written by save()."""

    def __init__(self, directory: Path | None = None, trusted: bool = True):
        """trusted: whether the folder may supply commands; main() passes False for a
        .smithtop/ found by walking up (see trusted_folder)."""
        self.path = directory or config_dir()
        self.trusted = trusted
        self.connections: dict[str, Connection] = {}
        self.skipped: list[str] = []   # .env files that aren't connections
        self.old_format: list[str] = []  # skipped files that set CLUSTER_ENDPOINT (before KUBECONFIG and CONTEXT)
        self._changed: set[str] = set()
        self._removed: set[str] = set()
        if self.path.is_dir():
            self._load()

    def file(self, name: str) -> Path:
        return self.path / f"{name}{SUFFIX}"

    def _load(self) -> None:
        for p in sorted(self.path.glob(f"*{SUFFIX}")):
            name = p.name[:-len(SUFFIX)]
            conn = read(p) if p.is_file() and NAME.match(name) else None
            if conn is None:
                self.skipped.append(p.name)
                if p.is_file() and "CLUSTER_ENDPOINT" in parse(p.read_text(errors="replace")):
                    self.old_format.append(p.name)
            else:
                conn.trusted = self.trusted
                self.connections[name] = conn

    def for_context(self, context: str, kubeconfig: Path) -> str:
        """The saved connection for that context in that file, or "" when none is."""
        found = [n for n, c in sorted(self.connections.items()) if c.matches(context, kubeconfig)]
        if len(found) > 1:
            raise StoreError(f"{', '.join(found)} are all for context {context}: pick one with "
                             "-C NAME, or set KUBECONFIG in them to tell them apart")
        return found[0] if found else ""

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
        elif self.file(name).exists():
            # An old-format file isn't loaded, so overwriting it silently dropped its saved key.
            raise StoreError(f"{self.file(name)} exists but is not a connection (an old format "
                             "or another tool's file): move or delete it, or pick another name")
        self.connections[name] = conn
        self._changed.add(name)
        self._removed.discard(name)

    def remove(self, name: str) -> None:
        self.get(name)
        del self.connections[name]
        self._changed.discard(name)
        self._removed.add(name)

    def _make_dir(self) -> None:
        new = not self.path.is_dir()
        self.path.mkdir(mode=0o700, parents=True, exist_ok=True)
        if new:
            os.chmod(self.path, 0o700)
        if self.path.name == LOCAL and not (self.path / ".gitignore").exists():
            # The folder holds keys: keep all of it out of git.
            (self.path / ".gitignore").write_text("# smithtop connections hold API keys\n*\n")

    def save(self) -> None:
        if self._changed:
            self._make_dir()
        for name in sorted(self._changed):
            # Checked before anything is written: a key in a file git can commit is one
            # `git commit -a` away from everyone who reads the repository.
            if self.connections[name].api_key.get() and (why := unignored(self.file(name))):
                raise StoreError(f"{why}. Nothing was saved")
        for name in sorted(self._changed):
            target = self.file(name)
            old = target.read_text() if target.is_file() else ""
            _private_write(target, render(self.connections[name], old))
            self.connections[name].path = target
        for name in self._removed:
            self.file(name).unlink(missing_ok=True)
        self._changed.clear()
        self._removed.clear()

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
        _private_write(self.path / HIDDEN, "".join(f"{n}\n" for n in sorted(names)))
