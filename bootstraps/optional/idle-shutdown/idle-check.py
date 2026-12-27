#!/usr/bin/env python3
"""idle-check.py — Timestamp parsing, idle detection, state management.

Used by idle-check.sh (systemd timer, every 5 min) to determine whether
the machine should shut down due to user inactivity.

Activity detection: count every role=user message UNLESS it starts with a
known automated prefix. This is a blocklist (not an allowlist) so TUI,
web, Slack, Discord, and any future surface all count automatically.

Customize via env:
  IDLE_EXTRA_AUTOMATED_PREFIXES  comma-separated list of additional prefixes
                                 to treat as automated (not human activity)
"""
import ctypes, sys, json, os, re, shlex, sqlite3, subprocess, time
from datetime import datetime, timezone


class ScanError(Exception):
    """Raised when session directory cannot be read."""
    pass


def parse_ts(ts):
    """Parse ISO 8601 timestamps — handles Z, +00:00, and fractional seconds."""
    if not ts or not isinstance(ts, str):
        return None
    # Normalize Z to +00:00 for fromisoformat compatibility
    normalized = ts.replace('Z', '+00:00') if ts.endswith('Z') else ts
    try:
        dt = datetime.fromisoformat(normalized)
        # Coerce naive datetimes to UTC — prevents TypeError on comparison/subtraction
        if dt.tzinfo is None:
            dt = dt.replace(tzinfo=timezone.utc)
        return dt
    except (ValueError, AttributeError):
        pass
    # Fallback for edge-case formats
    for fmt in ('%Y-%m-%dT%H:%M:%S.%fZ', '%Y-%m-%dT%H:%M:%SZ'):
        try:
            return datetime.strptime(ts, fmt).replace(tzinfo=timezone.utc)
        except ValueError:
            pass
    return None


# Default prefixes that indicate automated/system messages (not real human input).
# Add more via env IDLE_EXTRA_AUTOMATED_PREFIXES="Prefix A,Prefix B".
_DEFAULT_AUTOMATED_PREFIXES = (
    'Read HEARTBEAT.md',
    'System:',
    'Pre-compaction memory flush',
    '[Heartbeat]',
    '[System]',
    '[cron:',
    'Review your automation scratch checklist',
)


def _automated_prefixes():
    """Combine default + env-configured prefixes. Called per-scan (cheap)."""
    extra = os.environ.get('IDLE_EXTRA_AUTOMATED_PREFIXES', '')
    extras = tuple(p.strip() for p in extra.split(',') if p.strip())
    return _DEFAULT_AUTOMATED_PREFIXES + extras


def _is_real_user_message(text):
    """Return True for genuine human activity, False for automated messages.

    Blocklist approach: a message counts as real human activity unless it
    starts with a known automated prefix. This ensures TUI/web/Slack/Discord
    messages — which don't carry Telegram sender_id metadata — still count.

    Inbound messages from chat surfaces often lead with a metadata header
    (e.g. 'Conversation info (untrusted metadata)' JSON block) before the
    actual user text. We strip leading whitespace and the common metadata
    wrapper before matching, so those still count as real activity.
    """
    if not text:
        # A photo or voice note with no words. Automation always has words.
        return True

    # Peel off any leading 'Conversation info ...' / 'Sender ...' metadata blocks
    # before checking for automated prefixes, so real user text underneath them
    # is evaluated rather than the wrapper.
    stripped = text.lstrip()
    for wrapper in ('Conversation info', 'Sender (untrusted'):
        if stripped.startswith(wrapper):
            # Find the user's actual text after the closing fence, if any.
            idx = stripped.find('```\n', stripped.find('```') + 1)
            if idx != -1:
                after = stripped[idx + 4:].lstrip()
                if after:
                    stripped = after
                    break

    for prefix in _automated_prefixes():
        if stripped.startswith(prefix):
            return False
    return True


def _extract_text(obj):
    """Extract ALL text content from a session JSONL message object.

    Concatenates all content parts instead of only inspecting the first one.
    """
    msg = obj.get('message', {})
    content = msg.get('content', []) if isinstance(msg, dict) else []
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        parts = []
        for item in content:
            if isinstance(item, dict):
                t = item.get('text', '')
                if t:
                    parts.append(t)
            elif isinstance(item, str):
                parts.append(item)
        return '\n'.join(parts)
    return ''


