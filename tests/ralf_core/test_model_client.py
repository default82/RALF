import json
import unittest
from unittest.mock import patch

from ralf_core.config import ModelConfig
from ralf_core.model_client import ModelClient, ModelError


class Response:
    status = 200

    def __init__(self, payload):
        self.payload = payload

    def __enter__(self):
        return self

    def __exit__(self, *args):
        return False

    def read(self, _limit):
        return self.payload


class ModelClientTests(unittest.TestCase):
    def client(self):
        return ModelClient(ModelConfig("http://127.0.0.1:8081", "model", 300, 256, 0.7, 0.9))

    @patch("urllib.request.urlopen")
    def test_validates_and_filters_answer(self, urlopen):
        urlopen.return_value = Response(json.dumps({"choices": [{"message": {"content": "<think>x</think>bereit"}}]}).encode())
        self.assertEqual(self.client().complete("prompt", [{"role": "user", "content": "hallo"}]), "bereit")
        request = urlopen.call_args.args[0]
        payload = json.loads(request.data)
        self.assertFalse(payload["stream"])
        self.assertEqual(payload["max_tokens"], 256)

    @patch("urllib.request.urlopen")
    def test_rejects_multiple_choices(self, urlopen):
        urlopen.return_value = Response(json.dumps({"choices": [{}, {}]}).encode())
        with self.assertRaises(ModelError):
            self.client().complete("prompt", [])
