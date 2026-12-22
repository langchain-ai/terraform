"""Command line entry point.

    smithtop [-C NAME ... | --all] [--check | --once] [-t TAB]   the dashboard
    smithtop fleet                                               every connection, one page
    smithtop config                                              a menu of everything below
    smithtop [--dir PATH] ls | show | add | edit | use | rm      saved connections
"""

from __future__ import annotations

import argparse
import getpass
import os
import sys
from collections.abc import Callable
from dataclasses import dataclass, field, replace
from pathlib import Path

from rich import box
from rich.console import Console
from rich.table import Table

from . import __version__, menu, preflight, reach
from .config import CLOUDS, Config, ConfigError, LangSmithConfig, load_config
from .connections import LOCAL, NAME, SETTINGS, Connection, Store, StoreError, find_dir, line_key
from .dashboard import TABS, Runtime, build_panels, run_check, run_dashboard, tab_index
from .errors import PanelError

Ask = Callable[[str], str]
# The clouds with an adapter, as the add menu offers them.
BUILT = {"gcp": "Google Kubernetes Engine", "openshift": "OpenShift or OKD",
         "aws": "Amazon EKS"}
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
                 needs: Callable[[str], list[preflight.Need]] | None = None,
                 open_tunnel: Callable[[str, str, int], str | None] | None = None,
                 terminal: bool | None = None):
        """open_tunnel runs a connection's TUNNEL command; by default it does so only
        when there's a terminal to answer its prompts (terminal)."""
        self.probe = probe or reach.problem
        self.tunnels = tunnels or reach.running_tunnels
        self.look = look or _look
        self.checks = checks or preflight.checks
        self.tls = tls or reach.tls_problem
        self.needs = needs or preflight.environment
        if terminal is None:
            terminal = sys.stdin.isatty() and sys.stdout.isatty()
        self.open_tunnel = open_tunnel or (
            (lambda cmd, host, port: reach.open_tunnel(cmd, host, port, self.probe))
            if terminal else None)


def _look(conn: Connection) -> Found:
    from . import kube
    from .cloud import make_adapter

    cfg = Config(cloud=conn.cloud, cluster_endpoint=conn.cluster_endpoint,
                 service_account=conn.service_account, kubeconfig=conn.kubeconfig,
                 langsmith=LangSmithConfig(ca_bundle=conn.ca_bundle))
    adapter = make_adapter(cfg)
    get = adapter.kube_get
    inst = kube.discover(get)
    hidden = sorted({kube.location_key(d) for d in inst.datastores if d.where == "hidden"}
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
                    "With no command it opens the dashboard on the active connection.")
    ap.add_argument("-C", "--connection", metavar="NAME", action="append",
                    help="use this saved connection instead of the active one; repeat it to "
                         "watch several at once ([ and ] switch between them)")
    ap.add_argument("--all", action="store_true",
                    help="watch every connection in the folder at once")
    ap.add_argument("--dir", metavar="PATH",
                    help=f"folder of connections (default: the nearest {LOCAL}/ at or above "
                         "this folder, else ~/.config/smithtop)")
    ap.add_argument("-c", "--config", help="TOML file of settings (default: ./smithtop.toml, "
                    "then ~/.config/smithtop/config.toml, or $SMITHTOP_CONFIG)")
    mode = ap.add_mutually_exclusive_group()
    mode.add_argument("--check", action="store_true",
                      help="report which panels the credentials can reach, then exit")
    mode.add_argument("--once", action="store_true",
                      help="draw the dashboard once and exit (no full-screen mode)")
    ap.add_argument("--cloud", choices=CLOUDS, help="the cluster's cloud")
    ap.add_argument("--cluster", dest="cluster_endpoint",
                    help="the cluster's control-plane IP or DNS name")
    ap.add_argument("--sa", dest="service_account",
                    help="service account to act as (GCP: its email)")
    ap.add_argument("--kubeconfig", metavar="FILE",
                    help="OpenShift: kubeconfig with a token for the cluster")
    ap.add_argument("--ca", dest="ca_bundle", metavar="PEM",
                    help="CA bundle for an install whose certificate is from a private CA")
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
                    help="refresh rate to start at, in seconds (u/U change it live; default: "
                         "the connection's refresh_seconds, else 10)")
    ap.add_argument("--version", action="version", version=__version__)

    # Saved connections: a folder of NAME.env files, one of them active.
    cs = ap.add_subparsers(dest="command", metavar="COMMAND")
    cs.add_parser("config", help="a full-screen menu: every connection and everything "
                                 "these commands do")
    fl = cs.add_parser("fleet", help="every connection on one page (v picks which are shown)")
    fl.add_argument("--test", action="store_true",
                    help="add made-up clusters in every state a card can show, to try the "
                         "view; they touch nothing and aren't saved")
    cs.add_parser("ls", aliases=["list"], help="list connections; ● marks the active one")
    cs.add_parser("show", help="one connection's settings (default: the active one)") \
        .add_argument("name", nargs="?")
    cs.add_parser("add", help="save a connection, answering a few questions") \
        .add_argument("name", nargs="?")
    ed = cs.add_parser("edit", help="change a connection's settings (default: the active one)",
                       description="With no SETTING=VALUE, pick settings from a list and change "
                                   "them one at a time. An empty VALUE clears a setting. "
                                   "Settings: " + ", ".join(FIELDS))
    ed.add_argument("name", nargs="?")
    ed.add_argument("changes", nargs="*", metavar="SETTING=VALUE")
    cs.add_parser("use", help="make a connection the active one").add_argument("name")
    rm = cs.add_parser("rm", aliases=["remove"], help="delete a saved connection")
    rm.add_argument("name")
    rm.add_argument("-y", "--yes", action="store_true", help="don't ask to confirm")
    return ap


