#!/usr/bin/env bash
# tests/test-uninstall-iam.sh — uninstall.sh deletes only the IAM roles, user and
# instance profile of the deployment that is removed, names each one that is
# left, and says "removed" only when nothing is.
# No AWS: `aws` is a made-up account, one file per role, user and profile.
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
UNINSTALL="${UNINSTALL_OVERRIDE:-${REPO_ROOT}/uninstall.sh}"
PASS=0; FAIL=0
check() { if [[ "$2" == "$3" ]]; then echo "  ok: $1"; PASS=$((PASS + 1)); else echo "  FAIL: $1: got '$2', want '$3'"; FAIL=$((FAIL + 1)); fi; }
has() { if grep -qF -- "$2" <<< "$OUT"; then echo "  ok: $1"; PASS=$((PASS + 1)); else echo "  FAIL: $1: missing '$2' in: $OUT"; FAIL=$((FAIL + 1)); fi; }
hasnt() { if ! grep -qF -- "$2" <<< "$OUT"; then echo "  ok: $1"; PASS=$((PASS + 1)); else echo "  FAIL: $1: unexpected '$2' in: $OUT"; FAIL=$((FAIL + 1)); fi; }

# The functions, without the last line that starts the script.
# shellcheck disable=SC1090
source <(sed '$d' "$UNINSTALL")
set +e
sleep() { :; }

WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
SCAN_REGION=us-east-1; ACCOUNT_ID=123456789012
no_such() { echo "An error occurred (NoSuchEntity)" >&2; return 254; }

