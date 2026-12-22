"""Configuration: a few inputs, everything else is discovered from the cluster.

Required: the cloud and the cluster's control-plane endpoint (IP or DNS name).
Optional: the service account to act as (else your own credentials), the
install's CA bundle (when its TLS certificate is from a private CA), the
LangSmith version (else read from the backend image tag), where LangSmith's
Postgres and Redis are (else discovered, when the cluster shows it), and the
command that opens a tunnel to the cluster (shown when it can't be reached).

They come from a TOML file, a saved connection (see connections.py),
environment variables or command-line flags (in increasing priority). The
LangSmith API key comes from the connection's file, a command it names, or the
environment, and is never included in any repr or message. When several
connections run at once, the shared environment (SMITHTOP_* and an exported
LANGSMITH_API_KEY) is ignored, so one install's key never reaches another.
"""


from __future__ import annotations

import os
import tomllib
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

DEFAULT_CONFIG_PATHS = (
    Path("smithtop.toml"),
    Path("~/.config/smithtop/config.toml").expanduser(),
)
CLOUDS = ("gcp", "openshift", "aws", "azure")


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
    cloud: str = ""
    cluster_endpoint: str = ""
    service_account: str = ""
    kubeconfig: str = ""  # OpenShift: the kubeconfig to read (default $KUBECONFIG, ~/.kube/config)
    langsmith_version: str = ""
    refresh_seconds: float = 10.0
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


FILE_KEYS = {"cloud": str, "cluster_endpoint": str, "service_account": str, "kubeconfig": str,
             "langsmith_version": str, "ca_bundle": str, "refresh_seconds": float,
             "window_minutes": int, "postgres": str, "redis": str,
             "smithdb_postgres": str, "tunnel": str}
ENV_KEYS = {f"SMITHTOP_{k.upper()}": k for k in FILE_KEYS}


def _apply(cfg: Config, key: str, value: Any) -> None:
    value = FILE_KEYS[key](value)
    if key in ("window_minutes", "ca_bundle"):
        setattr(cfg.langsmith, key, value)
    else:
        setattr(cfg, key, value)


def load_config(path: str | os.PathLike | None = None, env: dict[str, str] | None = None,
                overrides: dict[str, Any] | None = None,
                connection: tuple[str, Any] | None = None, shared_env: bool = True) -> Config:
    """connection is (name, connections.Connection), applied over the file.

    shared_env False (several connections at once) ignores the SMITHTOP_*
    variables and an exported LANGSMITH_API_KEY.
    """
    env = dict(os.environ) if env is None else env
    cfg = Config()

    if path or env.get("SMITHTOP_CONFIG"):
        chosen: Path | None = Path(path or env["SMITHTOP_CONFIG"]).expanduser()
        if not chosen.is_file():
            raise ConfigError(f"config file not found: {chosen}")
    else:
        chosen = next((p for p in DEFAULT_CONFIG_PATHS if p.is_file()), None)

    if chosen:
        try:
            data = tomllib.loads(chosen.read_text())
        except tomllib.TOMLDecodeError as e:
            raise ConfigError(f"{chosen}: {e}") from None
        cfg.source = str(chosen)
        for key, value in data.items():
            if key not in FILE_KEYS:
                hint = (" (set it in the environment instead)"
                        if "key" in key.lower() or "secret" in key.lower() else "")
                raise ConfigError(f"unknown setting in {chosen.name}: {key}{hint}")
            _apply(cfg, key, value)

    if connection:
        name, conn = connection
        cfg.connection = name
        for key, value in conn.settings().items():
            if key == "api_key_env":
                cfg.langsmith.api_key_env = value
            elif key != "api_key_cmd":
                _apply(cfg, key, value)
    if shared_env:
        for var, key in ENV_KEYS.items():
            if env.get(var):
                _apply(cfg, key, env[var])
    for key, value in (overrides or {}).items():
        if value not in (None, ""):
            _apply(cfg, key, value)

    _api_key(cfg, connection[1] if connection else None, env, shared_env)

    if not cfg.cloud and not cfg.cluster_endpoint:
        raise ConfigError("nothing to connect to: save a connection with `smithtop add "
                          "NAME`, or pass --cloud and --cluster")
    cfg.cloud = cfg.cloud.lower()
    if cfg.cloud not in CLOUDS:
        raise ConfigError(f"cloud must be one of {', '.join(CLOUDS)} (got {cfg.cloud or 'nothing'})")
    if not cfg.cluster_endpoint:
        raise ConfigError("cluster_endpoint is required: the cluster's control-plane IP or DNS "
                          "name (save one with `smithtop add`)")
    cfg.cluster_endpoint = (cfg.cluster_endpoint.removeprefix("https://")
                            .removeprefix("http://").rstrip("/"))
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
