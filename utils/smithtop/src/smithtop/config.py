"""Configuration: which cluster, a few optional inputs, everything else discovered.

The cluster is a kubeconfig context, found as kubectl finds it: KUBECONFIG
(--kubeconfig) else $KUBECONFIG else ~/.kube/config, and CONTEXT (--context)
else the current-context. Optional: CLOUD, which overrides the adapter detected
from the cluster; the cloud identity for cloud metrics (a GCP service account to
impersonate, an AWS profile or role); the install's CA bundle (when its TLS
certificate is from a private CA); the LangSmith version (else read from the
backend image tag); where LangSmith's Postgres and Redis are (else discovered,
when the cluster shows it); and the command that opens a tunnel to the cluster.

They come from a saved connection (see connections.py), then command-line flags.
The LangSmith API key comes from the connection's file, a command it names, or
the environment, and is never included in any repr or message. When several
connections run at once, an exported LANGSMITH_API_KEY is ignored, so one
install's key never reaches another.
"""


from __future__ import annotations

import os
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

CLOUDS = ("kubernetes", "aws", "gcp", "openshift")


class ConfigError(Exception):
    pass


class Secret:
    """Holds a value without ever showing it in repr or str."""

    def __init__(self, value: str | None):
        self._value = value or None

    def get(self) -> str | None:
        return self._value

    def __bool__(self) -> bool:
        return bool(self._value)

    def __repr__(self) -> str:
        return "Secret(set)" if self._value else "Secret(unset)"

    __str__ = __repr__


@dataclass
class LangSmithConfig:
    """How to call the LangSmith API once discovery has found its URL."""

    api_key: Secret = field(default_factory=lambda: Secret(None))
    api_key_env: str = "LANGSMITH_API_KEY"
    api_key_source: str = ""  # where the key came from, for messages
    ca_bundle: str = ""
    timeout_seconds: float = 15.0
    # The key goes only to a URL the connection sets, never one discovery found
    # (smithtop config > Settings).
    pinned_url_only: bool = False
    window_minutes: int = 60
    max_projects: int = 10

    key_file: str = ""  # the connection's file, where a key can go

    def key_hint(self) -> str:
        """Where to put a key, for messages."""
        if self.key_file:
            return f"LANGSMITH_API_KEY in {self.key_file}"
        return self.api_key_env

    def verify(self) -> bool | str:
        return str(Path(self.ca_bundle).expanduser()) if self.ca_bundle else True


@dataclass
class Config:
    kubeconfig: str = ""  # the kubeconfig file (default $KUBECONFIG, then ~/.kube/config)
    context: str = ""     # the context in it (default its current-context)
    cloud: str = ""       # the adapter, when detection shouldn't choose (see cloud.detect)
    service_account: str = ""  # the cloud identity for cloud metrics: GCP SA, AWS profile or role
    langsmith_version: str = ""
    # The install's URL, when discovery shouldn't choose: backends that disagree on it
    # get no API key until this names the right one.
    langsmith_url: str = ""
    # Pods every 5 s and the rest in proportion (dashboard.every): 10 s felt behind a
    # rollout. u/U still step from 2 s to 60 s, or pause.
    refresh_seconds: float = 5.0
    # Boxes saying what a missing feature (Prometheus, an admin key) would show and how to
    # add it. Off draws the layout without them; p changes it live.
    placeholders: bool = True
    # Volume use from each node's kubelet when no Prometheus answers: smithtop config >
    # Settings, off by default, because nodes/proxy also allows exec (settings.KUBELET_STATS).
    kubelet_stats: bool = False
    langsmith: LangSmithConfig = field(default_factory=LangSmithConfig)
    source: str = ""
    connection: str = ""  # the saved connection's name, when one was used
    postgres: str = ""    # where LangSmith's Postgres is: namespace/name or a host
    redis: str = ""       # where LangSmith's Redis is: namespace/name or a host
    smithdb_postgres: str = ""  # where SmithDB's metastore is: namespace/name or a host
    tunnel: str = ""      # the command that opens a tunnel to the cluster

    @property
    def datastores(self) -> dict[str, str]:
        return {k: v for k, v in (("postgres", self.postgres), ("redis", self.redis),
                                  ("smithdb_postgres", self.smithdb_postgres)) if v}