def main(argv: list[str] | None = None, *, store: Store | None = None, ask: Ask = input,
         interactive: bool | None = None, console: Console | None = None,
         net: Net | None = None, pick: menu.Pick | None = None,
         secret: Ask | None = None, screen: menu.Screen | None = None) -> int:
    """secret asks for an API key without echoing it (default: getpass in a terminal);
    screen draws the bigger menus (default: in place in the terminal, when there is one)."""
    args = _parser().parse_args(argv)
    console = console or Console(highlight=False)
    if interactive is None:
        interactive = sys.stdin.isatty()
    net = net or Net()
    try:
        if store is None:
            store = Store(find_dir(args.dir))
            if store.migrated:
                console.print(f"[dim]moved {', '.join(store.migrated)} from connections.toml "
                              f"to one file each in {store.path} (the old file is kept as "
                              "connections.toml.bak)[/]")
        if pick is None:
            pick = (menu.terminal_pick if interactive and ask is input and menu.can_draw()
                    else menu.numbered_pick(ask, console.print))
        secret = secret or (getpass.getpass if ask is input else ask)
        if not args.command:
            return _run(args, store, console, net)
        if args.command == "fleet":
            _fleet(args, store, console, net, screen)
            return 0
        if args.command == "config":
            if screen is None and not (interactive and ask is input and menu.can_draw()):
                raise StoreError("config draws a menu in a terminal; elsewhere use "
                                 "ls, show, add, edit, use and rm")
            return ConfigMenu(args, store, console, net, ask, pick, secret,
                           screen or menu.Screen(console=console)).run()
        action = {"list": "ls", "remove": "rm"}.get(args.command, args.command)
        if action in ("add", "edit"):
            run = _add if action == "add" else _edit
            return run(args, store, console, ask if interactive else None, net, pick,
                       secret=secret)
        return ACTIONS[action](args, store, console, ask if interactive else None)
    except (StoreError, ConfigError) as e:
        console.print(f"[red]error:[/] {e}")
        return 2
    except (EOFError, KeyboardInterrupt):
        console.print("\ncanceled; nothing changed")
        return 1
    except Exception as e:  # a reason, never a bare traceback
        console.print(f"[red]error:[/] {type(e).__name__}: {e}")
        console.print("run [bold]smithtop --check[/] to see what's missing; "
                      "set SMITHTOP_DEBUG=1 for the full traceback")
        if os.environ.get("SMITHTOP_DEBUG"):
            raise
        return 1


# ------------------------------------------------------------------ dashboard

def _names(args: argparse.Namespace, store: Store) -> list[str]:
    """The connections to run: -C (repeatable), --all, else the active one.

    Flags or a config file that say where to go run without a saved connection.
    """
    if args.all:
        if not store.connections:
            raise StoreError(f"no connections in {store.path}: add one with smithtop add")
        return sorted(store.connections)
    if args.connection:
        names = list(dict.fromkeys(n for c in args.connection for n in c.split(",") if n))
        for n in names:
            store.get(n)
        return names
    if args.cluster_endpoint or args.config:
        return [""]
    return [store.active] if store.active else [""]


