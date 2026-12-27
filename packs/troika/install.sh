#!/usr/bin/env bash
# packs/troika/install.sh — Wire OpenClaw/Hermes + Claude Code + Codex CLI (all via Bedrock)
#
# Runs AFTER deps: bedrockify → <primary> → claude-code → codex-cli
# (bootstrap substitutes openclaw dep with selected primary; §12a.1)
#
# Responsibilities:
#   1. Validate and persist the daily-driver selection
#   2. Rewire Codex CLI → Bedrock (merge model_provider + model; preserve other keys per §12.7)
#   3. Export AWS_REGION in ~/.bashrc
#   4. Install the `agents` multi-harness helper to /usr/local/bin
#   5. Append auto-launch block to ~/.bashrc (idempotent, sentinel-guarded per §12.8)
#   6. Publish daily-driver to SSM for observability
#
# Idempotent: safe to re-run.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACKS_REL_DIR="${SCRIPT_DIR}/.."  # parent of all pack directories

# shellcheck source=../common.sh
source "${SCRIPT_DIR}/../common.sh"
# shellcheck source=../codex-cli/resources/codex-region.sh
source "${SCRIPT_DIR}/../codex-cli/resources/codex-region.sh"

# ── Constants ─────────────────────────────────────────────────────────────────
# §12.8: sentinel string used for idempotency guard on ~/.bashrc block
AUTOLAUNCH_SENTINEL="# --- troika-autolaunch ---"
AWS_REGION_SENTINEL="# --- troika-aws-region ---"
DAILY_DRIVER_FILE="${HOME}/.config/lowkey/daily-driver"

# ── Defaults (from pack config, then CLI overrides) ───────────────────────────
# pack_option_get: not given on this run → as on the last run (common.sh). The
# daily driver is in its own file, which `agents driver` changes too. On a box
# from before options were remembered, the region is the login shell's.
PACK_ARG_PRIMARY="$(pack_option_get troika primary "openclaw")"
PACK_ARG_DAILY_DRIVER="$(pack_config_get "daily-driver" "$(cat "${DAILY_DRIVER_FILE}" 2>/dev/null || true)")"   # empty → tracks primary
PACK_ARG_MODEL="$(pack_option_get troika model "us.anthropic.claude-sonnet-4-6")"
PACK_ARG_CODEX_MODEL="$(pack_option_get troika codex-model "openai.gpt-5.5")"
PACK_ARG_CODEX_REGION="$(pack_config_get "codex-region" "")"
PACK_ARG_REGION="$(pack_option_get troika region "${AWS_DEFAULT_REGION:-us-east-1}")"

# ── Help ──────────────────────────────────────────────────────────────────────
usage() {
  cat <<EOF
Usage: $(basename "$0") [OPTIONS]

Wire OpenClaw + Claude Code + Codex CLI on one instance via Amazon Bedrock (Troika harness).
Runs after deps: bedrockify → openclaw → claude-code → codex-cli.

Options:
  --primary <name>        OpenClaw-family first horse (openclaw | hermes; default: openclaw)
  --daily-driver <name>   Agent to auto-launch on SSM login (default: follows primary)
                          Valid: <primary> | claude-code | codex-cli | none
  --model <id>            Bedrock model for Claude-family agents (default: us.anthropic.claude-sonnet-4-6)
  --codex-model <id>      Bedrock Mantle model for Codex CLI    (default: openai.gpt-5.5)
  --codex-region <region> Region Codex calls its model in       (default: the machine's
                          region when it serves the model, else the nearest in the
                          same country or area that does)
  --region <region>       AWS region for Bedrock                (default: us-east-1)
  --help                  Show this help message

Examples:
  ./install.sh --daily-driver openclaw
  ./install.sh --daily-driver claude-code --region eu-west-1
  ./install.sh --daily-driver none        # disable auto-launch
EOF
}

