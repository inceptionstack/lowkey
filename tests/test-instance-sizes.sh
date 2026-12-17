#!/usr/bin/env bash
# tests/test-instance-sizes.sh — instance size table, picker, floors and guards
#
# Covers the INSTANCE_SIZES table in install.sh and everything derived from it:
#   1. Table shape and order (ends at a 64-vCPU machine)
#   2. arm64 only, and every type allowed by the CloudFormation template
#   3. Picker labels (type, vCPU, memory, "/mo" cost) and label -> type parsing
#   4. Cost formatting with thousands separators
#   5. Pack minimum floor for every pack minimum x every choice
#   6. --instance-type validation (good, bad, builder-only for other profiles)
#   7. Spend guard threshold, quota headroom comparison, Standard families
#   8. choose_instance_type / check_instance_capacity behaviour with fake gum + aws
#   9. Flag parsing in install.sh itself, help text and docs
#
# Needs no AWS, no gum and no tty.
# Run: bash tests/test-instance-sizes.sh

# shellcheck disable=SC2034  # variables below are read by the functions sourced from install.sh
set -uo pipefail   # no -e: assertions expect non-zero exits

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
INSTALL_SH="${REPO_ROOT}/install.sh"
TEMPLATE="${REPO_ROOT}/deploy/cloudformation/template.yaml"
REGISTRY="${REPO_ROOT}/packs/registry.json"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

PASS=0
FAIL=0
pass() { printf '  ✓ %s\n' "$1"; PASS=$((PASS + 1)); }
fail_test() { printf '  ✗ %s\n' "$1"; FAIL=$((FAIL + 1)); }
header() { printf '\n── %s ──\n' "$1"; }
assert_eq() {
  local description="$1" expected="$2" actual="$3"
  if [[ "$expected" == "$actual" ]]; then
    pass "$description"
  else
    fail_test "$description (expected: '$expected', actual: '$actual')"
  fi
}
assert_contains() {
  local description="$1" needle="$2" haystack="$3"
  if [[ "$haystack" == *"$needle"* ]]; then
    pass "$description"
  else
    fail_test "$description (missing: '$needle')"
  fi
}
assert_not_contains() {
  local description="$1" needle="$2" haystack="$3"
  if [[ "$haystack" != *"$needle"* ]]; then
    pass "$description"
  else
    fail_test "$description (unexpected: '$needle')"
  fi
}

# ── Load the table + pure helpers, and the functions that use them ───────────
FUNCTIONS="${WORK}/functions.sh"
sed -n '/^# >>> instance-sizes$/,/^# <<< instance-sizes$/p' "$INSTALL_SH" > "$FUNCTIONS"
for fn in pack_min_instance_type confirm_instance_spend pick_instance_size \
          choose_instance_type instance_vcpus_in_use check_instance_capacity; do
  sed -n "/^${fn}() {/,/^}/p" "$INSTALL_SH" >> "$FUNCTIONS"
done
if ! grep -q '^INSTANCE_SIZES=(' "$FUNCTIONS"; then
  echo "FATAL: could not extract the instance size table from install.sh" >&2
  exit 1
fi
# shellcheck source=/dev/null
source "$FUNCTIONS"

TYPES=()
for row in "${INSTANCE_SIZES[@]}"; do TYPES+=("${row%%|*}"); done
ALL_LABELS=()
for t in "${TYPES[@]}"; do ALL_LABELS+=("$(instance_size_label "$t")"); done
LAST_TYPE="${TYPES[$((${#TYPES[@]} - 1))]}"

