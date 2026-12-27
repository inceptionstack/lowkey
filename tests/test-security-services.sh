#!/usr/bin/env bash
# tests/test-security-services.sh — the installer warns before it turns on the
# account-wide security services, and "no" leaves all five off.
# Runs choose_security_services() and collect_security_config() from install.sh
# with a stubbed gum.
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
AUTO_YES=false
SECURITY_SERVICES=""
PROFILE_NAME="builder"
PICK=""       # which option the person picks: a number, or empty for Enter
SELECTED=""   # what the person leaves ticked in the per-service picker
GUM=gum
info() { printf 'INFO %s\n' "$1"; }
ok()   { printf 'OK %s\n' "$1"; }
warn() { printf 'WARN %s\n' "$1"; }
# Stand-in for gum choose: prints what was offered to stderr, answers on stdout.
_gum_or_die() {
  local __var="$1"; shift 3   # var, gum, choose
  if [[ "$1" == "--no-limit" ]]; then
    printf 'PICKER\n' >&2
    printf -v "$__var" '%s' "$SELECTED"
    return 0
  fi
  local header="$2"; shift 2
  printf 'ASK %s\n' "$header" >&2
  local n=0 option
  for option in "$@"; do n=$((n + 1)); printf 'OPTION %d %s\n' "$n" "$option" >&2; done
  [[ -n "$PICK" ]] || { printf -v "$__var" '%s' "$1"; return 0; }   # Enter = the first option
  printf -v "$__var" '%s' "${!PICK}"
}
STUBS
sed -n '/^SECURITY_SERVICES_LIST=/,/^SECURITY_PICK_LABEL=/p' "$INSTALL_SH" >> "${TMPDIR}/functions.sh"
for fn in set_security_services choose_security_services collect_security_config; do
  sed -n "/^${fn}() {/,/^}/p" "$INSTALL_SH" >> "${TMPDIR}/functions.sh"
done

# run '<scenario setup>' '<function call>' → OUT (all output), RC, STATE (the five values)
run() {
  RC=0
  OUT=$(bash -c "source '${TMPDIR}/functions.sh'; $1
    $2
    echo \"STATE \$SECURITY_HUB \$GUARDDUTY \$INSPECTOR \$ACCESS_ANALYZER \$CONFIG_RECORDER\"" 2>&1) || RC=$?
  STATE=$(grep '^STATE ' <<< "$OUT" || true)
}
ALL_ON="STATE true true true true true"
ALL_OFF="STATE false false false false false"
COST=$(sed -n 's/^SECURITY_SERVICES_MONTHLY_USD=//p' "$INSTALL_SH")
ALLOW="I'll allow it (recommended, costs about \$${COST} per month)"
WARNING="WARN This install turns on AWS security services for your whole AWS account"

printf '── wizard ──\n'

run "" 'choose_security_services simple'
assert_contains "warns before asking" "$WARNING" "${OUT%%ASK *}"
assert_contains "names the five services" "Security Hub, GuardDuty, Inspector, IAM Access Analyzer, AWS Config recorder" "$OUT"
assert_contains "says they are account-wide" "account-wide" "$OUT"
assert_contains "shows the cost" "about \$${COST} per month" "$OUT"
assert_contains "first choice allows, with the cost" "OPTION 1 ${ALLOW}" "$OUT"
assert_contains "second choice refuses" "OPTION 2 No security services enabled please" "$OUT"
assert_not_contains "simple mode has two choices" "OPTION 3" "$OUT"
assert_eq "Enter allows: all five on" "$ALL_ON" "$STATE"

run "PICK=2" 'choose_security_services simple'
assert_eq "no: all five off" "$ALL_OFF" "$STATE"
assert_contains "no: says so" "OK No security services enabled" "$OUT"

run "PROFILE_NAME=account_assistant" 'choose_security_services simple'
assert_contains "account_assistant is asked too" "ASK Turn on account-wide security services?" "$OUT"

run "PROFILE_NAME=personal_assistant" 'choose_security_services simple'
assert_eq "personal_assistant: all five off" "$ALL_OFF" "$STATE"
assert_not_contains "personal_assistant: no warning" "WARN" "$OUT"
assert_not_contains "personal_assistant: no question" "ASK" "$OUT"

printf '── wizard, advanced ──\n'

