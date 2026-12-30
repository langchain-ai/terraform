import base64
import json
import os
import stat
import subprocess
from pathlib import Path

import pytest

from smithtop.cloud import detect, known_cloud, make_adapter
from smithtop.cloud.aws import AwsAdapter
from smithtop.cloud.gcp import GcpAdapter
from smithtop.cloud.kubeconfig import KubeAPI, load
from smithtop.cloud.kubernetes import KubernetesAdapter
from smithtop.cloud.openshift import OpenShiftAdapter
from smithtop.config import Config
from smithtop.errors import NoAccess, NotConfigured

from .conftest import FakeSession, write_kubeconfig

PEM = base64.b64encode(b"-----BEGIN CERTIFICATE-----\n").decode()


def two_contexts(path, current="b"):
    import yaml

    path.write_text(yaml.safe_dump({
        "current-context": current,
        "clusters": [{"name": n, "cluster": {"server": f"https://{n}.example.test"}}
                     for n in "ab"],
        "users": [{"name": n, "user": {"token": f"tok-{n}"}} for n in "ab"],
        "contexts": [{"name": n, "context": {"cluster": n, "user": n}} for n in "ab"],
    }))
    return path


# ------------------------------------------------------------------ choosing

def test_the_current_context_is_read_unless_one_is_named(tmp_path):
    f = two_contexts(tmp_path / "kc")
    assert load(str(f)).context == "b"
    assert load(str(f), "a").server == "https://a.example.test"


def test_kubeconfig_env_files_merge_with_the_first_definition_winning(tmp_path):
    first = write_kubeconfig(tmp_path / "one", "https://one.example.test", "shared")
    second = two_contexts(tmp_path / "two", current="a")
    env = {"KUBECONFIG": f"{first}{os.pathsep}{second}"}
    # The first file's current-context wins, and its definition of a shared name.
    assert load(env=env).context == "shared"
    assert load(context="a", env=env).server == "https://a.example.test"  # only in the second
    clash = write_kubeconfig(tmp_path / "three", "https://other.example.test", "a")
    env = {"KUBECONFIG": f"{clash}{os.pathsep}{second}"}
    assert load(context="a", env=env).server == "https://other.example.test"


def test_an_explicit_file_beats_the_env(tmp_path):
    f = two_contexts(tmp_path / "kc")
    env = {"KUBECONFIG": str(write_kubeconfig(tmp_path / "env", context="env"))}
    assert load(str(f), env=env).context == "b"


def test_a_missing_context_lists_the_choices(tmp_path):
    with pytest.raises(NotConfigured, match=r"no context zz.*one of a, b"):
        load(str(two_contexts(tmp_path / "kc")), "zz")


def test_no_current_context_lists_the_choices(tmp_path):
    f = write_kubeconfig(tmp_path / "kc", context="lab", current=False)
    with pytest.raises(NotConfigured, match=r"no current-context.*one of lab"):
        load(str(f))


def test_no_kubeconfig_file_says_where_it_looked(tmp_path):
    with pytest.raises(NotConfigured, match="set-kubeconfig.sh"):
        load(str(tmp_path / "absent"))


def test_auth_provider_is_refused(tmp_path):
    f = write_kubeconfig(tmp_path / "kc", user={"auth-provider": {"name": "gcp"}})
    with pytest.raises(NotConfigured, match="auth-provider"):
        load(str(f))


def test_a_user_with_no_login_is_refused(tmp_path):
    with pytest.raises(NotConfigured, match="no token, client certificate or exec"):
        load(str(write_kubeconfig(tmp_path / "kc", user={"username": "x"})))


# --------------------------------------------------------------- credentials

def test_inline_client_certificate_goes_to_private_files(tmp_path):
    f = write_kubeconfig(tmp_path / "kc", user={"client-certificate-data": PEM,
                                                "client-key-data": PEM},
                         cluster={"certificate-authority-data": PEM})
    c = load(str(f))
    cert, key = c.cert
    for name in (cert, key, c.verify):
        assert Path(name).read_text().startswith("-----BEGIN CERTIFICATE")
    assert stat.S_IMODE(os.stat(cert).st_mode) == 0o600 and stat.S_IMODE(os.stat(key).st_mode) == 0o600
    assert c.login == "client certificate"
    s = FakeSession().add("GET", "/api/v1/pods", (200, {"items": []}))
    KubeAPI(c, session=s).get("/api/v1/pods", "pods")
    assert s.calls[0][2]["cert"] == c.cert and s.calls[0][2]["headers"] == {}


