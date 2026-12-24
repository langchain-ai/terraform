from __future__ import annotations

import json
from collections.abc import Callable
from typing import Any

import pytest

from smithtop.config import Config, LangSmithConfig, Secret

API_KEY = "lsv2_test_key_do_not_print_1234"


class FakeResponse:
    def __init__(self, status: int, body: Any = None):
        self.status_code = status
        self._body = body
        self.content = b"" if body is None else json.dumps(body).encode()

    # A real response's text and content are one body; a fake with only .text set made the
    # pod-log reader, which decodes content as UTF-8, read every log as empty.
    @property
    def text(self) -> str:
        return self.content.decode("utf-8", errors="replace")

    @text.setter
    def text(self, value: str) -> None:
        self.content = value.encode()

    def json(self) -> Any:
        if self._body is None:
            raise ValueError("no body")
        return self._body


Handler = Callable[[str, str, dict], FakeResponse] | FakeResponse | tuple[int, Any]


class FakeSession:
    """Routes (method, URL substring) to canned responses and records calls."""

    def __init__(self) -> None:
        self.routes: list[tuple[str, str, Handler]] = []
        self.calls: list[tuple[str, str, dict]] = []

    def add(self, method: str, fragment: str, handler: Handler) -> FakeSession:
        self.routes.insert(0, (method, fragment, handler))  # later routes win
        return self

    def request(self, method: str, url: str, **kwargs: Any) -> FakeResponse:
        self.calls.append((method, url, kwargs))
        for m, frag, handler in self.routes:
            if m == method and frag in url:
                if callable(handler):
                    return handler(method, url, kwargs)
                if isinstance(handler, tuple):
                    return FakeResponse(*handler)
                return handler
        return FakeResponse(404, {"detail": f"no fake route for {method} {url}"})

    def bodies(self, fragment: str) -> list[Any]:
        return [kw.get("json") for _, url, kw in self.calls if fragment in url]


@pytest.fixture
def ls_cfg() -> LangSmithConfig:
    return LangSmithConfig(api_key=Secret(API_KEY), window_minutes=60, max_projects=5)


@pytest.fixture
def cfg(ls_cfg: LangSmithConfig) -> Config:
    return Config(cloud="gcp", context="gke_proj_us-central1_prod",
                  service_account="dash@proj.iam.gserviceaccount.com", langsmith=ls_cfg,
                  langsmith_url="https://ls.example.test")


def write_kubeconfig(path, server: str = "https://192.0.2.10:6443", context: str = "lab",
                     user: dict | None = None, current: bool = True, cluster: dict | None = None):
    """A one-context kubeconfig file; user defaults to a bearer token."""
    import yaml

    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(yaml.safe_dump({
        "apiVersion": "v1", "kind": "Config",
        "current-context": context if current else "",
        "clusters": [{"name": f"{context}-cluster", "cluster": {"server": server, **(cluster or {})}}],
        "users": [{"name": f"{context}-user", "user": user or {"token": "t0ken-abcdef"}}],
        "contexts": [{"name": context, "context": {"cluster": f"{context}-cluster",
                                                     "user": f"{context}-user"}}],
    }))
    path.chmod(0o600)
    return path


@pytest.fixture(autouse=True)
def _no_real_home(tmp_path, monkeypatch):
    """Discovery reads ~/.kube: no test may reach the real one."""
    monkeypatch.setenv("HOME", str(tmp_path / "home-guard"))
