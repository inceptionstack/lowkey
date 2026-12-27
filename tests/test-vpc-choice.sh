#!/usr/bin/env bash
# tests/test-vpc-choice.sh — which VPC the installer gives the stack.
# Runs check_existing_deployments() from install.sh against a stubbed `aws`.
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
BOLD=""; NC=""
DEPLOY_REGION="us-east-1"
PACK_NAME="openclaw"
AUTO_YES=true
INSTALL_MODE="simple"
REQUESTED_VPC_ID=""
EXISTING_VPC_ID="stale"; EXISTING_SUBNET_ID="stale"; EXISTING_SUBNET_ID2="stale"
CONFIRM_ANSWER=0            # what a person answers in the wizard: 0 = yes
info() { printf 'INFO %s\n' "$1"; }
ok()   { printf 'OK %s\n' "$1"; }
warn() { printf 'WARN %s\n' "$1"; }
fail() { printf 'FAIL %s\n' "$1"; exit 1; }
confirm() { [[ "$AUTO_YES" == true ]] && return 0; printf 'ASK %s\n' "$1"; return "$CONFIRM_ANSWER"; }
confirm_or_abort() { confirm "$@" || { echo "Aborted."; exit 0; }; }
cleanup_on_interrupt() { exit 130; }
GUM=gum_stub
gum_stub() { head -n 1; }   # a person picks the first VPC offered

# The account, as the stubbed aws sees it.
TAGGED_VPCS=""                    # ids of VPCs tagged loki:managed, in API order
declare -A VPC_STATE=()           # vpc -> available | pending   (absent = not found)
declare -A VPC_STACK=()           # vpc -> owning stack id
declare -A STACK_STATUS=()        # stack id -> status           (absent = unreadable)
declare -A VPC_SUBNETS=()         # vpc -> its public subnets
declare -A SUBNET_AZ=()
declare -A SUBNET_GATEWAY=()      # subnet -> target of its 0.0.0.0/0 route
arg_after() { local want="$1"; shift; while [[ $# -gt 1 ]]; do [[ "$1" == "$want" ]] && { echo "$2"; return; }; shift; done; }
aws() {
  local call="$1 $2" id; shift 2
  case "$call" in
    "ec2 describe-vpcs")
      id=$(arg_after --vpc-ids "$@")
      if [[ -z "$id" ]]; then
        for id in $TAGGED_VPCS; do printf '%s\t%s\tcfn-cli\t%s-vpc\n' "$id" "${WATERMARK:-wm-$id}" "$id"; done
      else
        [[ -n "${VPC_STATE[$id]:-}" ]] || return 254
        printf '%s\t%s\n' "${VPC_STATE[$id]}" "${VPC_STACK[$id]:-None}"
      fi ;;
    "cloudformation describe-stacks")
      id=$(arg_after --stack-name "$@")
      [[ -n "${STACK_STATUS[$id]:-}" ]] || return 254
      echo "${STACK_STATUS[$id]}" ;;
    "ec2 describe-subnets")
      id=$(arg_after --subnet-ids "$@")
      if [[ -n "$id" ]]; then
        echo "${SUBNET_AZ[$id]:-None}"
      else
        id=$(arg_after --filters "$@"); id="${id#Name=vpc-id,Values=}"
        echo "${VPC_SUBNETS[$id]:-}"
      fi ;;
    "ec2 describe-route-tables")
      id=$(arg_after --route-table-ids "$@")
      if [[ -n "$id" ]]; then
        echo "${SUBNET_GATEWAY[${id#rtb-for-}]:-}"
      else
        id=$(arg_after --filters "$@")
        [[ "$id" == Name=association.subnet-id,* ]] && echo "rtb-for-${id#Name=association.subnet-id,Values=}" || echo "None"
      fi ;;
    *) fail "unexpected aws call: $call $*" ;;
  esac
}
STACK_A="arn:aws:cloudformation:us-east-1:123456789012:stack/first-stack/11111111"
STACK_B="arn:aws:cloudformation:us-east-1:123456789012:stack/second-stack/22222222"
# vpc-aaa and vpc-bbb: each owned by a stack, two public subnets in two AZs.
healthy_account() {
  VPC_STATE=([vpc-aaa]=available [vpc-bbb]=available)
  VPC_STACK=([vpc-aaa]="$STACK_A" [vpc-bbb]="$STACK_B")
  STACK_STATUS=(["$STACK_A"]=CREATE_COMPLETE ["$STACK_B"]=CREATE_COMPLETE)
  VPC_SUBNETS=([vpc-aaa]="subnet-a1 subnet-a2" [vpc-bbb]="subnet-b1 subnet-b2")
  SUBNET_AZ=([subnet-a1]=us-east-1a [subnet-a2]=us-east-1b [subnet-b1]=us-east-1a [subnet-b2]=us-east-1b)
  SUBNET_GATEWAY=([subnet-a1]=igw-a [subnet-a2]=igw-a [subnet-b1]=igw-b [subnet-b2]=igw-b)
}
healthy_account
STUBS
for fn in screen_line vpc_unusable_reason subnet_has_igw_route find_vpc_public_subnets check_existing_deployments; do
  sed -n "/^${fn}() {/,/^}/p" "$INSTALL_SH" >> "${TMPDIR}/functions.sh"