# ── Arg parsing ───────────────────────────────────────────────────────────────
while [[ $# -gt 0 ]]; do
  case "$1" in
    --help|-h)       usage; exit 0 ;;
    --primary)       PACK_ARG_PRIMARY="$2";       shift 2 ;;
    --daily-driver)  PACK_ARG_DAILY_DRIVER="$2";  shift 2 ;;
    --model)         PACK_ARG_MODEL="$2";          shift 2 ;;
    --codex-model)   PACK_ARG_CODEX_MODEL="$2";   shift 2 ;;
    --codex-region)  PACK_ARG_CODEX_REGION="$2";  shift 2 ;;
    --region)        PACK_ARG_REGION="$2";         shift 2 ;;
    *)
      # Unknown args: warn but don't fail (may be passed by bootstrap for other packs)
      if [[ $# -gt 1 ]] && [[ "$2" != --* ]]; then
        shift 2
      else
        shift
      fi
      ;;
  esac
done

PRIMARY="${PACK_ARG_PRIMARY}"
MODEL="${PACK_ARG_MODEL}"
CODEX_MODEL="${PACK_ARG_CODEX_MODEL}"
REGION="${PACK_ARG_REGION}"

# Before anything is changed: where Codex reaches its model.
CODEX_CONFIG="${HOME}/.codex/config.toml"
codex_region_resolve "${CODEX_MODEL}" "${PACK_ARG_CODEX_REGION}" \
  "$(pack_option_remembered troika codex-region)" "${CODEX_CONFIG}" troika || exit 2

# §12b.1: Single source of truth — read PACK_TUI_COMMAND from each pack's shell-profile.
# VALID_DRIVERS, autolaunch case, and agents helper ALL derive from _read_tui_cmd().
_read_tui_cmd() {
  local profile="$1"
  [[ -f "$profile" ]] || { printf ''; return 0; }
  local line cmd
  line=$(grep -m1 '^PACK_TUI_COMMAND=' "$profile" 2>/dev/null || true)
  [[ -z "$line" ]] && { printf ''; return 0; }
  cmd="${line#PACK_TUI_COMMAND=}"
  cmd="${cmd#\"}"   # strip leading "
  cmd="${cmd%\"}"   # strip trailing "
  printf '%s' "${cmd}"
}

_PRIMARY_CMD="$(_read_tui_cmd "${PACKS_REL_DIR}/${PRIMARY}/resources/shell-profile.sh")"
_PRIMARY_CMD="${_PRIMARY_CMD:-${PRIMARY}}"
_CLAUDE_CMD="$(_read_tui_cmd "${PACKS_REL_DIR}/claude-code/resources/shell-profile.sh")"
_CLAUDE_CMD="${_CLAUDE_CMD:-claude}"
_CODEX_CMD="$(_read_tui_cmd "${PACKS_REL_DIR}/codex-cli/resources/shell-profile.sh")"
_CODEX_CMD="${_CODEX_CMD:-codex}"

_PRIMARY_BIN="${_PRIMARY_CMD%% *}"
_CLAUDE_BIN="${_CLAUDE_CMD%% *}"
_CODEX_BIN="${_CODEX_CMD%% *}"

# Derive VALID_DRIVERS from metadata — §12a.2, §12b.1 (no hardcoded openclaw)
VALID_DRIVERS=("${PRIMARY}" claude-code codex-cli none)

# DAILY_DRIVER: default tracks selected primary — §12a.2
DAILY_DRIVER="${PACK_ARG_DAILY_DRIVER:-${PRIMARY}}" 

pack_banner "troika"
log "primary=${PRIMARY} daily-driver=${DAILY_DRIVER} model=${MODEL} codex-model=${CODEX_MODEL} codex-region=${CODEX_REGION} region=${REGION}"

# ── Validate daily-driver ─────────────────────────────────────────────────────
step "Validating primary"
case "${PRIMARY}" in
  openclaw|hermes) ok "primary is valid: ${PRIMARY}" ;;
  *) fail "Invalid primary '${PRIMARY}'. Must be openclaw or hermes." ;;
esac

step "Validating daily-driver"

_valid_driver=0
for _v in "${VALID_DRIVERS[@]}"; do
  [[ "$DAILY_DRIVER" == "$_v" ]] && _valid_driver=1 && break
done

if [[ "$_valid_driver" -eq 0 ]]; then
  fail "Invalid daily-driver '${DAILY_DRIVER}'. Valid set for primary=${PRIMARY}: ${VALID_DRIVERS[*]}"
fi
ok "daily-driver is valid: ${DAILY_DRIVER} (primary=${PRIMARY})"

# ── Persist daily-driver ──────────────────────────────────────────────────────
step "Persisting daily-driver config"

