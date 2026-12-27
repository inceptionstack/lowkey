#!/usr/bin/env bash
# tests/test-profiles.sh — Profile selection and IAM policy tests
#
# Tests:
#   1. --profile flag parsing (valid, invalid, missing value)
#   2. --non-interactive without --profile = error
#   3. --non-interactive with --profile = works (no profile-related error)
#   4. Profile registry YAML parsing (structure, all 3 profiles present)
#   5. All 3 profiles resolve correctly (instance type, IAM mode)
#   6. Policy JSON files (valid JSON, expected keys)
#   7. Instance size defaults per profile
#
# Run: bash tests/test-profiles.sh

set -uo pipefail   # no -e: test assertions may expect non-zero exits

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PROFILES_DIR="${SCRIPT_DIR}/profiles"
INSTALL_SH="${SCRIPT_DIR}/install.sh"

PASS=0; FAIL=0

pass()      { printf "  \033[0;32m✓\033[0m %s\n" "$1"; PASS=$((PASS + 1)); }
fail_test() { printf "  \033[0;31m✗\033[0m %s\n" "$1"; FAIL=$((FAIL + 1)); }
header()    { printf "\n\033[1m%s\033[0m\n" "$1"; }

# ── Helpers ───────────────────────────────────────────────────────────────────

# Run install.sh with given args; capture output and exit code
run_installer() {
  local args=("$@")
  output=$(bash "$INSTALL_SH" "${args[@]}" 2>&1 || true)
  exit_code=$?
}