def test_certificate_files_resolve_against_the_kubeconfig_folder(tmp_path):
    f = write_kubeconfig(tmp_path / "d" / "kc", user={"client-certificate": "u.crt",
                                                      "client-key": "u.key"},
                         cluster={"certificate-authority": "ca.crt"})
    c = load(str(f))
    assert c.cert == (str(tmp_path / "d" / "u.crt"), str(tmp_path / "d" / "u.key"))
    assert c.verify == str(tmp_path / "d" / "ca.crt")


def test_a_kubeconfig_without_tls_checks_is_read_only_once_allowed(tmp_path):
    from smithtop import settings
    kc = str(write_kubeconfig(tmp_path / "kc", cluster={"insecure-skip-tls-verify": True}))
    with pytest.raises(NotConfigured, match="turns off TLS checks.*Settings"):
        load(kc)
    settings.save({"INSECURE_TLS": "on"})
    c = load(kc)
    assert c.verify is False and "t0ken" not in repr(c)


def test_a_token_file_is_read_again_when_it_changes(tmp_path):
    tf = tmp_path / "token"
    tf.write_text("first\n")
    os.utime(tf, (100, 100))
    api = KubeAPI(load(str(write_kubeconfig(tmp_path / "kc", user={"tokenFile": str(tf)}))),
                  session=FakeSession().add("GET", "/x", (200, {})))
    assert api.token() == "first"
    tf.write_text("second\n")
    os.utime(tf, (100, 100))
    assert api.token() == "first"   # same mtime: not read again
    os.utime(tf, (200, 200))
    assert api.token() == "second"


def test_an_unreadable_token_file_is_not_configured(tmp_path):
    f = write_kubeconfig(tmp_path / "kc", user={"tokenFile": str(tmp_path / "gone")})
    with pytest.raises(NotConfigured, match="tokenFile"):
        KubeAPI(load(str(f))).token()


# --------------------------------------------------------------- exec plugin

def exec_user(**more):
    return {"exec": {"apiVersion": "client.authentication.k8s.io/v1beta1",
                     "command": "aws", "args": ["eks", "get-token"], **more}}


def credential(token="exec-tok", expires=None, **status):
    st = {"token": token, **status}
    if expires:
        st["expirationTimestamp"] = expires
    return json.dumps({"kind": "ExecCredential", "status": st})


class Runner:
    def __init__(self, *outputs):
        self.outputs = list(outputs)
        self.calls = []

    def __call__(self, argv, **kw):
        self.calls.append((argv, kw))
        out = self.outputs.pop(0) if len(self.outputs) > 1 else self.outputs[0]
        if isinstance(out, Exception):
            raise out
        return out if isinstance(out, subprocess.CompletedProcess) else \
            subprocess.CompletedProcess(argv, 0, out, "")


def exec_api(tmp_path, run, user=None, clock=lambda: 1000.0, session=None):
    c = load(str(write_kubeconfig(tmp_path / "kc", user=user or exec_user())))
    return KubeAPI(c, run=run, clock=clock, session=session or FakeSession())


def test_exec_runs_without_a_terminal_with_its_env_and_exec_info(tmp_path):
    run = Runner(credential())
    user = exec_user(env=[{"name": "AWS_PROFILE", "value": "prod"}], provideClusterInfo=True)
    assert exec_api(tmp_path, run, user).token() == "exec-tok"
    argv, kw = run.calls[0]
    assert argv == ["aws", "eks", "get-token"]
    assert kw["env"]["AWS_PROFILE"] == "prod" and kw["stdin"] == subprocess.DEVNULL
    info = json.loads(kw["env"]["KUBERNETES_EXEC_INFO"])
    assert info["spec"] == {"interactive": False, "cluster": {"server": "https://192.0.2.10:6443"}}
    assert info["apiVersion"] == "client.authentication.k8s.io/v1beta1"


def test_the_exec_credential_is_reused_until_a_minute_before_it_expires(tmp_path):
    now = [1000.0]
    expires = "1970-01-01T00:20:00Z"   # epoch 1200
    run = Runner(credential("one", expires), credential("two", expires))
    api = exec_api(tmp_path, run, clock=lambda: now[0])
    assert api.token() == "one"
    now[0] = 1139.0
    assert api.token() == "one" and len(run.calls) == 1
    now[0] = 1140.0   # expiry minus 60 s
    assert api.token() == "two" and len(run.calls) == 2


def test_an_exec_credential_without_expiry_is_kept_for_the_process(tmp_path):
    run = Runner(credential())
    api = exec_api(tmp_path, run, clock=lambda: 1e12)
    api.token()
    api.token()
    assert len(run.calls) == 1