# ============================================================================
header "Table shape and order"
# ============================================================================
[[ ${#INSTANCE_SIZES[@]} -ge 9 ]] \
  && pass "table has ${#INSTANCE_SIZES[@]} sizes" \
  || fail_test "table has only ${#INSTANCE_SIZES[@]} sizes (expected at least 9)"

shape_ok=true
for row in "${INSTANCE_SIZES[@]}"; do
  if ! [[ "$row" =~ ^[a-z0-9]+\.[a-z0-9]+\|[0-9]+\|[0-9]+\|[0-9]+\|[^\|]+\|(all|builder)$ ]]; then
    fail_test "malformed row: $row"
    shape_ok=false
  fi
done
$shape_ok && pass "every row is type|vcpu|mem|usd|tag|all-or-builder"

assert_eq "no duplicate types" "${#TYPES[@]}" "$(printf '%s\n' "${TYPES[@]}" | sort -u | wc -l | tr -d ' ')"

prev_vcpu=0; prev_mem=0; prev_usd=0; order_ok=true
for t in "${TYPES[@]}"; do
  v=$(instance_size_field "$t" 2); m=$(instance_size_field "$t" 3); u=$(instance_size_field "$t" 4)
  [[ "$v" -ge "$prev_vcpu" ]] || { fail_test "vCPU goes down at $t"; order_ok=false; }
  [[ "$m" -ge "$prev_mem" ]]  || { fail_test "memory goes down at $t"; order_ok=false; }
  [[ "$u" -gt "$prev_usd" ]]  || { fail_test "cost does not go up at $t"; order_ok=false; }
  prev_vcpu=$v; prev_mem=$m; prev_usd=$u
done
$order_ok && pass "vCPU and memory never go down, cost always goes up"

assert_eq "ladder ends at a 64-vCPU machine" "64" "$(instance_size_field "$LAST_TYPE" 2)"
[[ "$(instance_size_field "$LAST_TYPE" 3)" -ge 256 ]] \
  && pass "the biggest machine has at least 256GB" \
  || fail_test "the biggest machine has only $(instance_size_field "$LAST_TYPE" 3)GB"
assert_eq "smallest is t4g.medium" "t4g.medium" "${TYPES[0]}"
assert_eq "index of the smallest is 0" "0" "$(instance_size_index "${TYPES[0]}")"
assert_eq "index of the biggest" "$((${#TYPES[@]} - 1))" "$(instance_size_index "$LAST_TYPE")"

for t in t4g.medium t4g.large t4g.xlarge t4g.2xlarge m7g.2xlarge m7g.4xlarge m7g.8xlarge m7g.12xlarge m7g.16xlarge; do
  instance_size_is_valid "$t" && pass "ladder has $t" || fail_test "ladder is missing $t"
done

# Specs as published by AWS (Pricing API, us-east-1)
while read -r t v m; do
  assert_eq "$t is ${v} vCPU / ${m}GB" "${v}/${m}" "$(instance_size_field "$t" 2)/$(instance_size_field "$t" 3)"
done <<'SPECS'
t4g.medium 2 4
t4g.large 2 8
t4g.xlarge 4 16
t4g.2xlarge 8 32
m7g.2xlarge 8 32
m7g.4xlarge 16 64
m7g.8xlarge 32 128
m7g.12xlarge 48 192
m7g.16xlarge 64 256
SPECS

instance_size_field "x9.nope" 2 >/dev/null && fail_test "unknown type has no fields" || pass "unknown type has no fields"
instance_size_index "x9.nope" >/dev/null && fail_test "unknown type has no index" || pass "unknown type has no index"
instance_size_is_valid "" && fail_test "empty type is not valid" || pass "empty type is not valid"

# ============================================================================
header "Defaults and who may choose what"
# ============================================================================
assert_eq "builder default" "t4g.xlarge" "$(instance_size_default_for_profile builder)"
assert_eq "account_assistant default" "t4g.medium" "$(instance_size_default_for_profile account_assistant)"
assert_eq "personal_assistant default" "t4g.medium" "$(instance_size_default_for_profile personal_assistant)"
assert_eq "unknown profile falls back to the builder default" "t4g.xlarge" "$(instance_size_default_for_profile "")"
instance_size_is_valid "$INSTANCE_SIZE_DEFAULT" && pass "default is in the table" || fail_test "default is not in the table"
instance_size_is_valid "$INSTANCE_SIZE_ASSISTANT" && pass "assistant default is in the table" || fail_test "assistant default is not in the table"
assert_eq "the default row is tagged recommended" "recommended" "$(instance_size_field "$INSTANCE_SIZE_DEFAULT" 5)"
instance_size_builder_only "$INSTANCE_SIZE_DEFAULT" && fail_test "default is open to every profile" || pass "default is open to every profile"

assert_eq "builder may choose the whole ladder" "${TYPES[*]}" "$(instance_size_choices builder | tr '\n' ' ' | sed 's/ $//')"
for p in account_assistant personal_assistant; do
  assert_eq "$p keeps the three small sizes" "t4g.medium t4g.large t4g.xlarge" \
    "$(instance_size_choices "$p" | tr '\n' ' ' | sed 's/ $//')"
  for t in $(instance_size_choices "$p"); do
    [[ "$(instance_size_field "$t" 4)" -le "$INSTANCE_SPEND_CONFIRM_USD" ]] \
      || fail_test "$p is offered an expensive size: $t"
  done
done
instance_size_builder_only "$LAST_TYPE" && pass "the monster is builder-only" || fail_test "the monster is builder-only"

# ============================================================================
header "arm64 only, and allowed by the CloudFormation template"
# ============================================================================
ALLOWED=$(awk '
  /^  InstanceType:/ { in_param = 1; next }
  in_param && /^  [A-Za-z]/ { exit }
  in_param && /AllowedValues:/ { in_list = 1; next }
  in_param && in_list && /^ *- / { sub(/^ *- */, ""); print }
' "$TEMPLATE")
[[ -n "$ALLOWED" ]] && pass "template InstanceType AllowedValues parsed ($(wc -l <<< "$ALLOWED" | tr -d ' ') types)" \
  || fail_test "could not parse InstanceType AllowedValues from the template"

for t in "${TYPES[@]}"; do
  grep -Fxq "$t" <<< "$ALLOWED" && pass "template allows $t" || fail_test "template does not allow $t"
done

# Graviton families carry a "g" after the generation digit: t4g, m7g, c7g, m7gd, r8g
is_arm64_type() { [[ "$1" =~ ^[a-z]+[0-9]+g[a-z]*\.[a-z0-9]+$ ]]; }
for t in "${TYPES[@]}"; do
  is_arm64_type "$t" && pass "$t is arm64 Graviton" || fail_test "$t is not an arm64 Graviton type"
done
while IFS= read -r t; do
  is_arm64_type "$t" || fail_test "template allows a non-arm64 type: $t"
done <<< "$ALLOWED"
is_arm64_type "m7i.2xlarge" && fail_test "arm64 rule rejects x86 (m7i)" || pass "arm64 rule rejects x86 (m7i)"
is_arm64_type "t3.large"    && fail_test "arm64 rule rejects x86 (t3)"  || pass "arm64 rule rejects x86 (t3)"
is_arm64_type "m7a.large"   && fail_test "arm64 rule rejects x86 (m7a)" || pass "arm64 rule rejects x86 (m7a)"
assert_contains "the AMI is arm64" "al2023-ami-kernel-6.1-arm64" "$(cat "$TEMPLATE")"
assert_eq "template default is the table default" "$INSTANCE_SIZE_DEFAULT" \
  "$(awk '/^  InstanceType:/ {f=1} f && /Default:/ {print $2; exit}' "$TEMPLATE")"

# ============================================================================
header "Cost formatting"
# ============================================================================
assert_eq "format_usd 0" "0" "$(format_usd 0)"
assert_eq "format_usd 25" "25" "$(format_usd 25)"
assert_eq "format_usd 999" "999" "$(format_usd 999)"
assert_eq "format_usd 1000" "1,000" "$(format_usd 1000)"
assert_eq "format_usd 1906" "1,906" "$(format_usd 1906)"
assert_eq "format_usd 12345" "12,345" "$(format_usd 12345)"
assert_eq "format_usd 123456" "123,456" "$(format_usd 123456)"
assert_eq "format_usd 1234567" "1,234,567" "$(format_usd 1234567)"
assert_eq "cost of t4g.medium" '~$25/mo' "$(instance_size_cost t4g.medium)"
assert_eq "cost of m7g.12xlarge" '~$1,430/mo' "$(instance_size_cost m7g.12xlarge)"
assert_eq "cost of m7g.16xlarge" '~$1,906/mo' "$(instance_size_cost m7g.16xlarge)"
instance_size_cost "x9.nope" >/dev/null && fail_test "no cost for an unknown type" || pass "no cost for an unknown type"

# Monthly cost = us-east-1 on-demand hourly x 730, to the dollar. Hourly prices
# from the AWS Pricing API on 2026-12-15; update both when AWS changes them.
while read -r t hourly; do
  expected=$(awk -v h="$hourly" 'BEGIN { printf "%.0f", h * 730 }')
  assert_eq "$t monthly cost is \$${hourly}/h x 730" "$expected" "$(instance_size_field "$t" 4)"
done <<'PRICES'
t4g.medium 0.0336
t4g.large 0.0672
t4g.xlarge 0.1344
t4g.2xlarge 0.2688
m7g.2xlarge 0.3264
m7g.4xlarge 0.6528
m7g.8xlarge 1.3056
m7g.12xlarge 1.9584
m7g.16xlarge 2.6112
PRICES

# ============================================================================
header "Picker labels and label -> type parsing"
# ============================================================================
for t in "${TYPES[@]}"; do
  label=$(instance_size_label "$t")
  # The exact expression the picker uses to get the type back
  assert_eq "label round-trips: $t" "$t" "${label%%  *}"
  assert_contains "label has vCPU: $t" "$(instance_size_field "$t" 2) vCPU" "$label"
  assert_contains "label has memory: $t" "$(instance_size_field "$t" 3)GB" "$label"
  assert_contains "label has monthly cost: $t" "$(instance_size_cost "$t")" "$label"
  assert_contains "label has the tag: $t" "$(instance_size_field "$t" 5)" "$label"
  [[ "$label" =~ ^[a-z0-9.]+\ +—\ +[0-9]+\ vCPU,\ +[0-9]+GB\ +~\$[0-9,]+/mo\ +[^\ ] ]] \
    && pass "label format: $label" || fail_test "label format is off: '$label'"
  [[ "$label" == "${label%[[:space:]]}" && "$label" != *$'\n'* ]] \
    && pass "label has no trailing space or newline: $t" || fail_test "label has trailing whitespace: '$label'"
  assert_not_contains "tag has no double space (would break parsing): $t" "  " "$(instance_size_field "$t" 5)"
done
assert_eq "labels are unique" "${#TYPES[@]}" \
  "$(for t in "${TYPES[@]}"; do instance_size_label "$t"; done | sort -u | wc -l | tr -d ' ')"
assert_eq "monster label" 'm7g.16xlarge  — 64 vCPU, 256GB  ~$1,906/mo  monster: lots of agents' "$(instance_size_label m7g.16xlarge)"
assert_eq "default label" 't4g.xlarge    —  4 vCPU,  16GB  ~$98/mo     recommended' "$(instance_size_label t4g.xlarge)"
instance_size_label "x9.nope" >/dev/null && fail_test "no label for an unknown type" || pass "no label for an unknown type"
assert_eq "summary line" 'm7g.16xlarge (64 vCPU, 256GB, ~$1,906/mo)' "$(instance_size_summary m7g.16xlarge)"
assert_eq "summary of an unknown type is the type" "x9.nope" "$(instance_size_summary x9.nope)"

header "Root disk: 500 GB for builder, 40 GB for the others, same numbers as the template"
assert_eq "builder gets 500 GB" "500" "$(root_disk_gb_for_profile builder)"
assert_eq "account_assistant keeps 40 GB" "40" "$(root_disk_gb_for_profile account_assistant)"
assert_eq "personal_assistant keeps 40 GB" "40" "$(root_disk_gb_for_profile personal_assistant)"
assert_eq "builder disk line has size and cost" '500 GB encrypted gp3, ~$40/mo' "$(root_disk_summary builder)"
assert_eq "assistant disk line has size and cost" '40 GB encrypted gp3, ~$3/mo' "$(root_disk_summary account_assistant)"
root_param=$(sed -n '/^  RootVolumeSize:$/,/^$/p' "$TEMPLATE")
assert_contains "template: RootVolumeSize defaults to 0 (pick by profile)" "Default: 0" "$root_param"
assert_contains "template: root disk is builder ${ROOT_DISK_GB_BUILDER}, others ${ROOT_DISK_GB_OTHER}" \
  "- !If [IsBuilder, ${ROOT_DISK_GB_BUILDER}, ${ROOT_DISK_GB_OTHER}]" "$(cat "$TEMPLATE")"
assert_contains "template: an explicit RootVolumeSize still wins" "              - !Ref RootVolumeSize" "$(cat "$TEMPLATE")"
root_map=$(sed -n '/^        - DeviceName: \/dev\/xvda$/,/^        - !If$/p' "$TEMPLATE")
assert_contains "template: root disk is gp3" "VolumeType: gp3" "$root_map"
assert_contains "template: root disk is encrypted" "Encrypted: true" "$root_map"
assert_contains "template: a root size from 1 to 19 is refused" 'AssertDescription: "RootVolumeSize must be 0 (pick by profile) or at least 20."' "$(cat "$TEMPLATE")"
# The installer passes the number, so the stack stores 500 or 40 and a later
# change of ProfileName cannot change the disk size (that would replace the instance).
assert_contains "installer passes RootVolumeSize right after InstanceType" " InstanceType RootVolumeSize " "$(sed -n '/^PARAM_CFN_NAMES=/p' "$INSTALL_SH")"
assert_contains "installer passes the size of the chosen profile" \
  $'    "$INSTANCE_TYPE"\n    "$(root_disk_gb_for_profile "$PROFILE_NAME")"\n' "$(cat "$INSTALL_SH")"
assert_contains "review screen shows the root disk and its cost" \
  'summary+="Root disk     $(root_disk_summary "${PROFILE_NAME:-}")' "$(cat "$INSTALL_SH")"
assert_contains "size picker shows the root disk and its cost" \
  'root disk of $(root_disk_summary "$profile")' "$(cat "$INSTALL_SH")"

header "Data disk: none on builder, none for packs that do not mount it"
BOOTSTRAP_SH="${REPO_ROOT}/deploy/bootstrap.sh"
template_text=$(cat "$TEMPLATE")
for pack in $(jq -r '.packs | keys[]' "$REGISTRY"); do
  registry_gb=$(jq -r --arg p "$pack" '.packs[$p].data_volume_gb // 0' "$REGISTRY")
  assert_eq "builder + $pack: no data disk" "0" "$(data_disk_gb_for builder "$pack")"
  for profile in account_assistant personal_assistant; do
    assert_eq "$profile + $pack: the registry's data_volume_gb ($registry_gb)" "$registry_gb" "$(data_disk_gb_for "$profile" "$pack")"
  done
  # The template's own pick (DataVolumeSize -1) must name the same packs.
  if [[ "$registry_gb" != "0" ]]; then
    assert_contains "template: PackUsesDataVolume names $pack" "    - !Equals [!Ref PackName, '$pack']" \
      "$(sed -n '/^  PackUsesDataVolume: !Or$/,/^  HasDataVolume:/p' "$TEMPLATE")"
  fi
done
assert_eq "template: PackUsesDataVolume names no other pack" \
  "$(jq -r '[.packs[] | select((.data_volume_gb // 0) > 0)] | length' "$REGISTRY")" \
  "$(sed -n '/^  PackUsesDataVolume: !Or$/,/^  HasDataVolume:/p' "$TEMPLATE" | grep -c "Equals \[!Ref PackName")"
assert_eq "no data disk line" "none (everything lives on the root disk)" "$(data_disk_summary builder openclaw)"
assert_eq "data disk line has size and cost" '80 GB encrypted gp3, ~$6/mo (holds ~/.openclaw, kept after uninstall)' \
  "$(data_disk_summary personal_assistant openclaw)"
data_param=$(sed -n '/^  DataVolumeSize:$/,/^$/p' "$TEMPLATE")
assert_contains "template: DataVolumeSize defaults to -1 (pick by profile and pack)" "Default: -1" "$data_param"
assert_contains "template: DataVolumeSize may be -1" "MinValue: -1" "$data_param"
assert_contains "template: the pick is non-builder and a pack that mounts it" \
  $'    - !And\n      - !Condition AutoDataVolumeSize\n      - !Condition IsNotBuilder\n      - !Condition PackUsesDataVolume\n' "$template_text"
# A stack made before this default stores 80: it must keep its disk, same size.
assert_contains "template: a stored size above 0 keeps the disk on any profile" \
  $'    - !Not\n      - !Or\n        - !Condition AutoDataVolumeSize\n        - !Equals [!Ref DataVolumeSize, 0]\n' "$template_text"
assert_contains "template: a stored size is used as it is, the pick is ${DATA_DISK_GB}" \
  "VolumeSize: !If [AutoDataVolumeSize, ${DATA_DISK_GB}, !Ref DataVolumeSize]" "$template_text"
data_map=$(sed -n '/^          - DeviceName: \/dev\/sdb$/,/^          - !Ref AWS::NoValue$/p' "$TEMPLATE")
assert_contains "template: data disk is gp3" "VolumeType: gp3" "$data_map"
assert_contains "template: data disk is encrypted" "Encrypted: true" "$data_map"
assert_contains "installer passes DataVolumeSize right after RootVolumeSize" " RootVolumeSize DataVolumeSize " "$(sed -n '/^PARAM_CFN_NAMES=/p' "$INSTALL_SH")"
assert_contains "installer passes the data disk of the chosen profile and pack" \
  $'    "$(root_disk_gb_for_profile "$PROFILE_NAME")"\n    "$(data_disk_gb_for "$PROFILE_NAME" "$PACK_NAME")"\n' "$(cat "$INSTALL_SH")"
assert_contains "review screen shows the data disk" \
  'summary+="Data disk     $(data_disk_summary "${PROFILE_NAME:-}" "${PACK_NAME:-}")' "$(cat "$INSTALL_SH")"
# OpenClaw or Troika on a machine with no data disk (builder): bootstrap must not
# wait for one or call it a failure, and ~/.openclaw is made on the root disk.
mount_block=$(sed -n '/^# ---- Mount data volume ----$/,/^# ----.*User setup\|^# ---- [A-Z]/p' "$BOOTSTRAP_SH" | sed -n '1,/^fi$/p')
assert_contains "bootstrap: no data disk is not a failure" "the pack's data folder stays on the root disk" "$mount_block"
assert_not_contains "bootstrap: no FAIL line for a missing data disk" "Data volume not found" "$(cat "$BOOTSTRAP_SH")"
assert_not_contains "bootstrap: no wait for a data disk" "Waiting for data volume" "$(cat "$BOOTSTRAP_SH")"
assert_contains "bootstrap: without /mnt/ebs-data, ~/.openclaw is made on the root disk" \
  $'else\n  mkdir -p "${OC_HOME}/.openclaw"\n  chmod 700 "${OC_HOME}/.openclaw"' \
  "$(sed -n '/^step "Data Volume Mount"$/,/^fi$/p' "$BOOTSTRAP_SH")"

assert_contains "price note says us-east-1" "us-east-1" "$INSTANCE_PRICE_NOTE"
assert_contains "price note says on-demand" "on-demand" "$INSTANCE_PRICE_NOTE"
assert_contains "price note says 24/7" "24/7" "$INSTANCE_PRICE_NOTE"
assert_contains "price note says compute only" "compute only" "$INSTANCE_PRICE_NOTE"

# ============================================================================
header "Pack minimum floor"
# ============================================================================
PACK_MINS=$(jq -r '[.defaults.instance_type] + [.packs[].instance_type] | map(select(. != null)) | unique | .[]' "$REGISTRY")
[[ -n "$PACK_MINS" ]] && pass "registry pack minimums: $(tr '\n' ' ' <<< "$PACK_MINS")" || fail_test "no pack minimums found in the registry"

while IFS='|' read -r pack min; do
  instance_size_is_valid "$min" && pass "pack minimum is in the table: ${pack} → ${min}" \
    || fail_test "pack minimum is not in the table: ${pack} → ${min}"
done < <(jq -r '.packs | to_entries[] | select(.value.instance_type != null) | "\(.key)|\(.value.instance_type)"' "$REGISTRY")

# Every pack minimum (and every table type as a would-be minimum) x every choice
floor_ok=true; floor_cases=0
for floor in $PACK_MINS "${TYPES[@]}"; do
  fidx=$(instance_size_index "$floor")
  for choice in "${TYPES[@]}"; do
    cidx=$(instance_size_index "$choice")
    result=$(instance_size_apply_floor "$choice" "$floor")
    ridx=$(instance_size_index "$result")
    expected_idx=$(( cidx > fidx ? cidx : fidx ))
    floor_cases=$((floor_cases + 1))
    if [[ "$ridx" != "$expected_idx" ]]; then
      fail_test "floor $floor x choice $choice gave $result"; floor_ok=false
    fi
    if [[ "$ridx" -lt "$cidx" ]]; then
      fail_test "floor $floor downgraded $choice to $result"; floor_ok=false
    fi
  done
done
$floor_ok && pass "floor x choice: ${floor_cases} combinations give the bigger of the two, never a downgrade"

assert_eq "floor bumps a smaller choice" "t4g.xlarge" "$(instance_size_apply_floor t4g.medium t4g.xlarge)"
assert_eq "floor leaves an equal choice" "t4g.large" "$(instance_size_apply_floor t4g.large t4g.large)"
assert_eq "floor never downgrades the monster" "m7g.16xlarge" "$(instance_size_apply_floor m7g.16xlarge t4g.xlarge)"
assert_eq "t4g.2xlarge is not downgraded by a t4g.xlarge floor" "t4g.2xlarge" "$(instance_size_apply_floor t4g.2xlarge t4g.xlarge)"
assert_eq "empty floor changes nothing" "t4g.medium" "$(instance_size_apply_floor t4g.medium "")"
assert_eq "unknown floor changes nothing" "t4g.medium" "$(instance_size_apply_floor t4g.medium x9.nope)"
assert_eq "unknown choice is passed through" "x9.nope" "$(instance_size_apply_floor x9.nope t4g.large)"

# Sizes below the floor are not choosable, for every profile and every minimum
choices_ok=true
for profile in builder account_assistant personal_assistant; do
  for floor in $PACK_MINS "${TYPES[@]}"; do
    fidx=$(instance_size_index "$floor")
    listed=$(instance_size_choices "$profile" "$floor")
    [[ -n "$listed" ]] || { fail_test "no choices for $profile with floor $floor"; choices_ok=false; }
    grep -Fxq "$floor" <<< "$listed" || { fail_test "floor $floor is not choosable for $profile"; choices_ok=false; }
    while IFS= read -r t; do
      [[ "$(instance_size_index "$t")" -ge "$fidx" ]] \
        || { fail_test "$t is choosable below floor $floor ($profile)"; choices_ok=false; }
      if [[ "$profile" != "builder" && "$t" != "$floor" ]] && instance_size_builder_only "$t"; then
        fail_test "$profile is offered builder-only $t (floor $floor)"; choices_ok=false
      fi
    done <<< "$listed"
  done
done
$choices_ok && pass "choices never go below the floor, the floor is always choosable, assistants get no builder-only size"
assert_eq "builder with a t4g.xlarge floor starts at t4g.xlarge" "t4g.xlarge" "$(instance_size_choices builder t4g.xlarge | head -1)"
assert_eq "assistant with a t4g.large floor" "t4g.large t4g.xlarge" \
  "$(instance_size_choices account_assistant t4g.large | tr '\n' ' ' | sed 's/ $//')"

# ============================================================================
header "--instance-type validation"
# ============================================================================
for t in "${TYPES[@]}"; do
  out=$(instance_size_validate "$t" builder); rc=$?
  assert_eq "builder may ask for $t" "0:" "${rc}:${out}"
  out=$(instance_size_validate "$t" ""); rc=$?
  assert_eq "$t is valid before the profile is known" "0:" "${rc}:${out}"
done
for p in account_assistant personal_assistant; do
  for t in t4g.medium t4g.large t4g.xlarge; do
    instance_size_validate "$t" "$p" >/dev/null && pass "$p may ask for $t" || fail_test "$p may ask for $t"
  done
  for t in t4g.2xlarge m7g.2xlarge m7g.4xlarge m7g.8xlarge m7g.12xlarge m7g.16xlarge; do
    out=$(instance_size_validate "$t" "$p"); rc=$?
    assert_eq "$p asking for $t is refused (rc 2)" "2" "$rc"
    assert_contains "$p/$t: message names --profile builder" "--profile builder" "$out"
  done
done
out=$(instance_size_validate "m7g.16xlarge" personal_assistant)
assert_contains "builder-only message lists what the profile can have" "t4g.medium t4g.large t4g.xlarge" "$out"

for bad in "x9.nope" "t3.large" "m7i.16xlarge" "m7g.metal" "T4G.XLARGE" "t4g.xlarge " "m7g" ""; do
  out=$(instance_size_validate "$bad" builder); rc=$?
  assert_eq "unknown type '$bad' is refused (rc 1)" "1" "$rc"
done
out=$(instance_size_validate "m7i.16xlarge" builder)
for t in "${TYPES[@]}"; do
  assert_contains "unknown-type message lists $t" "$t" "$out"
done
assert_contains "unknown-type message names the bad type" "m7i.16xlarge" "$out"

# ============================================================================
header "Spend guard threshold"
# ============================================================================
assert_eq "threshold is \$300 a month" "300" "$INSTANCE_SPEND_CONFIRM_USD"
for t in "${TYPES[@]}"; do
  usd=$(instance_size_field "$t" 4)
  if [[ "$usd" -gt 300 ]]; then
    instance_size_needs_confirm "$t" && pass "$t (\$${usd}/mo) asks for a confirm" || fail_test "$t (\$${usd}/mo) should ask for a confirm"
  else
    instance_size_needs_confirm "$t" && fail_test "$t (\$${usd}/mo) should not ask for a confirm" || pass "$t (\$${usd}/mo) needs no confirm"
  fi
done
instance_size_needs_confirm t4g.xlarge && fail_test "the default needs no confirm" || pass "the default needs no confirm"
instance_size_needs_confirm m7g.2xlarge && fail_test "m7g.2xlarge (\$238) is under the threshold" || pass "m7g.2xlarge (\$238) is under the threshold"
instance_size_needs_confirm m7g.4xlarge && pass "m7g.4xlarge (\$477) is over the threshold" || fail_test "m7g.4xlarge (\$477) is over the threshold"
instance_size_needs_confirm x9.nope && fail_test "unknown type needs no confirm" || pass "unknown type needs no confirm"
(
  INSTANCE_SIZES=("a1g.one|1|1|300|at|all" "a1g.two|1|1|301|over|all")
  instance_size_needs_confirm a1g.one && exit 1
  instance_size_needs_confirm a1g.two || exit 1
) && pass "boundary: exactly \$300 passes, \$301 asks" || fail_test "boundary: exactly \$300 passes, \$301 asks"

# ============================================================================
header "Quota comparison"
# ============================================================================
quota_rc() { instance_quota_covers "$1" "$2"; echo $?; }
assert_eq "64 vCPU fits a 64.0 quota" "0" "$(quota_rc 64 64.0)"
assert_eq "64 vCPU fits a 1152.0 quota" "0" "$(quota_rc 64 1152.0)"
assert_eq "64 vCPU does not fit a 32.0 quota" "1" "$(quota_rc 64 32.0)"
assert_eq "16 vCPU does not fit a 5.0 quota" "1" "$(quota_rc 16 5.0)"
assert_eq "4 vCPU fits a 5 quota (no decimal)" "0" "$(quota_rc 4 5)"
assert_eq "4 vCPU does not fit a 0.0 quota" "1" "$(quota_rc 4 0.0)"
assert_eq "empty quota is unknown" "2" "$(quota_rc 4 "")"
assert_eq "'None' quota is unknown" "2" "$(quota_rc 4 None)"
assert_eq "error text is unknown" "2" "$(quota_rc 4 "An error occurred")"
assert_eq "bad need is unknown" "2" "$(quota_rc "" 32.0)"
assert_eq "quota code" "L-1216C47A" "$INSTANCE_VCPU_QUOTA_CODE"

# Headroom: need is compared with limit - in use
quota_left_rc() { instance_quota_covers "$1" "$2" "$3"; echo $?; }
assert_eq "headroom: enough left" "0" "$(quota_left_rc 64 1152.0 112)"
assert_eq "headroom: exactly enough left" "0" "$(quota_left_rc 64 128.0 64)"
assert_eq "headroom: one short" "1" "$(quota_left_rc 64 128.0 65)"
assert_eq "headroom: limit fits, usage does not" "1" "$(quota_left_rc 4 5.0 4)"
assert_eq "headroom: usage over the limit" "1" "$(quota_left_rc 4 5.0 8)"
assert_eq "headroom: CloudWatch decimal usage" "0" "$(quota_left_rc 4 8.0 4.0)"
assert_eq "headroom: unreadable usage compares with the limit" "0" "$(quota_left_rc 64 64.0 None)"
assert_eq "headroom: unreadable limit is unknown" "2" "$(quota_left_rc 4 "" 0)"

for t in t4g.xlarge m7g.16xlarge c7i.8xlarge r7g.large a1.large d3.xlarge h1.2xlarge i4i.large im4gn.large z1d.large; do
  instance_type_is_standard "$t" && pass "$t counts against the Standard quota" || fail_test "$t counts against the Standard quota"
done
for t in g5.xlarge p4d.24xlarge x2gd.large f1.2xlarge u-6tb1.metal inf2.xlarge trn1.2xlarge dl1.24xlarge hpc7g.4xlarge mac2.metal vt1.3xlarge; do
  instance_type_is_standard "$t" && fail_test "$t does not count against the Standard quota" || pass "$t does not count against the Standard quota"
done

# ============================================================================
header "choose_instance_type (fake gum, no tty)"
# ============================================================================
# Stubs for the installer helpers the functions call
MSG_LOG="${WORK}/messages"
GUM_LOG="${WORK}/gum-calls"
info() { echo "INFO $1" >> "$MSG_LOG"; }
ok()   { echo "OK $1" >> "$MSG_LOG"; }
warn() { echo "WARN $1" >> "$MSG_LOG"; }
fail() { echo "FAIL $1" >> "$MSG_LOG"; exit 1; }
RED=""; DIM=""; NC=""
GUM="gum-not-installed"
# Scripted answers: PICK_ANSWERS = types to pick in order ("" = Escape,
# ENTER = press Enter without moving the cursor), CONFIRM_ANSWERS = yes/no in order.
MAX_PICKER_CALLS=10   # a scenario that keeps looping fails instead of hanging

# The row real gum's cursor starts on: gum reads --selected as a comma-separated
# list ("\," is a literal comma) and starts on the first option that is in it;
# when nothing matches, the cursor is on the first row.
# Usage: gum_cursor_row <the arguments after "$GUM">
gum_cursor_row() {
  local selected="" opts=() piece opt
  while [[ $# -gt 0 ]]; do
    case "$1" in
      choose) shift ;;
      --header) shift 2 ;;
      --selected) selected="$2"; shift 2 ;;
      *) opts+=("$1"); shift ;;
    esac
  done
  selected="${selected//\\,/$'\x01'}"
  local pieces=()
  IFS=',' read -r -a pieces <<< "$selected"
  for opt in "${opts[@]}"; do
    for piece in "${pieces[@]}"; do
      if [[ "${piece//$'\x01'/,}" == "$opt" ]]; then echo "$opt"; return 0; fi
    done
  done
  echo "${opts[0]:-}"
}

_gum_or_die() {
  local __var="$1"; shift
  printf '%s\n' "$*" >> "$GUM_LOG"
  local n; n=$(cat "${WORK}/pick-n" 2>/dev/null || echo 0)
  echo $((n + 1)) > "${WORK}/pick-n"
  if [[ "$n" -ge "$MAX_PICKER_CALLS" ]]; then
    echo "FAIL fake gum: the picker was shown more than ${MAX_PICKER_CALLS} times" >> "$MSG_LOG"
    exit 1
  fi
  local want="${PICK_ANSWERS[$n]:-}"
  if [[ -z "$want" ]]; then printf -v "$__var" '%s' ""; return 1; fi
  if [[ "$want" == "ENTER" ]]; then
    shift   # drop "$GUM"
    printf -v "$__var" '%s' "$(gum_cursor_row "$@")"
    return 0
  fi
  # Answer with the offered row that starts with the wanted type, as gum would
  local arg
  for arg in "$@"; do
    if [[ "${arg%%  *}" == "$want" && "$arg" == *"vCPU"* ]]; then printf -v "$__var" '%s' "$arg"; return 0; fi
  done
  printf -v "$__var" '%s' "NOT-OFFERED ${want}"
}
confirm() {
  echo "CONFIRM $1" >> "$MSG_LOG"
  [[ "$AUTO_YES" == true ]] && return 0
  local n; n=$(cat "${WORK}/confirm-n" 2>/dev/null || echo 0)
  echo $((n + 1)) > "${WORK}/confirm-n"
  [[ "${CONFIRM_ANSWERS[$n]:-no}" == "yes" ]]
}
confirm_or_abort() { confirm "$@" || { echo "ABORTED" >> "$MSG_LOG"; exit 0; }; }

# run_choose <mode> — runs in a subshell, prints "rc=<n> type=<INSTANCE_TYPE>"
run_choose() {
  : > "$MSG_LOG"; : > "$GUM_LOG"; rm -f "${WORK}/pick-n" "${WORK}/confirm-n"
  (
    set -euo pipefail   # as install.sh runs it
    INSTANCE_TYPE="unset"
    choose_instance_type "$1" >/dev/null
    echo "rc=0 type=${INSTANCE_TYPE}"
  ) || echo "rc=1 type="
}
reset_state() {
  _PACK_REGISTRY="$REGISTRY"
  PACK_NAME="hermes"; PROFILE_NAME="builder"
  AUTO_YES=false; PRESELECT_INSTANCE_TYPE=""; _PREV_INSTANCE_TYPE=""; DEPLOY_REGION=""
  PICK_ANSWERS=(); CONFIRM_ANSWERS=()
}
gum_calls() { grep -c . "$GUM_LOG" || true; }

# pack_min_instance_type
reset_state
PACK_NAME="openclaw";    assert_eq "pack minimum: openclaw" "t4g.xlarge" "$(pack_min_instance_type)"
PACK_NAME="claude-code"; assert_eq "pack minimum: claude-code" "t4g.large" "$(pack_min_instance_type)"
PACK_NAME="bedrockify";  assert_eq "pack minimum: none set" "" "$(pack_min_instance_type)"
PACK_NAME="no-such-pack"; assert_eq "pack minimum: unknown pack" "" "$(pack_min_instance_type)"
PACK_NAME="openclaw"; _PACK_REGISTRY=""; assert_eq "pack minimum: no registry" "" "$(pack_min_instance_type)"
echo '{"packs":{"weird":{"instance_type":"m7i.large"}}}' > "${WORK}/weird.json"
PACK_NAME="weird"; _PACK_REGISTRY="${WORK}/weird.json"
assert_eq "pack minimum outside the table is ignored" "" "$(pack_min_instance_type)"

# -y: today's defaults, no prompt
for combo in "builder|hermes|t4g.xlarge" "account_assistant|hermes|t4g.medium" "personal_assistant|hermes|t4g.medium" \
             "account_assistant|claude-code|t4g.large" "personal_assistant|openclaw|t4g.xlarge" "builder|troika|t4g.xlarge"; do
  IFS='|' read -r profile pack expected <<< "$combo"
  for mode in simple advanced; do
    reset_state; AUTO_YES=true; PROFILE_NAME="$profile"; PACK_NAME="$pack"
    assert_eq "-y ${mode}: ${profile} + ${pack} → ${expected}" "rc=0 type=${expected}" "$(run_choose "$mode")"
    assert_eq "-y ${mode}: ${profile} + ${pack}: no picker" "0" "$(gum_calls)"
  done
done
reset_state; AUTO_YES=true; PROFILE_NAME="account_assistant"; PACK_NAME="openclaw"
run_choose simple >/dev/null
assert_contains "floor bump is announced" "openclaw requires t4g.xlarge minimum" "$(cat "$MSG_LOG")"

# Simple mode, interactive: only builder gets the picker
for profile in account_assistant personal_assistant; do
  reset_state; PROFILE_NAME="$profile"; PICK_ANSWERS=(t4g.xlarge)
  assert_eq "simple interactive: ${profile} keeps t4g.medium" "rc=0 type=t4g.medium" "$(run_choose simple)"
  assert_eq "simple interactive: ${profile} gets no picker" "0" "$(gum_calls)"
done

reset_state; PICK_ANSWERS=(m7g.2xlarge)
assert_eq "simple interactive: builder picks m7g.2xlarge" "rc=0 type=m7g.2xlarge" "$(run_choose simple)"
assert_eq "simple interactive: builder sees one picker" "1" "$(gum_calls)"
picker_args=$(cat "$GUM_LOG")
for t in "${TYPES[@]}"; do
  assert_contains "builder picker offers $t with its cost" "$(instance_size_label "$t")" "$picker_args"
done
assert_contains "builder picker starts on the default" "--selected $(instance_size_selected_arg t4g.xlarge)" "$picker_args"
assert_eq "cheap size asks for no confirm" "0" "$(grep -c '^CONFIRM' "$MSG_LOG" || true)"

# The cursor must really start on the default. gum splits --selected on
# commas, and every label has some, so they have to be escaped.
for t in "${TYPES[@]}"; do
  sel=$(instance_size_selected_arg "$t")
  if [[ "$sel" =~ (^|[^\\]), ]]; then
    fail_test "--selected value for $t has an unescaped comma: $sel"
  else
    pass "--selected value for $t has no unescaped comma"
  fi
  assert_eq "--selected value for $t is its label once gum unescapes it" "$(instance_size_label "$t")" "${sel//\\,/,}"
  assert_eq "gum's cursor starts on $t when it is the default" "$(instance_size_label "$t")" \
    "$(gum_cursor_row choose --header "Instance size" --selected "$sel" "${ALL_LABELS[@]}")"
done
assert_eq "fake gum: an unescaped label leaves the cursor on the first row (as real gum does)" \
  "$(instance_size_label t4g.medium)" \
  "$(gum_cursor_row choose --header "Instance size" --selected "$(instance_size_label t4g.xlarge)" "${ALL_LABELS[@]}")"

reset_state; PICK_ANSWERS=(ENTER)
assert_eq "simple interactive: builder presses Enter → the default t4g.xlarge" "rc=0 type=t4g.xlarge" "$(run_choose simple)"
for pack in codex-cli kiro-cli hermes roundhouse kirocrew claude-code openclaw; do
  reset_state; PACK_NAME="$pack"; PICK_ANSWERS=(ENTER)
  assert_eq "simple interactive: builder + ${pack}, Enter → t4g.xlarge" "rc=0 type=t4g.xlarge" "$(run_choose simple)"
done
reset_state; PROFILE_NAME="account_assistant"; PICK_ANSWERS=(ENTER)
assert_eq "advanced: account_assistant presses Enter → t4g.medium" "rc=0 type=t4g.medium" "$(run_choose advanced)"
reset_state; PROFILE_NAME="account_assistant"; PACK_NAME="claude-code"; PICK_ANSWERS=(ENTER)
assert_eq "advanced: account_assistant + claude-code, Enter → the pack minimum" "rc=0 type=t4g.large" "$(run_choose advanced)"
reset_state; PICK_ANSWERS=(m7g.16xlarge ENTER); CONFIRM_ANSWERS=(no)
assert_eq "monster + no, then Enter → back on the default" "rc=0 type=t4g.xlarge" "$(run_choose simple)"

reset_state; PICK_ANSWERS=("")
assert_eq "Escape in the picker keeps the default" "rc=0 type=t4g.xlarge" "$(run_choose simple)"

reset_state; PICK_ANSWERS=(t4g.medium)
assert_eq "builder may still pick the smallest" "rc=0 type=t4g.medium" "$(run_choose simple)"

# Pack floor in the picker
reset_state; PACK_NAME="openclaw"; PICK_ANSWERS=(t4g.medium)
out=$(run_choose simple)
assert_not_contains "below-floor sizes are not offered (openclaw)" "t4g.medium " "$(cat "$GUM_LOG")"
assert_not_contains "below-floor sizes are not offered (openclaw, large)" "t4g.large " "$(cat "$GUM_LOG")"
assert_eq "a pick that is not offered falls back to the default" "rc=0 type=t4g.xlarge" "$out"

# Advanced mode: assistants get a picker with the small sizes only
reset_state; PROFILE_NAME="account_assistant"; PICK_ANSWERS=(t4g.large)
assert_eq "advanced: account_assistant picks t4g.large" "rc=0 type=t4g.large" "$(run_choose advanced)"
picker_args=$(cat "$GUM_LOG")
assert_contains "advanced assistant picker starts on t4g.medium" "--selected $(instance_size_selected_arg t4g.medium)" "$picker_args"
for t in t4g.2xlarge m7g.2xlarge m7g.4xlarge m7g.8xlarge m7g.12xlarge m7g.16xlarge; do
  assert_not_contains "advanced assistant picker does not offer $t" "$t" "$picker_args"
done
reset_state; PROFILE_NAME="builder"; PICK_ANSWERS=(t4g.2xlarge)
assert_eq "advanced: builder picks t4g.2xlarge" "rc=0 type=t4g.2xlarge" "$(run_choose advanced)"
assert_contains "advanced builder picker offers the monster" "m7g.16xlarge" "$(cat "$GUM_LOG")"

# Spend guard
reset_state; PICK_ANSWERS=(m7g.16xlarge); CONFIRM_ANSWERS=(yes)
assert_eq "monster + yes → monster" "rc=0 type=m7g.16xlarge" "$(run_choose simple)"
assert_contains "the confirm names the monthly cost" 'CONFIRM Use m7g.16xlarge at about $1,906 a month?' "$(cat "$MSG_LOG")"
assert_eq "one confirm" "1" "$(grep -c '^CONFIRM' "$MSG_LOG" || true)"

reset_state; PICK_ANSWERS=(m7g.16xlarge m7g.2xlarge); CONFIRM_ANSWERS=(no)
assert_eq "monster + no → back to the picker → m7g.2xlarge" "rc=0 type=m7g.2xlarge" "$(run_choose simple)"
assert_eq "the picker was shown twice" "2" "$(gum_calls)"

reset_state; PICK_ANSWERS=(m7g.16xlarge m7g.8xlarge m7g.4xlarge); CONFIRM_ANSWERS=(no no yes)
assert_eq "no, no, yes → the third pick" "rc=0 type=m7g.4xlarge" "$(run_choose simple)"
assert_eq "three confirms, each naming a cost" "3" "$(grep -c '^CONFIRM Use .* at about \$[0-9,]* a month?' "$MSG_LOG" || true)"

# --instance-type
reset_state; AUTO_YES=true; PRESELECT_INSTANCE_TYPE="m7g.16xlarge"
assert_eq "-y --instance-type m7g.16xlarge" "rc=0 type=m7g.16xlarge" "$(run_choose simple)"
assert_eq "-y + flag: no confirm (the flag is the consent)" "0" "$(grep -c '^CONFIRM' "$MSG_LOG" || true)"
assert_eq "-y + flag: no picker" "0" "$(gum_calls)"
assert_contains "-y + flag: the cost is printed" '$1,906 a month' "$(cat "$MSG_LOG")"
assert_contains "-y + flag: pre-selected line shows the cost" 'm7g.16xlarge (64 vCPU, 256GB, ~$1,906/mo)' "$(cat "$MSG_LOG")"

reset_state; AUTO_YES=true; PRESELECT_INSTANCE_TYPE="t4g.large"
assert_eq "-y --instance-type t4g.large (smaller than the default)" "rc=0 type=t4g.large" "$(run_choose simple)"
assert_contains "cheap flag: the cost is still shown" '~$49/mo' "$(cat "$MSG_LOG")"

reset_state; AUTO_YES=true; PRESELECT_INSTANCE_TYPE="t4g.medium"; PACK_NAME="openclaw"
assert_eq "flag below the pack minimum is bumped" "rc=0 type=t4g.xlarge" "$(run_choose simple)"
assert_contains "the bump is announced" "openclaw requires t4g.xlarge minimum — upgrading from --instance-type t4g.medium" "$(cat "$MSG_LOG")"

reset_state; AUTO_YES=true; PRESELECT_INSTANCE_TYPE="m7g.8xlarge"; PACK_NAME="openclaw"
assert_eq "pack minimum never downgrades a bigger flag" "rc=0 type=m7g.8xlarge" "$(run_choose advanced)"

reset_state; AUTO_YES=true; PRESELECT_INSTANCE_TYPE="t4g.large"; PROFILE_NAME="personal_assistant"
assert_eq "assistant + small flag" "rc=0 type=t4g.large" "$(run_choose simple)"

for profile in account_assistant personal_assistant; do
  reset_state; AUTO_YES=true; PRESELECT_INSTANCE_TYPE="m7g.16xlarge"; PROFILE_NAME="$profile"
  assert_eq "${profile} + builder-only flag fails" "rc=1 type=" "$(run_choose simple)"
  assert_contains "${profile} + builder-only flag: clear message" "only offered with --profile builder" "$(cat "$MSG_LOG")"
done

reset_state; AUTO_YES=true; PRESELECT_INSTANCE_TYPE="m7i.large"
assert_eq "unknown flag value fails" "rc=1 type=" "$(run_choose simple)"
assert_contains "unknown flag value: lists the valid types" "Valid types: t4g.medium" "$(cat "$MSG_LOG")"

reset_state; PRESELECT_INSTANCE_TYPE="m7g.8xlarge"; CONFIRM_ANSWERS=(yes)
assert_eq "interactive + expensive flag + yes" "rc=0 type=m7g.8xlarge" "$(run_choose simple)"
assert_contains "interactive + expensive flag asks with the cost" 'CONFIRM Use m7g.8xlarge at about $953 a month?' "$(cat "$MSG_LOG")"
assert_eq "interactive + expensive flag + yes: no picker" "0" "$(gum_calls)"

reset_state; PRESELECT_INSTANCE_TYPE="m7g.8xlarge"; CONFIRM_ANSWERS=(no); PICK_ANSWERS=(t4g.2xlarge)
assert_eq "interactive + expensive flag + no → picker" "rc=0 type=t4g.2xlarge" "$(run_choose simple)"

reset_state; PRESELECT_INSTANCE_TYPE="t4g.2xlarge"
assert_eq "interactive + cheap flag: no questions" "rc=0 type=t4g.2xlarge" "$(run_choose simple)"
assert_eq "interactive + cheap flag: no confirm, no picker" "0/0" "$(grep -c '^CONFIRM' "$MSG_LOG" || true)/$(gum_calls)"

# Back from "Change settings": the picker starts on the size chosen before
reset_state; _PREV_INSTANCE_TYPE="m7g.2xlarge"; PICK_ANSWERS=("")
assert_eq "previous choice is the picker default" "rc=0 type=m7g.2xlarge" "$(run_choose advanced)"
reset_state; _PREV_INSTANCE_TYPE="m7g.2xlarge"; PICK_ANSWERS=(ENTER)
assert_eq "Enter keeps the previous choice (the cursor starts on it)" "rc=0 type=m7g.2xlarge" "$(run_choose advanced)"
reset_state; _PREV_INSTANCE_TYPE="m7g.16xlarge"; PICK_ANSWERS=(ENTER); CONFIRM_ANSWERS=(yes)
assert_eq "Enter keeps a previous monster choice (after its confirm)" "rc=0 type=m7g.16xlarge" "$(run_choose advanced)"
reset_state; _PREV_INSTANCE_TYPE="m7g.16xlarge"; PICK_ANSWERS=(); CONFIRM_ANSWERS=()
assert_eq "a picker that never settles fails instead of hanging" "rc=1 type=" "$(run_choose advanced)"
assert_contains "the fake picker says why it stopped" "the picker was shown more than" "$(cat "$MSG_LOG")"
reset_state; _PREV_INSTANCE_TYPE="m7g.2xlarge"; PROFILE_NAME="account_assistant"; PICK_ANSWERS=("")
assert_eq "previous choice the profile cannot have is dropped" "rc=0 type=t4g.medium" "$(run_choose advanced)"
reset_state; _PREV_INSTANCE_TYPE="t4g.medium"; PACK_NAME="openclaw"; PICK_ANSWERS=("")
assert_eq "previous choice below the pack minimum is dropped" "rc=0 type=t4g.xlarge" "$(run_choose advanced)"

# Deploy region other than the one the prices are for
assert_eq "no region note for us-east-1" "" "$(instance_price_region_note us-east-1)"
assert_eq "no region note when the region is not known" "" "$(instance_price_region_note "")"
assert_contains "region note names the region" "You are deploying to sa-east-1" "$(instance_price_region_note sa-east-1)"
assert_contains "region note says how much dearer it can be" "up to about 60% higher" "$(instance_price_region_note sa-east-1)"
assert_eq "the table's prices are for us-east-1" "us-east-1" "$INSTANCE_PRICE_REGION"
for t in "${TYPES[@]}"; do
  if instance_size_builder_only "$t"; then
    instance_size_needs_confirm "$t" sa-east-1 \
      && pass "outside us-east-1 builder-only $t asks for a confirm" \
      || fail_test "outside us-east-1 builder-only $t should ask for a confirm"
  else
    instance_size_needs_confirm "$t" sa-east-1 \
      && fail_test "outside us-east-1 small $t should not ask for a confirm" \
      || pass "outside us-east-1 small $t asks for no confirm"
  fi
  usd=$(instance_size_field "$t" 4)
  expect_confirm=no; [[ "$usd" -gt 300 ]] && expect_confirm=yes
  for region in us-east-1 ""; do
    got=no; instance_size_needs_confirm "$t" "$region" && got=yes
    assert_eq "region '${region}': $t confirm = ${expect_confirm}" "$expect_confirm" "$got"
  done
done

reset_state; DEPLOY_REGION="sa-east-1"; PICK_ANSWERS=(t4g.2xlarge); CONFIRM_ANSWERS=(yes)
assert_eq "sa-east-1: t4g.2xlarge + yes" "rc=0 type=t4g.2xlarge" "$(run_choose advanced)"
assert_contains "sa-east-1: a size under \$300 in us-east-1 still asks" 'CONFIRM Use t4g.2xlarge at about $196 a month?' "$(cat "$MSG_LOG")"
assert_contains "sa-east-1: the confirm comes with the region warning" "WARN You are deploying to sa-east-1" "$(cat "$MSG_LOG")"
assert_contains "sa-east-1: the confirm still says whose price it is" "us-east-1 on-demand estimate" "$(cat "$MSG_LOG")"

reset_state; DEPLOY_REGION="sa-east-1"; PICK_ANSWERS=(t4g.xlarge)
assert_eq "sa-east-1: the default size asks nothing" "rc=0 type=t4g.xlarge" "$(run_choose advanced)"
assert_eq "sa-east-1: no confirm for the default size" "0" "$(grep -c '^CONFIRM' "$MSG_LOG" || true)"
assert_contains "sa-east-1: the picker warns about the region" "WARN You are deploying to sa-east-1" "$(cat "$MSG_LOG")"

reset_state; DEPLOY_REGION="sa-east-1"; AUTO_YES=true; PRESELECT_INSTANCE_TYPE="m7g.16xlarge"
assert_eq "sa-east-1: -y + flag" "rc=0 type=m7g.16xlarge" "$(run_choose simple)"
assert_eq "sa-east-1: -y + flag asks nothing" "0" "$(grep -c '^CONFIRM' "$MSG_LOG" || true)"
assert_contains "sa-east-1: -y + flag prints the cost" '$1,906 a month' "$(cat "$MSG_LOG")"
assert_contains "sa-east-1: -y + flag prints the region warning" "WARN You are deploying to sa-east-1" "$(cat "$MSG_LOG")"

reset_state; DEPLOY_REGION="sa-east-1"; AUTO_YES=true; PRESELECT_INSTANCE_TYPE="t4g.2xlarge"
run_choose simple >/dev/null
assert_contains "sa-east-1: -y + a builder-only flag under \$300 prints the cost too" '$196 a month' "$(cat "$MSG_LOG")"

for region in us-east-1 ""; do
  reset_state; DEPLOY_REGION="$region"; PICK_ANSWERS=(m7g.16xlarge); CONFIRM_ANSWERS=(yes)
  run_choose simple >/dev/null
  assert_not_contains "region '${region}': no region warning" "You are deploying to" "$(cat "$MSG_LOG")"
  reset_state; DEPLOY_REGION="$region"; PICK_ANSWERS=(t4g.2xlarge)
  assert_eq "region '${region}': t4g.2xlarge asks nothing" "rc=0 type=t4g.2xlarge/0" \
    "$(run_choose simple)/$(grep -c '^CONFIRM' "$MSG_LOG" || true)"
done

# t4g bills extra for sustained CPU: the wording must not suggest it is throttled
assert_contains "burst note names t4g" "t4g sizes are burstable" "$INSTANCE_BURST_NOTE"
assert_contains "burst note says it bills extra" "bills extra" "$INSTANCE_BURST_NOTE"
assert_contains "burst note gives the rate" '$0.04 per vCPU-hour' "$INSTANCE_BURST_NOTE"
assert_contains "price note says what is not included" "EBS storage, Bedrock and data transfer are extra" "$INSTANCE_PRICE_NOTE"
assert_contains "t4g.2xlarge is tagged burstable" "burstable" "$(instance_size_field t4g.2xlarge 5)"
assert_contains "m7g.2xlarge is tagged flat price" "flat price" "$(instance_size_field m7g.2xlarge 5)"
for t in "${TYPES[@]}"; do
  assert_not_contains "$t tag does not suggest t4g is throttled" "burst limit" "$(instance_size_field "$t" 5)"
done
assert_eq "the template leaves t4g in its default (unlimited) credit mode, as the burst note assumes" "0" \
  "$(grep -c 'CreditSpecification' "$TEMPLATE" || true)"

# No registry (the download failed): pack minimums are unknown
reset_state; _PACK_REGISTRY=""; PACK_NAME="openclaw"; PICK_ANSWERS=(t4g.medium)
out=$(run_choose simple)
assert_eq "no registry: builder cannot go below the default" "rc=0 type=t4g.xlarge" "$out"
assert_not_contains "no registry: t4g.medium is not offered to builder" "t4g.medium " "$(cat "$GUM_LOG")"
assert_not_contains "no registry: t4g.large is not offered to builder" "t4g.large " "$(cat "$GUM_LOG")"
assert_contains "no registry: says the minimum is unknown" "WARN Could not read the pack registry, so the minimum size for openclaw is unknown" "$(cat "$MSG_LOG")"
reset_state; _PACK_REGISTRY="${WORK}/no-such-registry.json"; PACK_NAME="openclaw"; PICK_ANSWERS=(ENTER)
assert_eq "registry file missing: Enter → t4g.xlarge" "rc=0 type=t4g.xlarge" "$(run_choose simple)"
reset_state; _PACK_REGISTRY=""; PICK_ANSWERS=(m7g.2xlarge)
assert_eq "no registry: bigger sizes stay choosable" "rc=0 type=m7g.2xlarge" "$(run_choose simple)"
reset_state; _PACK_REGISTRY=""; PROFILE_NAME="account_assistant"; PICK_ANSWERS=(t4g.large)
assert_eq "no registry: assistants keep their small sizes" "rc=0 type=t4g.large" "$(run_choose advanced)"
reset_state; _PACK_REGISTRY=""; AUTO_YES=true
assert_eq "no registry + -y: the default, no prompt" "rc=0 type=t4g.xlarge/0" "$(run_choose simple)/$(gum_calls)"
reset_state; PICK_ANSWERS=(t4g.medium)
run_choose simple >/dev/null
assert_not_contains "with a registry there is no unknown-minimum warning" "Could not read the pack registry" "$(cat "$MSG_LOG")"

# ============================================================================
header "check_instance_capacity (fake aws)"
# ============================================================================
# FAKE_OFFER: "yes" | "no" | "error";  FAKE_QUOTA: a value, or "error"
# FAKE_CW: CloudWatch vCPU usage ("112.0"), "None" (no datapoint) or "error"
# FAKE_INSTANCES: describe-instances text rows "type<TAB>lifecycle<TAB>tenancy",
#   or "error";  FAKE_TYPES_ERROR=true makes describe-instance-types fail
AWS_LOG="${WORK}/aws-calls"
fake_vcpus() {
  case "$1" in
    m7i.2xlarge|trn1.2xlarge) echo 8 ;;
    c7i.8xlarge) echo 32 ;;
    m9fake.*) echo 2 ;;
    *) instance_size_field "$1" 2 ;;
  esac
}
aws() {
  printf '%s\n' "$*" >> "$AWS_LOG"
  case "$1 $2" in
    "ec2 describe-instance-type-offerings")
      case "$FAKE_OFFER" in
        yes) echo "$INSTANCE_TYPE" ;;
        no)  echo "" ;;
        *)   echo "AuthFailure" >&2; return 254 ;;
      esac ;;
    "service-quotas get-service-quota")
      [[ "$FAKE_QUOTA" == "error" ]] && { echo "AccessDenied" >&2; return 254; }
      echo "$FAKE_QUOTA" ;;
    "cloudwatch get-metric-statistics")
      [[ "$FAKE_CW" == "error" ]] && { echo "AccessDenied" >&2; return 254; }
      echo "$FAKE_CW" ;;
    "ec2 describe-instances")
      [[ "$FAKE_INSTANCES" == "error" ]] && { echo "UnauthorizedOperation" >&2; return 254; }
      [[ -n "$FAKE_INSTANCES" ]] && printf '%b\n' "$FAKE_INSTANCES"
      return 0 ;;
    "ec2 describe-instance-types")
      [[ "$FAKE_TYPES_ERROR" == true ]] && { echo "UnauthorizedOperation" >&2; return 254; }
      local a seen=false
      for a in "$@"; do
        [[ "$a" == --instance-types ]] && { seen=true; continue; }
        [[ "$a" == --* ]] && seen=false
        $seen && printf '%s\t%s\n' "$a" "$(fake_vcpus "$a")"
      done
      return 0 ;;
    *) echo "unexpected aws call: $*" >&2; return 1 ;;
  esac
}
run_capacity() {
  : > "$MSG_LOG"; : > "$AWS_LOG"; rm -f "${WORK}/confirm-n"
  ( set -euo pipefail   # as install.sh runs it
    check_instance_capacity > "${WORK}/capacity-out" 2>&1; echo "rc=0" ) || echo "rc=1"
}
reset_capacity() {
  INSTANCE_TYPE="m7g.16xlarge"; DEPLOY_REGION="eu-west-1"; REGION="us-east-1"
  AUTO_YES=false; FAKE_OFFER="yes"; FAKE_QUOTA="1152.0"; CONFIRM_ANSWERS=()
  FAKE_CW="None"; FAKE_INSTANCES=""; FAKE_TYPES_ERROR=false
}

