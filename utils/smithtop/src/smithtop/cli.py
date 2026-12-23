"""Command line entry point.

    smithtop [-C NAME ... | --all] [--check | --once] [-t TAB]   the dashboard
    smithtop fleet                                               every connection, one page
    smithtop config                                              a menu of everything below
    smithtop [--dir PATH] ls | show | add | edit | rm            saved connections
"""

from __future__ import annotations

import argparse
import getpass
import os
import re
import signal
import sys
import webbrowser
from collections.abc import Callable
from dataclasses import dataclass, field, replace
from pathlib import Path

import truststore
from rich import box
from rich.console import Console, RenderableType
from rich.markup import escape
from rich.table import Table

from . import __version__, menu, preflight, reach, settings, theme
from .cloud import KubeAPI, detect, known_cloud, make_adapter
from .cloud import kubeconfig as kc
from .config import CLOUDS, Config, ConfigError, LangSmithConfig, Secret, load_config, on_off
from .connections import (
    LOCAL,
    NAME,
    SETTINGS,
    Connection,
    Store,
    StoreError,
    config_dir,
    find_dir,
    line_key,
    trusted_folder,
)
from .dashboard import TABS, Runtime, build_panels, run_check, run_dashboard, tab_index
from .errors import PanelError
from .langsmith import LangSmithClient

Ask = Callable[[str], str]
# The clouds whose metrics need an identity to act as, and the question that asks for it.
IDENTITY = {
    "gcp": ("Service account to act as", "your own credentials"),
    "aws": ("AWS profile, or IAM role ARN to assume", "your default AWS credentials ($AWS_PROFILE)"),
}
TYPE_IT, LEAVE_IT = "Type an address (namespace/name or host)…", "Leave it not visible"
# For each of LangSmith's datastores the cluster hides, the Services that might be it.
@dataclass
class Found:
    """What `add` learns from the cluster: the install's URL, and for each of
    LangSmith's datastores the cluster hides, the Services that might be it."""
    url: str = ""
    hidden: dict[str, list[str]] = field(default_factory=dict)


Look = Callable[[Connection], Found]


class Net:
    """Everything the CLI learns from the network, replaceable in tests."""

    def __init__(self, probe: reach.Probe | None = None,
                 tunnels: Callable[[], list[str]] | None = None, look: Look | None = None,
                 checks: Callable[[Config], list[preflight.Problem]] | None = None,
                 tls: Callable[[str, str], str | None] | None = None,
                 detect: Callable[[Connection], str] | None = None,
                 needs: Callable[[str], list[preflight.Need]] | None = None):
        self.probe = probe or reach.problem
        self.tunnels = tunnels or reach.running_tunnels
        self.look = look or _look
        self.checks = checks or preflight.checks
        self.tls = tls or reach.tls_problem
        self.detect = detect or _detect
        self.needs = needs or preflight.environment


def _creds(conn: Connection) -> kc.KubeCredentials:
    try:
        return kc.load(conn.kubeconfig, conn.context)
    except PanelError as e:
        raise StoreError(str(e)) from None


def _detect(conn: Connection) -> str:
    """The adapter that fits the cluster, asking its API server when the kubeconfig
    doesn't say."""
    return detect(KubeAPI(_creds(conn)))


def _look(conn: Connection) -> Found:
    from . import kube

    cfg = Config(kubeconfig=conn.kubeconfig, context=conn.context, cloud=conn.cloud,
                 service_account=conn.service_account,
                 langsmith=LangSmithConfig(ca_bundle=conn.ca_bundle))
    adapter = make_adapter(cfg)
    get = adapter.kube_get
    inst = kube.discover(get, url_override=conn.langsmith_url)
    # Merged guesses are still guesses: add asks about them too.
    hidden = sorted({kube.location_key(d) for d in inst.datastores
                     if d.where == "hidden" or d.unconfirmed}
                    - {""})
    found = [(c.kind, c.location) for c in kube.suggest_datastores(get)] if hidden else []
    if hidden:
        try:
            found += adapter.datastore_candidates()
        except PanelError:
            pass  # the cloud's own list is a bonus; the cluster's Services are still offered
    return Found(inst.langsmith_url, {k: _likely(k, [where for kind, where in found
                                                     if kind == kube.LOCATIONS[k][0]])
                                      for k in hidden})


def _likely(key: str, places: list[str]) -> list[str]:
    """SmithDB's metastore first for its own setting, and last for LangSmith's Postgres."""
    smithdb = [p for p in places if "smithdb" in p.lower() or "metastore" in p.lower()]
    other = [p for p in places if p not in smithdb]
    return smithdb + other if key == "smithdb_postgres" else other + smithdb


def _parser() -> argparse.ArgumentParser:
    ap = argparse.ArgumentParser(
        prog="smithtop",
        description="Read-only terminal dashboard for a self-hosted LangSmith install. "
                    "With no command it opens the dashboard on the kubeconfig context kubectl "
                    "points at, as k9s does.")
    ap.add_argument("-C", "--connection", metavar="NAME", action="append",
                    help="use this saved connection instead of the current context. Repeat it to "
                         "watch several at once ([ and ] switch between them)")
    ap.add_argument("--all", action="store_true",
                    help="watch every connection in the folder at once")
    ap.add_argument("--dir", metavar="PATH",
                    help=f"folder of connections (default: the nearest {LOCAL}/ at or above "
                         "this folder, else ~/.config/smithtop)")
    mode = ap.add_mutually_exclusive_group()
    mode.add_argument("--check", action="store_true",
                      help="report which panels the credentials can reach, then exit")
    mode.add_argument("--once", action="store_true",
                      help="draw the dashboard once and exit (no full-screen mode)")
    ap.add_argument("--kubeconfig", metavar="FILE",
                    help="the kubeconfig to read (default: $KUBECONFIG, then ~/.kube/config, "
                         "then the files in ~/.kube the install modules write, if kubectl has "
                         "no current context)")
    ap.add_argument("--context", metavar="NAME",
                    help="the kubeconfig context to read (default: its current-context)")
    ap.add_argument("--cloud", choices=CLOUDS,
                    help="the adapter to use (default: detected from the cluster)")
    ap.add_argument("--sa", dest="service_account",
                    help="the cloud identity for cloud metrics: a GCP service account "
                         "email, or an AWS profile name or role ARN")
    ap.add_argument("--ca", dest="ca_bundle", metavar="PEM",
                    help="CA bundle to trust instead of this machine's own store, for an install "
                         "whose certificate that store doesn't know")
    ap.add_argument("--langsmith-version", help="LangSmith version (default: detected)")
    ap.add_argument("--postgres", metavar="WHERE",
                    help="LangSmith's Postgres: namespace/name in the cluster, or a host")
    ap.add_argument("--redis", metavar="WHERE",
                    help="LangSmith's Redis: namespace/name in the cluster, or a host")
    ap.add_argument("--smithdb-postgres", metavar="WHERE",
                    help="SmithDB's metastore Postgres: namespace/name, or a host")
    ap.add_argument("-t", "--tab", help="tab to open on (or the only tab --once draws): "
                    + ", ".join(t.lower() for t, _ in TABS))
    ap.add_argument("-i", "--interval", type=float,
                    help="refresh rate to start at, in seconds. u/U change it live. Default: "
                         "the connection's refresh_seconds, else 10")
    ap.add_argument("--version", action="version", version=__version__)

    # Saved connections: a folder of NAME.env files, one per kubeconfig context.
    cs = ap.add_subparsers(dest="command", metavar="COMMAND")
    cs.add_parser("config", help="a full-screen menu: every connection and everything "
                                 "these commands do")
    fl = cs.add_parser("fleet", help="every connection on one page (v picks which are shown)")
    fl.add_argument("--test", action="store_true",
                    help="add made-up clusters in every state a card can show, to try the "
                         "view. They touch nothing and aren't saved")
    cs.add_parser("ls", aliases=["list"], help="list connections (● marks the one for the current context)")
    cs.add_parser("show", help="one connection's settings (default: the one for the "
                               "current context)") \
        .add_argument("name", nargs="?")
    cs.add_parser("add", help="save a connection, answering a few questions") \
        .add_argument("name", nargs="?")
    ed = cs.add_parser("edit", help="change a connection's settings (default: the one for the "
                            "current context)",
                       description="With no SETTING=VALUE, pick settings from a list and change "
                                   "them one at a time. An empty VALUE clears a setting. "
                                   "Settings: " + ", ".join(FIELDS))
    ed.add_argument("name", nargs="?")
    ed.add_argument("changes", nargs="*", metavar="SETTING=VALUE")
    rm = cs.add_parser("rm", aliases=["remove"], help="delete a saved connection")
    rm.add_argument("name")
    rm.add_argument("-y", "--yes", action="store_true", help="don't ask to confirm")
    return ap


