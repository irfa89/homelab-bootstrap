"""The RAG graph: retrieve -> generate. Models come from LiteLLM by name only."""

import re
from typing import TypedDict

from langchain_openai import ChatOpenAI, OpenAIEmbeddings
from langgraph.graph import END, START, StateGraph

from app.settings import Settings
from app.store import Store

SYSTEM_PROMPT = (
    "You answer questions using only the numbered context passages. "
    "Cite passages like [1]. If the context does not contain the answer, say you don't know."
)


class RAGState(TypedDict, total=False):
    question: str
    contexts: list[dict]
    answer: str


def make_embeddings(s: Settings) -> OpenAIEmbeddings:
    # check_embedding_ctx_length=False: send plain text, not OpenAI token IDs (needed for Ollama).
    return OpenAIEmbeddings(
        model=s.embed_model,
        base_url=s.litellm_base_url,
        api_key=s.litellm_api_key,
        check_embedding_ctx_length=False,
    )


def make_chat(s: Settings) -> ChatOpenAI:
    return ChatOpenAI(
        model=s.chat_model,
        base_url=s.litellm_base_url,
        api_key=s.litellm_api_key,
        temperature=0,
        timeout=180,
    )


def strip_thinking(text: str) -> str:
    """Remove <think>...</think> blocks that some reasoning models put in their answer."""
    return re.sub(r"<think>.*?</think>", "", text, flags=re.DOTALL).strip()


def format_context(contexts: list[dict]) -> str:
    return "\n\n".join(f"[{i}] ({c['source']}) {c['content']}" for i, c in enumerate(contexts, 1))


def build_graph(s: Settings, store: Store):
    embeddings = make_embeddings(s)
    llm = make_chat(s)

    def retrieve(state: RAGState) -> RAGState:
        vector = embeddings.embed_query(state["question"])
        return {"contexts": store.search(vector, s.top_k)}

    def generate(state: RAGState) -> RAGState:
        contexts = state.get("contexts", [])
        if not contexts:
            return {"answer": "I don't know yet: nothing has been ingested."}
        messages = [
            ("system", SYSTEM_PROMPT),
            ("human", f"Context:\n{format_context(contexts)}\n\nQuestion: {state['question']}"),
        ]
        reply = llm.invoke(messages)
        return {"answer": strip_thinking(str(reply.content))}

    graph = StateGraph(RAGState)
    graph.add_node("retrieve", retrieve)
    graph.add_node("generate", generate)
    graph.add_edge(START, "retrieve")
    graph.add_edge("retrieve", "generate")
    graph.add_edge("generate", END)
    return graph.compile()
