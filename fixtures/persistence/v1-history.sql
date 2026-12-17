-- Frozen schema from a61543a. See README.md for provenance.
CREATE TABLE profile (
    id TEXT PRIMARY KEY NOT NULL, name TEXT NOT NULL, folder_bookmark BLOB NOT NULL,
    config_json TEXT NOT NULL, index_revision INTEGER NOT NULL DEFAULT 0, created_at INTEGER NOT NULL
);
CREATE TABLE session (
    id TEXT PRIMARY KEY NOT NULL, profile_id TEXT REFERENCES profile(id) ON DELETE SET NULL,
    profile_name TEXT NOT NULL, config_snapshot TEXT NOT NULL,
    state TEXT NOT NULL CHECK (state IN ('starting','active','paused','ending','ended','interrupted')),
    started_at INTEGER NOT NULL, ended_at INTEGER CHECK (ended_at >= started_at),
    consent_confirmed_at INTEGER NOT NULL, auto_enabled INTEGER NOT NULL CHECK (auto_enabled IN (0,1)),
    last_seq INTEGER NOT NULL DEFAULT 0 CHECK (last_seq >= 0),
    deletion_pending INTEGER NOT NULL DEFAULT 0 CHECK (deletion_pending IN (0,1))
);
CREATE UNIQUE INDEX one_open_session ON session((1))
    WHERE state IN ('starting','active','paused','ending');
CREATE INDEX session_profile ON session(profile_id);
CREATE TABLE turn (
    id TEXT PRIMARY KEY NOT NULL, session_id TEXT NOT NULL REFERENCES session(id) ON DELETE CASCADE,
    source TEXT NOT NULL CHECK (source IN ('local','remote')),
    start_ms INTEGER NOT NULL CHECK (start_ms >= 0), end_ms INTEGER NOT NULL CHECK (end_ms >= start_ms),
    eligibility TEXT NOT NULL CHECK (eligibility IN ('eligible','ineligible','incomplete')),
    UNIQUE(session_id,id)
);
CREATE TABLE segment (
    id TEXT PRIMARY KEY NOT NULL, session_id TEXT NOT NULL REFERENCES session(id) ON DELETE CASCADE,
    turn_id TEXT, source TEXT NOT NULL CHECK (source IN ('local','remote')), source_epoch TEXT NOT NULL,
    start_ms INTEGER NOT NULL CHECK (start_ms >= 0), end_ms INTEGER NOT NULL CHECK (end_ms >= start_ms),
    text TEXT NOT NULL, confidence REAL CHECK (confidence BETWEEN 0 AND 1),
    FOREIGN KEY(session_id,turn_id) REFERENCES turn(session_id,id) DEFERRABLE INITIALLY DEFERRED
);
CREATE INDEX segment_timeline ON segment(session_id,start_ms,id);
CREATE INDEX segment_turn ON segment(session_id,turn_id);
CREATE INDEX turn_timeline ON turn(session_id,start_ms,id);
CREATE TABLE audio_gap (
    id TEXT PRIMARY KEY NOT NULL, session_id TEXT NOT NULL REFERENCES session(id) ON DELETE CASCADE,
    source TEXT NOT NULL CHECK (source IN ('local','remote')),
    start_ms INTEGER NOT NULL CHECK (start_ms >= 0), end_ms INTEGER NOT NULL CHECK (end_ms >= start_ms),
    reason TEXT NOT NULL
);
CREATE INDEX gap_timeline ON audio_gap(session_id,start_ms,id);
CREATE TABLE generation (
    id TEXT PRIMARY KEY NOT NULL, session_id TEXT NOT NULL REFERENCES session(id) ON DELETE CASCADE,
    turn_id TEXT, trigger TEXT NOT NULL CHECK (trigger IN ('manual','automatic')),
    question_text TEXT NOT NULL, provider TEXT NOT NULL, model TEXT NOT NULL,
    state TEXT NOT NULL CHECK (state IN ('running','completed','cancelled','failed','interrupted')),
    answer_text TEXT NOT NULL, failure_code TEXT, provenance_json TEXT NOT NULL, usage_json TEXT,
    started_at INTEGER NOT NULL, ended_at INTEGER CHECK (ended_at >= started_at),
    UNIQUE(session_id,id),
    FOREIGN KEY(session_id,turn_id) REFERENCES turn(session_id,id) DEFERRABLE INITIALLY DEFERRED
);
CREATE INDEX generation_timeline ON generation(session_id,started_at,id);
CREATE INDEX generation_turn ON generation(session_id,turn_id);
CREATE UNIQUE INDEX generation_auto_once ON generation(session_id,turn_id) WHERE trigger = 'automatic';
CREATE UNIQUE INDEX generation_one_running ON generation(session_id) WHERE state = 'running';
CREATE TRIGGER turn_clear_references BEFORE DELETE ON turn BEGIN
    UPDATE segment SET turn_id = NULL WHERE session_id = old.session_id AND turn_id = old.id;
    UPDATE generation SET turn_id = NULL WHERE session_id = old.session_id AND turn_id = old.id;
