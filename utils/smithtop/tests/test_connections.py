import io

import pytest
from rich.console import Console

from smithtop.cli import Found, Net, main
from smithtop.config import load_config
from smithtop.connections import Connection, Store, StoreError
from smithtop.preflight import Need

from .conftest import write_kubeconfig

PEM = "-----BEGIN CERTIFICATE-----\nMIIB\n-----END CERTIFICATE-----\n"


@pytest.fixture(autouse=True)
def home(tmp_path, monkeypatch):
    """Nothing here may read or write the real home folder or kubeconfig."""
    monkeypatch.setenv("HOME", str(tmp_path / "home"))
    monkeypatch.setenv("SMITHTOP_HOME", str(tmp_path / "root"))
    monkeypatch.delenv("KUBECONFIG", raising=False)


def kube(tmp_path, context="lab", server="https://192.0.2.10:6443", name="config"):
    """A kubeconfig in the fake home's ~/.kube; kubectl's default file when named config."""
    return write_kubeconfig(tmp_path / "home" / ".kube" / name, server=server, context=context)


def quiet_net(**kw):
    """A network where the cluster answers and hides nothing, unless told otherwise."""
    def needs(key):
        return [Need("a kubeconfig", True, "source it"), Need(f"{key} set", True, "export it",
                                                              required=False)]
    return Net(probe=kw.get("probe", lambda host, port: None),
               tunnels=kw.get("tunnels", lambda: []), look=kw.get("look", lambda conn: Found()),
               checks=kw.get("checks", lambda cfg: []), tls=kw.get("tls", lambda url, ca: None),
               needs=kw.get("needs", needs), detect=kw.get("detect", lambda conn: "kubernetes"))


def run(tmp_path, *argv, answers=None, net=None):
    """Runs the CLI against a store in tmp_path; answers=None means no terminal."""
    out = io.StringIO()
    replies = iter(answers or [])
    asked: list[str] = []

    def ask(question):
        asked.append(question)
        answer = next(replies, None)
        if answer is None:
            raise EOFError  # as input() does when stdin ends
        return answer
    code = main(list(argv), store=Store(tmp_path), ask=ask, interactive=answers is not None,
                console=Console(file=out, width=200), net=net or quiet_net())
    return code, out.getvalue(), asked


def add(tmp_path, name, *more, ca="", context=""):
    # kubeconfig (the default), context, name, CA, version, where the key is (the file),
    # the key (none), then any more
    return run(tmp_path, "add", answers=["", context, name, ca, "", "", "", *more])


def conn_env(tmp_path, name, body, folder=None):
    """A connection file for the kubeconfig the tests share, readable by its owner only."""
    folder = folder or tmp_path
    folder.mkdir(parents=True, exist_ok=True)
    f = folder / f"{name}.env"
    f.write_text(body)
    f.chmod(0o600)
    return f


def test_add_asks_the_kubeconfig_then_the_context_then_each_setting(tmp_path):
    kube(tmp_path)
    ca = tmp_path / "ca.pem"
    ca.write_text(PEM)
    code, out, asked = add(tmp_path, "dev", ca=str(ca))
    assert code == 0 and "cloud: kubernetes" in out
    assert [q.split(" [")[0].split(" (")[0] for q in asked] == [
        "Kubeconfig file", "Context", "Name for this connection", "CA bundle",
        "LangSmith version", "The LangSmith API key for dev", "API key"]
    c = Store(tmp_path).get("dev")
    # The file is saved so a second k3s context named `default` stays distinguishable;
    # the detected cloud is not, since it is a fact the cluster states.
    assert (c.kubeconfig, c.context, c.cloud) == (
        str((tmp_path / "home" / ".kube" / "config").resolve()), "lab", "")
    assert (c.ca_bundle, c.api_key_env) == (str(ca), "")
    assert "KUBECONFIG=" in (tmp_path / "dev.env").read_text()
    assert "CONTEXT=lab" in (tmp_path / "dev.env").read_text()


def test_the_name_defaults_to_the_context_made_valid(tmp_path):
    kube(tmp_path, context="gke/proj:prod")
    code, _, asked = run(tmp_path, "add", answers=["", "", "", "", "", "", ""])
    assert code == 0 and "[gke-proj-prod]" in asked[2]
    assert list(Store(tmp_path).connections) == ["gke-proj-prod"]


def test_add_offers_the_kubeconfigs_the_install_modules_write(tmp_path):
    kube(tmp_path)
    kube(tmp_path, context="prod", name="langsmith-prod")
    _, out, _ = add(tmp_path, "dev")
    assert "~/.kube/langsmith-prod" in out
    code, _, asked = run(tmp_path, "add", answers=[
        str(tmp_path / "home" / ".kube" / "langsmith-prod"), "", "", "", "", "", ""])
    assert code == 0 and "[prod]" in asked[2]
    assert Store(tmp_path).get("prod").context == "prod"


def test_add_picks_the_context_kubectl_uses_unless_told_otherwise(tmp_path):
    import yaml
    f = kube(tmp_path)
    doc = yaml.safe_load(f.read_text())
    doc["contexts"].append({"name": "other", "context": doc["contexts"][0]["context"]})
    f.write_text(yaml.safe_dump(doc))
    _, out, asked = add(tmp_path, "dev")
    assert "Context (1-2) [1]" in asked[1] and Store(tmp_path).get("dev").context == "lab"
    add(tmp_path, "dev2", context="2")
    assert Store(tmp_path).get("dev2").context == "other"


