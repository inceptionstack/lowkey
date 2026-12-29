#!/usr/bin/env bash
# Regression tests for uninstall.sh run as a whole against a fake AWS CLI:
#   - `curl ... | bash` (the script on standard input) asks on the terminal,
#     and stops with a message when there is no terminal;
#   - the saved-file way still reads answers from standard input;
#   - it prints "Deleted bucket" only when the bucket is gone, and no raw
#     AWS CLI output.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
UNINSTALL="${UNINSTALL_OVERRIDE:-${ROOT}/uninstall.sh}"
PASS=0
FAIL=0

pass() { printf '✓ %s\n' "$1"; PASS=$((PASS + 1)); }
fail() { printf '✗ %s\n' "$1" >&2; FAIL=$((FAIL + 1)); }

assert_contains() {
  if grep -Fq -- "$2" <<< "$3"; then pass "$1"; else fail "$1 (missing: $2)"; fi
}
assert_not_contains() {
  if grep -Fq -- "$2" <<< "$3"; then fail "$1 (unexpected: $2)"; else pass "$1"; fi
}
assert_equals() {
  if [[ "$2" == "$3" ]]; then pass "$1"; else fail "$1 (expected: $2, got: $3)"; fi
}

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/bin"

# Fake AWS CLI. State lives in $FAKE_STATE:
#   calls          every call, one per line
#   vpcs           what describe-vpcs answers
#                  (a line that starts with "|" goes on with the tags above it)
#   vpc-ids        what it answers when asked for ids only (default: from vpcs)
#   vpcs-fail      a describe-vpcs call that has this text in it fails
#   versions-left  present while the bucket still holds object versions
#   bucket-gone    present once the bucket is deleted
#   rb-fails       present to make the bucket delete fail
#   other-files    keys in the buckets that are not lowkey's
#   tf-bucket      the state bucket that the VPC tag names; it exists too
#   tf-state       the state in it
#   tf-fails       present to make terraform destroy fail
cat > "$WORK/bin/aws" <<'FAKE'
#!/usr/bin/env bash
[[ "${1:-}" == "--no-cli-pager" ]] && shift
echo "$*" >> "$FAKE_STATE/calls"
case "$1:${2:-}" in
  --version:*)        echo "aws-cli/2.0.0 fake" ;;
  sts:*)              if [[ "$*" == *Arn* ]]; then echo "arn:aws:iam::123456789012:user/tester"; else echo "123456789012"; fi ;;
  configure:get)      echo "us-east-1" ;;
  ec2:describe-vpcs)
    [[ ! -e "$FAKE_STATE/vpcs-fail" || "$*" != *"$(cat "$FAKE_STATE/vpcs-fail")"* ]] || exit 254
    if [[ "$*" == *"Vpcs[].VpcId "* ]]; then cat "$FAKE_STATE/vpc-ids" 2>/dev/null || cut -f1 "$FAKE_STATE/vpcs"; exit; fi
    if [[ "$*" != *"--vpc-ids "* ]]; then sed 's/^|//' "$FAKE_STATE/vpcs"; exit; fi
    id=$(sed -n 's/.*--vpc-ids \([^ ]*\).*/\1/p' <<< "$*")
    # The row of this VPC, and the lines that a line break in its tags adds.
    awk -F'\t' -v id="$id" \
      '!on && $1 == id { on = 1; print; next } on && /^[|]/ { print substr($0, 2); next } { if (on) exit }' "$FAKE_STATE/vpcs" ;;
  ec2:describe-instances) [[ "$*" == *IamInstanceProfile* ]] || echo "1" ;;
  ec2:describe-tags)
    if [[ "$*" == *tf-state-bucket* ]]; then cat "$FAKE_STATE/tf-bucket"; exit; fi
    if [[ "$*" == *tf-state-key* ]]; then echo None; exit; fi
    vpc=$(sed -n 's/.*Name=resource-id,Values=\([^ ]*\).*/\1/p' <<< "$*")
    echo "stack-of-${vpc}" ;;
  cloudformation:describe-stack-resources)
    if [[ "$*" == *"AWS::EC2::VPC'"* ]]; then
      sed -n 's/.*--stack-name stack-of-\([^ ]*\).*/\1/p' <<< "$*"
    fi ;;
  cloudformation:delete-stack) ;;
  cloudformation:describe-stacks)
    echo "aws: [ERROR]: An error occurred (ValidationError) when calling the DescribeStacks operation: Stack with id x does not exist" >&2
    exit 254 ;;
  s3api:head-bucket)
    [[ ! -e "$FAKE_STATE/bucket-gone" ]] || exit 254
    [[ "$*" == *cfn-templates* || "$*" == *"--bucket $(cat "$FAKE_STATE/tf-bucket" 2>/dev/null || echo none) "* ]] || exit 254
    echo '{ "BucketArn": "arn:aws:s3:::fake", "BucketRegion": "us-east-1" }' ;;
  s3api:list-object-versions)
    if [[ "$*" == *starts_with* ]]; then cat "$FAKE_STATE/other-files" 2>/dev/null || echo; exit; fi
    if [[ "$*" == *Versions* && -e "$FAKE_STATE/versions-left" ]]; then
      echo '{ "Objects": [ { "Key": "template.yaml", "VersionId": "v1" } ], "Quiet": true }'
    else
      echo '{ "Objects": null, "Quiet": true }'
    fi ;;
  s3api:head-object)  [[ -e "$FAKE_STATE/tf-state" ]] || exit 254 ;;
  s3api:get-object)   cp "$FAKE_STATE/tf-state" "${!#}" ;;
  s3api:delete-objects) rm -f "$FAKE_STATE/versions-left" ;;
  s3:rb)
    [[ ! -e "$FAKE_STATE/rb-fails" && ! -e "$FAKE_STATE/versions-left" ]] || exit 1
    touch "$FAKE_STATE/bucket-gone"
    echo "remove_bucket: fake" ;;
  *) echo "unexpected fake AWS call: $*" >&2; exit 1 ;;
