BEGIN IMMEDIATE;
CREATE TABLE IF NOT EXISTS chunks (
    id TEXT PRIMARY KEY,
    source TEXT NOT NULL,
    start_ms INTEGER NOT NULL,
    end_ms INTEGER NOT NULL CHECK(end_ms > start_ms),
    file TEXT UNIQUE,
    bytes INTEGER NOT NULL CHECK(bytes >= 0),
    origin TEXT NOT NULL DEFAULT 'native' CHECK(origin IN ('native', 'imported')),
    activity TEXT NOT NULL DEFAULT '[]',
    CHECK((bytes = 0) = (file IS NULL))
);
CREATE INDEX IF NOT EXISTS chunk_range ON chunks(end_ms,start_ms);
PRAGMA user_version=1;
COMMIT;