reset_capacity
assert_eq "offered + enough quota passes" "rc=0" "$(run_capacity)"
assert_contains "passing check says need, in use, limit and left" "fits (need 64, in use 0, limit 1152, left 1152 on-demand vCPUs)" "$(cat "$MSG_LOG")"
assert_contains "offering is checked in the deploy region" "Name=instance-type,Values=m7g.16xlarge --region eu-west-1" "$(cat "$AWS_LOG")"
assert_contains "quota is read with the right code in the deploy region" \
  "service-quotas get-service-quota --service-code ec2 --quota-code L-1216C47A --region eu-west-1" "$(cat "$AWS_LOG")"
assert_eq "no question when everything fits" "0" "$(grep -c '^CONFIRM' "$MSG_LOG" || true)"

reset_capacity; FAKE_QUOTA="64.0"
assert_eq "quota exactly equal passes (nothing running)" "rc=0" "$(run_capacity)"

reset_capacity; FAKE_OFFER="no"
assert_eq "type not offered in the region fails" "rc=1" "$(run_capacity)"
assert_contains "not-offered message" "FAIL m7g.16xlarge is not offered in eu-west-1" "$(cat "$MSG_LOG")"

reset_capacity; FAKE_OFFER="no"; AUTO_YES=true
assert_eq "type not offered fails with -y too" "rc=1" "$(run_capacity)"

