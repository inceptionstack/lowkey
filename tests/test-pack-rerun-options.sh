#!/usr/bin/env bash
# tests/test-pack-rerun-options.sh — A pack run again with no options keeps what
# the box was installed with.
#
# deploy/bootstrap.sh deletes the pack config when the install ends, and /tmp is
# empty after a reboot. The openclaw, hermes and bedrockify packs then went to
# us-east-1, and lost the port, the model and the LiteLLM server.
#
# For each pack this runs the real option part of install.sh (all lines above
# its first step) and its real pack_options_save line. Nothing is installed.
#
# No AWS and no network. Run standalone or via CI (pack-tests.yml).
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RED='\033[0;31m'; GREEN='\033[0;32m'; BOLD='\033[1m'; NC='\033[0m'
PASS=0; FAIL=0
pass() { printf "${GREEN}  ✓${NC} %s\n" "$1"; PASS=$((PASS + 1)); }
fail() { printf "${RED}  ✗${NC} %s\n" "$1"; FAIL=$((FAIL + 1)); }
is() { if [[ "$2" == "$3" ]]; then pass "$1"; else fail "$1: got '$2', want '$3'"; fi; }
header() { printf "\n${BOLD}%s${NC}\n" "$1"; }

TMP="$(mktemp -d)"
trap 'rm -rf "${TMP}"' EXIT
cp -r "${REPO_ROOT}/packs" "${TMP}/packs"
export HOME="${TMP}/home"
unset AWS_DEFAULT_REGION AWS_REGION

# box PACK 'VARS' [OPTION...] — one pack run, then the values of VARS. The run
# is given the pack config when ${TMP}/config.json is there, as in an install.
#   ETC      the region in /etc/profile.d (empty: no such file)
#   MACHINE  the region the instance metadata gives (empty: no answer)
box() {
  local pack="$1" vars="$2" dir="${TMP}/packs/$1"; shift 2
  # In the pack's own directory: install.sh finds common.sh from there.
  { sed -n '1,/^pack_banner\|^step /p' "${dir}/install.sh" | sed '$d'
    echo "pack_options_done"; } > "${dir}/options-part.sh"
  sed -n '/^pack_options_save /,/[^\\]$/p' "${dir}/install.sh" > "${dir}/save-part.sh"
  mkdir -p "${HOME}"
  ( export PACK_CONFIG="${TMP}/config.json" VARS="${vars}" SAVE="${dir}/save-part.sh" ETC="${ETC:-}" MACHINE="${MACHINE:-}"
    pack_options_done() {
      local v out=""
      # shellcheck disable=SC1090
      source "${SAVE}"
      for v in ${VARS}; do out+="${!v:--} "; done
      echo "${out% }"
    }
    export -f pack_options_done
    bash "${dir}/options-part.sh" "$@" 2>"${TMP}/err" | sed 's/\x1b\[[0-9;]*m//g' | tail -1 )
}
# Nothing here may ask the real machine for its region.
{ echo 'pack_region_in_effect() { [[ -z "${ETC}" ]] || echo "${ETC}"; }'
  echo 'pack_machine_region() { [[ -z "${MACHINE}" ]] || echo "${MACHINE}"; }'; } >> "${TMP}/packs/common.sh"
config() { mkdir -p "${HOME}"; printf '%s\n' "$1" > "${TMP}/config.json"; }
reboot() { rm -f "${TMP}/config.json"; }
new_box() { rm -rf "${HOME}"; reboot; ETC=""; MACHINE=""; }
remembered() { cat "${HOME}/.lowkey/packs/$1/install-options.json"; }
said() { grep -q -- "$1" "${TMP}/err"; }
# openclaw_config — write OpenClaw's config the way install.sh does.
openclaw_config() {   # REGION PORT TOKEN MODE URL KEY MODEL PROVIDER_KEY
  GW_TOKEN_ENV="$3" LITELLM_KEY_ENV="$6" PROVIDER_KEY_ENV="$8" \
    python3 "${REPO_ROOT}/packs/openclaw/resources/config-gen.py" "$1" m "$2" "" "$4" "$5" "" "$7" "" >/dev/null
}

