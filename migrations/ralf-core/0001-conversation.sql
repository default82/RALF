BEGIN;

CREATE TABLE schema_migrations (
    version BIGINT PRIMARY KEY,
    applied_at TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP
);

CREATE TABLE conversations (
    id UUID PRIMARY KEY,
    title TEXT,
    status TEXT NOT NULL CHECK (status IN ('active', 'archived')),
    revision BIGINT NOT NULL DEFAULT 0 CHECK (revision >= 0),
    created_at TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP,
    CHECK (updated_at >= created_at)
);

CREATE TABLE messages (
    id UUID PRIMARY KEY,
    conversation_id UUID NOT NULL REFERENCES conversations(id) ON DELETE CASCADE,
    sequence INTEGER NOT NULL CHECK (sequence > 0),
    role TEXT NOT NULL CHECK (role IN ('user', 'assistant')),
    status TEXT NOT NULL CHECK (status IN ('completed', 'failed')),
    content TEXT NOT NULL,
    error_category TEXT,
    created_at TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP,
    completed_at TIMESTAMPTZ NOT NULL,
    UNIQUE (conversation_id, sequence),
    CHECK (
        (status = 'completed' AND length(btrim(content)) > 0 AND error_category IS NULL)
        OR
        (status = 'failed' AND role = 'assistant' AND error_category IS NOT NULL)
    )
);

CREATE INDEX conversations_list_idx
    ON conversations (updated_at DESC, id);

CREATE INDEX messages_conversation_sequence_idx
    ON messages (conversation_id, sequence);

INSERT INTO schema_migrations (version) VALUES (1);

COMMIT;
