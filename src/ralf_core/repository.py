from __future__ import annotations

import uuid
from dataclasses import dataclass
from datetime import datetime

from .database import Database


@dataclass(frozen=True)
class Message:
    id: uuid.UUID
    conversation_id: uuid.UUID
    sequence: int
    role: str
    status: str
    content: str
    error_category: str | None
    created_at: datetime
    completed_at: datetime


@dataclass(frozen=True)
class Conversation:
    id: uuid.UUID
    title: str | None
    status: str
    revision: int
    created_at: datetime
    updated_at: datetime
    message_count: int = 0


class ConversationNotFound(LookupError):
    pass


class ConversationRepository:
    def __init__(self, database: Database):
        self.database = database

    def create_with_user_message(self, content: str) -> uuid.UUID:
        conversation_id = uuid.uuid4()
        message_id = uuid.uuid4()
        title = " ".join(content.split())[:80] or None
        with self.database.connect() as connection:
            with connection.transaction(), connection.cursor() as cursor:
                cursor.execute(
                    "INSERT INTO conversations (id,title,status,revision) VALUES (%s,%s,'active',0)",
                    (conversation_id, title),
                )
                cursor.execute("SELECT status FROM conversations WHERE id=%s FOR UPDATE", (conversation_id,))
                cursor.execute(
                    "INSERT INTO messages (id,conversation_id,sequence,role,status,content,completed_at) "
                    "VALUES (%s,%s,1,'user','completed',%s,CURRENT_TIMESTAMP)",
                    (message_id, conversation_id, content),
                )
                cursor.execute(
                    "UPDATE conversations SET revision=revision+1,updated_at=CURRENT_TIMESTAMP WHERE id=%s",
                    (conversation_id,),
                )
        return conversation_id

    def append_user_message(self, conversation_id: uuid.UUID, content: str) -> None:
        self._append(conversation_id, "user", "completed", content, None)

    def append_assistant_message(
        self, conversation_id: uuid.UUID, content: str, status: str = "completed",
        error_category: str | None = None,
    ) -> None:
        self._append(conversation_id, "assistant", status, content, error_category)

    def _append(self, conversation_id, role, status, content, error_category):
        with self.database.connect() as connection:
            with connection.transaction(), connection.cursor() as cursor:
                cursor.execute("SELECT status FROM conversations WHERE id=%s FOR UPDATE", (conversation_id,))
                row = cursor.fetchone()
                if row is None:
                    raise ConversationNotFound(str(conversation_id))
                if row[0] != "active":
                    raise ValueError("conversation is not active")
                cursor.execute("SELECT COALESCE(MAX(sequence),0)+1 FROM messages WHERE conversation_id=%s", (conversation_id,))
                sequence = cursor.fetchone()[0]
                cursor.execute(
                    "INSERT INTO messages (id,conversation_id,sequence,role,status,content,error_category,completed_at) "
                    "VALUES (%s,%s,%s,%s,%s,%s,%s,CURRENT_TIMESTAMP)",
                    (uuid.uuid4(), conversation_id, sequence, role, status, content, error_category),
                )
                cursor.execute(
                    "UPDATE conversations SET revision=revision+1,updated_at=CURRENT_TIMESTAMP WHERE id=%s",
                    (conversation_id,),
                )

    def get(self, conversation_id: uuid.UUID) -> Conversation:
        with self.database.connect() as connection, connection.cursor() as cursor:
            cursor.execute(
                "SELECT c.id,c.title,c.status,c.revision,c.created_at,c.updated_at,count(m.id) "
                "FROM conversations c LEFT JOIN messages m ON m.conversation_id=c.id "
                "WHERE c.id=%s GROUP BY c.id",
                (conversation_id,),
            )
            row = cursor.fetchone()
        if row is None:
            raise ConversationNotFound(str(conversation_id))
        return Conversation(*row)

    def list(self) -> list[Conversation]:
        with self.database.connect() as connection, connection.cursor() as cursor:
            cursor.execute(
                "SELECT c.id,c.title,c.status,c.revision,c.created_at,c.updated_at,count(m.id) "
                "FROM conversations c LEFT JOIN messages m ON m.conversation_id=c.id "
                "GROUP BY c.id ORDER BY c.updated_at DESC,c.id"
            )
            return [Conversation(*row) for row in cursor.fetchall()]

    def messages(self, conversation_id: uuid.UUID) -> list[Message]:
        self.get(conversation_id)
        with self.database.connect() as connection, connection.cursor() as cursor:
            cursor.execute(
                "SELECT id,conversation_id,sequence,role,status,content,error_category,created_at,completed_at "
                "FROM messages WHERE conversation_id=%s ORDER BY sequence",
                (conversation_id,),
            )
            return [Message(*row) for row in cursor.fetchall()]

    def count(self) -> int:
        with self.database.connect() as connection, connection.cursor() as cursor:
            cursor.execute("SELECT count(*) FROM conversations")
            return cursor.fetchone()[0]
