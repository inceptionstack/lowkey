#!/usr/bin/env bash
# tests/test-kirocrew-alb-one-node.sh — the kirocrew gateway must see one load
# balancer node. The gateway pins a dashboard sign-in to its caller's address;
# two forwarding nodes make it refuse signed-in calls with 403 "IP mismatch".
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEMPLATE="${REPO_ROOT}/deploy/cloudformation/template.yaml"

PASS=0
FAIL=0
pass() { printf '  ✓ %s\n' "$1"; PASS=$((PASS + 1)); }
fail_test() { printf '  ✗ %s\n' "$1"; FAIL=$((FAIL + 1)); }
assert_contains() {
  local description="$1" needle="$2" haystack="$3"
  [[ "$haystack" == *"$needle"* ]] && pass "$description" || fail_test "$description (missing: $needle)"
}

# Print one top-level resource block, comments removed.
resource_block() {
  awk -v name="  $1:" '
    $0 == name { on = 1; next }
    on && /^  [A-Za-z]/ { exit }
    on && $0 !~ /^[[:space:]]*#/ { print }
  ' "$TEMPLATE"
}

printf '── kirocrew load balancer: one forwarding node ──\n'

tg="$(resource_block KiroCrewTargetGroup)"
alb="$(resource_block KiroCrewALB)"
instance="$(resource_block Instance)"

assert_contains "target group block found" "AWS::ElasticLoadBalancingV2::TargetGroup" "$tg"
assert_contains "cross-zone forwarding is off on the gateway target group" \
  "- Key: load_balancing.cross_zone.enabled
          Value: 'false'" "$tg"

# The only forwarding node is the one in the instance's zone, so the instance's
# subnet must be one of the load balancer's subnets.
instance_subnet='!If [CreateNewVpc, !Ref PublicSubnet, !Ref ExistingSubnetId]'
assert_contains "instance subnet is the expected one" "SubnetId: ${instance_subnet}" "$instance"
assert_contains "load balancer has a node in the instance's subnet" "- ${instance_subnet}" "$alb"

# Stickiness is not supported with cross-zone off; it must stay unset.
if [[ "$tg" == *"stickiness.enabled"* ]]; then
  fail_test "target group sets no stickiness attribute"
else
  pass "target group sets no stickiness attribute"
fi

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