# Parse --profile flag in isolation (mirrors what install.sh does)
parse_profile_flag() {
  local preselect=""
  local args=("$@")
  local i=0
  while [[ $i -lt ${#args[@]} ]]; do
    if [[ "${args[$i]}" == "--profile" ]]; then
      local next_i=$((i + 1))
      if [[ $next_i -ge ${#args[@]} ]] || [[ "${args[$next_i]}" == --* ]]; then
        echo "ERROR: --profile requires a value" >&2
        return 1
      fi
      preselect="${args[$next_i]}"
      i=$((i + 2))
    else
      i=$((i + 1))
    fi
  done
  echo "$preselect"
  return 0
}

# Validate a profile name
validate_profile() {
  local p="$1"
  case "$p" in
    builder|account_assistant|personal_assistant) return 0 ;;
    *) return 1 ;;
  esac
}

# Parse profiles/registry.yaml with a given key
# Usage: registry_profile_field <profile> <field>
registry_profile_field() {
  local profile="$1" field="$2"
  awk "
    /^  ${profile}:/{found=1; next}
    found && /^  [a-z]/{exit}
    found && /^    ${field}:/{gsub(/^    ${field}: /, \"\"); print; exit}
  " "${PROFILES_DIR}/registry.yaml"
}

registry_profile_list_field() {
  local profile="$1" field="$2"
  awk "
    /^  ${profile}:/{found=1; in_field=0; next}
    found && /^  [a-z]/{exit}
    found && /^    ${field}:/{in_field=1; next}
    found && in_field && /^      - /{gsub(/^      - /, \"\"); print; next}
    found && in_field && !/^      /{in_field=0}
  " "${PROFILES_DIR}/registry.yaml"
}

# ── Section 1: --profile flag parsing ────────────────────────────────────────
header "Test: --profile flag parsing"

# Missing value (no argument after --profile)
if ! parse_profile_flag --profile 2>/dev/null; then
  pass "--profile with no value: returns error"
else
  fail_test "--profile with no value: should return error"
fi

# Missing value (another flag follows immediately)
if ! parse_profile_flag --profile --non-interactive 2>/dev/null; then
  pass "--profile followed by flag: returns error"
else
  fail_test "--profile followed by flag: should return error"
fi

# Valid values
for profile in builder account_assistant personal_assistant; do
  result=$(parse_profile_flag --profile "$profile" 2>/dev/null || true)
  if [[ "$result" == "$profile" ]]; then
    pass "--profile $profile: parsed correctly"
  else
    fail_test "--profile $profile: expected '$profile', got '${result:-empty}'"
  fi
done

# install.sh itself: --profile with no value should exit non-zero and show error
output=$(bash "$INSTALL_SH" --profile 2>&1 || true)
if echo "$output" | grep -q "requires a value"; then
  pass "install.sh --profile (no value): exits with 'requires a value' message"
else
  fail_test "install.sh --profile (no value): expected 'requires a value', got: ${output:0:200}"
fi

# ── Section 2: Profile name validation ───────────────────────────────────────
header "Test: Profile name validation"

for valid in builder account_assistant personal_assistant; do
  if validate_profile "$valid"; then
    pass "validate_profile: '$valid' is valid"
  else
    fail_test "validate_profile: '$valid' should be valid"
  fi
done

for invalid in "" "admin" "superuser" "Builder" "BUILDER" "read_only"; do
  if ! validate_profile "$invalid"; then
    pass "validate_profile: '${invalid:-empty}' is correctly rejected"
  else
    fail_test "validate_profile: '${invalid:-empty}' should be rejected"
  fi
done

# ── Section 3: --non-interactive without --profile = error ───────────────────
header "Test: --non-interactive without --profile"

# When AUTO_YES=true and PRESELECT_PROFILE is empty, choose_profile must fail.
# Test this by sourcing the choose_profile function with mocked dependencies.
_test_choose_profile_autofail() {
  # Inline the choose_profile logic for testing
  local AUTO_YES="$1"
  local PRESELECT_PROFILE="$2"
  local PROFILE_NAME=""

  # Minimal implementations of install.sh helpers used by choose_profile
  local _fail_called=false
  fail_fn() { _fail_called=true; return 1; }
  ok_fn()   { :; }

  if [[ -n "$PRESELECT_PROFILE" ]]; then
    if validate_profile "$PRESELECT_PROFILE"; then
      PROFILE_NAME="$PRESELECT_PROFILE"
      echo "PROFILE_NAME=$PROFILE_NAME"
      return 0
    else
      fail_fn "Invalid profile: $PRESELECT_PROFILE"
      return 1
    fi
  fi

  if [[ "$AUTO_YES" == true ]]; then
    fail_fn "Profile is required in non-interactive mode"
    return 1
  fi

  # Interactive: would prompt (not tested here)
  return 0
}

# --non-interactive without --profile → should fail
if ! _test_choose_profile_autofail true "" 2>/dev/null; then
  pass "--non-interactive without --profile: choose_profile fails"
else
  fail_test "--non-interactive without --profile: should fail but succeeded"
fi

# --non-interactive with valid --profile → should succeed
for profile in builder account_assistant personal_assistant; do
  result=$(_test_choose_profile_autofail true "$profile" 2>/dev/null || true)
  if echo "$result" | grep -q "PROFILE_NAME=$profile"; then
    pass "--non-interactive with --profile $profile: choose_profile succeeds"
  else
    fail_test "--non-interactive with --profile $profile: expected success, got: $result"
  fi
done

# --non-interactive with invalid --profile → should fail
if ! _test_choose_profile_autofail true "superuser" 2>/dev/null; then
  pass "--non-interactive with invalid profile: choose_profile fails"
else
  fail_test "--non-interactive with invalid profile: should fail"
fi

# ── Section 4: Profile registry YAML structure ───────────────────────────────
header "Test: profiles/registry.yaml structure"

if [[ -f "${PROFILES_DIR}/registry.yaml" ]]; then
  pass "profiles/registry.yaml exists"
else
  fail_test "profiles/registry.yaml: file not found"
fi

# Check all 3 profiles present
for profile in builder account_assistant personal_assistant; do
  if grep -q "^  ${profile}:" "${PROFILES_DIR}/registry.yaml" 2>/dev/null; then
    pass "registry.yaml: '$profile' profile present"
  else
    fail_test "registry.yaml: '$profile' profile MISSING"
  fi
done

# Check required fields for each profile
for profile in builder account_assistant personal_assistant; do
  for field in description instance_type iam_mode; do
    val=$(registry_profile_field "$profile" "$field" 2>/dev/null || true)
    if [[ -n "$val" ]]; then
      pass "registry.yaml: $profile.$field = '$val'"
    else
      fail_test "registry.yaml: $profile.$field is missing or empty"
    fi
  done
done

# Check managed_policies for builder
builder_policies=$(registry_profile_list_field builder managed_policies 2>/dev/null || true)
if echo "$builder_policies" | grep -q "AdministratorAccess"; then
  pass "registry.yaml: builder has AdministratorAccess"
else
  fail_test "registry.yaml: builder should have AdministratorAccess"
fi

# Check managed_policies for account_assistant
aa_policies=$(registry_profile_list_field account_assistant managed_policies 2>/dev/null || true)
if echo "$aa_policies" | grep -q "ReadOnlyAccess"; then
  pass "registry.yaml: account_assistant has ReadOnlyAccess"
else
  fail_test "registry.yaml: account_assistant should have ReadOnlyAccess"
fi

# Check security_services flag
builder_sec=$(registry_profile_field builder security_services 2>/dev/null || true)
if [[ "$builder_sec" == "true" ]]; then
  pass "registry.yaml: builder has security_services=true"
else
  fail_test "registry.yaml: builder should have security_services=true (got: '$builder_sec')"
fi

pa_sec=$(registry_profile_field personal_assistant security_services 2>/dev/null || true)
if [[ "$pa_sec" == "false" ]]; then
  pass "registry.yaml: personal_assistant has security_services=false"
else
  fail_test "registry.yaml: personal_assistant should have security_services=false (got: '$pa_sec')"
fi

# ── Section 5: All 3 profiles resolve correctly ───────────────────────────────
header "Test: Profiles resolve correctly (instance types, IAM mode)"

# builder → t4g.xlarge, managed (AdministratorAccess)
builder_itype=$(registry_profile_field builder instance_type 2>/dev/null || true)
if [[ "$builder_itype" == "t4g.xlarge" ]]; then
  pass "builder: instance_type = t4g.xlarge"
else
  fail_test "builder: instance_type should be t4g.xlarge, got '$builder_itype'"
fi

builder_iam=$(registry_profile_field builder iam_mode 2>/dev/null || true)
if [[ "$builder_iam" == "managed" ]]; then
  pass "builder: iam_mode = managed"
else
  fail_test "builder: iam_mode should be managed, got '$builder_iam'"
fi

# account_assistant → t4g.medium, managed (ReadOnlyAccess)
aa_itype=$(registry_profile_field account_assistant instance_type 2>/dev/null || true)
if [[ "$aa_itype" == "t4g.medium" ]]; then
  pass "account_assistant: instance_type = t4g.medium"
else
  fail_test "account_assistant: instance_type should be t4g.medium, got '$aa_itype'"
fi

aa_iam=$(registry_profile_field account_assistant iam_mode 2>/dev/null || true)
if [[ "$aa_iam" == "managed" ]]; then
  pass "account_assistant: iam_mode = managed"
else
  fail_test "account_assistant: iam_mode should be managed, got '$aa_iam'"
fi

# personal_assistant → t4g.medium, inline
pa_itype=$(registry_profile_field personal_assistant instance_type 2>/dev/null || true)
if [[ "$pa_itype" == "t4g.medium" ]]; then
  pass "personal_assistant: instance_type = t4g.medium"
else
  fail_test "personal_assistant: instance_type should be t4g.medium, got '$pa_itype'"
fi

pa_iam=$(registry_profile_field personal_assistant iam_mode 2>/dev/null || true)
if [[ "$pa_iam" == "inline" ]]; then
  pass "personal_assistant: iam_mode = inline"
else
  fail_test "personal_assistant: iam_mode should be inline, got '$pa_iam'"
fi

# ── Section 6: Instance size defaults per profile ────────────────────────────
header "Test: Instance size defaults per profile"

_profile_to_size_choice() {
  local profile="$1"
  case "$profile" in
    builder)             echo "3" ;;  # t4g.xlarge
    account_assistant)   echo "1" ;;  # t4g.medium
    personal_assistant)  echo "1" ;;  # t4g.medium
    *) echo "" ;;
  esac
}

_size_choice_to_instance() {
  local choice="$1"
  case "$choice" in
    1) echo "t4g.medium" ;;
    2) echo "t4g.large" ;;
    3) echo "t4g.xlarge" ;;
    *) echo "t4g.xlarge" ;;
  esac
}

