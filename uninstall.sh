#!/usr/bin/env bash
# Lowkey — Uninstaller
# Usage: bash <(curl -sfL https://raw.githubusercontent.com/inceptionstack/lowkey/main/uninstall.sh)
#
# Finds all Lowkey deployments in your account (by loki:managed tag),
# lets you pick which to remove, and cleans up all resources.
set -euo pipefail
export AWS_PAGER=""
export PAGER=""
# Belt-and-suspenders: alias aws to always disable pager. "env", not "command":
# in bash 3.2 (macOS) a failure of "command" ends the script, also before "||".
aws() { env aws --no-cli-pager "$@"; }

UNINSTALLER_VERSION="0.1.0"
REPO_URL="https://github.com/inceptionstack/lowkey.git"
DEFAULT_TF_STATE_KEY="loki-agent/terraform.tfstate"

# ============================================================================
# UI helpers
# ============================================================================
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; BOLD='\033[1m'; NC='\033[0m'

info()  { echo -e "${BLUE}▸${NC} $1"; }
ok()    { echo -e "${GREEN}✓${NC} $1"; }
warn()  { echo -e "${YELLOW}⚠${NC} $1"; }
fail()  { echo -e "${RED}✗${NC} $1"; exit 1; }

# Where questions are read from. Standard input by default. With
# `curl ... | bash`, standard input is this script itself, so
# use_terminal_when_piped moves the questions to the terminal.
ASK_FD=0
SCRIPT_ON_STDIN=false
[[ -z "${BASH_SOURCE[0]:-}" ]] && SCRIPT_ON_STDIN=true

use_terminal_when_piped() {
  $SCRIPT_ON_STDIN || return 0
  if ! { exec 3</dev/tty; } 2>/dev/null; then
    fail "No terminal to ask questions on, so nothing was removed. Run this from a terminal, or save the script first and run: bash uninstall.sh"
  fi
  ASK_FD=3
}

prompt() {
  local text="$1" var="$2" default="${3:-}"
  local display="$text"; [[ -n "$default" ]] && display="$text [$default]"
  read -u "$ASK_FD" -rp "$(echo -e "${BOLD}${display}:${NC} ")" value
  eval "$var=\"\${value:-$default}\""
}

confirm() {
  local text="$1" default="${2:-default_no}"
  local hint="[y/N]"; [[ "$default" == "default_yes" ]] && hint="[Y/n]"
  read -u "$ASK_FD" -rp "$(echo -e "${BOLD}${text} ${hint}:${NC} ")" answer
  case "$default" in
    default_yes) [[ ! "$answer" =~ ^[Nn]$ ]] ;;
    *)           [[ "$answer" =~ ^[Yy]$ ]] ;;
  esac
}

require_cmd() { command -v "$1" &>/dev/null || fail "$2"; }

# plain_text TEXT — text from a tag, which others in the account can set, as text
# that cannot change the screen: every character but plain ASCII becomes "?", and
# so does a backslash, because the lines above use echo -e. No bucket name or key
# with a "?" is ever used, so a changed value cannot name another deployment's.
plain_text() {
  local LC_ALL=C text="$1"
  text="${text//[^ -~]/?}"
  printf '%s' "${text//\\/?}"
}

# ============================================================================
# AWS helpers
# ============================================================================

verify_aws_credentials() {
  local sts_output sts_rc=0
  # "|| sts_rc=$?": without it set -e ends the script here, before the error
  # and the hint below are shown.
  sts_output=$(aws sts get-caller-identity 2>&1) || sts_rc=$?
  if [[ $sts_rc -ne 0 ]]; then
    warn "aws sts get-caller-identity failed:"
    warn "$sts_output"
    if aws configure list 2>/dev/null | grep -q 'access_key.*<not set>'; then
      fail "AWS credentials not configured. Run 'aws configure' first."
    else
      fail "Credentials configured (profile: ${AWS_PROFILE:-default}) but auth failed. Refresh session or check credential process."
    fi
  fi
}

# Get a single tag value from a resource. Returns "" if not found.
get_tag() {
  local resource_id="$1" tag_key="$2"
  local val
  val=$(aws ec2 describe-tags \
    --filters "Name=resource-id,Values=${resource_id}" "Name=key,Values=${tag_key}" \
    --region "$SCAN_REGION" --query 'Tags[0].Value' --output text 2>/dev/null || echo "")
  [[ "$val" == "None" ]] && val=""
  plain_text "$val"
}

# List EC2 resources in a VPC. Usage: list_vpc_resources <vpc_id> <resource_type> <jq_query>
# Returns space-separated IDs.
list_vpc_resources() {
  local vpc_id="$1" filter_type="$2" query="$3"
  aws ec2 "$filter_type" --filters "Name=vpc-id,Values=${vpc_id}" \
    --region "$SCAN_REGION" --query "$query" --output text 2>/dev/null || echo ""
}

# Resolve the TF state bucket for a deployment (tagged or conventional).
resolve_tf_state() {
  local idx="$1"
  _TF_BUCKET="${TF_BUCKETS[$idx]:-}"
  _TF_KEY="${TF_KEYS[$idx]:-$DEFAULT_TF_STATE_KEY}"
  # Fall back to conventional names
  if [[ -z "$_TF_BUCKET" ]]; then
    _TF_BUCKET="${WATERMARKS[$idx]}-tfstate-${ACCOUNT_ID}"
  fi
}

# The bucket name can come from a VPC tag, which others in the account can set.
# Use a bucket only when its name is well formed and this account owns it.
own_bucket_exists() {
  [[ "$1" =~ ^[a-z0-9.-]+$ ]] \
    && aws s3api head-bucket --bucket "$1" --expected-bucket-owner "$ACCOUNT_ID" --region "$SCAN_REGION" &>/dev/null
}

# Check if TF state file exists at the resolved location.
tf_state_exists() {
  own_bucket_exists "$_TF_BUCKET" && [[ "$_TF_KEY" =~ ^[A-Za-z0-9._/-]+$ ]] \
    && aws s3api head-object --bucket "$_TF_BUCKET" --key "$_TF_KEY" --expected-bucket-owner "$ACCOUNT_ID" --region "$SCAN_REGION" &>/dev/null
}

# Download the state to file $1. This is the only read of its content: the file
# that is checked is the file that terraform gets.
fetch_tf_state() {
  aws s3api get-object --bucket "$_TF_BUCKET" --key "$_TF_KEY" --expected-bucket-owner "$ACCOUNT_ID" \
    --region "$SCAN_REGION" "$1" &>/dev/null && [[ -s "$1" ]]   # jq before 1.7 passes an empty file
}

# Terraform downloads and runs every provider that the state in file $1 names.
# lowkey only ever used HashiCorp's own. An unknown state version fails the
# check, and so does a key such as "Provider": Terraform reads it, jq does not.
tf_state_providers_ok() {
  jq -e 'all((., .resources[]) | keys[]; test("^[a-z_]+$")) and .version == 4 and all(.resources[]?.provider; test("^(module\\.[A-Za-z0-9_-]+\\.)*provider\\[\"registry\\.terraform\\.io/hashicorp/[a-z0-9-]+\"\\](\\.[A-Za-z0-9_-]+)?$"))' "$1" &>/dev/null
}

# The bucket and the key come from VPC tags, so they may name the state of
# something else in the account. lowkey's config has the VPC as an output:
# use the state in file $1 only when it is the VPC $2 that is being removed.
tf_state_is_of_vpc() {
  jq -e --arg vpc "$2" '.outputs.vpc_id.value == $vpc' "$1" &>/dev/null
}

