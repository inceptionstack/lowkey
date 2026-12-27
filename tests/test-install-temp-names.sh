#!/usr/bin/env bash
# tests/test-install-temp-names.sh — install.sh writes no file with a fixed or
# guessable name in /tmp. No AWS: only `--help` runs.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0; FAIL=0
check() { if [[ "$2" == "$3" ]]; then echo "  ok: $1"; PASS=$((PASS + 1)); else echo "  FAIL: $1: got '$2', want '$3'"; FAIL=$((FAIL + 1)); fi; }
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT

# A /tmp name in code must come from mktemp. Left out: comments, the --help
# usage text, `cd /tmp`, patterns that only compare, and commands for the box.
fixed=$(grep -nE '/tmp/[A-Za-z._]' "$REPO_ROOT/install.sh" \
  | grep -vE '^[0-9]+:[[:space:]]*#|mktemp|commands=\[' || true)
check "every /tmp name in install.sh comes from mktemp" "$fixed" ""
# macOS mktemp fills in Xs only at the end: a name with a suffix stays as it is.
check "no mktemp name has a suffix after the Xs" "$(grep -nE 'mktemp.*XXX\.' "$REPO_ROOT/install.sh" || true)" ""
# The same for the scripts and the service file that these packs run or install as root.
check "claude-code and kirocrew: no script or service file with a fixed name in /tmp" \
  "$(grep -nE '/tmp/[A-Za-z._-]+\.(sh|service)' "$REPO_ROOT"/packs/{claude-code,kirocrew}/install.sh | grep -vE '^[^:]+:[0-9]+:[[:space:]]*#' || true)" ""

mkdir "$WORK/home" "$WORK/tmp"
# Telemetry is on, so its queue file is made, but nothing listens there.
HOME="$WORK/home" TMPDIR="$WORK/tmp" LOWKEY_TELEMETRY_URL=http://127.0.0.1:9 bash "$REPO_ROOT/install.sh" --help >/dev/null 2>&1
check "the log is in the home folder" "$(head -c 2 "$WORK/home/.lowkey/install.log")" "20"
check "only the user can read the log" "$(ls -l "$WORK/home/.lowkey/install.log" | cut -c1-10)" "-rw-------"

check "no temp file is left behind" "$(ls -A "$WORK/tmp")" ""

# A home folder that cannot be used: the log goes to a random name instead.
: > "$WORK/file"
HOME="$WORK/file" TMPDIR="$WORK/tmp" LOWKEY_TELEMETRY=0 bash "$REPO_ROOT/install.sh" --help >/dev/null 2>&1
check "no usable home folder: a random name is used" "$(ls "$WORK/tmp" | grep -c '^tmp\.')" 1

echo "passed: $PASS, failed: $FAIL"
[[ "$FAIL" -eq 0 ]]