done

# run '<scenario setup>' → OUT (everything printed), RC, and the RESULT line.
run() {
  RC=0
  OUT=$(bash -c "source '${TMPDIR}/functions.sh'; $1
    check_existing_deployments
    echo \"RESULT vpc=\${EXISTING_VPC_ID} subnets=\${EXISTING_SUBNET_ID},\${EXISTING_SUBNET_ID2}\"" 2>&1) || RC=$?
  RESULT=$(grep '^RESULT ' <<< "$OUT" || true)
}
NEW_VPC="RESULT vpc= subnets=,"

printf '── headless (-y): never shares a VPC found by tag ──\n'

run 'TAGGED_VPCS=""'
assert_eq "no tagged VPC: new VPC" "$NEW_VPC" "$RESULT"
assert_contains "no tagged VPC: says none found" "No existing Lowkey deployments found" "$OUT"

run 'TAGGED_VPCS="vpc-aaa"'
assert_eq "one healthy tagged VPC: new VPC" "$NEW_VPC" "$RESULT"
assert_contains "one healthy tagged VPC: says it creates a VPC" "Creating a new VPC for this deployment" "$OUT"
assert_not_contains "one healthy tagged VPC: does not say it reuses" "Reusing" "$OUT"

run 'TAGGED_VPCS="vpc-aaa"; WATERMARK=$'"'"'x\\033[2J\e[2Jy\nfake\\033[2J\tz'"'"
assert_contains "a tag cannot send an escape" "vpc-aaa  watermark=x 033[2J [2Jy  method=n/a" "$OUT"
assert_not_contains "a line break in a tag shows no second VPC" "fake" "$OUT"
run 'TAGGED_VPCS="vpc-aaa vpc-bbb"; STACK_STATUS[$STACK_A]=DELETE_IN_PROGRESS'
assert_eq "first tagged VPC's stack is DELETE_IN_PROGRESS: new VPC" "$NEW_VPC" "$RESULT"
assert_not_contains "dying VPC: does not say it reuses" "Reusing" "$OUT"

run 'TAGGED_VPCS="vpc-aaa"; VPC_STATE[vpc-aaa]=pending'
assert_eq "tagged VPC in state pending: new VPC" "$NEW_VPC" "$RESULT"

run 'TAGGED_VPCS="vpc-aaa vpc-bbb"'
assert_eq "two tagged VPCs: new VPC" "$NEW_VPC" "$RESULT"
assert_contains "two tagged VPCs: both are listed" "Found 2 existing" "$OUT"

run 'TAGGED_VPCS="vpc-aaa"; AUTO_YES=false'
assert_eq "simple mode without -y: new VPC, no prompt" "$NEW_VPC" "$RESULT"
assert_not_contains "simple mode without -y: asks nothing" "ASK" "$OUT"

printf '── --vpc-id: reuse the named VPC or stop ──\n'

run 'TAGGED_VPCS="vpc-aaa vpc-bbb"; REQUESTED_VPC_ID=vpc-bbb'
assert_eq "named VPC that is fine: reused" "RESULT vpc=vpc-bbb subnets=subnet-b1," "$RESULT"
assert_contains "named VPC that is fine: the line names it" "Reusing VPC: vpc-bbb  subnet(s): subnet-b1" "$OUT"

run 'REQUESTED_VPC_ID=vpc-bbb; PACK_NAME=kirocrew'
assert_eq "named VPC, kirocrew: two subnets in two AZs" "RESULT vpc=vpc-bbb subnets=subnet-b1,subnet-b2" "$RESULT"

run 'REQUESTED_VPC_ID=vpc-ccc; VPC_STATE[vpc-ccc]=available; VPC_SUBNETS[vpc-ccc]=subnet-c1; SUBNET_GATEWAY[subnet-c1]=igw-c'
assert_eq "named VPC with no owning stack: reused" "RESULT vpc=vpc-ccc subnets=subnet-c1," "$RESULT"

run 'REQUESTED_VPC_ID=vpc-aaa; STACK_STATUS[$STACK_A]=UPDATE_COMPLETE'
assert_eq "named VPC whose stack is UPDATE_COMPLETE: reused" "RESULT vpc=vpc-aaa subnets=subnet-a1," "$RESULT"