OVERRIDES = ("cloud", "cluster_endpoint", "service_account", "kubeconfig", "ca_bundle",
             "langsmith_version", "postgres", "redis", "smithdb_postgres")


def _runtime(name: str, args: argparse.Namespace, store: Store, console: Console, net: Net,
             many: bool) -> Runtime:
    """One connection, ready to fetch; or, when several run, one that says why it can't.

    A lone connection that can't start prints why and raises SystemExit(2).
    """
    try:
        cfg = load_config(args.config, connection=(name, store.get(name)) if name else None,
                          overrides={} if many else {k: getattr(args, k) for k in OVERRIDES},
                          shared_env=not many)
    except ConfigError as e:
        if not many:
            raise
        return Runtime(name, None, error=[str(e)])
    if args.interval:
        cfg.refresh_seconds = max(2.0, args.interval)
    problems = net.checks(cfg)
    if not many and not _report(problems, console):
        raise SystemExit(2)
    if many and any(p.blocking for p in problems):
        return Runtime(name, cfg, error=[f"{p.what} · fix: {p.fix}" for p in problems
                                         if p.blocking])
    host, port = reach.endpoint(cfg.cloud, cfg.cluster_endpoint)
    why = net.probe(host, port)
    tried = False
    if why and cfg.tunnel and net.open_tunnel is not None:
        # Everything else checked out: the tunnel is the last thing to try.
        why, tried = net.open_tunnel(cfg.tunnel, host, port), True
    if why:
        lines = reach.advice(why, cfg.tunnel, net.tunnels(), cfg.connection, tried)
        if many:
            return Runtime(name, cfg, error=lines)
        for i, line in enumerate(lines):
            console.print(f"[red]{line}[/]" if i == 0 else line)
        raise SystemExit(2)
    try:
        panels, adapter = build_panels(cfg)
    except (ValueError, NotImplementedError) as e:
        if not many:
            console.print(f"[red]{e}[/]")
            raise SystemExit(2) from None
        return Runtime(name, cfg, error=[str(e)])
    return Runtime(name, cfg, panels, adapter)


def _run(args: argparse.Namespace, store: Store, console: Console, net: Net) -> int:
    names = _names(args, store)
    many = len(names) > 1
    try:
        tab = tab_index(args.tab) if args.tab else None
    except ValueError as e:
        console.print(f"[red]{e}[/]")
        return 2
    if many:
        console.print(f"[dim]starting {len(names)} connections from {store.path}...[/]")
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
                    console.print(f"[red]{line}[/]")
                worst = 2
                continue
            worst = max(worst, run_check(rt.cfg, rt.panels, rt.adapter, console))
        return worst
    run_dashboard(runtimes, once=args.once, tab=tab, console=console)
    return 0


def _report(problems: list[preflight.Problem], console: Console) -> bool:
    """Prints each problem with its fix; False when one of them blocks the run."""
    for p in problems:
        tag = "[red]can't start:[/]" if p.blocking else "[yellow]warning:[/]"
        console.print(f"{tag} {p.what}\n  fix: {p.fix}")
    return not any(p.blocking for p in problems)


# ---------------------------------------------------------------- connections

def _ls(args, store: Store, console: Console, ask) -> int:
    if not store.connections:
        console.print("no connections saved: add one with [bold]smithtop add[/]")
        return 0
    t = Table(box=box.SIMPLE_HEAD, header_style="bold", pad_edge=False)
    for col in ("", "name", "cloud", "cluster", "identity", "CA bundle", "version",
                "API key from"):
        t.add_column(col, no_wrap=col in ("", "name", "cloud", "cluster"))
    for name, c in sorted(store.connections.items()):
        t.add_row("[green]●[/]" if name == store.active else "", name, c.cloud,
                  c.cluster_endpoint,
                  c.service_account or c.kubeconfig or (
                      "[dim]default kubeconfig[/]" if c.cloud == "openshift"
                      else "[dim]own credentials[/]"),
                  c.ca_bundle or "[dim]public CA[/]", c.langsmith_version or "[dim]detected[/]",
                  c.key_source())
    console.print(t)
    console.print(f"[dim]{store.path}[/]")
    if store.skipped:
        console.print(f"[dim]not connections (no CLOUD and CLUSTER_ENDPOINT): "
                      f"{', '.join(store.skipped)}[/]")
    return 0


