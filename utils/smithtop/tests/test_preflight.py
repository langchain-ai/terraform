import base64
import json
import time

from smithtop import preflight, reach
from smithtop.config import Config, LangSmithConfig


def jwt(exp):
    body = base64.urlsafe_b64encode(json.dumps({"exp": exp}).encode()).decode().rstrip("=")
    return f"e30.{body}.sig"


def test_token_expiry_is_read_from_the_jwt():
    assert preflight._jwt_expiry(jwt(1234)) == 1234
    assert preflight._jwt_expiry("not-a-jwt") is None


def test_an_expired_openshift_token_blocks_with_a_fix(tmp_path):
    kc = tmp_path / "kc"
    kc.write_text(f"""
clusters: [{{name: c, cluster: {{server: "https://api.okd.test:6443"}}}}]
users: [{{name: u, user: {{token: "{jwt(time.time() - 60)}"}}}}]
contexts: [{{name: x, context: {{cluster: c, user: u}}}}]
""")
    [p] = preflight.openshift(Config(cloud="openshift", cluster_endpoint="api.okd.test:6443",
                                     kubeconfig=str(kc)))
    assert p.blocking and "expired" in p.what and "openshift-reader.sh" in p.fix


def test_a_missing_kubeconfig_context_blocks(tmp_path):
    kc = tmp_path / "kc"
    kc.write_text("clusters: []\nusers: []\ncontexts: []\n")
    [p] = preflight.openshift(Config(cloud="openshift", cluster_endpoint="api.x:6443",
                                     kubeconfig=str(kc)))
    assert p.blocking


def test_a_tunnel_program_that_isnt_installed_is_a_warning():
    cfg = Config(tunnel="FOO=1 sudo no-such-tunnel-tool -r host")
    [p] = preflight.tunnel(cfg)
    assert not p.blocking and "no-such-tunnel-tool" in p.what
    assert preflight.tunnel(Config(tunnel="ls -l")) == []


def test_a_missing_ca_bundle_is_a_warning(tmp_path):
    [p] = preflight.ca_bundle(Config(langsmith=LangSmithConfig(ca_bundle=str(tmp_path / "x"))))
    assert not p.blocking


def test_endpoints_get_the_cloud_default_port():
    assert reach.endpoint("openshift", "api.okd.test") == ("api.okd.test", 6443)
    assert reach.endpoint("openshift", "https://api.okd.test:7443/") == ("api.okd.test", 7443)
    assert reach.endpoint("gcp", "203.0.113.23") == ("203.0.113.23", 443)
    assert reach.endpoint("gcp", "[fd00::1]:8443") == ("fd00::1", 8443)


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
    needs = {n.cloud: n for n in preflight.environment(
        "MY_KEY", env={"GOOGLE_APPLICATION_CREDENTIALS": str(adc),
                       "KUBECONFIG": str(tmp_path / "none")})}
    assert not needs[None].ok and "MY_KEY" in needs[None].what and not needs[None].required
    assert needs["gcp"].ok and "GOOGLE_APPLICATION_CREDENTIALS" in needs["gcp"].what
    gone = preflight.environment(env={"GOOGLE_APPLICATION_CREDENTIALS": "/no/key.json"})[1]
    assert not gone.ok and "/no/key.json, which doesn't exist" in gone.fix
    assert not needs["openshift"].ok
    needs = preflight.environment("MY_KEY", env={"MY_KEY": "x", "CLOUDSDK_CONFIG": str(tmp_path)})
    assert needs[0].ok and not needs[1].ok and "application-default login" in needs[1].fix