expect_stop() {
  local description="$1" setup="$2" needle="$3"
  run "$setup"
  assert_eq "${description}: install stops" "1" "$RC"
  assert_eq "${description}: nothing chosen" "" "$RESULT"
  assert_contains "${description}: says why" "$needle" "$OUT"
}
expect_stop "named VPC whose stack is DELETE_IN_PROGRESS" \
  'REQUESTED_VPC_ID=vpc-aaa; STACK_STATUS[$STACK_A]=DELETE_IN_PROGRESS' \
  "Cannot reuse VPC vpc-aaa: the stack that owns it (first-stack) is DELETE_IN_PROGRESS"
expect_stop "named VPC whose stack is DELETE_FAILED" \
  'REQUESTED_VPC_ID=vpc-aaa; STACK_STATUS[$STACK_A]=DELETE_FAILED' "is DELETE_FAILED"
expect_stop "named VPC whose stack is ROLLBACK_COMPLETE" \
  'REQUESTED_VPC_ID=vpc-aaa; STACK_STATUS[$STACK_A]=ROLLBACK_COMPLETE' "is ROLLBACK_COMPLETE"
expect_stop "named VPC whose stack is still CREATE_IN_PROGRESS" \
  'REQUESTED_VPC_ID=vpc-aaa; STACK_STATUS[$STACK_A]=CREATE_IN_PROGRESS' "is CREATE_IN_PROGRESS"
expect_stop "named VPC whose stack cannot be read" \
  'REQUESTED_VPC_ID=vpc-aaa; unset "STACK_STATUS[$STACK_A]"' "is unreadable"
expect_stop "named VPC in state pending" \
  'REQUESTED_VPC_ID=vpc-aaa; VPC_STATE[vpc-aaa]=pending' "its state is 'pending', not 'available'"
expect_stop "named VPC that does not exist" \
  'REQUESTED_VPC_ID=vpc-fff' "it was not found in us-east-1"
expect_stop "named VPC with no internet route" \
  'REQUESTED_VPC_ID=vpc-aaa; SUBNET_GATEWAY=()' "it lacks a public subnet with an internet gateway route"
expect_stop "named VPC with one AZ, kirocrew" \
  'REQUESTED_VPC_ID=vpc-aaa; PACK_NAME=kirocrew; SUBNET_AZ[subnet-a2]=us-east-1a' "two public subnets in different AZs"

printf '── advanced wizard: offers only usable VPCs ──\n'
WIZARD='AUTO_YES=false; INSTALL_MODE=advanced; '

run "${WIZARD}"'TAGGED_VPCS="vpc-aaa vpc-bbb"; STACK_STATUS[$STACK_A]=DELETE_IN_PROGRESS'
assert_eq "first VPC is dying: the healthy one is reused" "RESULT vpc=vpc-bbb subnets=subnet-b1," "$RESULT"
assert_contains "first VPC is dying: says why it is left out" "vpc-aaa cannot be reused: the stack that owns it (first-stack) is DELETE_IN_PROGRESS" "$OUT"

run "${WIZARD}"'TAGGED_VPCS="vpc-aaa vpc-bbb"'
assert_eq "two healthy VPCs: the picked one is reused" "RESULT vpc=vpc-aaa subnets=subnet-a1," "$RESULT"

run "${WIZARD}"'TAGGED_VPCS="vpc-aaa"; VPC_STATE[vpc-aaa]=pending'
assert_eq "only VPC is pending: new VPC" "$NEW_VPC" "$RESULT"
assert_not_contains "only VPC is pending: reuse is not offered" "Reuse an existing VPC?" "$OUT"

run "${WIZARD}"'TAGGED_VPCS="vpc-aaa"; CONFIRM_ANSWER=1'
assert_eq "person declines reuse: stops at the new-VPC question" "" "$RESULT"
assert_contains "person declines reuse: asked about a new VPC" "Continue with a new deployment (new VPC)?" "$OUT"

run "${WIZARD}"'TAGGED_VPCS="vpc-aaa"; SUBNET_GATEWAY=()'
assert_eq "picked VPC has no internet route: new VPC" "$NEW_VPC" "$RESULT"
assert_contains "picked VPC has no internet route: the line says new VPC" "creating new VPC instead" "$OUT"
assert_not_contains "picked VPC has no internet route: does not say it reuses" "Reusing" "$OUT"

printf '── the --vpc-id flag and the review line ──\n'
assert_contains "--vpc-id is parsed into REQUESTED_VPC_ID" 'REQUESTED_VPC_ID="$2"; shift 2' "$(cat "$INSTALL_SH")"
assert_contains "review shows a new VPC too" 'summary+="VPC           new\n"' "$(cat "$INSTALL_SH")"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
