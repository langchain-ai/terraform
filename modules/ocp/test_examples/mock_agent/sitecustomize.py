"""
Auto-imported by Python's `site` module at interpreter startup (via
PYTHONPATH) for every process, including langgraph dev's own subprocesses —
guaranteed to run before langgraph-api constructs its internal LangSmith
client. Forces verify=False since this test cluster serves a self-signed
cert (see SESSION_LOG.md); same workaround used for load-testing earlier
this session.
"""

import ssl

_orig_create_default_context = ssl.create_default_context


def _unverified_context(*args, **kwargs):
    ctx = _orig_create_default_context(*args, **kwargs)
    ctx.check_hostname = False
    ctx.verify_mode = ssl.CERT_NONE
    return ctx


ssl.create_default_context = _unverified_context
ssl._create_default_https_context = _unverified_context

import requests
import urllib3

urllib3.disable_warnings(urllib3.exceptions.InsecureRequestWarning)

_orig_request = requests.Session.request


def _insecure_request(self, *args, **kwargs):
    kwargs["verify"] = False
    return _orig_request(self, *args, **kwargs)


requests.Session.request = _insecure_request

import httpx

_orig_httpx_init = httpx.Client.__init__
_orig_httpx_async_init = httpx.AsyncClient.__init__


def _insecure_httpx_init(self, *args, **kwargs):
    kwargs["verify"] = False
    return _orig_httpx_init(self, *args, **kwargs)


def _insecure_httpx_async_init(self, *args, **kwargs):
    kwargs["verify"] = False
    return _orig_httpx_async_init(self, *args, **kwargs)


httpx.Client.__init__ = _insecure_httpx_init
httpx.AsyncClient.__init__ = _insecure_httpx_async_init
