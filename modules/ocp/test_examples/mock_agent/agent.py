"""
Minimal LangGraph agent with a mocked LLM node, for validating the
langgraph dev -> LangSmith tracing pipeline end-to-end without needing a
real LLM provider or the auth proxy. SSL verification for this cluster's
self-signed cert is handled by sitecustomize.py (see PYTHONPATH in how
langgraph dev is launched), not here.
"""

from typing import TypedDict

from langgraph.graph import END, START, StateGraph


class State(TypedDict):
    question: str
    answer: str


def mock_llm(question: str) -> str:
    return (
        f"[MOCK RESPONSE] I received your question: {question!r}. "
        "This is a canned answer for testing tracing, not a real LLM call."
    )


def explain(state: State) -> State:
    return {"question": state["question"], "answer": mock_llm(state["question"])}


graph_builder = StateGraph(State)
graph_builder.add_node("explain", explain)
graph_builder.add_edge(START, "explain")
graph_builder.add_edge("explain", END)
graph = graph_builder.compile()