mkdir -p "$(dirname "${DAILY_DRIVER_FILE}")"
printf '%s\n' "${DAILY_DRIVER}" > "${DAILY_DRIVER_FILE}"
chmod 644 "${DAILY_DRIVER_FILE}"
ok "daily-driver written to ${DAILY_DRIVER_FILE}"

# ── Rewire Codex CLI → Bedrock ────────────────────────────────────────────────
# §12.7: MERGE only model_provider + model keys; preserve approval_policy / sandbox_mode
# written by the codex-cli dep. Never replace the whole file.
step "Rewiring Codex CLI to Bedrock (merge model_provider + model)"

mkdir -p "$(dirname "${CODEX_CONFIG}")"

# The merge itself lives in the codex-cli pack so every pack that runs Codex
# on Bedrock shares one copy of it.
python3 "${SCRIPT_DIR}/../codex-cli/resources/bedrock-config.py" \
  "${CODEX_CONFIG}" "${CODEX_MODEL}" --owner troika --region "${CODEX_REGION}"

chmod 600 "${CODEX_CONFIG}"
ok "Codex Bedrock config merged: ${CODEX_CONFIG} (region ${CODEX_REGION})"
pack_options_save troika primary "${PRIMARY}" model "${MODEL}" codex-model "${CODEX_MODEL}" \
  codex-region "${CODEX_REGION_CHOSEN}" region "${REGION}"
codex_region_check "${CODEX_REGION}"

# ── Export AWS_REGION for Codex ───────────────────────────────────────────────
# For tools that read AWS_REGION and not AWS_DEFAULT_REGION. Codex does not need
# it: the region in its config.toml wins over the environment.
step "Ensuring AWS_REGION exported in .bashrc"

BASHRC="${HOME}/.bashrc"
# Sentinel-replace: remove stale block before writing fresh one (handles --region changes on re-run)
# Safety: only sed-delete if exactly 2 sentinel lines exist (complete block); single sentinel = corrupted, skip
if grep -qF "${AWS_REGION_SENTINEL}" "${BASHRC}" 2>/dev/null; then
  _sentinel_count=$(grep -cF "${AWS_REGION_SENTINEL}" "${BASHRC}" 2>/dev/null || true)
  if [[ "${_sentinel_count}" -ge 2 ]]; then
    sed -i "/${AWS_REGION_SENTINEL//\//\\/}/,/${AWS_REGION_SENTINEL//\//\\/}/d" "${BASHRC}"
  else
    warn "Incomplete AWS_REGION sentinel in ${BASHRC} (${_sentinel_count} line) — removing single line"
    sed -i "/${AWS_REGION_SENTINEL//\//\\/}/d" "${BASHRC}"
  fi
fi
printf '\n%s\n# Troika: for tools that read AWS_REGION, not AWS_DEFAULT_REGION\nexport AWS_REGION="%s"\n%s\n' \
  "${AWS_REGION_SENTINEL}" "${REGION}" "${AWS_REGION_SENTINEL}" >> "${BASHRC}"
ok "AWS_REGION=\"${REGION}\" written to ${BASHRC}"

# ── Install agents helper ─────────────────────────────────────────────────────
step "Installing agents helper"

AGENTS_BIN="/usr/local/bin/agents"
AGENTS_TMP="$(mktemp)"
# Ensure temp file is cleaned up even on error
# shellcheck disable=SC2064
trap "rm -f '${AGENTS_TMP}'" EXIT

cat > "${AGENTS_TMP}" <<AGENTS_SCRIPT
#!/usr/bin/env bash
# shellcheck disable=SC2086  # intentional unquoted expansion of metadata vars in generated script
# agents — Troika multi-harness helper
# Generated by packs/troika/install.sh (primary=${PRIMARY}) — do not edit manually.
set -euo pipefail

DAILY_DRIVER_FILE="\${HOME}/.config/lowkey/daily-driver"
# VALID_DRIVERS derives from primary selected at install time (§12b.1, §12a.2).
VALID_DRIVERS=(${PRIMARY} claude-code codex-cli none)

_valid_driver() {
  local d="\$1"
  for v in "\${VALID_DRIVERS[@]}"; do
    [[ "\$d" == "\$v" ]] && return 0
  done
  return 1
}