esac
FAKE
cat > "$WORK/bin/git" <<'FAKE'
#!/usr/bin/env bash
mkdir -p "${!#}/deploy/terraform"
FAKE
cat > "$WORK/bin/terraform" <<'FAKE'
#!/usr/bin/env bash
echo "terraform $1" >> "$FAKE_STATE/calls"
[[ "$1" != destroy || ! -e "$FAKE_STATE/tf-fails" ]]
FAKE
chmod +x "$WORK/bin/aws" "$WORK/bin/git" "$WORK/bin/terraform"
export PATH="$WORK/bin:$PATH"

new_state() {
  export FAKE_STATE="$WORK/state-$1"
  mkdir -p "$FAKE_STATE"
  : > "$FAKE_STATE/calls"
  touch "$FAKE_STATE/versions-left"
  printf 'vpc-one\ttarget\tcloudformation\ttarget-vpc\n' > "$FAKE_STATE/vpcs"
}
calls() { grep -c -- "$1" "$FAKE_STATE/calls" || true; }

# Answers: region (Enter), "Remove it?", "Are you SURE", the typed word,
# "Delete these state/template resources too?".
ANSWERS=$'\ny\ny\nDESTROY\ny\n'

# --- 1. Saved file, answers on standard input ------------------------------
new_state saved
status=0
output=$(bash "$UNINSTALL" <<< "$ANSWERS" 2>&1) || status=$?
assert_equals "saved file: exits 0" 0 "$status"
assert_equals "saved file: deletes the stack once" 1 "$(calls 'cloudformation delete-stack --stack-name stack-of-vpc-one')"
assert_equals "saved file: removes the object versions first" 1 "$(calls 's3api delete-objects --bucket target-cfn-templates-123456789012')"
assert_contains "saved file: says Deleted bucket when it is gone" "Deleted bucket: target-cfn-templates-123456789012" "$output"
assert_not_contains "saved file: no raw bucket check output" "BucketArn" "$output"
assert_not_contains "saved file: no raw bucket delete output" "remove_bucket" "$output"
assert_not_contains "saved file: no raw CLI error" "does not exist" "$output"
assert_contains "saved file: data volume warning is true" "data volume is NOT deleted" "$output"
assert_contains "saved file: security services warning is true" "are NOT disabled" "$output"
assert_contains "saved file: the end note names what is left" "Left in place" "$output"
assert_not_contains "saved file: old volume warning is gone" "EBS volumes will be DELETED" "$output"
assert_not_contains "saved file: old security warning is gone" "may be disabled" "$output"