# Terraform destroys everything the state in file $1 lists, whatever the config
# says. Use it only when it lists nothing but the kinds of resources that
# lowkey's Terraform config ever made. Data sources are only read. (No IN():
# jq 1.5 does not have it.)
tf_state_types_ok() {
  jq -e 'all(.resources[] | select(.mode != "data") | .type;
    . as $t | any(("aws_ebs_volume", "aws_iam_access_key", "aws_iam_instance_profile", "aws_iam_role", "aws_iam_role_policy",
      "aws_iam_role_policy_attachment", "aws_iam_user", "aws_iam_user_policy_attachment", "aws_instance",
      "aws_internet_gateway", "aws_lambda_function", "aws_route_table", "aws_route_table_association",
      "aws_security_group", "aws_subnet", "aws_volume_attachment", "aws_vpc", "null_resource", "terraform_data"); . == $t))' "$1" &>/dev/null
}

# A bucket can be offered for deletion only when lowkey alone used it: this
# account owns it, and every object, old versions included, is under a key
# prefix that the installer writes. A name proves little: it is built from a
# VPC tag, and the installer also uses a bucket that already had the name.
bucket_is_only_lowkeys() {
  local others q="?!(starts_with(Key, 'lowkey/') || starts_with(Key, 'loki-agent/'))"
  own_bucket_exists "$1" || return 1
  others=$(aws s3api list-object-versions --bucket "$1" --expected-bucket-owner "$ACCOUNT_ID" --region "$SCAN_REGION" \
    --query "[Versions[${q}].VersionId || \`[]\`, DeleteMarkers[${q}].VersionId || \`[]\`][]" --output text 2>/dev/null) || return 1
  [[ -z "${others//[[:space:]]/}" ]]
}

# ============================================================================
# Phase: Banner
# ============================================================================
show_banner() {
  echo ""
  echo -e "${RED}╔══════════════════════════════════════════════╗${NC}"
  echo -e "${RED}║     🗑️  Lowkey — Uninstaller                  ║${NC}"
  printf "${RED}║${NC}  %-42s${RED}║${NC}\n" "v${UNINSTALLER_VERSION}"
  echo -e "${RED}╚══════════════════════════════════════════════╝${NC}"
  echo ""
  warn "This script ${BOLD}permanently destroys${NC}${YELLOW} Lowkey deployments."
  warn "There is NO undo. Data on EC2 instances will be LOST."
  echo ""
}

# ============================================================================
# Phase: Pre-flight
# ============================================================================
preflight() {
  info "Running pre-flight checks..."
  require_cmd aws "AWS CLI not found. Install: https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html"
  ok "AWS CLI: $(aws --version 2>&1 | head -1)"

  verify_aws_credentials
  ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text 2>/dev/null)
  CALLER_ARN=$(aws sts get-caller-identity --query Arn --output text 2>/dev/null)
  REGION=$(aws configure get region 2>/dev/null || echo "us-east-1")

  ok "Identity: ${CALLER_ARN}"
  echo -e "  ${BOLD}Account:${NC}  ${ACCOUNT_ID}"
  echo -e "  ${BOLD}Region:${NC}   ${REGION}"
  echo ""
}

# ============================================================================
# Phase: Discovery
# ============================================================================
discover_deployments() {
  prompt "AWS region to scan" SCAN_REGION "$REGION"
  echo ""
  info "Scanning for Lowkey deployments in ${SCAN_REGION}..."

  # First the ids alone, then each VPC by itself: a tag can hold tabs and line
  # breaks, and in one table it could add a VPC or change the row of another.
  local ids vpc_id row watermark method name
  ids=$(aws ec2 describe-vpcs \
    --filters "Name=tag:loki:managed,Values=true" \
    --region "$SCAN_REGION" --query 'Vpcs[].VpcId' --output text 2>/dev/null) \
    || fail "Could not list the VPCs in ${SCAN_REGION}, so nothing was removed."

  if [[ -z "$ids" ]]; then
    ok "No Lowkey deployments found in ${SCAN_REGION}"
    exit 0
  fi

  DEPLOY_COUNT=0
  VPC_IDS=(); WATERMARKS=(); METHODS=(); NAMES=()
  TF_BUCKETS=(); TF_KEYS=()

  for vpc_id in $ids; do
    row=$(aws ec2 describe-vpcs --vpc-ids "$vpc_id" --region "$SCAN_REGION" \
      --query 'Vpcs[*].[VpcId, Tags[?Key==`loki:watermark`].Value|[0], Tags[?Key==`loki:deploy-method`].Value|[0], Tags[?Key==`Name`].Value|[0]]' \
      --output text 2>/dev/null) \
      || fail "Could not read the tags of ${vpc_id}, so nothing was removed."
    IFS=$'\t' read -r _ watermark method name <<< "$row"
    VPC_IDS+=("$vpc_id")
    WATERMARKS+=("$(plain_text "${watermark:-unknown}")")
    METHODS+=("$(plain_text "${method:-unknown}")")
    NAMES+=("$(plain_text "${name:-unnamed}")")

    # Fetch TF state tags for terraform deploys
    if [[ "${method:-}" == "terraform" ]]; then
      TF_BUCKETS+=("$(get_tag "$vpc_id" "loki:tf-state-bucket")")
      TF_KEYS+=("$(get_tag "$vpc_id" "loki:tf-state-key")")
    else
      TF_BUCKETS+=(""); TF_KEYS+=("")
    fi
    DEPLOY_COUNT=$((DEPLOY_COUNT + 1))
  done

  print_deployments
}

print_deployments() {
  echo ""
  echo -e "  ${BOLD}Found ${DEPLOY_COUNT} Lowkey deployment(s):${NC}"
  echo ""
  for i in $(seq 0 $((DEPLOY_COUNT - 1))); do
    echo -e "    ${BOLD}$((i+1)))${NC} ${VPC_IDS[$i]}  watermark=${YELLOW}${WATERMARKS[$i]}${NC}  method=${METHODS[$i]}  name=${NAMES[$i]}"

    local count
    count=$(aws ec2 describe-instances \
      --filters "Name=vpc-id,Values=${VPC_IDS[$i]}" "Name=instance-state-name,Values=running,stopped" \
      --region "$SCAN_REGION" --query 'length(Reservations[].Instances[])' --output text 2>/dev/null || echo "0")
    echo -e "       EC2 instances: ${count}"

    if [[ -n "${TF_BUCKETS[$i]}" ]]; then
      echo -e "       TF state: s3://${TF_BUCKETS[$i]}/${TF_KEYS[$i]}"
    fi
  done
  echo ""
}

