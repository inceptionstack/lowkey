#!/usr/bin/env bash
# Regression test for uninstall.sh's state bucket cleanup: a failed bucket
# delete must not be reported as "Deleted bucket".
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
UNINSTALL="${UNINSTALL_OVERRIDE:-${ROOT}/uninstall.sh}"
PASS=0
FAIL=0

pass() {
  printf '✓ %s\n' "$1"
  PASS=$((PASS + 1))
}

fail() {
  printf '✗ %s\n' "$1" >&2
  FAIL=$((FAIL + 1))
}

assert_contains() {
  local name="$1" expected="$2" actual="$3"
  if grep -Fq -- "$expected" <<< "$actual"; then
    pass "$name"
  else
    fail "$name (missing: ${expected})"
  fi
}

assert_not_contains() {
  local name="$1" unexpected="$2" actual="$3"
  if grep -Fq -- "$unexpected" <<< "$actual"; then
    fail "$name (unexpected: ${unexpected})"
  else
    pass "$name"
  fi
}

# Source the functions without running uninstall.sh's main entrypoint.
# shellcheck disable=SC1090
source <(sed '$d' "$UNINSTALL")

SCAN_REGION="us-east-1"
ACCOUNT_ID="123456789012"
TARGETS=(0)
WATERMARKS=("target")

# Fake AWS: the bucket exists, but deleting it fails (for example AccessDenied).
aws() {
  local service="$1" operation="$2"
  case "${service}:${operation}" in
    s3api:head-bucket)
      return 0
      ;;
    s3:rb)
      return 1
      ;;
    *)
      printf 'unexpected fake AWS call: %s %s\n' "$service" "$operation" >&2
      return 1
      ;;
  esac
}

# No Terraform state bucket; auto-confirm the cleanup prompt.
resolve_tf_state() {
  _TF_BUCKET=""
  _TF_KEY=""
}
confirm() { return 0; }

output=$(offer_state_cleanup)
assert_contains "failed bucket delete is reported as a failure" "Could not delete target-cfn-templates-123456789012" "$output"
assert_not_contains "failed bucket delete is not reported as deleted" "Deleted bucket: target-cfn-templates-123456789012" "$output"

printf '\nPassed: %d  Failed: %d\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