for profile in builder account_assistant personal_assistant; do
  choice=$(_profile_to_size_choice "$profile")
  itype=$(_size_choice_to_instance "$choice")
  expected_itype=$(registry_profile_field "$profile" instance_type 2>/dev/null || true)

  if [[ "$itype" == "$expected_itype" ]]; then
    pass "Instance default for $profile: $itype (matches registry)"
  else
    fail_test "Instance default for $profile: got $itype, registry says $expected_itype"
  fi
done

# ── Section 7: Policy JSON files ─────────────────────────────────────────────
header "Test: Policy JSON files"

POLICY_FILES=(
  "account_assistant_deny.json"
  "account_assistant_bedrock.json"
  "personal_assistant.json"
  "bootstrap_operations.json"
)

for pf in "${POLICY_FILES[@]}"; do
  fp="${PROFILES_DIR}/${pf}"
  if [[ -f "$fp" ]]; then
    pass "Policy file exists: $pf"
  else
    fail_test "Policy file MISSING: $pf"
    continue
  fi

  # Validate JSON
  if jq empty "$fp" 2>/dev/null; then
    pass "Policy file valid JSON: $pf"
  else
    fail_test "Policy file invalid JSON: $pf"
    continue
  fi

  # Check it has Version and Statement
  if jq -e '.Version' "$fp" >/dev/null 2>&1; then
    pass "$pf has Version field"
  else
    fail_test "$pf missing Version field"
  fi

  if jq -e '.Statement | length > 0' "$fp" >/dev/null 2>&1; then
    pass "$pf has non-empty Statement"
  else
    fail_test "$pf has empty or missing Statement"
  fi
done

# builder.json is empty (comment placeholder for AdministratorAccess)
if [[ -f "${PROFILES_DIR}/builder.json" ]]; then
  pass "profiles/builder.json exists (empty placeholder)"
else
  fail_test "profiles/builder.json MISSING"
fi

# ── Section 8: account_assistant_deny.json content ───────────────────────────
header "Test: account_assistant_deny.json content"

DENY_FILE="${PROFILES_DIR}/account_assistant_deny.json"
if [[ -f "$DENY_FILE" ]]; then
  # Should deny secret values
  if jq -e '.Statement[] | select(.Sid == "DenySecretValues")' "$DENY_FILE" >/dev/null 2>&1; then
    pass "deny policy: has DenySecretValues statement"
  else
    fail_test "deny policy: missing DenySecretValues statement"
  fi

  # Should deny S3 object access
  if jq -e '.Statement[] | select(.Sid == "DenyS3ObjectAccess")' "$DENY_FILE" >/dev/null 2>&1; then
    pass "deny policy: has DenyS3ObjectAccess statement"
  else
    fail_test "deny policy: missing DenyS3ObjectAccess statement"
  fi

  # Should deny Lambda code access
  if jq -e '.Statement[] | select(.Sid == "DenyLambdaCodeAccess")' "$DENY_FILE" >/dev/null 2>&1; then
    pass "deny policy: has DenyLambdaCodeAccess statement"
  else
    fail_test "deny policy: missing DenyLambdaCodeAccess statement"
  fi

  # All effects must be Deny
  all_deny=$(jq -e '[.Statement[].Effect] | all(. == "Deny")' "$DENY_FILE" 2>/dev/null || echo "false")
  if [[ "$all_deny" == "true" ]]; then
    pass "deny policy: all statements have Effect=Deny"
  else
    fail_test "deny policy: not all statements have Effect=Deny"
  fi
fi

# ── Section 9: personal_assistant.json content ───────────────────────────────
header "Test: personal_assistant.json content"

PA_FILE="${PROFILES_DIR}/personal_assistant.json"
if [[ -f "$PA_FILE" ]]; then
  # Must include Bedrock inference
  if jq -e '.Statement[] | select(.Sid == "BedrockInference")' "$PA_FILE" >/dev/null 2>&1; then
    pass "personal_assistant policy: has BedrockInference"
  else
    fail_test "personal_assistant policy: missing BedrockInference"
  fi

  # Must include SSM connectivity
  if jq -e '.Statement[] | select(.Sid == "SSMConnectivity")' "$PA_FILE" >/dev/null 2>&1; then
    pass "personal_assistant policy: has SSMConnectivity"
  else
    fail_test "personal_assistant policy: missing SSMConnectivity"
  fi

  # Must include Identity (sts:GetCallerIdentity)
  if jq -e '.Statement[] | .Action | if type == "array" then .[] else . end | select(. == "sts:GetCallerIdentity")' "$PA_FILE" >/dev/null 2>&1; then
    pass "personal_assistant policy: has sts:GetCallerIdentity"
  else
    fail_test "personal_assistant policy: missing sts:GetCallerIdentity"
  fi

  # Must NOT allow arbitrary AWS actions (sanity check: no AdministratorAccess action)
  admin_action=$(jq -e '.Statement[] | .Action | if type == "array" then .[] else . end | select(. == "*")' "$PA_FILE" 2>/dev/null || echo "")
  if [[ -z "$admin_action" ]]; then
    pass "personal_assistant policy: no wildcard (*) actions"
  else
    fail_test "personal_assistant policy: should not have wildcard (*) actions"
  fi
