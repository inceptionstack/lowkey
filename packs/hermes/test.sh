#!/usr/bin/env bash
# packs/hermes/test.sh — Unit tests for the Hermes pack
#
# Checks how install.sh fetches the upstream installer, WITHOUT a network
# and without installing Hermes.
#
# Usage: bash packs/hermes/test.sh
# Exit: 0 if all tests pass, 1 otherwise.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INSTALL="${SCRIPT_DIR}/install.sh"

RED='\033[0;31m'
GREEN='\033[0;32m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

PASS=0
FAIL=0

pass() { printf "${GREEN}  ✓${NC} %s\n" "$1"; PASS=$((PASS+1)); }
fail() { printf "${RED}  ✗${NC} %s\n" "$1"; FAIL=$((FAIL+1)); }
header() { printf "\n${BOLD}${CYAN}%s${NC}\n" "$1"; }

# ── Test: the installer script is pinned to the code it installs ──────────────
# A script from upstream's main, run against the pinned checkout, failed every
# install with "No module named 'pm'" once upstream moved on.
header "Test: upstream installer pin"

COMMIT="$(sed -n 's/^HERMES_COMMIT="\([^"]*\)"$/\1/p' "${INSTALL}")"
if [[ "${COMMIT}" =~ ^[0-9a-f]{40}$ ]]; then
  pass "HERMES_COMMIT is a full 40-character commit id"
else
  fail "HERMES_COMMIT is not a full commit id: '${COMMIT}'"
fi

# Every upstream URL the pack downloads from, comments left out.
URLS="$(grep -v '^[[:space:]]*#' "${INSTALL}" | grep -o 'https://raw\.githubusercontent\.com/NousResearch/[^ "]*' || true)"
if [[ -n "${URLS}" ]]; then
  pass "install.sh downloads the upstream installer"
else
  fail "install.sh has no upstream installer URL"
fi

# shellcheck disable=SC2016  # the literal text ${HERMES_COMMIT} is what is looked for
if [[ -n "${URLS}" ]] && ! grep -qv '/hermes-agent/${HERMES_COMMIT}/' <<< "${URLS}"; then
  pass "the installer URL is at \${HERMES_COMMIT}, not a moving branch"
else
  fail "an installer URL is not at \${HERMES_COMMIT}: ${URLS}"
fi

# shellcheck disable=SC2016
if grep -q -- '--commit "${HERMES_COMMIT}"' "${INSTALL}"; then
  pass "the checkout is pinned to the same \${HERMES_COMMIT}"
else
  fail "the checkout is not pinned with --commit \"\${HERMES_COMMIT}\""
fi

# ── Summary ───────────────────────────────────────────────────────────────────
printf "\n  ${GREEN}Passed:${NC} %d  ${RED}Failed:${NC} %d\n\n" "${PASS}" "${FAIL}"
[[ "${FAIL}" -eq 0 ]]
