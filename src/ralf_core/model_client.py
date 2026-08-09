from __future__ import annotations

import json
import re
import urllib.error
import urllib.request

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
            request = urllib.request.Request(self.config.base_url + "/health")
            with urllib.request.urlopen(request, timeout=10) as response:
                return response.status == 200
        except (OSError, urllib.error.URLError):
            return False

    def complete(self, system_prompt: str, messages: list[dict[str, str]]) -> str:
        payload = json.dumps({
            "model": self.config.model,
            "messages": [{"role": "system", "content": system_prompt}, *messages],
            "max_tokens": self.config.max_tokens,
            "temperature": self.config.temperature,
            "top_p": self.config.top_p,
            "stream": False,
        }).encode("utf-8")
        request = urllib.request.Request(
            self.config.base_url + "/v1/chat/completions",
            data=payload,
            headers={"Content-Type": "application/json"},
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
            content = choices[0]["message"]["content"]
            if not isinstance(content, str):
                raise ValueError
        except (KeyError, TypeError, ValueError, json.JSONDecodeError) as error:
            raise ModelError("invalid model response") from error
        return visible_answer(content)