reset_capacity; FAKE_OFFER="error"
assert_eq "offering call failing is not fatal" "rc=0" "$(run_capacity)"
assert_contains "offering call failing warns" "WARN Could not check that m7g.16xlarge is offered" "$(cat "$MSG_LOG")"

reset_capacity; FAKE_QUOTA="32.0"; CONFIRM_ANSWERS=(yes)
assert_eq "low quota + continue" "rc=0" "$(run_capacity)"
capacity_out=$(cat "${WORK}/capacity-out")
assert_contains "low quota: says need, in use, limit and left" "too low for m7g.16xlarge in eu-west-1: need 64, in use 0, limit 32, left 32 on-demand vCPUs" "$capacity_out"
assert_contains "low quota: names the quota" "Running On-Demand Standard (A, C, D, H, I, M, R, T, Z) instances" "$capacity_out"
assert_contains "low quota: gives the fix" "request-service-quota-increase --service-code ec2 --quota-code L-1216C47A --desired-value 64 --region eu-west-1" "$capacity_out"
assert_contains "low quota: asks to continue" "CONFIRM Continue anyway" "$(cat "$MSG_LOG")"

reset_capacity; FAKE_QUOTA="32.0"; CONFIRM_ANSWERS=(no)
run_capacity >/dev/null
assert_contains "low quota + no aborts" "ABORTED" "$(cat "$MSG_LOG")"

