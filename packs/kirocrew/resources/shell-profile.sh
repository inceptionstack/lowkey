# shellcheck shell=bash
# KiroCrew shell profile — sourced by bootstrap for .bashrc and /etc/profile.d
# Defines aliases and a welcome banner for the kirocrew pack.
#
# Auth-mode-aware (checks ~/.kiro/env like kiro-cli pack):
#   - If ~/.kiro/env exists → headless mode is configured; banner reflects that.
#   - If the pack moved the box to Claude Code or Codex (its harness marker,
#     see harness.sh) → chats do not use a Kiro sign-in: no sign-in reminder.
#   - Otherwise            → show the interactive-login reminder.

PACK_TUI_COMMAND="kirocrew gateway"

PACK_ALIASES='
alias kiro-login="kirocrew kas login"
alias crew="kirocrew"
alias crew-gw="kirocrew gateway"
alias crew-doctor="kirocrew doctor"
alias crew-setup="kirocrew setup"
'

PACK_BANNER_NAME="KiroCrew Agent Environment"
PACK_BANNER_EMOJI="🚀"
PACK_BANNER_COMMANDS='
  kirocrew gateway                 → Start crew gateway (http://localhost:5476)
  kirocrew doctor                  → Verify setup (engine, sign-in, MCP, embeddings)
  kirocrew setup                   → Interactive config wizard
  kirocrew token --ttl 2h          → Generate dashboard login token
  kirocrew kas login               → Sign in to Kiro (default harness)
  gh auth login                    → Sign in the GitHub CLI (installed, not signed in)
'

# Interactive-shell helper: source ~/.kiro/env for KIRO_API_KEY if present.
# Also ensure KIRO_API_KEY is sourced in case .bash_profile isn't executed
# (e.g. SSM sessions may skip login shells on some configs).
if [[ $- == *i* ]] && command -v kirocrew &>/dev/null; then
  if [[ -f "${HOME}/.kiro/env" ]]; then
    # shellcheck disable=SC1091
    source "${HOME}/.kiro/env" 2>/dev/null || true
  elif [[ -z "${KIRO_API_KEY:-}" ]] \
    && ! grep -qxE 'claude-code|codex-cli' "${KIROCREW_HOME:-${HOME}/.kiro/crew}/.lowkey-harness" 2>/dev/null; then
    printf '\n\033[0;33m⚠  KiroCrew: the first chat needs a Kiro sign-in: "kirocrew kas login". Check: "kirocrew kas whoami". (A kiro-cli sign-in does not count.)\033[0m\n\n'
  fi
fi