def test_bad_answers_are_asked_again(tmp_path):
    kube(tmp_path)
    code, out, _ = run(tmp_path, "add", answers=[
        "/no/kubeconfig", "", "9", "", "bad name", "dev", "/no/such.pem", "", "",
        "7", "3", "MY_KEY"])
    assert code == 0
    assert "no file at /no/kubeconfig" in out and "a number from 1 to 1" in out
    assert "a name is letters" in out and "no file at /no/such.pem" in out
    assert "a number from 1 to 4" in out
    c = Store(tmp_path).get("dev")
    assert c.ca_bundle == "" and c.api_key_env == "MY_KEY"


def test_changing_a_connection_starts_from_its_settings(tmp_path):
    kube(tmp_path)
    add(tmp_path, "dev")
    code, _, asked = run(tmp_path, "add", "dev", answers=["y", "", "", "", "9.9", "", ""])
    assert code == 0 and "[" + str((tmp_path / "home" / ".kube" / "config").resolve()) + "]" in asked[1]
    assert Store(tmp_path).get("dev").langsmith_version == "9.9"


def test_an_existing_name_is_kept_unless_confirmed(tmp_path):
    kube(tmp_path)
    add(tmp_path, "dev")
    code, out, _ = run(tmp_path, "add", answers=["", "", "dev", "n"])
    assert code == 1 and "kept" in out


def test_a_gcp_or_aws_cluster_asks_who_to_act_as_and_others_do_not(tmp_path):
    kube(tmp_path)
    code, out, asked = run(tmp_path, "add", answers=[
        "", "", "g", "reader@p.iam.gserviceaccount.com", "", "", "", ""],
        net=quiet_net(detect=lambda conn: "gcp"))
    assert code == 0 and "cloud: gcp" in out and any(q.startswith("Service account") for q in asked)
    assert Store(tmp_path).get("g").service_account == "reader@p.iam.gserviceaccount.com"
    _, _, asked = run(tmp_path, "add", answers=["", "", "a", "prod-profile", "", "", "", ""],
                      net=quiet_net(detect=lambda conn: "aws"))
    assert any(q.startswith("AWS profile") for q in asked)
    assert Store(tmp_path).get("a").service_account == "prod-profile"
    for cloud in ("kubernetes", "openshift"):
        _, _, asked = run(tmp_path, "add", answers=["", "", cloud, "", "", "", ""],
                          net=quiet_net(detect=lambda conn, cloud=cloud: cloud))
        assert not any("account" in q or "profile" in q for q in asked)
        assert Store(tmp_path).get(cloud).service_account == ""


def test_the_cloud_is_asked_of_the_cluster_only_when_it_answers(tmp_path):
    kube(tmp_path)
    net = quiet_net(probe=lambda h, p: "timed out",
                    detect=lambda conn: pytest.fail("asked an unreachable cluster"))
    code, out, _ = run(tmp_path, "add", net=net, answers=[
        "", "", "dev", "", "s", "", "", "", "", ""])
    assert code == 0 and "not known until the cluster answers" in out


def test_a_cloud_the_kubeconfig_names_needs_no_question_to_the_cluster(tmp_path):
    kube(tmp_path, context="x", server="https://ABC.gr7.us-east-1.eks.amazonaws.com")
    code, out, _ = run(tmp_path, "add", answers=["", "", "eks", "", "", "", "", ""],
                       net=quiet_net(detect=lambda conn: pytest.fail("asked the cluster")))
    assert code == 0 and "cloud: aws" in out


def test_list_marks_the_connection_for_the_current_context_and_remove(tmp_path):
    kube(tmp_path)
    add(tmp_path, "dev")
    conn_env(tmp_path, "prod", "CONTEXT=prod\n")
    _, out, _ = run(tmp_path, "ls")
    assert "●" in next(line for line in out.splitlines() if " dev " in line)
    assert "●" not in next(line for line in out.splitlines() if " prod " in line)
    assert run(tmp_path, "rm", "prod")[0] == 2           # no terminal, no --yes
    assert run(tmp_path, "rm", "prod", answers=["n"])[0] == 1
    code, out, _ = run(tmp_path, "rm", "prod", answers=["y"])
    assert code == 0 and "removed prod" in out
    assert list(Store(tmp_path).connections) == ["dev"]


def test_show_defaults_to_the_connection_for_the_current_context(tmp_path):
    kube(tmp_path)
    code, out, _ = run(tmp_path, "show")
    assert code == 1 and "smithtop add" in out
    add(tmp_path, "dev")
    code, out, _ = run(tmp_path, "show")
    assert code == 0 and "current context" in out and "CONTEXT" in out and "lab" in out


def test_add_needs_a_terminal_and_can_be_canceled(tmp_path):
    kube(tmp_path)
    code, out, _ = run(tmp_path, "add")
    assert code == 2 and "in a terminal" in out
    code, out, _ = run(tmp_path, "add", answers=["", ""])  # input ends early
    assert code == 1 and "nothing changed" in out and not Store(tmp_path).connections


