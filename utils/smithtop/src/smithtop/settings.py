"""smithtop's own settings, the same for every connection: the colours, whether the
kubelet's stats may be read, and whether a cluster without TLS checks may be read. They live in one file in the root folder of connections
(~/.config/smithtop/settings, KEY=VALUE lines), changed in `smithtop config` > Settings.

Only the root folder's file is read. A project's .smithtop/ folder can come from a cloned
repository, and these settings change what smithtop asks the cluster for, so a repository
never chooses them.
"""

from __future__ import annotations

from dataclasses import dataclass
from pathlib import Path

from . import schemes

FILE = "settings"


@dataclass(frozen=True)
class Setting:
    key: str
    label: str
    choices: tuple[str, ...]  # the first is the default
    help: str


THEME = Setting("THEME", "Colours", ("auto", "dark", "light", *schemes.SPECS),
                "A chosen palette also paints the window background. Auto keeps the "
                "terminal's own. SMITHTOP_THEME overrides this.")
KUBELET_STATS = Setting(
    "KUBELET_STATS", "Volume use from the kubelet", ("off", "on"),
    "Without Prometheus, smithtop can read volume use from each node's kubelet. That needs "
    "the nodes/proxy permission, which is not read-only. It also lets the reader run "
    "commands in any pod, even without pods/exec. Use the cluster's Prometheus if you can.")
INSECURE_TLS = Setting(
    "INSECURE_TLS", "Clusters without TLS checks", ("off", "on"),
    "Some kubeconfigs turn off certificate checks (insecure-skip-tls-verify). Anyone on the "
    "network path can then pose as the cluster and take its token. Add the cluster's CA to "
    "the kubeconfig instead if you can.")
PINNED_URL = Setting(
    "PINNED_URL", "API key only to a URL you set", ("off", "on"),
    "Off sends the key to the URL the cluster's LangSmith backends name. On sends it only "
    "to a LANGSMITH_URL set in the connection. Use it when others can deploy to the cluster.")
SETTINGS = (THEME, KUBELET_STATS, INSECURE_TLS, PINNED_URL)
_BY_KEY = {s.key: s for s in SETTINGS}


def path(env: dict[str, str] | None = None) -> Path:
    from .connections import config_dir  # connections imports config, which imports this

    return config_dir(env) / FILE


def load(env: dict[str, str] | None = None) -> dict[str, str]:
    """Every setting's value: the file's where it is valid, else the default. A missing or
    unreadable file is all defaults."""
    values = {s.key: s.choices[0] for s in SETTINGS}
    try:
        text = path(env).read_text()
    except (OSError, UnicodeDecodeError):
        return values
    for line in text.splitlines():
        key, sep, value = line.partition("=")
        setting = _BY_KEY.get(key.strip())
        value = value.strip().strip("'\"").lower()
        if sep and setting and value in setting.choices:
            values[setting.key] = value
    return values


def save(values: dict[str, str], env: dict[str, str] | None = None) -> Path:
    """Writes the settings that differ from their defaults, owner-only, never through a
    symlink."""
    from .connections import _private_write

    target = path(env)
    target.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    lines = [f"{s.key}={values[s.key]}\n" for s in SETTINGS
             if values.get(s.key, s.choices[0]) != s.choices[0]]
    _private_write(target, "".join(lines))
    return target


def kubelet_stats(env: dict[str, str] | None = None) -> bool:
    return load(env)[KUBELET_STATS.key] == "on"


def insecure_tls(env: dict[str, str] | None = None) -> bool:
    return load(env)[INSECURE_TLS.key] == "on"


def pinned_url(env: dict[str, str] | None = None) -> bool:
    return load(env)[PINNED_URL.key] == "on"


def theme(env: dict[str, str] | None = None) -> str:
    """dark or light when chosen in the settings, else auto."""
    return load(env)[THEME.key]