def _show(args, store: Store, console: Console, ask) -> int:
    name = args.name or store.active
    if not name:
        console.print("no active connection: pick one with [bold]smithtop use NAME[/]")
        return 1
    c = store.get(name)
    console.print(f"[bold]{name}[/]" + ("  [green]● active[/]" if name == store.active else "")
                  + f"  [dim]{c.path or store.file(name)}[/]")
    for key in SETTINGS:
        value = getattr(c, key)
        console.print(f"  {line_key(key):<22} {value or '[dim]-[/]'}")
    console.print(f"  {'LANGSMITH_API_KEY':<22} {_masked(c)}")
    if c.ignored:
        console.print(f"  [yellow]not smithtop settings, ignored: {', '.join(c.ignored)}[/]")
    return 0


def _masked(c: Connection) -> str:
    """Whether the file holds a key, and its kind (lsv2_pt_, lsv2_sk_), never the key."""
    key = c.api_key.get()
    if not key:
        return "[dim]-[/]"
    import re
    kind = re.match(r"^[a-z0-9]{2,8}_[a-z]{2,4}_", key)
    return f"set ({kind.group(0)}…)" if kind else "set"


def _use(args, store: Store, console: Console, ask) -> int:
    store.use(args.name)
    store.save()
    console.print(f"active connection: [bold]{args.name}[/]")
    return 0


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
    was_active = store.active == args.name
    store.remove(args.name)
    store.save()
    console.print(f"removed {args.name}" + (" (no connection is active now)" if was_active else ""))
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


def _reach(conn: Connection, was: Connection, q, ask: Ask, console: Console, net: Net) -> bool:
    """Checks the endpoint answers; on failure asks for the tunnel that reaches it.

    Returns whether the cluster answered, after any retries.
    """
    host, port = reach.endpoint(conn.cloud, conn.cluster_endpoint)
    why = net.probe(host, port)
    if not why:
        conn.tunnel = was.tunnel
        return True
    console.print(f"  [yellow]can't reach {host}:{port}: {why}[/]")
    running = net.tunnels()
    if running:
        console.print(f"  running now: {', '.join(running)}")
    conn.tunnel = q("Command that opens a tunnel to it, shown when it's down "
                    "(e.g. make -C ~/infra tunnel)", was.tunnel, blank="no tunnel")
    while True:
        answer = ask("Open the tunnel, then press Enter to check again (s to skip): ")
        if answer.strip().lower() in ("s", "skip"):
            return False
        why = net.probe(host, port)
        if not why:
            console.print(f"  [green]{host}:{port} answers[/]")
            return True
        console.print(f"  [yellow]still can't reach it: {why}[/]")


def _trust(conn: Connection, url: str, q, console: Console, net: Net) -> None:
    """Checks the install's certificate with the CA bundle given; re-asks while it fails."""
    while url:
        why = net.tls(url, conn.ca_bundle)
        if not why:
            console.print(f"  [green]{url}: TLS verified[/]")
            return
        console.print(f"  [yellow]the install at {url}: {why}[/]")
        answer = q("CA bundle (PEM) that signs it", "", _ca_problem,
                   blank="keep it; the LangSmith panels won't work")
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
        console.print("  [dim]the cluster shows where its datastores are; nothing to ask[/]")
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
        mark = "[green]✓[/]" if n.ok else ("[red]✗[/]" if n.required else "[yellow]✗[/]")
        where = f" [dim]· {BUILT.get(n.cloud, n.cloud)} only[/]" if n.cloud else ""
        console.print(f"  {mark} {n.what}{where}")
        if not n.ok:
            console.print(f"      [dim]fix: {n.fix}[/]")
    console.print("  [dim]· a tunnel or VPN to the cluster, if it's private "
                  "(add checks and asks for one)[/]")
    if any(not n.ok for n in needs):
        console.print("  [dim]Ctrl-C now to fix these first; nothing is saved until the end.[/]")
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
            console.print(f"  [yellow]{problem}[/]")
    return q


KEEP_KEY, FILE_KEY, CMD_KEY, ENV_KEY, NO_KEY = (
    "Keep it as it is", "In the connection's file", "From a command",
    "From an environment variable", "No key")