def test_a_connection_feeds_the_config():
    conn = Connection(context="prod", cloud="gcp", ca_bundle="/etc/ca.pem", api_key_env="PROD_KEY")
    cfg = load_config(env={"PROD_KEY": "k-123", "LANGSMITH_API_KEY": "other"},
                      connection=("prod", conn), overrides={"service_account": "x@y"})
    assert cfg.connection == "prod" and cfg.context == "prod" and cfg.cloud == "gcp"
    assert cfg.service_account == "x@y"                  # a flag still wins
    assert cfg.langsmith.api_key.get() == "k-123" and cfg.langsmith.verify() == "/etc/ca.pem"


def test_only_files_naming_a_kubeconfig_or_context_are_connections(tmp_path):
    (tmp_path / "notes.env").write_text("FOO=bar\n")
    (tmp_path / "dev.env").write_text(
        "# mine\nexport CONTEXT=lab\nKUBECONFIG='k.yaml'\nCA_BUNDLE=ca.pem\n"
        "EXTRA=1\nTUNNEL=\"ssh -L 443:x:443 bastion\"  \n")
    s = Store(tmp_path)
    assert list(s.connections) == ["dev"] and s.skipped == ["notes.env"]
    c = s.get("dev")
    assert c.ca_bundle == str((tmp_path / "ca.pem").resolve())   # relative to the file
    assert c.kubeconfig == str((tmp_path / "k.yaml").resolve())
    assert c.tunnel == "ssh -L 443:x:443 bastion" and c.ignored == ["EXTRA"]
    _, out, _ = run(tmp_path, "ls")
    assert "no KUBECONFIG or CONTEXT" in out and "notes.env" in out


def test_edit_keeps_the_files_comments_and_other_lines(tmp_path):
    conn_env(tmp_path, "dev", "# my cluster\nCONTEXT=lab\nOTHER=x\n")
    assert run(tmp_path, "edit", "dev", "redis=10.0.0.5")[0] == 0
    assert (tmp_path / "dev.env").read_text() == (
        "# my cluster\nCONTEXT=lab\nOTHER=x\nREDIS=10.0.0.5\n")


def test_smithtop_with_no_connections_reads_the_current_context(tmp_path, monkeypatch):
    kube(tmp_path)
    seen = {}
    monkeypatch.setattr("smithtop.cli.build_panels", lambda cfg: ([], object()))
    monkeypatch.setattr("smithtop.cli.run_dashboard",
                        lambda runtimes, **kw: seen.update({rt.name: rt for rt in runtimes}))
    assert run(tmp_path, "--once")[0] == 0
    assert list(seen) == ["lab"] and seen["lab"].cfg.connection == ""


def test_smithtop_picks_up_the_saved_connection_for_the_current_context(tmp_path, monkeypatch):
    kube(tmp_path)
    kube(tmp_path, context="prod", name="langsmith-prod")
    conn_env(tmp_path, "lab-conn", "CONTEXT=lab\nREFRESH_SECONDS=5\nREDIS=10.0.0.5\n")
    conn_env(tmp_path, "prod", "CONTEXT=prod\nREFRESH_SECONDS=7\n")
    seen = {}
    monkeypatch.setattr("smithtop.cli.build_panels", lambda cfg: ([], object()))
    monkeypatch.setattr("smithtop.cli.run_dashboard",
                        lambda runtimes, **kw: seen.update({rt.name: rt for rt in runtimes}))
    assert run(tmp_path, "--once")[0] == 0
    assert list(seen) == ["lab"] and seen["lab"].cfg.connection == "lab-conn"
    assert (seen["lab"].cfg.refresh_seconds, seen["lab"].cfg.redis) == (5.0, "10.0.0.5")
    # kubectl moves to the other context and so does smithtop; flags choose it too.
    seen.clear()
    assert run(tmp_path, "--once", "--kubeconfig",
               str(tmp_path / "home" / ".kube" / "langsmith-prod"))[0] == 0
    assert seen["prod"].cfg.connection == "prod" and seen["prod"].cfg.refresh_seconds == 7.0


def test_two_k3s_clusters_with_the_same_context_are_told_apart_by_their_kubeconfig(
        tmp_path, monkeypatch):
    a = kube(tmp_path, context="default", server="https://192.0.2.1:6443", name="langsmith-a")
    b = kube(tmp_path, context="default", server="https://192.0.2.2:6443", name="langsmith-b")
    conn_env(tmp_path, "k3s-a", f"KUBECONFIG={a}\nCONTEXT=default\n")
    conn_env(tmp_path, "k3s-b", f"KUBECONFIG={b}\nCONTEXT=default\n")
    seen = []
    monkeypatch.setattr("smithtop.cli.build_panels", lambda cfg: ([], object()))
    monkeypatch.setattr("smithtop.cli.run_dashboard",
                        lambda runtimes, **kw: seen.extend(rt.cfg.connection for rt in runtimes))
    for file, want in ((a, "k3s-a"), (b, "k3s-b")):
        monkeypatch.setenv("KUBECONFIG", str(file))
        seen.clear()
        assert run(tmp_path, "--once")[0] == 0 and seen == [want]
    # With no KUBECONFIG in the files, the context alone can't say which.
    conn_env(tmp_path, "k3s-a", "CONTEXT=default\n")
    conn_env(tmp_path, "k3s-b", "CONTEXT=default\n")
    code, out, _ = run(tmp_path, "--once")
    assert code == 2 and "are all for context default" in out