def _exit_on_hangup() -> None:
    """Turns SIGTERM and SIGHUP into SystemExit: atexit, which removes the temporary client
    key files, doesn't run on a default signal death, and closing the terminal left them
    (and the screen) behind."""
    def leave(signum: int, frame: object) -> None:
        raise SystemExit(128 + signum)
    for name in ("SIGTERM", "SIGHUP"):
        if sig := getattr(signal, name, None):
            try:
                signal.signal(sig, leave)
            except ValueError:  # not the main thread
                pass


def main(argv: list[str] | None = None, *, store: Store | None = None, ask: Ask = input,
         interactive: bool | None = None, console: Console | None = None,
         net: Net | None = None, pick: menu.Pick | None = None,
         secret: Ask | None = None, screen: menu.Screen | None = None) -> int:
    """secret asks for an API key without echoing it (default: getpass in a terminal);
    screen draws the bigger menus (default: in place in the terminal, when there is one)."""
    args = _parser().parse_args(argv)
    _exit_on_hangup()
    # requests trusts certifi's bundle alone, so an install behind the company's own CA
    # failed TLS on a machine whose browser trusted it: use the operating system's store.
    truststore.inject_into_ssl()
    console = console or Console(highlight=False)
    if interactive is None:
        interactive = sys.stdin.isatty()
    net = net or Net()
    try:
        if store is None:
            folder = find_dir(args.dir)
            store = Store(folder, trusted_folder(folder, args.dir))
        if pick is None:
            pick = (menu.terminal_pick if interactive and ask is input and menu.can_draw()
                    else menu.numbered_pick(ask, console.print))
        secret = secret or (getpass.getpass if ask is input else ask)
        # The full-screen commands hold a chosen palette's colour on the whole window from
        # their first screen to the end, prompts between screens included.
        if not args.command:
            with theme.terminal_ground():
                return _run(args, store, console, net, pick if interactive else None, secret)
        if args.command == "fleet":
            with theme.terminal_ground():
                _fleet(args, store, console, net, secret, screen)
            return 0
        if args.command == "config":
            if screen is None and not (interactive and ask is input and menu.can_draw()):
                raise StoreError("config needs a terminal. Elsewhere use "
                                 "ls, show, add, edit and rm")
            with theme.terminal_ground():
                return ConfigMenu(args, store, console, net, ask, pick, secret,
                                  screen or menu.Screen(console=console)).run()
        action = {"list": "ls", "remove": "rm"}.get(args.command, args.command)
        if action in ("add", "edit"):
            run = _add if action == "add" else _edit
            return run(args, store, console, ask if interactive else None, net, pick,
                       secret=secret)
        return ACTIONS[action](args, store, console, ask if interactive else None)
    except (StoreError, ConfigError) as e:
        console.print(f"[{theme.FAIL}]error:[/] {e}")
        return 2
    except (EOFError, KeyboardInterrupt):
        console.print("\ncanceled, nothing changed")
        return 1
    except Exception as e:  # a reason, never a bare traceback
        console.print(f"[{theme.FAIL}]error:[/] {type(e).__name__}: {e}")
        console.print("run [bold]smithtop --check[/] to see what's missing. "
                      "Set SMITHTOP_DEBUG=1 for the full traceback")
        if os.environ.get("SMITHTOP_DEBUG"):
            raise
        return 1


# ------------------------------------------------------------------ dashboard

def _names(args: argparse.Namespace, store: Store) -> list[str]:
    """The connections to run: -C (repeatable), --all, else "" for the context kubectl
    points at (with its saved connection's settings, when one is for it)."""
    if args.all:
        if not store.connections:
            raise StoreError(f"no connections in {store.path}: add one with smithtop add")
        return sorted(store.connections)
    if args.connection:
        names = list(dict.fromkeys(n for c in args.connection for n in c.split(",") if n))
        for n in names:
            store.get(n)
        return names
    return [""]


def _current(args: argparse.Namespace, store: Store) -> tuple[str, str]:
    """(saved connection, context) for the kubeconfig context the flags or kubectl name."""
    try:
        creds = kc.load(args.kubeconfig or "", args.context or "")
    except PanelError as e:
        raise ConfigError(str(e)) from None
    return store.for_context(creds.context, creds.file), creds.context


def _current_name(args: argparse.Namespace, store: Store) -> str:
    """The saved connection for the current context, or "" when none is or kubectl
    has no context to point at: a mark in a list, never a reason to stop."""
    try:
        return _current(args, store)[0]
    except (ConfigError, StoreError):
        return ""


OVERRIDES = ("kubeconfig", "context", "cloud", "service_account", "ca_bundle",
             "langsmith_version", "postgres", "redis", "smithdb_postgres")


def _runtime(name: str, args: argparse.Namespace, store: Store, console: Console, net: Net,
             many: bool) -> Runtime:
    """One connection, ready to fetch; or, when several run, one that says why it can't.

    A lone connection that can't start prints why and raises SystemExit(2). name ""
    is the context kubectl points at.
    """
    label = name
    try:
        if not name:
            name, label = _current(args, store)
            if not name and not store.trusted:
                # K saves a key for a context this folder has no connection for in the root
                # folder (see _save_key), so that is where to look for it next time.
                root = Store(config_dir())
                if name := root.for_context(label, kc.load(args.kubeconfig or "",
                                                           args.context or "").file):
                    store = root
        cfg = load_config(connection=(name, store.get(name)) if name else None,
                          overrides={} if many else {k: getattr(args, k) for k in OVERRIDES},
                          shared_env=not many)
    except ConfigError as e:
        if not many:
            raise
        return Runtime(label, None, error=[str(e)])
    if args.interval:
        cfg.refresh_seconds = max(2.0, args.interval)
    problems = net.checks(cfg)
    if not many and not _report(problems, console):
        raise SystemExit(2)
    if many and any(p.blocking for p in problems):
        return Runtime(label, cfg, error=[f"{p.what} · fix: {p.fix}" for p in problems
                                         if p.blocking])
    creds = kc.load(cfg.kubeconfig, cfg.context)
    host, port = creds.host_port
    # A context with a proxy-url is reached through it, so a direct try says nothing.
    why = None if creds.proxy else net.probe(host, port)
    if why:
        # The TUNNEL command is shown, never run: it would take this terminal.
        lines = reach.advice(why, cfg.tunnel, net.tunnels(), cfg.connection)
        if many:
            return Runtime(label, cfg, error=lines)
        for i, line in enumerate(lines):
            console.print(f"[{theme.FAIL}]{line}[/]" if i == 0 else line)
        raise SystemExit(2)
    try:
        panels, adapter = build_panels(cfg)
    except (ValueError, NotImplementedError) as e:
        if not many:
            console.print(f"[{theme.FAIL}]{e}[/]")
            raise SystemExit(2) from None
        return Runtime(label, cfg, error=[str(e)])
    return Runtime(label, cfg, panels, adapter)


def _discover(args: argparse.Namespace, console: Console, pick: menu.Pick | None) -> None:
    """Points args.kubeconfig at the file an install module wrote, when kubectl has none
    to use. One is used and named; several are picked from in a terminal, and listed
    with the export line to choose one without."""
    found = kc.stray(args.kubeconfig or "", context=args.context or "")
    if not found:
        return
    if len(found) == 1:
        chosen = found[0]
    elif pick is not None:
        chosen = found[pick("kubectl has no current context: which cluster?",
                            [f"{_home_path(c.path)}  context {c.context}  {c.host}" for c in found],
                            0)]
    else:
        listing = "\n".join(f"  {_home_path(c.path)}  (context {c.context}, {c.host})" for c in found)
        raise ConfigError("kubectl has no current context and several kubeconfigs are in ~/.kube:\n"
                          f"{listing}\npick one: export KUBECONFIG={_home_path(found[0].path)} "
                          "(or pass --kubeconfig)")
    args.kubeconfig = str(chosen.path)
    console.print(f"[{theme.LABEL}]using {_home_path(chosen.path)} "
                  "(no current context in $KUBECONFIG or ~/.kube/config)[/]")


