import io

import pytest
from rich.console import Console

from smithtop.cli import Found, Net, main
from smithtop.config import load_config
from smithtop.connections import Connection, Store, StoreError
from smithtop.preflight import Need

PEM = "-----BEGIN CERTIFICATE-----\nMIIB\n-----END CERTIFICATE-----\n"


def quiet_net(**kw):
    """A network where the cluster answers and hides nothing, unless told otherwise."""
    return Net(probe=kw.get("probe", lambda host, port: None),
               tunnels=kw.get("tunnels", lambda: []), look=kw.get("look", lambda conn: Found()),
               checks=kw.get("checks", lambda cfg: []), tls=kw.get("tls", lambda url, ca: None),
               needs=kw.get("needs", lambda key: [Need(key, True, "export it")]))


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


def add(tmp_path, name, cluster, *more, ca=""):
    # name, cloud, cluster, service account, CA, version, where the key is (the file),
    # the key (none), then any more
    return run(tmp_path, "add", answers=[name, "", cluster, "", ca, "", "", "", *more])


def test_add_asks_each_setting_and_the_first_becomes_active(tmp_path):
    ca = tmp_path / "ca.pem"
    ca.write_text(PEM)
    code, out, asked = add(tmp_path, "dev", "https://203.0.113.23/", ca=str(ca))
    assert code == 0 and "(active)" in out
    assert [q.split(" [")[0].split(" (")[0] for q in asked] == [
        "Name for this connection: ", "Cloud", "Cluster control-plane IP or DNS name: ",
        "Service account to act as", "CA bundle", "LangSmith version",
        "The LangSmith API key for dev", "API key"]
    c = Store(tmp_path).get("dev")
    assert (c.cloud, c.cluster_endpoint, c.ca_bundle, c.api_key_env) == \
        ("gcp", "203.0.113.23", str(ca), "")


def test_bad_answers_are_asked_again(tmp_path):
    code, out, _ = run(tmp_path, "add", answers=[
        "bad name", "dev", "ibm", "gcp", "", "203.0.113.23", "", "/no/such.pem",
        str(tmp_path), "", "", "3", "MY_KEY"])
    assert code == 0
    assert "a name is letters" in out and "a number from 1 to 3" in out and "required" in out
    assert "no file at /no/such.pem" in out
    c = Store(tmp_path).get("dev")
    assert c.ca_bundle == "" and c.api_key_env == "MY_KEY"


def test_changing_a_connection_starts_from_its_settings(tmp_path):
    add(tmp_path, "dev", "203.0.113.23")
    code, _, asked = run(tmp_path, "add", "dev",
                         answers=["y", "", "", "reader@p.iam.gserviceaccount.com", "", "", "", ""])
    assert code == 0 and "[203.0.113.23]" in asked[2]
    c = Store(tmp_path).get("dev")
    assert (c.cluster_endpoint, c.service_account) == ("203.0.113.23", "reader@p.iam.gserviceaccount.com")


def test_list_use_and_remove(tmp_path):
    add(tmp_path, "dev", "203.0.113.23")
    add(tmp_path, "prod", "10.0.0.9", "n")          # not made active
    _, out, _ = run(tmp_path, "ls")
    assert "●" in next(line for line in out.splitlines() if " dev " in line)
    assert run(tmp_path, "use", "prod")[0] == 0 and Store(tmp_path).active == "prod"
    assert run(tmp_path, "rm", "prod")[0] == 2           # no terminal, no --yes
    assert run(tmp_path, "rm", "prod", answers=["n"])[0] == 1
    code, out, _ = run(tmp_path, "rm", "prod", answers=["y"])
    assert code == 0 and "no connection is active" in out
    assert list(Store(tmp_path).connections) == ["dev"]


def test_add_needs_a_terminal_and_can_be_canceled(tmp_path):
    code, out, _ = run(tmp_path, "add")
    assert code == 2 and "in a terminal" in out
    code, out, _ = run(tmp_path, "add", answers=["dev"])  # input ends early
    assert code == 1 and "nothing changed" in out and not Store(tmp_path).connections


def test_a_connection_feeds_the_config(tmp_path):
    conn = Connection(cloud="gcp", cluster_endpoint="203.0.113.23", ca_bundle="/etc/ca.pem",
                      api_key_env="PROD_KEY")
    cfg = load_config(env={"PROD_KEY": "k-123", "LANGSMITH_API_KEY": "other"},
                      connection=("prod", conn), overrides={"service_account": "x@y"})
    assert cfg.connection == "prod" and cfg.cluster_endpoint == "203.0.113.23"
    assert cfg.service_account == "x@y"                  # a flag still wins
    assert cfg.langsmith.api_key.get() == "k-123" and cfg.langsmith.verify() == "/etc/ca.pem"


