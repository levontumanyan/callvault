#!/usr/bin/env bash
set -euo pipefail

if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]; then
	cat <<'EOF'
Usage: ./scripts/test.sh

Builds callvault and runs isolated end-to-end regression tests against a
temporary NoteStore.sqlite and transcripts.sqlite, verifying:
  - Single-recording and multi-recording Apple Notes (ZPARENTATTACHMENT pairing)
  - Legacy NULL ZPARENTATTACHMENT fallback for single-recording notes
  - Exclusion of deleted notes and deleted attachments
  - Automatic migration of legacy note_id-keyed transcripts by media_uuid
  - Ambiguity error when referencing a multi-recording note by note_id
  - FTS5 search after migration
EOF
	exit 0
fi

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_ROOT"

swift build -c release
BIN="$REPO_ROOT/.build/release/callvault"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

NOTES_DIR="$TMP_DIR/notes"
DATA_DIR="$TMP_DIR/data"
mkdir -p "$NOTES_DIR/Accounts/ACC1/Media" "$DATA_DIR"

create_media() {
	local uuid="$1"
	local filename="$2"
	local dir="$NOTES_DIR/Accounts/ACC1/Media/$uuid/1_SUB"
	mkdir -p "$dir"
	printf 'dummy-audio-%s' "$uuid" > "$dir/$filename"
}

create_media "M4A-101" "Call Recording.m4a"
create_media "MOV-102" "moments_101-audio.MOV"
create_media "M4A-201" "Call Recording.m4a"
create_media "MOV-202" "moments_201-audio.MOV"
create_media "M4A-203" "Call Recording.m4a"
create_media "MOV-204" "moments_203-audio.MOV"
create_media "M4A-205" "Call Recording.m4a"
create_media "M4A-301" "Recording in Phone….m4a"
create_media "MOV-302" "moments_301-audio.MOV"
create_media "M4A-401" "Call Recording.m4a"

sqlite3 "$NOTES_DIR/NoteStore.sqlite" <<'SQL'
CREATE TABLE ZICCLOUDSYNCINGOBJECT (
	Z_PK INTEGER PRIMARY KEY,
	Z_ENT INTEGER,
	ZIDENTIFIER TEXT,
	ZTITLE1 TEXT,
	ZCREATIONDATE REAL,
	ZCREATIONDATE3 REAL,
	ZMODIFICATIONDATE1 REAL,
	ZHOSTAPPLICATIONIDENTIFIER TEXT,
	ZMARKEDFORDELETION INTEGER,
	ZNOTE INTEGER,
	ZMEDIA INTEGER,
	ZPARENTATTACHMENT INTEGER,
	ZFILENAME TEXT
);

-- Note 100: single recording
INSERT INTO ZICCLOUDSYNCINGOBJECT (Z_PK, Z_ENT, ZIDENTIFIER, ZTITLE1, ZCREATIONDATE3, ZMODIFICATIONDATE1, ZHOSTAPPLICATIONIDENTIFIER, ZMARKEDFORDELETION)
VALUES (100, 12, 'NOTE-100', 'Single Call', 780000000.0, 780000100.0, 'com.apple.mobilephone', 0);
INSERT INTO ZICCLOUDSYNCINGOBJECT (Z_PK, Z_ENT, ZIDENTIFIER, ZFILENAME) VALUES (1010, 11, 'M4A-101', 'Call Recording.m4a');
INSERT INTO ZICCLOUDSYNCINGOBJECT (Z_PK, Z_ENT, ZIDENTIFIER, ZFILENAME) VALUES (1020, 11, 'MOV-102', 'moments_101-audio.MOV');
INSERT INTO ZICCLOUDSYNCINGOBJECT (Z_PK, Z_ENT, ZCREATIONDATE, ZMARKEDFORDELETION, ZNOTE, ZMEDIA, ZPARENTATTACHMENT)
VALUES (101, 5, 780000000.0, 0, 100, 1010, NULL);
INSERT INTO ZICCLOUDSYNCINGOBJECT (Z_PK, Z_ENT, ZCREATIONDATE, ZMARKEDFORDELETION, ZNOTE, ZMEDIA, ZPARENTATTACHMENT)
VALUES (102, 5, 780000060.0, 0, 100, 1020, 101);

