#!/usr/bin/env bash
# tests/test-uninstall-tf-state.sh — uninstall.sh runs terraform only on a state
# file in this account's own bucket that names HashiCorp providers only.
# No AWS: `aws` is a stub.
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0; FAIL=0
check() { if [[ "$2" == "$3" ]]; then echo "  ok: $1"; PASS=$((PASS + 1)); else echo "  FAIL: $1: got '$2', want '$3'"; FAIL=$((FAIL + 1)); fi; }

# shellcheck disable=SC1090
source <(sed -n '/^# The bucket name can come from a VPC tag/,/^# Phase: Banner/p' "$REPO_ROOT/uninstall.sh")

_TF_BUCKET=b ACCOUNT_ID=123456789012; SCAN_REGION=us-east-1; _TF_KEY=lowkey/terraform.tfstate
OWNER=123456789012; STATE=""; NEXT_STATE=""
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
aws() {
  case "$1 $2" in
    "s3api head-bucket"|"s3api head-object") [[ " $* " == *" --expected-bucket-owner ${OWNER} "* ]] ;;
    "s3api get-object")
      # The last argument is the file to write. A second read gets another state.
      [[ " $* " == *" --expected-bucket-owner ${OWNER} "* ]] || return 1
      printf '%s' "$STATE" > "${!#}"; STATE="$NEXT_STATE" ;;
    *) return 1 ;;
  esac
}
exists() { _TF_BUCKET="$1"; tf_state_exists && echo yes || echo no; }
providers() { printf '%s' "$1" > "$WORK/state"; tf_state_providers_ok "$WORK/state" && echo yes || echo no; }
P='provider[\"registry.terraform.io/hashicorp/aws\"]'

echo "terraform state checks"
check "own bucket is used" "$(exists lowkey-tfstate-123456789012)" yes
OWNER=999999999999
check "a bucket of another account is not used" "$(exists lowkey-tfstate-123456789012)" no
OWNER=123456789012
check "a bucket name with a quote is not used" "$(exists 'x" evil = "y')" no
check "HashiCorp providers pass" "$(providers "{\"version\":4,\"resources\":[{\"provider\":\"$P\"},{\"provider\":\"module.net.$P.west\"}]}")" yes
check "an empty state passes" "$(providers '{"version":4,"resources":[]}')" yes
check "another provider is refused" "$(providers "{\"version\":4,\"resources\":[{\"provider\":\"$P\"},{\"provider\":\"provider[\\\"registry.terraform.io/evil/aws\\\"]\"}]}")" no
check "another registry is refused" "$(providers '{"version":4,"resources":[{"provider":"provider[\"evil.example/hashicorp/aws\"]"}]}')" no
check "a resource with no provider is refused" "$(providers '{"version":4,"resources":[{"type":"x"}]}')" no
check "an old state version is refused" "$(providers '{"version":3,"modules":[]}')" no
check "a file that is not JSON is refused" "$(providers 'not json')" no
STATE=""; check "an empty download is refused" "$(fetch_tf_state "$WORK/state" && echo yes || echo no)" no
STATE="x"; check "a download that is not empty is used" "$(fetch_tf_state "$WORK/state" && echo yes || echo no)" yes

check "a key that Terraform reads in any letter case is refused" "$(providers "{\"version\":4,\"resources\":[{\"provider\":\"$P\",\"Provider\":\"provider[\\\"registry.terraform.io/evil/x\\\"]\"}]}")" no
E='provider[\\\"registry.terraform.io/evil/x\\\"]'
for c in ' #.' ' //.' '\n'; do
  check "a good name after '$c' does not hide a bad one" "$(providers "{\"version\":4,\"resources\":[{\"provider\":\"$E$c$P\"}]}")" no
  check "a bad name after '$c' is refused" "$(providers "{\"version\":4,\"resources\":[{\"provider\":\"$P$c$E\"}]}")" no
