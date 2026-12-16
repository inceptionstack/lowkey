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
#   versions-left  present while the bucket still holds object versions
#   bucket-gone    present once the bucket is deleted
#   rb-fails       present to make the bucket delete fail
cat > "$WORK/bin/aws" <<'FAKE'
#!/usr/bin/env bash
[[ "${1:-}" == "--no-cli-pager" ]] && shift
echo "$*" >> "$FAKE_STATE/calls"
case "$1:${2:-}" in
  --version:*)        echo "aws-cli/2.0.0 fake" ;;
  sts:*)              if [[ "$*" == *Arn* ]]; then echo "arn:aws:iam::123456789012:user/tester"; else echo "123456789012"; fi ;;
  configure:get)      echo "us-east-1" ;;
  ec2:describe-vpcs)  cat "$FAKE_STATE/vpcs" ;;
  ec2:describe-instances) echo "1" ;;
  ec2:describe-tags)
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
    [[ "$*" == *cfn-templates* && ! -e "$FAKE_STATE/bucket-gone" ]] || exit 254
    echo '{ "BucketArn": "arn:aws:s3:::fake", "BucketRegion": "us-east-1" }' ;;
  s3api:list-object-versions)
    if [[ "$*" == *Versions* && -e "$FAKE_STATE/versions-left" ]]; then
      echo '{ "Objects": [ { "Key": "template.yaml", "VersionId": "v1" } ], "Quiet": true }'
    else
      echo '{ "Objects": null, "Quiet": true }'
    fi ;;
  s3api:delete-objects) rm -f "$FAKE_STATE/versions-left" ;;
  s3:rb)
    [[ ! -e "$FAKE_STATE/rb-fails" && ! -e "$FAKE_STATE/versions-left" ]] || exit 1
    touch "$FAKE_STATE/bucket-gone"
    echo "remove_bucket: fake" ;;
  *) echo "unexpected fake AWS call: $*" >&2; exit 1 ;;
esac
FAKE
chmod +x "$WORK/bin/aws"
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

# --- 3. Wrong typed confirmation --------------------------------------------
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