run "" 'collect_security_config'
assert_contains "advanced adds the picker choice" "OPTION 3 Let me choose which ones" "$OUT"
assert_eq "advanced, Enter: all five on" "$ALL_ON" "$STATE"
assert_not_contains "advanced, Enter: no picker" "PICKER" "$OUT"

run "PICK=2" 'collect_security_config'
assert_eq "advanced, no: all five off" "$ALL_OFF" "$STATE"
assert_not_contains "advanced, no: no picker" "PICKER" "$OUT"

run "PICK=3; SELECTED=\$'Amazon GuardDuty\nIAM Access Analyzer'" 'collect_security_config'
assert_eq "advanced, picker: only the ticked ones" "STATE false true false true false" "$STATE"

printf '── headless (-y) ──\n'

run "AUTO_YES=true" 'choose_security_services simple'
assert_eq "-y, no flag: all five on" "$ALL_ON" "$STATE"
assert_contains "-y, no flag: warns" "$WARNING" "$OUT"
assert_contains "-y, no flag: shows the cost" "about \$${COST} per month" "$OUT"
assert_contains "-y, no flag: names the flag that turns them off" "Pass --security-services off to leave them off" "$OUT"
assert_not_contains "-y: never asks" "ASK" "$OUT"

run "AUTO_YES=true; SECURITY_SERVICES=off" 'choose_security_services simple'
assert_eq "-y, off: all five off" "$ALL_OFF" "$STATE"
assert_not_contains "-y, off: never asks" "ASK" "$OUT"

run "AUTO_YES=true; SECURITY_SERVICES=on" 'choose_security_services simple'
assert_eq "-y, on: all five on" "$ALL_ON" "$STATE"

run "SECURITY_SERVICES=off" 'choose_security_services simple'
assert_eq "wizard with the flag off: all five off" "$ALL_OFF" "$STATE"
assert_not_contains "wizard with the flag: not asked again" "ASK" "$OUT"

run "AUTO_YES=true; SECURITY_SERVICES=on; PROFILE_NAME=personal_assistant" 'choose_security_services simple'
assert_eq "personal_assistant ignores the flag (the stack never runs them)" "$ALL_OFF" "$STATE"

printf '── the flag ──\n'

flag() { RC=0; OUT=$(bash "$INSTALL_SH" "$@" 2>&1) || RC=$?; }
flag --security-services maybe --help
assert_eq "bad value: exit 1" "1" "$RC"
assert_contains "bad value: says what is allowed" "--security-services requires on or off" "$OUT"
flag --security-services
assert_eq "no value: exit 1" "1" "$RC"
flag --security-services off --help
assert_eq "good value: parsed" "0" "$RC"
assert_contains "help lists the flag" "--security-services <on|off>" "$OUT"
assert_contains "help and prompt give the same cost" "about \$${COST} per month" "$OUT"

printf '── both wizard modes use it ──\n'
assert_contains "simple mode asks" "choose_security_services simple" "$(sed -n '/^collect_config_simple() {/,/^}/p' "$INSTALL_SH")"
assert_contains "docs give the same cost" "about \$${COST} per month" "$(cat "${REPO_ROOT}/docs/reference/security-services.mdx")"
assert_contains "the stack skips a service that is set to false" "results.append('Inspector:SKIPPED')" "$(cat "${REPO_ROOT}/deploy/cloudformation/template.yaml")"

printf '── the cost wording counts Config honestly ──\n'
CONFIG_COST=$(sed -n 's/^SECURITY_CONFIG_MONTHLY_USD=\([0-9]*\).*/\1/p' "$INSTALL_SH")
CONFIG_LINE="AWS Config bills for each change it records (about \$${CONFIG_COST} of the \$${COST}), so a busy account pays more, and so does the first month."
run "" 'choose_security_services simple'
assert_contains "wizard: Config grows with activity" "$CONFIG_LINE" "$OUT"
run "AUTO_YES=true" 'choose_security_services simple'
assert_contains "-y: Config grows with activity" "$CONFIG_LINE" "$OUT"
flag --help
assert_contains "help: Config grows with activity" "AWS Config bills for each change it records" "$OUT"
assert_contains "docs: Config grows with activity" "AWS Config, which bills for each change it records" "$(cat "${REPO_ROOT}/docs/reference/security-services.mdx")"
assert_contains "docs: the Config row is \$${CONFIG_COST}" "| Config recorder | \$${CONFIG_COST}.00 |" "$(cat "${REPO_ROOT}/docs/reference/security-services.mdx")"
assert_contains "README: Config grows with activity" "AWS Config bills for each change it records" "$(cat "${REPO_ROOT}/README.md")"