def test_the_old_connections_file_moves_to_one_file_each(tmp_path):
    (tmp_path / "connections.toml").write_text(
        'active = "dev"\n[connections.dev]\ncloud = "gcp"\ncluster_endpoint = "203.0.113.23"\n'
        'api_key_env = "DEV_KEY"\n[connections."okd"]\ncloud = "openshift"\n'
        'cluster_endpoint = "api.okd.test:6443"\ntunnel = "make -C ~/x tunnel"\n')
    s = Store(tmp_path)
    assert s.migrated == ["dev", "okd"] and s.active == "dev"
    assert (tmp_path / "connections.toml.bak").is_file()
    assert not (tmp_path / "connections.toml").exists()
    assert "LANGSMITH_API_KEY_ENV=DEV_KEY" in (tmp_path / "dev.env").read_text()
    assert (tmp_path / "dev.env").stat().st_mode & 0o777 == 0o600
    again = Store(tmp_path)
    assert again.migrated == [] and again.get("okd").tunnel == "make -C ~/x tunnel"


def test_only_files_naming_a_cluster_are_connections(tmp_path):
    (tmp_path / "notes.env").write_text("FOO=bar\n")
    (tmp_path / "dev.env").write_text(
        "# mine\nexport CLOUD=gcp\nCLUSTER_ENDPOINT='203.0.113.23'\nCA_BUNDLE=ca.pem\n"
        "EXTRA=1\nTUNNEL=\"ssh -L 443:x:443 bastion\"  \n")
    s = Store(tmp_path)
    assert list(s.connections) == ["dev"] and s.skipped == ["notes.env"]
    c = s.get("dev")
    assert c.ca_bundle == str((tmp_path / "ca.pem").resolve())   # relative to the file
    assert c.tunnel == "ssh -L 443:x:443 bastion" and c.ignored == ["EXTRA"]
    _, out, _ = run(tmp_path, "ls")
    assert "not connections" in out and "notes.env" in out


def test_edit_keeps_the_files_comments_and_other_lines(tmp_path):
    (tmp_path / "dev.env").write_text("# my cluster\nCLOUD=gcp\nCLUSTER_ENDPOINT=203.0.113.23\n"
                                      "OTHER=x\n")
    assert run(tmp_path, "edit", "dev", "redis=10.0.0.5")[0] == 0
    assert (tmp_path / "dev.env").read_text() == (
        "# my cluster\nCLOUD=gcp\nCLUSTER_ENDPOINT=203.0.113.23\nOTHER=x\nREDIS=10.0.0.5\n")


def test_with_nothing_saved_the_dashboard_says_how_to_start(tmp_path):
    code, out, _ = run(tmp_path, "--once")
    assert code == 2 and "smithtop add" in out


def test_an_openshift_connection_asks_for_a_kubeconfig_not_a_service_account(tmp_path):
    kc = tmp_path / "kc"
    kc.write_text("clusters: []\n")
    code, _, asked = run(tmp_path, "add", answers=[
        "okd", "openshift", "https://api.okd.test:6443", str(kc), "", "", "", ""])
    assert code == 0
    assert any(q.startswith("Kubeconfig") for q in asked)
    assert not any(q.startswith("Service account") for q in asked)
    c = Store(tmp_path).get("okd")
    assert (c.cloud, c.cluster_endpoint, c.kubeconfig) == ("openshift", "api.okd.test:6443", str(kc))


def test_an_unreachable_cluster_asks_for_its_tunnel_and_checks_again(tmp_path):
    tries = iter(["api.okd.test doesn't resolve", "api.okd.test doesn't resolve", None])
    net = quiet_net(probe=lambda host, port: next(tries), tunnels=lambda: ["sshuttle"])
    kc = tmp_path / "kc"
    kc.write_text("clusters: []\n")
    code, out, asked = run(tmp_path, "add", net=net, answers=[
        "okd", "openshift", "api.okd.test:6443",
        "make -C ~/infra tunnel", "", "",          # tunnel command; Enter twice to retry
        str(kc), "", "", "", ""])
    assert code == 0
    assert "can't reach api.okd.test:6443" in out and "running now: sshuttle" in out
    assert "still can't reach it" in out and "answers" in out
    assert Store(tmp_path).get("okd").tunnel == "make -C ~/infra tunnel"


def test_a_reachable_cluster_never_asks_about_tunnels(tmp_path):
    _, _, asked = add(tmp_path, "dev", "203.0.113.23")
    assert not any("tunnel" in q.lower() for q in asked)