reset_capacity; FAKE_QUOTA="32.0"; AUTO_YES=true
assert_eq "low quota fails in non-interactive mode" "rc=1" "$(run_capacity)"
assert_contains "low quota non-interactive message" "FAIL m7g.16xlarge does not fit the on-demand vCPU quota in eu-west-1 (need 64, in use 0, limit 32, left 32). Nothing was created." "$(cat "$MSG_LOG")"
assert_eq "low quota non-interactive: no question" "0" "$(grep -c '^CONFIRM' "$MSG_LOG" || true)"

for mode_yes in true false; do
  reset_capacity; FAKE_QUOTA="error"; AUTO_YES=$mode_yes
  assert_eq "quota call failing goes on (AUTO_YES=${mode_yes})" "rc=0" "$(run_capacity)"
  assert_contains "quota call failing warns (AUTO_YES=${mode_yes})" "WARN Could not read the EC2 on-demand vCPU quota" "$(cat "$MSG_LOG")"
done

reset_capacity; INSTANCE_TYPE="t4g.xlarge"; FAKE_QUOTA="5.0"; AUTO_YES=true
assert_eq "the default size fits a fresh account's 5-vCPU quota" "rc=0" "$(run_capacity)"

# ── Headroom: instances already running count against the limit ─────────────
RUNNING_88='t4g.xlarge\ton-demand\tdefault\nm7g.16xlarge\ton-demand\tdefault\nc7i.8xlarge\tspot\tdefault\nm7i.2xlarge\ton-demand\tdefault\nm7g.4xlarge\tcapacity-block\tdefault\nm7g.8xlarge\ton-demand\thost\ntrn1.2xlarge\ton-demand\tdefault\nt4g.xlarge\ton-demand\tdedicated\nt4g.2xlarge\ton-demand\tdefault'
# counted: t4g.xlarge 4 + m7g.16xlarge 64 + m7i.2xlarge 8 + t4g.xlarge (dedicated) 4 + t4g.2xlarge 8 = 88
# not counted: spot c7i.8xlarge, capacity-block m7g.4xlarge, dedicated-host m7g.8xlarge, trn1