# The account in $A: role/<name> and user/<name> hold the tags ("key<tab>value"),
# profile/<name> the role in it, login/<name> says that the user has a password.
# Other files: vpc, vpc-stays, stack (its name), stack-iam, stack-ok (the stack
# can be deleted), instances ("id<tab>watermark, or the ARN of its profile"), denied (get-* is refused).
aws() {
  local all="$*" name="" kind profile f
  profile="${all#*--instance-profile-name }"; profile="${profile%% *}"
  case "$all" in *"--role-name "*) name="${all#*--role-name }" ;; *"--user-name "*) name="${all#*--user-name }" ;; esac
  name="${name%% *}"
  case "$1:$2" in
    iam:get-*)
      [[ ! -e "$A/denied" ]] || { echo "An error occurred (AccessDenied)" >&2; return 254; }
      case "$2" in get-role) f="role/$name" ;; get-user) f="user/$name" ;; *) f="profile/$profile" ;; esac
      [[ -e "$A/$f" ]] || no_such ;;
    iam:list-role-tags|iam:list-user-tags) kind="${2#list-}"; cat "$A/${kind%-tags}/$name" 2>/dev/null || no_such ;;
    iam:list-instance-profiles-for-role) grep -lx "$name" "$A"/profile/* 2>/dev/null | sed 's#.*/##'; return 0 ;;
    iam:remove-role-from-instance-profile) : > "$A/profile/$profile" ;;
    iam:delete-instance-profile) [[ ! -s "$A/profile/$profile" ]] && rm "$A/profile/$profile" ;;
    iam:delete-role) [[ ! -e "$A/role-stays" ]] && ! grep -qx "$name" "$A"/profile/* 2>/dev/null && rm "$A/role/$name" ;;
    iam:delete-login-profile) rm "$A/login/$name" 2>/dev/null || no_such ;;
    iam:delete-user) [[ ! -e "$A/login/$name" ]] && rm "$A/user/$name" ;;
    iam:detach-role-policy|iam:delete-role-policy) echo "$name" >> "$A/stripped" ;;
    iam:list-attached-role-policies) echo arn:p ;;
    iam:list-*) ;;
    ec2:describe-tags) cat "$A/stack" 2>/dev/null || echo None ;;
    ec2:describe-instances) if [[ "$all" == *loki:watermark* || "$all" == *IamInstanceProfile* ]]; then cat "$A/instances" 2>/dev/null; else cut -f1 "$A/instances" 2>/dev/null; fi; return 0 ;;
    ec2:terminate-instances) echo "$all" >> "$A/terminated" ;;
    ec2:describe-vpcs) [[ -e "$A/vpc" ]] || { echo "An error occurred (InvalidVpcID.NotFound)" >&2; return 254; } ;;
    ec2:revoke-*|ec2:delete-security-group|ec2:disassociate-*) echo '{ "Return": true }' ;;
    ec2:describe-security-groups) echo sg-1 ;;
    ec2:describe-security-group-rules) echo sgr-1 ;;
    ec2:describe-route-tables) echo rtb-1 ;;
    ec2:delete-vpc) [[ ! -e "$A/vpc-stays" ]] && rm "$A/vpc" ;;
    ec2:*) ;;
    s3api:head-bucket) return 254 ;;
    cloudformation:describe-stack-resources)
      if [[ "$all" == *LoadBalancer* ]]; then [[ ! -e "$A/costly-fails" ]] && cat "$A/costly" 2>/dev/null || [[ ! -e "$A/costly-fails" ]]
      elif [[ "$all" == *AWS::IAM::Role* ]]; then [[ ! -e "$A/stack-iam-fails" ]] && cat "$A/stack-iam"
      elif [[ "$all" == *AWS::EC2::Instance* ]]; then echo i-ours
      else echo vpc-1; fi ;;
    cloudformation:delete-stack) if [[ -e "$A/stack-ok" ]]; then rm -rf "$A"/role/box-* "$A"/profile/box-* "$A/vpc"; fi ;;
    cloudformation:describe-stacks) if [[ -e "$A/stack-ok" ]]; then echo "does not exist"; return 254; else echo DELETE_FAILED; fi ;;
    *) echo "unexpected call: $all" >> "$WORK/unexpected"; return 1 ;;
  esac
}
TAGS=$'loki:managed\ttrue\nloki:watermark\t'
account() { A="$WORK/account-$1"; mkdir -p "$A"/{role,user,profile,login}; touch "$A/vpc"; }
role() { printf '%s%s\n' "$TAGS" "$2" > "$A/role/$1"; }
user() { printf '%s%s\n' "$TAGS" "$2" > "$A/user/$1"; }
# one_deployment <watermark> <VPC name> [method]
one_deployment() { VPC_IDS=(vpc-1); WATERMARKS=("$1"); NAMES=("$2"); METHODS=("${3:-unknown}"); DEPLOY_COUNT=1; TARGETS=(0); }
# run: removes deployment 0, then prints the end of the script.
run() { NOT_REMOVED=0; IAM_DELETED=" "; remove_deployment 0 > "$WORK/out" 2>&1; show_done >> "$WORK/out" 2>&1; OUT=$(sed 's/\x1b\[[0-9;]*m//g; s/\\033\[[0-9;]*m//g' "$WORK/out"); }
names_in() { (cd "$A" && ls "$1" | tr '\n' ' '); }

echo "Which names are deleted, without a stack"
account names; one_deployment one one-vpc
for r in one-role one-bedrock-form-role one-ab12-role my-one-role one-other-role one-webui-edge-role; do role "$r" one; done
role two-role two; role one-admin-pw-role two
echo $'Name\tx' > "$A/role/one-webui-user-creation-role"   # has the name, but not lowkey's tag
printf '%sone\nloki:deploy-method\tcloudformation\n' "$TAGS" > "$A/role/one-security-enable-role"
user one-admin one; user one-ab12-admin one; touch "$A/login/one-admin"
echo one-role > "$A/profile/one-profile"
run
check "roles: only full names, with the tag, of no other watermark or stack" "$(names_in role)" \
  "my-one-role one-ab12-role one-admin-pw-role one-other-role one-security-enable-role one-webui-edge-role one-webui-user-creation-role two-role "
check "users: only the full name, also with a console password" "$(names_in user)" "one-ab12-admin "
check "the instance profile" "$(names_in profile)" ""
has "names a role without the tag" "Left: IAM role one-webui-user-creation-role"
for n in one-admin-pw-role one-security-enable-role; do has "says that ${n} is another's" "Not touched: IAM role ${n}"; done
has "names the edge role, and why it stays" "Left: IAM role one-webui-edge-role. It belongs to the edge stack"
hasnt "does not name a deleted role" "Left: IAM role one-role"
hasnt "does not name another deployment's role" "one-ab12-role"
hasnt "does not say removed" "Deployment one removed"
hasnt "no green box" "deployment(s) removed "
has "counts it as not removed" "Removed 0 deployment(s)"

echo "All gone"
account clean; one_deployment one one-vpc; role one-role one; echo one-role > "$A/profile/one-profile"
run
has "says removed" "Deployment one removed"; has "counts it" "Removed 1 deployment(s)"; hasnt "names nothing" "Left: "
account edge; one_deployment one one-vpc; role one-role one; echo x > "$A/role/one-webui-edge-role"
run
has "only the edge role is left: removed" "Deployment one removed"; has "and it is named" "Left: IAM role one-webui-edge-role"

echo "Something is left"
account rolestays; one_deployment one one-vpc; role one-role one; touch "$A/role-stays"; run
has "a role that cannot be deleted" "Left: IAM role one-role"; hasnt "a role that cannot be deleted: not removed" "Deployment one removed"
account orphan; one_deployment one one-vpc; touch "$A/profile/one-profile"; run
has "an instance profile without its role" "Left: IAM instance-profile one-profile"; hasnt "an instance profile: not removed" "Deployment one removed"
account olduser; one_deployment one one-vpc; echo x > "$A/user/one-admin"; run
has "a user without the tag" "Left: IAM user one-admin"
account vpcstays; one_deployment one one-vpc; touch "$A/vpc-stays"; run
has "the VPC" "Left: VPC vpc-1"; hasnt "the VPC: not removed" "Deployment one removed"
account denied; one_deployment one one-vpc; touch "$A/denied"; run
has "IAM may not be read: says so" "Could not check: IAM role one-role"; hasnt "IAM may not be read: not removed" "Deployment one removed"
account othername; one_deployment lowkey box-vpc; role box-role lowkey; touch "$A/profile/box-profile"; run
has "the watermark is not the name: found by the VPC's name" "Left: IAM role box-role"
check "the watermark is not the name, no stack: nothing is deleted" "$(names_in role)" "box-role "
account noname; one_deployment unknown unnamed; run
has "no name at all: says so" "do not tell the deployment's name"; hasnt "no name at all: not removed" "Deployment unknown removed"
account quote; one_deployment "x') || contains(RoleName, '" y; role x-role x; run
has "a watermark with a quote: says so" "not a lowkey name"; check "a watermark with a quote: nothing is deleted" "$(names_in role)" "x-role "

echo "Another deployment"
account stays; one_deployment one one-vpc; role one-role one
VPC_IDS+=(vpc-2); WATERMARKS+=(one); NAMES+=(b-vpc); METHODS+=(unknown); DEPLOY_COUNT=2; run
check "one that stays has the same watermark: its role stays" "$(names_in role)" "one-role "
has "one that stays has the same watermark: says so" "Another deployment has the watermark one"
TARGETS=(0 1); run
check "both are removed: the role goes" "$(names_in role)" ""
account shared; one_deployment one one-vpc; role one-role one; echo one-role > "$A/profile/one-profile"; echo one-role > "$A/profile/other-profile"; run
check "the role is in another's profile too: nothing is changed" "$(names_in role)$(names_in profile)$(cat "$A/stripped" 2>/dev/null)" "one-role one-profile other-profile "
has "the role is in another's profile too: named" "Left: IAM role one-role"
account livesthere; one_deployment one one-vpc; role one-role one; printf 'i-1\tx/one-profile\ni-2\tx/two-profile\n' > "$A/instances"; run
check "its machine is in the VPC: no machine is terminated" "$(cat "$A/terminated" 2>/dev/null)" ""
has "its machine is in the VPC: says so" "has instances of another Lowkey deployment"; hasnt "its machine is in the VPC: not removed" "Deployment one removed"
PROFILES=arn:aws:iam::123456789012:instance-profile
for theirs in "$PROFILES/two-profile" "$PROFILES/x-one-profile" None; do
  account "alone-${theirs##*/}"; one_deployment one one-vpc terraform; printf 'i-2\t%s\tterraform\tNone\n' "$theirs" > "$A/instances"; run
  check "only its machine is left in the VPC (${theirs##*/}): not terminated" "$(cat "$A/terminated" 2>/dev/null)" ""