def _run(args: argparse.Namespace, store: Store, console: Console, net: Net,
         pick: menu.Pick | None = None, secret: Ask | None = None) -> int:
    names = _names(args, store)
    many = len(names) > 1
    if names == [""]:
        _discover(args, console, pick)
    try:
        tab = tab_index(args.tab) if args.tab else None
    except ValueError as e:
        console.print(f"[{theme.FAIL}]{e}[/]")
        return 2
    if many:
        console.print(f"[{theme.LABEL}]starting {len(names)} connections from {store.path}...[/]")
    try:
        runtimes = [_runtime(n, args, store, console, net, many) for n in names]
    except SystemExit as e:
        return int(e.code or 0)
    if args.check:
        worst = 0
        for rt in runtimes:
            if many:
                console.rule(f"[bold]{rt.name}[/]")
            if rt.error:
                for line in rt.error:
                    console.print(f"[{theme.FAIL}]{line}[/]")
                worst = 2
                continue
            worst = max(worst, run_check(rt.cfg, rt.panels, rt.adapter, console))
        return worst
    run_dashboard(runtimes, once=args.once, tab=tab, console=console,
                  on_key=lambda rt: enter_key(rt, store, console, secret or getpass.getpass))
    return 0


def _report(problems: list[preflight.Problem], console: Console) -> bool:
    """Prints each problem with its fix; False when one of them blocks the run."""
    for p in problems:
        tag = f"[{theme.FAIL}]can't start:[/]" if p.blocking else f"[{theme.WARN}]warning:[/]"
        console.print(f"{tag} {p.what}\n  fix: {p.fix}")
    return not any(p.blocking for p in problems)


# ---------------------------------------------------------------- connections

def _skipped_files(store: Store, console: Console) -> None:
    for f in store.old_format:
        console.print(f"[{theme.WARN}]{f}: old format (CLUSTER_ENDPOINT): re-add with "
                      "smithtop add[/]")
    if others := [f for f in store.skipped if f not in store.old_format]:
        console.print(f"[{theme.LABEL}]not connections (no KUBECONFIG or CONTEXT): "
                      f"{', '.join(others)}[/]")


def _ls(args, store: Store, console: Console, ask) -> int:
    if not store.connections:
        console.print("no connections saved: add one with [bold]smithtop add[/]")
        _skipped_files(store, console)
        return 0
    here = _current_name(args, store)
    t = Table(box=box.SIMPLE_HEAD, header_style=theme.HEAD, pad_edge=False)
    for col in ("", "name", "context", "kubeconfig", "cloud", "identity", "CA bundle",
                "version", "API key from"):
        t.add_column(col, no_wrap=col in ("", "name", "context", "cloud"))
    for name, c in sorted(store.connections.items()):
        t.add_row(f"[{theme.OK}]●[/]" if name == here else "", name,
                  c.context or f"[{theme.LABEL}]current[/]", c.kubeconfig or f"[{theme.LABEL}]$KUBECONFIG[/]",
                  c.cloud or f"[{theme.LABEL}]detect[/]", c.service_account or f"[{theme.LABEL}]own credentials[/]",
                  c.ca_bundle or f"[{theme.LABEL}]system store[/]", c.langsmith_version or f"[{theme.LABEL}]detected[/]",
                  c.key_source())
    console.print(t)
    console.print(f"[{theme.LABEL}]{store.path}[/]")
    _skipped_files(store, console)
    return 0


def _show(args, store: Store, console: Console, ask) -> int:
    here = _current_name(args, store)
    name = args.name or here
    if not name:
        console.print("no saved connection for the current context: add one with "
                      "[bold]smithtop add[/]")
        return 1
    c = store.get(name)
    console.print(f"[bold]{name}[/]" + (f"  [{theme.OK}]● current context[/]" if name == here else "")
                  + f"  [{theme.LABEL}]{c.path or store.file(name)}[/]")
    for key in SETTINGS:
        value = getattr(c, key)
        console.print(f"  {line_key(key):<22} {value or _NONE}")
    console.print(f"  {'LANGSMITH_API_KEY':<22} {_masked(c)}")
    if c.ignored:
        console.print(f"  [{theme.WARN}]not smithtop settings, ignored: {', '.join(c.ignored)}[/]")
    return 0


_NONE = f"[{theme.LABEL}]-[/]"


def _masked(c: Connection) -> str:
    """Whether the file holds a key, and its kind (lsv2_pt_, lsv2_sk_), never the key."""
    key = c.api_key.get()
    if not key:
        return _NONE
    import re
    kind = re.match(r"^[a-z0-9]{2,8}_[a-z]{2,4}_", key)
    return f"set ({kind.group(0)}…)" if kind else "set"


def _yes(answer: str) -> bool:
    return answer.strip().lower() in ("y", "yes")


def _rm(args, store: Store, console: Console, ask: Ask | None) -> int:
    store.get(args.name)
    if not args.yes:
        if ask is None:
            raise StoreError("add --yes to remove without a prompt")
        if not _yes(ask(f"Remove connection {args.name}? [y/N] ")):
            console.print("kept")
            return 1
    store.remove(args.name)
    store.save()
    console.print(f"removed {args.name}")
    return 0


def _name_problem(name: str) -> str | None:
    return None if NAME.match(name) else (
        "a name is letters, digits, '.', '_' or '-', starting with a letter or digit")


def _ca_problem(path: str) -> str | None:
    if not path:
        return None
    p = Path(path).expanduser()
    if not p.is_file():
        return f"no file at {p}"
    try:
        if b"-----BEGIN CERTIFICATE-----" not in p.read_bytes()[:1_000_000]:
            return f"{p} has no PEM certificate in it"
    except OSError as e:
        return f"can't read {p}: {e.strerror}"
    return None


def _file_problem(path: str) -> str | None:
    return None if not path or Path(path).expanduser().is_file() else (
        f"no file at {Path(path).expanduser()}")


def _context_problem(context: str, kubeconfig: str) -> str | None:
    """Whether the kubeconfig has that context. A kubeconfig that can't be read is
    unknown, not wrong: the dashboard says why."""
    try:
        names, _ = kc.contexts(kubeconfig)
    except PanelError:
        return None
    return None if context in names else f"no context {context} in it (one of {', '.join(names)})"


def _reach(conn: Connection, was: Connection, q, ask: Ask, console: Console, net: Net) -> bool:
    """Checks the API server answers; on failure asks for the tunnel that reaches it.

    Returns whether the cluster answered, after any retries.
    """
    host, port = _creds(conn).host_port
    why = net.probe(host, port)
    if not why:
        conn.tunnel = was.tunnel
        return True
    console.print(f"  [{theme.WARN}]can't reach {host}:{port}: {why}[/]")
    running = net.tunnels()
    if running:
        console.print(f"  running now: {', '.join(running)}")
    conn.tunnel = q("Command that opens a tunnel to it, shown (never run) when it doesn't "
                    "answer (e.g. make -C ~/infra tunnel)", was.tunnel, blank="no tunnel")
    while True:
        answer = ask("Open the tunnel, then press Enter to check again (s to skip): ")
        if answer.strip().lower() in ("s", "skip"):
            return False
        why = net.probe(host, port)
        if not why:
            console.print(f"  [{theme.OK}]{host}:{port} answers[/]")
            return True
        console.print(f"  [{theme.WARN}]still can't reach it: {why}[/]")


def _trust(conn: Connection, url: str, q, console: Console, net: Net) -> None:
    """Checks the install's certificate with the CA bundle given; re-asks while it fails."""
    while url:
        why = net.tls(url, conn.ca_bundle)
        if not why:
            console.print(f"  [{theme.OK}]{url}: TLS verified[/]")
            return
        console.print(f"  [{theme.WARN}]the install at {url}: {why}[/]")
        console.print(f"  [{theme.LABEL}]trust its CA on this machine (the browser's store), "
                      "or give smithtop its CA bundle[/]")
        answer = q("CA bundle (PEM) that signs it", "", _ca_problem,
                   blank="skip it, and the LangSmith panels won't work")
        if not answer:
            return
        conn.ca_bundle = str(Path(answer).expanduser().resolve())


