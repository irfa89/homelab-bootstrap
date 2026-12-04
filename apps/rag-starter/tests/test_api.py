"""Tests that need no database and no model, so they run anywhere (and on every push)."""

from fastapi.testclient import TestClient

from app.graph import format_context, strip_thinking
from app.main import app, split_text


def test_health():
    with TestClient(app) as client:
        assert client.get("/health").json() == {"status": "ok"}


def test_split_and_format():
    chunks = split_text("Airflow retries tasks. " * 200)
    assert len(chunks) > 1
    assert all(len(c) <= 800 for c in chunks)
    text = format_context([{"source": "a.md", "content": "hello"}])
    assert text == "[1] (a.md) hello"


def test_strip_thinking():
    assert strip_thinking("<think>hmm</think>\nAnswer [1]") == "Answer [1]"
