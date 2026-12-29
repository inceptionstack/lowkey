#!/usr/bin/env bash
# packs/bedrockify/install.sh — Install bedrockify as a systemd daemon
#
# Usage:
#   ./install.sh [--region us-east-1] [--port 8090] [--model <id>] [--embed-model <id>]
#
# Assumes:
#   - bedrockify binary already installed (npm install -g bedrockify or via mise)
#   - systemd available
#   - IAM role with bedrock:InvokeModel permissions
#
# Idempotent: safe to re-run. Restarts service if already installed.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=../common.sh
source "${SCRIPT_DIR}/../common.sh"

# ── Defaults ──────────────────────────────────────────────────────────────────
# Defaults from config file (written by bootstrap dispatcher), then CLI overrides
# pack_option_get: not given on this run → as on the last run (common.sh). On a
# box from before options were remembered: as in the service unit, but not its
# region. A re-run could have moved that to us-east-1.
unit_option() { sed -n "s/^ExecStart=.* --$1 \([^ ]*\).*/\1/p" /etc/systemd/system/bedrockify.service 2>/dev/null || true; }
PACK_ARG_REGION="$(pack_config_get region "")"   # empty → pack_region
PACK_ARG_PORT="$(pack_option_get bedrockify bedrockify_port "$(unit_option port)")"
PACK_ARG_MODEL="$(pack_option_get bedrockify model "$(unit_option model)")"
PACK_ARG_EMBED_MODEL="$(pack_option_get bedrockify embed_model "$(unit_option embed-model)")"

# ── Help ──────────────────────────────────────────────────────────────────────
usage() {
  cat <<EOF
Usage: $(basename "$0") [OPTIONS]

Install bedrockify as a systemd daemon (OpenAI-compatible Bedrock proxy).

Options:
  --region       AWS region for Bedrock           (default: this box's region)
  --port         Port to listen on                (default: 8090)
  --model        Default Bedrock chat model       (default: us.anthropic.claude-sonnet-4-6)
  --embed-model  Default Bedrock embedding model  (default: amazon.titan-embed-text-v2:0)
  --help         Show this help message

Examples:
  ./install.sh --region us-east-1 --port 8090
  ./install.sh --region eu-west-1 --model us.anthropic.claude-sonnet-4-6
EOF
}

# ── Arg parsing ───────────────────────────────────────────────────────────────
while [[ $# -gt 0 ]]; do
  case "$1" in
    --help|-h) usage; exit 0 ;;
    --region)      PACK_ARG_REGION="$2";      shift 2 ;;
    --port)        PACK_ARG_PORT="$2";        shift 2 ;;
    --model)       PACK_ARG_MODEL="$2";       shift 2 ;;
    --embed-model) PACK_ARG_EMBED_MODEL="$2"; shift 2 ;;
    *) [[ $# -gt 1 ]] && [[ "$2" != --* ]] && shift 2 || shift ;;
  esac
done

REGION="$(pack_region bedrockify "${PACK_ARG_REGION}")"
PORT="${PACK_ARG_PORT:-8090}"
MODEL="${PACK_ARG_MODEL:-us.anthropic.claude-sonnet-4-6}"
# Bedrock refuses a "us." model outside the US. The same model as "global." works there.
if [[ "${REGION}" != us-* && "${MODEL}" == us.anthropic.* ]]; then
  log "${MODEL} is not served in ${REGION}: using global.${MODEL#us.}"
  MODEL="global.${MODEL#us.}"
fi
EMBED_MODEL="${PACK_ARG_EMBED_MODEL:-amazon.titan-embed-text-v2:0}"

pack_banner "bedrockify"
log "region=${REGION} port=${PORT} model=${MODEL}"

# ── Prerequisites ─────────────────────────────────────────────────────────────
step "Checking prerequisites"
require_cmd curl

# ── Install bedrockify binary ──────────────────────────────────────────────────
step "Installing bedrockify binary"

if command -v bedrockify &>/dev/null; then
  BEDROCKIFY_EXISTING="$(bedrockify --version 2>/dev/null || echo unknown)"
  log "bedrockify already installed (${BEDROCKIFY_EXISTING}) — updating"
fi

# Pin to tested version — update deliberately. The hashes are from the
# release's checksums.txt: update them together with the version.
BEDROCKIFY_PIN="v0.4.0"
case "$(uname -m)" in
  aarch64|arm64) _arch="arm64"; _sha="93a966f7d069a43825132c985333ea365c0f0266f38641d819663690fc204ff9" ;;
  x86_64|amd64)  _arch="amd64"; _sha="3bc282aba56f8d2181339607c7ade200774052efd9ef99386869a617f5dc3579" ;;
  *) fail "No bedrockify binary for $(uname -m)" ;;
esac
_tmp="$(mktemp)"
download_verified "https://github.com/inceptionstack/bedrockify/releases/download/${BEDROCKIFY_PIN}/bedrockify-linux-${_arch}" "${_sha}" "${_tmp}" \
  || fail "bedrockify ${BEDROCKIFY_PIN} could not be downloaded and checked"
sudo install -m 0755 "${_tmp}" /usr/local/bin/bedrockify
rm -f "${_tmp}"

# Ensure binary is on PATH
if ! command -v bedrockify &>/dev/null; then
  if [[ -x /usr/local/bin/bedrockify ]]; then
    export PATH="/usr/local/bin:$PATH"
  else
    fail "bedrockify binary not found after install"
  fi
fi

BEDROCKIFY_VERSION="$(bedrockify --version 2>/dev/null || echo unknown)"
ok "bedrockify installed: ${BEDROCKIFY_VERSION}"

# ── Install daemon ─────────────────────────────────────────────────────────────
step "Installing bedrockify daemon"

# Stop existing service if running (idempotent)
if sudo systemctl is-active bedrockify &>/dev/null; then
  log "Stopping existing bedrockify service..."
  sudo systemctl stop bedrockify
fi

# The options go before the command: bedrockify reads none that stand after it
# and then takes its own defaults, us-east-1 among them.
sudo bedrockify \
  --region   "${REGION}"      \
  --model    "${MODEL}"       \
  --embed-model "${EMBED_MODEL}" \
  --port     "${PORT}" install-daemon

ok "Daemon installed"

# ── Enable and start ──────────────────────────────────────────────────────────
step "Enabling and starting service"

sudo systemctl daemon-reload
sudo systemctl enable bedrockify
sudo systemctl start bedrockify

# Wait for readiness (up to 15s)
log "Waiting for bedrockify to be ready..."
for _i in $(seq 1 15); do
  if curl -sf "http://127.0.0.1:${PORT}/" >/dev/null 2>&1; then
    break
  fi
  sleep 1
done

# ── Health check ──────────────────────────────────────────────────────────────
step "Health check"

HEALTH=$(curl -sf "http://127.0.0.1:${PORT}/" 2>&1) || true
if printf '%s' "${HEALTH}" | grep -q '"status":"ok"'; then
  ok "bedrockify is healthy on port ${PORT}"
else
  fail "bedrockify health check failed. Run: sudo journalctl -u bedrockify -n 50"
fi

# ── Done ──────────────────────────────────────────────────────────────────────
pack_options_save bedrockify region "${REGION}" bedrockify_port "${PORT}" model "${MODEL}" embed_model "${EMBED_MODEL}"
write_done_marker "bedrockify"
printf "\n[PACK:bedrockify] INSTALLED — http://127.0.0.1:%s (systemd: bedrockify)\n" "${PORT}"
