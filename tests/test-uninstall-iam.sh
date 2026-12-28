#!/usr/bin/env bash
# tests/test-uninstall-iam.sh — the manual clean-up of uninstall.sh deletes only
# the IAM roles and the user of the deployment that is removed.
# No AWS: `aws` is a stub.
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
UNINSTALL="${UNINSTALL_OVERRIDE:-${REPO_ROOT}/uninstall.sh}"
PASS=0; FAIL=0
check() { if [[ "$2" == "$3" ]]; then echo "  ok: $1"; PASS=$((PASS + 1)); else echo "  FAIL: $1: got '$2', want '$3'"; FAIL=$((FAIL + 1)); fi; }

# shellcheck disable=SC1090
source <(sed -n '/^# IAM cleanup (roles/,/^# Post-removal/p' "$UNINSTALL"; sed -n '/^watermark_stays() {/,/^}/p' "$UNINSTALL")

WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
ROLES="one-role one-bedrock-form-role one-webui-user-creation-role one-ab12-role my-one-role one-other-role two-role"
USERS="one-admin one-ab12-admin two-admin"
UNTAGGED=" one-webui-user-creation-role "   # has the name, but not lowkey's tag
info() { :; }; warn() { echo "$1" >> "$WORK/warnings"; }
aws() {
  local all="$*" name=""
  case "$all" in *"--role-name "*) name="${all#*--role-name }" ;; *"--user-name "*) name="${all#*--user-name }" ;; esac
  name="${name%% *}"
  case "$2" in
    list-roles) echo "$ROLES" ;;   # as if the query matched every name
    list-users) echo "$USERS" ;;
    list-role-tags|list-user-tags) [[ " $ROLES $USERS " == *" $name "* && "$UNTAGGED" != *" $name "* ]] && echo true ;;
    delete-role|delete-user) echo "$name" >> "$WORK/deleted" ;;
  esac
}
# deleted <watermark>: the roles and users that the clean-up deletes for it.
deleted() {
  : > "$WORK/deleted"; : > "$WORK/warnings"
  cleanup_iam_resources "$1" >/dev/null
  sort "$WORK/deleted" | tr '\n' ' '
}

echo "IAM clean-up"
WATERMARKS=(one two); DEPLOY_COUNT=2; TARGETS=(0)
check "only the names that lowkey gives, and only with its tag" "$(deleted one)" "one-admin one-bedrock-form-role one-role "
check "a part of a name matches nothing" "$(deleted o)" ""
check "an empty watermark matches nothing" "$(deleted "")" ""
check "a watermark with a quote matches nothing" "$(deleted "x') || contains(RoleName, '")" ""
check "and it says so" "$(grep -c 'IAM' "$WORK/warnings")" 1
check "a deployment that stays keeps its roles" "$(deleted two)" ""
check "and it says so" "$(grep -c 'IAM' "$WORK/warnings")" 1
TARGETS=(0 1)
check "both removed: the second one's too" "$(deleted two)" "two-admin two-role "

# Every role name in the template must be in the script's list.
names=$(sed -n "s/^ *RoleName: !Sub '\${EnvironmentName}\(-[a-z-]*\)'.*/\1/p" "$REPO_ROOT/deploy/cloudformation/template.yaml")
check "the template has role names" "$([[ -n "$names" ]] && echo yes)" yes
for n in $names; do
  check "the script knows ${n}" "$(sed -n '/^cleanup_iam_roles() {/,/^}/p' "$UNINSTALL" | grep -cE -- "(^| )${n}( |;|\$)")" 1
done

echo "Passed: ${PASS}  Failed: ${FAIL}"
[[ "$FAIL" -eq 0 ]]
