"""Settings come from environment variables, or from a .env file when you run on the Aurora."""

from functools import lru_cache

from pydantic_settings import BaseSettings, SettingsConfigDict


class Settings(BaseSettings):
    model_config = SettingsConfigDict(env_file=".env", extra="ignore")

    database_url: str = "postgresql://app:app@localhost:5432/app"
    litellm_base_url: str = "https://litellm.tail5d6999.ts.net/v1"
    litellm_api_key: str = "sk-not-set"
    chat_model: str = "local-chat"
    embed_model: str = "embed"
    embed_dim: int = 768  # nomic-embed-text; change only together with a full re-ingest
    mlflow_tracking_uri: str | None = None
    top_k: int = 4
    chunk_size: int = 800
    chunk_overlap: int = 100


@lru_cache
def get_settings() -> Settings:
    return Settings()
