import unittest
import uuid
from datetime import datetime, timezone
from pathlib import Path

from ralf_core.app import create_app
from ralf_core.config import Config, ConversationConfig, DatabaseConfig, ModelConfig, WebConfig
from ralf_core.repository import Conversation


class FakeRepository:
    def __init__(self):
        now = datetime.now(timezone.utc)
        self.item = Conversation(uuid.uuid4(), "Test", "active", 0, now, now, 0)
    def list(self): return [self.item]
    def count(self): return 1
    def get(self, conversation_id): return self.item
    def messages(self, conversation_id): return []


class FakeModel:
    def health(self): return True
    def complete(self, prompt, messages): return "Antwort"


class RouteTests(unittest.TestCase):
    def setUp(self):
        config = Config(
            DatabaseConfig("db", 5432, "ralf", "ralf", Path("/none"), "require", 10),
            ModelConfig("http://127.0.0.1:8081", "model", 300, 256, 0.7, 0.9),
            ConversationConfig(20, 16000), WebConfig("127.0.0.1", 8090), "prompt",
        )
        self.app = create_app(config, repository=FakeRepository(), model=FakeModel())
        self.client = self.app.test_client()

    def test_read_routes_and_health(self):
        self.assertEqual(self.client.get("/", headers={"Host": "127.0.0.1:8090"}).status_code, 200)
        health = self.client.get("/healthz", headers={"Host": "127.0.0.1:8090"})
        self.assertEqual(health.status_code, 200)
        self.assertEqual(health.json["core"], "ready")
        self.assertEqual(health.json["version"], "0.2.0")
        self.assertEqual(health.json["model_provider"], "openai_compatible")
        self.assertFalse(health.json["vision_input"])

    def test_non_loopback_host_is_rejected(self):
        self.assertEqual(self.client.get("/", headers={"Host": "ralf.example"}).status_code, 400)

    def test_post_requires_csrf(self):
        self.assertEqual(self.client.post("/conversation/new", headers={"Host": "127.0.0.1:8090"}, data={"message": "x"}).status_code, 400)