def _unpack(data, size):
    """Return a zstd-compressed event as text, or None if it cannot be unpacked.

    Python has no zstd before 3.14. Amazon Linux and Ubuntu have the library,
    because their package managers need it.
    """
    try:
        zstd = ctypes.CDLL('libzstd.so.1')
        zstd.ZSTD_decompress.restype = ctypes.c_size_t
        out = ctypes.create_string_buffer(size)
        done = zstd.ZSTD_decompress(out, ctypes.c_size_t(size), data, ctypes.c_size_t(len(data)))
        return out.raw.decode() if done == size else None
    except (OSError, TypeError, ValueError, AttributeError):
        return None


def _database_activity(db_path):
    """Yield the time (ms) of each sign of use in an agent's session database.

    OpenClaw 2026.12 keeps sessions in SQLite, not in .jsonl files. A sign of use
    is a real user message, or work on the answer to one: a long answer is use too.
    """
    try:
        db = sqlite3.connect(f'file:{db_path}?mode=ro', uri=True, timeout=10)
        try:
            session, answering = None, False
            for session_id, from_user, event_json, packed, size, created_at in db.execute(
                    "SELECT session_id, from_user, CASE WHEN from_user THEN event_json END,"
                    " CASE WHEN from_user THEN event_zstd END, event_utf8_bytes, created_at"
                    " FROM (SELECT *, message_role = 'user' OR (message_role IS NULL"
                    " AND event_json LIKE '%\"role\":\"user\"%') AS from_user FROM transcript_events)"
                    " WHERE from_user OR message_role IN ('assistant', 'toolResult')"
                    " ORDER BY session_id, seq"):
                if session_id != session:
                    session, answering = session_id, False
                if from_user:
                    # Text that cannot be read counts as activity: a wrong guess
                    # keeps the machine on, it never stops one in use.
                    event_json = event_json or _unpack(packed, size)
                    message = json.loads(event_json).get('message') if event_json else None
                    if event_json and (not isinstance(message, dict) or message.get('role') != 'user'):
                        continue
                    # OpenClaw notes who wrote a message. Older rows have no note.
                    source = (message or {}).get('provenance') or {}
                    if source.get('kind') == 'internal_system':
                        # A schedule starts new work. Anything else, like the end of
                        # a background command, belongs to the work before it.
                        if source.get('sourceTool') in ('cron_execution', 'cron'):
                            answering = False
                        continue
                    answering = (message is None or source.get('kind') == 'external_user'
                                 or _is_real_user_message(_extract_text({'message': message})))
                if answering:
                    yield created_at
        finally:
            db.close()
    except (sqlite3.Error, ValueError) as e:
        raise ScanError(f"Cannot read session database {db_path}: {e}")


def _ask_gateway(openclaw_dir, key, timeout):
    """Return the gateway's facts about one live chat, None if the chat is gone.

    Only times and the running flag are used. The reply is never printed.
    """
    unit = os.path.join(os.path.dirname(openclaw_dir), '.config/systemd/user/openclaw-gateway.service')
    with open(unit) as f:
        command = re.search(r'^ExecStart=(.+?) gateway\b', f.read(), re.M).group(1)
    out = subprocess.run(
        shlex.split(command) + ['gateway', 'call', 'sessions.describe', '--admin', '--json',
                                '--params', json.dumps({'key': key})],
        stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=timeout, check=True).stdout
    return json.loads(out)['session']


