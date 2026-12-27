#!/usr/bin/env bash
# packs/codex-cli/resources/codex-region.sh — which AWS region Codex on Bedrock
# calls. Source this file after ../../common.sh. Shared by the packs that run
# Codex on Bedrock (troika, kirocrew).
#
# Bedrock lists the GPT models in many regions, but its endpoint for Codex
# (bedrock-mantle) answers "404 The model does not exist" in most of them. So
# the model's region is chosen apart from the machine's region.

# install.sh in the repo root holds the same block (it runs as one file).
# packs/codex-cli/test.sh checks that the two are equal.
# >>> codex-model-regions >>>
# codex_model_regions MODEL — the regions whose Bedrock endpoint for Codex
# answers for MODEL. Measured 2026-12-27 with one real `codex exec` per model in
# each of the 17 regions that are on by default. Measure again when a model is
# added: `aws bedrock list-foundation-models` also names models that answer 404.
# A model that is not listed here gets us-east-1, which serves the most.
codex_model_regions() {
  case "$1" in
    openai.gpt-5.5) echo "us-east-1 us-east-2" ;;
    *)              echo "us-east-1" ;;
  esac
}
codex_region_serves() { [[ " $(codex_model_regions "$1") " == *" $2 "* ]]; }
# codex_region_pick MODEL MACHINE_REGION — the machine's own region when it
# serves MODEL, else the nearest region that does.
codex_region_pick() {
  local regions; regions="$(codex_model_regions "$1")"
  if codex_region_serves "$1" "$2"; then echo "$2"; return 0; fi
  case "$2" in
    us-west-*) if codex_region_serves "$1" us-east-2; then echo us-east-2; return 0; fi ;;
  esac
  echo "${regions%% *}"
}
# codex_region_crosses FROM TO — true when TO is in another country or area
# (us, eu, ca, ap, ...; us-gov is its own).
codex_region_crosses() {
  local from="${1%%-*}" to="${2%%-*}"
  [[ "$1" != us-gov-* ]] || from="us-gov"
  [[ "$2" != us-gov-* ]] || to="us-gov"
  [[ "${from}" != "${to}" ]]
}
codex_region_valid() { [[ "$1" =~ ^[a-z]{2}(-[a-z]+)+-[0-9]+$ ]]; }
# <<< codex-model-regions <<<

CODEX_BEDROCK_CONFIG_PY="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/bedrock-config.py"

# codex_machine_region — the region this machine runs in, or nothing. The packs'
# own region option is the Bedrock region, which can be in another area.
codex_machine_region() {
  local token region="" get=(curl -sf --connect-timeout 2 --max-time 5 --retry 3 --retry-connrefused)
  token="$("${get[@]}" -X PUT -H 'X-aws-ec2-metadata-token-ttl-seconds: 30' \
    http://169.254.169.254/latest/api/token 2>/dev/null || true)"
  [[ -z "${token}" ]] || region="$("${get[@]}" -H "X-aws-ec2-metadata-token: ${token}" \
    http://169.254.169.254/latest/meta-data/placement/region 2>/dev/null || true)"
  if codex_region_valid "${region}"; then echo "${region}"; fi
}