fi

# ── Section 10: bootstrap_operations.json content ────────────────────────────
header "Test: bootstrap_operations.json content"

BOOTSTRAP_FILE="${PROFILES_DIR}/bootstrap_operations.json"
if [[ -f "$BOOTSTRAP_FILE" ]]; then
  # Must include ssm:PutParameter
  if jq -e '.Statement[] | .Action | if type == "array" then .[] else . end | select(. == "ssm:PutParameter")' "$BOOTSTRAP_FILE" >/dev/null 2>&1; then
    pass "bootstrap policy: has ssm:PutParameter"
  else
    fail_test "bootstrap policy: missing ssm:PutParameter"
  fi

  # Must include cloudformation:SignalResource
  if jq -e '.Statement[] | .Action | if type == "array" then .[] else . end | select(. == "cloudformation:SignalResource")' "$BOOTSTRAP_FILE" >/dev/null 2>&1; then
    pass "bootstrap policy: has cloudformation:SignalResource"
  else
    fail_test "bootstrap policy: missing cloudformation:SignalResource"
  fi

  # Must be scoped (Resource must not be "*")
  all_wildcard=$(jq -e '[.Statement[].Resource] | all(. == "*")' "$BOOTSTRAP_FILE" 2>/dev/null || echo "false")
  if [[ "$all_wildcard" != "true" ]]; then
    pass "bootstrap policy: resources are scoped (not all wildcard)"
  else
    fail_test "bootstrap policy: resources should be scoped, not all '*'"
  fi
fi

# ── Section 11: install.sh has ProfileName in param arrays ───────────────────
header "Test: install.sh ProfileName parameter plumbing"

if grep -q "ProfileName" "$INSTALL_SH" 2>/dev/null; then
  pass "install.sh: ProfileName found in source"
else
  fail_test "install.sh: ProfileName missing from source (not yet implemented)"
fi

if grep -q "PRESELECT_PROFILE" "$INSTALL_SH" 2>/dev/null; then
  pass "install.sh: PRESELECT_PROFILE variable found"
else
  fail_test "install.sh: PRESELECT_PROFILE variable missing"
fi

if grep -q "choose_profile" "$INSTALL_SH" 2>/dev/null; then
  pass "install.sh: choose_profile() function found"
else
  fail_test "install.sh: choose_profile() function missing"
fi

# ── Section 12: bootstrap.sh has --profile ───────────────────────────────────
header "Test: bootstrap.sh --profile support"

BOOTSTRAP_SH="${SCRIPT_DIR}/deploy/bootstrap.sh"

if grep -q "\-\-profile" "$BOOTSTRAP_SH" 2>/dev/null; then
  pass "bootstrap.sh: --profile arg found"
else
  fail_test "bootstrap.sh: --profile arg missing"
fi

if grep -q "PROFILE_NAME" "$BOOTSTRAP_SH" 2>/dev/null; then
  pass "bootstrap.sh: PROFILE_NAME variable found"
else
  fail_test "bootstrap.sh: PROFILE_NAME variable missing"
fi

if grep -q '\.profile' "$BOOTSTRAP_SH" 2>/dev/null; then
  pass "bootstrap.sh: .profile marker file referenced"
else
  fail_test "bootstrap.sh: .profile marker file not referenced"
fi

if grep -q "personal_assistant" "$BOOTSTRAP_SH" 2>/dev/null; then
  pass "bootstrap.sh: personal_assistant profile-specific handling found"
else
  fail_test "bootstrap.sh: personal_assistant profile handling missing"
fi

# ── Section 13: CFN template has ProfileName ──────────────────────────────────
header "Test: CFN template ProfileName parameter"

CFN_TEMPLATE="${SCRIPT_DIR}/deploy/cloudformation/template.yaml"

if grep -q "ProfileName" "$CFN_TEMPLATE" 2>/dev/null; then
  pass "CFN template: ProfileName parameter found"
else
  fail_test "CFN template: ProfileName parameter missing"
fi

if grep -q "IsBuilder" "$CFN_TEMPLATE" 2>/dev/null; then
  pass "CFN template: IsBuilder condition found"
else
  fail_test "CFN template: IsBuilder condition missing"
fi

if grep -q "IsPersonalAssistant" "$CFN_TEMPLATE" 2>/dev/null; then
  pass "CFN template: IsPersonalAssistant condition found"
else
  fail_test "CFN template: IsPersonalAssistant condition missing"
fi


if grep -q "loki:profile" "$CFN_TEMPLATE" 2>/dev/null; then
  pass "CFN template: loki:profile instance tag found"
else
  fail_test "CFN template: loki:profile instance tag missing"
fi

