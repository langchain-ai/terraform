import pytest

from smithtop.config import ConfigError, load_config


def test_file_env_and_flags(tmp_path):
    f = tmp_path / "c.toml"
    f.write_text('cloud = "gcp"\ncluster_endpoint = "https://203.0.113.23/"\n'
                 'service_account = "a@p.iam.gserviceaccount.com"\n')
    cfg = load_config(f, env={"LANGSMITH_API_KEY": "secret-value-123",
                              "SMITHTOP_LANGSMITH_VERSION": "0.13.0",
                              "SMITHTOP_CA_BUNDLE": "~/ca.pem"},
                      overrides={"service_account": "b@p.iam.gserviceaccount.com",
                                 "langsmith_version": None})
    assert cfg.cluster_endpoint == "203.0.113.23"
    assert cfg.service_account == "b@p.iam.gserviceaccount.com"  # flag beats file
    assert cfg.langsmith_version == "0.13.0"                      # env beats nothing
    assert cfg.langsmith.verify().endswith("/ca.pem")
    assert cfg.langsmith.api_key.get() == "secret-value-123"
    assert "secret-value-123" not in repr(cfg)


def test_flags_only():
    cfg = load_config(env={}, overrides={"cloud": "GCP", "cluster_endpoint": "10.0.0.1"})
    assert cfg.cloud == "gcp" and not cfg.langsmith.api_key and cfg.langsmith.verify() is True


@pytest.mark.parametrize("body,match", [
    ('cloud = "gcp"\ncluster_endpoint = "x"\napi_key = "nope"\n', "environment instead"),
    ('cloud = "gcp"\ncluster_endpoint = "x"\nnamespace = "ls"\n', "unknown setting"),
    ('cloud = "gcp"\n', "cluster_endpoint is required"),
    ('cloud = "ibm"\ncluster_endpoint = "x"\n', "cloud must be"),
])
def test_bad_config(tmp_path, body, match):
    f = tmp_path / "c.toml"
    f.write_text(body)
    with pytest.raises(ConfigError, match=match):
        load_config(f, env={})
