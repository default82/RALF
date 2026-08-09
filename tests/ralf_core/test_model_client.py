import json
import tempfile
import unittest
from pathlib import Path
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

    @patch("urllib.request.urlopen")
    def test_vllm_authentication_and_sampling_contract(self, urlopen):
        urlopen.return_value = Response(json.dumps({
            "choices": [{"message": {"content": "bereit", "reasoning_content": "ignored"}}],
        }).encode())
        with tempfile.TemporaryDirectory() as directory:
            key_file = Path(directory, "key")
            key_file.write_text("test-key\n", encoding="ascii")
            config = ModelConfig(
                "http://10.10.90.10:8000/v1", "ralf-main", 300, 256, 0.7, 0.8,
                provider="vllm", api_key_file=key_file, top_k=20, min_p=0.0, thinking=False,
            )
            answer = ModelClient(config).complete("prompt", [])
        self.assertEqual(answer, "bereit")
        request = urlopen.call_args.args[0]
        self.assertEqual(request.full_url, "http://10.10.90.10:8000/v1/chat/completions")
        self.assertEqual(request.get_header("Authorization"), "Bearer test-key")
        payload = json.loads(request.data)
        self.assertEqual(payload["top_k"], 20)
        self.assertEqual(payload["min_p"], 0.0)
        self.assertEqual(payload["chat_template_kwargs"], {"enable_thinking": False})

    @patch("urllib.request.urlopen")
    def test_rejects_tool_calls(self, urlopen):
        urlopen.return_value = Response(json.dumps({
            "choices": [{"message": {"content": "ignored", "tool_calls": [{"id": "x"}]}}],
        }).encode())
        with self.assertRaises(ModelError):
            self.client().complete("prompt", [])
