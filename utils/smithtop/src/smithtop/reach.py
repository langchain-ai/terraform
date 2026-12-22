"""Whether the cluster's API server can be reached from here, and if not, why.

A private cluster is often reached through a tunnel (sshuttle, an SSH
forward, an IAP tunnel, a VPN). When the endpoint doesn't answer and the
connection has a TUNNEL command, smithtop runs it in a terminal (open_tunnel),
so its logins and password prompts reach you, and waits for the cluster to
answer. Otherwise it says which tunnel-like programs are running.

A tunnel command that stays in the foreground runs as long as smithtop does
and is stopped when smithtop exits; one that puts itself in the background
(sshuttle -D, ssh -f) keeps running.
"""

from __future__ import annotations

import atexit
import os
import re
import socket
import subprocess
import time
from collections.abc import Callable

# What a running tunnel looks like in `ps`, and what to call it.
TUNNELS = (
    (re.compile(r"(^|/)sshuttle\b"), "sshuttle"),
    (re.compile(r"start-iap-tunnel"), "gcloud IAP tunnel"),
    (re.compile(r"(^|/)ssh\s(.*\s)?-[a-zA-Z]*[LDw]"), "ssh port forward"),
    (re.compile(r"(^|/)kubectl\s.*port-forward"), "kubectl port-forward"),
    (re.compile(r"(^|/)(openvpn|wg-quick|wireguard-go|tailscaled|cloudflared|"
                r"openconnect|globalprotect|aws-vpn-client)\b", re.I), None),
)
PROXY_VARS = ("HTTPS_PROXY", "https_proxy", "ALL_PROXY", "all_proxy")

Probe = Callable[[str, int], "str | None"]


def endpoint(cloud: str, cluster_endpoint: str) -> tuple[str, int]:
    """The API server's host and port: OpenShift listens on 6443, GKE and EKS on 443."""
    value = cluster_endpoint.removeprefix("https://").removeprefix("http://").rstrip("/")
    default = 6443 if cloud == "openshift" else 443
    if value.startswith("["):  # [ipv6]:port
        host, _, rest = value[1:].partition("]")
        return host, int(rest[1:]) if rest.startswith(":") and rest[1:].isdigit() else default
    host, _, port = value.partition(":")
    return host, int(port) if port.isdigit() else default


def problem(host: str, port: int, timeout: float = 3.0,
            env: dict[str, str] | None = None) -> str | None:
    """Why host:port can't be reached, or None if it answered (or a proxy decides)."""
    env = os.environ if env is None else env
    if any(env.get(v) for v in PROXY_VARS):
        return None  # requests goes through the proxy; a direct try says nothing
    try:
        addrs = socket.getaddrinfo(host, port, type=socket.SOCK_STREAM)
    except socket.gaierror:
        return f"{host} doesn't resolve"
    last = ""
    for family, kind, proto, _, addr in addrs[:3]:
        s = socket.socket(family, kind, proto)
        s.settimeout(timeout)
        try:
            s.connect(addr)
            return None
        except TimeoutError:
            last = f"no answer from {host}:{port} in {timeout:g}s"
        except ConnectionRefusedError:
            last = f"{host}:{port} refused the connection"
        except OSError as e:
            last = f"{host}:{port}: {e.strerror or e}"
        finally:
            s.close()
    return last or f"{host} doesn't resolve"


def running_tunnels(ps: Callable[[], str] | None = None) -> list[str]:
    """Names of tunnel or VPN programs running now, for a hint; [] if unknown."""
    try:
        text = ps() if ps else subprocess.run(
            ["ps", "-axo", "command"], capture_output=True, text=True, timeout=3).stdout
    except (OSError, subprocess.SubprocessError):
        return []
    found: list[str] = []
    for line in text.splitlines():
        for pattern, label in TUNNELS:
            m = pattern.search(line)
            if m:
                name = label or m.group(2).lower()
                if name not in found:
                    found.append(name)
                break
    return found


def advice(reason: str, tunnel: str, running: list[str], connection: str = "",
           tried: bool = False) -> list[str]:
    """What to tell someone whose cluster didn't answer. tried: its tunnel command ran."""
    lines = [f"can't reach the cluster: {reason}"]
    if tunnel and tried:
        lines.append(f"its tunnel command ran, but the cluster didn't answer:  {tunnel}")
    elif tunnel:
        lines.append(f"this connection is reached through a tunnel; open it with:  {tunnel}")
    if running:
        lines.append(f"running now: {', '.join(running)}, but the cluster still didn't answer")
    elif not tunnel:
        lines.append("if the cluster is private, open your tunnel or VPN first")
    if not tunnel and connection:
        lines.append(f"save the command that opens it and smithtop runs it next time: "
                     f"smithtop edit {connection} TUNNEL=\"...\" (or smithtop config)")
    return lines


# Tunnel commands still running that smithtop started; stopped when it exits.
_STARTED: list[subprocess.Popen] = []


@atexit.register
def _stop_tunnels() -> None:
    for proc in _STARTED:
        if proc.poll() is None:
            proc.terminate()


Say = Callable[[str], None]


def open_tunnel(cmd: str, host: str, port: int, probe: Probe | None = None,
                say: Say = print, settle: float = 20.0, every: float = 1.0) -> str | None:
    """Runs a connection's tunnel command in this terminal and waits for host:port.

    The command runs in your shell with the terminal, so logins, sudo and other
    prompts work. Returns None once the cluster answers, else why it didn't:
    the command failed, it finished and the cluster still didn't answer within
    `settle` seconds, or Ctrl-C stopped the wait.
    """
    probe = probe or problem
    shell = os.environ.get("SHELL") or "/bin/sh"
    say(f"{host}:{port} doesn't answer; opening its tunnel:  {cmd}")
    say("answer any prompts it shows · Ctrl-C stops waiting")
    try:
        proc = subprocess.Popen([shell, "-c", cmd])
    except OSError as e:
        return f"couldn't run the tunnel command: {e.strerror}"
    _STARTED.append(proc)
    finished = None
    try:
        while True:
            why = probe(host, port)
            if not why:
                say(f"{host}:{port} answers")
                return None
            code = proc.poll()
            if code is not None and code != 0:
                return f"the tunnel command failed (exit status {code})"
            if code == 0:
                finished = finished or time.monotonic()
                if time.monotonic() - finished > settle:
                    return f"the tunnel command finished, but {why}"
            time.sleep(every)
    except KeyboardInterrupt:
        if proc.poll() is None:
            proc.terminate()
        return "stopped waiting for the tunnel"


def tls_problem(url: str, ca_bundle: str = "", timeout: float = 8.0) -> str | None:
    """Why the install at url isn't trusted with this CA bundle, or None.

    Only certificate problems count: anything else (a timeout, an error page) is
    for the LangSmith panels to report.
    """
    import requests

    verify: bool | str = str(os.path.expanduser(ca_bundle)) if ca_bundle else True
    try:
        requests.get(url.rstrip("/") + "/api/v1/ok", verify=verify, timeout=timeout)
    except requests.exceptions.SSLError as e:
        m = re.search(r"verify failed: ([^(')\]]+)", str(e))
        return "its TLS certificate isn't trusted" + (f" ({m.group(1).strip()})" if m else "")
    except (requests.RequestException, OSError):
        return None
    return None