# The instance role must read the Kiro API key secret (KiroFromSecret) and the
# Telegram secrets (KirocrewTgBotTokenSecret, TelegramBotTokenSecret) for all profiles, each on
# that one secret only, and with no grant when the parameter is empty.
# account_assistant must exempt the same ARNs from DenySecretValues.
kiro_secret_out=$(python3 - "$CFN_TEMPLATE" <<'PY' 2>&1
import sys
try:
    import yaml
except ImportError:
    print("SKIP: pyyaml not installed")
    sys.exit(2)

class Tag:
    def __init__(self, tag, value):
        self.tag, self.value = tag, value
    def __eq__(self, other):
        return isinstance(other, Tag) and (self.tag, self.value) == (other.tag, other.value)

def construct(loader, suffix, node):
    if isinstance(node, yaml.ScalarNode):
        value = loader.construct_scalar(node)
    elif isinstance(node, yaml.SequenceNode):
        value = loader.construct_sequence(node, deep=True)
    else:
        value = loader.construct_mapping(node, deep=True)
    return Tag(suffix, value)

yaml.add_multi_constructor("!", construct, Loader=yaml.SafeLoader)
t = yaml.safe_load(open(sys.argv[1]))
errors = []

no_value = Tag("Ref", "AWS::NoValue")
# No trailing "*": a name matches only the Secrets Manager suffix "-??????",
# so a sibling secret such as <name>-backup does not match. An ARN is exact.
expected_arn = Tag("If", [
    "KiroFromSecretIsArn",
    Tag("Ref", "KiroFromSecret"),
    Tag("Sub", "arn:aws:secretsmanager:${AWS::Region}:${AWS::AccountId}:secret:${KiroFromSecret}-??????"),
])

tg_arn = Tag("If", [
    "KirocrewTgBotTokenSecretIsArn",
    Tag("Ref", "KirocrewTgBotTokenSecret"),
    Tag("Sub", "arn:aws:secretsmanager:${AWS::Region}:${AWS::AccountId}:secret:${KirocrewTgBotTokenSecret}-??????"),
])
rh_arn = Tag("If", [
    "TelegramBotTokenSecretIsArn",
    Tag("Ref", "TelegramBotTokenSecret"),
    Tag("Sub", "arn:aws:secretsmanager:${AWS::Region}:${AWS::AccountId}:secret:${TelegramBotTokenSecret}-??????"),
])
actions = ["secretsmanager:DescribeSecret", "secretsmanager:GetSecretValue"]

for c in ("HasKiroFromSecret", "KiroFromSecretIsArn", "HasKirocrewTgBotTokenSecret",
          "KirocrewTgBotTokenSecretIsArn", "HasTelegramBotTokenSecret",
          "TelegramBotTokenSecretIsArn", "HasInstanceSecret"):
    if c not in t["Conditions"]:
        errors.append("missing condition %s" % c)
if t["Conditions"].get("HasInstanceSecret") != Tag("Or", [
        Tag("Condition", "HasKiroFromSecret"), Tag("Condition", "HasKirocrewTgBotTokenSecret"),
        Tag("Condition", "HasTelegramBotTokenSecret")]):
    errors.append("HasInstanceSecret is not the OR of the three secret conditions")

# The secrets policy: inline on InstanceRole (exists at role creation), and
# only when bootstrap reads a secret, so that it never has zero statements.
policies = t["Resources"]["InstanceRole"]["Properties"]["Policies"]
pol = None
for p in policies:
    if isinstance(p, Tag) and p.tag == "If" and p.value[0] == "HasInstanceSecret" \
            and p.value[2] == no_value and isinstance(p.value[1], dict):
        pol = p.value[1]
if pol is None:
    errors.append("secrets policy is not inline on InstanceRole with guard HasInstanceSecret")
    stmts = []
else:
    stmts = pol["PolicyDocument"]["Statement"]
if not any(isinstance(p, dict) for p in policies):
    errors.append("InstanceRole Policies can become empty")

def guarded(sid, cond, resource):
    for st in stmts:
        if isinstance(st, Tag) and st.tag == "If" and isinstance(st.value[1], dict) \
                and st.value[1].get("Sid") == sid:
            c, body, other = st.value
            if c != cond or other != no_value:
                errors.append("%s is not guarded by %s / AWS::NoValue" % (sid, cond))
            if sorted(body["Action"]) != actions:
                errors.append("%s actions: %r" % (sid, body["Action"]))
            if body["Resource"] != resource:
                errors.append("%s resource is not the one secret ARN" % sid)
            return
    errors.append("%s is not a guarded statement in the secrets policy" % sid)

guarded("ReadKiroApiKey", "HasKiroFromSecret", expected_arn)
guarded("ReadKirocrewTelegramBotToken", "HasKirocrewTgBotTokenSecret", tg_arn)
guarded("ReadRoundhouseTelegramBotToken", "HasTelegramBotTokenSecret", rh_arn)
# Each statement in the secrets policy must have a guard. A statement with no
# guard and an empty parameter gives "secret:*" (all secrets in the account).
if any(isinstance(s, dict) for s in stmts):
    errors.append("secrets policy has a statement with no guard")

text = open(sys.argv[1]).read()
# No wildcard on the /lowkey/<env>/ prefix anywhere in the template.
if "/lowkey/${EnvironmentName}/*" in text:
    errors.append("template grants /lowkey/${EnvironmentName}/*")
# No secret ARN that ends in "${Param}*": with an empty Param it is "secret:*".
if "TokenSecret}*" in text or "FromSecret}*" in text:
    errors.append("a secret ARN ends in ${...}* (secret:* when the parameter is empty)")

deny = [s for s in t["Resources"]["AccountAssistantDenyPolicy"]["Properties"]["PolicyDocument"]["Statement"]
        if isinstance(s, Tag) and s.tag == "If" and s.value[1].get("Sid") == "DenySecretValues"]
if not deny:
    errors.append("DenySecretValues is not a statement with guard HasInstanceSecret")
else:
    cond, with_secret, no_secret = deny[0].value
    if cond != "HasInstanceSecret":
        errors.append("DenySecretValues guard is %r" % cond)
    nr = with_secret.get("NotResource", [])
    if Tag("If", ["HasKiroFromSecret", expected_arn, no_value]) not in nr:
        errors.append("DenySecretValues NotResource does not exempt the KiroFromSecret ARN")
    if Tag("If", ["HasKirocrewTgBotTokenSecret", tg_arn, no_value]) not in nr:
        errors.append("DenySecretValues NotResource does not exempt the Telegram secret ARN")
    if Tag("If", ["HasTelegramBotTokenSecret", rh_arn, no_value]) not in nr:
        errors.append("DenySecretValues NotResource does not exempt the roundhouse Telegram secret ARN")
    if any(not (isinstance(r, Tag) and r.tag == "If") for r in nr):
        errors.append("DenySecretValues NotResource has an entry with no guard")
    if no_secret.get("Resource") != "*" or "NotResource" in no_secret:
        errors.append("DenySecretValues does not deny Resource '*' when no secret is set")

print("; ".join(errors))
sys.exit(1 if errors else 0)
PY
)
kiro_secret_rc=$?
if [[ $kiro_secret_rc -eq 0 ]]; then
  pass "CFN template: InstanceRole reads only the KiroFromSecret and Telegram secrets (all profiles, no grant when empty)"