def _private_chat_ms(openclaw_dir):
    """Return the time (ms) of the last Incognito chat activity, or None.

    Incognito chats live only in the gateway's memory, for at most 24 hours or
    until it restarts. OpenClaw's own databases have no text of them, but do have
    the chat's key and, after each answer, the time of the run. The gateway knows
    about an answer that is still running.
    """
    state_db = os.path.join(openclaw_dir, 'state', 'openclaw.sqlite')
    now = time.time() * 1000
    try:
        db = sqlite3.connect(f'file:{state_db}?mode=ro', uri=True, timeout=10)
        try:
            latest = db.execute(
                "SELECT MAX(t) FROM (SELECT occurred_at AS t FROM audit_events"
                " WHERE kind = 'agent_run' AND session_key LIKE '%:incognito-%'"
                " UNION ALL SELECT occurred_at FROM session_state_events"
                " WHERE kind = 'created' AND session_key LIKE '%:incognito-%')").fetchone()[0]
            live = [row[0] for row in db.execute(
                "SELECT session_key FROM session_state_events"
                " WHERE kind = 'created' AND session_key LIKE '%:incognito-%' AND occurred_at > ?"
                " AND occurred_at >= COALESCE((SELECT MAX(started_at_ms) FROM gateway_boot_lifecycle), 0)"
                " ORDER BY occurred_at DESC", (now - 24 * 3600 * 1000,))]
        finally:
            db.close()
    except sqlite3.Error as e:
        raise ScanError(f"Cannot read {state_db}: {e}")
    # The service stops this check after 30 seconds.
    # shortcut: with many live private chats the time runs out and the machine
    # stays on until they expire; ask for all in one call if OpenClaw adds one.
    deadline = time.monotonic() + 20
    for key in live:
        try:
            chat = _ask_gateway(openclaw_dir, key, max(deadline - time.monotonic(), 0.1))
            if chat is None:
                continue
            if chat['hasActiveRun']:
                return now
            # lastInteractionAt is missing until the first message.
            latest = max(latest, chat.get('lastInteractionAt') or 0, chat['updatedAt'])
        except Exception as e:
            # Its use cannot be seen, so it counts as in use.
            print(f"WARNING: no answer about a private chat ({type(e).__name__}), counting it as in use",
                  file=sys.stderr)
            return now
    return latest


def find_idle_hours(sessions_dir):
    """Find hours since last real user activity.

    Returns (hours_idle, latest_ts_str, file_failures, parse_failures) or
    (None, None, file_failures, parse_failures) if no messages found.
    Raises ScanError if the sessions directory cannot be read.
    Compares parsed datetime objects, not strings (fixes mixed-format sorting).
    """
    # The other agents on the box have chats too: agents/<name>/sessions.
    sessions_dir = os.path.abspath(sessions_dir)
    agents_dir = os.path.dirname(os.path.dirname(sessions_dir))
    paths, databases = [], []
    try:
        dirs = [sessions_dir]
        if os.path.basename(agents_dir) == 'agents':
            dirs += [d for name in sorted(os.listdir(agents_dir))
                     if (d := os.path.join(agents_dir, name, 'sessions')) != sessions_dir]
        for d in dirs:
            db_path = os.path.join(os.path.dirname(d), 'agent', 'openclaw-agent.sqlite')
            has_db = os.path.exists(db_path) and os.path.getsize(db_path) > 0
            if has_db:
                databases.append(db_path)
            if os.path.isdir(d) or (d == sessions_dir and not has_db):
                paths += [os.path.join(d, name) for name in os.listdir(d)]
    except OSError as e:
        raise ScanError(f"Cannot read sessions directory {sessions_dir}: {e}")

    latest_dt = None
    latest_ts = None
    parse_failures = 0
    file_read_failures = 0

    for path in paths:
        fname = os.path.basename(path)
        if not fname.endswith('.jsonl') or '.checkpoint.' in fname:
            continue
        try:
            with open(path, encoding='utf-8', errors='replace') as f:
                for line in f:
                    try:
                        obj = json.loads(line)
                        msg = obj.get('message', {})
                        role = msg.get('role') if isinstance(msg, dict) else obj.get('role')
                        if role != 'user':
                            continue
                        text = _extract_text(obj)
                        if not _is_real_user_message(text):
                            continue
                        ts = obj.get('createdAt') or obj.get('timestamp') or obj.get('ts')
                        if not ts:
                            continue
                        dt = parse_ts(ts)
                        if dt is None:
                            parse_failures += 1
                            continue
                        if latest_dt is None or dt > latest_dt:
                            latest_dt = dt
                            latest_ts = ts
                    except (json.JSONDecodeError, KeyError):
                        pass
        except OSError as e:
            file_read_failures += 1
            print(f"WARNING: Could not read {path}: {e}", file=sys.stderr)

    times = [ms for db_path in databases for ms in _database_activity(db_path)]
    if databases:  # versions without a database have no Incognito chats
        times.append(_private_chat_ms(os.path.dirname(agents_dir)))
    for ms in times:
        if ms is None:
            continue
        dt = datetime.fromtimestamp(ms / 1000, timezone.utc)
        if latest_dt is None or dt > latest_dt:
            latest_dt = dt
            latest_ts = dt.strftime('%Y-%m-%dT%H:%M:%SZ')

    if file_read_failures > 0 and latest_dt is None:
        # Files failed to read AND no activity found — not safe to report NO_MESSAGES
        raise ScanError(
            f"{file_read_failures} session file(s) unreadable and no activity found — "
            f"refusing to report NO_MESSAGES"
        )

    if parse_failures > 0:
        print(f"WARNING: {parse_failures} timestamp(s) could not be parsed", file=sys.stderr)

    if latest_dt is None:
        return None, None, file_read_failures, parse_failures
    hours = (datetime.now(timezone.utc) - latest_dt).total_seconds() / 3600
    return hours, latest_ts, file_read_failures, parse_failures