for mode_yes in false true; do
  reset_capacity; AUTO_YES=$mode_yes; FAKE_QUOTA="152.0"; FAKE_INSTANCES="$RUNNING_88"
  assert_eq "enough left: 64 of 152 - 88 (AUTO_YES=${mode_yes})" "rc=0" "$(run_capacity)"
  assert_contains "enough left: message (AUTO_YES=${mode_yes})" "fits (need 64, in use 88, limit 152, left 64 on-demand vCPUs)" "$(cat "$MSG_LOG")"
  assert_eq "enough left: no question (AUTO_YES=${mode_yes})" "0" "$(grep -c '^CONFIRM' "$MSG_LOG" || true)"
done
aws_calls=$(cat "$AWS_LOG")
assert_contains "usage: CloudWatch vCPU metric in the deploy region" \
  "cloudwatch get-metric-statistics --namespace AWS/Usage --metric-name ResourceCount --dimensions Name=Service,Value=EC2 Name=Type,Value=Resource Name=Resource,Value=vCPU Name=Class,Value=Standard/OnDemand" "$aws_calls"
assert_contains "usage: newest CloudWatch datapoint of the last 10 minutes, not the peak" \
  "--period 60 --statistics Maximum --region eu-west-1 --query sort_by(Datapoints, &Timestamp)[-1].Maximum" "$aws_calls"
