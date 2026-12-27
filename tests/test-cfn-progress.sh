#!/usr/bin/env bash
# tests/test-cfn-progress.sh — live CloudFormation events while the installer
# waits on `aws cloudformation deploy` (cfn_deploy_with_progress in install.sh).
# Uses a stubbed `aws` that returns scripted describe-stack-events answers.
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
  if [[ "$haystack" == *"$needle"* ]]; then pass "$description"; else fail_test "$description (missing: $needle)"; fi
}
assert_not_contains() {
  local description="$1" needle="$2" haystack="$3"
  if [[ "$haystack" != *"$needle"* ]]; then pass "$description"; else fail_test "$description (unexpected: $needle)"; fi
}

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# ── Stub aws ────────────────────────────────────────────────────────────────
# describe-stack-events: the Nth call answers with $SCEN/poll.N (or the last
#   poll file there is). A file starting with "ERR:" is a failed call.
# deploy: returns $SCEN/deploy.rc once $SCEN/deploy.polls polls were made, so
#   the test does not depend on timing.
mkdir -p "${WORK}/bin"
cat > "${WORK}/bin/aws" <<'STUB'
#!/usr/bin/env bash
case " $* " in
  *" describe-stack-events "*)
    n=$(( $(cat "$SCEN/count" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$SCEN/count"
    f="$SCEN/poll.$n"
    while [[ ! -f "$f" && $n -gt 1 ]]; do n=$((n - 1)); f="$SCEN/poll.$n"; done
    if [[ "$(head -c 4 "$f")" == "ERR:" ]]; then tail -c +5 "$f" >&2; exit 254; fi
    cat "$f" ;;
  *" deploy "*)
    echo "Waiting for stack create/update to complete"
    until [[ $(cat "$SCEN/count" 2>/dev/null || echo 0) -ge $(cat "$SCEN/deploy.polls") ]]; do sleep 0.02; done
    exit "$(cat "$SCEN/deploy.rc")" ;;
esac
STUB
chmod +x "${WORK}/bin/aws"

cat > "${WORK}/functions.sh" <<'STUBS'
set -euo pipefail
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; DIM='\033[2m'; NC='\033[0m'
aws() { command aws "$@"; }
STUBS
sed -n '/^_cfn_print_new_events() {/,/^}/p' "$INSTALL_SH" >> "${WORK}/functions.sh"
sed -n '/^cfn_deploy_with_progress() {/,/^}/p' "$INSTALL_SH" >> "${WORK}/functions.sh"

# events <chronological "id|logical|type|status|reason" ...> → API answer (newest first)
events() { printf '%s\n' "$@" | events_json; }
events_json() {
  jq -Rn '{StackEvents: [inputs | split("|") | {EventId: .[0], LogicalResourceId: .[1],
    ResourceType: .[2], ResourceStatus: .[3]} + (if (.[4] // "") != "" then {ResourceStatusReason: .[4]} else {} end)] | reverse}'
}

# new_scenario <deploy rc> <polls before deploy returns>
new_scenario() {
  SCEN="$(mktemp -d "${WORK}/scen.XXXXXX")"; export SCEN
  echo "$1" > "$SCEN/deploy.rc"; echo "$2" > "$SCEN/deploy.polls"
}

# Runs the deploy with stdout captured (so: not a terminal). Sets OUT and RC.
run_deploy() {
  RC=0
  OUT=$(PATH="${WORK}/bin:${PATH}" CFN_PROGRESS_POLL_SECS=0.02 bash -c '
    source "$1"; cfn_deploy_with_progress test-stack us-east-1 --template-file t.yaml' _ "${WORK}/functions.sh" 2>&1) || RC=$?
}
event_lines() { grep -E '^    [^ ]' <<<"$OUT" || true; }

S='test-stack|AWS::CloudFormation::Stack'
NOSTACK='ERR:An error occurred (ValidationError) when calling the DescribeStackEvents operation: Stack [test-stack] does not exist'
THROTTLE='ERR:An error occurred (Throttling) when calling the DescribeStackEvents operation: Rate exceeded'

printf '── create that succeeds (stack missing at the first poll) ──\n'
new_scenario 0 4
printf '%s' "$NOSTACK" > "$SCEN/poll.1"
events "e1|$S|CREATE_IN_PROGRESS|User Initiated" "e2|Vpc|AWS::EC2::VPC|CREATE_IN_PROGRESS" > "$SCEN/poll.2"
events "e1|$S|CREATE_IN_PROGRESS|User Initiated" "e2|Vpc|AWS::EC2::VPC|CREATE_IN_PROGRESS" \
  "e3|Vpc|AWS::EC2::VPC|CREATE_COMPLETE" > "$SCEN/poll.3"
# e4 is recorded only as the deploy returns: the final poll must still show it.
events "e1|$S|CREATE_IN_PROGRESS|User Initiated" "e2|Vpc|AWS::EC2::VPC|CREATE_IN_PROGRESS" \
  "e3|Vpc|AWS::EC2::VPC|CREATE_COMPLETE" "e4|$S|CREATE_COMPLETE" > "$SCEN/poll.5"
run_deploy
assert_eq "exit code is the deploy's (0)" "0" "$RC"
assert_eq "new events print once, in time order" \
"    + test-stack AWS::CloudFormation::Stack CREATE_IN_PROGRESS (User Initiated)
    + Vpc AWS::EC2::VPC CREATE_IN_PROGRESS
    ✓ Vpc AWS::EC2::VPC CREATE_COMPLETE
    ✓ test-stack AWS::CloudFormation::Stack CREATE_COMPLETE" "$(event_lines)"
assert_contains "the CLI's own wait line is kept" "Waiting for stack create/update to complete" "$OUT"
assert_not_contains "no escape codes when stdout is not a terminal" $'\033' "$OUT"

printf '── create that fails and rolls back ──\n'
new_scenario 255 3
LONG="Resource handler returned message: \"$(printf 'x%.0s' $(seq 1 3000)) end-of-reason\""
printf '%s' "$NOSTACK" > "$SCEN/poll.1"
events "f1|$S|CREATE_IN_PROGRESS|User Initiated" "f2|Role|AWS::IAM::Role|CREATE_IN_PROGRESS" \
  "f3|Role|AWS::IAM::Role|CREATE_FAILED|${LONG}" \
  "f4|$S|ROLLBACK_IN_PROGRESS|The following resource(s) failed to create: [Role]. Rollback requested by user." \
  "f5|Role|AWS::IAM::Role|DELETE_COMPLETE" "f6|$S|ROLLBACK_COMPLETE" > "$SCEN/poll.2"
run_deploy
assert_eq "exit code is the deploy's (255)" "255" "$RC"
assert_contains "failed resource is shown" "✗ Role AWS::IAM::Role CREATE_FAILED" "$OUT"
assert_contains "a very long failure reason is shown whole" "end-of-reason\"" "$OUT"
assert_contains "rollback reason is shown" "The following resource(s) failed to create: [Role]" "$OUT"
assert_eq "each event printed once" "6" "$(event_lines | wc -l | tr -d ' ')"

printf '── update: no replay of earlier operations ──\n'
OLD=("o1|$S|CREATE_IN_PROGRESS|User Initiated" "o2|Role|AWS::IAM::Role|CREATE_FAILED|OLD-REASON" "o3|$S|UPDATE_COMPLETE")
new_scenario 0 3
events "${OLD[@]}" > "$SCEN/poll.1"
events "${OLD[@]}" "n1|$S|UPDATE_IN_PROGRESS|User Initiated" "n2|Vpc|AWS::EC2::VPC|UPDATE_COMPLETE" > "$SCEN/poll.2"
run_deploy
assert_eq "only this update's events print" \
"    + test-stack AWS::CloudFormation::Stack UPDATE_IN_PROGRESS (User Initiated)
    ✓ Vpc AWS::EC2::VPC UPDATE_COMPLETE" "$(event_lines)"
assert_not_contains "old failure is not replayed" "OLD-REASON" "$OUT"

printf '── update with no changes ──\n'
new_scenario 0 4
events "${OLD[@]}" > "$SCEN/poll.1"
run_deploy
assert_eq "exit code 0" "0" "$RC"
assert_eq "nothing printed" "" "$(event_lines)"

printf '── throttled polls ──\n'
new_scenario 0 5
events "${OLD[@]}" > "$SCEN/poll.1"
printf '%s' "$THROTTLE" > "$SCEN/poll.2"
events "${OLD[@]}" "n1|Vpc|AWS::EC2::VPC|UPDATE_COMPLETE" > "$SCEN/poll.3"
printf '%s' "$THROTTLE" > "$SCEN/poll.4"
events "${OLD[@]}" "n1|Vpc|AWS::EC2::VPC|UPDATE_COMPLETE" "n2|$S|UPDATE_COMPLETE" > "$SCEN/poll.5"
run_deploy
assert_eq "a throttled poll does not abort the deploy" "0" "$RC"
assert_eq "events still print once after a throttled poll" \
"    ✓ Vpc AWS::EC2::VPC UPDATE_COMPLETE
    ✓ test-stack AWS::CloudFormation::Stack UPDATE_COMPLETE" "$(event_lines)"
assert_not_contains "the polling error is not shown" "Rate exceeded" "$OUT"

new_scenario 0 4
printf '%s' "$THROTTLE" > "$SCEN/poll.1"
events "${OLD[@]}" > "$SCEN/poll.2"
events "${OLD[@]}" "n1|Vpc|AWS::EC2::VPC|UPDATE_COMPLETE" > "$SCEN/poll.3"
run_deploy
assert_eq "throttled first poll: old events are still not replayed" \
  "    ✓ Vpc AWS::EC2::VPC UPDATE_COMPLETE" "$(event_lines)"

printf '── an event that reaches the API late ──\n'
# l2 was recorded before l3 but is missing from the answer that first shows l3.
new_scenario 0 4
printf '%s' "$NOSTACK" > "$SCEN/poll.1"
events "l1|$S|CREATE_IN_PROGRESS|User Initiated" "l3|Sg|AWS::EC2::SecurityGroup|CREATE_IN_PROGRESS" > "$SCEN/poll.2"
events "l1|$S|CREATE_IN_PROGRESS|User Initiated" "l2|Alb|AWS::ElasticLoadBalancingV2::LoadBalancer|CREATE_IN_PROGRESS" \
  "l3|Sg|AWS::EC2::SecurityGroup|CREATE_IN_PROGRESS" "l4|Sg|AWS::EC2::SecurityGroup|CREATE_COMPLETE" > "$SCEN/poll.3"
run_deploy
assert_eq "the late event is shown, every event once" \
"    + test-stack AWS::CloudFormation::Stack CREATE_IN_PROGRESS (User Initiated)
    + Sg AWS::EC2::SecurityGroup CREATE_IN_PROGRESS
    + Alb AWS::ElasticLoadBalancingV2::LoadBalancer CREATE_IN_PROGRESS
    ✓ Sg AWS::EC2::SecurityGroup CREATE_COMPLETE" "$(event_lines)"

printf '── a late event during an update ──\n'
new_scenario 0 4
events "${OLD[@]}" > "$SCEN/poll.1"
events "${OLD[@]}" "u1|$S|UPDATE_IN_PROGRESS|User Initiated" "u3|Vpc|AWS::EC2::VPC|UPDATE_COMPLETE" > "$SCEN/poll.2"
events "${OLD[@]}" "u1|$S|UPDATE_IN_PROGRESS|User Initiated" "u2|Vpc|AWS::EC2::VPC|UPDATE_IN_PROGRESS" \
  "u3|Vpc|AWS::EC2::VPC|UPDATE_COMPLETE" > "$SCEN/poll.3"
run_deploy
assert_eq "late event shown once, earlier operation not replayed" \
"    + test-stack AWS::CloudFormation::Stack UPDATE_IN_PROGRESS (User Initiated)
    ✓ Vpc AWS::EC2::VPC UPDATE_COMPLETE
    + Vpc AWS::EC2::VPC UPDATE_IN_PROGRESS" "$(event_lines)"
assert_not_contains "old failure is not replayed" "OLD-REASON" "$OUT"

printf '── events that share a timestamp ──\n'
# Three events in the same millisecond; the API lists the tie in another order
# on the next poll. Each prints once, in the order it was first listed.
tie() { jq -n --argjson ids "$1" '{StackEvents: [$ids[] | {EventId: ., LogicalResourceId: ("R" + .),
  ResourceType: "AWS::IAM::Role", ResourceStatus: "CREATE_IN_PROGRESS", Timestamp: "2026-01-01T00:00:00.000Z"}]}'; }
new_scenario 0 4
printf '%s' "$NOSTACK" > "$SCEN/poll.1"
tie '["b","a"]' > "$SCEN/poll.2"
tie '["c","a","b"]' > "$SCEN/poll.3"
run_deploy
assert_eq "equal timestamps: each once, stable order" \
"    + Ra AWS::IAM::Role CREATE_IN_PROGRESS
    + Rb AWS::IAM::Role CREATE_IN_PROGRESS
    + Rc AWS::IAM::Role CREATE_IN_PROGRESS" "$(event_lines)"

printf '── long history: the window of 100 slides, nothing old comes back ──\n'
# The stub answers like `--max-items 100`: the newest 100 events only.
HIST=(); for i in $(seq 1 150); do HIST+=("h${i}|Old${i}|AWS::IAM::Role|UPDATE_COMPLETE"); done
window() { printf '%s\n' "${HIST[@]}" "$@" | tail -n 100 | events_json; }
new_scenario 0 4
window > "$SCEN/poll.1"
window "w1|$S|UPDATE_IN_PROGRESS|User Initiated" > "$SCEN/poll.2"
window "w1|$S|UPDATE_IN_PROGRESS|User Initiated" "w2|$S|UPDATE_COMPLETE" > "$SCEN/poll.3"
run_deploy
assert_eq "only the two new events print" \
"    + test-stack AWS::CloudFormation::Stack UPDATE_IN_PROGRESS (User Initiated)
    ✓ test-stack AWS::CloudFormation::Stack UPDATE_COMPLETE" "$(event_lines)"
assert_eq "the poller asks for at most 100 events" "1" \
  "$(grep -c -- '--max-items 100' <(sed -n '/^_cfn_print_new_events() {/,/^}/p' "$INSTALL_SH"))"

printf '── control characters in a reason ──\n'
new_scenario 255 2
printf '%s' "$NOSTACK" > "$SCEN/poll.1"
jq -n '{StackEvents: [{EventId: "c1", LogicalResourceId: "Fn", ResourceType: "AWS::Lambda::Function",
  ResourceStatus: "CREATE_FAILED", ResourceStatusReason: "line one\nline two\u001b\u009b\u202e[2Jtail \\033[2J \\n"}]}' > "$SCEN/poll.2"
run_deploy
assert_contains "escape text in a reason prints as text" 'tail \033[2J \n' "$OUT"
assert_contains "reason is flattened to one line" "line one line two [2Jtail" "$OUT"
assert_not_contains "no escape code from a reason reaches the screen" $'\033' "$OUT"

printf '\nPassed: %d  Failed: %d\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