-- Note 200: two active recordings + one deleted attachment
INSERT INTO ZICCLOUDSYNCINGOBJECT (Z_PK, Z_ENT, ZIDENTIFIER, ZTITLE1, ZCREATIONDATE3, ZMODIFICATIONDATE1, ZHOSTAPPLICATIONIDENTIFIER, ZMARKEDFORDELETION)
VALUES (200, 12, 'NOTE-200', 'Call Recording', 784000000.0, 784001800.0, 'com.apple.mobilephone', 0);
INSERT INTO ZICCLOUDSYNCINGOBJECT (Z_PK, Z_ENT, ZIDENTIFIER, ZFILENAME) VALUES (2010, 11, 'M4A-201', 'Call Recording.m4a');
INSERT INTO ZICCLOUDSYNCINGOBJECT (Z_PK, Z_ENT, ZIDENTIFIER, ZFILENAME) VALUES (2020, 11, 'MOV-202', 'moments_201-audio.MOV');
INSERT INTO ZICCLOUDSYNCINGOBJECT (Z_PK, Z_ENT, ZIDENTIFIER, ZFILENAME) VALUES (2030, 11, 'M4A-203', 'Call Recording.m4a');
INSERT INTO ZICCLOUDSYNCINGOBJECT (Z_PK, Z_ENT, ZIDENTIFIER, ZFILENAME) VALUES (2040, 11, 'MOV-204', 'moments_203-audio.MOV');
INSERT INTO ZICCLOUDSYNCINGOBJECT (Z_PK, Z_ENT, ZIDENTIFIER, ZFILENAME) VALUES (2050, 11, 'M4A-205', 'Call Recording.m4a');
INSERT INTO ZICCLOUDSYNCINGOBJECT (Z_PK, Z_ENT, ZCREATIONDATE, ZMARKEDFORDELETION, ZNOTE, ZMEDIA, ZPARENTATTACHMENT)
VALUES (201, 5, 784000000.0, 0, 200, 2010, NULL);
INSERT INTO ZICCLOUDSYNCINGOBJECT (Z_PK, Z_ENT, ZCREATIONDATE, ZMARKEDFORDELETION, ZNOTE, ZMEDIA, ZPARENTATTACHMENT)
VALUES (202, 5, 784000200.0, 0, 200, 2020, 201);
INSERT INTO ZICCLOUDSYNCINGOBJECT (Z_PK, Z_ENT, ZCREATIONDATE, ZMARKEDFORDELETION, ZNOTE, ZMEDIA, ZPARENTATTACHMENT)
VALUES (203, 5, 784000300.0, 0, 200, 2030, NULL);
INSERT INTO ZICCLOUDSYNCINGOBJECT (Z_PK, Z_ENT, ZCREATIONDATE, ZMARKEDFORDELETION, ZNOTE, ZMEDIA, ZPARENTATTACHMENT)
VALUES (204, 5, 784001800.0, 0, 200, 2040, 203);
INSERT INTO ZICCLOUDSYNCINGOBJECT (Z_PK, Z_ENT, ZCREATIONDATE, ZMARKEDFORDELETION, ZNOTE, ZMEDIA, ZPARENTATTACHMENT)
VALUES (205, 5, 784002000.0, 1, 200, 2050, NULL);

