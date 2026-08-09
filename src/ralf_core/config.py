from __future__ import annotations

import os
import tomllib
from dataclasses import dataclass
from pathlib import Path


@dataclass(frozen=True)
class DatabaseConfig:
    host: str
    port: int
    name: str
    user: str
    password_file: Path
    sslmode: str
    connect_timeout_seconds: int


@dataclass(frozen=True)
class ModelConfig:
    base_url: str
    model: str
    timeout_seconds: int
    max_tokens: int
    temperature: float
    top_p: float
    provider: str = "openai_compatible"
    api_key_file: Path | None = None
    top_k: int | None = None
    min_p: float | None = None
    thinking: bool | None = None


@dataclass(frozen=True)
class ConversationConfig:
    max_history_messages: int
    max_history_characters: int


@dataclass(frozen=True)
class WebConfig:
    host: str
    port: int


@dataclass(frozen=True)
class Config:
    database: DatabaseConfig
    model: ModelConfig
    conversation: ConversationConfig
    web: WebConfig
    system_prompt: str


def load_config(path: str | Path | None = None) -> Config:
    config_path = Path(path or os.environ.get("RALF_CORE_CONFIG", "/etc/ralf/core/config.toml"))
    with config_path.open("rb") as handle:
        raw = tomllib.load(handle)
    if raw.get("schema_version") != 1:
        raise ValueError("unsupported configuration schema")
    database = raw["database"]
    model = raw["model"]
    conversation = raw["conversation"]
    web = raw["web"]
    prompt_path = config_path.with_name("system-prompt.txt")
    prompt = prompt_path.read_text(encoding="utf-8").strip()
    if not prompt:
        raise ValueError("system prompt is empty")
    return Config(
        database=DatabaseConfig(
            host=database["host"], port=int(database["port"]), name=database["name"],
            user=database["user"], password_file=Path(database["password_file"]),
            sslmode=database["sslmode"], connect_timeout_seconds=int(database["connect_timeout_seconds"]),
        ),
        model=ModelConfig(
            base_url=model["base_url"].rstrip("/"), model=model["model"],
            timeout_seconds=int(model["timeout_seconds"]), max_tokens=int(model["max_tokens"]),
            temperature=float(model["temperature"]), top_p=float(model["top_p"]),
            provider=model.get("provider", "openai_compatible"),
            api_key_file=Path(model["api_key_file"]) if model.get("api_key_file") else None,
            top_k=int(model["top_k"]) if "top_k" in model else None,
            min_p=float(model["min_p"]) if "min_p" in model else None,
            thinking=bool(model["thinking"]) if "thinking" in model else None,
        ),
        conversation=ConversationConfig(
            max_history_messages=int(conversation["max_history_messages"]),
            max_history_characters=int(conversation["max_history_characters"]),
        ),
        web=WebConfig(host=web["host"], port=int(web["port"])),
        system_prompt=prompt,
    )