def _datastores(conn: Connection, was: Connection, hidden: dict[str, list[str]], q,
                console: Console, net: Net, pick: menu.Pick) -> None:
    """Asks where each datastore is, only when the cluster hides it.

    Offers the Services that look like each one, the address saved before, a
    typed answer for when none of them is right, and leaving it not visible.
    """
    from .kube import LOCATIONS

    for key in LOCATIONS:
        setattr(conn, key, getattr(was, key))
    keys = [k for k in LOCATIONS if k in hidden or getattr(was, k)]
    if not keys:
        console.print(f"  [{theme.LABEL}]the cluster shows where its datastores are[/]")
        return
    for kind in keys:
        seen = hidden.get(kind) or []
        label = LOCATIONS[kind][2]
        saved = getattr(was, kind)
        console.print(f"  {label} address is in a Secret smithtop doesn't read."
                      + (f" {len(seen)} Service{'s' if len(seen) != 1 else ''} look like it"
                         " (only a guess):" if seen else " No Service looks like it."))
        options = ([saved] if saved and saved not in seen else []) + seen + [TYPE_IT, LEAVE_IT]
        default = (options.index(saved) if saved else 0 if len(seen) == 1
                   else options.index(LEAVE_IT))
        choice = options[pick(f"Where {label} is", options, default)]
        if choice == TYPE_IT:
            choice = q(f"{label}: namespace/name or host", saved, blank="leave it not visible")
        setattr(conn, kind, "" if choice == LEAVE_IT else choice)


def _before(needs: list[preflight.Need], console: Console) -> None:
    """What add relies on from this shell, so a gap is fixed before the questions, not after."""
    console.print("[bold]Before you start[/], this shell needs:")
    for n in needs:
        mark = f"[{theme.OK}]✓[/]" if n.ok else (f"[{theme.FAIL}]✗[/]" if n.required else f"[{theme.WARN}]✗[/]")
        where = f" [{theme.LABEL}]· {n.cloud} only[/]" if n.cloud else ""
        console.print(f"  {mark} {n.what}{where}")
        if not n.ok:
            console.print(f"      [{theme.LABEL}]fix: {n.fix}[/]")
    console.print(f"  [{theme.LABEL}]· a tunnel or VPN to the cluster, if it's private "
                  "(add checks and asks for one)[/]")
    if any(not n.ok for n in needs):
        console.print(f"  [{theme.LABEL}]Press Ctrl-C to fix these first. Nothing is saved until the end.[/]")
    console.print()


def _asker(ask: Ask, console: Console):
    """q(question, default, check, blank): asks until check passes; blank takes the default."""
    def q(question: str, default: str = "", check: Callable[[str], str | None] | None = None,
          blank: str = "") -> str:
        hint = f" [{default}]" if default else (f" (blank: {blank})" if blank else "")
        while True:
            answer = ask(f"{question}{hint}: ").strip() or default
            problem = check(answer) if check else None
            if not problem:
                return answer
            console.print(f"  [{theme.WARN}]{problem}[/]")
    return q


KEEP_KEY, FILE_KEY, CMD_KEY, ENV_KEY, NO_KEY = (
    "Keep it as it is", "In the connection's file", "From a command",
    "From an environment variable", "No key")
KEY_HELP = """\
[bold]Where smithtop gets this install's LangSmith API key.[/] Pick one to replace the others.
  [bold]In the connection's file[/]  You paste the key once. The simplest choice.
      It's kept in {file}, which only you can read.
  [bold]From a command[/]  A command that prints the key, run each time smithtop starts,
      e.g. a password manager: [{hint}]op read op://vault/{name}/key[/]. Nothing secret is saved.
  [bold]From an environment variable[/]  You export the key in your shell before running
      smithtop ([{hint}]export OKD_KEY=lsv2_...[/]). The file only names the variable.
  [bold]No key[/]  The cluster panels still work. The LangSmith workspace and instance
      panels say a key is missing. With one connection running, an exported
      LANGSMITH_API_KEY is still used.
"""


def key_where(conn: Connection) -> str:
    """Where a connection's key comes from, in words, without the key."""
    if conn.api_key:
        return "in the file"
    if conn.api_key_cmd:
        return f"from a command: {conn.api_key_cmd}"
    if conn.api_key_env:
        return f"from ${conn.api_key_env}"
    return "none"


def _key(name: str, conn: Connection, was: Connection, q, console: Console, net: Net,
         pick: menu.Pick, secret: Ask, path: str = "") -> None:
    """Explains the choices, asks where this install's API key comes from, and sets
    it on conn (whose own key settings start empty): one source, never several."""
    has = bool(was.api_key or was.api_key_cmd or was.api_key_env)
    console.print(KEY_HELP.format(file=_home_path(Path(path)) if path else f"{name}.env",
                                  name=name, hint=theme.LABEL))
    options = ([f"{KEEP_KEY} ({key_where(was)})"] if has else []) + [
        FILE_KEY, CMD_KEY, ENV_KEY, NO_KEY]
    choice = options[pick(f"The LangSmith API key for {name}", options, 0)]
    if choice.startswith(KEEP_KEY):
        conn.api_key, conn.api_key_cmd, conn.api_key_env = (
            was.api_key, was.api_key_cmd, was.api_key_env)
    elif choice == FILE_KEY:
        hint = "blank keeps the saved one" if was.api_key else "blank for none"
        value = ask_key(secret, console, prompt=f"API key (hidden as you type, {hint}): ")
        conn.api_key = Secret(value) if value else was.api_key
    elif choice == CMD_KEY:
        conn.api_key_cmd = q("Command that prints the key", was.api_key_cmd,
                             lambda v: None if v else "required")
    elif choice == ENV_KEY:
        conn.api_key_env = q("Environment variable holding the key",
                             was.api_key_env or "LANGSMITH_API_KEY",
                             lambda v: _setting_problem("api_key_env", v))
        if not _key_need(net.needs(conn.api_key_env), conn.api_key_env).ok:
            console.print(f"  [{theme.WARN}]{conn.api_key_env} isn't set in this shell: export it "
                          "before running smithtop, or the LangSmith panels say it's missing[/]")
        if conn.api_key_env == "LANGSMITH_API_KEY":
            console.print(f"  [{theme.LABEL}]LANGSMITH_API_KEY is shared by every connection, so it's "
                          "only read when one connection runs[/]")


KEY_PROMPT = "Paste a workspace API key (hidden, Enter to cancel): "


def ask_key(secret: Ask, console: Console, verify: Callable[[str], str | None] | None = None,
            prompt: str = KEY_PROMPT) -> str | None:
    """Asks for a key without echo until verify accepts it (no verify: any key). None
    when the answer is blank. The key is never printed: a refusal says why, not what."""
    while True:
        value = secret(prompt).strip()
        if not value:
            return None
        if not value.isascii() or any(c.isspace() or not c.isprintable() for c in value):
            # A pasted "…" or curly quote is not ASCII: requests can't send it as a header.
            console.print(f"  [{theme.WARN}]a key is plain ASCII with no spaces or "
                          f"line breaks: paste it again[/]")
        elif problem := verify(value) if verify else None:
            console.print(f"  [{theme.WARN}]{problem}[/]")
        else:
            return value


def _confirm_url(url: str, ask: Ask, console: Console) -> bool:
    """Asks whether the API key may go to the URL the cluster names. Anyone who can deploy
    to the cluster could name one, so smithtop sends the key only to a URL confirmed here
    (or set in the connection)."""
    console.print(f"  the cluster names [bold]{url}[/] as LangSmith's URL")
    return ask("  Send the API key to it? [Y/n] ").strip().lower() in ("", "y", "yes")


