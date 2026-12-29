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
  awk '/^pack_options_save /{on=1} on{print} on && !/\\$/{exit}' "${dir}/install.sh" > "${dir}/save-part.sh"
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
rm -rf "${HOME}/.lowkey"; printf 'model:\n  default: hermes.wrote.this\n' > "${HOME}/.hermes/config.yaml"
is "hermes: ... also when Hermes wrote it without quotes" "$(box hermes MODEL)" "hermes.wrote.this"
# An older pack took us-east-1 by itself and remembered it.
new_box; config '{"region":"us-east-1"}'; box claude-code REGION >/dev/null; reboot; ETC=us-west-2
is "a remembered us-east-1 stays: it can be a choice" "$(box claude-code REGION)" "us-east-1"
said "set up with us-west-2" && pass "... with a warning that names the box's region" || fail "a remembered us-east-1 stays silently"
is "an empty --region counts as not given" "$(box claude-code REGION --region "")" "us-east-1"
new_box
if (unset HOME; bash -euo pipefail -c "source '${TMP}/packs/common.sh'; pack_options_file x" | grep -q '^/.*/.lowkey/packs/x/'); then
  pass "HOME not set: the options file is in the user's home"
else fail "HOME not set breaks the remembered options"; fi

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
is "the same server with a slash at the end keeps its key" "$(box openclaw LITELLM_KEY --litellm-url http://u:pw@proxy:4000/)" "KEY1"
is "--model-mode bedrock wins" "$(box openclaw "MODEL_MODE LITELLM_KEY" --model-mode bedrock)" "bedrock -"
is "--token wins" "$(box openclaw GW_TOKEN --token TOKEN2)" "TOKEN2"
new_box; openclaw_config us-west-2 4001 TOKEN1 litellm http://proxy:4000 KEY1 my-model ""
is "old LiteLLM box, nothing remembered: as in OpenClaw's config" "$(box openclaw "${OC}")" "litellm http://proxy:4000 KEY1 my-model 4001 TOKEN1"
new_box; openclaw_config us-west-2 3001 TOKEN1 api-key "" "" x PKEY
is "old API key box, nothing remembered: as in OpenClaw's config" "$(box openclaw "MODEL_MODE PROVIDER_KEY")" "api-key PKEY"
sed -i.bak 's/"apiKey": "PKEY"/"baseUrl": "https:\/\/proxy", &/' "${HOME}/.openclaw/openclaw.json"
is "a key for another Anthropic server is not used" "$(box openclaw PROVIDER_KEY)" "-"
sed -i.bak 's/https:\/\/proxy/https:\/\/api.anthropic.com.proxy/' "${HOME}/.openclaw/openclaw.json"
is "... also when its name begins like Anthropic's" "$(box openclaw PROVIDER_KEY)" "-"
sed -i.bak 's/com.proxy/com/' "${HOME}/.openclaw/openclaw.json"
is "... a key for Anthropic's own address is" "$(box openclaw PROVIDER_KEY)" "PKEY"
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
# Its region: Roundhouse itself writes us-east-1 when .env names none.
RH_WRITE="$(sed -n '/^( umask 077$/,/)$/p' "${REPO_ROOT}/packs/roundhouse/install.sh")"
rh_file() { mkdir -p "${HOME}/.roundhouse"; printf '%s\n' "$@" > "${HOME}/.roundhouse/.env"; }
new_box; ETC=us-west-2; rh_file 'TELEGRAM_BOT_TOKEN="12:abc_D-e"' 'ALLOWED_USERS="me,you"' '  AWS_REGION="us-east-1"' 'AWS_DEFAULT_REGION="us-east-1"' 'MINE="x y"'
is "old box: token and user from .env, and the region the box was set up with" "$(box roundhouse "PACK_ARG_TELEGRAM_BOT_TOKEN PACK_ARG_TELEGRAM_USER REGION")" "12:abc_D-e me,you us-west-2"
( set -euo pipefail; REGION=us-west-2; RH_ENV="${HOME}/.roundhouse/.env"; eval "${RH_WRITE}" )
is "... which is written to .env, the rest kept" "$(tr '\n' ' ' < "${HOME}/.roundhouse/.env")" 'TELEGRAM_BOT_TOKEN="12:abc_D-e" ALLOWED_USERS="me,you" MINE="x y" AWS_DEFAULT_REGION="us-west-2" AWS_REGION="us-west-2" '
RH_USERS_PART="$(sed -n '/^SETUP_ARGS=(/,/^for user in/p' "${REPO_ROOT}/packs/roundhouse/install.sh")"
rh_file 'ALLOWED_USERS="old"' "  ALLOWED_USERS=\"me, @you,jane.doe,,bob\"  " 'AWS_REGION=eu-west-1 '
is "every user stays whole, the last line counts, and the model fits the region" \
  "$(PACK_ARG_TELEGRAM_USER="$(box roundhouse PACK_ARG_TELEGRAM_USER)"; source "${REPO_ROOT}/packs/common.sh"; PACK_ARG_MODEL=us.anthropic.x; REGION=eu-west-1
     eval "${RH_USERS_PART}" 2>/dev/null; echo "${SETUP_ARGS[*]:3}")" \
  "--model global.anthropic.x --provider amazon-bedrock --user me --user @you --user jane.doe --user bob"