assert_not_contains "usage: no max() over the window" "max(Datapoints" "$aws_calls"
assert_contains "usage: running and pending instances" "ec2 describe-instances --region eu-west-1 --filters Name=instance-state-name,Values=pending,running" "$aws_calls"
assert_contains "usage: vCPUs of each counted type, once" "--instance-types m7g.16xlarge m7i.2xlarge t4g.2xlarge t4g.xlarge --query" "$aws_calls"

reset_capacity; FAKE_QUOTA="151.0"; FAKE_INSTANCES="$RUNNING_88"; CONFIRM_ANSWERS=(yes)
assert_eq "one short + continue (interactive)" "rc=0" "$(run_capacity)"
capacity_out=$(cat "${WORK}/capacity-out")
assert_contains "one short: says need, in use, limit and left" "need 64, in use 88, limit 151, left 63 on-demand vCPUs" "$capacity_out"
assert_contains "one short: asks for a limit that covers usage + need" "--desired-value 152 --region eu-west-1" "$capacity_out"
assert_contains "one short: interactive asks to continue" "CONFIRM Continue anyway" "$(cat "$MSG_LOG")"

reset_capacity; FAKE_QUOTA="151.0"; FAKE_INSTANCES="$RUNNING_88"; CONFIRM_ANSWERS=(no)
run_capacity >/dev/null
assert_contains "one short + no aborts" "ABORTED" "$(cat "$MSG_LOG")"

reset_capacity; FAKE_QUOTA="151.0"; FAKE_INSTANCES="$RUNNING_88"; AUTO_YES=true
assert_eq "one short fails with -y" "rc=1" "$(run_capacity)"
assert_contains "one short -y message" "(need 64, in use 88, limit 151, left 63). Nothing was created." "$(cat "$MSG_LOG")"
assert_eq "one short -y: no question" "0" "$(grep -c '^CONFIRM' "$MSG_LOG" || true)"
assert_not_contains "one short -y: no quota request is filed" "request-service-quota-increase" "$(cat "$AWS_LOG")"

reset_capacity; INSTANCE_TYPE="t4g.xlarge"; FAKE_QUOTA="5.0"; FAKE_INSTANCES='t4g.medium\ton-demand\tdefault'; AUTO_YES=true
assert_eq "a 5-vCPU account already running a t4g.medium fails with -y" "rc=1" "$(run_capacity)"

reset_capacity; INSTANCE_TYPE="t4g.xlarge"; FAKE_QUOTA="5.0"; FAKE_INSTANCES='c7i.8xlarge\tspot\tdefault'; AUTO_YES=true
assert_eq "spot instances are not counted" "rc=0" "$(run_capacity)"
assert_contains "spot instances are not counted: in use 0" "in use 0, limit 5" "$(cat "$MSG_LOG")"

reset_capacity; FAKE_QUOTA="152.0"; FAKE_CW="100.0"; FAKE_INSTANCES="$RUNNING_88"; AUTO_YES=true
assert_eq "CloudWatch higher than the instance list: CloudWatch wins" "rc=1" "$(run_capacity)"
assert_contains "CloudWatch higher: in use 100" "in use 100, limit 152, left 52" "$(cat "$MSG_LOG")"

reset_capacity; FAKE_QUOTA="152.0"; FAKE_CW="40.0"; FAKE_INSTANCES="$RUNNING_88"
assert_eq "instance list higher than CloudWatch (metric lag): the list wins" "rc=0" "$(run_capacity)"
assert_contains "instance list higher: in use 88" "in use 88, limit 152, left 64" "$(cat "$MSG_LOG")"

reset_capacity; FAKE_QUOTA="152.0"; FAKE_CW="100.0"; FAKE_INSTANCES="error"; AUTO_YES=true
assert_eq "instance list unreadable: CloudWatch alone" "rc=1" "$(run_capacity)"
assert_contains "instance list unreadable: in use 100" "in use 100" "$(cat "$MSG_LOG")"

reset_capacity; FAKE_QUOTA="152.0"; FAKE_CW="error"; FAKE_INSTANCES="$RUNNING_88"; FAKE_TYPES_ERROR=true; AUTO_YES=true
assert_eq "type vCPUs unreadable + CloudWatch unreadable: limit-only, goes on" "rc=0" "$(run_capacity)"

reset_capacity; FAKE_QUOTA="152.0"; FAKE_CW="error"; CONFIRM_ANSWERS=(yes)
FAKE_INSTANCES='m7g.16xlarge\ton-demand\tdefault\nzz9.nope\ton-demand\tdefault'
run_capacity >/dev/null
assert_contains "a type with no vCPU answer makes the list unreadable, not a smaller sum" \
  "WARN Could not read the vCPUs already in use" "$(cat "$MSG_LOG")"

# 150 distinct types: describe-instance-types is called in batches of at most 100
many_types=""
for n in $(seq 1 150); do many_types+="m9fake.x${n}\\ton-demand\\tdefault\\n"; done
reset_capacity; FAKE_QUOTA="364.0"; FAKE_CW="error"; FAKE_INSTANCES="${many_types%\\n}"; AUTO_YES=true
assert_eq "150 distinct types: 300 in use, 64 left, fits" "rc=0" "$(run_capacity)"
assert_contains "150 distinct types: summed across batches" "in use 300, limit 364, left 64" "$(cat "$MSG_LOG")"
assert_eq "150 distinct types: two describe-instance-types calls" "2" "$(grep -c 'describe-instance-types' "$AWS_LOG")"
batch_sizes=$(grep 'describe-instance-types' "$AWS_LOG" | while read -r line; do printf '%s ' "$(grep -o 'm9fake\.x[0-9]*' <<< "$line" | wc -l | tr -d ' ')"; done)
assert_eq "150 distinct types: batches of 100 and 50" "100 50 " "$batch_sizes"

for mode_yes in false true; do
  reset_capacity; AUTO_YES=$mode_yes; FAKE_QUOTA="64.0"; FAKE_CW="error"; FAKE_INSTANCES="error"
  assert_eq "usage unreadable, need fits the limit: goes on (AUTO_YES=${mode_yes})" "rc=0" "$(run_capacity)"
  msgs=$(cat "$MSG_LOG")
  assert_contains "usage unreadable warns (AUTO_YES=${mode_yes})" "WARN Could not read the vCPUs already in use in eu-west-1 (non-fatal) — comparing with the limit only" "$msgs"
  assert_contains "usage unreadable: message says in use unknown (AUTO_YES=${mode_yes})" "need 64, in use unknown, limit 64" "$msgs"
done

reset_capacity; FAKE_QUOTA="32.0"; FAKE_CW="error"; FAKE_INSTANCES="error"; AUTO_YES=true
assert_eq "usage unreadable + limit too low still fails with -y" "rc=1" "$(run_capacity)"
reset_capacity; FAKE_QUOTA="32.0"; FAKE_CW="error"; FAKE_INSTANCES="error"; CONFIRM_ANSWERS=(yes)
assert_eq "usage unreadable + limit too low asks interactively" "rc=0" "$(run_capacity)"
assert_contains "usage unreadable + limit too low: question" "CONFIRM Continue anyway" "$(cat "$MSG_LOG")"

for mode_yes in false true; do
  reset_capacity; AUTO_YES=$mode_yes; FAKE_QUOTA="error"; FAKE_INSTANCES="$RUNNING_88"
  run_capacity >/dev/null
  assert_not_contains "limit unreadable: usage is not read (AUTO_YES=${mode_yes})" "describe-instances" "$(cat "$AWS_LOG")"
done

reset_capacity; DEPLOY_REGION=""
run_capacity >/dev/null
assert_contains "falls back to REGION when DEPLOY_REGION is empty" "--region us-east-1" "$(cat "$AWS_LOG")"