done
for theirs in $'cloudformation\tNone' $'sam\tNone' $'None\tone-stack'; do
  account "later-${theirs//$'\t'/-}"; one_deployment one one-vpc terraform; printf 'i-2\t%s/one-profile\t%s\n' "$PROFILES" "$theirs" > "$A/instances"; run
  check "a later stack with the same name uses the VPC (${theirs//$'\t'/, }): not terminated" "$(cat "$A/terminated" 2>/dev/null)" ""
done
account ownmachine; one_deployment one one-vpc terraform; printf 'i-1\t%s/one-profile\tterraform\tNone\n' "$PROFILES" > "$A/instances"; run
check "only its own machine: terminated" "$(grep -c i-1 "$A/terminated")" 1
account renamed; one_deployment one "my vpc" terraform; printf 'i-1\t%s/one-profile\tterraform\tNone\n' "$PROFILES" > "$A/instances"; run
check "the VPC has another kind of name: not terminated" "$(cat "$A/terminated" 2>/dev/null)" ""; has "the VPC has another kind of name: says so" "not certain whose they are"
# A deployment in another region is named lowkey; this one has lowkey only as
# its watermark.
for method in terraform sam cloudformation; do
  account "region-$method"; one_deployment lowkey box-vpc terraform
  printf '%slowkey\nloki:deploy-method\t%s\n' "$TAGS" "$method" > "$A/role/lowkey-role"; echo lowkey-role > "$A/profile/lowkey-profile"; run
  check "a role in another region (${method}): stays" "$(names_in role)$(names_in profile)" "lowkey-role lowkey-profile "
  [[ "$method" == terraform ]] && continue
  hasnt "a role in another region (${method}): not called left" "Left: IAM"; has "a role in another region (${method}): the deployment is removed" "Deployment lowkey removed"
