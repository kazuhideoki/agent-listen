BEGIN IMMEDIATE;
CREATE TABLE IF NOT EXISTS drafts (
    id TEXT PRIMARY KEY,
    source TEXT NOT NULL,
    start_ms INTEGER NOT NULL,
    end_ms INTEGER NOT NULL CHECK(end_ms > start_ms),
    status TEXT NOT NULL CHECK(status IN ('ready','empty','pending','failed','silence','deferred','missing')),
    segments TEXT NOT NULL DEFAULT '[]',
    origin TEXT NOT NULL DEFAULT 'native',
    attempts INTEGER NOT NULL DEFAULT 0,
    next_ms INTEGER NOT NULL DEFAULT 0
);
CREATE INDEX IF NOT EXISTS draft_range ON drafts(end_ms,start_ms);
CREATE INDEX IF NOT EXISTS draft_queue ON drafts(status,next_ms);
PRAGMA user_version=1;
COMMIT;