END;
CREATE TABLE attachment (
    id TEXT PRIMARY KEY NOT NULL, session_id TEXT NOT NULL REFERENCES session(id) ON DELETE CASCADE,
    image_path TEXT NOT NULL, preview_path TEXT NOT NULL, ocr_text TEXT NOT NULL, content_hash TEXT NOT NULL,
    state TEXT NOT NULL CHECK (state IN ('review','ready','ready_ocr','missing','deleting')), created_at INTEGER NOT NULL,
    UNIQUE(session_id,id)
);
CREATE INDEX attachment_timeline ON attachment(session_id,created_at,id);
CREATE TABLE generation_attachment (
    session_id TEXT NOT NULL, generation_id TEXT NOT NULL, attachment_id TEXT NOT NULL,
    PRIMARY KEY(generation_id,attachment_id),
    FOREIGN KEY(session_id,generation_id) REFERENCES generation(session_id,id) ON DELETE CASCADE,
    FOREIGN KEY(session_id,attachment_id) REFERENCES attachment(session_id,id) ON DELETE CASCADE
);
CREATE INDEX generation_attachment_attachment ON generation_attachment(session_id,attachment_id);
CREATE TABLE document (
    id TEXT PRIMARY KEY NOT NULL, profile_id TEXT NOT NULL REFERENCES profile(id) ON DELETE CASCADE,
    relative_path TEXT NOT NULL, content_hash TEXT NOT NULL, index_status TEXT NOT NULL,
    updated_at INTEGER NOT NULL, UNIQUE(profile_id,relative_path)
);
CREATE TABLE chunk (
    rowid INTEGER PRIMARY KEY, document_id TEXT NOT NULL REFERENCES document(id) ON DELETE CASCADE,
    ordinal INTEGER NOT NULL CHECK (ordinal >= 0), text TEXT NOT NULL, locator TEXT NOT NULL,
    UNIQUE(document_id,ordinal)
);
CREATE VIRTUAL TABLE chunk_fts USING fts5(text, content=chunk, content_rowid=rowid);
CREATE TRIGGER chunk_insert AFTER INSERT ON chunk BEGIN
    INSERT INTO chunk_fts(rowid,text) VALUES (new.rowid,new.text);
END;
CREATE TRIGGER chunk_delete AFTER DELETE ON chunk BEGIN
    INSERT INTO chunk_fts(chunk_fts,rowid,text) VALUES ('delete',old.rowid,old.text);
END;
CREATE TRIGGER chunk_update AFTER UPDATE ON chunk BEGIN
    INSERT INTO chunk_fts(chunk_fts,rowid,text) VALUES ('delete',old.rowid,old.text);
    INSERT INTO chunk_fts(rowid,text) VALUES (new.rowid,new.text);
END;
CREATE TABLE session_event (
    session_id TEXT NOT NULL REFERENCES session(id) ON DELETE CASCADE, seq INTEGER NOT NULL CHECK (seq > 0),
    type TEXT NOT NULL, body_json TEXT NOT NULL, PRIMARY KEY(session_id,seq)
);
CREATE TABLE command_receipt (
    session_id TEXT NOT NULL REFERENCES session(id) ON DELETE CASCADE, client_grant_id TEXT NOT NULL,
    command_id TEXT NOT NULL, payload_digest TEXT NOT NULL, result_json TEXT NOT NULL,
    PRIMARY KEY(session_id,client_grant_id,command_id)
);

CREATE TABLE grdb_migrations (identifier TEXT NOT NULL PRIMARY KEY);
INSERT INTO grdb_migrations VALUES ('v1');

INSERT INTO session(id,profile_name,config_snapshot,state,started_at,ended_at,consent_confirmed_at,auto_enabled)
VALUES ('00000000-0000-4000-8000-000000000001','Original workspace','{}','ended',1000,4000,1000,0);
INSERT INTO turn VALUES ('00000000-0000-4000-8000-000000000002','00000000-0000-4000-8000-000000000001','remote',200,1200,'eligible');
INSERT INTO segment VALUES ('00000000-0000-4000-8000-000000000003','00000000-0000-4000-8000-000000000001',
'00000000-0000-4000-8000-000000000002','remote','00000000-0000-4000-8000-000000000004',200,1200,'How should retries work?',0.9);
INSERT INTO audio_gap VALUES ('00000000-0000-4000-8000-000000000005','00000000-0000-4000-8000-000000000001','local',300,500,'fixture_route_change');
INSERT INTO generation(id,session_id,turn_id,trigger,question_text,provider,model,state,answer_text,provenance_json,started_at,ended_at)
VALUES ('00000000-0000-4000-8000-000000000006','00000000-0000-4000-8000-000000000001','00000000-0000-4000-8000-000000000002',
'manual','How should retries work?','fixture','fixture','completed','Use capped backoff [source:fixture:0].',
'{"sources":[{"id":"fixture:0","filename":"notes.md","locator":"Retries","digest":"synthetic"}]}',2400,2900);
