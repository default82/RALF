import unittest
import uuid
from datetime import datetime, timezone

from ralf_core.config import ConversationConfig
from ralf_core.conversation import ConversationService
from ralf_core.model_client import ModelError
from ralf_core.repository import Message


class FakeRepository:
    def __init__(self):
        self.id = uuid.uuid4()
        self.items = []

    def create_with_user_message(self, content):
        self._add("user", "completed", content, None)
        return self.id

    def append_user_message(self, conversation_id, content):
        assert conversation_id == self.id
        self._add("user", "completed", content, None)

    def append_assistant_message(self, conversation_id, content, status="completed", error_category=None):
        assert conversation_id == self.id
        self._add("assistant", status, content, error_category)

    def messages(self, conversation_id):
        assert conversation_id == self.id
        return self.items

    def _add(self, role, status, content, error):
        now = datetime.now(timezone.utc)
        self.items.append(Message(uuid.uuid4(), self.id, len(self.items) + 1, role, status, content, error, now, now))


class FakeModel:
    def __init__(self, answer="Hallo"):
        self.answer = answer
        self.messages = None

    def complete(self, prompt, messages):
        self.messages = messages
        if isinstance(self.answer, Exception):
            raise self.answer
        return self.answer


class ConversationTests(unittest.TestCase):
    def service(self, repo, model):
        return ConversationService(repo, model, ConversationConfig(20, 16000), "System")

    def test_new_conversation_stores_user_and_assistant(self):
        repo, model = FakeRepository(), FakeModel("Antwort")
        conversation_id, answer = self.service(repo, model).ask("Hallo")
        self.assertEqual(conversation_id, repo.id)
        self.assertEqual(answer, "Antwort")
        self.assertEqual([item.role for item in repo.items], ["user", "assistant"])

    def test_history_is_bounded_to_twenty_messages(self):
        repo, model = FakeRepository(), FakeModel()
        for index in range(25):
            repo._add("user", "completed", str(index), None)
        self.service(repo, model).ask("neu", repo.id)
        self.assertEqual(len(model.messages), 20)

    def test_model_failure_is_stored_without_raw_response(self):
        repo, model = FakeRepository(), FakeModel(ModelError("raw model detail"))
        with self.assertRaises(ModelError):
            self.service(repo, model).ask("Hallo")
        failed = repo.items[-1]
        self.assertEqual(failed.status, "failed")
        self.assertEqual(failed.error_category, "model_unavailable")
        self.assertNotIn("raw model detail", failed.content)