def _save_key(cfg: Config, store: Store, key: str | None) -> tuple[str, Path]:
    """Writes key and cfg's confirmed URL into the saved connection for cfg's context,
    making one (named for the context, in a folder trusted to hold its KUBECONFIG) when
    there is none. A key replaces any other key source: a connection has one. key None
    saves only the URL, keeping the key source as it is."""
    new_key = {} if key is None else {"api_key": Secret(key), "api_key_cmd": "",
                                       "api_key_env": ""}
    if cfg.connection in store.connections:
        name, target = cfg.connection, store
        # An untrusted folder can't hold a URL (command_refusal): there it lasts this run.
        url = cfg.langsmith_url if store.trusted else store.connections[name].langsmith_url
        conn = replace(store.connections[name], langsmith_url=url, **new_key)
    else:
        # A .smithtop/ found from the working directory may not name a kubeconfig to
        # run (connections.command_refusal), so the root folder holds the new one.
        target = store if store.trusted else Store(config_dir())
        creds = kc.load(cfg.kubeconfig, cfg.context)
        if found := target.for_context(creds.context, creds.file):
            # The root folder may already hold this context's connection from an earlier K.
            name = found
            conn = replace(target.connections[name], langsmith_url=cfg.langsmith_url,
                           **new_key)
            target.add(name, conn, replace=True)
            target.save()
            return name, target.file(name)
        base = _name_for(creds.context) or "langsmith"
        name, n = base, 1
        while name in target.connections or target.file(name).exists():
            n += 1
            name = f"{base}-{n}"
        conn = Connection(kubeconfig=str(creds.file), context=creds.context,
                          ca_bundle=cfg.langsmith.ca_bundle, langsmith_url=cfg.langsmith_url,
                          **new_key)
    target.add(name, conn, replace=True)
    target.save()
    return name, target.file(name)


def enter_key(rt: Runtime, store: Store, console: Console, secret: Ask,
              open_url: Callable[[str], object] = webbrowser.open,
              confirm: Ask = input) -> bool:
    """The dashboard's K: opens the install's settings page, asks for a workspace API key,
    checks it with one call to the install, and saves it for this context. When a key is
    already set but the URL isn't confirmed, it confirms and saves only the URL, leaving
    the key where it comes from. False when nothing was saved (canceled, or no LangSmith
    to ask). Called with the screen released."""
    client = next((p.client for p in rt.panels
                   if isinstance(getattr(p, "client", None), LangSmithClient)), None)
    if client is None or rt.cfg is None:
        console.print(f"[{theme.WARN}]this connection has no LangSmith to give a key to[/]")
        return False
    try:
        url = client.url()
    except PanelError:
        url = ""
    if not url:
        console.print(f"[{theme.WARN}]smithtop hasn't found the install's URL yet: set it "
                      "with smithtop edit, then press K again[/]")
        return False
    was_url = rt.cfg.langsmith_url
    try:
        if not was_url and not _confirm_url(url, confirm, console):
            console.print("canceled, nothing changed")
            return False
        rt.cfg.langsmith_url = url  # check_key sends the key only to a confirmed URL
        if not was_url and rt.cfg.langsmith.api_key.get():
            return _save_url(rt, store, console, was_url)
        console.print(f"opening {url}/settings: make or copy a workspace API key there")
        open_url(f"{url}/settings")
        key = ask_key(secret, console, client.check_key)
    except (EOFError, KeyboardInterrupt):
        key = None
    if key is None:
        rt.cfg.langsmith_url = was_url
        console.print("canceled, nothing changed")
        return False
    try:
        name, path = _save_key(rt.cfg, store, key)
    except (StoreError, PanelError, OSError) as e:
        rt.cfg.langsmith_url = was_url
        # The key is never in these: StoreError and OSError name the file and the fix.
        console.print(f"[{theme.FAIL}]the key works but couldn't be saved: "
                      f"{escape(str(e))}[/]")
        return False
    ls = rt.cfg.langsmith
    ls.api_key, ls.api_key_source, ls.key_file = Secret(key), path.name, str(path)
    rt.cfg.connection = name
    console.print(f"[{theme.OK}]key accepted and saved to {_home_path(path)} "
                  f"(connection {name}, readable by you only)[/]")
    return True


def _save_url(rt: Runtime, store: Store, console: Console, was_url: str) -> bool:
    """Saves the URL K just confirmed for a key that is already set: its env variable,
    command or file stays its source."""
    try:
        name, path = _save_key(rt.cfg, store, None)
    except (StoreError, PanelError, OSError) as e:
        rt.cfg.langsmith_url = was_url
        console.print(f"[{theme.FAIL}]the URL couldn't be saved: {escape(str(e))}[/]")
        return False
    rt.cfg.connection = name
    source = rt.cfg.langsmith.api_key_source or "your key"
    console.print(f"[{theme.OK}]the key from {source} now goes to {rt.cfg.langsmith_url}: "
                  f"URL saved to {_home_path(path)} (connection {name})[/]")
    return True


def _key_need(needs: list[preflight.Need], variable: str) -> preflight.Need:
    return next(n for n in needs if n.what.startswith(variable))


def _name_for(context: str) -> str:
    """A context's name as a connection name: gke_proj_us_prod stays, a/b becomes a-b."""
    return re.sub(r"[^A-Za-z0-9_.-]+", "-", context).strip("-_.")[:63]


def _kubeconfig_file(was: Connection, q, console: Console) -> str:
    """Asks which kubeconfig, offering the one kubectl reads and the one-per-cluster
    files the install modules write at ~/.kube/langsmith-<cluster>."""
    existing = [p for p in kc.paths() if p.is_file()]
    # A kubeconfig named by an untrusted folder isn't offered: accepting it would sign in
    # through its exec plugin before command_refusal ever saw it.
    mine = was.kubeconfig if was.trusted else ""
    default = mine or (str(existing[0]) if existing else "")
    near = sorted(str(p) for p in Path("~/.kube").expanduser().glob("langsmith-*")
                  if p.is_file() and str(p) != default)
    if near:
        console.print(f"  [{theme.LABEL}]the install modules wrote: "
                      f"{', '.join(_home_path(Path(p)) for p in near)}[/]")
    answer = q("Kubeconfig file", default,
               lambda v: "required" if not v else _file_problem(v))
    return str(Path(answer).expanduser().resolve())


def _context(file: str, was: Connection, pick: menu.Pick) -> str:
    """Picks the context in a kubeconfig; the one kubectl uses unless one was saved."""
    try:
        names, current = kc.contexts(file)
    except PanelError as e:
        raise StoreError(str(e)) from None
    if not names:
        raise StoreError(f"{file} has no contexts")
    want = was.context if was.context in names else current
    return names[pick("Context", names, names.index(want) if want in names else 0)]


def _add(args, store: Store, console: Console, ask: Ask | None, net: Net | None = None,
         pick: menu.Pick | None = None, secret: Ask | None = None) -> int:
    """Asks for the kubeconfig, the context and then each setting the cluster can't
    tell; blank answers take the default shown."""
    if ask is None:
        raise StoreError("add asks its questions in a terminal")
    q = _asker(ask, console)
    net = net or Net()
    pick = pick or menu.numbered_pick(ask, console.print)
    name = args.name or ""
    if name and (problem := _name_problem(name)):
        raise StoreError(problem)
    was = store.connections.get(name) or Connection()
    variable = was.api_key_env or "LANGSMITH_API_KEY"
    # add asks where the key is, so its own line is left out of the list
    _before([n for n in net.needs(variable) if not n.what.startswith(variable)], console)
    if name in store.connections and not _yes(ask(f"{name} exists. Change it? [y/N] ")):
        console.print("kept")
        return 1
    file = _kubeconfig_file(was, q, console)
    context = _context(file, was, pick)
    if not name:
        name = q("Name for this connection", _name_for(context), _name_problem)
        if name in store.connections:
            if not _yes(ask(f"{name} exists. Change it? [y/N] ")):
                console.print("kept")
                return 1
            was = store.connections[name]
    conn = Connection(kubeconfig=file, context=context)
    reachable = _reach(conn, was, q, ask, console, net)
    cloud = known_cloud(_creds(conn)) or (net.detect(conn) if reachable else "")
    if cloud:
        console.print(f"  cloud: [bold]{cloud}[/] [{theme.LABEL}](from the cluster)[/]")
    else:
        console.print(f"  [{theme.LABEL}]cloud: not known until the cluster answers[/]")
    identity = IDENTITY.get(was.cloud or cloud)
    conn = Connection(
        kubeconfig=file, context=context, cloud=was.cloud, tunnel=conn.tunnel,
        # An unknown cloud keeps what was saved; a cloud with no identity has none.
        service_account=q(identity[0], was.service_account, blank=identity[1]) if identity
        else "" if cloud else was.service_account,
        ca_bundle=q("CA bundle (PEM) that signs the install's certificate", was.ca_bundle,
                    _ca_problem, blank="this machine's trust store"),
        langsmith_version=q("LangSmith version", was.langsmith_version, blank="detect it"),
        refresh_seconds=was.refresh_seconds, placeholders=was.placeholders,
        langsmith_url=was.langsmith_url)
    _key(name, conn, was, q, console, net, pick, secret or ask, str(store.file(name)))
    if conn.ca_bundle:
        conn.ca_bundle = str(Path(conn.ca_bundle).expanduser().resolve())
    problems = net.checks(_config(conn))
    ready = _report(problems, console)
    for key in ("postgres", "redis", "smithdb_postgres"):
        setattr(conn, key, getattr(was, key))
    if reachable and ready:
        console.print(f"  [{theme.LABEL}]looking in the cluster for the install...[/]")
        try:
            found = net.look(conn)
        except (PanelError, ConfigError, NotImplementedError, OSError) as e:
            console.print(f"  [{theme.WARN}]couldn't look: {e}[/]")
        else:
            if found.url and not conn.langsmith_url and _confirm_url(found.url, ask, console):
                conn.langsmith_url = found.url
            _trust(conn, found.url, q, console, net)
            _datastores(conn, was, found.hidden, q, console, net, pick)
    if conn.api_key_env == "LANGSMITH_API_KEY":
        conn.api_key_env = ""  # the default; not worth saving
    store.add(name, conn, replace=True)
    store.save()
    console.print(f"saved [bold]{name}[/] to {store.file(name)}")
    console.print(f"check what it can reach with [bold]smithtop -C {name} --check[/]")
    return 0