# --- Legacy functions (kept for backward compat) ---

def latest_user_ts(sessions_dir):
    _, ts, _, _ = find_idle_hours(sessions_dir)
    return ts


def hours_idle(ts_str):
    dt = parse_ts(ts_str)
    if dt is None:
        return None
    return (datetime.now(timezone.utc) - dt).total_seconds() / 3600


def get_state(state_file, key):
    """Read a key from the JSON state file."""
    try:
        with open(state_file) as f:
            return json.load(f).get(key, False)
    except (OSError, json.JSONDecodeError):
        return False


def set_state(state_file, key, value):
    """Write a key to the JSON state file (atomic-ish via tmp + rename)."""
    try:
        with open(state_file) as f:
            data = json.load(f)
    except (OSError, json.JSONDecodeError):
        data = {}
    data[key] = value
    os.makedirs(os.path.dirname(state_file), exist_ok=True)
    tmp = state_file + '.tmp'
    with open(tmp, 'w') as f:
        json.dump(data, f, indent=2)
    os.replace(tmp, state_file)


def get_uptime_hours():
    """Get system uptime in hours from /proc/uptime."""
    try:
        with open('/proc/uptime') as f:
            return float(f.read().split()[0]) / 3600
    except (OSError, ValueError):
        return 999  # assume long uptime if unreadable


# --- CLI interface ---
if __name__ == '__main__':
    if len(sys.argv) < 2:
        print("Usage: idle-check.py <command> [args...]", file=sys.stderr)
        print("Commands: --idle-hours, --latest-ts, --hours-idle, --should-shutdown,", file=sys.stderr)
        print("          --float-gt, --float-lt, --uptime-hours, --get-state, --set-state", file=sys.stderr)
        sys.exit(1)

    cmd = sys.argv[1]

    if cmd == '--idle-hours':
        # Combined: find latest + compute idle hours in one call (preferred)
        try:
            hours, ts, file_fails, parse_fails = find_idle_hours(sys.argv[2])
        except ScanError as e:
            print(f'SCAN_ERROR {e}')
            sys.exit(0)  # exit clean so bash can handle the status
        except Exception as e:
            # Catch-all: any unexpected error = SCAN_ERROR (fail closed)
            print(f'SCAN_ERROR unexpected: {e}')
            sys.exit(0)
        if hours is None:
            print('NO_MESSAGES')
        else:
            print(f'{hours:.4f} {ts} {file_fails} {parse_fails}')

    elif cmd == '--latest-ts':
        try:
            ts = latest_user_ts(sys.argv[2])
        except ScanError:
            print('')
        else:
            print(ts or '')

    elif cmd == '--hours-idle':
        h = hours_idle(sys.argv[2])
        if h is None:
            print('PARSE_ERROR')
            sys.exit(1)
        print(f'{h:.4f}')

    elif cmd == '--should-shutdown':
        print('yes' if float(sys.argv[2]) > float(sys.argv[3]) else 'no')

    elif cmd == '--float-gt':
        # Replace bc: print 'yes' if arg1 > arg2
        print('yes' if float(sys.argv[2]) > float(sys.argv[3]) else 'no')

    elif cmd == '--float-lt':
        # Replace bc: print 'yes' if arg1 < arg2
        print('yes' if float(sys.argv[2]) < float(sys.argv[3]) else 'no')

    elif cmd == '--uptime-hours':
        print(f'{get_uptime_hours():.4f}')

    elif cmd == '--get-state':
        print(str(get_state(sys.argv[2], sys.argv[3])).lower())

    elif cmd == '--set-state':
        val = sys.argv[4]
        parsed = True if val == 'true' else False if val == 'false' else val
        set_state(sys.argv[2], sys.argv[3], parsed)

    else:
        print(f"Unknown command: {cmd}", file=sys.stderr)
        sys.exit(1)
