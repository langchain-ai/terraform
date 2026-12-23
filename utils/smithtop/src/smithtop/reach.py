"""Whether the cluster's API server can be reached from here, and if not, why.

A private cluster is often reached through a tunnel (sshuttle, an SSH
forward, an IAP tunnel, a VPN). When the endpoint doesn't answer, smithtop
says which tunnel-like programs are running and, when the connection has a
TUNNEL command, shows it for you to run in a terminal of your own.
smithtop never runs it: a tunnel takes the terminal it runs in, and its
logins can open a browser when they don't need to.
"""

from __future__ import annotations

import os
import re
import socket
import subprocess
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


def advice(reason: str, tunnel: str, running: list[str], connection: str = "") -> list[str]:
    """What to tell someone whose cluster didn't answer."""
    lines = [f"can't reach the cluster: {reason}"]
    if tunnel:
        lines.append(f"this connection is reached through a tunnel; run it in another terminal, "
                     f"then start smithtop again:  {tunnel}")
    if running:
        lines.append(f"running now: {', '.join(running)}, but the cluster still didn't answer")
    elif not tunnel:
        lines.append("if the cluster is private, open your tunnel or VPN first")
    if not tunnel and connection:
        lines.append(f"save the command that opens it and smithtop shows it next time: "
                     f"smithtop edit {connection} TUNNEL=\"...\" (or smithtop config)")
    return lines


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
