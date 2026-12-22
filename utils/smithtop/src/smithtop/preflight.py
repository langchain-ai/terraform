"""What has to be in place before smithtop can talk to a cluster, checked up front.

Each check says what is missing and how to fix it, so a run never fails with
only a stack trace or a wall of identical panel errors. Blocking problems stop
the run; the rest are shown as warnings.
"""

from __future__ import annotations

import base64
import json
import shlex
import shutil
import time
from dataclasses import dataclass
from pathlib import Path

from .config import Config

GCLOUD_INSTALL = "https://cloud.google.com/sdk/docs/install"
WARN_DAYS = 3


@dataclass
class Problem:
    what: str
    fix: str
    blocking: bool = True


def _gcloud_login() -> str:
    if shutil.which("gcloud"):
        return "run: gcloud auth application-default login"
    return (f"install the Google Cloud CLI ({GCLOUD_INSTALL}), "
            "then run: gcloud auth application-default login")


def gcp(cfg: Config) -> list[Problem]:
    """Application Default Credentials exist and still refresh."""
    try:
        import google.auth
        from google.auth.exceptions import DefaultCredentialsError, RefreshError
        from google.auth.transport.requests import Request
    except ImportError:
        return [Problem("the google-auth package is missing",
                        "reinstall smithtop: pip install -e . in its folder")]
    try:
        creds, _ = google.auth.default(
            scopes=["https://www.googleapis.com/auth/cloud-platform"])
    except DefaultCredentialsError:
        return [Problem("no Google credentials (Application Default Credentials)",
                        _gcloud_login())]
    try:
        creds.refresh(Request())
    except RefreshError as e:
        return [Problem(f"your Google credentials no longer work ({_first_line(e)})",
                        _gcloud_login())]
    except Exception as e:  # network: the reach check reports it better
        return [Problem(f"couldn't refresh Google credentials ({_first_line(e)})",
                        "check the network, then retry", blocking=False)]
    return []


def kubeconfig(cfg: Config) -> list[Problem]:
    """The context resolves to credentials, its exec plugin is installed, and a token
    in it hasn't expired."""
    from .cloud import kubeconfig as kc
    from .errors import PanelError

    try:
        creds = kc.load(cfg.kubeconfig, cfg.context)
    except PanelError as e:
        return [Problem(str(e), "source your install's set-kubeconfig.sh (or run your "
                        "cloud's get-credentials), or pass --kubeconfig and --context")]
    if creds.exec:
        command = str(creds.exec.get("command") or "")
        found = shutil.which(command) or (
            "/" in command and (creds.base / Path(command).expanduser()).is_file())
        if not found:
            hint = str(creds.exec.get("installHint") or "").strip().splitlines()
            return [Problem(f"context {creds.context} signs in with {command}, which isn't "
                            "installed", hint[0] if hint else f"install {command}")]
        return []
    token = creds.token
    if not token and creds.token_file and creds.token_file.is_file():
        token = creds.token_file.read_text().strip()
    exp = _jwt_expiry(token or "")
    if exp is None:
        return []
    left = exp - time.time()
    when = time.strftime("%Y-%m-%d %H:%M", time.localtime(exp))
    fix = "get a new token: oc login, kubectl create token, or examples/openshift-reader.sh"
    if left <= 0:
        return [Problem(f"the token in context {creds.context} expired at {when}", fix)]
    if left < WARN_DAYS * 86400:
        return [Problem(f"the token in context {creds.context} expires at {when}", fix,
                        blocking=False)]
    return []


def aws(cfg: Config) -> list[Problem]:
    """AWS credentials resolve and still work (one sts:GetCallerIdentity)."""
    try:
        import boto3  # noqa: F401
    except ImportError:
        return [Problem("the boto3 package is missing",
                        "reinstall smithtop: pip install -e . in its folder")]
    from .cloud.aws import LOGIN_FIX, _call, aws_session
    from .errors import NoAccess, NotConfigured, PanelError

    try:
        session = aws_session(cfg)
        if session.get_credentials() is None:
            return [Problem("no AWS credentials", "sign in: aws sso login --profile NAME, "
                            "and name the profile in the connection (or set AWS_PROFILE)")]
        _call(lambda: session.client("sts", region_name=session.region_name or "us-east-1")
              .get_caller_identity(), "sts:GetCallerIdentity")
    except (NotConfigured, NoAccess) as e:
        return [Problem(f"your AWS credentials don't work ({_first_line(e)})", LOGIN_FIX)]
    except PanelError as e:  # network: the reach check reports it better
        return [Problem(f"couldn't check AWS credentials ({_first_line(e)})",
                        "check the network, then retry", blocking=False)]
    except Exception as e:  # a credential provider failing in its own way
        return [Problem(f"your AWS credentials don't work ({_first_line(e)})", LOGIN_FIX)]
    return []


def ca_bundle(cfg: Config) -> list[Problem]:
    path = cfg.langsmith.ca_bundle
    if not path:
        return []
    p = Path(path).expanduser()
    if not p.is_file():
        return [Problem(f"the CA bundle {p} doesn't exist",
                        "fix the path with smithtop add NAME", blocking=False)]
    try:
        if b"-----BEGIN CERTIFICATE-----" not in p.read_bytes()[:1_000_000]:
            return [Problem(f"{p} has no PEM certificate in it",
                            "point the connection at the install's CA (PEM)", blocking=False)]
    except OSError as e:
        return [Problem(f"can't read {p}: {e.strerror}", "check its permissions",
                        blocking=False)]
    return []