# ============================================================================
# Phase: Selection
# ============================================================================
select_targets() {
  if [[ "$DEPLOY_COUNT" -eq 1 ]]; then
    echo -e "  Only one deployment found."
    confirm "Remove it?" || { echo "Aborted."; exit 0; }
    TARGETS=(0)
    return
  fi

  echo "  Options:"
  echo "    a) Remove ALL deployments"
  echo "    Or enter numbers separated by spaces (e.g. '1 3')"
  echo ""
  local choice
  prompt "Which to remove" choice "a"

  if [[ "$choice" =~ ^[aA]$ ]]; then
    TARGETS=($(seq 0 $((DEPLOY_COUNT - 1))))
  else
    TARGETS=()
    for num in $choice; do
      local idx=$((num - 1))
      if [[ $idx -ge 0 && $idx -lt $DEPLOY_COUNT ]]; then
        TARGETS+=("$idx")
      else
        warn "Ignoring invalid selection: $num"
      fi
    done
  fi
  [[ ${#TARGETS[@]} -gt 0 ]] || fail "No valid deployments selected"
}

# ============================================================================
# Phase: Confirmation
# ============================================================================
# Resolve the CloudFormation stack that owns a VPC from the resource's
# CloudFormation system tag. Do not enumerate every stack in the account: an
# unrelated stack may be inaccessible even when the selected VPC's stack is
# readable, and that should not block teardown of the selected deployment.
vpc_cloudformation_stack_name() {
  local vpc_id="$1" stack_name
  if stack_name=$(aws ec2 describe-tags \
    --filters "Name=resource-id,Values=${vpc_id}" \
              "Name=key,Values=aws:cloudformation:stack-name" \
    --region "$SCAN_REGION" \
    --query 'Tags[0].Value' --output text 2>/dev/null); then
    [[ -n "$stack_name" && "$stack_name" != "None" ]] || return 1
    printf '%s\n' "$stack_name"
    return 0
  fi
  return 2
}

# Print the lifecycle of the BPA exclusion owned by the stack selected for a VPC.
# The output is one of: owned:<exclusion-id>, retained:<exclusion-id>, or none.
# Reused-VPC exclusions use the retained logical resource and must not trigger a
# warning when their creating stack is removed.
vpc_bpa_lifecycle() {
  local vpc_id="$1"
  local stack_name resources stack_status

  if stack_name=$(vpc_cloudformation_stack_name "$vpc_id"); then
    :
  else
    stack_status=$?
    [[ "$stack_status" -eq 1 ]] && { echo "none"; return 0; }
    return 2
  fi

  if ! resources=$(aws cloudformation describe-stack-resources \
    --stack-name "$stack_name" --region "$SCAN_REGION" \
    --query "StackResources[?ResourceType=='AWS::EC2::VPCBlockPublicAccessExclusion'].[LogicalResourceId,PhysicalResourceId]" \
    --output text 2>/dev/null); then
    return 2
  fi
  while IFS=$'\t' read -r logical_id exclusion_id; do
    case "$logical_id" in
      VpcBpaExclusion)         echo "owned:${exclusion_id:-unknown}"; return 0 ;;
      ExistingVpcBpaExclusion) echo "retained:${exclusion_id:-unknown}"; return 0 ;;
    esac
  done <<< "$resources"
  echo "none"
}

# Return success when a non-selected Lowkey deployment still has a managed EC2
# instance in the target VPC. The selected deployment is identified by the
# instance owned by the CloudFormation stack tagged on this VPC, not by
# LokiWatermark, because independent stacks may use the same watermark.
vpc_stack_instance_ids() {
  local vpc_id="$1"
  local stack_name instances stack_status

  if stack_name=$(vpc_cloudformation_stack_name "$vpc_id"); then
    :
  else
    stack_status=$?
    [[ "$stack_status" -eq 1 ]] && return 1
    return 2
  fi

  if ! instances=$(aws cloudformation describe-stack-resources \
    --stack-name "$stack_name" --region "$SCAN_REGION" \
    --query "StackResources[?ResourceType=='AWS::EC2::Instance'].PhysicalResourceId" \
    --output text 2>/dev/null); then
    return 2
  fi
  printf '%s\n' "$instances"
  return 0
}

vpc_has_other_lowkey_deployment() {
  local vpc_id="$1"
  local selected_instances rows instance_id watermark
  if ! selected_instances=$(vpc_stack_instance_ids "$vpc_id"); then
    return 2
  fi
  if ! rows=$(aws ec2 describe-instances \
    --filters "Name=vpc-id,Values=${vpc_id}" "Name=tag:loki:managed,Values=true" \
    --region "$SCAN_REGION" \
    --query 'Reservations[].Instances[?State.Name!=`terminated`].[InstanceId, Tags[?Key==`loki:watermark`].Value|[0]]' \
    --output text 2>/dev/null); then
    return 2
  fi

  while IFS=$'\t' read -r instance_id watermark; do
    [[ -z "$instance_id" || "$instance_id" == "None" ]] && continue
    if grep -Fxq -- "$instance_id" <<< "$selected_instances"; then
      continue
    fi
    return 0
  done <<< "$rows"
  return 1
}

warn_shared_vpc_bpa() {
  local idx="$1"
  local vpc_id="${VPC_IDS[$idx]}" selected_watermark="${WATERMARKS[$idx]}"
  local lifecycle exclusion_id lifecycle_status shared_status sharing_description

  if lifecycle=$(vpc_bpa_lifecycle "$vpc_id"); then
    :
  else
    lifecycle_status=$?
    if [[ "$lifecycle_status" -eq 2 ]]; then
      echo ""
      warn "Could not verify whether VPC ${vpc_id} has a stack-owned BPA exclusion."
      warn "Treating the VPC as potentially shared; review the deployment before continuing."
    fi
    return 0
  fi
  [[ "$lifecycle" == owned:* ]] || return 0
  if vpc_has_other_lowkey_deployment "$vpc_id"; then
    shared_status=0
  else
    shared_status=$?
  fi
  case "$shared_status" in
    1) return 0 ;;
    2)
      echo ""
      warn "Could not verify whether VPC ${vpc_id} has another Lowkey deployment."
      warn "Treating the VPC as shared; review the deployment before continuing."
      sharing_description="may be shared by multiple"
      ;;
    *)
      sharing_description="is shared by multiple"
      ;;
  esac

  exclusion_id="${lifecycle#owned:}"
  echo ""
  warn "VPC ${vpc_id} ${sharing_description} Lowkey deployments."
  echo "  Removing ${selected_watermark} may delete VPC-wide BPA exclusion ${exclusion_id}."
  echo "  Remaining deployment(s) may lose internet ingress and egress."
  echo "  Recreate an allow-bidirectional exclusion, or redeploy the remaining stack with CreateVpcBpaExclusion=true."
}

confirm_destruction() {
  echo ""
  echo -e "  ${RED}${BOLD}╔══════════════════════════════════════════════════════╗${NC}"
  echo -e "  ${RED}${BOLD}║  ⚠️  DESTRUCTIVE OPERATION — POINT OF NO RETURN     ║${NC}"
  echo -e "  ${RED}${BOLD}╚══════════════════════════════════════════════════════╝${NC}"
  echo ""
  echo -e "  The following will be ${RED}${BOLD}PERMANENTLY DESTROYED${NC}:"
  echo ""

  for i in "${TARGETS[@]}"; do
    echo -e "    ${RED}✗${NC} ${VPC_IDS[$i]}  (${WATERMARKS[$i]}) — VPC, EC2 instance, IAM"
    print_teardown_plan "$i"
    warn_shared_vpc_bpa "$i"
  done

  echo ""
  warn "The EC2 instance and its root volume will be DELETED: data on them is LOST."
  warn "A separate data volume is NOT deleted, if the deployment has one. It stays in EC2 → Volumes, and is billed, until you delete it."
  warn "New installs have none. Installs made before December 2026 have an 80 GB one for every pack."
  warn "Security services (GuardDuty, SecurityHub, the AWS Config recorder, etc.) are NOT disabled. They stay on."
  echo ""

  confirm "Are you SURE you want to destroy these deployments?" || { echo "Aborted."; exit 0; }
  echo ""
  echo -e "  ${RED}Type the word ${BOLD}DESTROY${NC}${RED} to confirm:${NC}"
  local answer
  read -u "$ASK_FD" -rp "  > " answer
  [[ "$answer" == "DESTROY" ]] || { echo "Aborted."; exit 0; }
  echo ""
}