def _config(conn: Connection) -> Config:
    """The Config the preflight checks read."""
    return Config(kubeconfig=conn.kubeconfig, context=conn.context, cloud=conn.cloud,
                  service_account=conn.service_account, tunnel=conn.tunnel,
                  langsmith=LangSmithConfig(ca_bundle=conn.ca_bundle))


# ------------------------------------------------------------------- edit

# Every setting of a connection, as edit lists it.
FIELDS = {
    "kubeconfig": "Kubeconfig file",
    "context": "Context",
    "cloud": "Cloud (blank: detected)",
    "service_account": "Cloud identity (GCP service account / AWS profile)",
    "ca_bundle": "CA bundle",
    "langsmith_version": "LangSmith version",
    "langsmith_url": "LangSmith URL, the only one the API key goes to",
    "api_key_env": "API key variable",
    "postgres": "LangSmith's Postgres",
    "redis": "LangSmith's Redis",
    "smithdb_postgres": "SmithDB's metastore Postgres",
    "tunnel": "Tunnel command",
    "refresh_seconds": "Refresh every (seconds)",
    "placeholders": "Placeholders for missing features (on/off)",
    "api_key_cmd": "API key command",
}
# The key's three settings are one item in edit's list, asked by _key.
KEY_SETTINGS = ("api_key_env", "api_key_cmd")
KEY_ITEM = "API key"
SAVE, CANCEL = "Save", "Cancel"


def _setting_problem(key: str, value: str, values: dict[str, str] | None = None) -> str | None:
    """values: the connection's other settings, for the ones that must agree."""
    if key == "cloud":
        return None if not value or value.lower() in CLOUDS else (
            f"one of {', '.join(CLOUDS)}, or blank to detect it")
    if key == "context" and value:
        return _context_problem(value, (values or {}).get("kubeconfig", ""))
    if key == "ca_bundle":
        return _ca_problem(value)
    if key == "kubeconfig":
        return _file_problem(value)
    if key == "langsmith_url" and value and not re.match(r"https?://[^/\s]+", value):
        return "the install's address, e.g. https://langsmith.example.com"
    if key == "api_key_env" and value and not value.replace("_", "").isalnum():
        return "an environment variable name: letters, digits and _"
    if key == "refresh_seconds" and value:
        try:
            if float(value) < 2:
                return "2 seconds or more"
        except ValueError:
            return "a number of seconds, e.g. 5"
    if key == "placeholders" and value.strip().lower() not in (
            "", "on", "off", "true", "false", "yes", "no", "1", "0"):
        return "on or off"
    return None


def _normal(key: str, value: str) -> str:
    """A setting as it is saved: paths absolute, defaults left out."""
    value = value.strip()
    if key in ("ca_bundle", "kubeconfig") and value:
        return str(Path(value).expanduser().resolve())
    if key == "cloud":
        return value.lower()
    if key == "placeholders":  # on is the default, so it is saved as blank
        return "" if on_off(value) else "off"
    if key == "api_key_env" and value == "LANGSMITH_API_KEY":
        return ""
    return value


def _edit(args, store: Store, console: Console, ask: Ask | None, net: Net | None = None,
          pick: menu.Pick | None = None, secret: Ask | None = None) -> int:
    """Changes settings given as SETTING=VALUE, or picked from a list one at a time."""
    name = args.name or _current_name(args, store)
    if name and "=" in name:  # `smithtop edit ca_bundle=...` means the current context's
        args.changes, name = [name, *args.changes], _current_name(args, store)
    if not name:
        raise StoreError("no saved connection for the current context: name the one to edit")
    conn = store.get(name)
    values = {k: getattr(conn, k) for k in FIELDS}
    before = dict(values)
    key, key_changed = conn.api_key, False

    if args.changes:
        by_line = {line_key(k): k for k in FIELDS}
        for change in args.changes:
            setting, sep, value = change.partition("=")
            setting = by_line.get(setting, setting)
            if setting in ("api_key", "LANGSMITH_API_KEY"):
                raise StoreError("give a key in the file with `smithtop edit` and no "
                                 "SETTING=VALUE (it asks without echoing it), not on the "
                                 "command line, where shell history keeps it")
            if not sep or setting not in FIELDS:
                raise StoreError(f"{change!r}: expected SETTING=VALUE, one of {', '.join(FIELDS)}")
            if problem := _setting_problem(setting, value.strip(), values):
                raise StoreError(f"{setting}: {problem}")
            values[setting] = _normal(setting, value)
    else:
        if ask is None:
            raise StoreError("edit needs a terminal to list settings. Elsewhere give SETTING=VALUE")
        pick = pick or menu.numbered_pick(ask, console.print)
        current = 0
        while True:
            keys = [k for k in FIELDS if k not in KEY_SETTINGS]
            now = Connection(**values, api_key=key)
            options = ([f"{FIELDS[k]:<30} {values[k] or '-'}" for k in keys]
                       + [f"{KEY_ITEM:<30} {key_where(now)}", SAVE, CANCEL])
            current = pick(f"Change which setting of {name}?", options,
                           min(current, len(options) - 1))
            if options[current] == CANCEL:
                console.print("nothing changed")
                return 1
            if options[current] == SAVE:
                break
            if options[current].startswith(KEY_ITEM):
                from .config import Secret
                new = replace(now, api_key=Secret(None), api_key_cmd="", api_key_env="")
                _key(name, new, now, _asker(ask, console), console, net or Net(), pick,
                     secret or ask, str(conn.path or store.file(name)))
                values["api_key_cmd"] = new.api_key_cmd
                values["api_key_env"] = _normal("api_key_env", new.api_key_env)
                key_changed = key_changed or new.api_key.get() != key.get()
                key = new.api_key
                continue
            setting = keys[current]
            if setting == "cloud":
                options = ["detect it from the cluster", *CLOUDS]
                at = pick("Cloud", options,
                          CLOUDS.index(values[setting]) + 1 if values[setting] in CLOUDS else 0)
                values[setting] = "" if at == 0 else CLOUDS[at - 1]
                continue
            while True:
                old = values[setting]
                answer = ask(f"{FIELDS[setting]} [{old or '-'}] (Enter keeps it, - clears it): ")
                answer = old if not answer.strip() else "" if answer.strip() == "-" else answer
                problem = _setting_problem(setting, answer.strip(), values)
                if not problem:
                    values[setting] = _normal(setting, answer)
                    break
                console.print(f"  [{theme.WARN}]{problem}[/]")

    changed = {k: v for k, v in values.items() if v != before[k]}
    if not changed and not key_changed:
        console.print("nothing changed")
        return 0
    if not (values["kubeconfig"] or values["context"]):
        raise StoreError("a connection names a KUBECONFIG or a CONTEXT, and now has neither")
    store.add(name, Connection(**values, api_key=key), replace=True)
    store.save()
    for k, v in changed.items():
        console.print(f"  {line_key(k)}: {before[k] or '-'} → {v or '-'}")
    if key_changed:
        console.print(f"  LANGSMITH_API_KEY: {'set' if key else 'removed'}")
    if key_changed or any(k in changed for k in KEY_SETTINGS):
        console.print(f"  the API key now comes {key_where(Connection(**values, api_key=key))}"
                      .replace("comes none", "from nowhere: no key"))
    console.print(f"saved [bold]{name}[/]")
    net = net or Net()
    _report(net.checks(_config(Connection(**values))), console)
    console.print(f"check what it can reach with [bold]smithtop -C {name} --check[/]")
    return 0