# codex_region_resolve MODEL GIVEN CHOSEN CONFIG OWNER — set
#   CODEX_REGION          the region to write into Codex's config
#   CODEX_REGION_CHOSEN   the same when a person chose it, else empty
# GIVEN is this run's --codex-region, CHOSEN the remembered choice, OWNER the
# pack whose block is in CONFIG. A region set by hand in CONFIG stays. Returns
# 2, with one clear message, when the model is only served in another area and
# nobody chose that.
codex_region_resolve() {
  local model="$1" given="$2" chosen="$3" config="$4" owner="$5" in_effect="" by="" machine
  CODEX_REGION=""; CODEX_REGION_CHOSEN=""
  if [[ -n "${given}" ]] && ! codex_region_valid "${given}"; then
    echo "error: --codex-region is not an AWS region (got: ${given})" >&2
    return 2
  fi
  if [[ -s "${config}" ]]; then
    in_effect="$(python3 "${CODEX_BEDROCK_CONFIG_PY}" "${config}" --show-region --owner "${owner}")" || return 2
    by="${in_effect##* }"; in_effect="${in_effect%% *}"
  fi
  if [[ -n "${given}" ]]; then
    CODEX_REGION_CHOSEN="${given}"
  elif [[ "${by}" == "hand" ]]; then
    log "keeping the Codex model region set by hand in ${config}: ${in_effect}"
    CODEX_REGION_CHOSEN="${in_effect}"
  elif [[ -n "${chosen}" ]]; then
    CODEX_REGION_CHOSEN="${chosen}"
  elif [[ -n "${in_effect}" ]] && codex_region_serves "${model}" "${in_effect}"; then
    CODEX_REGION="${in_effect}"
    return 0
  fi
  if [[ -n "${CODEX_REGION_CHOSEN}" ]]; then
    CODEX_REGION="${CODEX_REGION_CHOSEN}"
    codex_region_serves "${model}" "${CODEX_REGION}" \
      || warn "${CODEX_REGION} is not known to serve ${model} to Codex (known: $(codex_model_regions "${model}")). Change it with --codex-region."
    return 0
  fi
  machine="$(codex_machine_region)"
  if [[ -z "${machine}" ]]; then
    echo "error: cannot read which region this machine is in, so the region for Codex's model ${model} cannot be chosen. This pack changed nothing. Name it: --codex-region <region> (served in: $(codex_model_regions "${model}"))" >&2
    return 2
  fi
  CODEX_REGION="$(codex_region_pick "${model}" "${machine}")"
  if codex_region_crosses "${machine}" "${CODEX_REGION}"; then
    echo "error: Codex's model ${model} is not served near this machine (${machine}). The nearest region is ${CODEX_REGION}; prompts and answers would go there. This pack changed nothing. To accept that, run it again with: --codex-region ${CODEX_REGION}" >&2
    CODEX_REGION=""
    return 2
  fi
  [[ "${CODEX_REGION}" == "${machine}" ]] \
    || log "Codex's model ${model} is not served in ${machine}: Codex calls ${CODEX_REGION}"
}

# codex_region_check REGION — one real, small Codex call. Never fails the pack.
codex_region_check() {
  local region="$1" log_file out why arn role account rc=0
  command -v codex &>/dev/null || return 0
  # To a file: a child of codex that stays alive must not hold the pack.
  log_file="$(mktemp)"
  ( cd "${HOME}" && timeout -k 5 90 codex exec --skip-git-repo-check -s read-only "Reply with exactly: ok" ) </dev/null >"${log_file}" 2>&1 || rc=$?
  out="$(cat "${log_file}")"; rm -f "${log_file}"
  if [[ "${rc}" -eq 0 ]]; then
    ok "Codex answered through Amazon Bedrock in ${region}"
    return 0
  fi
  why="$(grep -iE 'error|denied|status' <<<"${out}" | tail -1 | cut -c1-300 || true)"
  warn "Codex did not answer through Amazon Bedrock in ${region}: ${why:-no answer in 90 seconds, or no reason given (exit code ${rc})}"
  grep -qiE '\b403\b|not authorized|AccessDenied|access_denied' <<<"${out}" || return 0
  arn="$(aws sts get-caller-identity --query Arn --output text 2>/dev/null || true)"
  [[ "${arn}" == *:assumed-role/* ]] || return 0
  account="$(cut -d: -f5 <<<"${arn}")"; role="$(cut -d/ -f2 <<<"${arn}")"
  # A stack made before the Codex region was chosen apart allows one region only.
  warn "This machine's role may not call Codex's models in ${region}. Allow it from a computer with admin rights:"
  echo "  aws iam put-role-policy --role-name ${role} --policy-name lowkey-codex-region --policy-document '{\"Version\":\"2012-10-17\",\"Statement\":[{\"Effect\":\"Allow\",\"Action\":\"bedrock-mantle:CreateInference\",\"Resource\":\"arn:aws:bedrock-mantle:${region}:${account}:project/*\"}]}'"
  echo "  Before you delete the stack, remove it again: aws iam delete-role-policy --role-name ${role} --policy-name lowkey-codex-region"
}
