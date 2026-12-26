#!/usr/bin/env bash
# tests/test-install-gum.sh — install.sh runs a gum download only when it
# matches the pinned checksum. No network: curl is a stub that copies a file.
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
PASS=0; FAIL=0
check() { if [[ "$2" == "$3" ]]; then echo "  ok: $1"; PASS=$((PASS + 1)); else echo "  FAIL: $1: got '$2', want '$3'"; FAIL=$((FAIL + 1)); fi; }

# The functions under test, cut out of install.sh.
sed -n '/^GUM=""/,/^# UI helpers/p' "$REPO_ROOT/install.sh" > "$TMP/gum.sh"

# A release archive whose gum prints a word when it runs.
mkdir -p "$TMP/rel/gum_x"
printf '#!/bin/sh\necho ran\n' > "$TMP/rel/gum_x/gum"
tar czf "$TMP/gum.tar.gz" -C "$TMP/rel" gum_x
good=$( { sha256sum "$TMP/gum.tar.gz" 2>/dev/null || shasum -a 256 "$TMP/gum.tar.gz"; } | cut -d' ' -f1)

# run <home> <expected sha256>: prints what gum prints, or the fail text.
run() {
  HOME="$1" WANT="$2" SRC="$TMP" bash -c '
    set -euo pipefail
    command() { [[ "$*" == "-v gum" ]] && return 1; builtin command "$@"; }
    fail() { echo "failed: $1"; exit 1; }
    curl() { cp "$SRC/gum.tar.gz" "${@: -1}"; }
    source "$SRC/gum.sh"
    gum_sha256() { echo "$WANT"; }
    install_gum
    "$GUM"' 2>&1
}

echo "gum download"
mkdir "$TMP/h1" "$TMP/h2"
check "the right checksum installs and runs gum" "$(run "$TMP/h1" "$good")" "ran"
check "the installed copy is used again without a download" "$(run "$TMP/h1" wrong)" "ran"
out="$(run "$TMP/h2" 0000)"
check "a wrong checksum stops" "${out%%.*}" "failed: The gum download does not match its known checksum"
check "a wrong checksum leaves no gum behind" "$(find "$TMP/h2" -name gum)" ""
check "an unknown platform has no checksum, so it stops" "$(run "$TMP/h2" "" | cut -c1-6)" "failed"

# Every platform that detect_platform can name has a full sha256.
for p in Darwin_arm64 Darwin_x86_64 Linux_arm64 Linux_x86_64; do
  sum="$(bash -c "source '$TMP/gum.sh'; gum_sha256 $p")"
  [[ "$sum" =~ ^[0-9a-f]{64}$ ]] && ok=yes || ok=no
  check "$p has a pinned sha256" "$ok" yes
done

echo "passed: $PASS, failed: $FAIL"
[[ "$FAIL" -eq 0 ]]