done
account tagsonce; one_deployment one one-vpc; role one-role one
eval "$(declare -f iam_tags | sed '1s/iam_tags/real_iam_tags/')"
iam_tags() { if [[ -e "$A/read" ]]; then return 1; fi; touch "$A/read"; real_iam_tags "$@"; }
run; check "the tags cannot be read again: nothing is deleted" "$(names_in role)" "one-role "
iam_tags() { real_iam_tags "$@"; }

echo "With a stack"
stack_account() {
  account "$1"; one_deployment lowkey box-vpc cloudformation; echo box-stack > "$A/stack"
  role box-role lowkey; role box-security-enable-role lowkey; role lowkey-role lowkey; echo box-role > "$A/profile/box-profile"
  printf 'AWS::IAM::Role\tbox-role\nAWS::IAM::Role\tbox-security-enable-role\nAWS::IAM::InstanceProfile\tbox-profile\n' > "$A/stack-iam"
}
stack_account stackok; touch "$A/stack-ok"; echo x > "$A/role/box-webui-edge-role.keep"; run
has "deleted: says removed" "Deployment lowkey removed via CloudFormation"
hasnt "deleted: another's role with the watermark as its name is not called left" "lowkey-role"
stack_account stackfails; run
check "delete fails, the watermark is not the name: its roles go, another's stays" "$(names_in role)" "lowkey-role "
has "delete fails: the stack is named" "Left: CloudFormation stack box-stack"; hasnt "delete fails: not removed" "Deployment lowkey removed"
hasnt "delete fails: another's role is not called left" "lowkey-role"
hasnt "delete fails: no raw JSON on the screen" '"Return"'
hasnt "delete fails, no load balancer: none is named" "Left: load balancer"
stack_account costly; printf 'AWS::ElasticLoadBalancingV2::LoadBalancer\tarn:lb-1\nAWS::CloudFront::Distribution\tE123\nAWS::CloudFront::Distribution\tNone\n' > "$A/costly"; run
has "delete fails: the load balancer is named" "Left: load balancer arn:lb-1"; has "delete fails: the CloudFront site is named" "Left: CloudFront site E123"
hasnt "delete fails: one that was never made is not named" "CloudFront site None"
stack_account costlyfails; touch "$A/costly-fails"; run
has "delete fails, the stack cannot be read: says so" "Could not check: the load balancer and the CloudFront site of stack box-stack"
stack_account oldstack; echo $'Name\tx' > "$A/role/box-security-enable-role"; run
has "a stack from before the tags: its role is named" "Left: IAM role box-security-enable-role"
for ok in yes no; do
  stack_account "notmade-$ok"; role one-role lowkey; [[ "$ok" == no ]] || touch "$A/stack-ok"
  printf 'AWS::IAM::Role\tone-role\tCREATE_FAILED\n' >> "$A/stack-iam"; run
  has "a role that the stack failed to make (stack deleted: ${ok}): named" "Could not tell whose: IAM role one-role"
  check "a role that the stack failed to make (stack deleted: ${ok}): stays" "$(names_in role)" "lowkey-role one-role "