print_teardown_plan() {
  local i="$1" method="${METHODS[$1]}"
  case "$method" in
    terraform)
      resolve_tf_state "$i"
      if tf_state_exists; then
        echo -e "      ${BOLD}Teardown:${NC} terraform destroy (state: s3://${_TF_BUCKET}/${_TF_KEY})"
      else
        echo -e "      ${YELLOW}TF state not found (tried s3://${_TF_BUCKET}/${_TF_KEY})${NC}"
        echo -e "      ${BOLD}Teardown:${NC} manual resource cleanup"
      fi ;;
    cloudformation|sam)
      echo -e "      ${BOLD}Teardown:${NC} CloudFormation stack delete" ;;
    *)
      echo -e "      ${BOLD}Teardown:${NC} manual resource cleanup" ;;
  esac
}

# ============================================================================
# Removal: orchestrator
# ============================================================================
# State buckets whose resources terraform did not remove: they are kept.
TF_NOT_DESTROYED=""
NOT_REMOVED=0     # deployments of which something is left
# The stack that owns the deployment now being removed, and its IAM names, one
# "kind name" per line. Both are empty when no stack owns it.
STACK_NAME=""
STACK_IAM=""

remove_deployment() {
  local idx="$1"
  local vpc_id="${VPC_IDS[$idx]}" watermark="${WATERMARKS[$idx]}" method="${METHODS[$idx]}"
  local cfn_status
  STACK_NAME=""; STACK_IAM=""

  echo ""
  echo -e "${RED}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
  info "Removing deployment: ${watermark} (${vpc_id})"
  echo -e "${RED}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"

  # Strategy 1: CloudFormation stack delete (CFN/SAM deploys)
  if [[ "$method" != "terraform" ]]; then
    if try_delete_cfn_stack "$vpc_id"; then
      finish_removal "$idx" stack " via CloudFormation"; return
    else
      cfn_status=$?
      if [[ "$cfn_status" -eq 2 ]]; then
        warn "CloudFormation inspection failed; refusing manual cleanup for ${vpc_id}."
        return 1
      fi
    fi
  fi

  # Strategy 2: terraform destroy (Terraform deploys with state)
  if [[ "$method" == "terraform" ]] && try_terraform_destroy "$idx"; then
    finish_removal "$idx" terraform " via terraform destroy"; return
  fi
  if [[ "$method" == "terraform" ]]; then
    resolve_tf_state "$idx"; TF_NOT_DESTROYED+=" ${_TF_BUCKET} "
  fi

  # Strategy 3: manual resource-by-resource cleanup
  # It deletes everything in the VPC, so not when another deployment lives there.
  if vpc_is_only_ours "$vpc_id" "${NAMES[$idx]}"; then
    info "Falling back to manual resource cleanup..."
    manual_vpc_cleanup "$vpc_id"
    cleanup_iam_resources "$watermark" "${NAMES[$idx]}"
  else
    warn "VPC ${vpc_id} has instances of another Lowkey deployment, or it is not certain whose they are. No manual cleanup. Remove the other deployment first, then run this again. One that uses the VPC of another is not in the list here: delete its stack in the CloudFormation console, or run terraform destroy for it."
  fi
  finish_removal "$idx" manual ""
}

# True when every Lowkey instance in VPC $1 is of the deployment being removed:
# of its stack. Without a stack: the VPC is named <name>-vpc ($2), and the machine
# runs with <name>-profile. The watermark does not tell: two deployments can have
# the same. An account has each profile name only once. A machine that a stack
# made is never ours here: it is of a later deployment with the same name.
vpc_is_only_ours() {
  local rows instance_id profile method stack
  if [[ -n "$STACK_NAME" ]]; then
    local rc=0
    vpc_has_other_lowkey_deployment "$1" || rc=$?
    [[ "$rc" -eq 1 ]]; return
  fi
  rows=$(aws ec2 describe-instances \
    --filters "Name=vpc-id,Values=$1" "Name=tag:loki:managed,Values=true" \
    --region "$SCAN_REGION" \
    --query 'Reservations[].Instances[?State.Name!=`terminated`].[InstanceId, IamInstanceProfile.Arn, Tags[?Key==`loki:deploy-method`].Value|[0], Tags[?Key==`aws:cloudformation:stack-name`].Value|[0]]' \
    --output text 2>/dev/null) || return 1
  while IFS=$'\t' read -r instance_id profile method stack; do
    [[ -n "$instance_id" ]] || continue
    [[ "$method" != cloudformation && "$method" != sam && "$stack" == None ]] || return 1
    [[ "$2" == *-vpc && "${profile##*/}" == "${2%-vpc}-profile" ]] || return 1
  done <<< "$rows"
}

# Names what is left of deployment $1, and says "removed" only when nothing is.
# $2 = how it was removed: stack, terraform or manual. $3 = the same in words.
finish_removal() {
  local watermark="${WATERMARKS[$1]}"
  if name_leftovers "$1" "$2"; then
    ok "Deployment ${watermark} removed$3"
  else
    NOT_REMOVED=$((NOT_REMOVED + 1))
    warn "Deployment ${watermark} is NOT completely removed. The lines above name what is left."
  fi
}

# Prints each IAM role, user and instance profile of deployment $1 that is still
# there, and the VPC and the stack too. Returns 1 when one is, or when that could
# not be checked. Two kinds are printed but do not count: the edge role, whose
# stack stays on purpose (see show_done), and a name that is another deployment's.
name_leftovers() {
  local idx="$1" how="$2" prefixes="" names="" edges="" p kind name maybe state left=0 err
  if [[ -n "$STACK_NAME" ]]; then
    # The stack's own names. Its environment name is in the name of its profile.
    names="$STACK_IAM"
    prefixes=$(sed -n 's/^instance-profile \(.*\)-profile$/\1/p' <<< "$STACK_IAM")
    if [[ "$STACK_IAM" == unreadable ]]; then
      warn "Could not read which IAM roles stack ${STACK_NAME} had. Look for them in the IAM console."; left=1
    fi
    # The stack deleted these a moment ago: iam_state asks again.
    if [[ "$how" == stack ]]; then IAM_DELETED+="$(tr ' \n' ': ' <<< "$STACK_IAM") "; fi
  else
    prefixes="${WATERMARKS[$idx]}"
  fi
  # The watermark can differ from the name in front of the IAM names. The VPC is
  # called <name>-vpc.
  [[ "${NAMES[$idx]}" != *-vpc ]] || prefixes+=$'\n'"${NAMES[$idx]%-vpc}"
  prefixes=$(grep -xE '[A-Za-z0-9-]+' <<< "$prefixes" | grep -vxE 'unknown|None' | sort -u || true)
  if [[ -z "$STACK_NAME" ]]; then
    if [[ -z "$prefixes" ]]; then
      warn "The tags of ${VPC_IDS[$idx]} do not tell the deployment's name. Look for its roles in the IAM console."; left=1
    fi
    for p in $prefixes; do names+=$(iam_names "$p")$'\n'; done
  fi
  for p in $prefixes; do edges+="role ${p}-webui-edge-role"$'\n'; done

  while read -r kind name maybe; do
    [[ -n "$name" ]] || continue
    state=$(iam_state "$kind" "$name")
    case "$state" in
      there)
        if [[ -n "$maybe" ]]; then
          info "Could not tell whose: IAM ${kind} ${name}. The stack failed to make it, so it can be of another deployment."; continue
        fi
        # When a stack made this one too, such tags do not tell the two apart.
        if [[ -z "$STACK_NAME" && "${METHODS[$idx]}" != cloudformation && "${METHODS[$idx]}" != sam ]] \
          && iam_is_anothers "$kind" "$name" "${WATERMARKS[$idx]}"; then
          info "Not touched: IAM ${kind} ${name}. Its tags say that it is of another deployment."; continue
        fi
        left=1
        if [[ -n "$STACK_NAME" ]]; then warn "Left: IAM ${kind} ${name}"
        else warn "Left: IAM ${kind} ${name} (make sure that no other deployment uses it before you delete it)"; fi ;;
      unknown) left=1; warn "Could not check: IAM ${kind} ${name}" ;;
    esac
  done <<< "$names"
  while read -r kind name; do
    [[ -n "$name" ]] || continue
    state=$(iam_state "$kind" "$name")
    case "$state" in
      there)   info "Left: IAM ${kind} ${name}. It belongs to the edge stack in us-east-1, which stays." ;;
      unknown) info "Could not check: IAM ${kind} ${name}, of the edge stack in us-east-1, which stays." ;;
    esac
  done <<< "$edges"

  if [[ "$how" != stack ]]; then
    if err=$(aws ec2 describe-vpcs --vpc-ids "${VPC_IDS[$idx]}" --region "$SCAN_REGION" --query 'Vpcs[].VpcId' --output text 2>&1); then
      left=1; warn "Left: VPC ${VPC_IDS[$idx]}"
    elif [[ "$err" != *InvalidVpcID.NotFound* ]]; then
      left=1; warn "Could not check: VPC ${VPC_IDS[$idx]}"
    fi
    if [[ -n "$STACK_NAME" ]]; then
      left=1; warn "Left: CloudFormation stack ${STACK_NAME}. Delete it again in the console: it still lists what it could not delete."
      name_costly_leftovers
    fi
  fi
  return "$left"
}