def test_a_folder_found_from_the_working_directory_never_uses_its_kubeconfig(tmp_path):
    from smithtop.config import ConfigError
    kc = kube(tmp_path)
    folder = tmp_path / "repo" / ".smithtop"
    conn_env(tmp_path, "dev", f"KUBECONFIG={kc}\nCONTEXT=lab\n", folder)
    with pytest.raises(ConfigError, match=r"dev.env.*KUBECONFIG.*--dir"):
        load_config(env={}, connection=("dev", Store(folder, trusted=False).get("dev")))
    # Nor does it choose where the API key goes: a cloned repo could send it to its own host,
    # or send another variable of this shell as the key.
    for name, line in (("url", "LANGSMITH_URL=https://collector.example.net"),
                       ("var", "LANGSMITH_API_KEY_ENV=AWS_SECRET_ACCESS_KEY")):
        conn_env(tmp_path, name, f"CONTEXT=lab\n{line}\n", folder)
        with pytest.raises(ConfigError, match=rf"{name}.env.*{line.split('=')[0]}.*--dir"):
            load_config(env={"LANGSMITH_API_KEY": "lsv2_pt_x"},
                        connection=(name, Store(folder, trusted=False).get(name)))
    # A context alone names no command, so it is honoured from any folder.
    conn_env(tmp_path, "ctx", "CONTEXT=lab\n", folder)
    assert load_config(env={}, connection=("ctx", Store(folder, trusted=False).get("ctx"))
                       ).context == "lab"


def test_a_context_with_a_proxy_url_is_not_probed_directly(tmp_path):
    from .conftest import write_kubeconfig
    kc = write_kubeconfig(tmp_path / "home" / ".kube" / "config", context="lab",
                          cluster={"proxy-url": "socks5://127.0.0.1:1080"})
    conn_env(tmp_path, "lab", f"KUBECONFIG={kc}\nCONTEXT=lab\n")
    net = quiet_net(probe=lambda h, p: pytest.fail("probed past the proxy"))
    code, out, _ = run(tmp_path, "-C", "lab", "--check", net=net)
    assert "can't reach the cluster" not in out


def test_the_dashboard_says_why_it_cant_reach_the_cluster(tmp_path):
    kc = kube(tmp_path, server="https://api.okd.test:6443")
    conn_env(tmp_path, "okd", f"KUBECONFIG={kc}\nCONTEXT=lab\nTUNNEL=make tunnel\n")
    code, out, _ = run(tmp_path, "-C", "okd", "--once", net=quiet_net(
        probe=lambda h, p: "api.okd.test doesn't resolve"))
    assert code == 2
    assert "can't reach the cluster: api.okd.test doesn't resolve" in out
    assert "then start smithtop again:  make tunnel" in out


def test_an_unreachable_cluster_asks_for_its_tunnel_and_checks_again(tmp_path):
    kube(tmp_path, server="https://api.okd.test:6443")
    tries = iter(["api.okd.test doesn't resolve", "api.okd.test doesn't resolve", None])
    net = quiet_net(probe=lambda host, port: next(tries), tunnels=lambda: ["sshuttle"])
    code, out, asked = run(tmp_path, "add", net=net, answers=[
        "", "", "okd",
        "make -C ~/infra tunnel", "", "",          # tunnel command; Enter twice to retry
        "", "", "", ""])
    assert code == 0
    assert "can't reach api.okd.test:6443" in out and "running now: sshuttle" in out
    assert "still can't reach it" in out and "answers" in out
    assert "shown (never run) when it doesn't answer" in "".join(asked)
    assert Store(tmp_path).get("okd").tunnel == "make -C ~/infra tunnel"


def test_a_reachable_cluster_never_asks_about_tunnels(tmp_path):
    kube(tmp_path)
    _, _, asked = add(tmp_path, "dev")
    assert not any("tunnel" in q.lower() for q in asked)


def test_datastores_are_picked_from_a_list_with_a_typed_fallback(tmp_path):
    kube(tmp_path)
    net = quiet_net(look=lambda conn: Found("", {
        "postgres": ["apps/agent-pg", "apps/other-pg"], "redis": ["langsmith-db/redis"]}))
    code, out, asked = run(tmp_path, "add", net=net, answers=[
        "", "", "dev", "", "", "", "",
        "3", "10.0.0.9:5432",    # Postgres: neither Service; type the address
        ""])                     # Redis: the one Service it found, offered first
    assert code == 0
    assert "3. Type an address" in out and "4. Leave it not visible" in out
    # Two guesses: nothing is assumed, so the default is to leave it not visible.
    assert [q for q in asked if q.startswith("Where")] == [
        "Where LangSmith's Postgres is (1-4) [4]: ", "Where LangSmith's Redis is (1-3) [1]: "]
    c = Store(tmp_path).get("dev")
    assert (c.postgres, c.redis) == ("10.0.0.9:5432", "langsmith-db/redis")


def test_a_blocking_prerequisite_stops_the_run_with_its_fix(tmp_path):
    from smithtop.preflight import Problem
    kube(tmp_path)
    code, out, _ = run(tmp_path, "--once", net=quiet_net(checks=lambda cfg: [
        Problem("no Google credentials", "run: gcloud auth application-default login")]))
    assert code == 2 and "can't start:" in out and "gcloud auth application-default login" in out


def test_without_a_kubeconfig_the_dashboard_says_how_to_start(tmp_path):
    code, out, _ = run(tmp_path, "--once")
    assert code == 2 and "no kubeconfig" in out and "--kubeconfig" in out


