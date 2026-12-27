#!/usr/bin/env bash
# tests/test-idle-check.sh — Contract tests for idle-check.py activity detection.
#
# Synthetic JSONL fixtures assert that:
#   - Telegram messages (numeric sender_id)          → count as activity
#   - TUI surface messages (no metadata)             → count as activity (blocklist)
#   - Messages prefixed "Read HEARTBEAT.md"          → ignored
#   - Messages prefixed "System:"                    → ignored
#   - Messages prefixed "Pre-compaction memory flush"→ ignored
#   - Mixed: newest real message wins                → correct latest_ts
#
# No AWS required. Run standalone or via CI (discovered by pack-tests.yml).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
PY="$REPO_ROOT/bootstraps/optional/idle-shutdown/idle-check.py"

if [[ ! -f "$PY" ]]; then
  echo "FAIL: idle-check.py not found at $PY" >&2
  exit 1
fi

RED='\033[0;31m'; GREEN='\033[0;32m'; CYAN='\033[0;36m'; BOLD='\033[1m'; NC='\033[0m'
PASS=0; FAIL=0

pass() { printf "${GREEN}  \xE2\x9C\x93${NC} %s\n" "$1"; PASS=$((PASS + 1)); }
fail() { printf "${RED}  \xE2\x9C\x97${NC} %s\n" "$1"; FAIL=$((FAIL + 1)); }

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# --- helpers ---

# mk_msg <timestamp> <text>  -> echoes one JSONL line
mk_msg() {
  local ts="$1"; shift
  local text="$*"
  python3 - "$ts" "$text" <<'PY'
import json, sys
ts, text = sys.argv[1], sys.argv[2]
print(json.dumps({
    "createdAt": ts,
    "message": {"role": "user", "content": [{"type": "text", "text": text}]}
}))
PY
}

# assert_activity <dir> <expected_ts|NO_MESSAGES>
assert_activity() {
  local dir="$1" want="$2" label="$3"
  local out
  out="$(python3 "$PY" --idle-hours "$dir")"
  if [[ "$want" == "NO_MESSAGES" ]]; then
    if [[ "$out" == "NO_MESSAGES" ]]; then pass "$label"; else fail "$label — expected NO_MESSAGES, got: $out"; fi
  else
    # out is: HOURS TIMESTAMP FILE_FAIL PARSE_FAIL
    local got_ts
    got_ts="$(awk '{print $2}' <<<"$out")"
    if [[ "$got_ts" == "$want" ]]; then pass "$label"; else fail "$label — expected $want, got: $got_ts (full: $out)"; fi
  fi
}

printf "${BOLD}${CYAN}idle-check activity detection tests${NC}\n"

# --- 1. Telegram message (numeric sender_id) counts ---
D1="$TMP/t1"; mkdir -p "$D1"
cat > "$D1/sess.jsonl" <<'EOF'
EOF
mk_msg "2026-04-22T10:00:00Z" '{"sender_id":"1775159795"} hey loki' >> "$D1/sess.jsonl"
assert_activity "$D1" "2026-04-22T10:00:00Z" "Telegram message with numeric sender_id counts"

# --- 2. TUI surface (openclaw-tui) with no sender_id counts ---
D2="$TMP/t2"; mkdir -p "$D2"
mk_msg "2026-04-22T11:00:00Z" 'deploy the slats guardian please' > "$D2/sess.jsonl"
assert_activity "$D2" "2026-04-22T11:00:00Z" "TUI / bare-text message counts as real activity"

# --- 3. HEARTBEAT poll does NOT count ---
D3="$TMP/t3"; mkdir -p "$D3"
mk_msg "2026-04-22T12:00:00Z" 'Read HEARTBEAT.md if it exists. Reply HEARTBEAT_OK if idle.' > "$D3/sess.jsonl"
assert_activity "$D3" "NO_MESSAGES" "Heartbeat poll prefix does not count"

# --- 4. System: prefix does NOT count ---
D4="$TMP/t4"; mkdir -p "$D4"
mk_msg "2026-04-22T13:00:00Z" 'System: [2026-04-22] Exec completed (nice-cliff, code 0)' > "$D4/sess.jsonl"
assert_activity "$D4" "NO_MESSAGES" "System: prefix does not count"

