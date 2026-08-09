import unittest

from ralf_core.model_client import ModelError, visible_answer


class ThinkingFilterTests(unittest.TestCase):
    def test_removes_complete_thinking_block(self):
        self.assertEqual(visible_answer("<think>intern</think> Sichtbar"), "Sichtbar")

    def test_removes_unclosed_thinking_tail(self):
        self.assertEqual(visible_answer("Antwort<think>intern"), "Antwort")

    def test_rejects_thinking_only_response(self):
        with self.assertRaises(ModelError):
            visible_answer("<think>intern</think>")
