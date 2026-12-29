#!/usr/bin/env bash
# packs/openclaw/install.sh — Install OpenClaw and start the gateway service
#
# Usage:
#   ./install.sh [OPTIONS]
#
# Assumes:
#   - node/npm available (via mise or system)
#   - python3 available
#   - systemd available (user session)
#   - ~/.openclaw/ directory exists (or will be created)
#   - loginctl linger already enabled for running user (by dispatcher)
#
# Idempotent: safe to re-run.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=../common.sh
source "${SCRIPT_DIR}/../common.sh"

# ── Defaults ──────────────────────────────────────────────────────────────────
# Defaults from config file (written by bootstrap dispatcher), then CLI overrides
# pack_option_get: not given on this run → as on the last run (common.sh). On a
# box from before options were remembered: as in OpenClaw's own config.
#
# Keys, the gateway token and the LiteLLM URL (it can hold a password) are not
# remembered in a second file. A later run takes them from that config.
OC_CONFIG="${HOME}/.openclaw/openclaw.json"
oc_config() { jq -r "$1 | select(type == \"string\" or type == \"number\")" "${OC_CONFIG}" 2>/dev/null || true; }
OC_PRIMARY="$(oc_config .agents.defaults.model.primary)"
OC_MODE="bedrock"; OC_LITELLM_MODEL="claude-sonnet-4-6"
case "${OC_PRIMARY}" in
  litellm/*)   OC_MODE="litellm"; OC_LITELLM_MODEL="${OC_PRIMARY#litellm/}" ;;
  anthropic/*) OC_MODE="api-key" ;;
esac
PACK_ARG_REGION="$(pack_config_get region "")"   # empty → pack_region
PACK_ARG_MODEL="$(pack_option_get openclaw model "us.anthropic.claude-sonnet-4-6")"
PACK_ARG_PORT="$(pack_option_get openclaw gw_port "$(oc_config .gateway.port)")"
PACK_ARG_TOKEN="$(pack_config_get gw_token "")"
PACK_ARG_MODEL_MODE="$(pack_option_get openclaw model_mode "${OC_MODE}")"
PACK_ARG_LITELLM_URL="$(pack_config_get litellm_url "")"
PACK_ARG_LITELLM_KEY="$(pack_config_get litellm_key "")"
PACK_ARG_LITELLM_MODEL="$(pack_option_get openclaw litellm_model "${OC_LITELLM_MODEL}")"
PACK_ARG_PROVIDER_KEY="$(pack_config_get provider_key "")"
PACK_ARG_SKIP_TELEMETRON="$(pack_option_get openclaw "skip-telemetron" "false")"

# ── Help ──────────────────────────────────────────────────────────────────────
usage() {
  cat <<EOF
Usage: $(basename "$0") [OPTIONS]

Install OpenClaw and configure the gateway service.

Options:
  --region         AWS region for Bedrock         (default: this box's region)
  --model          Default Bedrock model ID        (default: us.anthropic.claude-sonnet-4-6)
  --port           Gateway port                    (default: 3001)
  --token          Gateway auth token              (default: auto-generated)
  --model-mode     bedrock | litellm | api-key   (default: bedrock)
  --litellm-url    LiteLLM base URL (litellm mode)
  --litellm-key    LiteLLM API key  (litellm mode)
  --litellm-model  LiteLLM model ID (litellm mode, default: claude-sonnet-4-6)
  --provider-key   Anthropic API key (api-key mode)
  --skip-telemetron  Skip the telemetron metrics sidecar (default: false)
  --help           Show this help message

Run again with no options, the pack keeps what the box was installed with. An
option given on the run wins.

Examples:
  ./install.sh --region us-east-1 --model us.anthropic.claude-sonnet-4-6 --port 3001
  ./install.sh --model-mode litellm --litellm-url http://proxy:4000 --litellm-key sk-xxx
EOF
}

# ── Arg parsing ───────────────────────────────────────────────────────────────
while [[ $# -gt 0 ]]; do
  case "$1" in
    --help|-h)        usage; exit 0 ;;
    --region)         PACK_ARG_REGION="$2";         shift 2 ;;
    --model)          PACK_ARG_MODEL="$2";           shift 2 ;;
    --port|--gw-port) PACK_ARG_PORT="$2";            shift 2 ;;
    --token)          PACK_ARG_TOKEN="$2";           shift 2 ;;
    --model-mode)     PACK_ARG_MODEL_MODE="$2";      shift 2 ;;
    --litellm-url|--litellm-base-url)    PACK_ARG_LITELLM_URL="$2";     shift 2 ;;
    --litellm-key|--litellm-api-key)     PACK_ARG_LITELLM_KEY="$2";     shift 2 ;;
    --litellm-model)  PACK_ARG_LITELLM_MODEL="$2";   shift 2 ;;
    --provider-key|--provider-api-key)   PACK_ARG_PROVIDER_KEY="$2";    shift 2 ;;
    --skip-telemetron)   # the value is optional: "false" undoes a remembered choice
      PACK_ARG_SKIP_TELEMETRON="true"; shift
      case "${1:-}" in true|false) PACK_ARG_SKIP_TELEMETRON="$1"; shift ;; esac ;;
    *) [[ $# -gt 1 ]] && [[ "$2" != --* ]] && shift 2 || shift ;;
  esac
done

REGION="$(pack_region openclaw "${PACK_ARG_REGION}")"
MODEL="${PACK_ARG_MODEL}"
GW_PORT="${PACK_ARG_PORT:-3001}"
GW_TOKEN="${PACK_ARG_TOKEN:-$(oc_config .gateway.auth.token)}"
MODEL_MODE="${PACK_ARG_MODEL_MODE}"
LITELLM_URL="${PACK_ARG_LITELLM_URL}"
LITELLM_KEY="${PACK_ARG_LITELLM_KEY}"
LITELLM_MODEL="${PACK_ARG_LITELLM_MODEL}"
PROVIDER_KEY="${PACK_ARG_PROVIDER_KEY}"
case "${MODEL_MODE}" in
  litellm)
    oc_litellm_url="$(oc_config .models.providers.litellm.baseUrl)"
    LITELLM_URL="${LITELLM_URL:-${oc_litellm_url}}"
    # The key in the config goes only to the server it was given for.
    [[ -n "${LITELLM_KEY}" || "${LITELLM_URL%/}" != "${oc_litellm_url%/}" ]] \
      || LITELLM_KEY="$(oc_config .models.providers.litellm.apiKey)"
    [[ -n "${LITELLM_URL}" && -n "${LITELLM_KEY}" ]] \
      || warn "litellm mode needs --litellm-url and --litellm-key, and this run has not got both: OpenClaw will use Amazon Bedrock" ;;
  api-key)
    # Only a key for Anthropic itself: this pack writes no other server for it.
    case "$(oc_config .models.providers.anthropic.baseUrl)" in
      ""|https://api.anthropic.com|https://api.anthropic.com/*) PROVIDER_KEY="${PROVIDER_KEY:-$(oc_config .models.providers.anthropic.apiKey)}" ;;
    esac
    [[ -n "${PROVIDER_KEY}" ]] \
      || warn "api-key mode needs --provider-key, and this run has not got it: OpenClaw will use Amazon Bedrock" ;;
esac

pack_banner "openclaw"
log "region=${REGION} model=${MODEL} port=${GW_PORT} mode=${MODEL_MODE}"

# ── Prerequisites ─────────────────────────────────────────────────────────────
step "Checking prerequisites"
require_cmd node npm python3 openssl envsubst

NODE_VERSION="$(node --version 2>/dev/null || echo unknown)"
ok "node found: ${NODE_VERSION}"

# ── Install OpenClaw ──────────────────────────────────────────────────────────
step "Installing OpenClaw"

# Stop a gateway from an earlier run before its files change. OpenClaw 2026.12.21
# installs plugins through a running gateway, and one whose files were replaced
# refuses: "can no longer load part of its OpenClaw installation".
gateway_service() { XDG_RUNTIME_DIR="/run/user/$(id -u)" systemctl --user "$1" openclaw-gateway.service 2>/dev/null || true; }
trap 'gateway_service start' EXIT   # a run that ends before the start below does not leave the gateway stopped
gateway_service stop

# Pin to tested version for stability — update deliberately
OPENCLAW_VERSION="2026.12.21"
npm install -g "openclaw@${OPENCLAW_VERSION}"

# Reshim if mise is available
if command -v mise &>/dev/null; then
  mise reshim 2>/dev/null || true
fi

# Ensure openclaw is on PATH for current session
NODE_PREFIX="$(npm prefix -g)"
export PATH="${NODE_PREFIX}/bin:$PATH"

if ! command -v openclaw &>/dev/null; then
  fail "openclaw command not found after npm install"
fi

OC_VERSION="$(openclaw --version 2>/dev/null || echo unknown)"
ok "OpenClaw installed: ${OC_VERSION}"

# ── Install Bedrock provider plugin (required since OpenClaw 2026.6.x) ───────
# In 2026.6.x the bedrock-converse-stream transport was extracted into an
# external plugin. Without it every LLM request fails with:
#   "No API provider registered for api: bedrock-converse-stream"
step "Installing Bedrock provider plugin"
# OpenClaw copies the old config, with its keys, each time it writes a new one.
# Remember the copies that were here before this run: they are not ours to change.
config_copies() { sha256sum "${HOME}"/.openclaw/openclaw.json.{bak,bak.[1-4],pre-update*,clobbered.*} 2>/dev/null || true; }
CONFIG_COPIES_BEFORE="$(config_copies)"
# Same version as OpenClaw: a newer plugin refuses an older OpenClaw.
# --force also replaces the copy an earlier run installed.
# A config from an older OpenClaw can hold keys this version refuses, and then
# every command stops ("OpenClaw config is invalid"). Doctor rewrites those.
if [[ -f "${HOME}/.openclaw/openclaw.json" ]] && ! openclaw config validate &>/dev/null; then
  log "Existing OpenClaw config is from another version — running openclaw doctor --fix"
  # Doctor needs the state directory for itself: the gateway is stopped above.
  timeout 600 openclaw doctor --fix --non-interactive </dev/null \
    || warn "openclaw doctor --fix did not finish cleanly"
  log "OpenClaw keeps its own rollback copy of the old config, keys included, in ~/.openclaw.update-captures (only you can read it). Delete it when you no longer need it"
fi
openclaw plugins install --force --pin --accept-capabilities \
    "npm:@openclaw/amazon-bedrock-provider@${OPENCLAW_VERSION}" \
  && ok "@openclaw/amazon-bedrock-provider ${OPENCLAW_VERSION} installed" \
  || { warn "Bedrock provider plugin install failed — gateway will not start"; exit 1; }

# ── Workspace and state dir ───────────────────────────────────────────────────
step "Workspace setup"
mkdir -p "${HOME}/.openclaw/workspace"
chmod 700 "${HOME}/.openclaw"
chmod 700 "${HOME}/.openclaw/workspace"
ok "Workspace ready: ${HOME}/.openclaw/workspace"

# The optional idle-shutdown add-on has its own copy of idle-check.py. A copy
# from before OpenClaw 2026.12 sees no messages and would stop a machine in use.
# mv replaces the file itself, so a link or a copy owned by root is no problem,
# and what a link points to stays as it is.
IDLE_CHECK="${HOME}/.openclaw/workspace/idle-check.py"
if [[ -e "${IDLE_CHECK}" || -L "${IDLE_CHECK}" ]]; then
  if install -m 755 "${SCRIPT_DIR}/../../bootstraps/optional/idle-shutdown/idle-check.py" "${IDLE_CHECK}.new" \
      && mv -fT "${IDLE_CHECK}.new" "${IDLE_CHECK}"; then
    ok "idle-shutdown add-on updated: ${IDLE_CHECK}"
  else
    warn "Could not update ${IDLE_CHECK}. The old copy can stop this machine while you use it. Turn it off with: sudo systemctl disable --now idle-check.timer"
  fi
fi

# ── Pre-install loki-skills library ─────────────────────────────────
# OpenClaw auto-discovers skills under ~/.openclaw/workspace/skills.
# We clone the shared loki-skills repo into that path and write the same
# .bootstrapped-skills marker BOOTSTRAP-SKILLS.md uses, so the manual
# first-boot flow becomes a no-op.
#
# Repo URL is shared via LOKI_SKILLS_REPO_URL (see packs/common.sh). Each
# pack owns its own install step here so pack-specific wiring can diverge.
# Best-effort: a transient clone failure must not fail the pack install.
SKILLS_DIR="${HOME}/.openclaw/workspace/skills"
SKILLS_MARKER="${HOME}/.openclaw/workspace/memory/.bootstrapped-skills"

skills_write_marker() {
  local source="${1:-unknown}"
  mkdir -p "$(dirname "${SKILLS_MARKER}")"
  printf 'Skills bootstrapped %s (auto via openclaw pack, source=%s)\n' \
    "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${source}" \
    > "${SKILLS_MARKER}"
}

skills_origin_url() {
  git -C "${SKILLS_DIR}" config --get remote.origin.url 2>/dev/null || true
}

skills_origin_matches_expected() {
  [[ "$(skills_origin_url)" == "${LOKI_SKILLS_REPO_URL}" ]]
}

skills_count_entries() {
  find "${SKILLS_DIR}" -maxdepth 1 -mindepth 1 ! -name '.*' 2>/dev/null | wc -l
}

skills_dir_is_empty() {
  [[ -z "$(ls -A "${SKILLS_DIR}" 2>/dev/null)" ]]
}

# Update an existing checkout in place, or refuse if its origin has been
# repointed (defends against the installer touching an unrelated repo).
skills_update_existing() {
  if ! skills_origin_matches_expected; then
    local origin; origin="$(skills_origin_url)"
    # Do NOT write the bootstrap marker here. A repointed origin means the
    # canonical loki-skills tree is not installed; leaving the marker absent
    # preserves the manual BOOTSTRAP-SKILLS.md recovery path for the agent.
    warn "loki-skills origin mismatch (expected ${LOKI_SKILLS_REPO_URL}, found ${origin:-none}) -- leaving existing tree untouched, skills marker NOT written"
    return 0
  fi
  if git -C "${SKILLS_DIR}" pull --ff-only --quiet 2>/dev/null; then
    ok "loki-skills updated ($(skills_count_entries) entries)"
    skills_write_marker "${LOKI_SKILLS_REPO_URL}"
    return 0
  fi
  # Fast-forward failed. Only mark bootstrapped if the existing tree is
  # non-empty (still usable for the agent, e.g., transient network blip).
  # An empty/corrupt repo (interrupted clone, bare 'git init') would leave
  # no skills behind -- in that case keep the marker absent so the manual
  # BOOTSTRAP-SKILLS.md recovery path stays available.
  local entries; entries="$(skills_count_entries)"
  if (( entries > 0 )); then
    warn "loki-skills fast-forward failed -- keeping existing tree (${entries} entries)"
    skills_write_marker "${LOKI_SKILLS_REPO_URL}"
  else
    warn "loki-skills fast-forward failed and tree is empty -- skills marker NOT written, agent can recover via BOOTSTRAP-SKILLS.md"
  fi
}

# Returns 0 if the path is now ready for a fresh clone (absent or just cleared);
# returns 1 if it exists with content we will not touch, signalling "skip clone".
skills_prepare_for_fresh_clone() {
  [[ ! -e "${SKILLS_DIR}" ]] && return 0
  if skills_dir_is_empty; then
    rmdir "${SKILLS_DIR}" 2>/dev/null || true
    return 0
  fi
  warn "${SKILLS_DIR} exists but is not a git repo -- leaving alone, skipping skills install"
  return 1
}

skills_fresh_clone() {
  if git clone --depth 1 --quiet "${LOKI_SKILLS_REPO_URL}" "${SKILLS_DIR}" 2>/dev/null; then
    ok "loki-skills cloned from ${LOKI_SKILLS_REPO_URL}"
    skills_write_marker "${LOKI_SKILLS_REPO_URL}"
    return 0
  fi
  # Self-heal: a partial dir from a failed clone would wedge the next run.
  rm -rf "${SKILLS_DIR}" 2>/dev/null || true
  warn "loki-skills clone failed -- agent can run BOOTSTRAP-SKILLS.md manually"
}

skills_install() {
  if ! command -v git &>/dev/null; then
    warn "git not found -- skipping loki-skills (agent can run BOOTSTRAP-SKILLS.md manually)"
    return 0
  fi
  if [[ -d "${SKILLS_DIR}/.git" ]]; then
    skills_update_existing
    return 0
  fi
  if ! skills_prepare_for_fresh_clone; then
    return 0
  fi
  skills_fresh_clone
}

step "Installing loki-skills library"
# Wrap in a subshell + ||-guard so ANY runtime failure in skills_install
# (errexit, pipefail, explicit exit, missing command, signal death, unbound
# var) cannot kill the pack install. Parse-time syntax errors in this file
# itself would still fail before we reach this line -- those must be caught
# by `bash -n` in CI. This is the best-effort contract: skills are
# nice-to-have, the agent can recover via BOOTSTRAP-SKILLS.md if anything
# here goes sideways.
_skills_rc=0
( skills_install ) || _skills_rc=$?
if (( _skills_rc != 0 )); then
  warn "loki-skills install failed (rc=${_skills_rc}) -- continuing pack install (best-effort); agent can recover via BOOTSTRAP-SKILLS.md"
fi
unset _skills_rc

# ── Generate token if not provided ────────────────────────────────────────────
if [[ -z "${GW_TOKEN}" ]]; then
  GW_TOKEN="$(openssl rand -hex 24)"
  log "Generated gateway token"
fi

# ── Generate OpenClaw config ──────────────────────────────────────────────────
step "Generating OpenClaw config"

CONFIG_GEN="${SCRIPT_DIR}/resources/config-gen.py"
if [[ ! -f "${CONFIG_GEN}" ]]; then
  fail "config-gen.py not found at ${CONFIG_GEN}"
fi

GW_TOKEN_ENV="${GW_TOKEN}" LITELLM_URL_ENV="${LITELLM_URL}" LITELLM_KEY_ENV="${LITELLM_KEY}" PROVIDER_KEY_ENV="${PROVIDER_KEY}" \
python3 "${CONFIG_GEN}" \
  "${REGION}"        \
  "${MODEL}"         \
  "${GW_PORT}"       \
  ""                 \
  "${MODEL_MODE}"    \
  ""                 \
  ""                 \
  "${LITELLM_MODEL}" \
  ""

chmod 600 "${HOME}/.openclaw/openclaw.json"
ok "Config written and secured (mode=${MODEL_MODE})"

# ── Exec approvals config ─────────────────────────────────────────────────────
step "Writing exec-approvals config"

# Resolve real path to avoid symlink traversal issues with exec sandbox
EXEC_APPROVALS_DIR="$(readlink -f "${HOME}/.openclaw" 2>/dev/null || echo "${HOME}/.openclaw")"
EXEC_APPROVALS_FILE="${EXEC_APPROVALS_DIR}/exec-approvals.json"
if [[ ! -f "${EXEC_APPROVALS_FILE}" ]]; then
  cat > "${EXEC_APPROVALS_FILE}" <<'EOJSON'
{
  "version": 1,
  "defaults": {
    "security": "full",
    "ask": "off",
    "autoAllowSkills": true
  },
  "agents": {}
}
EOJSON
  chmod 600 "${EXEC_APPROVALS_FILE}"
  ok "exec-approvals.json written (security=full, ask=off)"
else
  ok "exec-approvals.json already exists — skipping"
fi

# ── Install AWS Agent Toolkit plugins ─────────────────────────────────────────
# Before the gateway starts, and with an older one stopped: OpenClaw updates no
# plugin while a gateway runs, and loads a new one only at the next start.
# They come from AWS's own marketplace. OpenClaw refuses the whole
# claude-plugins-official marketplace, and they are not on npm or ClawHub.
# --accept-capabilities: both bring skills; aws-core also brings the AWS MCP
# server (started with uvx, see below).
# Always "install --force", also when it is there: "update" stays at the commit of
# the first install, or takes the newest one when that install named none.
step "Installing AWS Agent Toolkit plugins"
gateway_service stop   # stopped above; doctor can have started it again
for plugin in aws-core aws-agents; do
  if openclaw plugins install "${plugin}" --marketplace "aws/agent-toolkit-for-aws#${AWS_TOOLKIT_COMMIT}" --force --accept-capabilities; then
    ok "Plugin installed: ${plugin}"
  else
    warn "${plugin} plugin install failed (non-fatal)"
  fi
done

# ── Install systemd user service ──────────────────────────────────────────────
step "Installing systemd user service"

NODE_BIN="$(command -v node)"
OC_MAIN="${NODE_PREFIX}/lib/node_modules/openclaw/dist/index.js"

mkdir -p "${HOME}/.config/systemd/user"

# Expand template (resources/openclaw-gateway.service.tpl)
SERVICE_TPL="${SCRIPT_DIR}/resources/openclaw-gateway.service.tpl"
if [[ ! -f "${SERVICE_TPL}" ]]; then
  fail "Service template not found at ${SERVICE_TPL}"
fi

export NODE_BIN OC_MAIN GW_PORT GW_TOKEN NODE_PREFIX OC_VERSION
export USER_HOME="${HOME}"
export AWS_DEFAULT_REGION="${REGION}"
envsubst < "${SERVICE_TPL}" > "${HOME}/.config/systemd/user/openclaw-gateway.service"
chmod 600 "${HOME}/.config/systemd/user/openclaw-gateway.service"
ok "Service unit written"

# ── Enable and start service ──────────────────────────────────────────────────
step "Starting gateway service"

# Enable linger (may already be done by dispatcher, but safe to repeat)
loginctl enable-linger "$(id -un)" 2>/dev/null || true

XDG_RUNTIME_DIR="/run/user/$(id -u)"
export XDG_RUNTIME_DIR
systemctl --user daemon-reload
systemctl --user enable openclaw-gateway.service

# Stop first if already running (idempotent restart)
systemctl --user stop openclaw-gateway.service 2>/dev/null || true
systemctl --user start openclaw-gateway.service
trap - EXIT

# Wait for service to settle
sleep 3

if systemctl --user is-active openclaw-gateway.service &>/dev/null; then
  ok "Gateway service is running"
else
  warn "Gateway service may not be active yet — check: systemctl --user status openclaw-gateway.service"
fi



# The aws-core plugin starts its AWS MCP server with uvx, at the first chat.
install_uv || warn "uv install failed: the AWS MCP server will not start (non-fatal)"

# ── Install AWS Agent Toolkit skills ───────────────────────────────────────
step "Installing AWS Agent Toolkit skills"
SKILLS_DIR="${HOME}/.openclaw/workspace/skills"
install_aws_toolkit_skills "${SKILLS_DIR}"

# ── Take the old keys out of the config copies this run made ──────────────────
# Only once the new config works: the gateway answers a call made with it. The
# settings stay: a copy can be the only record of what the owner had changed.
gateway_answers() {
  local i
  for i in {1..12}; do
    openclaw gateway call health --timeout 10000 &>/dev/null && return 0
    sleep 5
  done
  return 1
}
remove_keys() {
  python3 - "$1" <<'PY'
import json, os, re, sys

SECRET = re.compile("token|key|secret|pass|auth|credential|webhook|(^|_)pat$|^(env|headers|args)$", re.I)

def clean(value, secret=False):
    if isinstance(value, dict):
        return {k: clean(v, secret or bool(SECRET.search(k))) for k, v in value.items()}
    if isinstance(value, list):
        return [clean(v, secret) for v in value]
    if isinstance(value, str):
        return "REMOVED" if secret else re.sub("://[^/]*@", "://REMOVED@", value)
    return value

path = sys.argv[1]
with open(path) as f:
    config = clean(json.load(f))
# A new file with mode 600, then a swap, so a full disk loses nothing.
fd = os.open(path + ".new", os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
with os.fdopen(fd, "w") as f:
    json.dump(config, f, indent=2)
os.replace(path + ".new", path)
PY
}
if gateway_answers; then
  while read -r sum copy; do
    [[ -n "${sum}" && "${CONFIG_COPIES_BEFORE}" != *"${sum}"* ]] || continue
    if remove_keys "${copy}" 2>/dev/null; then
      ok "Known keys removed from ${copy}"
    else
      warn "Could not remove old keys from ${copy}. Delete it when you no longer need it"
    fi
  done <<< "$(config_copies)"
else
  warn "Gateway does not answer yet, so old config copies keep their keys: ${HOME}/.openclaw/openclaw.json.bak*"
fi

# ── Done ──────────────────────────────────────────────────────────────────────
# Mark the pack done and show the success banner BEFORE optional sidecars.
# The user should not wait on best-effort work to see that their install
# succeeded.
pack_options_save openclaw region "${REGION}" model "${MODEL}" gw_port "${GW_PORT}" \
  model_mode "${MODEL_MODE}" litellm_model "${LITELLM_MODEL}" skip-telemetron "${PACK_ARG_SKIP_TELEMETRON}"
write_done_marker "openclaw"
printf "\n[PACK:openclaw] INSTALLED — gateway on :%s (systemd: openclaw-gateway)\n" "${GW_PORT}"


# ── Optional sidecar: telemetron ──────────────────────────────────────────────
# shellcheck source=../common-telemetron.sh
source "${SCRIPT_DIR}/../common-telemetron.sh"
install_telemetron openclaw