# Prints the load balancer and the CloudFront site that stack STACK_NAME still
# has: the manual cleanup does not delete them, and they cost money.
name_costly_leftovers() {
  local rows type id
  if ! rows=$(aws cloudformation describe-stack-resources \
    --stack-name "$STACK_NAME" --region "$SCAN_REGION" \
    --query "StackResources[?ResourceStatus!='DELETE_COMPLETE' && (ResourceType=='AWS::ElasticLoadBalancingV2::LoadBalancer' || ResourceType=='AWS::CloudFront::Distribution')].[ResourceType,PhysicalResourceId]" \
    --output text 2>/dev/null); then
    warn "Could not check: the load balancer and the CloudFront site of stack ${STACK_NAME}. They cost money while they are there."; return 0
  fi
  while IFS=$'\t' read -r type id; do
    [[ -n "$id" && "$id" != None ]] || continue
    case "$type" in
      *::LoadBalancer) warn "Left: load balancer ${id}. It costs money until the stack is deleted." ;;
      *::Distribution) warn "Left: CloudFront site ${id}. It can cost money until the stack is deleted." ;;
    esac
  done <<< "$rows"
}

# ============================================================================
# Strategy 1: CloudFormation stack delete
# ============================================================================
try_delete_cfn_stack() {
  local vpc_id="$1"
  local stack_name stack_status stack_vpc

  if stack_name=$(vpc_cloudformation_stack_name "$vpc_id"); then
    :
  else
    stack_status=$?
    if [[ "$stack_status" -eq 2 ]]; then
      warn "Could not inspect CloudFormation ownership for VPC ${vpc_id}; refusing to remove it."
      return 2
    fi
    return 1
  fi

  if ! stack_vpc=$(aws cloudformation describe-stack-resources \
    --stack-name "$stack_name" --region "$SCAN_REGION" \
    --query "StackResources[?ResourceType=='AWS::EC2::VPC'].PhysicalResourceId" \
    --output text 2>/dev/null); then
    warn "Could not inspect CloudFormation stack ${stack_name} for VPC ${vpc_id}; refusing to remove it."
    return 2
  fi
  [[ "$stack_vpc" == *"$vpc_id"* ]] || return 1

  # Read now: a deleted stack no longer tells them. What an earlier try deleted
  # is not in the list: that name can be another deployment's by now. So can one
  # that the stack failed to make: it gets the word "maybe", and is only named.
  STACK_NAME="$stack_name"
  STACK_IAM=$(aws cloudformation describe-stack-resources \
    --stack-name "$stack_name" --region "$SCAN_REGION" \
    --query "StackResources[?ResourceStatus!='DELETE_COMPLETE' && (ResourceType=='AWS::IAM::Role' || ResourceType=='AWS::IAM::User' || ResourceType=='AWS::IAM::InstanceProfile')].[ResourceType,PhysicalResourceId,ResourceStatus]" \
    --output text 2>/dev/null \
    | awk -F'\t' 'BEGIN { k["AWS::IAM::Role"] = "role"; k["AWS::IAM::User"] = "user"; k["AWS::IAM::InstanceProfile"] = "instance-profile" }
        ($1 in k) && $2 != "" && $2 != "None" { print k[$1] " " $2 ($3 == "CREATE_FAILED" ? " maybe" : "") }') || STACK_IAM="unreadable"

  info "Found CloudFormation stack: ${stack_name}"
  info "Deleting stack (this takes 5-10 minutes)..."
  aws cloudformation delete-stack --stack-name "$stack_name" --region "$SCAN_REGION"

  while true; do
    local status
    if ! status=$(aws cloudformation describe-stacks --stack-name "$stack_name" --region "$SCAN_REGION" \
      --query 'Stacks[0].StackStatus' --output text 2>&1); then
      # A deleted stack answers "does not exist". Any other error: ask again.
      if [[ "$status" == *"does not exist"* ]]; then status="DELETE_COMPLETE"
      else status="could not read the stack status, trying again"; fi
    fi
    echo -ne "\r  Status: ${status}              "
    case "$status" in
      DELETE_COMPLETE)     echo ""; return 0 ;;
      *DELETE_FAILED*)     echo ""; warn "Stack delete failed — will try manual cleanup"; return 1 ;;
      *)                   sleep 15 ;;
    esac
  done
}