header "Every pack: the region and the model of the install, after a reboot"
FULL='{"region":"eu-west-1","model":"my.model","hermes_model":"my.model","gw_port":"4001","bedrockify_port":"9001","embed_model":"my.embed","model_mode":"bedrock","skip-telemetron":"true"}'
while read -r pack vars; do
  new_box; config "${FULL}"
  first="$(box "${pack}" "${vars}")"
  reboot
  is "${pack}: run again with no options (${vars})" "$(box "${pack}" "${vars}")" "${first}"
  [[ "${first}" == *eu-west-1* && "${first}" == *my* ]] || fail "${pack}: the first run did not take the pack config: ${first}"
  is "${pack}: --region on a re-run wins" "$(box "${pack}" REGION --region ap-northeast-1)" "ap-northeast-1"
  is "${pack}: ... and is kept by the next one" "$(box "${pack}" REGION)" "ap-northeast-1"
done <<'PACKS'
openclaw REGION MODEL GW_PORT MODEL_MODE PACK_ARG_SKIP_TELEMETRON
hermes REGION MODEL
bedrockify REGION PORT MODEL EMBED_MODEL
codex-cli REGION MODEL
claude-code REGION MODEL
PACKS
new_box; config "${FULL}"; box kiro-cli REGION >/dev/null; reboot
is "kiro-cli: run again with no options" "$(box kiro-cli REGION)" "eu-west-1"

header "A box from before options were remembered"
for pack in openclaw hermes bedrockify codex-cli claude-code kiro-cli; do
  new_box; ETC=us-west-2; MACHINE=ap-south-1
  is "${pack}: the region the box was set up with" "$(box "${pack}" REGION)" "us-west-2"
  said "using us-west-2" && pass "${pack}: ... and says so" || fail "${pack}: took a region silently"
done
new_box; MACHINE=eu-north-1
is "no login-shell file: the machine's own region" "$(box openclaw REGION)" "eu-north-1"
new_box
is "nothing known at all: us-east-1" "$(box openclaw REGION)" "us-east-1"
said "cannot be read: using us-east-1" && pass "... with a warning" || fail "us-east-1 was taken silently"
new_box; ETC=us-west-2
is "AWS_DEFAULT_REGION of the shell goes first" "$(AWS_DEFAULT_REGION=eu-west-2 box openclaw REGION)" "eu-west-2"
new_box; mkdir -p "${HOME}/.hermes"; MACHINE=us-west-2
sed 's/${MODEL}/old.model/; s/${REGION}/us-west-2/' "${REPO_ROOT}/packs/hermes/resources/hermes-config.yaml.tpl" > "${HOME}/.hermes/config.yaml"
is "hermes: the model in its own config" "$(box hermes "REGION MODEL")" "us-west-2 old.model"