# --- 2. Bucket delete fails: never "Deleted" --------------------------------
new_state rbfails
touch "$FAKE_STATE/rb-fails"
status=0
output=$(bash "$UNINSTALL" <<< "$ANSWERS" 2>&1) || status=$?
assert_equals "failed bucket delete: exits 0" 0 "$status"
assert_contains "failed bucket delete: says it is still there" "Could not delete target-cfn-templates-123456789012: it is still there" "$output"
assert_not_contains "failed bucket delete: not reported as deleted" "Deleted bucket" "$output"

# --- 2b. Only lowkey's own buckets are offered -------------------------------
new_state otherfiles
echo "reports/2026.csv" > "$FAKE_STATE/other-files"
status=0
output=$(bash "$UNINSTALL" <<< "$ANSWERS" 2>&1) || status=$?
assert_equals "bucket with other files: exits 0" 0 "$status"
assert_contains "bucket with other files: says it is not offered" "Not offered for deletion: target-cfn-templates-123456789012" "$output"
assert_not_contains "bucket with other files: no question about it" "state/template resources too?" "$output"
assert_equals "bucket with other files: nothing in it is deleted" 0 "$(calls '^s3api delete-objects')"
assert_equals "bucket with other files: it is not deleted" 0 "$(calls '^s3 rb')"

# The state bucket comes from a VPC tag.
STATE_ONE='{"version":4,"outputs":{"vpc_id":{"value":"vpc-one"}},"resources":[]}'
new_state tag-other
printf 'vpc-one\ttarget\tterraform\tone\n' > "$FAKE_STATE/vpcs"
echo company-data > "$FAKE_STATE/tf-bucket"
output=$(bash "$UNINSTALL" <<< "$ANSWERS" 2>&1) || true
assert_contains "tag names a bucket lowkey did not make: not offered" "Not offered for deletion: company-data" "$output"
assert_equals "tag names a bucket lowkey did not make: not deleted" 0 "$(calls '^s3 rb s3://company-data')"

for result in ok fails; do
  new_state "tag-own-${result}"
  printf 'vpc-one\ttarget\tterraform\tone\n' > "$FAKE_STATE/vpcs"
  echo target-tfstate-123456789012 > "$FAKE_STATE/tf-bucket"
  echo "$STATE_ONE" > "$FAKE_STATE/tf-state"
  [[ "$result" == ok ]] || touch "$FAKE_STATE/tf-fails"
  output=$(bash "$UNINSTALL" <<< "$ANSWERS" 2>&1) || true
  assert_equals "own state, destroy ${result}: terraform destroy ran" 1 "$(calls '^terraform destroy')"
  if [[ "$result" == ok ]]; then
    assert_equals "own state, destroy ok: the bucket is deleted" 1 "$(calls '^s3 rb s3://target-tfstate-123456789012')"
  else
    assert_equals "own state, destroy fails: the bucket is kept" 0 "$(calls '^s3 rb s3://target-tfstate-123456789012')"
    assert_contains "own state, destroy fails: says why" "terraform destroy did not complete" "$output"
  fi
done

# Two deployments with one watermark share the buckets.
new_state shared
printf 'vpc-one\ttarget\tcloudformation\tone\nvpc-two\ttarget\tcloudformation\ttwo\n' > "$FAKE_STATE/vpcs"
output=$(bash "$UNINSTALL" <<< $'\n1\ny\nDESTROY\ny\n' 2>&1) || true
assert_contains "one of two with the same watermark: the bucket stays" "(another deployment uses it)" "$output"
assert_equals "one of two with the same watermark: nothing is deleted" 0 "$(calls '^s3 rb')"