done
account keptvpc; one_deployment one one-vpc cloudformation; printf '%sone\nloki:deploy-method\tcloudformation\n' "$TAGS" > "$A/role/one-role"; run
has "its own old stack is gone, its role is not: named" "Left: IAM role one-role"; hasnt "its own old stack is gone, its role is not: not removed" "Deployment one removed"
stack_account unreadable; touch "$A/stack-iam-fails"; run
has "the stack's names cannot be read: says so" "Could not read which IAM roles stack box-stack had"
check "the stack's names cannot be read: nothing is deleted" "$(names_in role)" "box-role box-security-enable-role lowkey-role "
stack_account sharedvpc; printf 'i-ours\tlowkey\ni-theirs\tlowkey\n' > "$A/instances"; run
check "another machine in the VPC, same watermark: not terminated" "$(cat "$A/terminated" 2>/dev/null)" ""
check "another machine in the VPC: the roles stay" "$(names_in role)" "box-role box-security-enable-role lowkey-role "
has "another machine in the VPC: the roles are named" "Left: IAM role box-role"

echo "The exit code"
for left in no yes; do
  account "exit-$left"; one_deployment one one-vpc; [[ "$left" == no ]] || touch "$A/vpc-stays"
  ( for f in use_terminal_when_piped show_banner preflight discover_deployments select_targets confirm_destruction offer_state_cleanup; do eval "$f() { :; }"; done
    NOT_REMOVED=0; set -e; main ) > /dev/null 2>&1; code=$?
  check "something is left (${left}): the exit code" "$code" "$([[ "$left" == yes ]] && echo 1 || echo 0)"
done

echo "The templates"
CFN="$REPO_ROOT/deploy/cloudformation"
names=$(sed -n "s/^ *RoleName: !Sub '\${EnvironmentName}\(-[a-z-]*\)'.*/\1/p" "$CFN/template.yaml")
check "the template has role names" "$([[ -n "$names" ]] && echo yes)" yes
for n in $names; do
  check "the script knows ${n}" "$(iam_names x | grep -cx "role x${n}")" 1
  check "the template tags ${n}" "$(awk -v n="}${n}'" 'index($0, "RoleName:") { on = index($0, n) } /^  [A-Za-z]/ { on = 0 } on && /Key: loki:managed/' "$CFN/template.yaml" | wc -l | tr -d ' ')" 1
done
check "the edge role has no tag: its stack stays" "$(sed -n '/^  WebUIEdgeLambdaRole:/,/^  WebUIEdgeLambdaFunction:/p' "$CFN/edge-stack.yaml" | grep -c 'loki:managed')" 0
check "the script never deletes the edge role" "$(iam_names x | grep -c edge)" 0
check "no unknown AWS call" "$(cat "$WORK/unexpected" 2>/dev/null)" ""

echo "Passed: ${PASS}  Failed: ${FAIL}"
[[ "$FAIL" -eq 0 ]]