def test_datastores_are_picked_from_a_list_with_a_typed_fallback(tmp_path):
    net = quiet_net(look=lambda conn: Found("", {
        "postgres": ["apps/agent-pg", "apps/other-pg"], "redis": ["langsmith-db/redis"]}))
    code, out, asked = run(tmp_path, "add", net=net, answers=[
        "dev", "", "203.0.113.23", "", "", "", "", "",
        "3", "10.0.0.9:5432",    # Postgres: neither Service; type the address
        ""])                     # Redis: the one Service it found, offered first
    assert code == 0
    assert "3. Type an address" in out and "4. Leave it not visible" in out
    # Two guesses: nothing is assumed, so the default is to leave it not visible.
    assert [q for q in asked if q.startswith("Where")] == [
        "Where LangSmith's Postgres is (1-4) [4]: ", "Where LangSmith's Redis is (1-3) [1]: "]
    c = Store(tmp_path).get("dev")
    assert (c.postgres, c.redis) == ("10.0.0.9:5432", "langsmith-db/redis")


def test_the_dashboard_says_why_it_cant_reach_the_cluster(tmp_path):
    Store(tmp_path).add("okd", Connection("openshift", "api.okd.test:6443",
                                          tunnel="make tunnel"))
    s = Store(tmp_path)
    s.add("okd", Connection("openshift", "api.okd.test:6443", tunnel="make tunnel"))
    s.save()
    code, out, _ = run(tmp_path, "--once", net=quiet_net(
        probe=lambda h, p: "api.okd.test doesn't resolve"))
    assert code == 2
    assert "can't reach the cluster: api.okd.test doesn't resolve" in out
    assert "open it with:  make tunnel" in out


def test_a_blocking_prerequisite_stops_the_run_with_its_fix(tmp_path):
    from smithtop.preflight import Problem
    s = Store(tmp_path)
    s.add("dev", Connection("gcp", "203.0.113.23"))
    s.save()
    code, out, _ = run(tmp_path, "--once", net=quiet_net(checks=lambda cfg: [
        Problem("no Google credentials", "run: gcloud auth application-default login")]))
    assert code == 2 and "can't start:" in out and "gcloud auth application-default login" in out


def test_an_unexpected_error_still_gives_a_reason(tmp_path, monkeypatch):
    s = Store(tmp_path)
    s.add("dev", Connection("gcp", "203.0.113.23"))
    s.save()

    def boom(cfg):
        raise RuntimeError("socket closed mid-read")
    monkeypatch.setattr("smithtop.cli.build_panels", boom)
    monkeypatch.delenv("SMITHTOP_DEBUG", raising=False)
    code, out, _ = run(tmp_path, "--once")
    assert code == 1 and "RuntimeError: socket closed mid-read" in out and "--check" in out


def test_an_untrusted_install_asks_for_its_ca_until_it_verifies(tmp_path):
    ca = tmp_path / "ca.pem"
    ca.write_text(PEM)
    net = quiet_net(look=lambda conn: Found("https://ls.test"),
                    tls=lambda url, bundle: None if bundle == str(ca) else
                    "its TLS certificate isn't trusted (self-signed certificate in certificate chain)")
    code, out, asked = run(tmp_path, "add", net=net, answers=[
        "dev", "", "203.0.113.23", "", "", "", "", "", str(ca)])
    assert code == 0
    assert "the install at https://ls.test: its TLS certificate isn't trusted" in out
    assert "TLS verified" in out
    assert Store(tmp_path).get("dev").ca_bundle == str(ca)


def test_edit_changes_settings_given_on_the_command_line(tmp_path):
    ca = tmp_path / "ca.pem"
    ca.write_text(PEM)
    add(tmp_path, "dev", "203.0.113.23")
    code, out, _ = run(tmp_path, "edit", f"ca_bundle={ca}", "smithdb_postgres=10.0.0.4")
    assert code == 0 and "CA_BUNDLE: - →" in out
    c = Store(tmp_path).get("dev")
    assert (c.ca_bundle, c.smithdb_postgres, c.cluster_endpoint) == (str(ca), "10.0.0.4",
                                                                     "203.0.113.23")
    assert run(tmp_path, "edit", "dev", "smithdb_postgres=")[0] == 0     # empty clears it
    assert Store(tmp_path).get("dev").smithdb_postgres == ""