# --- 5. Pre-compaction memory flush does NOT count ---
D5="$TMP/t5"; mkdir -p "$D5"
mk_msg "2026-04-22T14:00:00Z" 'Pre-compaction memory flush: save any pending state.' > "$D5/sess.jsonl"
assert_activity "$D5" "NO_MESSAGES" "Pre-compaction memory flush prefix does not count"

# --- 6. Mixed: automated + real, real wins with correct timestamp ---
D6="$TMP/t6"; mkdir -p "$D6"
{
  mk_msg "2026-04-22T09:00:00Z" 'Read HEARTBEAT.md noise'
  mk_msg "2026-04-22T10:00:00Z" 'real user message here'
  mk_msg "2026-04-22T11:00:00Z" 'System: more noise'
} > "$D6/sess.jsonl"
assert_activity "$D6" "2026-04-22T10:00:00Z" "Mixed: real message wins, noise ignored"

# --- 7. IDLE_EXTRA_AUTOMATED_PREFIXES env works ---
D7="$TMP/t7"; mkdir -p "$D7"
mk_msg "2026-04-22T15:00:00Z" '[CustomBotPing] scheduled wake' > "$D7/sess.jsonl"
out="$(IDLE_EXTRA_AUTOMATED_PREFIXES='[CustomBotPing]' python3 "$PY" --idle-hours "$D7")"
if [[ "$out" == "NO_MESSAGES" ]]; then
  pass "Custom prefix via IDLE_EXTRA_AUTOMATED_PREFIXES respected"
else
  fail "Custom prefix via IDLE_EXTRA_AUTOMATED_PREFIXES — got: $out"
fi

# --- 8. Leading 'Conversation info' metadata block does not mask real text ---
D8="$TMP/t8"; mkdir -p "$D8"
TEXT=$'Conversation info (untrusted metadata):\n```json\n{"sender":"Roy"}\n```\n\nbuild me the thing'
mk_msg "2026-04-22T16:00:00Z" "$TEXT" > "$D8/sess.jsonl"
assert_activity "$D8" "2026-04-22T16:00:00Z" "Message wrapped with Conversation info metadata still counts"

# --- 9. OpenClaw 2026.12 keeps sessions in SQLite, with no sessions folder ---
# The layout is <box>/agents/<name>/agent/openclaw-agent.sqlite for each agent,
# and <box>/state/openclaw.sqlite for the gateway.
# mk_db <agent dir> <iso ts> <text, COMPRESSED, PHOTO, or ANSWER, CRON, EXEC, or PERSON>...
mk_db() {
  mkdir -p "$1/agent" "$1/../../state"
  python3 - "$@" <<'PY'
import json, sqlite3, sys
from datetime import datetime
db = sqlite3.connect(sys.argv[1] + "/agent/openclaw-agent.sqlite")
db.execute("CREATE TABLE transcript_events (session_id TEXT, seq INTEGER, event_json TEXT, created_at INTEGER,"
           " message_role TEXT, event_zstd BLOB, event_utf8_bytes INTEGER)")
for seq, (ts, text) in enumerate(zip(sys.argv[2::2], sys.argv[3::2])):
    ms = int(datetime.fromisoformat(ts.replace("Z", "+00:00")).timestamp() * 1000)
    message = {"role": "user", "content": text}
    if text == "PHOTO":  # what 2026.12.18 stores for a photo with no words
        message = {"role": "user", "content": "", "__openclaw": {"media": [{"kind": "image"}]}}
    # OpenClaw's own note of who wrote the message
    if text == "CRON":
        message["provenance"] = {"kind": "internal_system", "sourceTool": "cron_execution"}
    if text == "EXEC":
        message["provenance"] = {"kind": "internal_system", "sourceTool": "exec"}
    if text == "PERSON":
        message = {"role": "user", "content": "System: a person can write this too", "provenance": {"kind": "external_user"}}
    event, packed, size = json.dumps({"message": message}), None, None
    if text == "CRON":  # long texts are stored compressed; this frame holds the text as it is
        size = len(event)
        packed = bytes.fromhex("28b52ffd60") + (size - 256).to_bytes(2, "little") if size > 255 else bytes.fromhex("28b52ffd20") + bytes([size])
        packed += ((size << 3) | 1).to_bytes(3, "little") + event.encode()
        event = None
    if text == "COMPRESSED":  # and one that cannot be unpacked
        event, packed, size = None, b"broken", 99
    db.execute("INSERT INTO transcript_events VALUES ('s', ?, ?, ?, ?, ?, ?)",
               (seq, event, ms, "assistant" if text == "ANSWER" else "user", packed, size))
db.commit()
state = sqlite3.connect(sys.argv[1] + "/../../state/openclaw.sqlite")
state.executescript("""
CREATE TABLE IF NOT EXISTS audit_events (sequence INTEGER PRIMARY KEY AUTOINCREMENT,
  occurred_at INTEGER, kind TEXT, action TEXT, session_key TEXT, run_id TEXT);
CREATE TABLE IF NOT EXISTS session_state_events (kind TEXT, session_key TEXT, occurred_at INTEGER);
CREATE TABLE IF NOT EXISTS gateway_boot_lifecycle (started_at_ms INTEGER);
""")
PY
}
# state <box> <SQL>: change the gateway's database. ms(<minutes ago>) is a time.
state() {
  python3 - "$1" "$2" <<'PY'
import sqlite3, sys, time
db = sqlite3.connect(sys.argv[1] + "/state/openclaw.sqlite")
db.create_function("ms", 1, lambda ago: int((time.time() - ago * 60) * 1000))
db.executescript(sys.argv[2])
PY
}
# assert_idle_minutes <box> <minutes> <label>
assert_idle_minutes() {
  local out; out="$(python3 "$PY" --idle-hours "$1/agents/main/sessions")"
  if awk -v want="$2" '{ m = $1 * 60; exit !($1 ~ /^[0-9.]+$/ && m > want - 1 && m < want + 1) }' <<<"$out"; then
    pass "$3"
  else
    fail "$3 -- expected $2 minutes, got: $out"
  fi
}
OLD=2026-04-22T10:00:00Z
CHAT=agent:main:dashboard:incognito-1

