from __future__ import annotations

import json
import re
import urllib.error
import urllib.request
from pathlib import Path

from .config import ModelConfig


class ModelError(RuntimeError):
    pass


_THINK_BLOCK = re.compile(r"<think>.*?</think>", re.IGNORECASE | re.DOTALL)
_OPEN_THINK = re.compile(r"<think>.*$", re.IGNORECASE | re.DOTALL)
_CLOSE_THINK = re.compile(r"</think>", re.IGNORECASE)


def visible_answer(value: str) -> str:
    filtered = _THINK_BLOCK.sub("", value)
    filtered = _OPEN_THINK.sub("", filtered)
    filtered = _CLOSE_THINK.sub("", filtered).strip()
    if not filtered:
        raise ModelError("model returned no visible answer")
    if len(filtered) > 65_536:
        raise ModelError("model answer exceeds limit")
    return filtered


class ModelClient:
    def __init__(self, config: ModelConfig):
        self.config = config

    def health(self) -> bool:
        try:
            request = urllib.request.Request(self._health_url(), headers=self._headers())
            with urllib.request.urlopen(request, timeout=10) as response:
                return response.status == 200
        except (OSError, UnicodeError, ValueError, urllib.error.URLError):
            return False

    def complete(self, system_prompt: str, messages: list[dict[str, str]]) -> str:
        request_payload = {
            "model": self.config.model,
            "messages": [{"role": "system", "content": system_prompt}, *messages],
            "max_tokens": self.config.max_tokens,
            "temperature": self.config.temperature,
            "top_p": self.config.top_p,
            "stream": False,
        }
        if self.config.top_k is not None:
            request_payload["top_k"] = self.config.top_k
        if self.config.min_p is not None:
            request_payload["min_p"] = self.config.min_p
        if self.config.thinking is not None:
            request_payload["chat_template_kwargs"] = {
                "enable_thinking": self.config.thinking,
            }
        payload = json.dumps(request_payload).encode("utf-8")
        request = urllib.request.Request(
            self._chat_url(),
            data=payload,
            headers=self._headers(content_type=True),
            method="POST",
        )
        try:
            with urllib.request.urlopen(request, timeout=self.config.timeout_seconds) as response:
                if response.status != 200:
                    raise ModelError("model request failed")
                body = response.read(1_048_577)
        except (OSError, urllib.error.URLError, TimeoutError) as error:
            raise ModelError("model request failed") from error
        if len(body) > 1_048_576:
            raise ModelError("model response exceeds limit")
        try:
            decoded = json.loads(body)
            choices = decoded["choices"]
            if len(choices) != 1:
                raise ValueError
            message = choices[0]["message"]
            if message.get("tool_calls"):
                raise ValueError
            content = message["content"]
            if not isinstance(content, str):
                raise ValueError
        except (KeyError, TypeError, ValueError, json.JSONDecodeError) as error:
            raise ModelError("invalid model response") from error
        return visible_answer(content)

    def _chat_url(self) -> str:
        suffix = "/chat/completions" if self.config.base_url.endswith("/v1") else "/v1/chat/completions"
        return self.config.base_url + suffix

    def _health_url(self) -> str:
        base_url = self.config.base_url[:-3] if self.config.base_url.endswith("/v1") else self.config.base_url
        return base_url + "/health"

    def _headers(self, *, content_type: bool = False) -> dict[str, str]:
        headers = {"Content-Type": "application/json"} if content_type else {}
        if self.config.api_key_file is not None:
            key = _read_api_key(self.config.api_key_file)
            headers["Authorization"] = f"Bearer {key}"
        return headers


def _read_api_key(path: Path) -> str:
    value = path.read_text(encoding="ascii").strip()
    if not value or any(character.isspace() for character in value):
        raise ValueError("invalid model API key file")
    return value