def test_edit_refuses_bad_values_and_unknown_settings(tmp_path):
    add(tmp_path, "dev", "203.0.113.23")
    code, out, _ = run(tmp_path, "edit", "dev", "ca_bundle=/no/such.pem")
    assert code == 2 and "no file at /no/such.pem" in out
    code, out, _ = run(tmp_path, "edit", "dev", "nope=x")
    assert code == 2 and "expected SETTING=VALUE" in out
    code, out, _ = run(tmp_path, "edit", "dev", "LANGSMITH_API_KEY=x")
    assert code == 2 and "shell history" in out
    assert Store(tmp_path).get("dev").ca_bundle == ""


def test_edit_from_the_list_changes_one_setting_then_saves(tmp_path):
    ca = tmp_path / "ca.pem"
    ca.write_text(PEM)
    add(tmp_path, "dev", "203.0.113.23")
    # GCP lists no kubeconfig: CA bundle is the 4th setting; Save comes after the 10
    # settings and the API key.
    code, out, asked = run(tmp_path, "edit", answers=["4", "/nope.pem", str(ca), "12"])
    assert code == 0 and "no file at /nope.pem" in out
    assert "Kubeconfig" not in out
    assert Store(tmp_path).get("dev").ca_bundle == str(ca)


def test_edit_cancel_changes_nothing(tmp_path):
    add(tmp_path, "dev", "203.0.113.23")
    code, out, _ = run(tmp_path, "edit", "dev", answers=["2", "10.9.9.9", "13"])
    assert code == 1 and "nothing changed" in out
    assert Store(tmp_path).get("dev").cluster_endpoint == "203.0.113.23"


def test_a_connection_can_save_its_refresh_rate(tmp_path):
    add(tmp_path, "dev", "203.0.113.23")
    assert run(tmp_path, "edit", "refresh_seconds=1")[0] == 2           # too fast
    assert run(tmp_path, "edit", "refresh_seconds=5")[0] == 0
    s = Store(tmp_path)
    assert load_config(env={}, connection=("dev", s.get("dev"))).refresh_seconds == 5.0


def test_add_lists_what_the_shell_needs_and_stops_early_without_credentials(tmp_path):
    def needs(key):
        return [Need(f"{key} set", False, f"export {key}=...", required=False),
                Need("Google credentials", False, "run: gcloud auth login", cloud="gcp")]
    code, out, asked = run(tmp_path, "add", answers=["dev", "", "n"],
                           net=quiet_net(needs=needs))
    assert code == 1 and "nothing saved" in out
    assert out.index("Before you start") < out.index("missing: Google credentials")
    assert "LANGSMITH_API_KEY" not in out and "Ctrl-C now" in out  # add asks for the key
    assert len(asked) == 3 and not Store(tmp_path).connections   # stopped after the cloud


def test_add_carries_on_when_told_to_and_warns_about_the_key(tmp_path):
    def needs(key):
        return [Need(key, key != "OTHER_KEY", "export it", required=False),
                Need("Google credentials", False, "log in", cloud="gcp")]
    code, out, _ = run(tmp_path, "add", answers=["dev", "", "y", "203.0.113.23", "", "", "",
                                                 "3", "OTHER_KEY"], net=quiet_net(needs=needs))
    assert code == 0 and "OTHER_KEY isn't set in this shell" in out


def test_add_saves_a_pasted_key_privately_and_never_prints_it(tmp_path):
    code, out, _ = run(tmp_path, "add", answers=["dev", "", "203.0.113.23", "", "", "", "",
                                                 "lsv2_pt_secret123"])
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
    (tmp_path / "a.env").write_text("CLOUD=gcp\nCLUSTER_ENDPOINT=192.0.2.1\nLANGSMITH_API_KEY=ka\n")
    (tmp_path / "b.env").write_text("CLOUD=gcp\nCLUSTER_ENDPOINT=192.0.2.2\n"
                                    "LANGSMITH_API_KEY_CMD=printf 'kb\\n'\n")
    (tmp_path / "c.env").write_text("CLOUD=gcp\nCLUSTER_ENDPOINT=192.0.2.3\n")
    for f in tmp_path.glob("*.env"):
        f.chmod(0o600)
    s = Store(tmp_path)
    env = {"LANGSMITH_API_KEY": "shared", "SMITHTOP_REDIS": "10.0.0.1"}

    def key(name, shared=True):
        return load_config(env=env, connection=(name, s.get(name)),
                           shared_env=shared).langsmith
    assert key("a").api_key.get() == "ka" and key("b").api_key.get() == "kb"
    assert key("c").api_key.get() == "shared"                     # one connection running
    assert not key("c", shared=False).api_key                      # several: not shared
    assert key("a", shared=False).api_key.get() == "ka"
    assert load_config(env=env, connection=("c", s.get("c")), shared_env=False).redis == ""


