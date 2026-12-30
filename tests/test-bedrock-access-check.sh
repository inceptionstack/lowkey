#!/usr/bin/env bash
# tests/test-bedrock-access-check.sh — the model that install.sh asks to see if
# Bedrock answers. It must exist in the region that is asked, or the installer
# says "model access is NOT enabled" to an account that has access.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
INSTALL_SH="${REPO_ROOT}/install.sh"

PASS=0
FAIL=0
pass() { printf '  ✓ %s\n' "$1"; PASS=$((PASS + 1)); }
fail_test() { printf '  ✗ %s\n' "$1"; FAIL=$((FAIL + 1)); }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

{
  sed -n '/^bedrock_region_for() {/,/^}/p' "$INSTALL_SH"
  sed -n '/^check_bedrock_access() {/,/^}/p' "$INSTALL_SH"
} > "${WORK}/functions.sh"

# check REGION → "<model> <region asked> <BEDROCK_ACCESS_OK> <guidance shown?>".
# The aws stub knows the profiles of Claude Sonnet 4.6 that Bedrock really has,
# measured 2026-12-29: us. in the US and Canada, eu. in Europe, global. everywhere.
check() {
  (
    source "${WORK}/functions.sh"
    DIM=""; NC=""; AUTO_YES=true; CODEX_MODEL_REGION=""; guidance=no
    info() { :; }; ok() { :; }; warn() { :; }
    resolve_codex_region() { :; }
    _bedrock_access_guidance() { guidance=yes; }
    aws() {
      [[ "$1 $2" == "bedrock-runtime converse" && "$3" == "--model-id" ]] || return 0
      local model="$4" region="${*: -1}"
      echo "${model} ${region}" > "${WORK}/asked"
      case "${model}@${region}" in
        us.anthropic.claude-sonnet-4-6@us-*|us.anthropic.claude-sonnet-4-6@ca-*) return 0 ;;
        eu.anthropic.claude-sonnet-4-6@eu-*|global.anthropic.claude-sonnet-4-6@*) return 0 ;;
      esac
      echo "An error occurred (ValidationException): The provided model identifier is invalid." >&2
      return 254
    }
    REGION="$1"; DEPLOY_REGION="$1"
    check_bedrock_access >/dev/null
    echo "$(cat "${WORK}/asked") ${BEDROCK_ACCESS_OK} ${guidance}"
  )
}

expect() {  # expect REGION WANT
  local got; got="$(check "$1")"
  if [[ "$got" == "$2" ]]; then pass "$1: $2"; else fail_test "$1: got '${got}', want '$2'"; fi
}

printf '── Bedrock access check: the model asked in each region ──\n'
expect us-east-1      "us.anthropic.claude-sonnet-4-6 us-east-1 true no"
expect us-west-2      "us.anthropic.claude-sonnet-4-6 us-west-2 true no"
expect eu-west-1      "eu.anthropic.claude-sonnet-4-6 eu-west-1 true no"
expect ap-northeast-1 "global.anthropic.claude-sonnet-4-6 ap-northeast-1 true no"
expect ap-southeast-1 "global.anthropic.claude-sonnet-4-6 ap-southeast-1 true no"
expect ap-south-1     "us.anthropic.claude-sonnet-4-6 us-east-1 true no"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
