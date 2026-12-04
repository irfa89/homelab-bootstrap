"""FastAPI endpoints: GET /health, POST /ingest, POST /ask.  Docs page: /docs"""

import logging
from contextlib import asynccontextmanager
from functools import lru_cache

from fastapi import FastAPI
from langchain_text_splitters import RecursiveCharacterTextSplitter
from pydantic import BaseModel, Field

from app.graph import build_graph, make_embeddings
from app.settings import get_settings
from app.store import Store

log = logging.getLogger("rag-starter")


def setup_tracing() -> None:
    """Send every LangChain/LangGraph step to MLflow, if MLFLOW_TRACKING_URI is set."""
    s = get_settings()
    if not s.mlflow_tracking_uri:
        return
    try:
        import mlflow

        mlflow.set_tracking_uri(s.mlflow_tracking_uri)
        mlflow.set_experiment("rag-starter")
        mlflow.langchain.autolog()
        log.info("MLflow tracing on: %s", s.mlflow_tracking_uri)
    except Exception as exc:  # tracing must never stop the app
        log.warning("MLflow tracing off: %s", exc)


@asynccontextmanager
async def lifespan(_: FastAPI):
    setup_tracing()
    yield


app = FastAPI(title="rag-starter", lifespan=lifespan)


@lru_cache
def get_store() -> Store:
    s = get_settings()
    return Store(s.database_url, s.embed_dim)


@lru_cache
def get_graph():
    return build_graph(get_settings(), get_store())


def split_text(text: str) -> list[str]:
    s = get_settings()
    splitter = RecursiveCharacterTextSplitter(
        chunk_size=s.chunk_size, chunk_overlap=s.chunk_overlap
    )
    return [c for c in splitter.split_text(text) if c.strip()]


class IngestRequest(BaseModel):
    source: str = Field(examples=["airflow-runbook.md"])
    text: str = Field(min_length=1)


class AskRequest(BaseModel):
    question: str = Field(min_length=1, examples=["How do I rerun a failed Airflow task?"])


@app.get("/health")
def health() -> dict:
    return {"status": "ok"}


@app.post("/ingest")
def ingest(req: IngestRequest) -> dict:
    chunks = split_text(req.text)
    vectors = make_embeddings(get_settings()).embed_documents(chunks)
    stored = get_store().add(req.source, chunks, vectors)
    return {"source": req.source, "chunks": stored}


@app.post("/ask")
def ask(req: AskRequest) -> dict:
    result = get_graph().invoke({"question": req.question})
    return {"answer": result["answer"], "sources": result.get("contexts", [])}