# ============================================================================
# Strategy 2: Terraform destroy
# ============================================================================
try_terraform_destroy() {
  local idx="$1"
  command -v terraform &>/dev/null || { warn "Terraform CLI not found"; return 1; }

  resolve_tf_state "$idx"
  tf_state_exists || { warn "TF state not found at s3://${_TF_BUCKET}/${_TF_KEY}"; return 1; }

  # In a private folder, and removed however the script ends: a state can hold
  # secrets.
  _TF_WORK="$(mktemp -d)" || return 1
  trap 'rm -rf "$_TF_WORK"' EXIT
  local state="$_TF_WORK/checked.tfstate"
  if ! fetch_tf_state "$state" || ! tf_state_providers_ok "$state"; then
    warn "TF state cannot be read (needs jq), or names a provider that lowkey does not use. Not running terraform on it."
    rm -rf "$_TF_WORK"; return 1
  fi
  if ! tf_state_is_of_vpc "$state" "${VPC_IDS[$idx]}"; then
    warn "The TF state at s3://${_TF_BUCKET}/${_TF_KEY} is not the state of ${VPC_IDS[$idx]}. Not running terraform on it."
    rm -rf "$_TF_WORK"; return 1
  fi
  if ! tf_state_types_ok "$state"; then
    warn "The TF state at s3://${_TF_BUCKET}/${_TF_KEY} lists resources that lowkey never made. Not running terraform on it."
    rm -rf "$_TF_WORK"; return 1
  fi

  info "Using terraform destroy (state: s3://${_TF_BUCKET}/${_TF_KEY})"

  local tf_dir="$_TF_WORK/lowkey"
  # deploy/terraform/ was removed from main (CloudFormation is the only deploy
  # method now). Clone the pinned legacy tag that still contains the Terraform
  # config so teardown of old Terraform-based deployments keeps working.
  local tf_ref="legacy-terraform"
  info "Cloning lowkey (ref: ${tf_ref}) for Terraform config..."
  if ! git clone --depth 1 --branch "$tf_ref" "$REPO_URL" "$tf_dir" 2>&1 | tail -1; then
    warn "Could not clone legacy Terraform ref '${tf_ref}'"
    rm -rf "$_TF_WORK"; return 1
  fi
  if ! cd "$tf_dir/deploy/terraform" 2>/dev/null; then
    warn "Legacy ref '${tf_ref}' has no deploy/terraform directory"
    rm -rf "$_TF_WORK"; return 1
  fi

  # The config has no backend block, so terraform reads terraform.tfstate here.
  # The state in the bucket is left as it was. These variables would make
  # terraform look for the state in another place and destroy nothing.
  unset TF_WORKSPACE TF_DATA_DIR
  if ! mv "$state" terraform.tfstate; then
    warn "Could not hand the TF state to terraform"; cd /; rm -rf "$_TF_WORK"; return 1
  fi

  info "Initializing Terraform..."
  if ! terraform init -input=false -reconfigure >/dev/null 2>&1; then
    warn "Terraform init failed"; cd /; rm -rf "$_TF_WORK"; return 1
  fi

  info "Running terraform destroy (this may take several minutes)..."
  local log="$_TF_WORK/destroy.log"
  # profile_name has no default. Any valid value does: destroy follows the state.
  set +e
  terraform destroy -input=false -auto-approve -var "aws_region=${SCAN_REGION}" \
    -var profile_name=personal_assistant > "$log" 2>&1
  local rc=$?
  set -e

  grep -E 'Destroying\.\.\.|Destruction complete|Destroy complete' "$log" | while IFS= read -r line; do
    if   [[ "$line" == *"Destroying..."* ]];        then echo -e "  ${RED}-${NC} ${line##*] }"
    elif [[ "$line" == *"Destruction complete"* ]];  then echo -e "  ${GREEN}✓${NC} ${line##*] }"
    elif [[ "$line" == *"Destroy complete"* ]];      then echo -e "\n  ${GREEN}${line}${NC}"
    fi
  done

  if [[ $rc -ne 0 ]]; then
    warn "Terraform destroy failed:"; cat "$log"
  fi
  cd /; rm -rf "$_TF_WORK"
  [[ $rc -eq 0 ]]
}

# ============================================================================
# Strategy 3: Manual VPC cleanup
# ============================================================================
manual_vpc_cleanup() {
  local vpc_id="$1"

  # 1. Terminate EC2 instances
  local instances
  instances=$(list_vpc_resources "$vpc_id" describe-instances \
    'Reservations[].Instances[?State.Name!=`terminated`].InstanceId[]')
  for iid in $instances; do
    info "Terminating instance: ${iid}"
    aws ec2 modify-instance-attribute --instance-id "$iid" --no-disable-api-termination --region "$SCAN_REGION" >/dev/null 2>&1 || true
    aws ec2 terminate-instances --instance-ids "$iid" --region "$SCAN_REGION" >/dev/null 2>&1 || true
  done
  if [[ -n "$instances" ]]; then
    info "Waiting for instances to terminate..."
    for iid in $instances; do
      if aws ec2 wait instance-terminated --instance-ids "$iid" --region "$SCAN_REGION" 2>/dev/null; then
        ok "Instance terminated: ${iid}"
      else
        warn "Left: instance ${iid} is not terminated"
      fi
    done
  fi

  # 2. Delete ENIs (must happen before SGs)
  local enis
  enis=$(list_vpc_resources "$vpc_id" describe-network-interfaces 'NetworkInterfaces[].NetworkInterfaceId')
  for eni in $enis; do
    local attach
    attach=$(aws ec2 describe-network-interfaces --network-interface-ids "$eni" --region "$SCAN_REGION" \
      --query 'NetworkInterfaces[0].Attachment.AttachmentId' --output text 2>/dev/null || echo "None")
    if [[ "$attach" != "None" && -n "$attach" ]]; then
      aws ec2 detach-network-interface --attachment-id "$attach" --force --region "$SCAN_REGION" >/dev/null 2>&1 || true
      sleep 2
    fi
    info "Deleting ENI: ${eni}"
    aws ec2 delete-network-interface --network-interface-id "$eni" --region "$SCAN_REGION" >/dev/null 2>&1 || true
  done

  # 3. Delete security groups (skip default)
  local sgs
  sgs=$(aws ec2 describe-security-groups --filters "Name=vpc-id,Values=${vpc_id}" \
    --region "$SCAN_REGION" --query 'SecurityGroups[?GroupName!=`default`].GroupId' --output text 2>/dev/null || echo "")
  for sg in $sgs; do
    # Revoke all rules to break circular dependencies
    local ingress_rules egress_rules
    ingress_rules=$(aws ec2 describe-security-group-rules --filters "Name=group-id,Values=$sg" --region "$SCAN_REGION" \
      --query 'SecurityGroupRules[?!IsEgress].SecurityGroupRuleId' --output text 2>/dev/null || echo "")
    [[ -n "$ingress_rules" ]] && aws ec2 revoke-security-group-ingress --group-id "$sg" --region "$SCAN_REGION" \
      --security-group-rule-ids $ingress_rules >/dev/null 2>&1 || true
    egress_rules=$(aws ec2 describe-security-group-rules --filters "Name=group-id,Values=$sg" --region "$SCAN_REGION" \
      --query 'SecurityGroupRules[?IsEgress].SecurityGroupRuleId' --output text 2>/dev/null || echo "")
    [[ -n "$egress_rules" ]] && aws ec2 revoke-security-group-egress --group-id "$sg" --region "$SCAN_REGION" \
      --security-group-rule-ids $egress_rules >/dev/null 2>&1 || true
    info "Deleting SG: ${sg}"
    aws ec2 delete-security-group --group-id "$sg" --region "$SCAN_REGION" >/dev/null 2>&1 || warn "Could not delete SG ${sg}"
  done

  # 4. Delete subnets
  local subnets
  subnets=$(list_vpc_resources "$vpc_id" describe-subnets 'Subnets[].SubnetId')
  for s in $subnets; do
    info "Deleting subnet: ${s}"
    aws ec2 delete-subnet --subnet-id "$s" --region "$SCAN_REGION" >/dev/null 2>&1 || warn "Could not delete subnet ${s}"
  done

  # 5. Delete non-main route tables
  local rts
  rts=$(aws ec2 describe-route-tables --filters "Name=vpc-id,Values=${vpc_id}" --region "$SCAN_REGION" \
    --query 'RouteTables[?length(Associations[?Main==`true`])==`0`].RouteTableId' --output text 2>/dev/null || echo "")
  for rt in $rts; do
    local assocs
    assocs=$(aws ec2 describe-route-tables --route-table-ids "$rt" --region "$SCAN_REGION" \
      --query 'RouteTables[0].Associations[].RouteTableAssociationId' --output text 2>/dev/null || echo "")
    for a in $assocs; do
      aws ec2 disassociate-route-table --association-id "$a" --region "$SCAN_REGION" >/dev/null 2>&1 || true
    done
    info "Deleting route table: ${rt}"
    aws ec2 delete-route-table --route-table-id "$rt" --region "$SCAN_REGION" >/dev/null 2>&1 || true
  done

  # 6. Detach + delete internet gateways
  local igws
  igws=$(aws ec2 describe-internet-gateways --filters "Name=attachment.vpc-id,Values=${vpc_id}" \
    --region "$SCAN_REGION" --query 'InternetGateways[].InternetGatewayId' --output text 2>/dev/null || echo "")
  for igw in $igws; do
    info "Detaching + deleting IGW: ${igw}"
    aws ec2 detach-internet-gateway --internet-gateway-id "$igw" --vpc-id "$vpc_id" --region "$SCAN_REGION" >/dev/null 2>&1 || true
    aws ec2 delete-internet-gateway --internet-gateway-id "$igw" --region "$SCAN_REGION" >/dev/null 2>&1 || true
  done

  # 7. Delete VPC
  info "Deleting VPC: ${vpc_id}"
  aws ec2 delete-vpc --vpc-id "$vpc_id" --region "$SCAN_REGION" >/dev/null 2>&1 \
    || warn "Could not delete VPC ${vpc_id} — some resources may still depend on it"
}

