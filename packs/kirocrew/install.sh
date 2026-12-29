#!/usr/bin/env bash
# packs/kirocrew/install.sh — Install the KiroCrew multi-agent gateway
#
# Usage:
#   ./install.sh [--region us-east-1]
#                [--from-secret SECRET_ID_OR_ARN]
#                [--channel stable|nightly|insider]
#                [--kirocrew-version X.Y.Z]
#                [--extras aws,voice]
#                [--gateway-port 5476]
#                [--start-gateway true|false]
#                [--kirocrew-home /path/to/home]
#                [--harness kiro-cli|claude-code|codex-cli]
#                [--harness-access bedrock|login]
#                [--harness-model MODEL_ID]
#
# Two-phase pack:
#   Phase 1: The box's tools: uv, the AWS MCP proxy, skills, Playwright
#   Phase 2: The KiroCrew gateway and its own Kiro engine. Kiro CLI is not
#            installed: since 0.17 Kiro Crew does not use it. A copy already on
#            the box is left alone.
#   Optional: --harness makes new chats start on Claude Code or Codex instead
#             (see harness.sh). With no --harness nothing changes.
#   Also:     the GitHub CLI (gh), installed but not signed in (see gh.sh).
#
# Idempotent: safe to re-run. A re-run with no options keeps what the box was
# installed with (harness, model, region, ...): see options.sh.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=../common.sh
source "${SCRIPT_DIR}/../common.sh"
# shellcheck source=harness.sh
source "${SCRIPT_DIR}/harness.sh"
# shellcheck source=gh.sh
source "${SCRIPT_DIR}/gh.sh"
# shellcheck source=options.sh
source "${SCRIPT_DIR}/options.sh"

# ── Options given on this run ─────────────────────────────────────────────────
# From PACK_CONFIG here, then from the command line below. An option still
# empty after both is filled by kirocrew_options_resolve (options.sh): from the
# last run, else from the box, else the default shown in --help.
PACK_ARG_REGION="$(pack_config_get region "")"
PACK_ARG_FROM_SECRET="$(pack_config_get from-secret "")"
PACK_ARG_API_KEY="$(pack_config_get kiro-api-key "")"
PACK_ARG_CHANNEL="$(pack_config_get channel "")"
PACK_ARG_KIROCREW_VERSION="$(pack_config_get kirocrew-version "")"
PACK_ARG_EXTRAS="$(pack_config_get extras "")"
PACK_ARG_GATEWAY_PORT="$(pack_config_get gateway-port "")"
PACK_ARG_START_GATEWAY="$(pack_config_get start-gateway "")"
PACK_ARG_KIROCREW_HOME="$(pack_config_get kirocrew-home "")"
PACK_ARG_PROFILE="$(pack_config_get profile "")"
PACK_ARG_TG_BOT_TOKEN="$(pack_config_get telegram-bot-token "")"
PACK_ARG_TG_USER_ID="$(pack_config_get telegram-user-id "")"
# Code harness (empty = not chosen: the box keeps the harness it has; a new
# box starts on the Kiro agent)
PACK_ARG_HARNESS="$(pack_config_get harness "")"
PACK_ARG_HARNESS_ACCESS="$(pack_config_get harness-access "")"
PACK_ARG_HARNESS_MODEL="$(pack_config_get harness-model "")"
PACK_ARG_CODEX_REGION="$(pack_config_get codex-region "")"