elif [[ $kiro_secret_rc -eq 2 ]]; then
  printf "  - %s\n" "CFN template: instance secret IAM check skipped (${kiro_secret_out})"
else
  fail_test "CFN template: instance secret IAM: ${kiro_secret_out}"
fi

# Render every IAM policy in the template for each profile and each secret
# case, the way CloudFormation does. No policy may hold a bare "secret:*", and
# the instance role may read only the secrets that are set.
rendered_secret_out=$(python3 - "$CFN_TEMPLATE" <<'PY' 2>&1
import sys
try:
    import yaml
except ImportError:
    print("SKIP: pyyaml not installed")
    sys.exit(2)

yaml.add_multi_constructor("!", lambda l, suffix, n: {("Ref" if suffix in ("Ref", "Condition") else "Fn::" + suffix): (
    l.construct_scalar(n) if isinstance(n, yaml.ScalarNode) else
    l.construct_sequence(n, deep=True) if isinstance(n, yaml.SequenceNode) else
    l.construct_mapping(n, deep=True))} if suffix != "Condition" else {"Condition": l.construct_scalar(n)},
    Loader=yaml.SafeLoader)
t = yaml.safe_load(open(sys.argv[1]))
import re
NOVALUE = object()
PSEUDO = {"AWS::Region": "us-east-1", "AWS::AccountId": "123456789012", "AWS::Partition": "aws",
          "AWS::StackName": "env-stack", "AWS::StackId": "arn:aws:cloudformation:us-east-1:123456789012:stack/env-stack/id",
          "AWS::URLSuffix": "amazonaws.com"}

def render(params):
    vals = {k: str(v.get("Default", "")) for k, v in t["Parameters"].items()}
    vals.update(params)
    vals.update(PSEUDO)
    conds = {}
    def cond(name):
        if name not in conds:
            conds[name] = ev(t["Conditions"][name])
        return conds[name]
    def ev(x):
        if isinstance(x, list):
            return [v for v in (ev(i) for i in x) if v is not NOVALUE]
        if not isinstance(x, dict):
            return x
        if len(x) == 1:
            (k, v), = x.items()
            if k == "Ref":
                return NOVALUE if v == "AWS::NoValue" else vals.get(v, "<%s>" % v)
            if k == "Condition" and isinstance(v, str):
                return cond(v)
            if k == "Fn::If":
                return ev(v[1] if cond(v[0]) else v[2])
            if k == "Fn::Equals":
                return str(ev(v[0])) == str(ev(v[1]))
            if k == "Fn::Not":
                return not ev(v[0])
            if k == "Fn::And":
                return all(ev(i) for i in v)
            if k == "Fn::Or":
                return any(ev(i) for i in v)
            if k == "Fn::Split":
                return str(ev(v[1])).split(v[0])
            if k == "Fn::Select":
                return ev(v[1])[int(v[0])]
            if k == "Fn::Join":
                return v[0].join(str(i) for i in ev(v[1]))
            if k == "Fn::Sub":
                s, extra = (v, {}) if isinstance(v, str) else (v[0], v[1])
                return re.sub(r"\$\{([^!}][^}]*)\}",
                              lambda m: str(ev(extra[m.group(1)])) if m.group(1) in extra
                              else vals.get(m.group(1), "<%s>" % m.group(1)), s)
            if k.startswith("Fn::"):
                return "<%s>" % k
        return {k: v for k, v in ((k, ev(v)) for k, v in x.items()) if v is not NOVALUE}
    docs = []
    for name, res in t["Resources"].items():
        if "Condition" in res and not cond(res["Condition"]):
            continue
        props = res.get("Properties", {})
        if res["Type"] == "AWS::IAM::Role":
            for p in ev(props.get("Policies", [])):
                docs.append(("%s/%s" % (name, p["PolicyName"]), p["PolicyDocument"]))
        elif res["Type"] in ("AWS::IAM::Policy", "AWS::IAM::ManagedPolicy"):
            docs.append((name, ev(props["PolicyDocument"])))
    return docs

def aslist(v):
    return v if isinstance(v, list) else [v]

def strings(x):
    if isinstance(x, dict):
        for v in x.values():
            yield from strings(v)
    elif isinstance(x, list):
        for v in x:
            yield from strings(v)
    elif isinstance(x, str):
        yield x

ARN = "arn:aws:secretsmanager:us-east-1:123456789012:secret:"
TG, KIRO, RH = "/lowkey/env/kirocrew-telegram-bot-token", "/lowkey/env/kiro-api-key", "/lowkey/env/telegram-bot-token"
# (case name, parameters, the only secret ARNs the instance role may read)
cases = [
    ("no secret", {}, []),
    ("Telegram name", {"KirocrewTgBotTokenSecret": TG}, [ARN + TG + "-??????"]),
    ("Telegram ARN", {"KirocrewTgBotTokenSecret": ARN + TG + "-AbCdEf"}, [ARN + TG + "-AbCdEf"]),
    ("Kiro key name", {"KiroFromSecret": KIRO}, [ARN + KIRO + "-??????"]),
    ("Kiro key and Telegram", {"KiroFromSecret": KIRO, "KirocrewTgBotTokenSecret": TG},
     [ARN + KIRO + "-??????", ARN + TG + "-??????"]),
    ("roundhouse Telegram name", {"PackName": "roundhouse", "TelegramBotTokenSecret": RH}, [ARN + RH + "-??????"]),
]
errors = []
for profile in ("builder", "account_assistant", "personal_assistant"):
    for case, params, want in cases:
        where = "%s, %s" % (profile, case)
        docs = render(dict({"ProfileName": profile, "PackName": "kirocrew", "EnvironmentName": "env"}, **params))
        got, deny = [], None
        for name, doc in docs:
            stmts = aslist(doc.get("Statement", []))
            if not stmts:
                errors.append("%s: %s has no statement" % (where, name))
            for s in strings(doc):
                if s.endswith(":secret:*") or s.endswith(":secret:"):
                    errors.append("%s: %s has %s" % (where, name, s))
            for st in stmts:
                if "NotResource" in st and not aslist(st["NotResource"]):
                    errors.append("%s: %s has an empty NotResource" % (where, name))
                reads = any(a in ("*", "secretsmanager:*", "secretsmanager:GetSecretValue") for a in aslist(st.get("Action", [])))
                if name.startswith("InstanceRole/") and st["Effect"] == "Allow" and reads:
                    got += aslist(st["Resource"])
                if st.get("Sid") == "DenySecretValues":
                    deny = st
        if sorted(got) != sorted(want):
            errors.append("%s: instance role may read %r, want %r" % (where, sorted(got), sorted(want)))
        if profile == "account_assistant":
            if deny is None:
                errors.append("%s: no DenySecretValues" % where)
            elif want and sorted(aslist(deny.get("NotResource", []))) != sorted(want):
                errors.append("%s: deny exempts %r, want %r" % (where, deny.get("NotResource"), want))
            elif not want and deny.get("Resource") != "*":
                errors.append("%s: deny is not on Resource '*'" % where)
        elif deny is not None:
            errors.append("%s: DenySecretValues on a profile that is not account_assistant" % where)
print("; ".join(errors))
sys.exit(1 if errors else 0)
PY
)
rendered_secret_rc=$?
if [[ $rendered_secret_rc -eq 0 ]]; then
  pass "CFN template: no rendered policy has secret:* (3 profiles, 6 secret cases)"
