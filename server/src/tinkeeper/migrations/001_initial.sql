-- Ids are UUIDs as lower-case text, times are ISO 8601 in UTC, dates are YYYY-MM-DD.
-- *_key columns hold the casefolded name, because NOCASE only knows ASCII.

CREATE TABLE users (
    id TEXT PRIMARY KEY,
    name TEXT NOT NULL,
    is_admin INTEGER NOT NULL DEFAULT 0 CHECK (is_admin IN (0, 1)),
    created_at TEXT NOT NULL
) STRICT;

CREATE TABLE identities (
    issuer TEXT NOT NULL,
    subject TEXT NOT NULL,
    user_id TEXT NOT NULL REFERENCES users (id),
    PRIMARY KEY (issuer, subject)
) STRICT;

CREATE TABLE sessions (
    token_hash TEXT PRIMARY KEY,
    user_id TEXT NOT NULL REFERENCES users (id),
    kind TEXT NOT NULL CHECK (kind IN ('web', 'app')),
    created_at TEXT NOT NULL,
    expires_at TEXT NOT NULL
) STRICT;

CREATE TABLE login_codes (
    code_hash TEXT PRIMARY KEY,
    user_id TEXT NOT NULL REFERENCES users (id),
    code_challenge TEXT NOT NULL,
    expires_at TEXT NOT NULL
) STRICT;

CREATE TABLE locations (
    id TEXT PRIMARY KEY,
    name TEXT NOT NULL,
    name_key TEXT NOT NULL UNIQUE
) STRICT;

CREATE TABLE parents (
    id TEXT PRIMARY KEY,
    name TEXT NOT NULL,
    name_key TEXT NOT NULL UNIQUE,
    default_location_id TEXT NOT NULL REFERENCES locations (id),
    asks_for_expiry INTEGER NOT NULL DEFAULT 0 CHECK (asks_for_expiry IN (0, 1)),
    minimum_value REAL CHECK (minimum_value > 0),
    minimum_unit TEXT CHECK (minimum_unit IN ('items', 'g', 'ml')),
    CHECK ((minimum_value IS NULL) = (minimum_unit IS NULL))
) STRICT;

CREATE TABLE products (
    id TEXT PRIMARY KEY,
    parent_id TEXT NOT NULL REFERENCES parents (id),
    created_at TEXT NOT NULL
) STRICT;
CREATE INDEX products_parent ON products (parent_id);

-- The first barcode of a product is the one with the lowest position.
CREATE TABLE barcodes (
    code TEXT PRIMARY KEY,
    product_id TEXT NOT NULL REFERENCES products (id),
    position INTEGER NOT NULL,
    items_per_scan INTEGER NOT NULL DEFAULT 1 CHECK (items_per_scan > 0),
    UNIQUE (product_id, position)
) STRICT;

-- No row: no local edit. A JSON null: deliberately empty.
CREATE TABLE product_edits (
    product_id TEXT NOT NULL REFERENCES products (id),
    field TEXT NOT NULL,
    value TEXT NOT NULL CHECK (json_valid(value)),
    PRIMARY KEY (product_id, field)
) STRICT;

-- Answers of the Open Food Facts API with their original values. No payload: not found.
CREATE TABLE source_records (
    source TEXT NOT NULL,
    code TEXT NOT NULL,
    payload TEXT CHECK (payload IS NULL OR json_valid(payload)),
    fetched_at TEXT NOT NULL,
    PRIMARY KEY (source, code)
) STRICT;

CREATE TABLE lots (
    id TEXT PRIMARY KEY,
    product_id TEXT NOT NULL REFERENCES products (id),
    location_id TEXT NOT NULL REFERENCES locations (id),
    expires_on TEXT,
    count INTEGER NOT NULL CHECK (count >= 0)
) STRICT;
CREATE UNIQUE INDEX lots_identity ON lots (product_id, location_id, ifnull(expires_on, ''));

-- `request` is the request as received, to tell a resent event from a reused id.
CREATE TABLE events (
    seq INTEGER PRIMARY KEY,
    id TEXT NOT NULL UNIQUE,
    type TEXT NOT NULL CHECK (type IN ('add', 'use', 'discard', 'move', 'correct', 'undo')),
    product_id TEXT NOT NULL REFERENCES products (id),
    user_id TEXT NOT NULL REFERENCES users (id),
    undoes TEXT UNIQUE REFERENCES events (id),
    request TEXT NOT NULL CHECK (json_valid(request)),
    created_at TEXT NOT NULL,
    CHECK ((type = 'undo') = (undoes IS NOT NULL))
) STRICT;
CREATE INDEX events_product ON events (product_id, seq);

-- A lot's count is always the sum of its changes. A move has two of them.
CREATE TABLE event_changes (
    event_id TEXT NOT NULL REFERENCES events (id),
    lot_id TEXT NOT NULL REFERENCES lots (id),
    delta INTEGER NOT NULL CHECK (delta <> 0),
    PRIMARY KEY (event_id, lot_id)
) STRICT;

CREATE TABLE inbox (
    id TEXT PRIMARY KEY,
    code TEXT NOT NULL,
    scans INTEGER NOT NULL CHECK (scans > 0),
    location_id TEXT REFERENCES locations (id),
    expires_on TEXT,
    user_id TEXT NOT NULL REFERENCES users (id),
    created_at TEXT NOT NULL,
    event_id TEXT UNIQUE REFERENCES events (id),
    discarded_at TEXT
) STRICT;

INSERT INTO locations (id, name, name_key) VALUES
    ('7b0f0c5e-0c52-4a53-9d5b-3a6f2f8f1a01', 'Pantry', 'pantry'),
    ('7b0f0c5e-0c52-4a53-9d5b-3a6f2f8f1a02', 'Cellar', 'cellar'),
    ('7b0f0c5e-0c52-4a53-9d5b-3a6f2f8f1a03', 'Freezer', 'freezer'),
    ('7b0f0c5e-0c52-4a53-9d5b-3a6f2f8f1a04', 'Fridge', 'fridge');