def on_off(value: Any) -> bool:
    """A setting that is on or off: true/on/yes/1 or false/off/no/0; anything else is on."""
    if isinstance(value, bool):
        return value
    return str(value).strip().lower() not in ("false", "off", "no", "0")


KEYS = {"kubeconfig": str, "context": str, "cloud": str, "service_account": str,
        "langsmith_version": str, "langsmith_url": str, "ca_bundle": str, "refresh_seconds": float,
        "window_minutes": int, "postgres": str, "redis": str, "smithdb_postgres": str,
        "tunnel": str, "placeholders": on_off}


def _apply(cfg: Config, key: str, value: Any) -> None:
    value = KEYS[key](value)
    if key in ("window_minutes", "ca_bundle"):
        setattr(cfg.langsmith, key, value)
    else:
        setattr(cfg, key, value)


def load_config(env: dict[str, str] | None = None, overrides: dict[str, Any] | None = None,
                connection: tuple[str, Any] | None = None, shared_env: bool = True) -> Config:
    """connection is (name, connections.Connection); overrides (the flags) win over it.

    shared_env False (several connections at once) ignores an exported
    LANGSMITH_API_KEY.
    """
    env = dict(os.environ) if env is None else env
    cfg = Config()
    from .settings import kubelet_stats

    cfg.kubelet_stats = kubelet_stats(env)
    from .settings import pinned_url

    cfg.langsmith.pinned_url_only = pinned_url(env)
    if connection:
        from .connections import command_refusal  # connections imports this module

        name, conn = connection
        cfg.connection = name
        if why := command_refusal(conn):
            raise ConfigError(f"{name}: {why}")
        for key, value in conn.settings().items():
            if key == "api_key_env":
                cfg.langsmith.api_key_env = value
            elif key != "api_key_cmd":
                _apply(cfg, key, value)
    for key, value in (overrides or {}).items():
        if value not in (None, ""):
            _apply(cfg, key, value)

    _api_key(cfg, connection[1] if connection else None, env, shared_env)

    cfg.cloud = cfg.cloud.lower()
    if cfg.cloud and cfg.cloud not in CLOUDS:
        raise ConfigError(f"cloud must be one of {', '.join(CLOUDS)}, or unset to detect it "
                          f"(got {cfg.cloud})")
    return cfg


def _api_key(cfg: Config, conn: Any, env: dict[str, str], shared_env: bool) -> None:
    """The connection's own key, else its command's, else the environment's.

    The default variable, LANGSMITH_API_KEY, is shared by every connection, so
    it is read only when one connection runs.
    """
    from .connections import StoreError, exposed, run_key_command

    ls = cfg.langsmith
    if conn is not None and conn.path is not None:
        ls.key_file = str(conn.path)
        if not cfg.source:
            cfg.source = str(conn.path)
    if conn is not None and conn.api_key:
        if conn.path is not None and (problem := exposed(conn.path)):
            raise ConfigError(problem)
        ls.api_key, ls.api_key_source = conn.api_key, f"{conn.path.name if conn.path else 'file'}"
        return
    if conn is not None and conn.api_key_cmd:
        try:
            ls.api_key = Secret(run_key_command(
                conn.api_key_cmd, conn.path.parent if conn.path else None))
        except StoreError as e:
            raise ConfigError(f"{cfg.connection}: {e}") from None
        ls.api_key_source = "LANGSMITH_API_KEY_CMD"
        return
    if shared_env or ls.api_key_env != "LANGSMITH_API_KEY":
        ls.api_key = Secret(env.get(ls.api_key_env))
        ls.api_key_source = f"${ls.api_key_env}"
    else:
        ls.api_key, ls.api_key_source = Secret(None), "none (the shared $LANGSMITH_API_KEY " \
            "isn't used when several connections run)"