header "OpenClaw: LiteLLM, API keys and the gateway token"
OC="MODEL_MODE LITELLM_URL LITELLM_KEY LITELLM_MODEL GW_PORT GW_TOKEN"
LITELLM='{"region":"us-west-2","gw_port":"4001","model_mode":"litellm","litellm_url":"http://u:pw@proxy:4000","litellm_key":"KEY1","litellm_model":"my-model"}'
new_box; config "${LITELLM}"; box openclaw "${OC}" >/dev/null
openclaw_config us-west-2 4001 TOKEN1 litellm http://u:pw@proxy:4000 KEY1 my-model ""
reboot
is "LiteLLM box: server, key, model, port and token stay" "$(box openclaw "${OC}")" "litellm http://u:pw@proxy:4000 KEY1 my-model 4001 TOKEN1"
if grep -qE 'KEY1|TOKEN1|pw@' <<< "$(remembered openclaw)"; then fail "a secret is in the remembered options: $(remembered openclaw)"
else pass "no key, token or URL password in the remembered options"; fi
is "the remembered options are private (mode 600)" "$(python3 -c 'import os,sys; print(oct(os.stat(sys.argv[1]).st_mode)[-3:])' "${HOME}/.lowkey/packs/openclaw/install-options.json")" "600"
is "another LiteLLM server does not get the old key" "$(box openclaw "LITELLM_URL LITELLM_KEY" --litellm-url http://other:4000)" "http://other:4000 -"
is "a new key alone goes to the same server" "$(box openclaw "LITELLM_URL LITELLM_KEY" --litellm-key KEY2)" "http://u:pw@proxy:4000 KEY2"
is "--model-mode bedrock wins" "$(box openclaw "MODEL_MODE LITELLM_KEY" --model-mode bedrock)" "bedrock -"
is "--token wins" "$(box openclaw GW_TOKEN --token TOKEN2)" "TOKEN2"
new_box; openclaw_config us-west-2 4001 TOKEN1 litellm http://proxy:4000 KEY1 my-model ""
is "old LiteLLM box, nothing remembered: as in OpenClaw's config" "$(box openclaw "${OC}")" "litellm http://proxy:4000 KEY1 my-model 4001 TOKEN1"
new_box; openclaw_config us-west-2 3001 TOKEN1 api-key "" "" x PKEY
is "old API key box, nothing remembered: as in OpenClaw's config" "$(box openclaw "MODEL_MODE PROVIDER_KEY")" "api-key PKEY"
new_box; openclaw_config us-west-2 3001 TOKEN1 bedrock "" "" x ""
is "old Bedrock box" "$(box openclaw "MODEL_MODE GW_PORT GW_TOKEN LITELLM_KEY PROVIDER_KEY")" "bedrock 3001 TOKEN1 - -"
new_box; mkdir -p "${HOME}/.openclaw"; echo '{ not json' > "${HOME}/.openclaw/openclaw.json"
is "a config that cannot be read: the pack defaults" "$(box openclaw "MODEL_MODE GW_PORT GW_TOKEN")" "bedrock 3001 -"
new_box; config '{"skip-telemetron":"true"}'; box openclaw REGION >/dev/null; reboot
is "--skip-telemetron is kept" "$(box openclaw PACK_ARG_SKIP_TELEMETRON)" "true"
is "--skip-telemetron false undoes it" "$(box openclaw "PACK_ARG_SKIP_TELEMETRON REGION" --skip-telemetron false --region us-west-1)" "false us-west-1"

header "Roundhouse"
RH="PACK_ARG_TELEGRAM_BOT_TOKEN PACK_ARG_TELEGRAM_BOT_TOKEN_SECRET PACK_ARG_TELEGRAM_USER PACK_ARG_MODEL"
new_box; config '{"telegram_bot_token_secret":"my/bot","telegram_user":"me","model":"my.model"}'; box roundhouse "${RH}" >/dev/null; reboot
is "the secret's name, the user and the model stay" "$(box roundhouse "${RH}")" "- my/bot me my.model"
new_box; config '{"telegram_bot_token":"12:abc_D-e","telegram_user":"me","model":"my.model"}'; box roundhouse "${RH}" >/dev/null; reboot
if grep -q 'abc_D' <<< "$(remembered roundhouse)"; then fail "the bot token is in the remembered options"; else pass "the bot token is not remembered"; fi
mkdir -p "${HOME}/.roundhouse"; printf 'X="1"\nTELEGRAM_BOT_TOKEN="12:abc_D-e"\n' > "${HOME}/.roundhouse/.env"
is "a token given directly comes from Roundhouse's own file" "$(box roundhouse "${RH}")" "12:abc_D-e - me my.model"
is "a new secret wins" "$(box roundhouse "${RH}" --telegram-bot-token-secret other/bot)" "- other/bot me my.model"

header "No pack takes us-east-1 on its own"
if grep -nE 'pack_(config|option)_get .*region.*us-east-1' "${REPO_ROOT}"/packs/*/install.sh; then
  fail "a pack above falls back to us-east-1 without a word: use pack_region_default"
else
  pass "every pack's region comes from the run, the last run, or pack_region_default"
fi

printf "\n  ${GREEN}Passed:${NC} %d  ${RED}Failed:${NC} %d\n\n" "${PASS}" "${FAIL}"
[[ "${FAIL}" -eq 0 ]]