mk_db "$TMP/a9/agents/main" "$OLD" 'hello' 2026-04-22T11:00:00Z '[cron:1 job] tick'
assert_activity "$TMP/a9/agents/main/sessions" "$OLD" "Database: real message counts, automation does not"

mk_db "$TMP/a10/agents/main" "$OLD" 'hello' 2026-04-22T12:00:00Z COMPRESSED
assert_activity "$TMP/a10/agents/main/sessions" "2026-04-22T12:00:00Z" "Database: unreadable text counts as activity"

mk_db "$TMP/a13/agents/main" "$OLD" 'hello' 2026-04-22T12:00:00Z PHOTO
assert_activity "$TMP/a13/agents/main/sessions" "2026-04-22T12:00:00Z" "Database: a photo with no words counts as activity"

mk_db "$TMP/a15/agents/main" "$OLD" 'hello' 2026-04-22T12:00:00Z ANSWER 2026-04-22T13:00:00Z '[cron:1 job] tick' 2026-04-22T13:01:00Z ANSWER
assert_activity "$TMP/a15/agents/main/sessions" "2026-04-22T12:00:00Z" "Database: a long answer counts as activity, an answer to automation does not"

mk_db "$TMP/a16/agents/main" "$OLD" 'hello' 2026-04-22T12:00:00Z CRON 2026-04-22T12:01:00Z ANSWER 2026-04-22T12:02:00Z EXEC 2026-04-22T12:03:00Z ANSWER
assert_activity "$TMP/a16/agents/main/sessions" "$OLD" "Database: a compressed scheduled message does not count, nor does what follows from it"

mk_db "$TMP/a17/agents/main" "$OLD" PERSON 2026-04-22T12:00:00Z EXEC 2026-04-22T12:03:00Z ANSWER
assert_activity "$TMP/a17/agents/main/sessions" "2026-04-22T12:03:00Z" "Database: a background command that a person's work started counts"

mk_db "$TMP/a14/agents/main" "$OLD" 'hello'
mk_db "$TMP/a14/agents/work" 2026-04-22T12:00:00Z 'hello'
assert_activity "$TMP/a14/agents/main/sessions" "2026-04-22T12:00:00Z" "Database: a chat with another agent counts as activity"