is "an unquoted region with a space after it" "$(box roundhouse REGION)" "eu-west-1"
is "a region changed there by hand stays" "$(rh_file 'AWS_REGION="eu-west-1"'; box roundhouse REGION)" "eu-west-1"
is "... also in single quotes, or named only as the default region" "$(rh_file "AWS_REGION='eu-west-1'"; box roundhouse REGION) $(rh_file 'AWS_DEFAULT_REGION="eu-west-2"'; box roundhouse REGION)" "eu-west-1 eu-west-2"
is "--region wins" "$(box roundhouse REGION --region us-east-2)" "us-east-2"
new_box; ( set -euo pipefail; REGION=us-west-2; RH_ENV="${HOME}/.roundhouse/.env"; eval "${RH_WRITE}" )
is "new box: .env is private" "$(python3 -c 'import os,sys; print(oct(os.stat(sys.argv[1]).st_mode)[-3:])' "${HOME}/.roundhouse/.env")" "600"

header "bedrockify gets its options"
# bedrockify reads no option that stands after the command: it then installs its
# service with its own defaults, us-east-1 among them.
DAEMON="$(sed -n '/^sudo bedrockify/,/[^\\]$/p' "${REPO_ROOT}/packs/bedrockify/install.sh")"
is "all options stand before install-daemon" \
  "$(source "${REPO_ROOT}/packs/common.sh"; sudo() { echo "$*"; }; REGION=eu-west-1 MODEL=us.anthropic.x EMBED_MODEL=e PORT=1; eval "${DAEMON}" 2>/dev/null)" \
  "bedrockify --region eu-west-1 --model global.anthropic.x --embed-model e --port 1 install-daemon"
served() { (source "${REPO_ROOT}/packs/common.sh"; pack_model_in_region "$@" 2>/dev/null); }
is "a us. model stays in the US and Canada; elsewhere it is the global one; others stay" \
  "$(for r in us-west-2 us-gov-west-1 ca-central-1 eu-west-1 ap-south-1; do served us.anthropic.x "$r"; done | tr '\n' ' ')$(served eu.anthropic.x eu-west-1) $(served amazon.x eu-west-1)" \
  "us.anthropic.x us.anthropic.x us.anthropic.x global.anthropic.x global.anthropic.x eu.anthropic.x amazon.x"
for pack in bedrockify roundhouse claude-code hermes; do
  new_box; config '{"region":"eu-west-1","model":"us.anthropic.x","hermes_model":"us.anthropic.x"}'; box "${pack}" REGION >/dev/null
  is "${pack}: the model is remembered as it was given" "$(jq -r '.hermes_model // .model' "${HOME}/.lowkey/packs/${pack}/install-options.json")" "us.anthropic.x"
done

header "The default model answers in the box's region"
S=anthropic.claude-sonnet-4-6; H=anthropic.claude-haiku-4-5-20251001-v1:0
while read -r pack vars; do
  for region in us-west-2 ca-central-1 eu-west-1 ap-northeast-1; do
    geo=global; [[ "${region}" != us-* && "${region}" != ca-* ]] || geo=us
    want="${geo}.${S}"; [[ "${pack}" != claude-code ]] || want+=" ${geo}.${H}"
    new_box; config "{\"region\":\"${region}\"}"
    is "${pack}: new box in ${region}" "$(box "${pack}" "${vars}")" "${want}"
    [[ "${geo}" == us ]] || { said "not served in ${region}" && pass "${pack}: ... and says so" || fail "${pack}: changed the model silently"; }
    reboot
    is "${pack}: ... run again with no options" "$(box "${pack}" "${vars}")" "${want}"
  done
  is "${pack}: moved to a US region, the us. model is back" "$(box "${pack}" MODEL --region us-east-1)" "us.${S}"
done <<'PACKS'
hermes MODEL
claude-code MODEL HAIKU_MODEL
PACKS
new_box; config '{"region":"eu-west-1"}'
is "claude-code, own model that Bedrock takes there: stays" "$(box claude-code MODEL --model eu.anthropic.x)" "eu.anthropic.x"
is "claude-code with --access login: no Bedrock, no change" "$(box claude-code MODEL --model us.anthropic.x --access login)" "us.anthropic.x"

header "No pack takes us-east-1 on its own"
if grep -nE 'pack_(config|option)_get .*region.*us-east-1' "${REPO_ROOT}"/packs/*/install.sh; then
  fail "a pack above falls back to us-east-1 without a word: use pack_region"
else
  pass "every pack's region comes from the run, the last run, or pack_region"
fi

printf "\n  ${GREEN}Passed:${NC} %d  ${RED}Failed:${NC} %d\n\n" "${PASS}" "${FAIL}"
[[ "${FAIL}" -eq 0 ]]
