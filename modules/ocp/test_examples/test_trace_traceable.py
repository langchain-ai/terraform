"""
Minimal LangSmith trace smoke test using the `traceable` decorator.

Isolates whether core trace ingestion works, independent of any Studio/UI
issue (e.g. thread view, /runs/query) on a self-hosted LangSmith instance.

Setup:
    pip install langsmith

Usage:
    export LANGSMITH_ENDPOINT="https://<your-langsmith-host>"
    export LANGSMITH_API_KEY="lsv2_pt_..."
    export LANGSMITH_PROJECT="default"   # an existing project/session name
    python test_trace_traceable.py

After running, check the LangSmith UI project named by LANGSMITH_PROJECT for
a new trace named "manual-traceable-smoke-test".
"""

import os
import time

os.environ.setdefault("LANGSMITH_TRACING", "true")

from langsmith import traceable


@traceable(name="manual-traceable-smoke-test", run_type="chain")
def explain(question: str) -> str:
    time.sleep(0.2)
    return f"Answer to: {question}"


def main() -> None:
    required = ["LANGSMITH_ENDPOINT", "LANGSMITH_API_KEY", "LANGSMITH_PROJECT"]
    missing = [v for v in required if not os.environ.get(v)]
    if missing:
        raise SystemExit(f"Missing required env var(s): {', '.join(missing)}")

    result = explain("hello from traceable")
    print(f"Result: {result}")

    # Give the SDK's background tracing thread time to flush before exit.
    time.sleep(3)

    print(
        f"Done. Check project '{os.environ['LANGSMITH_PROJECT']}' "
        f"at {os.environ['LANGSMITH_ENDPOINT']}"
    )


if __name__ == "__main__":
    main()