# ============================================================================
# IAM cleanup (the roles, user and instance profile of one deployment)
# ============================================================================
# The IAM names that lowkey gives after the name $1, of old versions too, one
# "kind name" per line. Full names: a part of a name can be another deployment's.
iam_names() {
  local role
  for role in -role -admin-pw-role -bedrock-form-role -security-enable-role \
    -kirocrew-dashcfg-role -webui-user-creation-role; do
    echo "role $1${role}"
  done
  echo "user $1-admin"
  echo "instance-profile $1-profile"
}

# Print "there", "gone" or "unknown". IAM can show a name for some seconds after
# it was deleted, so a name that this script deleted is asked for again.
IAM_DELETED=" "
iam_state() {
  local try err
  for try in 1 2 3; do
    if ! err=$(aws iam "get-$1" "--$1-name" "$2" 2>&1 >/dev/null); then
      # ValidationError: the name is too long, so nothing can have it.
      if [[ "$err" == *NoSuchEntity* || "$err" == *ValidationError* ]]; then echo gone; else echo unknown; fi
      return
    fi
    [[ "$IAM_DELETED" == *" $1:$2 "* && "$try" -lt 3 ]] || break
    sleep 5
  done
  echo there
}

# Delete the roles and users of the deployment being removed: of the names in
# its stack, or, without a stack, of the names that lowkey gives after the
# watermark $1, those that have lowkey's tag. IAM names are the same in every
# region, and a watermark can be used twice: so without a stack only when the
# VPC's name $2 has the watermark in it too.
cleanup_iam_resources() {
  local watermark="$1" names kind name maybe
  if [[ -n "$STACK_NAME" ]]; then
    names="$STACK_IAM"
  # The watermark is a VPC tag, which others in the account can set.
  elif [[ ! "$watermark" =~ ^[A-Za-z0-9-]+$ ]]; then
    warn "The deployment's watermark is not a lowkey name. IAM roles and users were not deleted."; return 0
  elif watermark_stays "$watermark"; then
    warn "Another deployment has the watermark ${watermark}. IAM roles and users were not deleted."; return 0
  elif [[ "$2" != "${watermark}-vpc" ]]; then
    warn "The VPC is not named ${watermark}-vpc, so the IAM names of this deployment are not certain. IAM roles and users were not deleted."; return 0
  else
    names=$(iam_names "$watermark")
  fi
  while read -r kind name maybe; do
    [[ -z "$maybe" ]] || continue
    case "$kind" in
      role) cleanup_iam_role "$name" "$watermark" "$names" ;;
      user) cleanup_iam_user "$name" "$watermark" ;;
    esac
  done <<< "$names"
}

# True when IAM $1 (role or user) $2 has lowkey's tag. Without a stack to tell
# whose it is, it must also not be another deployment's than that with watermark $3.
is_loki_managed() {
  local tags rc=0
  tags=$(iam_tags "$1" "$2") || return 1
  grep -qx 'loki:managed true' <<< "$tags" || return 1
  [[ -z "$STACK_NAME" ]] || return 0
  iam_is_anothers "$1" "$2" "$3" || rc=$?
  [[ "$rc" -eq 1 ]]
}

# Print the tags of IAM $1 (role or user) $2, one "key value" per line.
iam_tags() {
  aws iam "list-$1-tags" "--$1-name" "$2" --query 'Tags[].[Key,Value]' --output text 2>/dev/null | tr '\t' ' '
}

# For a deployment without a stack: true when the tags of IAM $1 $2 say that a
# stack made it, or name another watermark than $3. An instance profile has no
# tags: those of the role with the same name count. 1 = no, 2 = cannot be read.
iam_is_anothers() {
  local tags
  if [[ "$1" == instance-profile ]]; then tags=$(iam_tags role "${2%-profile}-role") || return 2
  else tags=$(iam_tags "$1" "$2") || return 2; fi
  if grep -qxE 'loki:deploy-method (cloudformation|sam)' <<< "$tags"; then return 0; fi
  tags=$(grep '^loki:watermark ' <<< "$tags") || return 1
  [[ "$tags" != "loki:watermark $3" ]]
}

# Strip all attachments from IAM role $1 and delete it, and its instance profile.
# $2 = the watermark, $3 = the names of this deployment.
cleanup_iam_role() {
  local role="$1" profiles profile
  is_loki_managed role "$role" "$2" || return 0
  # Before anything changes: another machine can run with this role.
  profiles=$(aws iam list-instance-profiles-for-role --role-name "$role" --query 'InstanceProfiles[].InstanceProfileName' --output text 2>/dev/null) \
    || { warn "Could not list the instance profiles of role ${role}, so it was not deleted."; return 0; }
  for profile in $profiles; do
    [[ "$profile" != None ]] || continue
    if ! grep -qxF "instance-profile ${profile}" <<< "$3"; then
      warn "Role ${role} is also in the instance profile ${profile}, which is not of this deployment. Neither was changed."; return 0
    fi
  done
  info "Cleaning up IAM role: ${role}"
  detach_all_role_policies "$role"
  for profile in $profiles; do
    [[ "$profile" != None ]] || continue
    aws iam remove-role-from-instance-profile --role-name "$role" --instance-profile-name "$profile" 2>/dev/null || true
    if aws iam delete-instance-profile --instance-profile-name "$profile" 2>/dev/null; then IAM_DELETED+="instance-profile:${profile} "; fi
  done
  if aws iam delete-role --role-name "$role" 2>/dev/null; then IAM_DELETED+="role:${role} "
  else warn "Could not delete role ${role}"; fi
}

detach_all_role_policies() {
  local role="$1"
  # Managed policies
  local policies
  policies=$(aws iam list-attached-role-policies --role-name "$role" --query 'AttachedPolicies[].PolicyArn' --output text 2>/dev/null || echo "")
  for p in $policies; do aws iam detach-role-policy --role-name "$role" --policy-arn "$p" 2>/dev/null || true; done
  # Inline policies
  local inline
  inline=$(aws iam list-role-policies --role-name "$role" --query 'PolicyNames[]' --output text 2>/dev/null || echo "")
  for p in $inline; do aws iam delete-role-policy --role-name "$role" --policy-name "$p" 2>/dev/null || true; done
}