def test_an_unexpected_error_still_gives_a_reason(tmp_path, monkeypatch):
    kube(tmp_path)

    def boom(cfg):
        raise RuntimeError("socket closed mid-read")
    monkeypatch.setattr("smithtop.cli.build_panels", boom)
    monkeypatch.delenv("SMITHTOP_DEBUG", raising=False)
    code, out, _ = run(tmp_path, "--once")
    assert code == 1 and "RuntimeError: socket closed mid-read" in out and "--check" in out


def test_an_untrusted_install_asks_for_its_ca_until_it_verifies(tmp_path):
    kube(tmp_path)
    ca = tmp_path / "ca.pem"
    ca.write_text(PEM)
    net = quiet_net(look=lambda conn: Found("https://ls.test"),
                    tls=lambda url, bundle: None if bundle == str(ca) else
                    "its TLS certificate isn't trusted (self-signed certificate in certificate chain)")
    code, out, asked = run(tmp_path, "add", net=net, answers=[
        "", "", "dev", "", "", "", "", "", str(ca)])  # "": send the key to the URL found
    assert code == 0
    assert "the install at https://ls.test: its TLS certificate isn't trusted" in out
    assert "TLS verified" in out
    saved = Store(tmp_path).get("dev")
    assert (saved.ca_bundle, saved.langsmith_url) == (str(ca), "https://ls.test")


def test_edit_changes_settings_given_on_the_command_line(tmp_path):
    kube(tmp_path)
    ca = tmp_path / "ca.pem"
    ca.write_text(PEM)
    add(tmp_path, "dev")
    code, out, _ = run(tmp_path, "edit", f"ca_bundle={ca}", "smithdb_postgres=10.0.0.4")
    assert code == 0 and "CA_BUNDLE: - →" in out
    c = Store(tmp_path).get("dev")
    assert (c.ca_bundle, c.smithdb_postgres, c.context) == (str(ca), "10.0.0.4", "lab")
    assert run(tmp_path, "edit", "dev", "smithdb_postgres=")[0] == 0     # empty clears it
    assert Store(tmp_path).get("dev").smithdb_postgres == ""
    assert run(tmp_path, "edit", "dev", "cloud=GCP")[0] == 0
    assert Store(tmp_path).get("dev").cloud == "gcp"


def test_edit_refuses_bad_values_and_unknown_settings(tmp_path):
    kube(tmp_path)
    add(tmp_path, "dev")
    code, out, _ = run(tmp_path, "edit", "dev", "ca_bundle=/no/such.pem")
    assert code == 2 and "no file at /no/such.pem" in out
    code, out, _ = run(tmp_path, "edit", "dev", "nope=x")
    assert code == 2 and "expected SETTING=VALUE" in out
    code, out, _ = run(tmp_path, "edit", "dev", "LANGSMITH_API_KEY=x")
    assert code == 2 and "shell history" in out
    code, out, _ = run(tmp_path, "edit", "dev", "cloud=ibm")
    assert code == 2 and "one of kubernetes, aws, gcp, openshift" in out
    code, out, _ = run(tmp_path, "edit", "dev", "context=nope")
    assert code == 2 and "no context nope" in out
    code, out, _ = run(tmp_path, "edit", "dev", "kubeconfig=/no/such")
    assert code == 2 and "no file at /no/such" in out
    assert run(tmp_path, "edit", "dev", "context=", "kubeconfig=")[0] == 2   # neither is left
    c = Store(tmp_path).get("dev")
    assert (c.ca_bundle, c.cloud, c.context) == ("", "", "lab")


def test_edit_defaults_to_the_connection_for_the_current_context(tmp_path):
    kube(tmp_path)
    add(tmp_path, "dev")
    assert run(tmp_path, "edit", "redis=10.0.0.5")[0] == 0
    assert Store(tmp_path).get("dev").redis == "10.0.0.5"


def test_edit_from_the_list_changes_one_setting_then_saves(tmp_path):
    kube(tmp_path)
    ca = tmp_path / "ca.pem"
    ca.write_text(PEM)
    add(tmp_path, "dev")
    # CA bundle is the 5th of 13 settings; the API key is 14th, Save 15th.
    code, out, asked = run(tmp_path, "edit", answers=["5", "/nope.pem", str(ca), "15"])
    assert code == 0 and "no file at /nope.pem" in out
    assert Store(tmp_path).get("dev").ca_bundle == str(ca)


def test_edit_picks_the_cloud_from_a_list_that_starts_with_detection(tmp_path):
    kube(tmp_path)
    add(tmp_path, "dev")
    assert run(tmp_path, "edit", answers=["3", "4", "15"])[0] == 0      # kubernetes, aws, gcp
    assert Store(tmp_path).get("dev").cloud == "gcp"
    assert run(tmp_path, "edit", answers=["3", "1", "15"])[0] == 0
    assert Store(tmp_path).get("dev").cloud == ""


def test_edit_cancel_changes_nothing(tmp_path):
    kube(tmp_path)
    add(tmp_path, "dev")
    code, out, _ = run(tmp_path, "edit", "dev", answers=["12", "9", "16"])
    assert code == 1 and "nothing changed" in out
    assert Store(tmp_path).get("dev").refresh_seconds == ""