-- Note 300: legacy single recording with NULL ZPARENTATTACHMENT on .MOV
INSERT INTO ZICCLOUDSYNCINGOBJECT (Z_PK, Z_ENT, ZIDENTIFIER, ZTITLE1, ZCREATIONDATE3, ZMODIFICATIONDATE1, ZHOSTAPPLICATIONIDENTIFIER, ZMARKEDFORDELETION)
VALUES (300, 12, 'NOTE-300', 'Legacy Single', 770000000.0, 770000100.0, 'com.apple.mobilephone', 0);
INSERT INTO ZICCLOUDSYNCINGOBJECT (Z_PK, Z_ENT, ZIDENTIFIER, ZFILENAME) VALUES (3010, 11, 'M4A-301', 'Recording in Phone….m4a');
INSERT INTO ZICCLOUDSYNCINGOBJECT (Z_PK, Z_ENT, ZIDENTIFIER, ZFILENAME) VALUES (3020, 11, 'MOV-302', 'moments_301-audio.MOV');
INSERT INTO ZICCLOUDSYNCINGOBJECT (Z_PK, Z_ENT, ZCREATIONDATE, ZMARKEDFORDELETION, ZNOTE, ZMEDIA, ZPARENTATTACHMENT)
VALUES (301, 5, 770000000.0, 0, 300, 3010, NULL);
INSERT INTO ZICCLOUDSYNCINGOBJECT (Z_PK, Z_ENT, ZCREATIONDATE, ZMARKEDFORDELETION, ZNOTE, ZMEDIA, ZPARENTATTACHMENT)
VALUES (302, 5, 770000060.0, 0, 300, 3020, NULL);

-- Note 400: deleted note
INSERT INTO ZICCLOUDSYNCINGOBJECT (Z_PK, Z_ENT, ZIDENTIFIER, ZTITLE1, ZCREATIONDATE3, ZMODIFICATIONDATE1, ZHOSTAPPLICATIONIDENTIFIER, ZMARKEDFORDELETION)
VALUES (400, 12, 'NOTE-400', 'Deleted Call', 785000000.0, 785000100.0, 'com.apple.mobilephone', 1);
INSERT INTO ZICCLOUDSYNCINGOBJECT (Z_PK, Z_ENT, ZIDENTIFIER, ZFILENAME) VALUES (4010, 11, 'M4A-401', 'Call Recording.m4a');
INSERT INTO ZICCLOUDSYNCINGOBJECT (Z_PK, Z_ENT, ZCREATIONDATE, ZMARKEDFORDELETION, ZNOTE, ZMEDIA, ZPARENTATTACHMENT)
VALUES (401, 5, 785000000.0, 0, 400, 4010, NULL);
SQL

# Seed legacy note_id-keyed transcripts for notes 100 and 200 (recording 201 only)
sqlite3 "$DATA_DIR/transcripts.sqlite" <<'SQL'
CREATE TABLE transcripts (
	note_id INTEGER PRIMARY KEY,
	note_uuid TEXT,
	media_uuid TEXT,
	title TEXT,
	date_str TEXT,
	duration REAL,
	transcript TEXT,
	created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP
);
CREATE TABLE transcript_segments (
	note_id INTEGER,
	start_time REAL,
	end_time REAL,
	speaker TEXT,
	text TEXT
);
CREATE VIRTUAL TABLE transcripts_fts USING fts5(note_id UNINDEXED, title, transcript, tokenize='porter unicode61');
CREATE VIRTUAL TABLE transcript_segments_fts USING fts5(note_id UNINDEXED, start_time UNINDEXED, end_time UNINDEXED, speaker UNINDEXED, text, tokenize='porter unicode61');

INSERT INTO transcripts (note_id, note_uuid, media_uuid, title, date_str, duration, transcript)
VALUES (100, 'NOTE-100', 'M4A-101', 'Single Call', '2025-09-19 10:00', 60.0, 'hello legacyalpha world');
INSERT INTO transcript_segments VALUES (100, 1.0, 3.0, 'You', 'hello legacyalpha world');
INSERT INTO transcripts_fts VALUES (100, 'Single Call', 'hello legacyalpha world');
INSERT INTO transcript_segments_fts VALUES (100, 1.0, 3.0, 'You', 'hello legacyalpha world');

INSERT INTO transcripts (note_id, note_uuid, media_uuid, title, date_str, duration, transcript)
VALUES (200, 'NOTE-200', 'M4A-201', 'Call Recording', '2025-11-04 14:18', 200.0, 'first part legacybeta text');
INSERT INTO transcript_segments VALUES (200, 2.0, 5.0, 'Remote', 'first part legacybeta text');
INSERT INTO transcripts_fts VALUES (200, 'Call Recording', 'first part legacybeta text');
INSERT INTO transcript_segments_fts VALUES (200, 2.0, 5.0, 'Remote', 'first part legacybeta text');
SQL

