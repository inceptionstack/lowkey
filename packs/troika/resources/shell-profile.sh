# shellcheck shell=bash
# Troika shell profile — sourced by bootstrap for .bashrc and /etc/profile.d
# Covers all three harnesses: OpenClaw, Claude Code, Codex CLI
# shellcheck disable=SC2034  # Variables are exported/used by the bootstrap dispatcher
# NOTE: PACK_TUI_COMMAND intentionally set to "bash --login" because troika's
# .bashrc autolaunch block handles daily-driver dispatch dynamically.
# Using a hardcoded binary here would break --primary hermes (openclaw not installed)
# or --daily-driver codex-cli (wrong binary in SSM session document).
PACK_TUI_COMMAND="bash --login"

PACK_ALIASES='
alias loki="openclaw"
alias lt="openclaw tui"
alias cc="claude"
alias cx="codex"
'

PACK_BANNER_NAME="Troika Agent Environment"
PACK_BANNER_EMOJI="🔱"
PACK_BANNER_COMMANDS='
  openclaw tui          → Launch OpenClaw TUI (if OpenClaw is the primary)
  hermes                → Launch Hermes (if Hermes is the primary)
  claude                → Launch Claude Code
  codex                 → Launch Codex CLI
  agents                → Show all agent status + daily driver
  agents driver <name>  → Switch daily driver (openclaw or hermes|claude-code|codex-cli|none)
'