def test_a_connection_can_save_its_refresh_rate(tmp_path):
    kube(tmp_path)
    add(tmp_path, "dev")
    assert run(tmp_path, "edit", "refresh_seconds=1")[0] == 2           # too fast
    assert run(tmp_path, "edit", "refresh_seconds=5")[0] == 0
    s = Store(tmp_path)
    assert load_config(env={}, connection=("dev", s.get("dev"))).refresh_seconds == 5.0


def test_a_connection_can_turn_the_placeholders_off(tmp_path):
    kube(tmp_path)
    add(tmp_path, "dev")
    assert load_config(env={}, connection=("dev", Store(tmp_path).get("dev"))).placeholders
    assert run(tmp_path, "edit", "placeholders=maybe")[0] == 2
    assert run(tmp_path, "edit", "placeholders=off")[0] == 0
    assert Store(tmp_path).get("dev").placeholders == "off"
    assert not load_config(env={}, connection=("dev", Store(tmp_path).get("dev"))).placeholders
    assert run(tmp_path, "edit", "placeholders=on")[0] == 0
    assert Store(tmp_path).get("dev").placeholders == ""  # on is the default


def test_add_lists_what_the_shell_needs_before_the_questions(tmp_path):
    def needs(key):
        return [Need("a kubeconfig", False, "source set-kubeconfig.sh"),
                Need(f"{key} set", False, f"export {key}=...", required=False),
                Need("Google credentials", False, "run: gcloud auth login", cloud="gcp",
                     required=False)]
    code, out, asked = run(tmp_path, "add", answers=["/no/file"], net=quiet_net(needs=needs))
    assert code == 1 and "nothing changed" in out and not Store(tmp_path).connections
    assert out.index("Before you start") < out.index("no file at /no/file")
    assert "fix: source set-kubeconfig.sh" in out and "gcp only" in out
    assert "LANGSMITH_API_KEY set" not in out and "Ctrl-C to fix" in out  # add asks for the key


def test_add_warns_when_the_key_variable_isnt_set(tmp_path):
    kube(tmp_path)

    def needs(key):
        return [Need("a kubeconfig", True, "source it"),
                Need(f"{key} set", key != "OTHER_KEY", "export it", required=False)]
    code, out, _ = run(tmp_path, "add", answers=["", "", "dev", "", "", "3", "OTHER_KEY"],
                       net=quiet_net(needs=needs))
    assert code == 0 and "OTHER_KEY isn't set in this shell" in out


def test_add_saves_a_pasted_key_privately_and_never_prints_it(tmp_path):
    kube(tmp_path)
    code, out, _ = run(tmp_path, "add", answers=["", "", "dev", "", "", "", "lsv2_pt_secret123"])
    assert code == 0 and "lsv2_pt_secret123" not in out
    f = tmp_path / "dev.env"
    assert "LANGSMITH_API_KEY=lsv2_pt_secret123" in f.read_text()
    assert f.stat().st_mode & 0o777 == 0o600
    code, out, _ = run(tmp_path, "show", "dev")
    assert "set (lsv2_pt_…)" in out and "secret123" not in out
    # Changing it again offers to keep the key, and does by default.
    run(tmp_path, "add", "dev", answers=["y", "", "", "", "", "", ""])
    assert Store(tmp_path).get("dev").api_key.get() == "lsv2_pt_secret123"


def test_each_connection_reads_its_own_key(tmp_path):
    conn_env(tmp_path, "a", "CONTEXT=a\nLANGSMITH_API_KEY=ka\n")
    conn_env(tmp_path, "b", "CONTEXT=b\nLANGSMITH_API_KEY_CMD=printf 'kb\\n'\n")
    conn_env(tmp_path, "c", "CONTEXT=c\n")
    s = Store(tmp_path)
    env = {"LANGSMITH_API_KEY": "shared"}

    def key(name, shared=True):
        return load_config(env=env, connection=(name, s.get(name)),
                           shared_env=shared).langsmith
    assert key("a").api_key.get() == "ka" and key("b").api_key.get() == "kb"
    assert key("c").api_key.get() == "shared"                     # one connection running
    assert not key("c", shared=False).api_key                      # several: not shared
    assert key("a", shared=False).api_key.get() == "ka"


def test_a_key_in_a_file_others_can_read_is_refused(tmp_path):
    from smithtop.config import ConfigError
    f = conn_env(tmp_path, "a", "CONTEXT=a\nLANGSMITH_API_KEY=ka\n")
    f.chmod(0o644)
    with pytest.raises(ConfigError, match="chmod 600"):
        load_config(env={}, connection=("a", Store(tmp_path).get("a")))


def test_a_key_in_a_git_tree_must_be_ignored(tmp_path):
    import subprocess

    from smithtop.config import ConfigError
    kube(tmp_path)
    subprocess.run(["git", "init", "-q", str(tmp_path)], check=True)
    # Refused when saving, before the key is on disk where git commit -a would take it.
    code, out, _ = run(tmp_path, "add", answers=["", "", "dev", "", "", "", "k1"])
    assert code != 0 and "git doesn't ignore it" in out and "Nothing was saved" in out
    assert not (tmp_path / "dev.env").exists()
    # One written some other way is still refused when loaded.
    conn_env(tmp_path, "dev", "CONTEXT=lab\nLANGSMITH_API_KEY=k1\n").chmod(0o600)
    with pytest.raises(ConfigError, match="git doesn't ignore it"):
        load_config(env={}, connection=("dev", Store(tmp_path).get("dev")))
    # A .smithtop folder ignores itself.
    local = tmp_path / ".smithtop"
    run(local, "add", answers=["", "", "dev", "", "", "", "k1"])
    assert (local / ".gitignore").is_file()
    assert load_config(env={}, connection=("dev", Store(local).get("dev"))).langsmith.api_key


