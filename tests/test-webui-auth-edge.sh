#!/usr/bin/env bash
# tests/test-webui-auth-edge.sh — unit tests for the KiroCrew WebUI sign-in
# edge function (packs/kirocrew/webui-auth-edge/index.js).
#
# Installs the function's locked dependencies into a temp copy, then runs
# tests/webui-auth-edge.test.js with Node's built-in test runner. No AWS calls.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC="$REPO_ROOT/packs/kirocrew/webui-auth-edge"

command -v node >/dev/null 2>&1 || { echo "FAIL: node is required" >&2; exit 1; }
command -v npm >/dev/null 2>&1 || { echo "FAIL: npm is required" >&2; exit 1; }

EDGE_DIR="$(mktemp -d)"
trap 'rm -rf "$EDGE_DIR"' EXIT

cp "$SRC/index.js" "$SRC/package.json" "$SRC/package-lock.json" "$SRC/.npmrc" "$EDGE_DIR/"
(cd "$EDGE_DIR" && npm ci --omit=dev --no-audit --no-fund --loglevel=error)

EDGE_DIR="$EDGE_DIR" node --test "$REPO_ROOT/tests/webui-auth-edge.test.js"