export CALLVAULT_NOTES_DIR="$NOTES_DIR"
export CALLVAULT_DATA_DIR="$DATA_DIR"
export CALLVAULT_CONFIG_DIR="$TMP_DIR/config"
unset CALLVAULT_BACKUP_DIR

LIST_JSON="$("$BIN" list --all --json)"
LIST_JSON="$LIST_JSON" uv run python - <<'PY'
import json, os

rows = json.loads(os.environ["LIST_JSON"])
ids = [r["id"] for r in rows]
assert ids == [203, 201, 101, 301], f"Unexpected recording IDs/order: {ids}"

by_id = {r["id"]: r for r in rows}

# Multi-recording MOV pairing
assert "MOV-204" in by_id[203]["mov_path"], by_id[203]
assert "MOV-202" in by_id[201]["mov_path"], by_id[201]
assert "MOV-102" in by_id[101]["mov_path"], by_id[101]
# Legacy NULL ZPARENTATTACHMENT fallback
assert "MOV-302" in by_id[301]["mov_path"], by_id[301]

# Legacy transcript migration without cross-contamination
assert by_id[101]["is_transcribed"] is True
assert by_id[201]["is_transcribed"] is True
assert by_id[203]["is_transcribed"] is False, "2nd recording in same note must not inherit 1st transcript"
assert by_id[301]["is_transcribed"] is False
print("PASS: list --all --json assertions")
PY

# Legacy note_id lookup on unambiguous single-recording note
READ_100="$("$BIN" read 100 --json)"
READ_100="$READ_100" uv run python - <<'PY'
import json, os

rec = json.loads(os.environ["READ_100"])
assert rec["id"] == 101 and rec["note_id"] == 100
assert len(rec["segments"]) == 1 and "legacyalpha" in rec["segments"][0]["text"]
print("PASS: read legacy note_id 100 -> 101 with migrated segments")
PY

# Ambiguous note_id lookup on multi-recording note must fail cleanly
if "$BIN" read 200 >/dev/null 2>"$TMP_DIR/err.txt"; then
	echo "FAIL: read 200 should have failed as ambiguous" >&2
	exit 1
fi
grep -q "multiple call recordings (203, 201)" "$TMP_DIR/err.txt"
echo "PASS: ambiguous note_id 200 rejected with recording IDs"

# FTS5 search after migration
SEARCH_ALPHA="$("$BIN" search legacyalpha)"
echo "$SEARCH_ALPHA" | grep -q "\[101\]"
SEARCH_BETA="$("$BIN" search legacybeta)"
echo "$SEARCH_BETA" | grep -q "\[201\]"
if echo "$SEARCH_BETA" | grep -q "\[203\]"; then
	echo "FAIL: search legacybeta matched wrong recording 203" >&2
	exit 1
fi
echo "PASS: FTS5 search after migration"

# Persistent config (backup-dir set, read, env override, unset)
test "$("$BIN" config backup-dir)" = "(not set)"
"$BIN" config backup-dir "$TMP_DIR/my backups/callvault" >/dev/null
test "$("$BIN" config backup-dir)" = "$TMP_DIR/my backups/callvault"
grep -Fxq "CALLVAULT_BACKUP_DIR=$TMP_DIR/my backups/callvault" "$CALLVAULT_CONFIG_DIR/config.env"
test "$(CALLVAULT_BACKUP_DIR="$TMP_DIR/override" "$BIN" config backup-dir)" = "$TMP_DIR/override"
"$BIN" config backup-dir --unset >/dev/null
test "$("$BIN" config backup-dir)" = "(not set)"
echo "PASS: config backup-dir persistence, env override, and unset"

# Version flag
test "$("$BIN" --version)" = "$("$BIN" -v)"
"$BIN" --version | grep -Eq '^callvault [0-9]+\.[0-9]+\.[0-9]+$'
echo "PASS: --version / -v output"

echo "ALL TESTS PASSED"