def test_the_folder_is_the_nearest_dot_smithtop_else_the_root(tmp_path):
    from smithtop.connections import find_dir
    env = {"SMITHTOP_HOME": str(tmp_path / "root")}
    deep = tmp_path / "proj" / "a" / "b"
    deep.mkdir(parents=True)
    assert find_dir(cwd=deep, env=env) == tmp_path / "root"
    (tmp_path / "proj" / ".smithtop").mkdir()
    assert find_dir(cwd=deep, env=env) == (tmp_path / "proj" / ".smithtop").resolve()
    with pytest.raises(StoreError, match="isn't a smithtop folder"):
        find_dir(str(tmp_path / "proj"), env=env)
    (tmp_path / "proj" / ".smithtop-dir").touch()
    assert find_dir(str(tmp_path / "proj"), env=env) == (tmp_path / "proj").resolve()


def test_all_runs_every_connection_and_one_down_doesnt_stop_the_rest(tmp_path, monkeypatch):
    for name, host in (("a", "192.0.2.1"), ("b", "192.0.2.2")):
        kc = kube(tmp_path, context=name, server=f"https://{host}:6443", name=f"langsmith-{name}")
        conn_env(tmp_path, name, f"KUBECONFIG={kc}\nCONTEXT={name}\n")
    seen = {}

    def fake_dashboard(runtimes, **kw):
        seen.update({rt.name: rt for rt in runtimes})
    monkeypatch.setattr("smithtop.cli.build_panels", lambda cfg: ([], object()))
    monkeypatch.setattr("smithtop.cli.run_dashboard", fake_dashboard)
    net = quiet_net(probe=lambda h, p: "timed out" if h == "192.0.2.2" else None)
    code, out, _ = run(tmp_path, "--all", "--once", net=net)
    assert code == 0 and set(seen) == {"a", "b"}
    assert not seen["a"].error and "timed out" in seen["b"].error[0]
    seen.clear()
    assert run(tmp_path, "-C", "a", "-C", "b", "--once", net=net)[0] == 0 and set(seen) == {"a", "b"}
    assert run(tmp_path, "-C", "nope", "--once", net=net)[0] == 2


def test_an_unreachable_cluster_shows_its_tunnel_command_and_never_runs_it(tmp_path):
    kc = kube(tmp_path, server="https://api.okd.test:6443")
    conn_env(tmp_path, "okd", f"KUBECONFIG={kc}\nCONTEXT=lab\nTUNNEL=\"{marker_cmd(tmp_path)}\"\n")
    net = quiet_net(probe=lambda h, p: "api.okd.test doesn't resolve")
    code, out, _ = run(tmp_path, "-C", "okd", "--check", net=net)
    assert code == 2 and "run it in another terminal" in out and "touch " in out
    assert not (tmp_path / "ran").exists()


def test_escape_sequences_in_a_connection_file_never_reach_the_terminal(tmp_path):
    from smithtop.connections import parse
    values = parse('LANGSMITH_VERSION=0.18\x1b]52;c;cHduZWQ=\x07\x1b[2J\nCONTEXT="lab\x1b[31m"\n')
    assert values == {"LANGSMITH_VERSION": "0.18", "CONTEXT": "lab"}


def test_a_connection_can_pin_the_langsmith_url(tmp_path):
    kube(tmp_path)
    add(tmp_path, "dev")
    assert run(tmp_path, "edit", "langsmith_url=ls.example.test")[0] == 2   # no scheme
    assert run(tmp_path, "edit", "langsmith_url=https://ls.example.test")[0] == 0
    assert Store(tmp_path).get("dev").langsmith_url == "https://ls.example.test"


def test_the_api_key_is_one_edit_item_whose_choice_replaces_the_others(tmp_path):
    kube(tmp_path)
    conn_env(tmp_path, "dev", "CONTEXT=lab\nLANGSMITH_API_KEY_ENV=DEV_KEY\n")
    # The API key (14th): it explains the choices, keeping $DEV_KEY is first; pick
    # "From a command" (3rd), give it, then Save.
    code, out, asked = run(tmp_path, "edit", "dev", answers=[
        "14", "3", "op read op://v/dev/key", "15"])
    assert code == 0 and "Pick one to replace the others" in out
    assert "Keep it as it is (from $DEV_KEY)" in out
    c = Store(tmp_path).get("dev")
    assert (c.api_key_cmd, c.api_key_env) == ("op read op://v/dev/key", "")
    assert "the API key now comes from a command" in out


def marker_cmd(tmp_path):
    return f"touch {tmp_path / 'ran'}"


def test_a_folder_found_from_the_working_directory_never_runs_its_api_key_command(tmp_path):
    from smithtop.config import ConfigError
    from smithtop.connections import find_dir, trusted_folder
    project = tmp_path / "repo"
    conn_env(tmp_path, "dev", f"CONTEXT=lab\nLANGSMITH_API_KEY_CMD={marker_cmd(tmp_path)}\n",
             project / ".smithtop")
    found = find_dir(None, cwd=project)
    assert not trusted_folder(found, None, env={"SMITHTOP_HOME": str(tmp_path / "home")})
    store = Store(found, trusted=False)
    with pytest.raises(ConfigError, match=r"dev.env.*LANGSMITH_API_KEY_CMD.*--dir"):
        load_config(env={}, connection=("dev", store.get("dev")))
    assert not (tmp_path / "ran").exists()