def tunnel(cfg: Config) -> list[Problem]:
    """The program the tunnel command starts is installed."""
    if not cfg.tunnel:
        return []
    try:
        words = shlex.split(cfg.tunnel)
    except ValueError:
        return []
    while words and (words[0] in ("sudo", "env") or "=" in words[0].split("/")[0]):
        words = words[1:]  # the program comes after sudo, env and VAR=value
    if words and not shutil.which(words[0]) and not Path(words[0]).expanduser().exists():
        return [Problem(f"the tunnel command needs {words[0]}, which isn't installed",
                        f"install {words[0]}, or change the command with smithtop add NAME",
                        blocking=False)]
    return []


def checks(cfg: Config) -> list[Problem]:
    """Every check that applies to this configuration. The cloud's own login only
    feeds the cloud metrics panels, so its problems warn and never block."""
    out = kubeconfig(cfg) + ca_bundle(cfg) + tunnel(cfg)
    cloud = cfg.cloud or _cloud_of(cfg)
    extra = gcp(cfg) if cloud == "gcp" else aws(cfg) if cloud == "aws" else []
    for p in extra:
        p.blocking = False
        p.what += " (only the cloud metrics panels need it)"
    return out + extra


def _cloud_of(cfg: Config) -> str:
    from .cloud import known_cloud
    from .cloud import kubeconfig as kc
    from .errors import PanelError

    try:
        return known_cloud(kc.load(cfg.kubeconfig, cfg.context))
    except PanelError:
        return ""


def _first_line(e: BaseException) -> str:
    text = str(e).strip().splitlines()
    return (text[0] if text else type(e).__name__)[:160]


def _jwt_expiry(token: str) -> float | None:
    """A service-account token's exp claim, read without verifying; None if not a JWT."""
    parts = token.split(".")
    if len(parts) != 3:
        return None
    try:
        body = json.loads(base64.urlsafe_b64decode(parts[1] + "=" * (-len(parts[1]) % 4)))
        return float(body["exp"])
    except (ValueError, KeyError, TypeError):
        return None


@dataclass
class Need:
    """Something in this shell that add relies on; cloud is None when every cloud needs it."""
    what: str
    ok: bool
    fix: str
    cloud: str | None = None
    required: bool = True


def _adc_file(env) -> Path | None:
    """Where Application Default Credentials would come from, if a file holds them."""
    if env.get("GOOGLE_APPLICATION_CREDENTIALS"):
        return Path(env["GOOGLE_APPLICATION_CREDENTIALS"]).expanduser()
    base = (Path(env["CLOUDSDK_CONFIG"]).expanduser() if env.get("CLOUDSDK_CONFIG")
            else Path(env["APPDATA"]) / "gcloud" if env.get("APPDATA")
            else Path("~/.config/gcloud").expanduser())
    return base / "application_default_credentials.json"


def _aws_config(env) -> bool:
    """Whether AWS credentials could come from somewhere: keys in the environment, or
    a config or credentials file (checked without the network)."""
    if env.get("AWS_ACCESS_KEY_ID") or env.get("AWS_WEB_IDENTITY_TOKEN_FILE") \
            or env.get("AWS_CONTAINER_CREDENTIALS_FULL_URI"):
        return True
    files = [env.get("AWS_CONFIG_FILE") or "~/.aws/config",
             env.get("AWS_SHARED_CREDENTIALS_FILE") or "~/.aws/credentials"]
    return any(Path(f).expanduser().is_file() for f in files)


def environment(api_key_env: str = "LANGSMITH_API_KEY",
                env: dict[str, str] | None = None) -> list[Need]:
    """What add needs from this shell, checked from files and variables only (no network).

    add reads these as it goes, so a missing one found at the end means starting
    over: listing them first lets you fix them before answering anything.
    """
    import os

    from .cloud import kubeconfig

    env = os.environ if env is None else env
    adc = _adc_file(env)
    pointed = bool(env.get("GOOGLE_APPLICATION_CREDENTIALS"))
    named = "the file GOOGLE_APPLICATION_CREDENTIALS names" if pointed \
        else "from gcloud auth application-default login"
    gcp_fix = (f"GOOGLE_APPLICATION_CREDENTIALS points at {adc}, which doesn't exist: "
               "fix it or unset it" if pointed else _gcloud_login())
    kube = [p for p in kubeconfig.paths(env=env) if p.is_file()]
    return [
        Need("a kubeconfig for the cluster ($KUBECONFIG or ~/.kube/config)", bool(kube),
             "source your install's set-kubeconfig.sh, or give its path when add asks"),
        Need(f"{api_key_env} set (the LangSmith panels read it)",
             bool(env.get(api_key_env)), f"export {api_key_env}=<a workspace API key>",
             required=False),
        Need(f"Google credentials ({named}), for GKE's metrics", bool(adc and adc.is_file()),
             gcp_fix, cloud="gcp", required=False),
        Need("AWS credentials (an AWS CLI profile, SSO or environment), for EKS's metrics",
             _aws_config(env), "set up a profile: aws configure sso", cloud="aws",
             required=False),
    ]