ACTIONS = {"ls": _ls, "show": _show, "rm": _rm}


# ------------------------------------------------------------------ menus

def _home_path(path: Path) -> str:
    """A path with the home folder as ~, as people type it."""
    try:
        return "~/" + str(path.resolve().relative_to(Path.home().resolve()))
    except ValueError:
        return str(path)


def _shell(path: Path) -> None:
    """Your shell, started in path; returns when it exits."""
    import subprocess

    shell = os.environ.get("SHELL") or "/bin/sh"
    try:
        subprocess.run([shell], cwd=path)
    except OSError as e:
        print(f"couldn't start {shell}: {e.strerror}")


def _fleet(args: argparse.Namespace, store: Store, console: Console, net: Net, secret: Ask,
           screen: menu.Screen | None = None, back: bool = False) -> str:
    """The fleet view of every connection in the folder; returns run_fleet's answer."""
    from . import demo
    from .dashboard import BASE_RATE
    from .fleet import run_fleet

    names = sorted(store.connections)
    test = getattr(args, "test", False)
    if not names and not test:
        raise StoreError(f"no connections in {store.path}: add one with smithtop add")

    def build(n: str):
        # Always as one of several: a lone connection that can't start must be a card,
        # not a SystemExit that ends the fleet view.
        return demo.runtime(n) if test and demo.is_demo(n) else \
            _runtime(n, args, store, console, net, many=True)

    def save_hidden(hidden: set[str]) -> None:
        # Made-up clusters stay out of the folder; v hides them for this run only.
        store.set_hidden({n for n in hidden if n in store.connections})

    return run_fleet(names + (demo.names() if test else []), build, store.hidden(),
                     save_hidden, console=console, screen=screen,
                     rate=max(2.0, args.interval) if args.interval else BASE_RATE, back=back,
                     on_key=lambda rt: enter_key(rt, store, console, secret))


class Status:
    """Whether each connection's cluster answers, checked in the background.

    It runs the same checks as starting a dashboard (credentials, CA, tunnel
    program, then the API server), never reads a key and never opens a tunnel.
    """

    def __init__(self, net: Net):
        from concurrent.futures import ThreadPoolExecutor

        self.net = net
        self.pool = ThreadPoolExecutor(max_workers=4)
        self.found: dict[str, tuple[str, str]] = {}
        self.pending: dict[str, object] = {}

    def check(self, store: Store) -> None:
        for name, conn in store.connections.items():
            fut = self.pending.get(name)
            if fut is None or fut.done():
                self.pending[name] = self.pool.submit(self._one, conn)

    def _one(self, conn: Connection) -> tuple[str, str]:
        try:
            blocking = [p for p in self.net.checks(_config(conn)) if p.blocking]
            if blocking:
                return theme.FAIL, blocking[0].what
            why = self.net.probe(*kc.load(conn.kubeconfig, conn.context).host_port)
        except Exception as e:  # a reason on the dot, never a crash in the menu
            return theme.FAIL, f"{type(e).__name__}: {e}"
        if why:
            return theme.FAIL, "can't reach it" + (" (open its tunnel)" if conn.tunnel else "")
        return theme.OK, ""

    def get(self, name: str) -> tuple[str, str]:
        fut = self.pending.get(name)
        if fut is not None and fut.done():
            self.found[name] = fut.result()
        return self.found.get(name, (theme.LABEL, "checking…"))


REOPEN = "SMITHTOP_REOPEN"  # set for the restart that applies new colours: the menu to reopen


def _restart(reopen: str) -> None:
    """Starts this same command again in place, so the colours chosen apply at once: they are
    decided when smithtop starts. The new process opens the reopen menu."""
    from .appearance import give_back

    give_back()  # the new process reads the terminal's own colour, not this one's
    sys.stdout.flush()
    os.environ[REOPEN] = reopen
    os.execv(sys.executable, sys.orig_argv)


def _colours_picker(screen: menu.Screen, current: str) -> str | None:
    """The Colours picker: every palette down the left, a made-up dashboard in the one under the
    cursor on the right. The chosen palette's id, or None when backed out of."""
    from .appearance import mode
    from .preview import mini_dashboard

    choices = settings.THEME.choices
    # auto previews what detection gives this terminal now.
    detected = theme.MODE if not theme.PAINT else mode(setting=lambda: "auto",
                                                       env={k: v for k, v in os.environ.items()
                                                            if k != "SMITHTOP_THEME"})
    names = {"auto": f"Auto ({theme.NAMES[detected].lower()} here)", **theme.NAMES}
    items = [menu.Item(names[c], c, detail=theme.KINDS.get(c, "") if c != "auto" else "")
             for c in choices]

    def side(i: int) -> RenderableType:
        c = choices[i]
        return mini_dashboard(theme.PALETTES[detected if c == "auto" else c], names[c])

    what, pick, _ = screen.browse(
        f"[bold]Colours[/]  [{theme.LABEL}]{escape(settings.THEME.help)}[/]", items, side,
        choices.index(current))
    return pick if what == "open" else None


GENERAL_HINTS = {
    "THEME": f"{len(theme.PALETTES)} palettes, previewed as you scroll",
    "KUBELET_STATS": "only without Prometheus. Also allows exec in pods.",
    "INSECURE_TLS": "kubeconfigs with insecure-skip-tls-verify",
}
# What turning each risky setting on accepts, as the confirm button says it.
ACCEPT = {"KUBELET_STATS": "Yes, turn it on: I accept that nodes/proxy allows exec",
          "INSECURE_TLS": "Yes, turn it on: I accept tokens may be intercepted"}


def _warning(setting: settings.Setting) -> str:
    """The setting's help as the lines of a confirm menu's title."""
    import textwrap

    body = "\n".join(textwrap.wrap(setting.help, 76))
    return f"[bold]Turn on {setting.label.lower()}?[/]\n[{theme.WARN}]{escape(body)}[/]"