elif [[ $rendered_secret_rc -eq 2 ]]; then
  printf "  - %s\n" "CFN template: rendered secret IAM check skipped (${rendered_secret_out})"
else
  fail_test "CFN template: rendered secret IAM: ${rendered_secret_out}"
fi

# A pack re-run can switch a KiroCrew box to Codex on Bedrock, so the role
# must carry the one action a Codex chat needs whatever harness the stack
# started with: non-builder profiles, that action only, account projects only.
codex_switch_out=$(python3 - "$CFN_TEMPLATE" <<'PY' 2>&1
import sys
try:
    import yaml
except ImportError:
    print("SKIP: pyyaml not installed")
    sys.exit(2)
yaml.add_multi_constructor("!", lambda l, suffix, n: {suffix: (
    l.construct_scalar(n) if isinstance(n, yaml.ScalarNode) else
    l.construct_sequence(n, deep=True) if isinstance(n, yaml.SequenceNode) else
    l.construct_mapping(n, deep=True))}, Loader=yaml.SafeLoader)
t = yaml.safe_load(open(sys.argv[1]))
errors = []
pol = t["Resources"].get("KiroCrewCodexSwitchPolicy", {})
if pol.get("Condition") != "KiroCrewNotBuilder":
    errors.append("KiroCrewCodexSwitchPolicy is missing or not under KiroCrewNotBuilder")
elif t["Conditions"].get("KiroCrewNotBuilder") != {"And": [{"Condition": "IsKiroCrew"}, {"Condition": "IsNotBuilder"}]}:
    errors.append("KiroCrewNotBuilder must be IsKiroCrew and IsNotBuilder only (no harness in it)")
else:
    props = pol["Properties"]
    want = [{"Sid": "BedrockMantleInference", "Effect": "Allow", "Action": "bedrock-mantle:CreateInference",
             "Resource": {"Sub": "arn:aws:bedrock-mantle:${BedrockRegion}:${AWS::AccountId}:project/*"}}]
    if props["PolicyDocument"]["Statement"] != want:
        errors.append("KiroCrewCodexSwitchPolicy must allow bedrock-mantle:CreateInference on this account's projects only")
    if props["Roles"] != [{"Ref": "InstanceRole"}]:
        errors.append("KiroCrewCodexSwitchPolicy is not on InstanceRole only")
print("; ".join(errors))
sys.exit(1 if errors else 0)
PY
)
codex_switch_rc=$?
if [[ $codex_switch_rc -eq 0 ]]; then
  pass "CFN template: KiroCrew non-builder role can run Codex on Bedrock after a harness switch (one action, account projects)"
