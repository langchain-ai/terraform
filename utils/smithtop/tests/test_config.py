import pytest

from smithtop.config import ConfigError, load_config
from smithtop.connections import Connection


def test_connection_env_and_flags():
    conn = Connection(kubeconfig="/k/c", context="prod", service_account="a@p.iam.gserviceaccount.com",
                      ca_bundle="~/ca.pem")
    cfg = load_config(env={"LANGSMITH_API_KEY": "secret-value-123"}, connection=("prod", conn),
                      overrides={"service_account": "b@p.iam.gserviceaccount.com",
                                 "langsmith_version": None, "context": "other"})
    assert (cfg.kubeconfig, cfg.context) == ("/k/c", "other")      # a flag beats the file
    assert cfg.service_account == "b@p.iam.gserviceaccount.com"
    assert cfg.langsmith.verify().endswith("/ca.pem")
    assert cfg.langsmith.api_key.get() == "secret-value-123"
    assert "secret-value-123" not in repr(cfg)


def test_only_the_standard_key_variable_reaches_the_config():
    # There are no SMITHTOP_<SETTING> variables: the cluster is the kubeconfig's.
    cfg = load_config(env={"SMITHTOP_CONTEXT": "x", "SMITHTOP_CLOUD": "gcp",
                           "SMITHTOP_LANGSMITH_VERSION": "0.13.0"})
    assert (cfg.context, cfg.cloud, cfg.langsmith_version) == ("", "", "")


def test_flags_only():
    cfg = load_config(env={}, overrides={"cloud": "GCP", "kubeconfig": "~/.kube/langsmith-x"})
    assert cfg.cloud == "gcp" and cfg.kubeconfig == "~/.kube/langsmith-x"
    assert not cfg.langsmith.api_key and cfg.langsmith.verify() is True


def test_the_cloud_is_one_of_the_adapters_or_left_to_detection():
    assert load_config(env={}).cloud == ""
    assert load_config(env={}, overrides={"cloud": "kubernetes"}).cloud == "kubernetes"
    with pytest.raises(ConfigError, match="cloud must be"):
        load_config(env={}, overrides={"cloud": "ibm"})


def test_the_settings_file_is_read_for_kubelet_stats_and_ignores_what_it_does_not_know(tmp_path):
    from smithtop import settings
    env = {"SMITHTOP_HOME": str(tmp_path)}
    assert not load_config(env=env).kubelet_stats
    (tmp_path / settings.FILE).write_text("KUBELET_STATS=on\nTHEME=purple\nOTHER=1\n")
    assert load_config(env=env).kubelet_stats
    assert settings.load(env) == {"THEME": "auto", "KUBELET_STATS": "on", "INSECURE_TLS": "off",
                                 "PINNED_URL": "off"}