mkdir -p "$TMP/a11/agents/main/agent" "$TMP/a11/agents/main/sessions"
echo broken > "$TMP/a11/agents/main/agent/openclaw-agent.sqlite"
out="$(python3 "$PY" --idle-hours "$TMP/a11/agents/main/sessions")"
if [[ "$out" == SCAN_ERROR* ]]; then pass "Broken database: SCAN_ERROR, the machine stays on"; else fail "Broken database — got: $out"; fi

out="$(python3 "$PY" --idle-hours "$TMP/a12/agents/main/sessions")"
if [[ "$out" == SCAN_ERROR* ]]; then pass "No sessions and no database: SCAN_ERROR"; else fail "No sessions, no database — got: $out"; fi

# --- 10. Incognito chats are only in the gateway's memory ---
# gateway <box> <reply, or DOWN>: a stand-in for the openclaw command in the unit
gateway() {
  mkdir -p "$1/../.config/systemd/user"
  printf '#!/bin/sh\n[ "$2 $3" = "call sessions.describe" ] || exit 1\ncat "%s"\n' "$1/reply" > "$1/openclaw"
  chmod +x "$1/openclaw"
  printf '[Service]\nExecStart="%s" gateway --port 3001\n' "$1/openclaw" > "$1/../.config/systemd/user/openclaw-gateway.service"
  rm -f "$1/reply"; [[ "$2" == DOWN ]] || printf '%s' "$2" > "$1/reply"
}
# live <running> <minutes since last use>: the gateway's reply for a chat
live() { python3 -c 'import json,sys,time; t = int((time.time() - 60 * int(sys.argv[2])) * 1000)
print(json.dumps({"session": {"hasActiveRun": sys.argv[1] == "yes", "lastInteractionAt": t, "updatedAt": t}}))' "$@"; }

B="$TMP/b/.openclaw"; mk_db "$B/agents/main" "$OLD" 'hello'
state "$B" "INSERT INTO gateway_boot_lifecycle VALUES (ms(300));
  INSERT INTO session_state_events VALUES ('created', '$CHAT', ms(200)), ('created', 'agent:main:cron:1', ms(1));
  INSERT INTO audit_events (occurred_at, kind, action, session_key) VALUES
    (ms(190), 'agent_run', 'agent.run.finished', '$CHAT'), (ms(1), 'agent_run', 'agent.run.finished', 'agent:main:cron:1')"
gateway "$B" "$(live no 100)"
assert_idle_minutes "$B" 100 "Incognito: idle time starts at the last use, and an automation run does not count"
gateway "$B" "$(live yes 100)"
assert_idle_minutes "$B" 0 "Incognito: an answer that is still running keeps the machine on"
gateway "$B" "{\"session\": {\"hasActiveRun\": false, \"updatedAt\": 1}}"
assert_idle_minutes "$B" 190 "Incognito: a chat without a message yet does not count as in use"
gateway "$B" DOWN
assert_idle_minutes "$B" 0 "Incognito: no answer from the gateway counts as in use"
gateway "$B" 'not json'
assert_idle_minutes "$B" 0 "Incognito: an unknown answer from the gateway counts as in use"
gateway "$B" '{"session": null}'
assert_idle_minutes "$B" 190 "Incognito: a deleted chat counts only up to its last run"
gateway "$B" DOWN; state "$B" "INSERT INTO gateway_boot_lifecycle VALUES (ms(150))"
assert_idle_minutes "$B" 190 "Incognito: a chat that ended with a gateway restart does not keep the machine on"
state "$B" "DELETE FROM gateway_boot_lifecycle; UPDATE session_state_events SET occurred_at = ms(1500)"
assert_idle_minutes "$B" 190 "Incognito: nor does one older than 24 hours, when OpenClaw deletes it"

mk_db "$TMP/b4/agents/main" "$OLD" 'hello'
state "$TMP/b4" "DROP TABLE audit_events"
out="$(python3 "$PY" --idle-hours "$TMP/b4/agents/main/sessions")"
if [[ "$out" == SCAN_ERROR* ]]; then pass "Incognito: a ledger that cannot be read is SCAN_ERROR, the machine stays on"; else fail "Unreadable ledger -- got: $out"; fi

echo
printf "${BOLD}Results:${NC} ${GREEN}${PASS} pass${NC} / ${RED}${FAIL} fail${NC}\n"
[[ $FAIL -eq 0 ]] || exit 1
