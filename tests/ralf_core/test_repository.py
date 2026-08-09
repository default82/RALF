import contextlib
import unittest

from ralf_core.repository import ConversationRepository


class Cursor:
    def __init__(self):
        self.queries = []
        self.last = ""

    def __enter__(self): return self
    def __exit__(self, *args): return False
    def execute(self, query, params=None):
        self.last = query
        self.queries.append((query, params))
    def fetchone(self):
        if "SELECT status" in self.last: return ("active",)
        if "COALESCE" in self.last: return (2,)
        return (1,)


class Connection:
    def __init__(self, cursor): self._cursor = cursor
    def cursor(self): return self._cursor
    def transaction(self): return contextlib.nullcontext()


class FakeDatabase:
    def __init__(self): self.cursor = Cursor()
    @contextlib.contextmanager
    def connect(self): yield Connection(self.cursor)


class RepositoryTests(unittest.TestCase):
    def test_append_locks_conversation_and_increments_revision(self):
        database = FakeDatabase()
        repository = ConversationRepository(database)
        import uuid
        repository.append_user_message(uuid.uuid4(), "Hallo")
        sql = "\n".join(query for query, _ in database.cursor.queries)
        self.assertIn("FOR UPDATE", sql)
        self.assertIn("MAX(sequence)", sql)
        self.assertIn("revision=revision+1", sql)