KEY_HELP = """\
[bold]Where smithtop gets this install's LangSmith API key.[/] Pick one; it replaces the others.
  [bold]In the connection's file[/]  You paste the key once. The simplest choice.
      It's kept in {file}, which only you can read.
  [bold]From a command[/]  A command that prints the key, run each time smithtop starts,
      e.g. a password manager: [dim]op read op://vault/{name}/key[/]. Nothing secret is saved.
  [bold]From an environment variable[/]  You export the key in your shell before running
      smithtop ([dim]export OKD_KEY=lsv2_...[/]); the file only names the variable.
  [bold]No key[/]  The cluster panels still work; the LangSmith workspace and instance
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
    from .config import Secret

    has = bool(was.api_key or was.api_key_cmd or was.api_key_env)
    console.print(KEY_HELP.format(file=_home_path(Path(path)) if path else f"{name}.env",
                                  name=name))
    options = ([f"{KEEP_KEY} ({key_where(was)})"] if has else []) + [
        FILE_KEY, CMD_KEY, ENV_KEY, NO_KEY]
    choice = options[pick(f"The LangSmith API key for {name}", options, 0)]
    if choice.startswith(KEEP_KEY):
        conn.api_key, conn.api_key_cmd, conn.api_key_env = (
            was.api_key, was.api_key_cmd, was.api_key_env)
    elif choice == FILE_KEY:
        while True:
            hint = "blank keeps the saved one" if was.api_key else "blank for none"
            value = secret(f"API key (not shown as you type; {hint}): ").strip()
            if not value or " " not in value:
                break
            console.print("  [yellow]a key has no spaces[/]")
        conn.api_key = Secret(value) if value else was.api_key
    elif choice == CMD_KEY:
        conn.api_key_cmd = q("Command that prints the key", was.api_key_cmd,
                             lambda v: None if v else "required")
    elif choice == ENV_KEY:
        conn.api_key_env = q("Environment variable holding the key",
                             was.api_key_env or "LANGSMITH_API_KEY",
                             lambda v: _setting_problem("api_key_env", v))
        if not net.needs(conn.api_key_env)[0].ok:
            console.print(f"  [yellow]{conn.api_key_env} isn't set in this shell: export it "
                          "before running smithtop, or the LangSmith panels say it's missing[/]")
        if conn.api_key_env == "LANGSMITH_API_KEY":
            console.print("  [dim]LANGSMITH_API_KEY is shared by every connection, so it's "
                          "only read when one connection runs[/]")


def _add(args, store: Store, console: Console, ask: Ask | None, net: Net | None = None,
         pick: menu.Pick | None = None, secret: Ask | None = None) -> int:
    """Asks for each setting in turn; blank answers take the default shown."""
    if ask is None:
        raise StoreError("add asks its questions in a terminal")
    q = _asker(ask, console)

    net = net or Net()
    old_key = store.connections[args.name].api_key_env if args.name in store.connections else ""
    needs = net.needs(old_key or "LANGSMITH_API_KEY")[1:]  # add asks where the key is
    _before(needs, console)
    name = args.name or q("Name for this connection", check=_name_problem)
    if problem := _name_problem(name):
        raise StoreError(problem)
    old = store.connections.get(name)
    if old and not _yes(ask(f"{name} exists. Change it? [y/N] ")):
        console.print("kept")
        return 1
    was = old or Connection(cloud="gcp", cluster_endpoint="")
    pick = pick or menu.numbered_pick(ask, console.print)
    clouds = list(BUILT)
    cloud = clouds[pick("Cloud", [f"{c:<10} {BUILT[c]}" for c in clouds],
                        clouds.index(was.cloud) if was.cloud in clouds else 0)]
    openshift, aws = cloud == "openshift", cloud == "aws"
    missing = [n for n in needs if n.cloud == cloud and n.required and not n.ok]
    for n in missing:
        console.print(f"[yellow]missing: {n.what}[/]\n  fix: {n.fix}")
    if missing and not _yes(ask("The cluster checks at the end need it. Continue anyway? [y/N] ")):
        console.print("nothing saved: fix it, then run smithtop add again")
        return 1
    conn = Connection(
        cloud=cloud,
        cluster_endpoint=q("API server (host:port)" if openshift
                           else "EKS API server endpoint (…eks.amazonaws.com)" if aws
                           else "Cluster control-plane IP or DNS name", was.cluster_endpoint,
                           lambda v: None if v else "required")
        .removeprefix("https://").removeprefix("http://").rstrip("/"))
    reachable = _reach(conn, was, q, ask, console, net)
    conn = Connection(
        cloud=conn.cloud, cluster_endpoint=conn.cluster_endpoint, tunnel=conn.tunnel,
        service_account="" if openshift else q(
            "AWS profile, or IAM role ARN to assume" if aws else "Service account to act as",
            was.service_account,
            blank="your default AWS credentials ($AWS_PROFILE)" if aws else "your own credentials"),
        kubeconfig=q("Kubeconfig with a token for it", was.kubeconfig, _file_problem,
                     blank="$KUBECONFIG or ~/.kube/config") if openshift else "",
        ca_bundle=q("CA bundle (PEM) that signs the install's certificate", was.ca_bundle,
                    _ca_problem, blank="a publicly trusted certificate"),
        langsmith_version=q("LangSmith version", was.langsmith_version, blank="detect it"),
        refresh_seconds=was.refresh_seconds)
    _key(name, conn, was, q, console, net, pick, secret or ask, str(store.file(name)))
    for key in ("ca_bundle", "kubeconfig"):
        if getattr(conn, key):
            setattr(conn, key, str(Path(getattr(conn, key)).expanduser().resolve()))
    problems = net.checks(Config(
        cloud=conn.cloud, cluster_endpoint=conn.cluster_endpoint,
        service_account=conn.service_account, kubeconfig=conn.kubeconfig, tunnel=conn.tunnel,
        langsmith=LangSmithConfig(ca_bundle=conn.ca_bundle)))
    ready = _report(problems, console)
    for key in ("postgres", "redis", "smithdb_postgres"):
        setattr(conn, key, getattr(was, key))
    if reachable and ready:
        console.print("  [dim]looking in the cluster for the install...[/]")
        try:
            found = net.look(conn)
        except (PanelError, ConfigError, NotImplementedError, OSError) as e:
            console.print(f"  [yellow]couldn't look: {e}[/]")
        else:
            _trust(conn, found.url, q, console, net)
            _datastores(conn, was, found.hidden, q, console, net, pick)
    if conn.api_key_env == "LANGSMITH_API_KEY":
        conn.api_key_env = ""  # the default; not worth saving
    store.add(name, conn, replace=True)
    if store.active != name and _yes(ask("Make it the active connection? [y/N] ")):
        store.use(name)
    store.save()
    active = store.active == name
    console.print(f"saved [bold]{name}[/]{' (active)' if active else ''} to "
                  f"{store.file(name)}")
    console.print("check what it can reach with [bold]smithtop "
                  + ("" if active else f"-C {name} ") + "--check[/]")
    return 0


# ------------------------------------------------------------------- edit

# Every setting of a connection, as edit lists it.
FIELDS = {
    "cloud": "Cloud",
    "cluster_endpoint": "Cluster endpoint",
    "service_account": "Service account (GCP) / profile (AWS)",
    "kubeconfig": "Kubeconfig (OpenShift)",
    "ca_bundle": "CA bundle",
    "langsmith_version": "LangSmith version",
    "api_key_env": "API key variable",
    "postgres": "LangSmith's Postgres",
    "redis": "LangSmith's Redis",
    "smithdb_postgres": "SmithDB's metastore Postgres",
    "tunnel": "Tunnel command",
    "refresh_seconds": "Refresh every (seconds)",
    "api_key_cmd": "API key command",
}
# The key's three settings are one item in edit's list, asked by _key.
KEY_SETTINGS = ("api_key_env", "api_key_cmd")
KEY_ITEM = "API key"
SAVE, CANCEL = "Save", "Cancel"


def _setting_problem(key: str, value: str) -> str | None:
    if key == "cloud":
        return None if value in BUILT else f"one of {', '.join(BUILT)}"
    if key == "cluster_endpoint":
        return None if value else "required"
    if key == "ca_bundle":
        return _ca_problem(value)
    if key == "kubeconfig":
        return _file_problem(value)
    if key == "api_key_env" and value and not value.replace("_", "").isalnum():
        return "an environment variable name: letters, digits and _"
    if key == "refresh_seconds" and value:
        try:
            if float(value) < 2:
                return "2 seconds or more"
        except ValueError:
            return "a number of seconds, e.g. 5"
    return None


def _normal(key: str, value: str) -> str:
    """A setting as it is saved: paths absolute, no scheme, defaults left out."""
    value = value.strip()
    if key == "cluster_endpoint":
        return value.removeprefix("https://").removeprefix("http://").rstrip("/")
    if key in ("ca_bundle", "kubeconfig") and value:
        return str(Path(value).expanduser().resolve())
    if key == "api_key_env" and value == "LANGSMITH_API_KEY":
        return ""
    return value


def _edit(args, store: Store, console: Console, ask: Ask | None, net: Net | None = None,
          pick: menu.Pick | None = None, secret: Ask | None = None) -> int:
    """Changes settings given as SETTING=VALUE, or picked from a list one at a time."""
    name = args.name or store.active
    if not name:
        raise StoreError("no active connection: name the one to edit")
    if "=" in name:  # `smithtop edit ca_bundle=...` means the active connection
        args.changes, name = [name, *args.changes], store.active
        if not name:
            raise StoreError("no active connection: name the one to edit")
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
            if problem := _setting_problem(setting, value.strip()):
                raise StoreError(f"{setting}: {problem}")
            values[setting] = _normal(setting, value)
    else:
        if ask is None:
            raise StoreError("edit lists settings in a terminal; elsewhere give SETTING=VALUE")
        pick = pick or menu.numbered_pick(ask, console.print)
        current = 0
        while True:
            keys = [k for k in FIELDS if k not in KEY_SETTINGS and not (
                (k == "service_account" and values["cloud"] == "openshift")
                or (k == "kubeconfig" and values["cloud"] in ("gcp", "aws")))]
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
                clouds = list(BUILT)
                values[setting] = clouds[pick("Cloud", [f"{c:<10} {BUILT[c]}" for c in clouds],
                                              clouds.index(values[setting])
                                              if values[setting] in clouds else 0)]
                continue
            while True:
                old = values[setting]
                answer = ask(f"{FIELDS[setting]} [{old or '-'}] (Enter keeps it, - clears it): ")
                answer = old if not answer.strip() else "" if answer.strip() == "-" else answer
                problem = _setting_problem(setting, answer.strip())
                if not problem:
                    values[setting] = _normal(setting, answer)
                    break
                console.print(f"  [yellow]{problem}[/]")

    changed = {k: v for k, v in values.items() if v != before[k]}
    if not changed and not key_changed:
        console.print("nothing changed")
        return 0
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
    cfg = Config(cloud=values["cloud"], cluster_endpoint=values["cluster_endpoint"],
                 service_account=values["service_account"], kubeconfig=values["kubeconfig"],
                 tunnel=values["tunnel"], langsmith=LangSmithConfig(ca_bundle=values["ca_bundle"]))
    _report([p for p in net.checks(cfg)], console)
    console.print("check what it can reach with [bold]smithtop "
                  + ("" if store.active == name else f"-C {name} ") + "--check[/]")
    return 0


ACTIONS = {"ls": _ls, "show": _show, "use": _use, "rm": _rm}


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


def _fleet(args: argparse.Namespace, store: Store, console: Console, net: Net,
           screen: menu.Screen | None = None, back: bool = False) -> str:
    """The fleet view of every connection in the folder; returns run_fleet's answer."""
    from . import demo
    from .dashboard import BASE_RATE
    from .fleet import run_fleet

    names = sorted(store.connections)
    test = getattr(args, "test", False)
    if not names and not test:
        raise StoreError(f"no connections in {store.path}: add one with smithtop add")
    many = len(names) > 1

    def build(n: str):
        return demo.runtime(n) if test and demo.is_demo(n) else \
            _runtime(n, args, store, console, net, many)

    def save_hidden(hidden: set[str]) -> None:
        # Made-up clusters stay out of the folder; v hides them for this run only.
        store.set_hidden({n for n in hidden if n in store.connections})

    return run_fleet(names + (demo.names() if test else []), build, store.hidden(),
                     save_hidden, console=console, screen=screen,
                     rate=max(2.0, args.interval) if args.interval else BASE_RATE, back=back)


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
        cfg = Config(cloud=conn.cloud, cluster_endpoint=conn.cluster_endpoint,
                     service_account=conn.service_account, kubeconfig=conn.kubeconfig,
                     tunnel=conn.tunnel, langsmith=LangSmithConfig(ca_bundle=conn.ca_bundle))
        try:
            blocking = [p for p in self.net.checks(cfg) if p.blocking]
            if blocking:
                return "red", blocking[0].what
            why = self.net.probe(*reach.endpoint(conn.cloud, conn.cluster_endpoint))
        except Exception as e:  # a reason on the dot, never a crash in the menu
            return "red", f"{type(e).__name__}: {e}"
        if why:
            return "red", "can't reach it" + (" (opens its tunnel)" if conn.tunnel else "")
        return "green", ""

    def get(self, name: str) -> tuple[str, str]:
        fut = self.pending.get(name)
        if fut is not None and fut.done():
            self.found[name] = fut.result()
        return self.found.get(name, ("grey50", "checking…"))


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
            self.store = Store(self.store.path)
        except StoreError as e:
            self.console.print(f"[red]error:[/] {e}")

    def run(self) -> int:
        names = sorted(self.store.connections)
        current = names.index(self.store.active) if self.store.active in names else 0
        while True:
            self._reload()
            names = sorted(self.store.connections)
            self.status.check(self.store)
            what, key, current = self.screen.choose(
                self._title(names), lambda names=names: self._items(names), current,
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
            else:  # add
                done = self._step(lambda: _add(argparse.Namespace(name=None), self.store,
                                               self.console, self.ask, self.net, self.pick,
                                               secret=self.secret))
            if done == "quit":
                return 0

    def _title(self, names: list[str]) -> str:
        n = len(names)
        return (f"[bold black on cyan] smithtop config [/] [grey62]{n} connection"
                f"{'' if n == 1 else 's'} in {_home_path(self.store.path)}[/]")

    def _items(self, names: list[str]) -> list[menu.Item]:
        Item = menu.Item
        items = []
        for n in names:
            c = self.store.connections[n]
            dot, why = self.status.get(n)
            if dot == "green" and self.health.get(n) == "red":
                dot, why = "red", "a panel failed in its last dashboard"
            items.append(Item(n, ("conn", n), f"{c.cloud:<10} {c.cluster_endpoint}",
                              dot=dot, hint=why, more=True))
        if not names:
            items.append(Item(f"no connections saved in {self.store.path}", enabled=False))
        items.append(Item("", enabled=False))
        if names:
            items.append(Item("Open the fleet view", ("fleet",),
                              hint="every connection on one page"))
        items.append(Item("Add a connection…", ("add",)))
        items.append(Item("Go to the connections folder", ("folder",),
                          hint=f"a shell in {_home_path(self.store.path)}; exit comes back"))
        items.append(Item("Quit", ("quit",)))
        return items

    def _folder(self) -> str:
        """A shell in the folder, for editing the files by hand; then reads them again."""
        path = self.store.path
        path.mkdir(mode=0o700, parents=True, exist_ok=True)
        self.console.print(f"[dim]a shell in {path}: edit the NAME.env files, then type "
                           "[bold]exit[/] to come back to smithtop[/]")
        _shell(path)
        try:
            self.store = Store(path)
        except StoreError as e:
            self.console.print(f"[red]error:[/] {e}")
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
            self.console.print("\ncanceled; nothing changed")
        except (StoreError, ConfigError) as e:
            self.console.print(f"[red]error:[/] {e}")
        self._pause()
        return "menu"

    def _watch(self, names: list[str]) -> str:
        many = len(names) > 1
        self.console.print(f"[dim]connecting to {', '.join(names)}...[/]")
        try:
            runtimes = [_runtime(n, self.args, self.store, self.console, self.net, many)
                        for n in names]
        except (SystemExit, ConfigError) as e:
            if isinstance(e, ConfigError):
                self.console.print(f"[red]error:[/] {e}")
            self._pause()
            return "menu"
        tab = tab_index(self.args.tab) if self.args.tab else None
        result = run_dashboard(runtimes, tab=tab, console=self.console, back=True)
        self.health.update({rt.name: rt.health() for rt in runtimes})
        return "quit" if result == "quit" else "menu"

    def _step_fleet(self) -> str:
        try:
            return _fleet(self.args, self.store, self.console, self.net, self.screen,
                          back=True)
        except StoreError as e:
            self.console.print(f"[red]error:[/] {e}")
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
                          f"{_masked(c).replace('[dim]-[/]', '-') if key else '-'}",
                          enabled=False))
        if c.ignored:
            items.append(Item(f"ignored lines: {', '.join(c.ignored)}", enabled=False))
        items += [Item("", enabled=False), Item("← Back", "back")]
        self.screen.choose(f"[bold]{name}[/]  [grey62]{c.path or self.store.file(name)}[/]",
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
            if self.store.active != name:
                items.append(Item("Make it the active connection", "use"))
            items += [Item("Remove…", "rm"), Item("", enabled=False), Item("← Back", "back")]
            title = (f"[bold]{name}[/]  [grey62]{c.cloud} · {c.cluster_endpoint} · "
                     f"{c.path or self.store.file(name)}[/]")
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
            elif key == "use":
                self.store.use(name)
                self.store.save()
                return "menu"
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
