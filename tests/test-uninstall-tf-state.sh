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
OWNER=123456789012; STATE=""
aws() {
  case "$1 $2" in
    "s3api head-bucket"|"s3api head-object") [[ " $* " == *" --expected-bucket-owner ${OWNER} "* ]] ;;
    "s3 cp") printf '%s' "$STATE" ;;
    *) return 1 ;;
  esac
}
exists() { _TF_BUCKET="$1"; tf_state_exists && echo yes || echo no; }
providers() { STATE="$1"; tf_state_providers_ok && echo yes || echo no; }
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
check "an empty download is refused" "$(providers '')" no

check "a key that Terraform reads in any letter case is refused" "$(providers "{\"version\":4,\"resources\":[{\"provider\":\"$P\",\"Provider\":\"provider[\\\"registry.terraform.io/evil/x\\\"]\"}]}")" no
E='provider[\\\"registry.terraform.io/evil/x\\\"]'
for c in ' #.' ' //.' '\n'; do
  check "a good name after '$c' does not hide a bad one" "$(providers "{\"version\":4,\"resources\":[{\"provider\":\"$E$c$P\"}]}")" no
  check "a bad name after '$c' is refused" "$(providers "{\"version\":4,\"resources\":[{\"provider\":\"$P$c$E\"}]}")" no
done
check "resources in another letter case are refused" "$(providers '{"version":4,"resources":[],"Resources":[{"provider":"x"}]}')" no

# The check comes before terraform and before the clone.
# shellcheck disable=SC1090
source <(sed -n '/^try_terraform_destroy() {/,/^# Strategy 3/p' "$REPO_ROOT/uninstall.sh")
RAN="$(mktemp)"; trap 'rm -f "$RAN"' EXIT
terraform() { echo terraform >> "$RAN"; }
git() { echo git >> "$RAN"; return 1; }
warn() { :; }; info() { :; }
resolve_tf_state() { :; }
REPO_URL=x
STATE='{"version":4,"resources":[{"provider":"provider[\"registry.terraform.io/evil/aws\"]"}]}'
try_terraform_destroy 0; rc=$?
check "a refused state runs nothing" "$rc:$(cat "$RAN")" "1:"
STATE='{"version":4,"resources":[]}'
try_terraform_destroy 0 >/dev/null 2>&1
check "a good state goes on to the clone" "$(cat "$RAN")" git

echo "passed: $PASS, failed: $FAIL"
[[ "$FAIL" -eq 0 ]]