printf '── after the stack: the installer says what is really on ──\n'
cat > "${TMPDIR}/report.sh" <<'STUBS'
set -euo pipefail
RESULT=""; AWS_RC=0
ok()   { printf 'OK %s\n' "$1"; }
warn() { printf 'WARN %s\n' "$1"; }
aws()  { printf '%s\n' "$RESULT"; return "$AWS_RC"; }   # stands in for describe-stacks
STUBS
for fn in report_security_services warn_security_services_failed; do
  sed -n "/^${fn}() {/,/^}/p" "$INSTALL_SH" >> "${TMPDIR}/report.sh"
done
report() {
  RC=0
  OUT=$(bash -c "source '${TMPDIR}/report.sh'; $1
    report_security_services my-stack us-east-1 my-env
    echo \"FAILED [\$SECURITY_SERVICES_FAILED]\"" 2>&1) || RC=$?
}
NOT_ON="WARN AWS Config recorder was NOT turned on. The reason is in the log group /aws/lambda/my-env-security-enable (region us-east-1)."

report 'RESULT="SecurityHub:OK, GuardDuty:OK, Inspector:OK, AccessAnalyzer:OK, Config:OK"'
assert_contains "all five on: one OK line names them" "OK Security services on: Security Hub, GuardDuty, Inspector, IAM Access Analyzer, AWS Config recorder" "$OUT"
assert_not_contains "all five on: no warning" "WARN" "$OUT"

report 'RESULT="SecurityHub:OK, GuardDuty:OK, Inspector:OK, AccessAnalyzer:OK, Config:WARN"'
assert_contains "Config failed: a warning names it" "$NOT_ON" "$OUT"
assert_not_contains "Config failed: it is not in the OK line" "IAM Access Analyzer, AWS Config recorder" "$OUT"
assert_contains "Config failed: the other four are still OK" "OK Security services on: Security Hub, GuardDuty, Inspector, IAM Access Analyzer" "$OUT"
assert_contains "Config failed: kept for the last screen" "FAILED [AWS Config recorder]" "$OUT"
assert_eq "Config failed: the install goes on" "0" "$RC"

report 'RESULT="SecurityHub:WARN, GuardDuty:OK, Inspector:WARN, AccessAnalyzer:SKIPPED, Config:SKIPPED"'
assert_contains "any service that failed is named: Security Hub" "WARN Security Hub was NOT turned on." "$OUT"
assert_contains "any service that failed is named: Inspector" "WARN Inspector was NOT turned on." "$OUT"
assert_not_contains "a skipped service is not called on" "IAM Access Analyzer" "$OUT"

report 'RESULT="SecurityHub:SKIPPED, GuardDuty:SKIPPED, Inspector:SKIPPED, AccessAnalyzer:SKIPPED, Config:SKIPPED"'
assert_eq "all five off: says nothing" "FAILED []" "$OUT"
report 'RESULT="Other\\033[2J:OK"'
assert_contains "a result cannot send an escape" "Security services on: Other0332J" "$OUT"
report 'RESULT="None"'
assert_eq "no such output (personal_assistant): says nothing" "FAILED []" "$OUT"
report 'RESULT=""; AWS_RC=255'
assert_eq "the stack cannot be read: says nothing, goes on" "FAILED [] 0" "$OUT $RC"

assert_contains "the deploy step reports it" 'report_security_services "$STACK_NAME" "$DEPLOY_REGION" "$ENV_NAME"' "$(sed -n '/^deploy_cfn_stack() {/,/^}/p' "$INSTALL_SH")"
assert_contains "the last screen repeats the warning" 'warn_security_services_failed "$DEPLOY_REGION" "$ENV_NAME"' "$(sed -n '/^show_complete() {/,/^}/p' "$INSTALL_SH")"

printf '── the stack: the Config step ──\n'
if LAMBDA_OUT=$(python3 "${REPO_ROOT}/tests/helpers/security_enable_lambda_test.py" "${REPO_ROOT}/deploy/cloudformation/template.yaml" 2>&1); then
  while IFS= read -r line; do pass "$line"; done <<< "$LAMBDA_OUT"
else
  fail_test "the Config step: ${LAMBDA_OUT}"
fi

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