new_state both
printf 'vpc-one\ttarget\tcloudformation\tone\nvpc-two\ttarget\tcloudformation\ttwo\n' > "$FAKE_STATE/vpcs"
output=$(bash "$UNINSTALL" <<< $'\na\ny\nDESTROY\ny\n' 2>&1) || true
assert_equals "both with the same watermark: the bucket is deleted once" 1 "$(calls '^s3 rb')"
assert_not_contains "both with the same watermark: no false complaint" "it is still there" "$output"

# The AWS CLI's query language on answers with and without other keys.
if python3 -c 'import jmespath' 2>/dev/null; then
  got=$(python3 "${ROOT}/tests/helpers/bucket-query.py" "$UNINSTALL")
  assert_equals "query: counts only keys outside lowkey's prefixes" "0 0 1 1 1 2" "$got"
else
  printf -- '- skipped: query check (python3 jmespath not found)\n'
fi

# --- 2c. Cleanup by hand where every delete is refused -----------------------
# The script must reach its end and name what is left. BASH_UNDER_TEST=/path/to/bash
# picks another bash: in 3.2 (macOS) a failed call could end the script.
new_state refused
printf 'vpc-one\ttarget\tterraform\ttarget-vpc\n' > "$FAKE_STATE/vpcs"
status=0
output=$("${BASH_UNDER_TEST:-bash}" "$UNINSTALL" <<< "$ANSWERS" 2>&1) || status=$?
assert_equals "all refused: exits 1, so that a caller sees it" 1 "$status"
assert_equals "all refused: it tried to delete the VPC" 1 "$(calls '^ec2 delete-vpc')"
assert_contains "all refused: the VPC is named" "Left: VPC vpc-one" "$output"
assert_contains "all refused: a role that cannot be read is named" "Could not check: IAM role target-role" "$output"
assert_contains "all refused: not counted as removed" "Removed 0 deployment(s)" "$output"
assert_not_contains "all refused: never says removed" "Deployment target removed" "$output"

# --- 3. Wrong typed confirmation--------------------------------------------
new_state wrongword
status=0
output=$(bash "$UNINSTALL" <<< $'\ny\ny\ndestroy\n' 2>&1) || status=$?
assert_equals "wrong word: exits 0" 0 "$status"
assert_contains "wrong word: says Aborted" "Aborted." "$output"
assert_equals "wrong word: deletes nothing" 0 "$(calls 'delete-')"

# --- 4. Two deployments: Enter keeps the default "a", a number picks one ----
new_state all
printf 'vpc-one\ttarget\tcloudformation\tone\nvpc-two\tother\tcloudformation\ttwo\n' > "$FAKE_STATE/vpcs"
status=0
output=$(bash "$UNINSTALL" <<< $'\n\ny\nDESTROY\nn\n' 2>&1) || status=$?
assert_equals "default a: exits 0" 0 "$status"
assert_equals "default a: deletes both stacks" 2 "$(calls 'cloudformation delete-stack')"

new_state pickone
printf 'vpc-one\ttarget\tcloudformation\tone\nvpc-two\tother\tcloudformation\ttwo\n' > "$FAKE_STATE/vpcs"
status=0
output=$(bash "$UNINSTALL" <<< $'\n2\ny\nDESTROY\nn\n' 2>&1) || status=$?
assert_equals "pick 2, buckets kept: exits 0" 0 "$status"
assert_contains "pick 2, buckets kept: reaches the end" "Removed 1 deployment(s)" "$output"
assert_equals "pick 2: deletes only the second stack" "cloudformation delete-stack --stack-name stack-of-vpc-two --region us-east-1" "$(grep 'delete-stack' "$FAKE_STATE/calls")"

