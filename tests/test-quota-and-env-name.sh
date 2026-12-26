#!/usr/bin/env bash
# tests/test-quota-and-env-name.sh — a headless install never changes the VPC
# quota unasked, and the environment name never collides with another install.
# Runs check_vpc_quota() and pick_env_name() from install.sh with a stubbed `aws`.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
INSTALL_SH="${REPO_ROOT}/install.sh"

PASS=0
FAIL=0
pass() { printf '  ✓ %s\n' "$1"; PASS=$((PASS + 1)); }
fail_test() { printf '  ✗ %s\n' "$1"; FAIL=$((FAIL + 1)); }
assert_eq() {
  local description="$1" expected="$2" actual="$3"
  if [[ "$expected" == "$actual" ]]; then
    pass "$description"
  else
    fail_test "$description (expected: $expected, actual: $actual)"
  fi
}
assert_contains() {
  local description="$1" needle="$2" haystack="$3"
  [[ "$haystack" == *"$needle"* ]] && pass "$description" || fail_test "$description (missing: $needle)"
}
assert_not_contains() {
  local description="$1" needle="$2" haystack="$3"
  [[ "$haystack" != *"$needle"* ]] && pass "$description" || fail_test "$description (unexpected: $needle)"
}

TMPDIR="$(mktemp -d)"
trap 'rm -rf "$TMPDIR"' EXIT
cat > "${TMPDIR}/functions.sh" <<'STUBS'
set -euo pipefail
RED=""; NC=""
DEPLOY_REGION="us-east-1"
AUTO_YES=true
REQUEST_VPC_QUOTA_INCREASE=false
ANSWERS=""                  # what a person answers in the wizard, in order: y or n
info() { printf 'INFO %s\n' "$1"; }
ok()   { printf 'OK %s\n' "$1"; }
warn() { printf 'WARN %s\n' "$1"; }
fail() { printf 'FAIL %s\n' "$1"; exit 1; }
confirm() {
  [[ "$AUTO_YES" == true ]] && return 0
  printf 'ASK %s\n' "$1"
  local answer="${ANSWERS%% *}"; ANSWERS="${ANSWERS#* }"
  [[ "$answer" == y ]]
}
confirm_or_abort() { confirm "$@" || { echo "Aborted."; exit 0; }; }

