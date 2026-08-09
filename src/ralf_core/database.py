from __future__ import annotations

from contextlib import contextmanager

import psycopg

from .config import DatabaseConfig


class Database:
    def __init__(self, config: DatabaseConfig):
        self.config = config

    @contextmanager
    def connect(self):
        password = self.config.password_file.read_text(encoding="ascii")
        if not password or any(character.isspace() for character in password):
            raise RuntimeError("invalid database credential")
        connection = psycopg.connect(
            host=self.config.host,
            port=self.config.port,
            dbname=self.config.name,
            user=self.config.user,
            password=password,
            sslmode=self.config.sslmode,
            connect_timeout=self.config.connect_timeout_seconds,
        )
        try:
            yield connection
        finally:
            connection.close()

    def ready(self) -> bool:
        try:
            with self.connect() as connection, connection.cursor() as cursor:
                cursor.execute("SELECT 1")
                return cursor.fetchone() == (1,)
        except Exception:
            return False