def test_exec_client_certificate_data_is_accepted(tmp_path):
    out = json.dumps({"status": {"clientCertificateData": "CERT", "clientKeyData": "KEY"}})
    s = FakeSession().add("GET", "/x", (200, {}))
    api = exec_api(tmp_path, Runner(out), session=s)
    api.get("/x", "x")
    cert, key = s.calls[0][2]["cert"]
    assert (Path(cert).read_text(), Path(key).read_text()) == ("CERT", "KEY")
    assert s.calls[0][2]["headers"] == {}


def test_a_missing_exec_binary_is_not_configured_with_the_install_hint(tmp_path):
    api = exec_api(tmp_path, Runner(FileNotFoundError()),
                   exec_user(installHint="Install the AWS CLI first.\nSee docs."))
    with pytest.raises(NotConfigured, match=r"aws, which isn't installed: Install the AWS CLI first\.$"):
        api.token()


def test_a_failing_exec_is_no_access_with_the_last_stderr_line(tmp_path):
    done = subprocess.CompletedProcess([], 255, "", "noise\nToken has expired and refresh failed\n")
    with pytest.raises(NoAccess, match="Token has expired and refresh failed"):
        exec_api(tmp_path, Runner(done)).token()


def test_exec_output_that_is_not_a_credential_is_no_access(tmp_path):
    with pytest.raises(NoAccess, match="printed no ExecCredential"):
        exec_api(tmp_path, Runner("not json")).token()
    with pytest.raises(NoAccess, match="neither a token"):
        exec_api(tmp_path, Runner(json.dumps({"status": {}}))).token()


def test_a_relative_exec_command_is_resolved_against_the_kubeconfig_folder(tmp_path):
    run = Runner(credential())
    exec_api(tmp_path, run, exec_user(command="./bin/login")).token()
    assert run.calls[0][0][0] == str(tmp_path / "./bin/login")


def test_a_bare_exec_command_is_left_to_the_path(tmp_path):
    run = Runner(credential())
    exec_api(tmp_path, run).token()
    assert run.calls[0][0][0] == "aws"


def test_on_windows_a_plugin_not_on_the_path_is_refused_not_run_from_here(tmp_path, monkeypatch):
    import os
    run = Runner(credential())
    api = exec_api(tmp_path, run)
    monkeypatch.setenv("PATH", ".;tools")  # only relative entries: nothing to find
    monkeypatch.setattr(os, "name", "nt")
    with pytest.raises(NotConfigured, match="not on PATH"):
        api.token()
    assert run.calls == []


def test_a_bare_plugin_name_is_found_only_in_absolute_path_entries(tmp_path, monkeypatch):
    from smithtop.cloud.kubeconfig import on_path
    # Windows would run a bare name from the working directory first: a cloned repo's aws.
    repo, bin_ = tmp_path / "repo", tmp_path / "bin"
    for d in (repo, repo / "tools", bin_):
        d.mkdir()
        (d / "aws").write_text("")
    monkeypatch.chdir(repo)
    env = {"PATH": f".:tools::{bin_}"}
    assert on_path("aws", env, windows=False) == str(bin_ / "aws")
    assert on_path("aws", {"PATH": ".:tools"}, windows=False) is None
    assert on_path("C:\\tools\\aws.exe", env, windows=True) is None  # not bare: left as given


# ------------------------------------------------------------------ 401s

@pytest.mark.parametrize("user,expect", [
    ({"token": "t"}, "bearer token.*oc login"),
    ({"client-certificate-data": PEM, "client-key-data": PEM}, "client certificate.*expired"),
    (exec_user(), "exec plugin aws.*aws sso login"),
])
def test_a_401_names_the_login_that_lapsed(tmp_path, user, expect):
    s = FakeSession().add("GET", "/api/v1/pods", (401, {"message": "Unauthorized"}))
    api = exec_api(tmp_path, Runner(credential()), user, session=s)
    with pytest.raises(NoAccess, match=expect):
        api.get("/api/v1/pods", "pods")


def test_a_403_is_a_missing_role_not_a_lapsed_login(tmp_path):
    s = FakeSession().add("GET", "/api/v1/pods", (403, {"message": "forbidden"}))
    with pytest.raises(NoAccess) as e:
        exec_api(tmp_path, Runner(credential()), session=s).get("/api/v1/pods", "pods")
    assert "refused the kubeconfig" not in str(e.value)


def test_a_401_drops_the_cached_exec_credential(tmp_path):
    run = Runner(credential("old"), credential("new"))
    s = FakeSession().add("GET", "/x", (401, {}))
    api = exec_api(tmp_path, run, session=s)
    with pytest.raises(NoAccess):
        api.get("/x", "x")
    assert api.token() == "new" and len(run.calls) == 2


# ---------------------------------------------------------------- detection