# --- 4b. Tags are printed as plain text --------------------------------------
# A real escape byte, the same written out, a line break, and a harmless name.
new_state tags
printf 'vpc-one\ttarget\tterraform\tx\033[2Jy\\033[2Jz\\nq\n|fake-line\tevil\tterraform\tn\n|vpc-other\tevil\tterraform\tn\n|vpc-two\tevil\tterraform\tn\nvpc-two\tt[1]\tcloudformation\tmy vpc: a/b_c-d.e@f\n' > "$FAKE_STATE/vpcs"
printf 'vpc-one\tvpc-two\n' > "$FAKE_STATE/vpc-ids"
printf 'b\033[2J\\033[2J\n' > "$FAKE_STATE/tf-bucket"
output=$(bash "$UNINSTALL" <<< $'\n1\nn\n' 2>&1) || true
assert_not_contains "tags: no escape sequence reaches the screen" $'\033[2J' "$output"
assert_contains "tags: a control character and a backslash are shown as ?" "name=x?[2Jy?033[2Jz?nq" "$output"
assert_contains "tags: the state bucket too" "s3://b?[2J?033[2J/" "$output"
assert_contains "tags: a normal name stays as it is" "name=my vpc: a/b_c-d.e@f" "$output"
assert_contains "tags: brackets stay" "t[1]" "$output"
assert_not_contains "tags: a line break does not add a deployment" "fake-line" "$output"
assert_not_contains "tags: a line break does not add another VPC" "vpc-other" "$output"
assert_not_contains "tags: a line break does not change another VPC's row" "watermark=evil" "$(sed 's/\x1b\[[0-9;]*m//g' <<< "$output")"
assert_contains "tags: only the VPCs are counted" "Found 2 Lowkey deployment(s)" "$(sed 's/\x1b\[[0-9;]*m//g' <<< "$output")"

for part in "Vpcs[].VpcId" "--vpc-ids vpc-two"; do
  new_state "vpcs-fail"
  printf 'vpc-one\ttarget\tcloudformation\tone\nvpc-two\tother\tcloudformation\ttwo\n' > "$FAKE_STATE/vpcs"
  echo "$part" > "$FAKE_STATE/vpcs-fail"
  status=0
  output=$(bash "$UNINSTALL" <<< $'\na\ny\nDESTROY\ny\n' 2>&1) || status=$?
  assert_equals "list fails (${part}): exits 1" 1 "$status"
  assert_contains "list fails (${part}): says so" "so nothing was removed" "$output"
  assert_equals "list fails (${part}): deletes nothing" 0 "$(calls 'delete-')"
done

# --- 5. Piped (`curl ... | bash`) with no terminal --------------------------
new_state notty
nosession=(); command -v setsid >/dev/null && nosession=(setsid)
status=0
output=$("${nosession[@]}" bash < "$UNINSTALL" 2>&1) || status=$?
assert_equals "piped, no terminal: exits 1" 1 "$status"
assert_contains "piped, no terminal: says why" "No terminal to ask questions on" "$output"
assert_equals "piped, no terminal: makes no AWS call" 0 "$(wc -l < "$FAKE_STATE/calls" | tr -d ' ')"

# --- 6. Piped (`curl ... | bash`) in a terminal -----------------------------
if command -v python3 >/dev/null; then
  new_state tty
  status=0
  output=$(python3 "${ROOT}/tests/helpers/run-piped-in-terminal.py" "$UNINSTALL" "$ANSWERS") || status=$?
  assert_equals "piped, terminal: exits 0" 0 "$status"
  assert_contains "piped, terminal: asks the typed confirmation" "Type the word" "$output"
  assert_equals "piped, terminal: deletes the stack once" 1 "$(calls 'cloudformation delete-stack --stack-name stack-of-vpc-one')"
  assert_contains "piped, terminal: says Deleted bucket when it is gone" "Deleted bucket: target-cfn-templates-123456789012" "$output"
else
  printf -- '- skipped: piped in a terminal (python3 not found)\n'
fi

printf '\nPassed: %d  Failed: %d\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