elif [[ $codex_switch_rc -eq 2 ]]; then
  printf "  - %s\n" "CFN template: Codex switch IAM check skipped (${codex_switch_out})"
else
  fail_test "CFN template: Codex switch IAM: ${codex_switch_out}"
fi

# The bootstrap grant stays on the role for good, so it must name only what
# code on the box uses: four status parameters in the stack's region (write
# only, no delete) and the signal for this stack, not every stack.
bootstrap_ops_out=$(python3 - "$CFN_TEMPLATE" <<'PY' 2>&1
import sys
try:
    import yaml
except ImportError:
    print("SKIP: pyyaml not installed")
    sys.exit(2)
yaml.add_multi_constructor("!", lambda l, suffix, n: {suffix: (
    l.construct_scalar(n) if isinstance(n, yaml.ScalarNode) else
    l.construct_sequence(n, deep=True) if isinstance(n, yaml.SequenceNode) else
    l.construct_mapping(n, deep=True))}, Loader=yaml.SafeLoader)
t = yaml.safe_load(open(sys.argv[1]))
errors = []
pol = t["Resources"].get("BootstrapOperationsPolicy", {})
if pol.get("Condition") != "IsNotBuilder":
    errors.append("BootstrapOperationsPolicy is missing or not under IsNotBuilder")
else:
    props = pol["Properties"]
    arn = "arn:aws:ssm:${AWS::Region}:${AWS::AccountId}:parameter/loki/"
    want = [
        {"Sid": "BootstrapStatusParameters", "Effect": "Allow", "Action": "ssm:PutParameter",
         "Resource": [{"Sub": arn + n} for n in ("setup-status", "setup-step", "setup-log", "daily-driver")]},
        {"Sid": "BootstrapSignal", "Effect": "Allow", "Action": "cloudformation:SignalResource",
         "Resource": {"Ref": "AWS::StackId"}},
    ]
    if props["PolicyDocument"]["Statement"] != want:
        errors.append("BootstrapOperationsPolicy must allow only ssm:PutParameter on the four /loki/ status "
                      "parameters in the stack's region and cloudformation:SignalResource on this stack")
    if props["Roles"] != [{"Ref": "InstanceRole"}]:
        errors.append("BootstrapOperationsPolicy is not on InstanceRole only")
print("; ".join(errors))
sys.exit(1 if errors else 0)
PY
)
bootstrap_ops_rc=$?
if [[ $bootstrap_ops_rc -eq 0 ]]; then
  pass "CFN template: bootstrap grant is four /loki/ status parameters in the stack's region and this stack's signal only"
elif [[ $bootstrap_ops_rc -eq 2 ]]; then
  printf "  - %s\n" "CFN template: bootstrap grant check skipped (${bootstrap_ops_out})"
else
  fail_test "CFN template: bootstrap grant: ${bootstrap_ops_out}"
fi

# ── bash -n syntax checks on all modified shell scripts ───────────────────────
header "Test: bash -n syntax checks"

for script in "$INSTALL_SH" "${SCRIPT_DIR}/deploy/bootstrap.sh"; do
  if bash -n "$script" 2>/dev/null; then
    pass "bash -n $(basename $script): no syntax errors"
  else
    err=$(bash -n "$script" 2>&1)
    fail_test "bash -n $(basename $script): SYNTAX ERROR: $err"
  fi
done

# No profile but builder may read Parameter Store values. The SSM Agent does not
# need ssm:GetParameter: AWS's AmazonSSMManagedEC2InstanceDefaultPolicy has no
# such grant.
header "Test: non-builder profiles read no Parameter Store values, command output or instance consoles"
if grep -q 'policy/AmazonSSMManagedInstanceCore' "$CFN_TEMPLATE"; then
  fail_test "CFN template: AmazonSSMManagedInstanceCore grants ssm:GetParameter on every parameter"
else
  pass "CFN template: no AmazonSSMManagedInstanceCore"
fi
for action in ssm:GetParameter ssm:GetParameters ssm:GetParametersByPath ssm:GetParameterHistory \
              ssm:GetCommandInvocation ssm:ListCommandInvocations \
              ssm:GetAutomationExecution ssm:DescribeAutomationStepExecutions ssm:DescribeAutomationExecutions \
              ec2:GetConsoleOutput ec2:GetConsoleScreenshot; do
  if jq -e --arg a "$action" 'any(.Statement[]; .Effect == "Deny" and .Resource == "*" and (.Action | index($a)))' \
       "${PROFILES_DIR}/account_assistant_deny.json" >/dev/null \
     && sed -n '/^  AccountAssistantDenyPolicy:/,/^  PersonalAssistantPolicy:/p' "$CFN_TEMPLATE" | grep -qx "              - ${action}"; then
    pass "account_assistant is denied ${action} (template and profiles/)"
  else
    fail_test "account_assistant is not denied ${action} in the template and profiles/account_assistant_deny.json"
  fi
done

# ── Results ───────────────────────────────────────────────────────────────────
echo ""
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "  Profile Tests"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
printf "  \033[0;32mPassed:\033[0m  %d\n" "${PASS}"
printf "  \033[0;31mFailed:\033[0m  %d\n" "${FAIL}"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

if [[ "${FAIL}" -gt 0 ]]; then
  printf "\033[0;31m✗ %d test(s) failed\033[0m\n\n" "${FAIL}"
  exit 1
else
  printf "\033[0;32m✓ All profile tests passed\033[0m\n\n"
  exit 0
fi
