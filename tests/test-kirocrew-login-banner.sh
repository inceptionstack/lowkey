#!/usr/bin/env bash
# tests/test-kirocrew-login-banner.sh — the sign-in reminder that
# packs/kirocrew/resources/shell-profile.sh prints in an interactive shell.
# It is about the Kiro sign-in, so it must not show on a box the pack moved to Claude
# Code or Codex (the harness marker <kirocrew home>/.lowkey-harness).
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PROFILE="${REPO_ROOT}/packs/kirocrew/resources/shell-profile.sh"

PASS=0
FAIL=0
pass() { printf '  ✓ %s\n' "$1"; PASS=$((PASS + 1)); }
fail_test() { printf '  ✗ %s\n' "$1"; FAIL=$((FAIL + 1)); }
shows() { if [[ "$2" == *"kirocrew kas login"* ]]; then pass "$1"; else fail_test "$1 (reminder missing)"; fi; }
silent() { if [[ -z "$2" ]]; then pass "$1"; else fail_test "$1 (printed: $2)"; fi; }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "${WORK}/bin"
printf '#!/bin/sh\nexit 0\n' > "${WORK}/bin/kirocrew"; chmod +x "${WORK}/bin/kirocrew"

# login <home> [VAR=value...] → what the profile prints in an interactive shell
login() {
  local home="$1"; shift
  env -i HOME="$home" PATH="${WORK}/bin:/usr/bin:/bin" "$@" \
    bash --norc --noprofile -i -c 'source "$1"' _ "$PROFILE" 2>/dev/null | tr -d '\r'
}
# box <name> [marker text] → a fresh home, with the pack's harness marker if given
box() {
  local home="${WORK}/$1"; mkdir -p "${home}/.kiro/crew"
  [[ $# -lt 2 ]] || printf '%s\n' "$2" > "${home}/.kiro/crew/.lowkey-harness"
  printf '%s\n' "$home"
}

printf '── boxes on the Kiro agent ──\n'
shows "no marker, not signed in: reminder" "$(login "$(box plain)")"
shows "marker says kiro-cli: reminder" "$(login "$(box kiro kiro-cli)")"
silent "KIRO_API_KEY set: no reminder" "$(login "$(box key)" KIRO_API_KEY=x)"
H="$(box headless)"; : > "${H}/.kiro/env"
silent "headless (~/.kiro/env): no reminder" "$(login "$H")"

printf '── Claude Code and Codex boxes: nothing about a Kiro sign-in ──\n'
silent "marker claude-code: no reminder" "$(login "$(box claude claude-code)")"
silent "marker codex-cli: no reminder" "$(login "$(box codex codex-cli)")"
H="${WORK}/custom"; mkdir -p "${H}/elsewhere"; printf 'claude-code\n' > "${H}/elsewhere/.lowkey-harness"
silent "marker under KIROCREW_HOME: no reminder" "$(login "$H" KIROCREW_HOME="${H}/elsewhere")"

printf '── moved back to the Kiro agent: the pack removed the marker ──\n'
H="$(box back claude-code)"; rm -f "${H}/.kiro/crew/.lowkey-harness"
shows "marker gone: reminder again" "$(login "$H")"

printf '\nPassed: %d  Failed: %d\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