class ConfigMenu:
    """smithtop config: a full-screen menu of the connections, then each one's actions.

    Questions (add, edit, a key) and reports (check) run on the normal screen
    between menus, then wait for Enter before the menu comes back.
    """

    def __init__(self, args: argparse.Namespace, store: Store, console: Console, net: Net,
                 ask: Ask, pick: menu.Pick, secret: Ask, screen: menu.Screen):
        self.args, self.store, self.console, self.net = args, store, console, net
        self.ask, self.pick, self.secret, self.screen = ask, pick, secret, screen
        self.health: dict[str, str] = {}  # each connection's dot, from its last dashboard
        self.status = Status(net)

    def _reload(self) -> None:
        """Reads the folder again, so files edited by hand show up and are never
        overwritten with what smithtop read earlier."""
        try:
            self.store = Store(self.store.path, self.store.trusted)
        except StoreError as e:
            self.console.print(f"[{theme.FAIL}]error:[/] {e}")

    def run(self) -> int:
        # Back from a restart for new colours: where the person was.
        if os.environ.pop(REOPEN, "") == "settings" and self._general() == "quit":
            return 0
        names = sorted(self.store.connections)
        here = _current_name(self.args, self.store)
        current = names.index(here) if here in names else 0
        while True:
            self._reload()
            names = sorted(self.store.connections)
            here = _current_name(self.args, self.store)
            self.status.check(self.store)
            what, key, current = self.screen.choose(
                self._title(names), lambda names=names, here=here: self._items(names, here),
                current,
                footer="↑/↓ move · Enter choose · Esc or q quit")
            if what in ("quit", "back") or key == ("quit",):
                return 0
            kind = key[0]
            if kind == "conn":
                done = self._actions(key[1])
            elif kind == "fleet":
                done = "quit" if self._step_fleet() == "quit" else "menu"
            elif kind == "folder":
                done = self._folder()
            elif kind == "general":
                done = self._general()
            else:  # add
                done = self._step(lambda: _add(argparse.Namespace(name=None), self.store,
                                               self.console, self.ask, self.net, self.pick,
                                               secret=self.secret))
            if done == "quit":
                return 0

    def _title(self, names: list[str]) -> str:
        n = len(names)
        return (f"[{theme.CHIP}] smithtop config [/] [{theme.LABEL}]{n} connection"
                f"{'' if n == 1 else 's'} in {_home_path(self.store.path)}[/]")

    def _items(self, names: list[str], here: str = "") -> list[menu.Item]:
        Item = menu.Item
        items = []
        for n in names:
            c = self.store.connections[n]
            dot, why = self.status.get(n)
            if dot == theme.OK and self.health.get(n) == "fail":
                dot, why = theme.FAIL, "a panel failed in its last dashboard"
            items.append(Item(n, ("conn", n), f"{c.context or 'current context':<28} "
                              f"{c.cloud or 'detect'}",
                              dot=dot, hint=why or ("the current context" if n == here else ""),
                              more=True))
        if not names:
            items.append(Item(f"no connections saved in {self.store.path}", enabled=False))
        items.append(Item("", enabled=False))
        if names:
            items.append(Item("Open the fleet view", ("fleet",),
                              hint="every connection on one page"))
        items.append(Item("Add a connection…", ("add",)))
        items.append(Item("Settings…", ("general",),
                          hint="colours, kubelet stats, TLS and the key's URL, for every connection"))
        items.append(Item("Go to the connections folder", ("folder",),
                          hint=f"a shell in {_home_path(self.store.path)}. Type exit to come back"))
        items.append(Item("Quit", ("quit",)))
        return items

    def _general(self) -> str:
        """smithtop's own settings, the same for every connection (settings.py)."""
        current = 0
        while True:
            values = settings.load()
            Item = menu.Item
            items = [Item(s.label, s, detail=theme.NAMES.get(values[s.key], values[s.key]),
                          hint=GENERAL_HINTS[s.key]) for s in settings.SETTINGS]
            items += [Item("", enabled=False), Item("← Back", "back")]
            title = (f"[bold]Settings[/]  [{theme.LABEL}]for every connection · "
                     f"{_home_path(settings.path())}[/]")
            what, key, current = self.screen.choose(title, items, current)
            if what == "quit":
                return "quit"
            if what == "back" or key == "back":
                return "menu"
            if key.choices == ("off", "on"):
                if key.key in ACCEPT and values[key.key] == "off" and not self.screen.confirm(
                        _warning(key), ACCEPT[key.key]):
                    continue
                values[key.key] = "on" if values[key.key] == "off" else "off"
            else:
                pick = _colours_picker(self.screen, values[key.key])
                if pick is None or pick == values[key.key]:
                    continue
                values[key.key] = pick
            settings.save(values)
            if key is settings.THEME:
                _restart("settings")  # the colours are fixed at start: start again, here

    def _folder(self) -> str:
        """A shell in the folder, for editing the files by hand; then reads them again."""
        path = self.store.path
        path.mkdir(mode=0o700, parents=True, exist_ok=True)
        self.console.print(f"[{theme.LABEL}]a shell in {path}: edit the NAME.env files, then type "
                           "[bold]exit[/] to come back to smithtop[/]")
        _shell(path)
        try:
            self.store = Store(path, self.store.trusted)
        except StoreError as e:
            self.console.print(f"[{theme.FAIL}]error:[/] {e}")
            self._pause()
        return "menu"

    def _pause(self) -> None:
        try:
            self.ask("\nPress Enter for the menu ")
        except EOFError:
            pass

    def _step(self, run: Callable[[], object]) -> str:
        """A step on the normal screen: Ctrl-C or a refusal ends the step, not smithtop."""
        try:
            run()
        except (EOFError, KeyboardInterrupt):
            self.console.print("\ncanceled, nothing changed")
        except (StoreError, ConfigError) as e:
            self.console.print(f"[{theme.FAIL}]error:[/] {e}")
        self._pause()
        return "menu"

    def _watch(self, names: list[str]) -> str:
        many = len(names) > 1
        self.console.print(f"[{theme.LABEL}]connecting to {', '.join(names)}...[/]")
        try:
            runtimes = [_runtime(n, self.args, self.store, self.console, self.net, many)
                        for n in names]
        except (SystemExit, ConfigError) as e:
            if isinstance(e, ConfigError):
                self.console.print(f"[{theme.FAIL}]error:[/] {e}")
            self._pause()
            return "menu"
        tab = tab_index(self.args.tab) if self.args.tab else None
        result = run_dashboard(runtimes, tab=tab, console=self.console, back=True,
                               on_key=lambda rt: enter_key(rt, self.store, self.console,
                                                           self.secret))
        self.health.update({rt.name: rt.health() for rt in runtimes})
        return "quit" if result == "quit" else "menu"

    def _step_fleet(self) -> str:
        try:
            return _fleet(self.args, self.store, self.console, self.net, self.secret,
                          self.screen, back=True)
        except StoreError as e:
            self.console.print(f"[{theme.FAIL}]error:[/] {e}")
            self._pause()
            return "menu"

    def _settings(self, name: str) -> None:
        """A connection's settings, as smithtop show prints them, until Esc or Enter."""
        c = self.store.get(name)
        Item = menu.Item
        items = [Item(f"{line_key(k):<22} {getattr(c, k) or '-'}", enabled=False)
                 for k in SETTINGS]
        key = c.api_key.get()
        items.append(Item(f"{'LANGSMITH_API_KEY':<22} "
                          f"{_masked(c).replace(_NONE, '-') if key else '-'}",
                          enabled=False))
        if c.ignored:
            items.append(Item(f"ignored lines: {', '.join(c.ignored)}", enabled=False))
        items += [Item("", enabled=False), Item("← Back", "back")]
        self.screen.choose(f"[bold]{name}[/]  [{theme.LABEL}]{c.path or self.store.file(name)}[/]",
                           items, footer="Enter or Esc back")

    def _actions(self, name: str) -> str:
        current = 0
        while True:
            self._reload()
            if name not in self.store.connections:
                return "menu"
            c = self.store.connections[name]
            Item = menu.Item
            items = [Item("Open the dashboard", "open"),
                     Item("Check what it can reach", "check"),
                     Item("Show its settings", "show"),
                     Item("Edit settings…", "edit")]
            items += [Item("Remove…", "rm"), Item("", enabled=False), Item("← Back", "back")]
            title = (f"[bold]{name}[/]  [{theme.LABEL}]{c.context or 'current context'} · "
                     f"{c.cloud or 'detect'} · {c.path or self.store.file(name)}[/]")
            what, key, current = self.screen.choose(title, items, current)
            if what == "quit":
                return "quit"
            if what == "back" or key == "back":
                return "menu"
            if key == "open":
                if self._watch([name]) == "quit":
                    return "quit"
            elif key == "check":
                self._step(lambda: self._check(name))
            elif key == "show":
                self._settings(name)
            elif key == "edit":
                self._step(lambda: _edit(argparse.Namespace(name=name, changes=[]), self.store,
                                         self.console, self.ask, self.net, self.pick,
                                         secret=self.secret))
            elif key == "rm":
                if self.screen.confirm(f"[bold]Remove {name}?[/] Its file, "
                                       f"{c.path or self.store.file(name)}, is deleted.",
                                       f"Yes, remove {name}"):
                    self.store.remove(name)
                    self.store.save()
                    return "menu"

    def _check(self, name: str) -> None:
        try:
            rt = _runtime(name, self.args, self.store, self.console, self.net, False)
        except SystemExit:
            return
        run_check(rt.cfg, rt.panels, rt.adapter, self.console)


if __name__ == "__main__":
    sys.exit(main())