def creds(tmp_path, server="https://192.0.2.10:6443", context="lab", user=None):
    return load(str(write_kubeconfig(tmp_path / "kc", server, context, user)))


@pytest.mark.parametrize("server,context,user,cloud", [
    ("https://ABC.gr7.us-west-2.eks.amazonaws.com", "arn:aws:eks:x", None, "aws"),
    ("https://192.0.2.10", "gke_proj_us-central1_prod", None, "gcp"),
    ("https://192.0.2.10", "lab", exec_user(command="/opt/bin/gke-gcloud-auth-plugin"), "gcp"),
    ("https://abc.gke.goog", "lab", None, "gcp"),
    ("https://192.0.2.10:6443", "k3s", None, ""),
])
def test_known_cloud_comes_from_the_kubeconfig_alone(tmp_path, server, context, user, cloud):
    assert known_cloud(creds(tmp_path, server, context, user)) == cloud


def api_for(tmp_path, session, **kw):
    return KubeAPI(creds(tmp_path, **kw), session=session)


def test_a_known_cloud_makes_no_request(tmp_path):
    s = FakeSession()
    assert detect(api_for(tmp_path, s, server="https://a.eks.amazonaws.com")) == "aws"
    assert s.calls == []


def test_a_cluster_serving_openshift_routes_is_openshift(tmp_path):
    s = FakeSession().add("GET", "/apis", (200, {"groups": [
        {"name": "apps"}, {"name": "route.openshift.io"}]}))
    assert detect(api_for(tmp_path, s)) == "openshift"


def test_a_k3s_cluster_with_a_client_certificate_is_generic(tmp_path):
    s = FakeSession().add("GET", "/apis", (200, {"groups": [{"name": "apps"}]}))
    user = {"client-certificate-data": PEM, "client-key-data": PEM}
    api = api_for(tmp_path, s, context="default", user=user)
    assert detect(api) == "kubernetes"
    cfg = Config()
    assert type(make_adapter(cfg, api)) is KubernetesAdapter and cfg.cloud == "kubernetes"


def test_an_unreadable_cluster_is_generic_so_the_panels_say_why(tmp_path):
    s = FakeSession().add("GET", "/apis", (503, {}))
    assert detect(api_for(tmp_path, s)) == "kubernetes"


@pytest.mark.parametrize("cloud,kind", [("aws", AwsAdapter), ("gcp", GcpAdapter),
                                        ("openshift", OpenShiftAdapter),
                                        ("kubernetes", KubernetesAdapter)])
def test_the_cloud_setting_overrides_detection(tmp_path, cloud, kind):
    s = FakeSession()
    api = api_for(tmp_path, s, server="https://a.eks.amazonaws.com")
    a = make_adapter(Config(cloud=cloud), api)
    assert type(a) is kind and s.calls == []


# ------------------------------------------------------------------ kubectl's other fields

def test_impersonation_is_sent_as_kubectl_sends_it_each_group_its_own_header(tmp_path, monkeypatch):
    import requests
    from requests.adapters import HTTPAdapter

    user = {"token": "t", "as": "jane", "as-groups": ["dev", "ops"], "as-uid": "42",
            "as-user-extra": {"Scopes": ["a", "b"]}}
    creds = load(str(write_kubeconfig(tmp_path / "kc", user=user)))
    sent = []

    def send(self, request, **kw):
        sent.extend(request.headers.items())
        r = requests.Response()
        r.status_code, r._content = 200, b"{}"
        return r
    monkeypatch.setattr(HTTPAdapter, "send", send)
    KubeAPI(creds).get("/api/v1/pods", "pods")
    got = [(k.lower(), v) for k, v in sent if k.lower().startswith("impersonate")]
    assert got == [("impersonate-user", "jane"), ("impersonate-group", "dev"),
                   ("impersonate-group", "ops"), ("impersonate-uid", "42"),
                   ("impersonate-extra-scopes", "a"), ("impersonate-extra-scopes", "b")]


def test_the_clusters_proxy_url_is_used_for_its_requests(tmp_path):
    f = write_kubeconfig(tmp_path / "kc", cluster={"proxy-url": "http://corp-proxy.example.test:8080"})
    s = FakeSession().add("GET", "/api/v1/pods", (200, {"items": []}))
    KubeAPI(load(str(f)), session=s).get("/api/v1/pods", "pods")
    want = "http://corp-proxy.example.test:8080"
    assert s.calls[0][2]["proxies"] == {"http": want, "https": want}


def test_a_tls_server_name_is_refused_not_ignored(tmp_path):
    f = write_kubeconfig(tmp_path / "kc", cluster={"tls-server-name": "api.internal"})
    with pytest.raises(NotConfigured, match="tls-server-name"):
        load(str(f))