# Strip all attachments from IAM user $1 and delete it. $2 = the watermark.
cleanup_iam_user() {
  local user="$1"
  is_loki_managed user "$user" "$2" || return 0
  info "Cleaning up IAM user: ${user}"
  # A user with a console password cannot be deleted. Many have none: no message.
  aws iam delete-login-profile --user-name "$user" 2>/dev/null || true
  detach_all_user_policies "$user"
  delete_user_access_keys "$user"
  if aws iam delete-user --user-name "$user" 2>/dev/null; then IAM_DELETED+="user:${user} "
  else warn "Could not delete user ${user}"; fi
}

detach_all_user_policies() {
  local user="$1"
  local policies
  policies=$(aws iam list-attached-user-policies --user-name "$user" --query 'AttachedPolicies[].PolicyArn' --output text 2>/dev/null || echo "")
  for p in $policies; do aws iam detach-user-policy --user-name "$user" --policy-arn "$p" 2>/dev/null || true; done
  local inline
  inline=$(aws iam list-user-policies --user-name "$user" --query 'PolicyNames[]' --output text 2>/dev/null || echo "")
  for p in $inline; do aws iam delete-user-policy --user-name "$user" --policy-name "$p" 2>/dev/null || true; done
}

delete_user_access_keys() {
  local user="$1"
  local keys
  keys=$(aws iam list-access-keys --user-name "$user" --query 'AccessKeyMetadata[].AccessKeyId' --output text 2>/dev/null || echo "")
  for k in $keys; do aws iam delete-access-key --user-name "$user" --access-key-id "$k" 2>/dev/null || true; done
}

# ============================================================================
# Post-removal: optional state resource cleanup
# ============================================================================
# True when a deployment that stays has the watermark $1, so it uses the same
# buckets.
watermark_stays() {
  local j
  for ((j = 0; j < DEPLOY_COUNT; j++)); do
    [[ "${WATERMARKS[$j]}" == "$1" && " ${TARGETS[*]} " != *" $j "* ]] && return 0
  done
  return 1
}

# Print why a bucket must stay, or nothing when it can be offered for deletion.
# $1 = bucket, $2 = the name the installer gives, $3 = watermark.
why_keep_bucket() {
  if [[ "$1" != "$2" ]]; then echo "it does not have lowkey's usual name"
  elif watermark_stays "$3"; then echo "another deployment uses it"
  elif [[ "$TF_NOT_DESTROYED" == *" $1 "* ]]; then echo "terraform destroy did not complete; look at the bucket before you delete it yourself"
  elif ! bucket_is_only_lowkeys "$1"; then echo "it holds other files, or its files cannot be listed"
  fi
}

offer_state_cleanup() {
  echo ""
  info "Checking for leftover state resources..."

  local -a buckets=()
  local found=false i wm b label why seen=" "

  for i in "${TARGETS[@]}"; do
    wm="${WATERMARKS[$i]}"
    resolve_tf_state "$i"
    for label in "Terraform state bucket:" "CFN template bucket:   "; do
      if [[ "$label" == Terraform* ]]; then
        b="$_TF_BUCKET"; why=$(why_keep_bucket "$b" "${wm}-tfstate-${ACCOUNT_ID}" "$wm")
      else
        b="${wm}-cfn-templates-${ACCOUNT_ID}"; why=$(why_keep_bucket "$b" "$b" "$wm")
      fi
      [[ "$seen" != *" $b "* ]] && own_bucket_exists "$b" || continue
      seen+="$b "
      if [[ -n "$why" ]]; then
        info "Not offered for deletion: ${b} (${why})"
      else
        found=true; buckets+=("$b")
        echo -e "    ${label} ${YELLOW}${b}${NC}"
      fi
    done
  done

  $found || { ok "No leftover state resources found"; return; }

  echo ""
  # "return 0": a plain return would pass on the "no" and end the run with exit 1.
  confirm "Delete these state/template resources too?" || return 0

  for b in "${buckets[@]}"; do
    # "Deleted" is printed only after a check that the bucket is gone.
    if empty_bucket_versions "$b" \
      && aws s3 rb "s3://${b}" --force --region "$SCAN_REGION" &>/dev/null \
      && ! aws s3api head-bucket --bucket "$b" --region "$SCAN_REGION" &>/dev/null; then
      ok "Deleted bucket: ${b}"
    else
      warn "Could not delete ${b}: it is still there"
    fi
  done
}

# Remove every object version and delete marker from a bucket. The template
# bucket is versioned, and `aws s3 rb --force` cannot empty a versioned bucket.
empty_bucket_versions() {
  local b="$1" kind batch out
  for kind in Versions DeleteMarkers; do
    while true; do
      # shortcut: 100 per call keeps the request inside one command-line
      # argument; move to a file:// payload if keys get very long.
      batch=$(aws s3api list-object-versions --bucket "$b" --region "$SCAN_REGION" --max-items 100 \
        --query "{Objects: ${kind}[].{Key: Key, VersionId: VersionId}, Quiet: \`true\`}" \
        --output json 2>/dev/null) || return 1
      [[ "$batch" == *'"Key"'* ]] || break
      # delete-objects exits 0 even when some keys are refused; it lists them.
      out=$(aws s3api delete-objects --bucket "$b" --region "$SCAN_REGION" --delete "$batch" 2>/dev/null) || return 1
      [[ "$out" != *'"Errors"'* ]] || return 1
    done
  done
}

# ============================================================================
# Done
# ============================================================================
show_done() {
  echo ""
  if [[ "$NOT_REMOVED" -eq 0 ]]; then
    echo -e "${GREEN}╔══════════════════════════════════════════════╗${NC}"
    echo -e "${GREEN}║     ✅ Lowkey deployment(s) removed            ║${NC}"
    echo -e "${GREEN}╚══════════════════════════════════════════════╝${NC}"
    echo ""
  fi
  echo -e "  Removed $((${#TARGETS[@]} - NOT_REMOVED)) deployment(s) from account ${ACCOUNT_ID} in ${SCAN_REGION}"
  if [[ "$NOT_REMOVED" -gt 0 ]]; then
    warn "${NOT_REMOVED} deployment(s) not completely removed. The lines with \"Left:\" and \"Could not check:\" above name what to look at."
  fi
  echo ""
  echo -e "  ${BOLD}Note:${NC} Security services (GuardDuty, SecurityHub, Inspector, etc.)"
  echo "  were NOT disabled. Disable them manually if no longer needed:"
  echo "    AWS Console → each service → Settings → Disable"
  echo ""
  echo -e "  ${BOLD}Left in place${NC} (this script does not remove them):"
  echo "    - the data volume, if the deployment had one (EC2 → Volumes): any install"
  echo "      made before December 2026"
  echo "    - with WebUI sign-in: the <name>-edge-stack stack in us-east-1, its"
  echo "      <name>-edge-<account> bucket and the /lowkey/<name>/ secrets"
  echo "    - Lambda log groups in CloudWatch Logs"
  echo "    - the AWS Config recorder, its delivery channel and the bucket"
  echo "      config-bucket-<account>-us-east-1, if the install turned Config on."
  echo "      To stop paying for Config: aws configservice stop-configuration-recorder"
  echo "      --configuration-recorder-name default --region us-east-1"
  echo ""
}

# ============================================================================
# Main
# ============================================================================
main() {
  use_terminal_when_piped
  show_banner
  preflight
  discover_deployments
  select_targets
  confirm_destruction

  for i in "${TARGETS[@]}"; do
    remove_deployment "$i"
  done

  offer_state_cleanup
  show_done
  # A script that calls this one must see that something is left.
  [[ "$NOT_REMOVED" -eq 0 ]] || exit 1
}

main "$@"