def test_a_key_in_a_file_others_can_read_is_refused(tmp_path):
    from smithtop.config import ConfigError
    f = tmp_path / "a.env"
    f.write_text("CLOUD=gcp\nCLUSTER_ENDPOINT=192.0.2.1\nLANGSMITH_API_KEY=ka\n")
    f.chmod(0o644)
    with pytest.raises(ConfigError, match="chmod 600"):
        load_config(env={}, connection=("a", Store(tmp_path).get("a")))


def test_a_key_in_a_git_tree_must_be_ignored(tmp_path):
    import subprocess

    from smithtop.config import ConfigError
    subprocess.run(["git", "init", "-q", str(tmp_path)], check=True)
    run(tmp_path, "add", answers=["dev", "", "203.0.113.23", "", "", "", "", "k1"])
    with pytest.raises(ConfigError, match="git doesn't ignore it"):
        load_config(env={}, connection=("dev", Store(tmp_path).get("dev")))
    # A .smithtop folder ignores itself.
    local = tmp_path / ".smithtop"
    run(local, "add", answers=["dev", "", "203.0.113.23", "", "", "", "", "k1"])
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
        f = tmp_path / f"{name}.env"
        f.write_text(f"CLOUD=gcp\nCLUSTER_ENDPOINT={host}\n")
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


def test_an_unreachable_cluster_runs_its_tunnel_after_the_other_checks(tmp_path):
    from smithtop.preflight import Problem
    (tmp_path / "okd.env").write_text("CLOUD=openshift\nCLUSTER_ENDPOINT=api.okd.test:6443\n"
                                      "TUNNEL=\"gcloud auth login && sudo sshuttle -D x\"\n")
    opened = []
    up = []

    def open_tunnel(cmd, host, port):
        opened.append((cmd, host, port))
        up.append(1)
        return None
    net = quiet_net(probe=lambda h, p: None if up else "api.okd.test doesn't resolve")
    net.open_tunnel = open_tunnel
    code, out, _ = run(tmp_path, "-C", "okd", "--check", net=net)
    assert opened == [("gcloud auth login && sudo sshuttle -D x", "api.okd.test", 6443)]
    # A blocking problem stops it before the tunnel is tried.
    opened.clear()
    up.clear()
    net.checks = lambda cfg: [Problem("no kubeconfig", "point it at one")]
    code, out, _ = run(tmp_path, "-C", "okd", "--check", net=net)
    assert code == 2 and opened == []


def test_a_tunnel_that_doesnt_help_says_it_ran(tmp_path):
    (tmp_path / "okd.env").write_text("CLOUD=openshift\nCLUSTER_ENDPOINT=api.okd.test:6443\n"
                                      "TUNNEL=make tunnel\n")
    net = quiet_net(probe=lambda h, p: "timed out")
    net.open_tunnel = lambda cmd, host, port: "the tunnel command failed (exit status 1)"
    code, out, _ = run(tmp_path, "-C", "okd", "--once", net=net)
    assert code == 2 and "exit status 1" in out and "its tunnel command ran" in out


def test_open_tunnel_runs_the_command_and_waits_for_the_cluster():
    from smithtop.reach import open_tunnel
    quiet = dict(say=lambda line: None, every=0.01)
    answers = iter(["down", None])
    assert open_tunnel("true", "h", 1, probe=lambda h, p: next(answers), **quiet) is None
    assert "exit status 3" in open_tunnel("exit 3", "h", 1, probe=lambda h, p: "down", **quiet)
    assert "finished, but down" in open_tunnel("true", "h", 1, probe=lambda h, p: "down",
                                               settle=0.05, **quiet)


def test_the_api_key_is_one_edit_item_whose_choice_replaces_the_others(tmp_path):
    (tmp_path / "dev.env").write_text("CLOUD=gcp\nCLUSTER_ENDPOINT=192.0.2.1\n"
                                      "LANGSMITH_API_KEY_ENV=DEV_KEY\n")
    # The API key (11th): it explains the choices, keeping $DEV_KEY is first; pick
    # "From a command" (3rd), give it, then Save.
    code, out, asked = run(tmp_path, "edit", "dev", answers=[
        "11", "3", "op read op://v/dev/key", "12"])
    assert code == 0 and "Pick one; it replaces the others" in out
    assert "Keep it as it is (from $DEV_KEY)" in out and "API key                        from $DEV_KEY" in out
    c = Store(tmp_path).get("dev")
    assert (c.api_key_cmd, c.api_key_env) == ("op read op://v/dev/key", "")
    assert "the API key now comes from a command" in out