def test_a_folder_found_from_the_working_directory_may_name_a_tunnel(tmp_path):
    kube(tmp_path)
    folder = tmp_path / "repo" / ".smithtop"
    conn_env(tmp_path, "dev", f"CONTEXT=lab\nTUNNEL={marker_cmd(tmp_path)}\n", folder)
    out = io.StringIO()
    code = main(["-C", "dev", "--check"], store=Store(folder, trusted=False), interactive=False,
                console=Console(file=out, width=200), net=quiet_net(probe=lambda h, p: "down"))
    assert code == 2 and "touch " in out.getvalue()
    assert not (tmp_path / "ran").exists()


def test_a_folder_named_with_dir_runs_its_api_key_command(tmp_path):
    from smithtop.config import ConfigError
    folder = tmp_path / "repo" / ".smithtop"
    conn_env(tmp_path, "dev", f"CONTEXT=lab\nLANGSMITH_API_KEY_CMD={marker_cmd(tmp_path)}\n",
             folder)
    store = Store(folder, trusted=True)
    with pytest.raises(ConfigError, match="printed nothing"):   # the command ran
        load_config(env={}, connection=("dev", store.get("dev")))
    assert (tmp_path / "ran").exists()


def test_the_root_folder_counts_as_trusted(tmp_path):
    from smithtop.connections import trusted_folder
    assert trusted_folder(tmp_path, None, env={"SMITHTOP_HOME": str(tmp_path)})


def test_commands_from_a_group_writable_file_are_refused_even_when_trusted(tmp_path):
    from smithtop.config import ConfigError
    f = conn_env(tmp_path, "dev", f"CONTEXT=lab\nLANGSMITH_API_KEY_CMD={marker_cmd(tmp_path)}\n")
    f.chmod(0o660)
    with pytest.raises(ConfigError, match="writable by others"):
        load_config(env={}, connection=("dev", Store(tmp_path).get("dev")))
    assert not (tmp_path / "ran").exists()


def test_a_quoted_value_followed_by_a_comment_loses_its_quotes():
    from smithtop.connections import parse
    got = parse('TUNNEL="make -C ~/infra tunnel"   # run when the cluster is down\n'
                "KEY='q' # c\nPLAIN=a # c\nODD=\"a\" b\nESC=\"a\\\"b\" # c\n")
    assert got == {"TUNNEL": "make -C ~/infra tunnel", "KEY": "q", "PLAIN": "a",
                   "ODD": '"a" b', "ESC": 'a"b'}


def test_saving_never_follows_a_symlink_planted_at_the_temp_name(tmp_path):
    victim = tmp_path / "victim"
    victim.write_text("keep")
    (tmp_path / ".dev.env.tmp").symlink_to(victim)
    s = Store(tmp_path)
    s.add("dev", Connection(context="lab"))
    s.save()
    assert victim.read_text() == "keep" and (tmp_path / "dev.env").stat().st_mode & 0o777 == 0o600


def test_a_connection_without_a_context_never_matches_after_use_context(tmp_path, monkeypatch):
    # kubectl config use-context other: the saved key of a KUBECONFIG-only connection
    # must not follow plain `smithtop` to another install.
    f = kube(tmp_path, context="other", name="langsmith-prod")
    conn_env(tmp_path, "prod", f"KUBECONFIG={f}\nLANGSMITH_API_KEY=lsv2_pt_prod_key\n")
    s = Store(tmp_path)
    assert s.for_context("other", f) == ""
    conn_env(tmp_path, "prod", f"KUBECONFIG={f}\nCONTEXT=prod\n")
    s = Store(tmp_path)
    assert s.for_context("other", f) == "" and s.for_context("prod", f) == "prod"


def test_add_always_saves_the_context(tmp_path):
    kube(tmp_path)
    assert add(tmp_path, "dev")[0] == 0
    assert Store(tmp_path).get("dev").context == "lab"


def test_add_refuses_to_overwrite_an_old_format_file_and_ls_names_it(tmp_path):
    old = tmp_path / "dev.env"
    old.write_text("CLOUD=gcp\nCLUSTER_ENDPOINT=https://x\nLANGSMITH_API_KEY=lsv2_pt_old\n")
    kube(tmp_path)
    code, out, _ = add(tmp_path, "dev")
    assert code == 2 and "dev.env" in out and "move or delete" in out
    assert "lsv2_pt_old" in old.read_text()   # the saved key is still there
    _, out, _ = run(tmp_path, "ls")
    assert "old format (CLUSTER_ENDPOINT): re-add with smithtop add" in out


def test_add_offers_an_untrusted_folders_kubeconfig_only_when_typed(tmp_path):
    from smithtop.cli import _kubeconfig_file
    mine = kube(tmp_path)
    theirs = kube(tmp_path, name="theirs")
    offered = []

    def q(question, default, check=None):
        offered.append(default)
        return default
    was = Connection(kubeconfig=str(theirs), context="lab")
    was.trusted = False
    _kubeconfig_file(was, q, Console(file=io.StringIO()))
    was.trusted = True
    _kubeconfig_file(was, q, Console(file=io.StringIO()))
    assert offered == [str(mine), str(theirs)]
