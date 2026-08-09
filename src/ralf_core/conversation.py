from __future__ import annotations

import uuid

from .config import ConversationConfig
from .model_client import ModelClient, ModelError
from .repository import ConversationRepository


class ConversationService:
    def __init__(
        self, repository: ConversationRepository, model: ModelClient,
        config: ConversationConfig, system_prompt: str,
    ):
        self.repository = repository
        self.model = model
        self.config = config
        self.system_prompt = system_prompt

    def ask(self, content: str, conversation_id: uuid.UUID | None = None) -> tuple[uuid.UUID, str]:
        content = content.strip()
        if not content:
            raise ValueError("message must not be empty")
        if len(content) > 16_000:
            raise ValueError("message is too long")
        if conversation_id is None:
            conversation_id = self.repository.create_with_user_message(content)
        else:
            self.repository.append_user_message(conversation_id, content)
        history = self._history(conversation_id)
        try:
            answer = self.model.complete(self.system_prompt, history)
        except ModelError:
            self.repository.append_assistant_message(
                conversation_id,
                "Die lokale Modellantwort ist fehlgeschlagen.",
                status="failed",
                error_category="model_unavailable",
            )
            raise
        self.repository.append_assistant_message(conversation_id, answer)
        return conversation_id, answer

    def _history(self, conversation_id: uuid.UUID) -> list[dict[str, str]]:
        messages = self.repository.messages(conversation_id)[-self.config.max_history_messages:]
        selected: list[dict[str, str]] = []
        remaining = self.config.max_history_characters
        for message in reversed(messages):
            if message.status != "completed":
                continue
            content = message.content[-remaining:]
            if not content:
                break
            selected.append({"role": message.role, "content": content})
            remaining -= len(content)
            if remaining <= 0:
                break
        return list(reversed(selected))