# ── Help ──────────────────────────────────────────────────────────────────────
usage() {
  cat <<EOF
Usage: $(basename "$0") [OPTIONS]

Install the KiroCrew multi-agent gateway with its own Kiro engine.

Kiro CLI is not installed: Kiro Crew does not use it. Sign in to Kiro with
'kirocrew kas login' on the instance, or in the dashboard (Settings > Kiro
account). A kiro-cli sign-in does not count.
Also installs the GitHub CLI (gh). It is not signed in: run 'gh auth login'.

Options:
  --region             AWS region (informational only)              [default: this box's region]
  --from-secret        Secrets Manager id/arn for Kiro API key      [default: ""]
  --channel            KiroCrew release channel                     [default: stable]
                       (stable | nightly | insider)
  --kirocrew-version   Pin KiroCrew version                         [default: ${KIROCREW_VERSION_DEFAULT}]
                       Channel and version BOTH form the download path
                       (cli/<channel>/<version>/cli-manifest.json), so they
                       must be compatible. This is the published ARTIFACT
                       version, verified independently of the GitHub tag.
                       Before changing either value, confirm that the lane's
                       feed/<channel>/latest-cli.json, manifest, and wheel all
                       publish the exact version.
  --extras             Comma-separated pip extras (aws,voice)       [default: aws,voice]
  --gateway-port       KiroCrew gateway port                        [default: 5476]
  --start-gateway      Enable systemd service (true|false)          [default: true]
  --kirocrew-home      Override data home (KIROCREW_HOME)            [default: ~/.kiro/crew]
  --harness            Code harness new chats start on              [default: kiro-cli]
                       (kiro-cli | claude-code | codex-cli)
                       kiro-cli is Kiro Crew's own Kiro agent; the name is
                       kept from the versions that ran Kiro CLI.
                       claude-code and codex-cli are Experimental in Kiro Crew.
                       The pack installs the CLI and its ACP adapter and sets
                       agent.acp_backend. codex-cli keeps Kiro Crew's sandbox
                       on (Kiro Crew refuses Codex with the sandbox off).
  --harness-access     Model access for claude-code / codex-cli     [default: bedrock]
                       (bedrock | login)
                       bedrock: Amazon Bedrock through the instance's IAM
                                role. No key is stored anywhere.
                       login:   nothing is configured; sign in on the instance
                                after install ('claude' then /login, or
                                'codex login').
  --harness-model      Default model of the first agent (agent.model)
                       [default: claude-code+bedrock us.anthropic.claude-sonnet-5-5,
                        codex-cli+bedrock openai.gpt-6.2-sol, codex-cli+login gpt-5.4,
                        otherwise the harness's own default]
  --codex-region       codex-cli on bedrock: the region Codex calls its model
                       in. [default: this machine's region when it serves the
                       model, else the nearest one in the same country or area;
                       the pack stops when only another area serves it]
  --help               Show this help message

Run again with no options, the pack keeps what the box was installed with
(region, harness, access, model, ...). An option given on the run wins:
--harness kiro-cli moves a Claude Code or Codex box back to the Kiro agent.

Post-install:
  kirocrew kas login   Sign in to Kiro (default harness, no API key)
  kirocrew doctor      Verify engine, sign-in, MCP, embeddings
  kirocrew gateway     Start manually (if --start-gateway=false)
  http://<host>:5476   Web dashboard (if gateway running)

Examples:
  ./install.sh --from-secret faststart/kiro-api-key
  ./install.sh --channel nightly --kirocrew-version <version-on-nightly>
  ./install.sh --start-gateway false
  ./install.sh --harness claude-code
  ./install.sh --harness codex-cli --harness-model openai.gpt-6.3-astra --codex-region us-east-1
EOF
}

# ── Arg parsing ───────────────────────────────────────────────────────────────
while [[ $# -gt 0 ]]; do
  case "$1" in
    --help|-h)
      usage; exit 0 ;;
    --region)
      [[ $# -ge 2 && "$2" != -* ]] || { echo "error: --region requires a value" >&2; exit 2; }
      PACK_ARG_REGION="$2"; shift 2 ;;
    --kiro-api-key)
      # Hidden legacy flag — accepted but discouraged (argv-leak risk).
      [[ $# -ge 2 ]] || { echo "error: --kiro-api-key requires a value" >&2; exit 2; }
      case "$2" in -*) echo "error: --kiro-api-key value must not start with '-'" >&2; exit 2 ;; esac
      PACK_ARG_API_KEY="$2"; shift 2 ;;
    --from-secret)
      [[ $# -ge 2 && "$2" != -* ]] || { echo "error: --from-secret requires a value" >&2; exit 2; }
      PACK_ARG_FROM_SECRET="$2"; shift 2 ;;
    --channel)
      [[ $# -ge 2 && "$2" != -* ]] || { echo "error: --channel requires a value" >&2; exit 2; }
      PACK_ARG_CHANNEL="$2"; shift 2 ;;
    --kirocrew-version)
      [[ $# -ge 2 && "$2" != -* ]] || { echo "error: --kirocrew-version requires a value" >&2; exit 2; }
      PACK_ARG_KIROCREW_VERSION="$2"; shift 2 ;;
    --extras)
      [[ $# -ge 2 && "$2" != -* ]] || { echo "error: --extras requires a value" >&2; exit 2; }
      PACK_ARG_EXTRAS="$2"; shift 2 ;;
    --gateway-port)
      [[ $# -ge 2 && "$2" != -* ]] || { echo "error: --gateway-port requires a value" >&2; exit 2; }
      if ! [[ "$2" =~ ^[0-9]+$ ]] || (( $2 < 1 || $2 > 65535 )); then
        echo "error: --gateway-port must be 1-65535 (got: $2)" >&2; exit 2
      fi
      PACK_ARG_GATEWAY_PORT="$2"; shift 2 ;;
    --start-gateway)
      [[ $# -ge 2 && "$2" != -* ]] || { echo "error: --start-gateway requires a value" >&2; exit 2; }
      case "$2" in
        true|false) ;;
        *) echo "error: --start-gateway must be true or false (got: $2)" >&2; exit 2 ;;
      esac
      PACK_ARG_START_GATEWAY="$2"; shift 2 ;;
    --kirocrew-home)
      [[ $# -ge 2 && "$2" != -* ]] || { echo "error: --kirocrew-home requires a value" >&2; exit 2; }
      PACK_ARG_KIROCREW_HOME="$2"; shift 2 ;;
    --harness)
      [[ $# -ge 2 && "$2" != -* ]] || { echo "error: --harness requires a value (${KIROCREW_HARNESSES[*]})" >&2; exit 2; }
      PACK_ARG_HARNESS="$2"; shift 2 ;;
    --harness-access)
      [[ $# -ge 2 && "$2" != -* ]] || { echo "error: --harness-access requires a value (${KIROCREW_HARNESS_ACCESSES[*]})" >&2; exit 2; }
      PACK_ARG_HARNESS_ACCESS="$2"; shift 2 ;;
    --harness-model)
      [[ $# -ge 2 && "$2" != -* ]] || { echo "error: --harness-model requires a model id" >&2; exit 2; }
      PACK_ARG_HARNESS_MODEL="$2"; shift 2 ;;
    --codex-region)
      [[ $# -ge 2 && "$2" != -* ]] || { echo "error: --codex-region requires an AWS region" >&2; exit 2; }
      PACK_ARG_CODEX_REGION="$2"; shift 2 ;;
    --model)
      # Bootstrap passes --model kiro-cloud to all packs. Accept and ignore.
      [[ $# -ge 2 && "$2" != -* ]] || { echo "error: --model requires a value" >&2; exit 2; }
      if [[ "$2" != "kiro-cloud" ]]; then
        log "ignoring --model '$2' — Kiro uses its own cloud inference (pick a model in the chat)"
      fi
      shift 2 ;;
    --)
      shift; break ;;
    -*)
      echo "error: unknown option: $1" >&2; usage >&2; exit 2 ;;
    *)
      echo "error: unexpected positional argument: $1" >&2; exit 2 ;;
  esac
done

# Options not given on this run: from the last run, else from the box, else
# the default.
kirocrew_options_resolve

REGION="${PACK_ARG_REGION}"
CHANNEL="${PACK_ARG_CHANNEL}"
KIROCREW_VERSION="${PACK_ARG_KIROCREW_VERSION}"
EXTRAS="${PACK_ARG_EXTRAS}"
GATEWAY_PORT="${PACK_ARG_GATEWAY_PORT}"
START_GATEWAY="${PACK_ARG_START_GATEWAY}"
KIROCREW_HOME_OVERRIDE="${PACK_ARG_KIROCREW_HOME}"

# ── Validation ────────────────────────────────────────────────────────────────
# Mutex: can't use both auth paths
if [[ -n "${PACK_ARG_API_KEY}" && -n "${PACK_ARG_FROM_SECRET}" ]]; then
  echo "error: --kiro-api-key and --from-secret are mutually exclusive" >&2
  exit 2
fi

# Channel validation
case "${CHANNEL}" in
  stable|nightly|insider) ;;
  *) echo "error: --channel must be stable, nightly, or insider (got: ${CHANNEL})" >&2; exit 2 ;;
esac

# Port and start-gateway already validated inline during arg parsing

# Code harness: refuse a bad value before anything is installed.
kirocrew_harness_validate "${PACK_ARG_HARNESS}" "${PACK_ARG_HARNESS_ACCESS}" "${PACK_ARG_HARNESS_MODEL}" || exit 2
HARNESS="${PACK_ARG_HARNESS:-kiro-cli}"
HARNESS_ACCESS=""
HARNESS_MODEL="${PACK_ARG_HARNESS_MODEL}"
if [[ "${HARNESS}" != "kiro-cli" ]]; then
  HARNESS_ACCESS="${PACK_ARG_HARNESS_ACCESS:-bedrock}"
  # A box kept on "auto" (Kiro Crew's own setting) gets no default model.
  [[ "${KIROCREW_MODEL_AUTO}" == "true" ]] \
    || HARNESS_MODEL="${HARNESS_MODEL:-$(kirocrew_harness_default_model "${HARNESS}" "${HARNESS_ACCESS}")}"
  [[ "${HARNESS_ACCESS}" != "bedrock" ]] \
    || HARNESS_MODEL="$(pack_model_in_region "${HARNESS_MODEL}" "${REGION}")"
fi
# Remembered on every harness: a box can leave Codex and come back.
CODEX_REGION_CHOSEN="$(pack_option_remembered kirocrew codex-region)"
if [[ "${HARNESS}:${HARNESS_ACCESS}" == "codex-cli:bedrock" ]]; then
  codex_region_resolve "${HARNESS_MODEL}" "${PACK_ARG_CODEX_REGION}" "${CODEX_REGION_CHOSEN}" \
    "${HOME}/.codex/config.toml" kirocrew || exit 2
fi

# Warn about argv-leak for --kiro-api-key
if [[ -n "${PACK_ARG_API_KEY}" ]]; then
  warn "KIRO_API_KEY received via --kiro-api-key (argv). This value is"
  warn "likely visible in the invoking shell's history and was briefly in"
  warn "/proc/<pid>/cmdline. Consider rotating and switching to --from-secret."
fi

# AWS CLI default profile, before the first `aws` call below.
# Login shells export AWS_PROFILE=default (deploy/bootstrap.sh). Without that
# profile in ~/.aws/config, `aws` stops with "The config profile (default)
# could not be found". This also repairs a box installed before bootstrap
# wrote the file for every profile.
if pack_aws_default_profile; then
  ok "~/.aws/config has a default profile (instance role, no keys)"
else
  warn "Could not write ~/.aws/config (non-fatal) — aws needs AWS_PROFILE unset in a login shell"
fi

# Resolve --from-secret → KIRO_API_KEY
if [[ -n "${PACK_ARG_FROM_SECRET}" ]]; then
  log "Resolving Kiro API key from Secrets Manager: ${PACK_ARG_FROM_SECRET}"
  SECRET_JSON="$(aws secretsmanager get-secret-value \
        --secret-id "${PACK_ARG_FROM_SECRET}" \
        --region "${REGION}" \
        --output json 2>&1)" || {
    # A secret name kept from the last run: the key already on the box stays.
    [[ "${FROM_SECRET_REMEMBERED}" == "true" ]] \
      || fail "failed to read secret ${PACK_ARG_FROM_SECRET} in ${REGION}. Check IAM perms and secret id. AWS said: ${SECRET_JSON}"
    warn "Could not read secret ${PACK_ARG_FROM_SECRET} (remembered from the last run) — the Kiro API key on this box is left as it is"
    SECRET_JSON=""
  }
  if [[ -n "${SECRET_JSON}" ]]; then
    PACK_ARG_API_KEY="$(printf '%s' "${SECRET_JSON}" | jq -r 'if (.SecretString // "") == "" then empty else .SecretString end')"
    if [[ -z "${PACK_ARG_API_KEY}" ]]; then
      fail "secret ${PACK_ARG_FROM_SECRET} has no SecretString payload (binary secret? empty value?). Refusing to proceed."
    fi
  fi
fi

# ══════════════════════════════════════════════════════════════════════════════
# PHASE 1: Tools on the box
# ══════════════════════════════════════════════════════════════════════════════

pack_banner "kirocrew"
log "region=${REGION} channel=${CHANNEL} extras=${EXTRAS} port=${GATEWAY_PORT} start-gateway=${START_GATEWAY}"
if [[ -n "${PACK_ARG_API_KEY}" ]]; then
  log "auth mode: headless (KIRO_API_KEY will be configured)"
else
  log "auth mode: interactive (run 'kirocrew kas login' after install)"
fi
if [[ "${HARNESS}" != "kiro-cli" ]]; then
  log "harness=${HARNESS} access=${HARNESS_ACCESS} model=${HARNESS_MODEL:-<harness default>}"
fi
if [[ -n "${KIROCREW_OPTIONS_KEPT}" ]]; then
  log "not given on this run, kept from this box: ${KIROCREW_OPTIONS_KEPT}"
fi

# ── Step 1: Prerequisites ─────────────────────────────────────────────────────
step "Checking prerequisites"
require_cmd curl python3
if [[ -n "${PACK_ARG_FROM_SECRET}" ]]; then
  require_cmd jq
fi

# ── Step 2: PATH ──────────────────────────────────────────────────────────────
# Tools from an earlier run are found
export PATH="${HOME}/.local/bin:/usr/local/bin:${PATH}"

# Earlier versions of this pack could, on a second run, leave
# ~/.local/bin/node (or playwright-cli) as a link to itself. With that
# directory first on PATH, every node, npm and npx call below would fail.
# Remove such a link now; the Playwright step makes the links again.
for _broken_link in "${HOME}/.local/bin/node" "${HOME}/.local/bin/playwright-cli"; do
  if [[ -L "${_broken_link}" && ! -e "${_broken_link}" ]]; then
    rm -f "${_broken_link}"
    warn "Removed broken link ${_broken_link} (left by an earlier run)"
  fi
done

# ── Step 3: MCP server prerequisites ─────────────────────────────────────────
step "Installing MCP server prerequisites (uv + build tools)"

# Install build tools for MCP servers with C extensions
log "Installing build tools for MCP servers..."
if command -v dnf &>/dev/null; then
  sudo dnf install -y -q gcc python3-devel 2>/dev/null || warn "Failed to install build tools (gcc, python3-devel)"
fi

# Install uv (fast Python package manager) if not present
install_uv || warn "uv install failed"

if command -v uv &>/dev/null; then
  ok "uv available: $(uv --version 2>/dev/null || echo unknown)"
else
  warn "uv not found after install — MCP servers may not install correctly"
fi

# Install uvenv (MCP server installer used by AWS samples)
if ! command -v uvenv &>/dev/null; then
  log "Installing uvenv..."
  # In its own environment: uvenv brings an older uv, and pip would put that
  # one over the pinned uv in ~/.local/bin.
  uv tool install --quiet "uvenv==${UVENV_VERSION}" || warn "uvenv install failed"
fi

if command -v uvenv &>/dev/null; then
  ok "uvenv available"
else
  warn "uvenv not found — will skip MCP server installs"
fi

# ── Step 3b: GitHub CLI (gh) ──────────────────────────────────────────────────
# Optional tool, like uv and Playwright above: a failed download warns and the
# install goes on, because the gateway works without gh. Install only — no
# sign-in, no token, no git credential setup.
step "Installing GitHub CLI (gh)"
kirocrew_gh_install || warn "GitHub CLI (gh) not installed (non-fatal) — run this pack again to retry"

# ── Step 4: Configure AWS MCP proxy ──────────────────────────────────────────
step "Configuring AWS MCP proxy"
install_aws_mcp_proxy "${REGION}" "${HOME}/.kiro/settings/mcp.json"

# ── Step 5: Wire up KIRO_API_KEY if provided ─────────────────────────────────
if [[ -n "${PACK_ARG_API_KEY}" ]]; then
  step "Configuring KIRO_API_KEY for headless mode"

  KIRO_USER="${KIRO_USER:-ec2-user}"
  KIRO_USER_HOME="$(getent passwd "${KIRO_USER}" | cut -d: -f6 2>/dev/null || echo "/home/${KIRO_USER}")"
  KIRO_ENV_FILE="${KIRO_USER_HOME}/.kiro/env"

  ( umask 077
    mkdir -p "$(dirname "${KIRO_ENV_FILE}")"
    printf 'export KIRO_API_KEY=%q\n' "${PACK_ARG_API_KEY}" > "${KIRO_ENV_FILE}"
  )
  chmod 600 "${KIRO_ENV_FILE}"
  chown -R "${KIRO_USER}:${KIRO_USER}" "$(dirname "${KIRO_ENV_FILE}")" 2>/dev/null || true

  # Source from .bash_profile (idempotent)
  KIRO_PROFILE="${KIRO_USER_HOME}/.bash_profile"
  KIRO_SRC_MARKER='# lowkey-kirocrew-env-source'
  KIRO_SRC_LINE='[[ -f ~/.kiro/env ]] && source ~/.kiro/env'
  if ! grep -qxF "${KIRO_SRC_MARKER}" "${KIRO_PROFILE}" 2>/dev/null; then
    {
      echo ""
      echo "${KIRO_SRC_MARKER}"
      echo "# Load KIRO_API_KEY (headless mode) — managed by lowkey kirocrew pack"
      echo "${KIRO_SRC_LINE}"
    } >> "${KIRO_PROFILE}"
    chown "${KIRO_USER}:${KIRO_USER}" "${KIRO_PROFILE}" 2>/dev/null || true
  fi

  ok "KIRO_API_KEY written to ${KIRO_ENV_FILE} (0600) and sourced from ~/.bash_profile"

  # Also write to ~/.kiro/crew/.env — kirocrew reads this file directly
  # and does NOT pick up KIRO_API_KEY from the shell environment.
  # See: https://kiro.dev/docs/crew/configuration/
  KIROCREW_ENV_DIR="${KIROCREW_HOME_OVERRIDE:-${KIRO_USER_HOME}/.kiro/crew}"
  KIROCREW_ENV_FILE="${KIROCREW_ENV_DIR}/.env"
  ( umask 077
    mkdir -p "${KIROCREW_ENV_DIR}"
    # Idempotent: remove old entry before appending
    if [[ -f "${KIROCREW_ENV_FILE}" ]]; then
      grep -v '^KIRO_API_KEY=' "${KIROCREW_ENV_FILE}" > "${KIROCREW_ENV_FILE}.tmp" 2>/dev/null || true
      mv "${KIROCREW_ENV_FILE}.tmp" "${KIROCREW_ENV_FILE}"
    fi
    printf 'KIRO_API_KEY=%s\n' "${PACK_ARG_API_KEY}" >> "${KIROCREW_ENV_FILE}"
  )
  chmod 600 "${KIROCREW_ENV_FILE}"
  chown -R "${KIRO_USER}:${KIRO_USER}" "${KIROCREW_ENV_DIR}" 2>/dev/null || true
  ok "KIRO_API_KEY also written to ${KIROCREW_ENV_FILE} (kirocrew native .env)"
fi

# ── Step 6: Install skills ────────────────────────────────────────────────────
step "Installing agent skills"
PACK_SKILLS_DIR="${HOME}/.kiro/skills"
if ensure_skills_clone "${PACK_SKILLS_DIR}"; then
  ok "loki-skills installed to ${PACK_SKILLS_DIR}"
else
  warn "loki-skills clone failed (optional)"
fi
install_aws_toolkit_skills "${PACK_SKILLS_DIR}"

# Step 6b: Playwright CLI + Chromium (headless browser for agent tasks)
#
# Root-cause fixes (Roy directive 2026-08-23):
#  1. PLAYWRIGHT_BROWSERS_PATH -> ~/.local/share/ms-playwright, a stable
#     writable registry. CLI daemon dir also lands here.
#  2. Pin @playwright/cli + playwright runner to matching versions so browser
#     revision numbers never drift (the core version is the one the CLI
#     release depends on: npm view @playwright/cli@VERSION dependencies).
#  3. Install 'chromium' explicitly — the CLI defaults to the 'chrome' channel
#     binary at /opt/google/chrome/chrome which is uninstallable without sudo.
#  4. Ship ~/.playwright/cli.config.json pinning browserName=chromium +
#     --no-sandbox so no agent invocation needs --browser or --config flags.
#  5. Install Chromium's runtime shared libraries via dnf on AL2023 aarch64.
#     Playwright's built-in `install --with-deps` is apt-only (upstream open
#     issue on AL2023: amazonlinux/amazon-linux-2023#820), so we install the
#     required libs explicitly. NSS/ATK/X11/GBM/Pango/Cairo/... are not on
#     the base AL2023 minimal AMI; the base OpenClaw bootstrap package list
#     (deploy/bootstrap.sh) does not include them either. Without this the
#     browser downloads succeed but launches fail on unresolved SOs — a
#     failure mode that `playwright-cli --version` alone will not surface
#     because it never starts the browser (Codex P1 on 4e895d4).
#  6. Verification catches BOTH cases: (a) playwright-cli --version, and
#     (b) ldd on the installed chrome binary grep -q 'not found' to catch
#     any remaining missing SOs before the agent hits them.
step "Installing Playwright CLI + Chromium"
if command -v npm >/dev/null 2>&1; then
  _PW_CLI_VERSION="0.1.27"
  _PW_CORE_VERSION="1.67.0-alpha-2026-12-17"
  _PW_BROWSERS_PATH="${HOME:-/home/ec2-user}/.local/share/ms-playwright"
  _PW_CONFIG_DIR="${HOME:-/home/ec2-user}/.playwright"
  _PW_LINK_DIR="${HOME:-/home/ec2-user}/.local/bin"

  # 1. Chromium runtime shared libraries via dnf.
  #    Package list is Playwright's Linux dependency map for Chromium translated
  #    to AL2023 package names. --skip-broken is deliberate: some names differ
  #    slightly across AL2023 minor releases; skip anything not found and let
  #    the ldd verification catch a real miss.
  log "Installing Chromium runtime shared libraries via dnf (AL2023 aarch64)..."
  _chromium_runtime_deps=(
    nss
    nspr
    atk
    at-spi2-atk
    at-spi2-core
    cups-libs
    libdrm
    libxkbcommon
    libXcomposite
    libXdamage
    libXfixes
    libXrandr
    libXtst
    libXScrnSaver
    mesa-libgbm
    alsa-lib
    pango
    cairo
    gtk3
    xdg-utils
  )
  if sudo dnf install -y --skip-broken -q "${_chromium_runtime_deps[@]}" 2>&1 | while IFS= read -r line; do log "  dnf: ${line}"; done; then
    ok "Chromium runtime deps installed via dnf"
  else
    warn "dnf install for Chromium runtime deps returned non-zero — ldd verification below will report actual gaps"
  fi

  # 2. Install the CLI globally (version-pinned).
  if npm install -g "@playwright/cli@${_PW_CLI_VERSION}" 2>&1 | while IFS= read -r line; do log "  npm: ${line}"; done; then
    ok "@playwright/cli@${_PW_CLI_VERSION} installed"
  else
    warn "npm install -g @playwright/cli@${_PW_CLI_VERSION} failed — playwright unavailable (non-fatal)"
  fi

  # 3. Symlink playwright-cli + node into ~/.local/bin (on the unit's PATH).
  #    pack_link_tool looks each one up outside ~/.local/bin: that directory is
  #    first on PATH here, so on a second run `command -v node` is the link
  #    itself. It also repairs a link an earlier run pointed at itself.
  #    node goes first: playwright-cli is a node script.
  if pack_link_tool node "${_PW_LINK_DIR}"; then
    _pw_node_linked=1
  else
    _pw_node_linked=0
    warn "node not found at install time — unit will rely on mise shims dir in PATH"
  fi

  if pack_link_tool playwright-cli "${_PW_LINK_DIR}"; then
    if [[ "${_pw_node_linked}" -eq 1 ]]; then
      ok "Symlinked ${_PW_LINK_DIR}/{playwright-cli,node} for kirocrew-gateway unit PATH"
    fi

    # 4. Install Chromium + ffmpeg into the writable registry path.
    #    Use the playwright runner pinned to the same core version.
    #    Deliberately NOT --with-deps: that path is apt-only (broken on AL2023).
    log "Installing Chromium + ffmpeg into ${_PW_BROWSERS_PATH} (may take 1-3 minutes)..."
    mkdir -p "${_PW_BROWSERS_PATH}"
    if PLAYWRIGHT_BROWSERS_PATH="${_PW_BROWSERS_PATH}" \
        npx --yes "playwright@${_PW_CORE_VERSION}" install chromium ffmpeg \
        2>&1 | while IFS= read -r line; do log "  playwright: ${line}"; done; then
      ok "Chromium + ffmpeg installed under ${_PW_BROWSERS_PATH}"
    else
      warn "playwright install failed — agent browser use will not work (non-fatal install, fatal at runtime)"
    fi

    # 5. Ship global cli.config.json: browserName=chromium, --no-sandbox.
    mkdir -p "${_PW_CONFIG_DIR}"
    cp "${SCRIPT_DIR}/resources/playwright-cli.config.json" "${_PW_CONFIG_DIR}/cli.config.json"
    ok "Installed ${_PW_CONFIG_DIR}/cli.config.json (browserName=chromium, --no-sandbox)"

    # 6. Provision-time verification.
    #    a) playwright-cli --version under the gateway env.
    #    b) ldd on the actual chrome binary to catch missing shared libraries
    #       that step (1) may have failed to install. This is what actually
    #       detects Codex P1: --version alone never starts the browser.
    log "Verifying playwright-cli under gateway env..."
    if PLAYWRIGHT_BROWSERS_PATH="${_PW_BROWSERS_PATH}" playwright-cli --version >/dev/null 2>&1; then
      ok "playwright-cli verified OK: $(PLAYWRIGHT_BROWSERS_PATH="${_PW_BROWSERS_PATH}" playwright-cli --version 2>/dev/null)"
    else
      warn "playwright-cli --version failed under gateway env — browser use will fail at runtime"
    fi

    # ldd probe on the installed chromium binary. This surfaces the exact class
    # of failure Codex flagged: browser downloads succeed but launches die on
    # unresolved shared objects. Runs against the newest chromium-*/chrome-linux*/chrome
    # under the writable browsers path.
    #
    # Codex P1 on 431baf0: guard the `ls -td` under `set -e` + `pipefail`.
    # A missing glob makes `ls` exit nonzero, which propagates through the
    # command substitution and aborts the entire pack install — turning the
    # explicitly non-fatal `playwright install` failure above into a fatal
    # KiroCrew provisioning failure. Force success with `|| true` so the
    # empty-value branch below runs as intended.
    _pw_chrome_bin="$(ls -td "${_PW_BROWSERS_PATH}"/chromium-*/chrome-linux*/chrome 2>/dev/null | head -1 || true)"
    if [[ -n "${_pw_chrome_bin}" && -x "${_pw_chrome_bin}" ]]; then
      _pw_ldd_missing="$(ldd "${_pw_chrome_bin}" 2>/dev/null | grep -c "not found" || true)"
      if [[ "${_pw_ldd_missing}" == "0" ]]; then
        ok "ldd verified: all Chromium shared libraries resolved on this host"
      else
        warn "ldd reports ${_pw_ldd_missing} unresolved shared library(ies) on ${_pw_chrome_bin}:"
        ldd "${_pw_chrome_bin}" 2>/dev/null | grep "not found" | while IFS= read -r line; do warn "  MISSING: ${line}"; done
        warn "Chromium will fail at launch until these are installed via dnf. Update _chromium_runtime_deps in this step."
      fi
      unset _pw_ldd_missing
    else
      warn "Could not locate installed chromium binary under ${_PW_BROWSERS_PATH}/chromium-*/chrome-linux*/chrome — skipping ldd verification"
    fi
    unset _pw_chrome_bin
  else
    warn "playwright-cli not on PATH after install — skipping browser install and config"
  fi

  unset _PW_CLI_VERSION _PW_CORE_VERSION _PW_BROWSERS_PATH _PW_CONFIG_DIR _PW_LINK_DIR _pw_bin _node_bin _chromium_runtime_deps
else
  warn "npm not on PATH — skipping Playwright CLI install (deploy/bootstrap.sh installs Node with mise)"
fi
# ══════════════════════════════════════════════════════════════════════════════
# PHASE 2: KiroCrew Layer
# ══════════════════════════════════════════════════════════════════════════════

# ── Step 7: Discover Python ≥ 3.12 for optional pipx ─────────────────────────
step "Checking for optional Python ≥ 3.12"

KIROCREW_PY=""
for candidate in python3.12 python3.13 python3; do
  if command -v "${candidate}" &>/dev/null; then
    if "${candidate}" -c 'import sys; raise SystemExit(0 if sys.version_info >= (3,12) else 1)' 2>/dev/null; then
      KIROCREW_PY="${candidate}"
      break
    fi
  fi
done

if [[ -n "${KIROCREW_PY}" ]]; then
  ok "Supported system Python available for optional pipx: ${KIROCREW_PY} ($(${KIROCREW_PY} --version 2>&1))"
else
  log "No system Python ≥3.12 found — the upstream installer will provision managed CPython 3.12"
fi

# ── Step 8: Install pipx when a supported system Python is available ──────────
step "Ensuring pipx is available when possible"

if ! command -v pipx &>/dev/null && [[ -n "${KIROCREW_PY}" ]]; then
  log "Installing pipx using ${KIROCREW_PY}..."
  "${KIROCREW_PY}" -m pip install --user pipx 2>/dev/null || true
  export PATH="${HOME}/.local/bin:${PATH}"
fi

if command -v pipx &>/dev/null; then
  ok "pipx available: $(pipx --version 2>/dev/null || echo unknown)"
else
  log "pipx not available — upstream installer will use its managed venv"
fi

# ── Step 9: Run upstream KiroCrew installer ───────────────────────────────────
step "Installing KiroCrew (channel: ${CHANNEL})"

KIROCREW_INSTALLER_URL="https://download.crew.kiro.dev/cli.sh"

# Build installer args as array (safe against word-splitting / glob expansion)
KIROCREW_INSTALLER_ARGS=(--channel "${CHANNEL}")
if [[ -n "${KIROCREW_VERSION}" ]]; then
  KIROCREW_INSTALLER_ARGS+=(--version "${KIROCREW_VERSION}")
fi

# Set KIROCREW_HOME if overridden
if [[ -n "${KIROCREW_HOME_OVERRIDE}" ]]; then
  export KIROCREW_HOME="${KIROCREW_HOME_OVERRIDE}"
fi

# Ensure a supported system Python is first in PATH for the upstream installer
# when one is available. Otherwise, leave Python resolution to the upstream
# installer so it can provision managed CPython 3.12.
if [[ -n "${KIROCREW_PY}" && "${KIROCREW_PY}" != "python3" ]]; then
  KIROCREW_PY_PATH="$(command -v "${KIROCREW_PY}")"
  KIROCREW_PY_DIR="$(dirname "${KIROCREW_PY_PATH}")"
  # A symlink so the upstream installer's `python3` resolves correctly. Not in
  # /tmp: the folder goes first in PATH, so nobody else may write to it.
  mkdir -p "${HOME}/.lowkey/kirocrew-pybin"
  ln -sf "${KIROCREW_PY_PATH}" "${HOME}/.lowkey/kirocrew-pybin/python3"
  export PATH="${HOME}/.lowkey/kirocrew-pybin:${PATH}"
  log "Prepended ${KIROCREW_PY} as python3 in PATH for upstream installer"
fi

# A re-run of the pack with the pinned version already here installs nothing:
# the upstream installer would rebuild the tree the running gateway was loaded
# from. KIROCREW_REPLACED: an existing install was replaced by another
# version, so step 16 must restart the gateway service, not only start it.
KIROCREW_REPLACED=false
KIROCREW_HAVE=""
if command -v kirocrew &>/dev/null; then
  # Replaced unless it turns out to be the pinned version — also when its
  # version cannot be read.
  KIROCREW_REPLACED=true
  KIROCREW_HAVE="$(kirocrew --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+[^ ]*' | head -1 || true)"
fi

if [[ -n "${KIROCREW_HAVE}" && "${KIROCREW_HAVE}" == "${KIROCREW_VERSION}" ]]; then
  KIROCREW_REPLACED=false
  ok "KiroCrew ${KIROCREW_HAVE} already installed — not reinstalled"
else
  if [[ "${KIROCREW_REPLACED}" == "true" ]]; then
    log "KiroCrew ${KIROCREW_HAVE:-(version unknown)} installed, wanted ${KIROCREW_VERSION:-latest} — replacing"
  fi

  log "Running: curl -fsSL ${KIROCREW_INSTALLER_URL} | sh -s -- ${KIROCREW_INSTALLER_ARGS[*]}"

  # Download to temp file first (avoid truncated-script execution on network failure)
  KIROCREW_INSTALLER="$(mktemp /tmp/install-kirocrew.XXXXXX)"
  curl -fsSL "${KIROCREW_INSTALLER_URL}" -o "${KIROCREW_INSTALLER}" || {
    rm -f "${KIROCREW_INSTALLER}"
    fail "Failed to download KiroCrew installer. Possible causes:
  - Network: check DNS/proxy/firewall for download.crew.kiro.dev
  - CDN: the installer URL may be temporarily unavailable"
  }

  if ! sh "${KIROCREW_INSTALLER}" "${KIROCREW_INSTALLER_ARGS[@]}"; then
    rm -f "${KIROCREW_INSTALLER}"
    fail "KiroCrew installer failed. Possible causes:
  - Python: KiroCrew requires 3.12+; the official installer provisions managed CPython 3.12 by default, or use a supported system interpreter
  - OpenSSL: required for signature verification
  - Channel: '${CHANNEL}' may not have a published release yet"
  fi
  rm -f "${KIROCREW_INSTALLER}"
fi

# Refresh PATH
export PATH="${HOME}/.local/bin:${PATH}"

# ── Step 10: Verify kirocrew binary ──────────────────────────────────────────
step "Verifying KiroCrew installation"

if ! command -v kirocrew &>/dev/null; then
  fail "kirocrew command not found after install. Check PATH (~/.local/bin should be included)."
fi

KIROCREW_INSTALLED_VERSION="$(kirocrew --version 2>/dev/null || echo unknown)"
ok "KiroCrew installed: ${KIROCREW_INSTALLED_VERSION}"

# ── Step 10a: Kiro Crew's own Kiro engine ────────────────────────────────────
# The default harness runs on it. The upstream installer downloads it, but on a
# re-run only warns when that fails, and the gateway would then fetch it in the
# background after it started. `kas install` does nothing when the engine this
# version pins is already here.
step "Checking Kiro Crew's Kiro engine"
if kirocrew kas install 2>&1 | while IFS= read -r line; do log "  engine: ${line}"; done; then
  ok "Kiro engine installed"
elif [[ "${HARNESS}" == "kiro-cli" ]]; then
  fail "Kiro Crew's Kiro engine could not be installed (see above), and every chat runs on it. Check the network, then run this pack again."
else
  warn "Kiro Crew's Kiro engine could not be installed — ${HARNESS} chats do not need it. Retry: kirocrew kas install"
fi

# ── Step 10b: No overnight update ────────────────────────────────────────────
# The pack pins its version; upgrades go through the pack, not the gateway.
# Off is also Kiro Crew's default: written down so a changed default cannot
# move the box. Not fatal: with an outside edit held for review Kiro Crew
# refuses every save, and the review is the owner's to do.
step "Keeping KiroCrew's overnight update off (version is pinned by the pack)"
KIROCREW_CFG_DIR="${KIROCREW_HOME:-${HOME}/.kiro/crew}"
mkdir -p "${KIROCREW_CFG_DIR}"
local_cfg="${KIROCREW_CFG_DIR}/config.local.json"
if kirocrew config set --local overnight_update false >/dev/null; then
  ok "overnight_update=false (config.local.json)"
  # Packs before 0.17 wrote auto_update here. Nothing reads it any more, and
  # every kirocrew command warns about it.
  if jq -e 'has("auto_update")' "${local_cfg}" &>/dev/null; then
    tmp_cfg="$(mktemp)"
    jq 'del(.auto_update)' "${local_cfg}" > "${tmp_cfg}"
    kirocrew config set --local --file "${tmp_cfg}" >/dev/null \
      || warn "Could not remove the retired auto_update setting from ${local_cfg}"
    rm -f "${tmp_cfg}"
  fi
# An older version (--kirocrew-version) does not know that name and updates
# itself unless this is off.
elif kirocrew config set --local auto_update false >/dev/null 2>&1; then
  ok "auto_update=false (config.local.json)"
else
  warn "Self-update setting not written — check: kirocrew config pending list"
fi

# ── Step 11: Install pip extras ──────────────────────────────────────────────
if [[ -n "${EXTRAS}" ]]; then
  step "Installing pip extras: ${EXTRAS}"

  # Map extras to pip install specifiers
  # pipx inject adds packages into kirocrew's existing venv
  IFS=',' read -ra EXTRA_LIST <<< "${EXTRAS}"

  # Determine install method: pipx or direct venv pip
  # The venv is read from the command: after an update from the dashboard it
  # is crew-venv-<version>, not crew-venv.
  KIROCREW_VENV="$(dirname "$(dirname "$(kirocrew_python)")")"

  if command -v pipx &>/dev/null && pipx list 2>/dev/null | grep -q "kirocrew"; then
    # Installed via pipx — use pipx inject
    for extra in "${EXTRA_LIST[@]}"; do
      extra="$(echo "${extra}" | xargs)"  # trim whitespace
      case "${extra}" in
        aws)
          log "pipx inject: boto3"
          pipx inject kirocrew boto3 2>/dev/null && ok "extra 'aws' installed" || warn "failed to inject boto3"
          ;;
        voice)
          log "pipx inject: boto3 amazon-transcribe"
          pipx inject kirocrew boto3 amazon-transcribe 2>/dev/null && ok "extra 'voice' installed" || warn "failed to inject voice extras"
          ;;
        *)
          warn "unknown extra '${extra}' — skipping (valid: aws, voice)"
          ;;
      esac
    done
  elif [[ -d "${KIROCREW_VENV}" && -f "${KIROCREW_VENV}/bin/pip" ]]; then
    # Installed via managed venv
    for extra in "${EXTRA_LIST[@]}"; do
      extra="$(echo "${extra}" | xargs)"
      case "${extra}" in
        aws)
          "${KIROCREW_VENV}/bin/pip" install --quiet boto3 && ok "extra 'aws' installed" || warn "failed to install boto3"
          ;;
        voice)
          "${KIROCREW_VENV}/bin/pip" install --quiet boto3 amazon-transcribe && ok "extra 'voice' installed" || warn "failed to install voice extras"
          ;;
        *)
          warn "unknown extra '${extra}' — skipping (valid: aws, voice)"
          ;;
      esac
    done
  else
    warn "Could not determine KiroCrew install path — skipping extras"
  fi
fi

# ── Step 12: kirocrew setup (TTY-gated) ──────────────────────────────────────
step "KiroCrew initial configuration"

if [[ -t 0 ]]; then
  log "TTY detected — running kirocrew setup (interactive wizard)"
  kirocrew setup || warn "kirocrew setup exited non-zero (may need manual config)"
else
  log "No TTY — skipping interactive setup"
  log "Run 'kirocrew setup' manually to complete configuration"
fi

# ── Step 13: kirocrew doctor (informational) ─────────────────────────────────
step "Running kirocrew doctor (informational)"

kirocrew doctor 2>&1 | while IFS= read -r line; do log "  doctor: ${line}"; done || true
ok "kirocrew doctor completed (warnings above are non-fatal; embedding model downloads on first gateway start)"

# ── Step 14: Preload embedding model ─────────────────────────────────────────
step "Preloading embedding model (~610 MB)"

KIROCREW_DATA_HOME="${KIROCREW_HOME:-${HOME}/.kiro/crew}"
KIROCREW_MODELS_DIR="${KIROCREW_DATA_HOME}/models"
mkdir -p "${KIROCREW_MODELS_DIR}"

# A re-run of the pack: the model is already here. The fallback below would
# start a second gateway on the same data home beside the running service.
if find "${KIROCREW_MODELS_DIR}" -type f -size +500M 2>/dev/null | grep -q .; then
  ok "Embedding model already present — preload skipped"
# Approach A: Try dedicated download command (if kirocrew supports it)
elif kirocrew gateway --help 2>/dev/null | grep -q "download-model"; then
  log "Using kirocrew gateway --download-model-only"
  if kirocrew gateway --download-model-only 2>&1 | while IFS= read -r line; do log "  model: ${line}"; done; then
    ok "Embedding model preloaded via --download-model-only"
  else
    warn "--download-model-only failed; will try alternative approach"
  fi
# Approach C: Direct download using KIROCREW_EMBED_MODEL_URL if discoverable
elif kirocrew --help 2>/dev/null | grep -qi "embed"; then
  log "Attempting model preload via kirocrew embed/model subcommand..."
  kirocrew model download 2>/dev/null || kirocrew embed download 2>/dev/null || true
else
  # Fallback: start gateway briefly to trigger download, then stop
  log "No dedicated download command found — starting gateway briefly to trigger model download"
  log "This may take 1-3 minutes depending on network speed..."

  # Use a temporary port to avoid conflict with the systemd service later
  # Cap at 65534 to avoid overflow (port+1 could exceed 65535)
  if (( GATEWAY_PORT >= 65535 )); then
    PRELOAD_PORT=9999
  else
    PRELOAD_PORT=$((GATEWAY_PORT + 1))
  fi
  KIROCREW_PORT="${PRELOAD_PORT}" timeout 300 kirocrew gateway &
  PRELOAD_PID=$!

  # Wait for model file to appear and reach minimum size (500 MB = 524288000 bytes)
  PRELOAD_TIMEOUT=300
  PRELOAD_ELAPSED=0
  MODEL_READY=false
  while (( PRELOAD_ELAPSED < PRELOAD_TIMEOUT )); do
    # Check if any model file > 500MB exists
    if find "${KIROCREW_MODELS_DIR}" -type f -size +500M 2>/dev/null | grep -q .; then
      MODEL_READY=true
      break
    fi
    # Check if gateway process died
    if ! kill -0 "${PRELOAD_PID}" 2>/dev/null; then
      warn "Gateway process exited during model preload"
      break
    fi
    sleep 5
    PRELOAD_ELAPSED=$((PRELOAD_ELAPSED + 5))
  done

  # Stop the temporary gateway
  kill "${PRELOAD_PID}" 2>/dev/null || true
  wait "${PRELOAD_PID}" 2>/dev/null || true

  # Wait briefly for port to free
  sleep 2

  if [[ "${MODEL_READY}" == "true" ]]; then
    ok "Embedding model preloaded successfully"
  else
    warn "Embedding model preload timed out or failed — gateway will download on first real start"
  fi
fi

# Verify model exists (non-fatal)
if find "${KIROCREW_MODELS_DIR}" -type f -size +500M 2>/dev/null | grep -q .; then
  MODEL_SIZE="$(find "${KIROCREW_MODELS_DIR}" -type f -size +500M -exec du -sh {} + 2>/dev/null | head -1 | awk '{print $1}')"
  ok "Embedding model verified: ${MODEL_SIZE} in ${KIROCREW_MODELS_DIR}"
else
  warn "No embedding model found (>500MB) in ${KIROCREW_MODELS_DIR} — will download on first gateway start"
fi

# ── Step 14b: Code harness (only when one was chosen) ───────────────────────
# Before the gateway service starts, so the first chat already runs on it.
# With no --harness on a box that never had one this step does nothing. A box
# this pack moved to Claude Code or Codex keeps that harness (HARNESS was
# filled from it); only --harness kiro-cli, by name, moves it back.
KIROCREW_CFG_DIR="${KIROCREW_HOME:-${HOME}/.kiro/crew}"
if [[ "${HARNESS}" != "kiro-cli" ]]; then
  step "Installing code harness: ${HARNESS} (access: ${HARNESS_ACCESS})"
  kirocrew_harness_install "${HARNESS}" "${HARNESS_ACCESS}" "${HARNESS_MODEL}" "${REGION}"
  kirocrew_harness_apply_config "${KIROCREW_CFG_DIR}" "${HARNESS}" "${HARNESS_MODEL}"
  if [[ "${HARNESS}" == "codex-cli" ]]; then
    # Kiro Crew refuses to start Codex unsandboxed, and the builder profile
    # (step 15) sets agent.sandbox=off. A per-harness floor raises the
    # sandbox for Codex sessions only; every other harness keeps the
    # profile's setting.
    kirocrew_harness_sandbox_floor "${KIROCREW_CFG_DIR}"
  fi
elif [[ -n "${PACK_ARG_HARNESS}${HARNESS_MODEL}" ]]; then
  step "Configuring code harness: kiro-cli"
  kirocrew_harness_apply_config "${KIROCREW_CFG_DIR}" "kiro-cli" "${HARNESS_MODEL}"
fi

# ── Step 15: Agent sandbox config (builder profile only) ────────────────────
# The builder profile needs unrestricted filesystem + credential access
# (AWS CLI, SSH keys). Write agent.sandbox=off to
# config.local.json (wins over config.json, survives upgrades) BEFORE the
# gateway starts so it takes effect on the first session spawn without a restart.
#
# Config key: agent.sandbox (loader.py:1352, enum=["auto","off"])
# Default is "auto" (user namespace sandbox enabled on Linux).
#
# Read profile from PACK_CONFIG (via pack_config_get). PROFILE_NAME env var
# is NOT forwarded through the sudo boundary in deploy/bootstrap.sh (only
# PACK_CONFIG is preserved), so the pack must go through pack_config_get.
KIROCREW_CFG_DIR="${KIROCREW_HOME:-${HOME}/.kiro/crew}"
if [[ "${PACK_ARG_PROFILE:-}" == "builder" ]]; then
  step "Configuring agent sandbox (builder profile — disabling namespace sandbox)"
  # Written with `kirocrew config set`, which merges into config.local.json:
  # Kiro Crew holds a config file edited by another program for review, and a
  # held edit is not in effect (the sandbox would stay on).
  kirocrew config set --local agent.sandbox off >/dev/null \
    || fail "kirocrew config set --local agent.sandbox off failed"
  ok "agent.sandbox=off (builder profile, config.local.json, upgrade-safe)"
fi

# ── Step 15b: Kiro Crew's built-in deny rules ────────────────────────────────
# Kiro Crew has built-in rules that stop certain shell commands (rm -rf,
# curl | sh, etc). Since 0.17 they ship turned off; before, they were on.
#
# Builder: off (disable_all). The agent is already sandboxed at the AWS/network
# layer (VPC, IAM, ALB origin-verify), builder deliberately turns off the
# process-level sandbox, and the rules get in the way of legitimate work.
#
# Every other profile: on. VPC and IAM restrictions do not protect local
# files, credentials, or agent state on the instance itself. Done once, also
# on a re-run that upgrades a box from before 0.17 (KIROCREW_PROFILE is the
# remembered profile). After that `enabled_ids` is in the file and the owner's
# choices in Settings > Security are kept. Rules the owner had turned off
# (disabled_ids, disable_all) stay off.
# shortcut: a rule that a later Kiro Crew adds is not turned on by a re-run;
# compare the rule ids when the pinned version changes.
#
# An edit that Kiro Crew already holds for review is the owner's to judge: the
# step then changes nothing and says so.
KIROCREW_DENIED_FILE="${KIROCREW_CFG_DIR}/denied_commands.json"
# denied_held WORD — the signature on the WORD line ("Apply:" or "Discard:") of
# a held edit of the file, or nothing. A held removal of the file has only a
# "Discard:" line.
# shortcut: read from the `config pending` text; switch to a deny-list write
# command when Kiro Crew has one.
denied_held() {
  kirocrew config pending list 2>/dev/null \
    | awk -v word="$1" '$1 == word && $(NF-1) == "denied_commands.json" { print $NF; exit }' || true
}
# denied_write JQ_FILTER — merge into the file, so the owner's own rules stay.
denied_write() {
  local file="${KIROCREW_DENIED_FILE}" tmp sig
  mkdir -p "${KIROCREW_CFG_DIR}"
  tmp="$(mktemp)"
  if [[ -s "${file}" ]] && ! jq -se 'length == 1 and (.[0] | type == "object")' "${file}" &>/dev/null; then
    warn "${file} is not one JSON object; kept as ${file}.invalid and written new"
    mv "${file}" "${file}.invalid"
  fi
  if [[ -s "${file}" ]]; then
    jq "$1" "${file}" > "${tmp}" || fail "could not write ${file}"
  else
    jq -n "{} | $1" > "${tmp}" || fail "could not write ${file}"
  fi
  mv "${tmp}" "${file}"
  chown "${KIRO_USER:-ec2-user}:${KIRO_USER:-ec2-user}" "${file}" 2>/dev/null || true
  chmod 600 "${file}"
  # Kiro Crew holds a settings file edited by another program for review, and
  # a held edit is not in effect. No `kirocrew` command writes this file, so
  # accept this edit the way Kiro Crew offers.
  sig="$(denied_held Apply:)"
  if [[ -n "${sig}" ]]; then
    kirocrew config pending apply denied_commands.json "${sig}" >/dev/null \
      || fail "kirocrew config pending apply denied_commands.json failed"
  fi
}
# denied_need_on — 0 when the rules have to be turned on: the owner has not
# decided about them on 0.17 (no enabled_ids list), nor turned them all off.
# On a builder box only when it comes from before 0.17 with the rules on,
# which its owner chose.
denied_need_on() {
  if [[ "${KIROCREW_PROFILE:-}" == "builder" ]] \
     && { [[ -z "${KIROCREW_HAVE:-}" ]] || kirocrew_harness_version_ge "${KIROCREW_HAVE}" 0.17; }; then
    ! jq -e '.disable_all == false and (has("enabled_ids") | not)' "${KIROCREW_DENIED_FILE}" &>/dev/null \
      || warn "Kiro Crew's built-in deny rules are off on this builder box. Turn on the ones you want in Settings > Security."
    return 1
  fi
  ! jq -e '(.disable_all | tostring | ascii_downcase | IN("true", "1", "yes", "on")) or (.enabled_ids | type == "array")' "${KIROCREW_DENIED_FILE}" &>/dev/null
}
if [[ -n "$(denied_held Discard:)" ]]; then
  step "Kiro Crew's built-in deny rules"
  warn "Not changed: ${KIROCREW_DENIED_FILE} was edited outside Kiro Crew and waits for your review."
  warn "Run 'kirocrew config pending list', apply or discard the edit, then run this pack again."
elif [[ "${PACK_ARG_PROFILE:-}" == "builder" ]]; then
  step "Configuring denied_commands (builder profile — disable_all=true)"
  denied_write '.disable_all = true'
  ok "Built-in deny rules off (builder profile, denied_commands.json, disable_all=true)"
elif denied_need_on; then
  step "Turning on Kiro Crew's built-in deny rules (${KIROCREW_PROFILE:-no} profile)"
  denied_ids="$("$(kirocrew_python)" -I -c '
import json
from kiro_crew.security import BUILTIN_DENIED_RULES
print(json.dumps([rule.id for rule in BUILTIN_DENIED_RULES]))')" \
    || fail "could not read Kiro Crew's built-in deny rules"
  denied_write ".enabled_ids = ${denied_ids}"
  # Ask Kiro Crew what is in force, not the file.
  # The owner's own patterns are listed after the built-in ones.
  denied_on="$(kirocrew security deny-list 2>/dev/null | sed '/^[^ ].*User-configured/,$d' | grep -c '✗' || true)"
  denied_want="$(jq --argjson ids "${denied_ids}" '($ids - (.disabled_ids | if type == "array" then . else [] end)) | length' "${KIROCREW_DENIED_FILE}")"
  (( denied_on >= denied_want )) \
    || fail "Kiro Crew enforces ${denied_on} of ${denied_want} built-in deny rules after they were turned on (${KIROCREW_DENIED_FILE})"
  ok "Built-in deny rules on: ${denied_on} (change them in Settings > Security)"
fi

# Step 15c: Telegram channel wiring (opt-in via wizard)
# When the operator opted in during the pre-deploy wizard, PACK_CONFIG carries
# telegram-bot-token and telegram-user-id. Write both:
#   - TELEGRAM_BOT_TOKEN=<token>  to  ~/.kiro/crew/.env  (env var; kirocrew
#     prefers this over the config.bot_token fallback so the secret stays out
#     of config.json — see docs/telegram-integration.md)
#   - telegram.enabled = true, telegram.allowed_user_ids = [<id>]  set in
#     ~/.kiro/crew/config.json with `kirocrew config set` (keeps other keys)
# Done BEFORE the gateway starts so it picks up the channel on first boot.
if [[ -n "${PACK_ARG_TG_BOT_TOKEN:-}" && -n "${PACK_ARG_TG_USER_ID:-}" ]]; then
  step "Wiring KiroCrew Telegram channel (bot token + allowed user ID)"
  KIRO_USER="${KIRO_USER:-ec2-user}"
  KIRO_USER_HOME="$(getent passwd "${KIRO_USER}" | cut -d: -f6 2>/dev/null || echo "/home/${KIRO_USER}")"
  KIROCREW_ENV_DIR="${KIROCREW_HOME:-${KIRO_USER_HOME}/.kiro/crew}"
  KIROCREW_ENV_FILE="${KIROCREW_ENV_DIR}/.env"
  KIROCREW_MAIN_CFG="${KIROCREW_ENV_DIR}/config.json"

  # 1) TELEGRAM_BOT_TOKEN in the .env file (idempotent: strip any prior line first)
  ( umask 077
    mkdir -p "${KIROCREW_ENV_DIR}"
    if [[ -f "${KIROCREW_ENV_FILE}" ]]; then
      grep -v '^TELEGRAM_BOT_TOKEN=' "${KIROCREW_ENV_FILE}" > "${KIROCREW_ENV_FILE}.tmp" 2>/dev/null || true
      mv "${KIROCREW_ENV_FILE}.tmp" "${KIROCREW_ENV_FILE}"
    fi
    printf 'TELEGRAM_BOT_TOKEN=%s\n' "${PACK_ARG_TG_BOT_TOKEN}" >> "${KIROCREW_ENV_FILE}"
  )
  chmod 600 "${KIROCREW_ENV_FILE}"

  # 2) Merge telegram.enabled + allowed_user_ids into config.json
  #    User IDs are numeric per Telegram / KiroCrew (allowed_user_ids: [123456789]).
  #    Written with `kirocrew config set`, which merges into config.json:
  #    Kiro Crew holds a config file edited by another program for review, and
  #    a held edit is not in effect (the bot would stay off).
  [[ "${PACK_ARG_TG_USER_ID}" =~ ^[0-9]+$ ]] \
    || fail "telegram-user-id must be a number (got: ${PACK_ARG_TG_USER_ID})"
  kirocrew config set telegram.allowed_user_ids "[${PACK_ARG_TG_USER_ID}]" >/dev/null \
    || fail "kirocrew config set telegram.allowed_user_ids failed"
  kirocrew config set telegram.enabled true >/dev/null \
    || fail "kirocrew config set telegram.enabled true failed"
  chown -R "${KIRO_USER}:${KIRO_USER}" "${KIROCREW_ENV_DIR}" 2>/dev/null || true
  [[ ! -f "${KIROCREW_MAIN_CFG}" ]] || chmod 600 "${KIROCREW_MAIN_CFG}"
  ok "Telegram wired: bot token in ${KIROCREW_ENV_FILE}, allowed_user_ids=[${PACK_ARG_TG_USER_ID}] in ${KIROCREW_MAIN_CFG}"
else
  [[ -n "${PACK_ARG_TG_BOT_TOKEN:-}${PACK_ARG_TG_USER_ID:-}" ]] && warn "Telegram: got one of (bot token, user ID) but not both; skipping wiring."
fi
# ── Step 16: Install systemd service ─────────────────────────────────────────
if [[ "${START_GATEWAY}" == "true" ]]; then
  step "Installing kirocrew-gateway systemd service"

  KIROCREW_BIN_PATH="$(command -v kirocrew)" \
    || fail "kirocrew command no longer resolves ($(readlink ~/.local/bin/kirocrew 2>/dev/null || echo 'no ~/.local/bin/kirocrew')) — was the install replaced mid-run?"
  KIROCREW_DATA_HOME="${KIROCREW_HOME:-${HOME}/.kiro/crew}"
  SERVICE_SRC="${SCRIPT_DIR}/resources/kirocrew-gateway.service"
  SERVICE_DST="/etc/systemd/system/kirocrew-gateway.service"
  SERVICE_DROPIN_SRC="${SCRIPT_DIR}/resources/kirocrew-gateway.service.d/10-playwright.conf"
  SERVICE_DROPIN_DIR="/etc/systemd/system/kirocrew-gateway.service.d"

  if [[ ! -f "${SERVICE_SRC}" ]]; then
    warn "Service template not found: ${SERVICE_SRC} — skipping"
  else
    # Template the unit file
    unit_sed=(-e "s|__PORT__|${GATEWAY_PORT}|g"
              -e "s|__HOME__|${KIROCREW_DATA_HOME}|g"
              -e "s|__BINPATH__|${KIROCREW_BIN_PATH}|g")
    # Builder profile: the unit goes in without NoNewPrivileges. Every agent
    # shell is a child of this service, and under that flag the kernel refuses
    # setuid, so `sudo` fails even though sudoers allows it. Builder machines
    # are meant to be changed by the agent, root included. KIROCREW_PROFILE is
    # the profile of this run or the remembered one: the unit is written on
    # every run, the profile is handed over only on the first.
    # With no profile known at all, the box itself is read: the profile is
    # remembered only at the end of a whole run, so a first builder run that
    # died after this step leaves a unit without the flag and no remembered
    # profile. The next bare run keeps that unit as it is.
    unit_existed=false
    ! sudo test -f "${SERVICE_DST}" || unit_existed=true
    unit_builder=false
    if [[ "${KIROCREW_PROFILE:-}" == "builder" ]]; then
      unit_builder=true
    elif [[ -z "${KIROCREW_PROFILE:-}" && "${unit_existed}" == "true" ]] \
         && ! sudo grep -q '^NoNewPrivileges=' "${SERVICE_DST}"; then
      unit_builder=true
    fi
    [[ "${unit_builder}" != "true" ]] || unit_sed+=(-e '/^# Hardening/d' -e '/^NoNewPrivileges=/d')
    # Not through a file: another process could change it before root copies it.
    unit_text="$(sed "${unit_sed[@]}" "${SERVICE_SRC}")"

    # A running gateway keeps the unit it was started with. A first install
    # has no unit yet, so nothing changed under anything.
    unit_changed=false
    [[ "${unit_existed}" != "true" ]] || sudo cmp -s - "${SERVICE_DST}" <<<"${unit_text}" || unit_changed=true
    sudo tee "${SERVICE_DST}" <<<"${unit_text}" >/dev/null

    # Install the Playwright drop-in: PLAYWRIGHT_BROWSERS_PATH so the CLI's
    # daemon dir + browser payloads live under a stable writable path.
    if [[ -f "${SERVICE_DROPIN_SRC}" ]]; then
      sudo mkdir -p "${SERVICE_DROPIN_DIR}"
      sudo cp "${SERVICE_DROPIN_SRC}" "${SERVICE_DROPIN_DIR}/10-playwright.conf"
      ok "Installed drop-in: ${SERVICE_DROPIN_DIR}/10-playwright.conf (Playwright registry)"
    else
      warn "Drop-in not found: ${SERVICE_DROPIN_SRC} — Playwright will use its default browser registry"
    fi

    sudo systemctl daemon-reload
    sudo systemctl enable kirocrew-gateway.service
    # "start" does nothing to a running service; after an upgrade the gateway
    # has to be restarted to run the new version.
    gw_action=start
    [[ "${KIROCREW_REPLACED}" == "true" ]] && gw_action=restart
    if sudo systemctl "${gw_action}" kirocrew-gateway.service; then
      # Verify
      sleep 2
      if systemctl is-active --quiet kirocrew-gateway.service; then
        ok "kirocrew-gateway.service started on port ${GATEWAY_PORT}"
        if [[ "${gw_action}" == "start" && "${unit_changed}" == "true" ]]; then
          log "If the gateway was already running, its unit file changed under it: sudo systemctl restart kirocrew-gateway"
        fi
      else
        warn "kirocrew-gateway.service enabled but not active — check: journalctl -u kirocrew-gateway"
      fi
    else
      warn "kirocrew-gateway.service failed to start — check: journalctl -u kirocrew-gateway"
      warn "Service is enabled and will retry on next boot. Run 'kirocrew doctor' to diagnose."
    fi
  fi

  # Open firewall port for external access (ALB health checks, direct access)
  if command -v firewall-cmd &>/dev/null && firewall-cmd --state &>/dev/null 2>&1; then
    sudo firewall-cmd --permanent --add-port="${GATEWAY_PORT}/tcp" 2>/dev/null || true
    sudo firewall-cmd --reload 2>/dev/null || true
    ok "Firewall port ${GATEWAY_PORT}/tcp opened"
  fi
fi

# ── Shell profile ─────────────────────────────────────────────────────────────
step "Installing shell profile"
SHELL_PROFILE="${SCRIPT_DIR}/resources/shell-profile.sh"
if [[ -f "${SHELL_PROFILE}" && -d /etc/profile.d ]]; then
  sudo cp "${SHELL_PROFILE}" /etc/profile.d/kirocrew.sh 2>/dev/null && \
    ok "Shell profile installed: /etc/profile.d/kirocrew.sh" || \
    warn "Could not install shell profile (permission denied?)"
fi
# deploy/bootstrap.sh copies the aliases into .bashrc once, at the first install.
# On a box from before 0.17 the alias there opens a sign-in Kiro Crew ignores.
sed -i 's|^alias kiro-login="kiro-cli login --use-device-flow"$|alias kiro-login="kirocrew kas login"|' "${HOME}/.bashrc" 2>/dev/null || true

# ── Post-install notice ───────────────────────────────────────────────────────
step "Post-install notice"

# Resolve public IP via EC2 IMDS for the gateway URL
KIROCREW_PUBLIC_IP="$(curl -sf --connect-timeout 2 http://169.254.169.254/latest/meta-data/public-ipv4 2>/dev/null || echo "")"
if [[ -z "${KIROCREW_PUBLIC_IP}" ]]; then
  # Try IMDSv2
  IMDS_TOKEN="$(curl -sf --connect-timeout 2 -X PUT -H 'X-aws-ec2-metadata-token-ttl-seconds: 30' http://169.254.169.254/latest/api/token 2>/dev/null || echo "")"
  if [[ -n "${IMDS_TOKEN}" ]]; then
    KIROCREW_PUBLIC_IP="$(curl -sf -H "X-aws-ec2-metadata-token: ${IMDS_TOKEN}" http://169.254.169.254/latest/meta-data/public-ipv4 2>/dev/null || echo "")"
  fi
fi
KIROCREW_HOST="${KIROCREW_PUBLIC_IP:-<this-host>}"

# Generate a dashboard login token (non-fatal if kirocrew isn't fully configured
# yet), only when a person is at the terminal: at first install the output goes
# to a log.
KIROCREW_DASH_TOKEN=""
if [[ -t 1 ]] && command -v kirocrew &>/dev/null; then
  KIROCREW_DASH_TOKEN="$(kirocrew token --ttl 24h 2>/dev/null || echo "")" 
fi

KIROCREW_URL="http://${KIROCREW_HOST}:${GATEWAY_PORT}"

if [[ "${START_GATEWAY}" == "true" ]]; then
  cat <<NOTICE

━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
  [KIROCREW] GATEWAY RUNNING
━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

  Dashboard: ${KIROCREW_URL}
NOTICE

  if [[ -n "${KIROCREW_DASH_TOKEN}" ]]; then
    cat <<NOTICE
  Login:     ${KIROCREW_URL}/?token=${KIROCREW_DASH_TOKEN}
             (open within 5 minutes; for a new link run: kirocrew token)
NOTICE
  else
    cat <<NOTICE
  Login:     run on this machine: kirocrew token
NOTICE
  fi

  cat <<NOTICE

  Commands:
    kirocrew doctor              → Verify setup
    kirocrew setup               → Reconfigure
    kirocrew token --ttl 2h      → Generate new login token
    systemctl status kirocrew-gateway  → Service status
    journalctl -u kirocrew-gateway -f  → Logs

━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
NOTICE
else
  cat <<NOTICE

━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
  [KIROCREW] INSTALLED — start manually
━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

  kirocrew gateway               → Start server (port ${GATEWAY_PORT})
  kirocrew doctor                → Verify setup
  kirocrew setup                 → Interactive config wizard
  kirocrew token --ttl 2h        → Generate login token

  Access: ${KIROCREW_URL} (after starting gateway)

  To enable as service:
    sudo systemctl enable --now kirocrew-gateway.service

━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
NOTICE
fi

if [[ "${HARNESS}" != "kiro-cli" && "${HARNESS_ACCESS}" == "login" ]]; then
  echo ""
  echo "  ⚠  ${HARNESS} sign-in required before the first chat (run on this instance):"
  if [[ "${HARNESS}" == "claude-code" ]]; then
    echo "     claude        then type /login"
  else
    echo "     codex login"
  fi
  echo ""
fi

if [[ -z "${PACK_ARG_API_KEY}" && "${HARNESS}" == "kiro-cli" ]] \
   && ! grep -qs '^KIRO_API_KEY=.' "${KIROCREW_HOME:-${HOME}/.kiro/crew}/.env" \
   && ! kirocrew kas whoami &>/dev/null; then
  echo ""
  echo "  ⚠  Kiro sign-in required before the first chat (run on this instance):"
  echo "     kirocrew kas login"
  echo "     With IAM Identity Center: kirocrew kas login --provider idc --start-url <url> --region <region>"
  echo "     OR in the dashboard: Settings > Kiro account"
  echo "     An earlier 'kiro-cli login' does not count: Kiro Crew keeps its own sign-in."
  echo ""
fi

if command -v gh >/dev/null 2>&1 && gh --version >/dev/null 2>&1; then
  echo "  ✓  GitHub CLI (gh) is installed and not signed in. Next step: gh auth login"
else
  echo "  ⚠  GitHub CLI (gh) is NOT installed (see the warning above). Run this pack again to retry."
fi
echo ""

# ── Remember what this run used ──────────────────────────────────────────────
# For a later run with no options (options.sh). No secret is written. Last, so
# only an install that got this far is remembered: after a failed one the next
# run reads the box itself.
kirocrew_options_save "${HARNESS}" "${HARNESS_ACCESS}" "${HARNESS_MODEL}"

# ── Done ──────────────────────────────────────────────────────────────────────
write_done_marker "kirocrew"
if [[ "${START_GATEWAY}" == "true" ]]; then
  printf "\n[PACK:kirocrew] INSTALLED — %s, gateway running on port %s\n" "${KIROCREW_INSTALLED_VERSION}" "${GATEWAY_PORT}"
else
  printf "\n[PACK:kirocrew] INSTALLED — %s, start with 'kirocrew gateway'\n" "${KIROCREW_INSTALLED_VERSION}"
fi
