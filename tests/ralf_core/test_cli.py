import io
import unittest
from contextlib import redirect_stdout
from unittest.mock import patch

from ralf_core import cli


class Database:
    def ready(self): return True


class Repository:
    def count(self): return 0


class Model:
    def health(self): return True


class Service:
    pass


class CliTests(unittest.TestCase):
    @patch("ralf_core.cli._components", return_value=(Database(), Repository(), Model(), Service()))
    def test_status_has_no_secrets(self, _components):
        output = io.StringIO()
        with redirect_stdout(output):
            result = cli.main(["status"])
        self.assertEqual(result, 0)
        self.assertIn("Core 0.2.0 ready", output.getvalue())
        self.assertIn("Conversations 0", output.getvalue())
        self.assertNotIn("password", output.getvalue().lower())
