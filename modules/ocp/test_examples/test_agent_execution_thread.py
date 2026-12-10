"""
Non-agentic Python app that simulates a real agent execution (plan -> respond
steps, calling an LLM via the auth proxy) and groups multiple turns into a
single LangSmith Thread — using `traceable` only, no LangGraph.

Useful for reproducing what a real agent run looks like in LangSmith (nested
spans, a Thread view with multiple turns) without LangGraph/Studio in the
loop, to isolate whether an issue is in the tracing+proxy pipeline itself or
something specific to LangGraph/Studio.

Threads are formed by giving every top-level traceable call in the same
conversation the same `session_id` in its metadata — this is the documented
mechanism LangSmith's Thread view groups runs by.

Fill in `build_headers()` with whatever auth scheme test_traceability.py
already uses to reach the proxy (e.g. a Bearer JWT) — environment-specific,
not something this script can guess.

Setup:
    pip install langsmith httpx

Usage:
    export LANGSMITH_ENDPOINT="http://langsmith.apps.uscentral26.bofa.com/api/v1"
    export LANGSMITH_API_KEY="lsv2_pt_..."
    export LANGSMITH_PROJECT="MyProject"
    export LANGSMITH_TRACING=true
    export PROXY_URL="http://auth-proxy.apps.uscentral26.bofa.com/api/v2"
    python test_agent_execution_thread.py

After running, check the LangSmith UI project's Threads view for a thread
with 3 turns, each showing a "plan" span and a "respond" span.
"""

import os
import uuid

import httpx

os.environ.setdefault("LANGSMITH_TRACING", "true")

from langsmith import traceable


def build_headers() -> dict:
    # TODO: paste in whatever headers test_traceability.py already sends to
    # the proxy (e.g. {"Authorization": f"Bearer {token}"}).
    return {}


def call_llm(message: str, system_message: str = "You are a helpful assistant.",
             model: str = "Llama-3.3-70B-Instruct") -> str:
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


@traceable(name="plan", run_type="chain")
def plan_step(question: str) -> str:
    return call_llm(f"In one sentence, plan how you would answer: {question}")


@traceable(name="respond", run_type="llm")
def respond_step(question: str, plan: str) -> str:
    return call_llm(f"Using this plan: {plan}\n\nAnswer the question: {question}")


@traceable(name="agent_execution", run_type="chain")
def run_agent_turn(question: str) -> str:
    plan = plan_step(question)
    return respond_step(question, plan)


def main() -> None:
    required = ["LANGSMITH_ENDPOINT", "LANGSMITH_API_KEY", "LANGSMITH_PROJECT", "PROXY_URL"]
    missing = [v for v in required if not os.environ.get(v)]
    if missing:
        raise SystemExit(f"Missing required env var(s): {', '.join(missing)}")

    thread_id = str(uuid.uuid4())
    turns = [
        "What is the impact of rising interest rates on real estate?",
        "How does that affect investor sentiment specifically?",
        "Summarize what we've discussed in one sentence.",
    ]

    for i, question in enumerate(turns, start=1):
        print(f"--- Turn {i} ---")
        try:
            answer = run_agent_turn(
                question,
                langsmith_extra={"metadata": {"session_id": thread_id}},
            )
            print(f"Q: {question}\nA: {answer}\n")
        except Exception as e:
            print(f"An error occurred on turn {i}: {e}")
            raise

    print(
        f"Done. Thread ID: {thread_id}\n"
        f"Check project '{os.environ['LANGSMITH_PROJECT']}' at "
        f"{os.environ['LANGSMITH_ENDPOINT']} under Threads."
    )


if __name__ == "__main__":
    main()
