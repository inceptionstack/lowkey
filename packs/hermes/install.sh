#!/usr/bin/env bash
# packs/hermes/install.sh — Install Hermes Agent with native Bedrock support
#
# Usage:
#   ./install.sh [--region us-east-1] [--hermes-model us.anthropic.claude-sonnet-4-6]
#
# Assumes:
#   - Python 3.11+ available
#   - IAM role with bedrock:InvokeModel + bedrock:InvokeModelWithResponseStream
#
# Idempotent: safe to re-run.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=../common.sh
source "${SCRIPT_DIR}/../common.sh"

# ── Defaults ──────────────────────────────────────────────────────────────────
# pack_option_get: not given on this run → as on the last run (common.sh). On a
# box from before options were remembered: the model in Hermes' own config.
PACK_ARG_REGION="$(pack_config_get region "")"   # empty → pack_region
PACK_ARG_MODEL="$(pack_option_get hermes hermes_model "$(sed -n 's/^  default: *"\{0,1\}\([^" ]*\).*/\1/p' "${HOME}/.hermes/config.yaml" 2>/dev/null | head -1 || true)")"

# ── Help ──────────────────────────────────────────────────────────────────────
usage() {
  cat <<EOF
Usage: $(basename "$0") [OPTIONS]

Install Hermes Agent with native Amazon Bedrock support (Converse API).

Options:
  --region           AWS region for Bedrock         (default: this box's region)
  --hermes-model     Bedrock inference profile ID   (default: us.anthropic.claude-sonnet-4-6)
  --help             Show this help message

Examples:
  ./install.sh --region us-east-1
  ./install.sh --hermes-model us.anthropic.claude-sonnet-4-6 --region us-west-2
EOF
}

# ── Arg parsing ───────────────────────────────────────────────────────────────
while [[ $# -gt 0 ]]; do
  case "$1" in
    --help|-h)          usage; exit 0 ;;
    --region)           PACK_ARG_REGION="$2";  shift 2 ;;
    --hermes-model)     PACK_ARG_MODEL="$2";   shift 2 ;;
    --model)            [[ $# -gt 1 ]] && shift 2 || shift ;;  # Ignore generic --model
    *) [[ $# -gt 1 ]] && [[ "$2" != --* ]] && shift 2 || shift ;;
  esac
done

REGION="$(pack_region hermes "${PACK_ARG_REGION}")"
PACK_ARG_MODEL="${PACK_ARG_MODEL:-us.anthropic.claude-sonnet-4-6}"
MODEL="$(pack_model_in_region "${PACK_ARG_MODEL}" "${REGION}")"

pack_banner "hermes"
log "region=${REGION} model=${MODEL}"

# ── Prerequisites ─────────────────────────────────────────────────────────────
step "Checking prerequisites"
require_cmd curl

# ── Install Hermes ─────────────────────────────────────────────────────────────
# Pin to tested version for reproducibility — update deliberately
HERMES_VERSION="v1.1.1"
# The commit the release tag points at (not the tag object's own id: a raw
# file URL answers 404 for that).
HERMES_COMMIT="4f19896848cf7d09d934ec99c12f1c2e6c7de6ec"

step "Installing Hermes Agent ${HERMES_VERSION}"

if command -v hermes &>/dev/null; then
  HERMES_EXISTING="$(hermes --version 2>/dev/null | head -1 || echo unknown)"
  log "hermes already installed (${HERMES_EXISTING}) — upgrading to ${HERMES_VERSION}"
fi

# An older pack made a shallow clone. The installer looks for the pinned commit
# in the history of main and stops when it is not there, so fetch the history.
HERMES_SRC="${HOME}/.hermes/hermes-agent"
if [[ "$(git -C "${HERMES_SRC}" rev-parse --is-shallow-repository 2>/dev/null)" == "true" ]]; then
  log "Fetching the Hermes history (the existing copy is shallow)"
  # An old Hermes that exits during its own update check leaves this lock behind.
  pgrep -u "$(id -u)" -x git >/dev/null || rm -f "${HERMES_SRC}/.git/shallow.lock"
  git -C "${HERMES_SRC}" fetch --quiet --unshallow --filter=blob:none origin main \
    || fail "could not fetch the Hermes history into ${HERMES_SRC}"
fi

# The installer script comes from the same commit as the code it installs.
# Upstream's newest script expects files the pinned tree does not have
# ("No module named 'pm'"), so a script from main breaks the pinned install.
curl -fsSL "https://raw.githubusercontent.com/NousResearch/hermes-agent/${HERMES_COMMIT}/scripts/install.sh" \
  | bash -s -- --skip-setup --commit "${HERMES_COMMIT}"

# Add local bin to PATH for current session
export PATH="${HOME}/.local/bin:${HOME}/.hermes/bin:$PATH"

if ! command -v hermes &>/dev/null; then
  fail "hermes command not found after install. Check PATH or install output."
fi

HERMES_VERSION="$(hermes --version 2>/dev/null | head -1 || echo unknown)"
ok "Hermes installed: ${HERMES_VERSION}"

# ── Configure Hermes ──────────────────────────────────────────────────────────
step "Configuring Hermes for native Bedrock"

mkdir -p "${HOME}/.hermes"

# Write config from template
CONFIG_TPL="${SCRIPT_DIR}/resources/hermes-config.yaml.tpl"
if [[ ! -f "${CONFIG_TPL}" ]]; then
  fail "Config template not found at ${CONFIG_TPL}"
fi

export MODEL REGION
envsubst < "${CONFIG_TPL}" > "${HOME}/.hermes/config.yaml"
ok "Hermes config written: ${HOME}/.hermes/config.yaml"

# Write env file from template
ENV_TPL="${SCRIPT_DIR}/resources/hermes-env.tpl"
if [[ ! -f "${ENV_TPL}" ]]; then
  fail "Env template not found at ${ENV_TPL}"
fi

envsubst < "${ENV_TPL}" > "${HOME}/.hermes/.env"
chmod 600 "${HOME}/.hermes/.env" "${HOME}/.hermes/config.yaml"
ok "Hermes env written: ${HOME}/.hermes/.env"

# ── Verify end-to-end ─────────────────────────────────────────────────────────
step "End-to-end verification"

# The first Bedrock call also installs boto3 into Hermes' own environment.
log "Testing native Bedrock via hermes..."
REPLY="$(timeout 180 hermes -z "Say OK in exactly 2 words." 2>&1)" || true

if [[ -n "${REPLY}" && "${REPLY}" != *"error"* && "${REPLY}" != *"Error"* ]]; then
  ok "Bedrock working — model replied: ${REPLY}"
else
  warn "Bedrock test inconclusive (IAM role may lack permissions). Response: ${REPLY}"
fi

# ── Install skills ────────────────────────────────────────────────────────────
PACK_SKILLS_DIR="${HOME}/.hermes/skills"
if ensure_skills_clone "${PACK_SKILLS_DIR}"; then
  ok "loki-skills installed to ${PACK_SKILLS_DIR}"
else
  warn "loki-skills clone failed (optional)"
fi
install_aws_toolkit_skills "${PACK_SKILLS_DIR}"

# ── Done ──────────────────────────────────────────────────────────────────────
pack_options_save hermes region "${REGION}" hermes_model "${PACK_ARG_MODEL}"
write_done_marker "hermes"
printf "\n[PACK:hermes] INSTALLED — hermes CLI ready (model: %s, provider: bedrock, region: %s)\n" \
  "${MODEL}" "${REGION}"