# The account, as the stubbed aws sees it.
VPCS_USED=3
VPC_LIMIT=5.0
TAGGED_VPCS=2
REQUEST_WORKS=true
TAKEN_STACKS=""             # stack names that exist
STACK_ERROR=""              # when set, describe-stacks fails with this text
SUFFIXES=""                 # when set, the random source gives these, in order
arg_after() { local want="$1"; shift; while [[ $# -gt 1 ]]; do [[ "$1" == "$want" ]] && { echo "$2"; return; }; shift; done; }
aws() {
  local call="$1 $2" name; shift 2
  case "$call" in
    "ec2 describe-vpcs")
      [[ "$*" == *"tag:loki:managed"* ]] && echo "$TAGGED_VPCS" || echo "$VPCS_USED" ;;
    "service-quotas get-service-quota") echo "$VPC_LIMIT" ;;
    "service-quotas request-service-quota-increase")
      echo "request desired=$(arg_after --desired-value "$@")" >> "$CALL_LOG"
      [[ "$REQUEST_WORKS" == true ]] && echo "req-1" || return 254 ;;
    "cloudformation describe-stacks")
      name=$(arg_after --stack-name "$@")
      [[ -z "$STACK_ERROR" ]] || { echo "$STACK_ERROR"; return 254; }
      if [[ " $TAKEN_STACKS " == *" $name "* ]]; then echo "$name"; return 0; fi
      echo "An error occurred (ValidationError) when calling the DescribeStacks operation: Stack with id $name does not exist"
      return 254 ;;
    *) fail "unexpected aws call: $call $*" ;;
  esac
}
# Stand-in for od when a test fixes the suffixes: one per call, the last repeats.
fixed_od() {
  local count; count=$(cat "$SUFFIX_COUNT" 2>/dev/null || echo 0)
  set -- $SUFFIXES
  shift $(( count < $# - 1 ? count : $# - 1 ))
  echo $((count + 1)) > "$SUFFIX_COUNT"
  echo " ${1:0:2} ${1:2:2}"
}
fix_suffixes() { SUFFIXES="$*"; od() { fixed_od; }; }
STUBS
for fn in request_vpc_quota_increase check_vpc_quota env_name_is_free pick_env_name; do
  sed -n "/^${fn}() {/,/^}/p" "$INSTALL_SH" >> "${TMPDIR}/functions.sh"
done
export CALL_LOG="${TMPDIR}/calls" SUFFIX_COUNT="${TMPDIR}/suffix-count"

# run '<scenario setup>' '<function call>' → OUT, RC, REQUESTS (quota requests filed), RESULT
run() {
  RC=0
  : > "$CALL_LOG"
  rm -f "$SUFFIX_COUNT"
  OUT=$(bash -c "source '${TMPDIR}/functions.sh'; $1
    $2
    echo \"RESULT env=\${ENV_NAME:-}\"" 2>&1) || RC=$?
  REQUESTS=$(grep -c '^request ' "$CALL_LOG" || true)
  RESULT=$(grep '^RESULT ' <<< "$OUT" || true)
}
FULL='VPCS_USED=5; '
TIGHT='VPCS_USED=4; '
WIZARD='AUTO_YES=false; '

printf '── VPC quota, headless (-y) ──\n'

run "$FULL" check_vpc_quota
assert_eq "quota full: install stops" "1" "$RC"
assert_eq "quota full: no request filed" "0" "$REQUESTS"
assert_contains "quota full: says what is full" "VPC quota reached: 5/5 VPCs in us-east-1" "$OUT"
assert_contains "quota full: names --vpc-id" "rerun with --vpc-id <vpc-id>" "$OUT"
assert_contains "quota full: names freeing a VPC" "delete one you no longer need" "$OUT"
assert_contains "quota full: names the flag" "rerun with --request-vpc-quota-increase" "$OUT"

run "${FULL}REQUEST_VPC_QUOTA_INCREASE=true" check_vpc_quota
assert_eq "quota full, with the flag: request filed once" "1" "$REQUESTS"
assert_contains "quota full, with the flag: asks for +5" "request desired=10" "$(cat "$CALL_LOG")"
assert_eq "quota full, with the flag: still does not deploy" "1" "$RC"
assert_contains "quota full, with the flag: says to rerun" "Rerun once the increase is approved" "$OUT"

run "${FULL}REQUEST_VPC_QUOTA_INCREASE=true; REQUEST_WORKS=false" check_vpc_quota
assert_eq "quota full, request refused by AWS: install stops" "1" "$RC"
assert_contains "quota full, request refused by AWS: says so" "the increase could not be requested" "$OUT"

run "$TIGHT" check_vpc_quota
assert_eq "one VPC left: install goes on" "0" "$RC"
assert_eq "one VPC left: no request filed" "0" "$REQUESTS"
assert_contains "one VPC left: names the flag" "pass --request-vpc-quota-increase to file one" "$OUT"

run "${TIGHT}REQUEST_VPC_QUOTA_INCREASE=true" check_vpc_quota
assert_eq "one VPC left, with the flag: install goes on" "0" "$RC"
assert_eq "one VPC left, with the flag: request filed once" "1" "$REQUESTS"

run "" check_vpc_quota
assert_eq "quota fine: install goes on" "0" "$RC"
assert_eq "quota fine: no request filed" "0" "$REQUESTS"
assert_contains "quota fine: says how much is used" "VPC quota: 3/5 used (2 remaining)" "$OUT"

printf '── VPC quota, wizard ──\n'

run "${WIZARD}${FULL}ANSWERS='y y '" check_vpc_quota
assert_eq "quota full, person says yes: request filed once" "1" "$REQUESTS"
assert_eq "quota full, person says yes: install goes on" "0" "$RC"
assert_contains "quota full, person says yes: was asked" "ASK Request a VPC quota increase (+5) now?" "$OUT"

run "${WIZARD}${FULL}ANSWERS='n n '" check_vpc_quota
assert_eq "quota full, person says no: no request filed" "0" "$REQUESTS"
assert_contains "quota full, person says no: install is aborted" "Aborted." "$OUT"

run "${WIZARD}${FULL}ANSWERS='n y '" check_vpc_quota
assert_eq "quota full, person says no, then continue: no request filed" "0" "$REQUESTS"
assert_eq "quota full, person says no, then continue: install goes on" "0" "$RC"

run "${WIZARD}${TIGHT}ANSWERS='n '" check_vpc_quota
assert_eq "one VPC left, person says no: no request filed" "0" "$REQUESTS"

run "${WIZARD}${TIGHT}ANSWERS='y '" check_vpc_quota
assert_eq "one VPC left, person says yes: request filed once" "1" "$REQUESTS"

run "${WIZARD}REQUEST_VPC_QUOTA_INCREASE=true" check_vpc_quota
assert_eq "quota fine, flag set: no request filed" "0" "$REQUESTS"

printf '── environment name ──\n'

pick() { bash -c "source '${TMPDIR}/functions.sh'; $1 pick_env_name $2 us-east-1 >/dev/null; echo \$ENV_NAME"; }

name1=$(pick "" kirocrew)
name2=$(pick "" kirocrew)
[[ "$name1" =~ ^kirocrew-3-[0-9a-f]{4}$ ]] && pass "name is <pack>-<count+1>-<4 hex digits> (${name1})" \
  || fail_test "name shape (got: ${name1})"
[[ -n "$name1" && "$name1" != "$name2" ]] && pass "two picks in the same second differ (${name1}, ${name2})" \
  || fail_test "two picks in the same second differ (got: ${name1}, ${name2})"

longest=$(pick "TAGGED_VPCS=998;" claude-code)
[[ ${#longest} -le 24 && "$longest" =~ ^[a-z0-9-]+$ ]] && pass "longest name fits the template (${longest}, ${#longest} of 24 chars)" \
  || fail_test "longest name fits the template (got: ${longest})"

run "fix_suffixes abcd" 'pick_env_name kirocrew us-east-1'
assert_eq "name free: picked" "RESULT env=kirocrew-3-abcd" "$RESULT"
assert_contains "name free: printed" "OK Environment: kirocrew-3-abcd" "$OUT"

run "fix_suffixes abcd 1234; TAKEN_STACKS='kirocrew-3-abcd-stack'" 'pick_env_name kirocrew us-east-1'
assert_eq "name taken by a stack: another is picked" "RESULT env=kirocrew-3-1234" "$RESULT"

run "fix_suffixes abcd 1234; TAKEN_STACKS='kirocrew-3-abcd-edge-stack'" 'pick_env_name kirocrew us-east-1'
assert_eq "name taken by an edge stack: another is picked" "RESULT env=kirocrew-3-1234" "$RESULT"

run "fix_suffixes abcd; TAKEN_STACKS='kirocrew-3-abcd-stack'" 'pick_env_name kirocrew us-east-1'
assert_eq "every name taken: install stops" "1" "$RC"
assert_eq "every name taken: no name set" "" "$RESULT"
assert_contains "every name taken: says so" "Could not find a free environment name" "$OUT"

run "STACK_ERROR='AccessDenied: not allowed'" 'pick_env_name kirocrew us-east-1'
assert_eq "stack check unreadable: install stops" "1" "$RC"
assert_contains "stack check unreadable: shows what AWS said" "AWS said: AccessDenied: not allowed" "$OUT"

run "TAGGED_VPCS=None" 'pick_env_name pi us-east-1'
[[ "$RESULT" =~ ^RESULT\ env=pi-1-[0-9a-f]{4}$ ]] && pass "unreadable deployment count: counts from 1" \
  || fail_test "unreadable deployment count (got: ${RESULT})"

printf '── the flag ──\n'
assert_contains "--request-vpc-quota-increase is parsed" '--request-vpc-quota-increase)  REQUEST_VPC_QUOTA_INCREASE=true; shift ;;' "$(cat "$INSTALL_SH")"
assert_not_contains "the clock is no longer the name suffix" 'date +%s | tail -c 4' "$(cat "$INSTALL_SH")"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