done
vpc() { printf '%s' "$1" > "$WORK/state"; tf_state_is_of_vpc "$WORK/state" vpc-one && echo yes || echo no; }
check "the state of this VPC is used" "$(vpc '{"outputs":{"vpc_id":{"value":"vpc-one"}}}')" yes
check "the state of another VPC is not used" "$(vpc '{"outputs":{"vpc_id":{"value":"vpc-two"}}}')" no
check "a state that names no VPC is not used" "$(vpc '{"outputs":{}}')" no
check "resources in another letter case are refused" "$(providers '{"version":4,"resources":[],"Resources":[{"provider":"x"}]}')" no
types() { printf '%s' "$1" > "$WORK/state"; tf_state_types_ok "$WORK/state" && echo yes || echo no; }
check "resources that lowkey made pass" "$(types '{"resources":[{"mode":"managed","type":"aws_vpc"},{"mode":"managed","type":"aws_instance"}]}')" yes
check "a data source of another kind passes" "$(types '{"resources":[{"mode":"data","type":"aws_ami"}]}')" yes
check "a resource that lowkey never made is refused" "$(types '{"resources":[{"mode":"managed","type":"aws_vpc"},{"mode":"managed","type":"aws_s3_bucket"}]}')" no
check "a resource with no mode is refused" "$(types '{"resources":[{"type":"aws_s3_bucket"}]}')" no
check "a resource with no type is refused" "$(types '{"resources":[{"mode":"managed"}]}')" no

# The check comes before terraform and before the clone, and terraform gets the
# file that was checked, not a second download.
# shellcheck disable=SC1090
source <(sed -n '/^try_terraform_destroy() {/,/^# Strategy 3/p' "$REPO_ROOT/uninstall.sh")
RAN="$WORK/ran"; : > "$RAN"
export TMPDIR="$WORK/tmp"; mkdir "$TMPDIR"
RED="" GREEN="" NC="" TF_RC=0
terraform() {
  echo "terraform $1" >> "$RAN"
  [[ "$1" != destroy ]] || echo "$* ${TF_WORKSPACE:-}" > "$WORK/args"
  [[ "$1" != destroy ]] || cp terraform.tfstate "$WORK/used"
  ls ./*.tf >> "$RAN" 2>/dev/null
  return "$TF_RC"
}
git() { echo git >> "$RAN"; mkdir -p "${!#}/deploy/terraform"; }
warn() { :; }; info() { :; }
resolve_tf_state() { :; }
REPO_URL=x
BAD='{"version":4,"resources":[{"provider":"provider[\"registry.terraform.io/evil/aws\"]"}]}'
GOOD='{"version":4,"outputs":{"vpc_id":{"value":"vpc-one"}},"resources":[]}'
VPC_IDS=(vpc-one)

STATE='{"version":4,"outputs":{"vpc_id":{"value":"vpc-other"}},"resources":[]}'
(try_terraform_destroy 0 && exit; exit 1); rc=$?
check "the state of something else runs nothing" "$rc:$(cat "$RAN"):$(ls -A "$TMPDIR")" "1::"

STATE='{"version":4,"outputs":{"vpc_id":{"value":"vpc-one"}},"resources":[{"mode":"managed","type":"aws_s3_bucket","provider":"provider[\"registry.terraform.io/hashicorp/aws\"]"}]}'
(try_terraform_destroy 0 && exit; exit 1); rc=$?
check "a state with a resource that lowkey never made runs nothing" "$rc:$(cat "$RAN"):$(ls -A "$TMPDIR")" "1::"

STATE="$BAD"
(try_terraform_destroy 0 && exit; exit 1); rc=$?
check "a refused state runs nothing" "$rc:$(cat "$RAN")" "1:"
check "a refused state leaves no file behind" "$(ls -A "$TMPDIR")" ""

STATE="$GOOD"; NEXT_STATE="$BAD"; export TF_WORKSPACE=prod
(try_terraform_destroy 0 && exit; exit 1) >/dev/null 2>&1; rc=$?
check "a good state is destroyed, with no backend file" "$rc:$(tr '\n' ' ' < "$RAN")" "0:git terraform init terraform destroy "
check "terraform asks no question and uses this region and the default workspace" "$(cat "$WORK/args")" \
  "destroy -input=false -auto-approve -var aws_region=us-east-1 -var profile_name=personal_assistant "
check "terraform gets the state that was checked" "$(cat "$WORK/used" 2>/dev/null)" "$GOOD"
check "no state is left behind" "$(ls -A "$TMPDIR")" ""

STATE="$GOOD"; TF_RC=1
(try_terraform_destroy 0 && exit; exit 1) >/dev/null 2>&1; rc=$?
check "a failed terraform run is reported" "$rc" 1
check "a failed terraform run leaves no state behind" "$(ls -A "$TMPDIR")" ""

echo "passed: $PASS, failed: $FAIL"
[[ "$FAIL" -eq 0 ]]