case "\${1:-}" in
  driver)
    new_driver="\${2:-}"
    if [[ -z "\$new_driver" ]]; then
      echo "Usage: agents driver <${PRIMARY}|claude-code|codex-cli|none>" >&2
      exit 1
    fi
    if ! _valid_driver "\$new_driver"; then
      echo "Unknown driver: \${new_driver} (valid: ${PRIMARY} | claude-code | codex-cli | none)" >&2
      exit 1
    fi
    mkdir -p "\$(dirname "\${DAILY_DRIVER_FILE}")"
    printf '%s\n' "\${new_driver}" > "\${DAILY_DRIVER_FILE}"
    echo "Daily driver set to: \${new_driver}"
    ;;

  review)
    echo "agents review: not yet implemented (stretch goal — Phase 2+)" >&2
    exit 1
    ;;

  ""|status)
    dd="(none)"
    [[ -f "\${DAILY_DRIVER_FILE}" ]] && dd="\$(cat "\${DAILY_DRIVER_FILE}")"
    printf "\n=== Troika — Agent Status ===\n\n"
    for _bin in "${_PRIMARY_BIN}" "${_CLAUDE_BIN}" "${_CODEX_BIN}"; do
      if command -v "\${_bin}" &>/dev/null; then
        _ver="\$("\${_bin}" --version 2>/dev/null | head -1 || echo unknown)"
        printf "  \033[0;32m✓\033[0m %-12s %s\n" "\${_bin}:" "\${_ver}"
      else
        printf "  \033[0;31m✗\033[0m %-12s not found\n" "\${_bin}:"
      fi
    done
    unset _bin _ver
    printf "\n  Daily driver:  %s\n\n" "\${dd}"
    printf "  agents driver <name>  → switch daily driver\n"
    printf "  LOKI_NO_TUI=1         → suppress auto-launch for this session\n\n"
    ;;

  *)
    printf 'Usage: agents [status | driver <name>]\n\n'
    printf '  status              Show installed agents and current daily driver\n'
    printf '  driver <name>       Set daily driver (%s | claude-code | codex-cli | none)\n\n' "${PRIMARY}"
    printf 'Daily driver values:\n'
    printf '  %-20s Auto-launch: %s\n' "${PRIMARY}" "${_PRIMARY_CMD}"
    printf '  %-20s Auto-launch: %s\n' "claude-code" "${_CLAUDE_CMD}"
    printf '  %-20s Auto-launch: %s\n' "codex-cli"   "${_CODEX_CMD}"
    printf '  %-20s Disable auto-launch\n' "none"
    printf '\nEscape hatches:\n'
    printf '  agents driver none  Disable auto-launch permanently\n'
    printf '  LOKI_NO_TUI=1       Disable auto-launch for this session\n\n'
    exit 1
    ;;
esac
AGENTS_SCRIPT

if [[ -w "$(dirname "${AGENTS_BIN}")" ]]; then
  cp "${AGENTS_TMP}" "${AGENTS_BIN}"
  chmod 755 "${AGENTS_BIN}"
  ok "agents helper installed: ${AGENTS_BIN}"
elif sudo -n true 2>/dev/null; then
  sudo cp "${AGENTS_TMP}" "${AGENTS_BIN}"
  sudo chmod 755 "${AGENTS_BIN}"
  ok "agents helper installed (sudo): ${AGENTS_BIN}"
else
  warn "Cannot write to $(dirname "${AGENTS_BIN}") — falling back to ~/.local/bin/agents"
  AGENTS_BIN="${HOME}/.local/bin/agents"
  mkdir -p "$(dirname "${AGENTS_BIN}")"
  cp "${AGENTS_TMP}" "${AGENTS_BIN}"
  chmod 755 "${AGENTS_BIN}"
  ok "agents helper installed: ${AGENTS_BIN}"
fi
rm -f "${AGENTS_TMP}"
trap - EXIT

# ── Append auto-launch block to .bashrc (idempotent) ─────────────────────────
# §12.8: sentinel-replacement idempotency — grep guard prevents double-append.
# Safety: [[ -t 0 ]] + interactive guard prevents firing on non-tty SSM sessions,
#         port-forwarding, scp-over-ssm, or aws ssm send-command invocations.
# Escape hatches: Ctrl+C during grace period; LOKI_NO_TUI=1; agents driver none.
step "Appending auto-launch block to .bashrc"

