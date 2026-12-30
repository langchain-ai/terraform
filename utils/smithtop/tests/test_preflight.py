import base64
import json
import time

from smithtop import preflight, reach
from smithtop.config import Config, LangSmithConfig

from .conftest import write_kubeconfig


def jwt(exp):
    body = base64.urlsafe_b64encode(json.dumps({"exp": exp}).encode()).decode().rstrip("=")
    return f"e30.{body}.sig"


def test_token_expiry_is_read_from_the_jwt():
    assert preflight._jwt_expiry(jwt(1234)) == 1234
    assert preflight._jwt_expiry("not-a-jwt") is None


def test_an_expired_token_blocks_with_a_fix(tmp_path):
    kc = write_kubeconfig(tmp_path / "kc", context="x", user={"token": jwt(time.time() - 60)})
    [p] = preflight.kubeconfig(Config(kubeconfig=str(kc), context="x"))
    assert p.blocking and "expired" in p.what and "openshift-reader.sh" in p.fix


def test_a_token_about_to_expire_warns(tmp_path):
    kc = write_kubeconfig(tmp_path / "kc", context="x", user={"token": jwt(time.time() + 3600)})
    [p] = preflight.kubeconfig(Config(kubeconfig=str(kc), context="x"))
    assert not p.blocking and "expires" in p.what


def test_a_missing_kubeconfig_or_context_blocks_with_how_to_point_at_one(tmp_path):
    [p] = preflight.kubeconfig(Config(kubeconfig=str(tmp_path / "none")))
    assert p.blocking and "no kubeconfig" in p.what and "--kubeconfig" in p.fix
    kc = write_kubeconfig(tmp_path / "kc", context="x")
    [p] = preflight.kubeconfig(Config(kubeconfig=str(kc), context="nope"))
    assert p.blocking and "no context nope" in p.what


def test_an_exec_plugin_that_isnt_installed_blocks(tmp_path):
    kc = write_kubeconfig(tmp_path / "kc", context="x", user={"exec": {
        "command": "no-such-login-tool", "apiVersion": "client.authentication.k8s.io/v1",
        "installHint": "install no-such-login-tool\nthen retry"}})
    [p] = preflight.kubeconfig(Config(kubeconfig=str(kc), context="x"))
    assert p.blocking and "no-such-login-tool" in p.what and p.fix == "install no-such-login-tool"


def test_the_clouds_own_login_only_warns(tmp_path, monkeypatch):
    kc = write_kubeconfig(tmp_path / "kc", context="x")
    monkeypatch.setattr(preflight, "gcp", lambda cfg: [preflight.Problem("no Google credentials",
                                                                         "log in")])
    [p] = preflight.checks(Config(kubeconfig=str(kc), context="x", cloud="gcp"))
    assert not p.blocking and "only the cloud metrics panels need it" in p.what
    assert preflight.checks(Config(kubeconfig=str(kc), context="x", cloud="kubernetes")) == []


def test_a_tunnel_program_that_isnt_installed_is_a_warning():
    cfg = Config(tunnel="FOO=1 sudo no-such-tunnel-tool -r host")
    [p] = preflight.tunnel(cfg)
    assert not p.blocking and "no-such-tunnel-tool" in p.what
    assert preflight.tunnel(Config(tunnel="ls -l")) == []


def test_a_missing_ca_bundle_is_a_warning(tmp_path):
    [p] = preflight.ca_bundle(Config(langsmith=LangSmithConfig(ca_bundle=str(tmp_path / "x"))))
    assert not p.blocking


def test_running_tunnels_are_named_from_ps():
    ps = "\n".join(["/usr/bin/ssh -N -L 6443:api:6443 bastion",
                    "/opt/homebrew/bin/sshuttle --dns -r me@host 10.0.0.0/16",
                    "python gcloud.py compute start-iap-tunnel vm 22",
                    "/usr/bin/ssh-agent -l", "/usr/sbin/tailscaled"])
    assert reach.running_tunnels(lambda: ps) == [
        "ssh port forward", "sshuttle", "gcloud IAP tunnel", "tailscaled"]


def test_an_unreachable_endpoint_is_reported_without_a_connection():
    assert reach.problem("does-not-exist.invalid", 443) == "does-not-exist.invalid doesn't resolve"
    assert reach.problem("x", 1, env={"HTTPS_PROXY": "http://p"}) is None


def test_environment_is_read_from_files_and_variables(tmp_path):
    adc = tmp_path / "adc.json"
    adc.write_text("{}")
    kube, key, gcp, aws = preflight.environment(
        "MY_KEY", env={"GOOGLE_APPLICATION_CREDENTIALS": str(adc),
                       "KUBECONFIG": str(tmp_path / "none")})
    assert not kube.ok and kube.required and "kubeconfig" in kube.what     # the one thing needed
    assert not key.ok and "MY_KEY" in key.what and not key.required
    assert gcp.ok and "GOOGLE_APPLICATION_CREDENTIALS" in gcp.what and not gcp.required
    assert not aws.required
    gone = preflight.environment(env={"GOOGLE_APPLICATION_CREDENTIALS": "/no/key.json"})[2]
    assert not gone.ok and "/no/key.json, which doesn't exist" in gone.fix
    kc = write_kubeconfig(tmp_path / "kc")
    needs = preflight.environment("MY_KEY", env={"MY_KEY": "x", "CLOUDSDK_CONFIG": str(tmp_path),
                                                 "KUBECONFIG": str(kc)})
    assert needs[0].ok and needs[1].ok and not needs[2].ok
    assert "application-default login" in needs[2].fix