# ============================================================================
header "install.sh flag parsing, wiring and docs"
# ============================================================================
# These must exit while the flags are parsed. If that ever regresses, the run
# must not turn into a real install, so every call:
#   - passes --test (the installer stops before any AWS work and exits 0)
#   - has telemetry off (a failing run would post an install-failed beacon)
#   - sees failing stubs for aws, curl, wget and gum, no AWS credentials and
#     an empty HOME
STUB_BIN="${WORK}/stub-bin"
STUB_LOG="${WORK}/stub-calls"
mkdir -p "$STUB_BIN" "${WORK}/home"
: > "$STUB_LOG"
for cmd in aws curl wget gum; do
  printf '#!/usr/bin/env bash\necho "%s $*" >> "%s"\nexit 97\n' "$cmd" "$STUB_LOG" > "${STUB_BIN}/${cmd}"
  chmod +x "${STUB_BIN}/${cmd}"
done
run_install() {
  out=$(env -u AWS_ACCESS_KEY_ID -u AWS_SECRET_ACCESS_KEY -u AWS_SESSION_TOKEN \
          -u AWS_PROFILE -u AWS_DEFAULT_PROFILE -u AWS_WEB_IDENTITY_TOKEN_FILE -u AWS_ROLE_ARN \
          -u AWS_CONTAINER_CREDENTIALS_RELATIVE_URI -u AWS_CONTAINER_CREDENTIALS_FULL_URI \
          PATH="${STUB_BIN}:${PATH}" HOME="${WORK}/home" LOWKEY_TELEMETRY=0 DO_NOT_TRACK=1 \
          AWS_CONFIG_FILE=/dev/null AWS_SHARED_CREDENTIALS_FILE=/dev/null AWS_EC2_METADATA_DISABLED=true \
          bash "$INSTALL_SH" --test "$@" 2>&1 < /dev/null)
  rc=$?
}

run_install --instance-type
assert_eq "--instance-type with no value exits 1" "1" "$rc"
assert_contains "--instance-type with no value says so" "--instance-type requires a value" "$out"

run_install --instance-type --profile builder
assert_eq "--instance-type followed by a flag exits 1" "1" "$rc"
assert_contains "--instance-type followed by a flag says so" "--instance-type requires a value" "$out"

run_install -y --instance-type m7i.16xlarge
assert_eq "unknown --instance-type exits 1" "1" "$rc"
assert_contains "unknown --instance-type names it" "Unknown instance type 'm7i.16xlarge'" "$out"
for t in "${TYPES[@]}"; do
  assert_contains "unknown --instance-type lists $t" "$t" "$out"
done

run_install -y --profile personal_assistant --instance-type m7g.16xlarge
assert_eq "builder-only size + personal_assistant exits 1" "1" "$rc"
assert_contains "builder-only size + personal_assistant says why" "only offered with --profile builder" "$out"

run_install --instance-type m7g.4xlarge --profile account_assistant
assert_eq "builder-only size + account_assistant exits 1 (flag order does not matter)" "1" "$rc"
assert_contains "builder-only size + account_assistant says why" "only offered with --profile builder" "$out"

run_install --help
assert_eq "--help exits 0" "0" "$rc"
assert_contains "--help documents --instance-type" "--instance-type <type>" "$out"
for t in "${TYPES[@]}"; do
  assert_contains "--help lists $t" "$t" "$out"
done

assert_eq "the flag checks reach no aws, curl, wget or gum" "" "$(cat "$STUB_LOG")"

# An unknown --profile is not blamed on the size (choose_profile reports it later)
run_install --instance-type m7g.16xlarge --profile nonsense
assert_not_contains "unknown --profile + big size: no misleading size message" "only offered with --profile builder" "$out"
assert_not_contains "unknown --profile + big size: the size is not called unknown" "Unknown instance type" "$out"
run_install --instance-type m7i.large --profile nonsense
assert_eq "unknown --profile + unknown size still exits 1" "1" "$rc"
assert_contains "unknown --profile + unknown size names the size" "Unknown instance type 'm7i.large'" "$out"
# (the installer's own failure report asks for "aws --version"; nothing else may run)
assert_eq "no run made a real aws call" "" "$(grep '^aws ' "$STUB_LOG" | grep -v '^aws --version$' || true)"

# The harness itself: run_install can never install for real
run_install_src=$(sed -n '/^run_install() {/,/^}/p' "${BASH_SOURCE[0]}")
assert_contains "run_install always passes --test" 'bash "$INSTALL_SH" --test "$@"' "$run_install_src"
assert_contains "run_install turns telemetry off" "LOWKEY_TELEMETRY=0" "$run_install_src"
assert_contains "run_install puts the failing stubs first on PATH" 'PATH="${STUB_BIN}:${PATH}"' "$run_install_src"
assert_eq "the aws stub fails" "97" "$("${STUB_BIN}/aws" sts get-caller-identity >/dev/null 2>&1; echo $?)"
: > "$STUB_LOG"

install_src=$(cat "$INSTALL_SH")
assert_contains "review summary labels the cost as a us-east-1 estimate" "us-east-1 on-demand estimate for 24/7, compute only" \
  "$(sed -n '/^show_summary() {/,/^}/p' "$INSTALL_SH")"
assert_contains "review summary warns about a dearer deploy region" 'price_region_note=$(instance_price_region_note "${DEPLOY_REGION:-}")' \
  "$(sed -n '/^show_summary() {/,/^}/p' "$INSTALL_SH")"
assert_contains "the burst note is printed by the picker" 'INSTANCE_BURST_NOTE' "$(sed -n '/^pick_instance_size() {/,/^}/p' "$INSTALL_SH")"
assert_contains "simple flow uses the shared chooser" "choose_instance_type simple" "$(sed -n '/^collect_config_simple() {/,/^}/p' "$INSTALL_SH")"
assert_contains "advanced flow uses the shared chooser" "choose_instance_type advanced" "$(sed -n '/^collect_config() {/,/^}/p' "$INSTALL_SH")"
assert_contains "capacity check runs before the review" "check_instance_capacity" "$(sed -n '/^run_config_and_review() {/,/^}/p' "$INSTALL_SH")"
assert_contains "review summary shows the monthly cost" 'summary+="Instance      $(instance_size_summary "$INSTANCE_TYPE")' "$install_src"
assert_contains "the price note is printed by the picker" 'INSTANCE_PRICE_NOTE' "$(sed -n '/^pick_instance_size() {/,/^}/p' "$INSTALL_SH")"

# No size ladder left outside the table: every t4g./m7g. mention in the shell
# code (not comments, not the --help text) must be inside the table block.
stray=$(awk '
  /^# >>> instance-sizes$/ { skip = 1 } /^# <<< instance-sizes$/ { skip = 0; next }
  /<<.USAGE.$/ { skip = 1 } /^USAGE$/ { skip = 0; next }
  skip { next }
  /^[[:space:]]*#/ { next }
  /(t4g|m7g|c7g)\.[a-z0-9]+/ { print NR": "$0 }
' "$INSTALL_SH" | grep -v -- '--instance-type requires a value' || true)
assert_eq "no hard-coded instance types outside the table" "" "$stray"

# Docs list every size with the table's cost
builder_doc=$(cat "${REPO_ROOT}/docs/profiles/builder.mdx")
readme=$(cat "${REPO_ROOT}/README.md")
cli_doc=$(cat "${REPO_ROOT}/docs/reference/cli.mdx")
cfn_doc=$(cat "${REPO_ROOT}/docs/reference/cloudformation.mdx")
for t in "${TYPES[@]}"; do
  cost=$(instance_size_cost "$t")
  row=$(grep -F "| \`${t}\` |" <<< "$builder_doc" || true)
  assert_contains "docs/profiles/builder.mdx: $t row has $(instance_size_field "$t" 2) vCPU" "| $(instance_size_field "$t" 2) |" "$row"
  assert_contains "docs/profiles/builder.mdx: $t row has $(instance_size_field "$t" 3) GiB" "| $(instance_size_field "$t" 3) GiB |" "$row"
  assert_contains "docs/profiles/builder.mdx: $t row has ${cost}" "$cost" "$row"
  assert_contains "README.md cost table: $t at ${cost#\~}" "${cost#\~}" "$(grep -F "EC2 ${t} " <<< "$readme" | sed 's#  *|$#/mo#' || true)"
  if instance_size_builder_only "$t"; then
    assert_contains "docs/reference/cli.mdx lists $t" "\`${t}\`" "$cli_doc"
  fi
  assert_contains "docs/reference/cloudformation.mdx lists $t" "\`${t}\`" "$cfn_doc"
done
assert_contains "docs/profiles/builder.mdx says t4g bills extra for sustained CPU" '$0.04 per vCPU-hour' "$builder_doc"
assert_contains "docs/profiles/builder.mdx says what compute-only leaves out" "EBS storage, data transfer, Bedrock usage and the security services are extra" "$builder_doc"
assert_contains "docs/profiles/builder.mdx says other regions cost more" "up to about 60% more" "$builder_doc"
assert_contains "README.md says t4g bills extra for sustained CPU" '$0.04 per vCPU-hour' "$readme"
assert_not_contains "docs/profiles/builder.mdx has no 'no burst limits' wording" "no burst limits" "$builder_doc"
assert_not_contains "README.md has no 'no burst limits' wording" "no burst limits" "$readme"
assert_contains "docs/profiles/builder.mdx says the root disk is 500 GB" "| Root volume | 500 GB" "$builder_doc"
assert_contains "docs/reference/cloudformation.mdx documents RootVolumeSize" '`RootVolumeSize`' "$cfn_doc"
assert_contains "docs/reference/cloudformation.mdx says how to grow a disk in place" "modify-volume" "$cfn_doc"
assert_contains "README.md cost table has the builder root disk" "500GB" "$readme"
assert_contains "docs/profiles/builder.mdx says builder has no data volume" "| Data volume | None, for every pack" "$builder_doc"
assert_contains "docs/reference/cloudformation.mdx says DataVolumeSize defaults to -1" '| `DataVolumeSize` | `-1` |' "$cfn_doc"
assert_not_contains "README.md no longer adds the data volume to every install" "plus the 80GB data volume" "$readme"
defaults_doc=$(cat "${REPO_ROOT}/docs/reference/simple-mode-defaults.mdx")
assert_contains "simple-mode-defaults: builder row, 500 GB and no data volume" '| `builder` | any pack, OpenClaw and Troika included | 500 GB | none | $40.00 |' "$defaults_doc"
assert_contains "simple-mode-defaults: OpenClaw assistant row, 40 + 80 GB" '| `account_assistant`, `personal_assistant` | OpenClaw | 40 GB | 80 GB | $9.60 |' "$defaults_doc"
assert_contains "simple-mode-defaults: other packs, 40 GB and no data volume" '| `account_assistant`, `personal_assistant` | any other pack | 40 GB | none | $3.20 |' "$defaults_doc"
assert_not_contains "simple-mode-defaults: no 'every pack gets the data volume' line" "Every pack also gets" "$defaults_doc"
assert_contains "docs/reference/cli.mdx documents the flag" '`--instance-type <type>`' "$cli_doc"
assert_contains "docs/reference/simple-mode-defaults.mdx mentions the flag" "--instance-type" \
  "$(cat "${REPO_ROOT}/docs/reference/simple-mode-defaults.mdx")"

printf '\n'
if ((FAIL > 0)); then
  printf '%d passed, %d failed\n' "$PASS" "$FAIL"
  exit 1
fi
printf '%d passed, 0 failed\n' "$PASS"