BASHRC="${HOME}/.bashrc"

# Sentinel-replace: remove stale block before writing fresh one (handles re-runs with different --primary)
# Safety: only sed range-delete if exactly 2 sentinel lines exist (complete block); single = corrupted
if grep -qF "${AUTOLAUNCH_SENTINEL}" "${BASHRC}" 2>/dev/null; then
  _sentinel_count=$(grep -cF "${AUTOLAUNCH_SENTINEL}" "${BASHRC}" 2>/dev/null || true)
  if [[ "${_sentinel_count}" -ge 2 ]]; then
    sed -i "/${AUTOLAUNCH_SENTINEL//\//\\/}/,/${AUTOLAUNCH_SENTINEL//\//\\/}/d" "${BASHRC}"
    log "Removed stale auto-launch block from ${BASHRC} (will rewrite)"
  else
    warn "Incomplete autolaunch sentinel in ${BASHRC} (${_sentinel_count} line) — removing single line"
    sed -i "/${AUTOLAUNCH_SENTINEL//\//\\/}/d" "${BASHRC}"
  fi
fi

# Write fresh autolaunch block
# Note: variable references inside the AUTOLAUNCH heredoc are escaped (\$)
# so they expand at runtime (when .bashrc is sourced), not at install time.
cat >> "${BASHRC}" <<AUTOLAUNCH

${AUTOLAUNCH_SENTINEL}
# Troika daily-driver auto-launch
# Managed by packs/troika/install.sh (primary=${PRIMARY}) — do not edit manually.
# To disable: agents driver none   OR   export LOKI_NO_TUI=1
if [[ \$- == *i* ]] && [[ -t 0 ]] && [[ -z "\${LOKI_TUI_LAUNCHED:-}" ]] \\
   && [[ -z "\${LOKI_NO_TUI:-}" ]] && [[ -f ~/.config/lowkey/daily-driver ]]; then
  export LOKI_TUI_LAUNCHED=1
  _dd=\$(<~/.config/lowkey/daily-driver)
  echo "Launching \${_dd} (daily driver) — Ctrl+C to skip, LOKI_NO_TUI=1 to disable"
  sleep 2   # grace period to Ctrl+C
  # SC2086: command vars intentionally unquoted — multi-word cmds (e.g. "openclaw tui")
  # shellcheck disable=SC2086
  case "\$_dd" in
    ${PRIMARY})    ${_PRIMARY_CMD} ;;
    claude-code)   ${_CLAUDE_CMD} ;;
    codex-cli)     ${_CODEX_CMD} ;;
    none)          : ;;
  esac
  unset _dd
fi
${AUTOLAUNCH_SENTINEL}
AUTOLAUNCH
ok "Auto-launch block written to ${BASHRC}"

# §12a.6: Only reference/enable openclaw-gateway when primary=openclaw
if [[ "${PRIMARY}" == "openclaw" ]]; then
  if systemctl --user is-enabled openclaw-gateway.service >/dev/null 2>&1; then
    ok "openclaw-gateway service is enabled (primary=openclaw)"
  else
    warn "openclaw-gateway service not found (primary=openclaw)"
  fi
fi

# ── Write SSM parameter for observability ────────────────────────────────────
step "Writing SSM parameter /loki/daily-driver"

aws ssm put-parameter \
  --name "/loki/daily-driver" \
  --value "${DAILY_DRIVER}" \
  --type String \
  --overwrite \
  --region "${REGION}" \
  >/dev/null 2>&1 \
  && ok "SSM parameter /loki/daily-driver = ${DAILY_DRIVER}" \
  || warn "SSM parameter write failed (non-fatal — check IAM role)"

# ── Done ──────────────────────────────────────────────────────────────────────
write_done_marker "troika"
printf "\n[PACK:troika] INSTALLED — daily driver: %s\n" "${DAILY_DRIVER}"
printf "  %-12s %s\n" "${PRIMARY}:" "${_PRIMARY_CMD}"
printf "  %-12s %s\n" "claude-code:" "${_CLAUDE_CMD}"
printf "  %-12s %s\n" "codex-cli:" "${_CODEX_CMD}"
printf "  switch:      agents driver <name>\n\n"
