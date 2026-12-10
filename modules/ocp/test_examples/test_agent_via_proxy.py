"""
Minimal agent that calls an LLM via the LangSmith LLM Auth Proxy, wrapped with
`traceable` so a single run isolates two things at once:
  1. Does the auth proxy correctly authenticate/forward the chat completion?
  2. Does the resulting run actually show up in LangSmith (confirms tracing
     works end-to-end when going through the proxy, not just direct calls)?

This mirrors the existing test_traceability.py call pattern (client.post with
headers, raise_for_status, parse choices[0].message.content) — just adds the
`traceable` wrapper. Fill in `build_headers()` with whatever auth scheme
test_traceability.py already uses to reach the proxy (e.g. a Bearer JWT) —
that part is environment-specific and not something this script can guess.

Setup:
    pip install langsmith httpx

Usage:
    export LANGSMITH_ENDPOINT="http://langsmith.apps.uscentral26.bofa.com/api/v1"
    export LANGSMITH_API_KEY="lsv2_pt_..."
    export LANGSMITH_PROJECT="MyProject"
    export LANGSMITH_TRACING=true
    export PROXY_URL="http://auth-proxy.apps.uscentral26.bofa.com/api/v2"
    python test_agent_via_proxy.py

After running, check the LangSmith UI project named by LANGSMITH_PROJECT for
a new trace named "call_llm_via_proxy".
"""

import os

import httpx

os.environ.setdefault("LANGSMITH_TRACING", "true")

from langsmith import traceable


def build_headers() -> dict:
    # TODO: paste in whatever headers test_traceability.py already sends to
    # the proxy (e.g. {"Authorization": f"Bearer {token}"}).
    return {}


@traceable(name="call_llm_via_proxy", run_type="llm")
def call_llm_via_proxy(
    message: str,
    system_message: str = "You are a helpful assistant.",
    model: str = "Llama-3.3-70B-Instruct",
) -> str:
    url = os.environ["PROXY_URL"].rstrip("/") + "/chat/completions"
    payload = {
        "model": model,
        "messages": [
            {"role": "system", "content": system_message},
            {"role": "user", "content": message},
        ],
    }
    with httpx.Client(timeout=60.0) as client:
        response = client.post(url, headers=build_headers(), json=payload)
        response.raise_for_status()
    data = response.json()
    if "choices" in data and len(data["choices"]) > 0:
        return data["choices"][0]["message"]["content"]
    raise ValueError(f"Unexpected response format: 'choices' not found or empty in {data}")


def main() -> None:
    required = ["LANGSMITH_ENDPOINT", "LANGSMITH_API_KEY", "LANGSMITH_PROJECT", "PROXY_URL"]
    missing = [v for v in required if not os.environ.get(v)]
    if missing:
        raise SystemExit(f"Missing required env var(s): {', '.join(missing)}")

    try:
        response = call_llm_via_proxy(
            "Summarize in 2-3 sentences why the sky is blue.",
        )
        print(f"Response: {response}")
    except Exception as e:
        print(f"An error occurred: {e}")
        raise

    print(
        f"Done. Check project '{os.environ['LANGSMITH_PROJECT']}' "
        f"at {os.environ['LANGSMITH_ENDPOINT']}"
    )


if __name__ == "__main__":
    main()
