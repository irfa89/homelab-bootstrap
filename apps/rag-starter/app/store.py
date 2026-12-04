"""pgvector storage: one `chunks` table with an HNSW index, plain SQL."""

import numpy as np
import psycopg
from pgvector.psycopg import register_vector


class Store:
    def __init__(self, dsn: str, dim: int):
        self.dsn = dsn
        self.dim = dim
        self._ready = False

    def _connect(self) -> psycopg.Connection:
        conn = psycopg.connect(self.dsn, autocommit=True)
        register_vector(conn)
        return conn

    def ensure_schema(self) -> None:
        if self._ready:
            return
        with psycopg.connect(self.dsn, autocommit=True) as conn:
            # The extension is created by the database setup; this is a no-op when it exists.
            conn.execute("CREATE EXTENSION IF NOT EXISTS vector")
            conn.execute(
                f"""CREATE TABLE IF NOT EXISTS chunks (
                        id         bigserial PRIMARY KEY,
                        source     text NOT NULL,
                        content    text NOT NULL,
                        embedding  vector({self.dim}) NOT NULL,
                        created_at timestamptz NOT NULL DEFAULT now()
                    )"""
            )
            conn.execute(
                "CREATE INDEX IF NOT EXISTS chunks_embedding_hnsw "
                "ON chunks USING hnsw (embedding vector_cosine_ops)"
            )
        self._ready = True

    def add(self, source: str, texts: list[str], vectors: list[list[float]]) -> int:
        self.ensure_schema()
        rows = [
            (source, text, np.asarray(vec, dtype=np.float32))
            for text, vec in zip(texts, vectors, strict=True)
        ]
        with self._connect() as conn, conn.cursor() as cur:
            cur.executemany(
                "INSERT INTO chunks (source, content, embedding) VALUES (%s, %s, %s)", rows
            )
        return len(rows)

    def search(self, vector: list[float], k: int) -> list[dict]:
        self.ensure_schema()
        query = np.asarray(vector, dtype=np.float32)
        with self._connect() as conn:
            rows = conn.execute(
                """SELECT source, content, 1 - (embedding <=> %s) AS score
                   FROM chunks ORDER BY embedding <=> %s LIMIT %s""",
                (query, query, k),
            ).fetchall()
        return [{"source": s, "content": c, "score": round(float(sc), 4)} for s, c, sc in rows]
