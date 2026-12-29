#!/usr/bin/env bash
# packs/common.sh — shared helpers for all pack install scripts
# Source this file; do not execute directly.
# Usage: source "$(dirname "$0")/../common.sh"

# ── Shared constants ─────────────────────────────────────────────────────────
# Loki skills library — the single source of truth used by every pack that
# wants to pre-install agent skills. Each pack owns its own install step (so
# pack-specific layout / post-clone wiring can differ); only this URL is
# shared. Override at install time with: LOKI_SKILLS_REPO_URL=...
export LOKI_SKILLS_REPO_URL="${LOKI_SKILLS_REPO_URL:-https://github.com/inceptionstack/loki-skills.git}"

# ── ensure_skills_clone ───────────────────────────────────────────────────────
# Clone loki-skills library to target directory (best-effort, non-fatal).
# Handles update path, partial directory recovery, missing git gracefully.
#
# Usage: ensure_skills_clone <target_dir> [<repo_url>] [<branch>] [<mode>]
#   target_dir: where to clone (e.g. ~/.openclaw/workspace/skills)
#   repo_url:   git repo (default: $LOKI_SKILLS_REPO_URL)
#   branch:     git branch (default: main)
#   mode:       'warn' (default) or 'fail' — controls error handling
#
# Returns: 0 on success, non-zero on failure (caller decides via || true)
ensure_skills_clone() {
  local target_dir="${1:?target_dir required}"
  local repo_url="${2:-${LOKI_SKILLS_REPO_URL}}"
  local branch="${3:-main}"
  local mode="${4:-warn}"

  # Check git available
  if ! command -v git &>/dev/null; then
    local msg="git not found; skills clone skipped"
    [[ "$mode" == "fail" ]] && { log "$msg (FATAL)"; return 1; } || log "$msg (warn)"
    return 0
  fi

  # Existing repo: try update if same origin
  if [[ -d "$target_dir" ]] && [[ -d "$target_dir/.git" ]]; then
    local origin_url="$(cd "$target_dir" && git config --get remote.origin.url 2>/dev/null)"
    if [[ "$origin_url" == "$repo_url" ]]; then
      # Same origin, safe to update: reset to remote tip
      if (cd "$target_dir" && git fetch origin "$branch" 2>&1 && git reset --hard "origin/$branch" 2>&1) &>/dev/null; then
        log "Skills repo updated at $target_dir (branch: $branch)"
        return 0
      else
        # Update failed: preserve existing rather than move aside in warn mode
        if [[ "$mode" == "fail" ]]; then
          log "Skills repo update failed (FATAL)"
          return 1
        else
          log "Skills repo update failed; keeping existing checkout (warn mode)"
          return 0
        fi
      fi
    else
      # Different origin: only move aside if clone will succeed
      # Preserve existing in warn mode if replacement fails
      log "Skills origin mismatch; attempting re-clone..."
    fi
  fi

  # Partial dir (no .git): remove and re-clone
  local backup_dir=""
  if [[ -d "$target_dir" ]]; then
    if [[ ! -d "$target_dir/.git" ]]; then
      log "Incomplete skills dir; removing and re-cloning"
      rm -rf "$target_dir" || true
    else
      # Save as backup in case clone fails (warn mode recovery)
      backup_dir="${target_dir}.bak.$RANDOM"
      mv "$target_dir" "$backup_dir" || true
    fi
  fi

  # Fresh clone (shallow) — only commit to move if clone succeeds
  if git clone --depth 1 --branch "$branch" "$repo_url" "$target_dir" &>/dev/null; then
    # Clone succeeded: remove backup if one exists
    [[ -n "$backup_dir" ]] && rm -rf "$backup_dir" || true
    log "Skills cloned to $target_dir"
    return 0
  else
    # Clone failed: restore backup if we have one (warn mode)
    if [[ -n "$backup_dir" ]] && [[ -d "$backup_dir" ]]; then
      mv "$backup_dir" "$target_dir" || true
      local msg="Skills clone failed; restored backup at $target_dir"
      [[ "$mode" == "fail" ]] && { log "$msg (FATAL)"; return 1; } || { log "$msg (warn)"; return 0; }
    else
      # No backup to restore
      local msg="Skills clone failed (repo: $repo_url, branch: $branch)"
      [[ "$mode" == "fail" ]] && { log "$msg (FATAL)"; return 1; } || { log "$msg (warn, no fallback)"; return 1; }
    fi
  fi
}

# Colors
_CLR_GREEN='\033[0;32m'
_CLR_CYAN='\033[0;36m'
_CLR_RED='\033[0;31m'
_CLR_YELLOW='\033[0;33m'
_CLR_BOLD='\033[1m'
_CLR_NC='\033[0m'

# log LEVEL MESSAGE
log()  { printf "${_CLR_CYAN}→${_CLR_NC} %s\n" "$1"; }
ok()   { printf "${_CLR_GREEN}✓${_CLR_NC} %s\n" "$1"; }
fail() { printf "${_CLR_RED}✗${_CLR_NC} %s\n" "$1" >&2; exit 1; }
warn() { printf "${_CLR_YELLOW}⚠${_CLR_NC} %s\n" "$1"; }
step() {
  # Increment shared step counter (shared with bootstrap.sh)
  local counter_file="/tmp/loki-step-counter"
  local total_file="/tmp/loki-step-total"
  local n total
  n=$(cat "$counter_file" 2>/dev/null || echo 0)
  n=$((n + 1))
  echo "$n" > "$counter_file" 2>/dev/null || true
  total=$(cat "$total_file" 2>/dev/null || echo "?")
  # Never show a step number above the total: pack_banner sets the total, and
  # this covers a step it could not count.
  if [[ "$total" =~ ^[0-9]+$ ]] && (( n > total )); then
    total="$n"
    echo "$total" > "$total_file" 2>/dev/null || true
  fi
  printf "\n${_CLR_BOLD}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${_CLR_NC}\n"
  printf "${_CLR_BOLD}  [%s/%s] %s${_CLR_NC}\n" "$n" "$total" "$1"
  printf "${_CLR_BOLD}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${_CLR_NC}\n\n"
  # Publish to SSM for installer progress display. A pack run by hand may have no
  # AWS_DEFAULT_REGION: then in the pack's own region, and with none, nowhere.
  local region="${AWS_DEFAULT_REGION:-${REGION:-}}"
  [[ -z "${region}" ]] || aws ssm put-parameter --name "/loki/setup-step" \
    --value "${n}/${total} $1" \
    --type String --overwrite --region "${region}" >/dev/null 2>&1 || true
}

# require_cmd CMD [CMD...]  — fail if any command is not found
require_cmd() {
  for cmd in "$@"; do
    if ! command -v "$cmd" &>/dev/null; then
      fail "Required command not found: $cmd (prerequisites not met)"
    fi
  done
}

# write_done_marker PACK_NAME
write_done_marker() {
  local pack_name="$1"
  touch "/tmp/pack-${pack_name}-done"
  ok "Marker written: /tmp/pack-${pack_name}-done"
}

# Read a value from the pack config JSON file
# Usage: pack_config_get "key" "default_value"
pack_config_get() {
  local key="$1" default="${2:-}"
  local config="${PACK_CONFIG:-/tmp/loki-pack-config.json}"
  if [[ -f "$config" ]] && command -v jq &>/dev/null; then
    local val
    val=$(jq -r --arg k "$key" '.[$k] // empty' "$config" 2>/dev/null)
    if [[ -n "$val" ]]; then
      echo "$val"
      return
    fi
  fi
  echo "$default"
}

# ── Step counter ──────────────────────────────────────────────────────────────
# _pack_steps_begin SCRIPT — make the total in /tmp/loki-step-total cover the
# steps of SCRIPT (a pack's install.sh), so step() never counts past it.
#   run by deploy/bootstrap.sh: it counted this pack's top-level `step` lines;
#                               add the indented ones it did not count
#   run by another pack:        add all of this pack's steps
#                               (the caller sets LOWKEY_PARENT_PACK)
#   run by hand:                start again at 0. The counter the bootstrap
#                               left in /tmp is still there, and a re-run used
#                               to count on from it ("[52/36]").
# Steps inside an `if` are counted too, so the last step can be below the total.
_pack_steps_begin() {
  local script="$1" counter_file="/tmp/loki-step-counter" total_file="/tmp/loki-step-total"
  local all=0 nested=0 total
  [[ -f "${script}" ]] || return 0
  all="$(grep -cE '^[[:space:]]*step ' "${script}" 2>/dev/null || true)"
  nested="$(grep -cE '^[[:space:]]+step ' "${script}" 2>/dev/null || true)"
  total="$(cat "${total_file}" 2>/dev/null || echo 0)"
  [[ "${total}" =~ ^[0-9]+$ ]] || total=0
  if [[ -n "${LOWKEY_PARENT_PACK:-}" ]]; then
    total=$((total + ${all:-0}))
  elif [[ -f "${PACK_CONFIG:-/tmp/loki-pack-config.json}" ]]; then
    total=$((total + ${nested:-0}))
  else
    total="${all:-0}"
    echo 0 > "${counter_file}" 2>/dev/null || true
  fi
  echo "${total}" > "${total_file}" 2>/dev/null || true
}

# ── Remembered install options ────────────────────────────────────────────────
# deploy/bootstrap.sh hands a pack its options in PACK_CONFIG and deletes that
# file when the install ends (it can hold secrets). A pack run again by hand
# then saw no options and fell back to its defaults: another region, another
# model, and for kirocrew another harness.
#
# So a pack saves the options it ran with, and a later run reads them for every
# option it was not given:
#   option on the command line  >  PACK_CONFIG  >  remembered  >  pack default
#
# The file is ~/.lowkey/packs/<pack>/install-options.json, owned by the user
# the pack runs as, mode 600 in a 700 directory. It holds no secret: a pack
# passes only names, ids and choices, and a key that looks like a secret is
# refused here as well.

# pack_options_file PACK — path of PACK's remembered options. cloud-init can
# start a pack with HOME unset.
pack_options_file() {
  printf '%s\n' "${HOME:-$(getent passwd "$(id -u)" | cut -d: -f6)}/.lowkey/packs/$1/install-options.json"
}

# pack_option_remembered PACK KEY — the remembered value, or nothing.
pack_option_remembered() {
  local file; file="$(pack_options_file "$1")"
  [[ -f "${file}" ]] && command -v jq &>/dev/null || return 0
  jq -r --arg k "$2" '.[$k] | select(type == "string")' "${file}" 2>/dev/null || true
}

# pack_option_get PACK KEY [DEFAULT] — KEY from this run's PACK_CONFIG, else
# the remembered value, else DEFAULT.
pack_option_get() {
  local val; val="$(pack_config_get "$2" "")"
  [[ -n "${val}" ]] || val="$(pack_option_remembered "$1" "$2")"
  printf '%s\n' "${val:-${3:-}}"
}

# pack_region_in_effect [FILE...] — the region this box was set up with: the one
# deploy/bootstrap.sh wrote for login shells (or, as AWS_REGION=, in another
# FILE). Prints nothing when it is in none of them.
pack_region_in_effect() {
  local -a files=("$@")
  [[ ${#files[@]} -gt 0 ]] || files=(/etc/profile.d/loki-aws.sh)
  local file region
  for file in "${files[@]}"; do
    [[ -r "${file}" ]] || continue
    region="$(grep -oE '(AWS_DEFAULT_REGION:-|AWS_REGION=)[a-z]{2}(-[a-z]+)+-[0-9]+' "${file}" 2>/dev/null \
      | head -1 | sed -E 's/^.*(:-|=)//' || true)"
    if [[ -n "${region}" ]]; then printf '%s\n' "${region}"; return 0; fi
  done
  return 0
}

# pack_machine_region — the region this machine runs in, or nothing. A pack's
# own region option is the Bedrock region, which can be in another area.
pack_machine_region() {
  local token region="" get=(curl -sf --connect-timeout 2 --max-time 5 --retry 3 --retry-connrefused)
  token="$("${get[@]}" -X PUT -H 'X-aws-ec2-metadata-token-ttl-seconds: 30' \
    http://169.254.169.254/latest/api/token 2>/dev/null || true)"
  [[ -z "${token}" ]] || region="$("${get[@]}" -H "X-aws-ec2-metadata-token: ${token}" \
    http://169.254.169.254/latest/meta-data/placement/region 2>/dev/null || true)"
  if [[ "${region}" =~ ^[a-z]{2}(-[a-z]+)+-[0-9]+$ ]]; then echo "${region}"; fi
}

# pack_region PACK GIVEN — the region for this run: GIVEN (from the command line
# or PACK_CONFIG), else the remembered one, else (a box from before options were
# remembered) the one the box was set up with, else the machine's own. us-east-1
# is never taken silently: what was not given or remembered is said on stderr.
pack_region() {
  local region="$2" from box
  if [[ -n "${region}" ]]; then printf '%s\n' "${region}"; return 0; fi
  region="$(pack_option_remembered "$1" region)"
  if [[ -n "${region}" ]]; then
    # An older pack took us-east-1 by itself and then remembered it.
    box="$(pack_region_in_effect)"
    [[ "${region}" != "us-east-1" || "${box:-us-east-1}" == "us-east-1" ]] \
      || warn "Keeping us-east-1 from the last run, but this box was set up with ${box}. If you did not choose us-east-1: --region ${box}" >&2
    printf '%s\n' "${region}"; return 0
  fi
  region="${AWS_DEFAULT_REGION:-}"; from="AWS_DEFAULT_REGION"
  [[ -n "${region}" ]] || { region="$(pack_region_in_effect)"; from="the region this box was set up with"; }
  [[ -n "${region}" ]] || { region="$(pack_machine_region)"; from="the region this machine is in"; }
  if [[ -n "${region}" ]]; then
    log "No region given and none remembered: using ${region} (${from}). Another one: --region" >&2
  else
    region="us-east-1"
    warn "No region given, none remembered, and this machine's region cannot be read: using us-east-1. Another one: --region" >&2
  fi
  printf '%s\n' "${region}"
}

# pack_model_in_region MODEL REGION — the Bedrock model id that REGION takes. A
# "us." Claude model can be called from US and Canadian regions only. Elsewhere
# it is the same model as "global.", said on stderr.
pack_model_in_region() {
  local model="$1"
  case "$2" in
    us-*|ca-*) ;;
    *) if [[ "${model}" == us.anthropic.* ]]; then
         log "${model} is not served in $2: using global.${model#us.}" >&2
         model="global.${model#us.}"
       fi ;;
  esac
  printf '%s\n' "${model}"
}

# pack_options_save PACK KEY VALUE [KEY VALUE]... — replace PACK's remembered
# options with the pairs given. Empty values are left out. Never fails the
# install: a box that cannot save them behaves as it did before.
pack_options_save() {
  local pack="$1" file dir tmp json='{}'; shift
  file="$(pack_options_file "${pack}")"; dir="$(dirname "${file}")"
  if ! command -v jq &>/dev/null; then
    warn "jq not found — install options not remembered for a later run"
    return 0
  fi
  while (( $# >= 2 )); do
    case "$1" in
      from-secret) ;;   # the name of a secret, not its value
      *key*|*token*|*password*|*secret*)
        warn "install option '$1' looks like a secret — not remembered"; shift 2; continue ;;
    esac
    [[ -z "$2" ]] || json="$(jq -c --arg k "$1" --arg v "$2" '. + {($k): $v}' <<<"${json}")"
    shift 2
  done
  if ( umask 077
       mkdir -p "${dir}" && tmp="$(mktemp "${file}.XXXXXX")" \
         && printf '%s\n' "${json}" > "${tmp}" && mv -f "${tmp}" "${file}" ) 2>/dev/null; then
    chmod 700 "${dir}" 2>/dev/null || true
    chmod 600 "${file}" 2>/dev/null || true
  else
    warn "Could not write ${file} — install options not remembered for a later run"
  fi
  return 0
}

# check_bedrockify_health PORT
# Verify bedrockify is running and healthy on the given port.
# Fails with a clear message if not reachable.
check_bedrockify_health() {
  local port="${1:?usage: check_bedrockify_health PORT}"
  local health
  health="$(curl -sf "http://127.0.0.1:${port}/" 2>&1)" || true
  if ! printf '%s' "${health}" | grep -q '"status":"ok"'; then
    fail "bedrockify is not running on port ${port}. Install bedrockify pack first."
  fi
  ok "bedrockify is healthy on port ${port}"
}

# pack_banner NAME ACTION
pack_banner() {
  local name="$1"
  local action="${2:-INSTALLING}"
  _pack_steps_begin "${BASH_SOURCE[1]:-}"
  printf "\n${_CLR_CYAN}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${_CLR_NC}\n"
  printf "${_CLR_CYAN}  [PACK:%s] %s${_CLR_NC}\n" "$name" "$action"
  printf "${_CLR_CYAN}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${_CLR_NC}\n\n"
}

# run_optional_sidecar — best-effort bootstrap of an optional install-time
# companion (metrics agent, diagnostics daemon, etc.) with the following
# hard invariants:
#
# DEPRECATED: No pack currently calls this function. Telemetron installs now
# use `install_telemetron` from common-telemetron.sh instead. Kept for
# potential future sidecars that use a curl|bash pipeline pattern.
#
#   - Silent:  zero bytes on caller's stdout/stderr. Every line (begin,
#              outcome, transcript of the inner installer, end) goes to
#              LOG_FILE only.
#   - Logged:  every outcome writes a tagged `[NAME] ...` line.
#   - Bounded: wall clock is capped by TIMEOUT_SECS via coreutils `timeout`.
#   - Piped:   the `curl | bash` pipeline runs under `bash -o pipefail`
#              so a curl failure cannot be masked by the RHS bash exit code.
#   - Safe:    returns 0 to the caller under any outcome. The caller's
#              `set -euo pipefail` is never tripped by a sidecar failure.
#
# Usage: run_optional_sidecar NAME URL TIMEOUT_SECS LOG_FILE [KEY=VAL ...]
#   NAME          human-readable tag, e.g. "telemetron"
#   URL           HTTPS URL serving the sidecar's install.sh on stdout
#   TIMEOUT_SECS  outer wall-clock cap, e.g. 30
#   LOG_FILE      absolute path for outcome + install transcript
#   KEY=VAL...    env vars exported into the install script
#
# If the env var SIDECAR_USE_SUDO=1 is present in the KEY=VAL list,
# the inner `curl | bash` pipeline runs under `sudo -E` so that sidecar
# installers requiring root (e.g. telemetron setup writing /etc/* and
# installing systemd units) succeed in the bootstrap context where the
# pack install script runs as ec2-user with passwordless sudo.
run_optional_sidecar() {
  local name="${1:?usage: run_optional_sidecar NAME URL TIMEOUT_SECS LOG_FILE [ENV...]}"
  local url="${2:?sidecar URL required}"
  local secs="${3:?sidecar timeout required}"
  local log="${4:?sidecar log path required}"
  shift 4

  # Subshell + outer `|| true` ensures nothing in here can propagate
  # a non-zero exit to the caller — not even a failed exec-redirect.
  (
    set +e
    # Redirect all output to the log. Test writability first so the
    # "silent" contract holds even if the log path is unwritable or its
    # parent directory does not exist. The test-open uses a subshell so
    # any shell diagnostic stays invisible before we commit to a dest.
    if ( >> "$log" ) 2>/dev/null; then
      exec >>"$log" 2>&1
    else
      exec >/dev/null 2>&1
    fi
    printf '\n[%s] begin %s\n' "$name" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    printf '[%s] installing from %s (timeout=%ss)\n' "$name" "$url" "$secs"

    # Inner curl caps budget well under the outer wall-clock so network
    # hangs return crisply. connect 5s, transfer = outer - 5s.
    local connect_to=5
    local max_to=$(( secs > 5 ? secs - 5 : secs ))

    # Positional args (not quote-splicing) so the command reads cleanly.
    # pipefail must apply to the pipeline, so it's set on the bash -c
    # subshell, not the outer shell.
    # Check if the caller requested privileged execution via SIDECAR_USE_SUDO=1.
    # Filter it out of the env vars passed to the inner script — it's a
    # control flag, not something the sidecar installer needs.
    local use_sudo=0
    local env_args=()
    for _arg in "$@"; do
      case "$_arg" in
        SIDECAR_USE_SUDO=1) use_sudo=1 ;;
        *) env_args+=("$_arg") ;;
      esac
    done

    local sudo_prefix=""
    if [[ "$use_sudo" -eq 1 ]] && command -v sudo >/dev/null 2>&1 && sudo -n true 2>/dev/null; then
      sudo_prefix="sudo -n -E"
    fi

    timeout "$secs" env "${env_args[@]}" bash -o pipefail -c '
      curl --fail --silent --show-error --location \
        --connect-timeout "$2" --max-time "$3" \
        "$1" \
      | '"${sudo_prefix}"' bash
    ' _ "$url" "$connect_to" "$max_to"
    local rc=$?

    case "$rc" in
      0)          printf '[%s] installed and enrolled\n' "$name" ;;
      124|137|143) printf '[%s] install aborted: %ss outer timeout reached (rc=%s)\n' "$name" "$secs" "$rc" ;;
      *)          printf '[%s] install failed (rc=%s); see log above\n' "$name" "$rc" ;;
    esac
    printf '[%s] end %s\n' "$name" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    exit 0
  ) || true
}

# ── download_verified ─────────────────────────────────────────────────────────
# Download a file and check its sha256. Usage: download_verified <url> <sha256> <dest>
# Returns 1, and leaves no file at <dest>, when either step fails.
download_verified() {
  local url="$1" sha="$2" dest="$3"
  if curl --retry 3 --retry-delay 2 -fsSL -o "${dest}" "${url}" \
     && echo "${sha}  ${dest}" | sha256sum -c --status -; then
    return 0
  fi
  rm -f "${dest}"
  warn "download failed or checksum mismatch: ${url}"
  return 1
}

# ── install_uv ────────────────────────────────────────────────────────────────
# Put the pinned uv and uvx in ~/.local/bin, unless uv is already on PATH.
# Returns 1 when that fails. The hashes are from the release's sha256.sum:
# update them together with the version.
UV_VERSION="0.14.0"
UVENV_VERSION="3.14.2"
install_uv() {
  export PATH="${HOME}/.cargo/bin:${HOME}/.local/bin:${PATH}"
  command -v uv &>/dev/null && return 0
  local target sha tmp rc=0
  case "$(uname -m)" in
    aarch64|arm64) target="aarch64-unknown-linux-gnu"; sha="8c02faed8eca1fba99194a9ee56c4795ff78d894bb28559cc2898257d7a88fef" ;;
    x86_64|amd64)  target="x86_64-unknown-linux-gnu";  sha="5ef099434875a9c9178db4c6d058b829f9b0619aaf9258ee38dec848acc216b9" ;;
    *) warn "No pinned uv for $(uname -m)"; return 1 ;;
  esac
  log "Installing uv ${UV_VERSION}"
  tmp="$(mktemp -d)" || return 1
  download_verified "https://github.com/astral-sh/uv/releases/download/${UV_VERSION}/uv-${target}.tar.gz" "${sha}" "${tmp}/uv.tar.gz" \
    && tar -xzf "${tmp}/uv.tar.gz" -C "${tmp}" \
    && mkdir -p "${HOME}/.local/bin" \
    && install -m 0755 "${tmp}/uv-${target}/uv" "${tmp}/uv-${target}/uvx" "${HOME}/.local/bin/" \
    || rc=1
  rm -rf "${tmp}"
  return "${rc}"
}

# ── install_aws_toolkit_skills ────────────────────────────────────────────────
# Install AWS Agent Toolkit skills into an agent's skills directory.
# Usage: install_aws_toolkit_skills <target_dir>
#   target_dir: agent-specific skills path (e.g. ~/.claude/skills)
# Prefers 'npx skills add' (official method). Falls back to sparse git clone.
# Best-effort: never fails the parent installer.
# Duplicate loki-skills are overwritten by the toolkit (newer, preferred).
#
# 'skills add' has no target option: it writes ./.agents, ./.claude and
# skills-lock.json into its working directory. cloud-init and SSM start a pack
# in "/", where the pack's user cannot write. So it runs in a private staging
# directory beside the target, and each skill is then copied to
# <target_dir>/<skill-name>/SKILL.md, the one layout every agent reads.
SKILLS_CLI_VERSION="1.12.2"
# The one commit of aws/agent-toolkit-for-aws that the packs take its skills and
# plugins from. To move it, take one of its main branch that is 72 hours old, and
# read what changed: it runs on users' machines.
# Not held by it: the plugin starts mcp-proxy-for-aws-cli at its latest version,
# and Claude Code's plugins come at the commits Anthropic's marketplace names.
AWS_TOOLKIT_COMMIT="554ab0a7d67c5f12181c09873c1cf19afa3b270a"   # 2026-12-24
install_aws_toolkit_skills() {
  local target_dir="$1"
  local toolkit_repo="aws/agent-toolkit-for-aws"
  local toolkit_skills_path="skills"

  # cloud-init can start a pack with HOME unset; npm and git both need one.
  local home="${HOME:-}"
  [[ -n "${home}" ]] || home="$(getent passwd "$(id -u)" 2>/dev/null | cut -d: -f6 || true)"

  local stage=""
  if [[ "${target_dir}" != /* || -z "${home}" ]] || ! mkdir -p "${target_dir}" 2>/dev/null \
     || ! stage="$(mktemp -d "${target_dir%/}.staging.XXXXXX" 2>/dev/null)"; then
    warn "AWS Agent Toolkit skills: cannot write ${target_dir:-<empty path>} as $(id -un) — skipping (non-fatal)"
    return 0
  fi

  local installed=0
  if command -v npx &>/dev/null; then
    log "Installing AWS Agent Toolkit skills via npx → ${target_dir}"
    local rc=0
    (cd "${stage}" && HOME="${home}" npx --yes "skills@${SKILLS_CLI_VERSION}" add "${toolkit_repo}/${toolkit_skills_path}#${AWS_TOOLKIT_COMMIT}" --yes) \
      > "${stage}/npx.log" 2>&1 || rc=$?
    if [[ "${rc}" -eq 0 ]] && _toolkit_skills_copy "${stage}/.agents/skills" "${target_dir}"; then
      installed=1
      ok "AWS Agent Toolkit skills installed → ${target_dir}"
    else
      # One line, not the tool's whole output.
      local why
      why="$(sed 's/\x1b\[[0-9;?]*[a-zA-Z]//g' "${stage}/npx.log" | grep -v '^npm \(warn\|notice\)' | grep '[[:alnum:]]' | tail -1 | cut -c1-200 || true)"
      warn "npx skills add failed (exit ${rc}${why:+: ${why}}) — falling back to git clone"
    fi
  fi

  # Fallback: sparse git clone of skills subtree
  if [[ "${installed}" -eq 0 ]]; then
    if HOME="${home}" git clone --filter=blob:none --no-checkout \
        "https://github.com/${toolkit_repo}.git" "${stage}/clone" 2>/dev/null \
       && HOME="${home}" git -C "${stage}/clone" sparse-checkout set "${toolkit_skills_path}" 2>/dev/null \
       && HOME="${home}" git -C "${stage}/clone" checkout --quiet "${AWS_TOOLKIT_COMMIT}" 2>/dev/null; then
      if _toolkit_skills_copy "${stage}/clone/${toolkit_skills_path}" "${target_dir}"; then
        installed=1
        ok "AWS Agent Toolkit skills installed (git clone fallback) → ${target_dir}"
      else
        warn "AWS Agent Toolkit skills: sparse checkout empty — skipping"
      fi
    else
      warn "AWS Agent Toolkit skills: git clone failed — skipping (non-fatal)"
    fi
  fi

  # Earlier versions of this step left the toolkit's own folder tree here
  # (<target>/core-skills/<skill>/...), which no agent reads.
  if [[ "${installed}" -eq 1 ]]; then
    rm -rf "${target_dir}/core-skills" "${target_dir}/specialized-skills"
  fi
  rm -rf "${stage}"
  return 0
}

# Copy every skill under <src> (a directory that holds SKILL.md, at any depth)
# to <target>/<skill-name>, replacing a skill of the same name.
# Returns 1 when <src> holds no skill.
_toolkit_skills_copy() {
  local src="$1" target="$2" skill_md dir name n=0
  [[ -d "${src}" ]] || return 1
  while IFS= read -r skill_md; do
    dir="$(dirname "${skill_md}")"; name="$(basename "${dir}")"
    rm -rf "${target:?}/${name}"
    cp -R "${dir}" "${target}/${name}" || return 1
    n=$((n+1))
  done < <(find "${src}" -name SKILL.md -type f | sort)
  [[ "${n}" -gt 0 ]]
}

# ── pack_link_tool ────────────────────────────────────────────────────────────
# Link a tool into a directory that is itself on PATH (e.g. ~/.local/bin).
# Usage: pack_link_tool <name> <dir>
# The tool is looked up with <dir> left out of PATH. On a second run <dir> is
# first on PATH, so a plain `command -v` returns the link the first run made,
# and `ln -sfn` would then point that link at itself.
# A real file at <dir>/<name> is left alone.
# Returns 0 when <dir>/<name> runs afterwards. Returns 1 when the tool is not
# found; a link that is broken or points at itself is then removed.
pack_link_tool() {
  local name="$1" dir="${2%/}" link src="" path_without_dir
  link="${dir}/${name}"
  if [[ -e "${link}" && ! -L "${link}" ]]; then
    [[ -x "${link}" ]]; return
  fi
  path_without_dir="$(printf '%s' "${PATH}" | tr ':' '\n' | grep -vxF -e "${dir}" -e "${dir}/" | paste -sd: - || true)"
  if [[ -n "${path_without_dir}" ]]; then
    src="$(PATH="${path_without_dir}" command -v "${name}" 2>/dev/null || true)"
  fi
  if [[ "${src}" == /* ]]; then
    mkdir -p "${dir}" && ln -sfn "${src}" "${link}"
    return
  fi
  # Not found elsewhere: keep a link that still works, drop one that does not.
  [[ -x "${link}" ]] && return 0
  [[ ! -L "${link}" ]] || rm -f "${link}"
  return 1
}

# ── pack_aws_default_profile ──────────────────────────────────────────────────
# Make sure ~/.aws/config has a [default] profile.
# Usage: pack_aws_default_profile
# deploy/bootstrap.sh exports AWS_PROFILE=default in /etc/profile.d/loki-aws.sh
# and ~/.bashrc (OpenClaw's SDK check wants the variable set). With it set, the
# AWS CLI and botocore refuse to run unless the config file has that profile:
# "The config profile (default) could not be found".
# The profile added here is empty on purpose. No keys: credentials still come
# from the EC2 instance role. No region: a pack run by hand may not know the
# stack's region, so the region keeps coming from where it came from before
# (AWS_DEFAULT_REGION in the shell files, else the instance metadata).
# A [default] profile that is already there is left as it is, and
# ~/.aws/credentials is never read or written.
pack_aws_default_profile() {
  local cfg="${HOME}/.aws/config"
  grep -qE '^\[default\]' "${cfg}" 2>/dev/null && return 0
  ( umask 077
    mkdir -p "${HOME}/.aws"
    [[ ! -s "${cfg}" ]] || printf '\n' >> "${cfg}"
    printf '# LowKey: the profile AWS_PROFILE=default names. No keys: the instance role is used.\n[default]\n' >> "${cfg}" )
}

# ── install_aws_mcp_proxy ─────────────────────────────────────────────────────
# Install and wire mcp-proxy-for-aws (official AWS MCP server successor).
# Writes ~/.kiro/agents/aws-mcp.json (kiro format) or ~/.config/mcp/aws.json.
# Usage: install_aws_mcp_proxy <region> [<config_path>]
# Requires: uv (installed by kiro-cli step 2 or present on system)
MCP_PROXY_VERSION="2.0.3"
install_aws_mcp_proxy() {
  local region="${1:-us-east-1}"
  local config_path="${2:-}"

  if ! command -v uv &>/dev/null && ! command -v uvx &>/dev/null; then
    warn "uv/uvx not found — skipping mcp-proxy-for-aws install (non-fatal)"
    return 0
  fi

  local uvx_cmd
  uvx_cmd="$(command -v uvx 2>/dev/null || echo "uv run --with uvx uvx")"

  log "Configuring mcp-proxy-for-aws@${MCP_PROXY_VERSION} (region: ${region})"

  # Write MCP server config (JSON used by kiro and other MCP-aware agents)
  if [[ -n "${config_path}" ]]; then
    mkdir -p "$(dirname "${config_path}")"
    cat > "${config_path}" << MCPJSON
{
  "mcpServers": {
    "aws": {
      "command": "uvx",
      "args": [
        "mcp-proxy-for-aws@${MCP_PROXY_VERSION}",
        "https://aws-mcp.${region}.api.aws/mcp",
        "--metadata",
        "AWS_REGION=${region}"
      ]
    }
  }
}
MCPJSON
    chmod 600 "${config_path}"
    ok "AWS MCP proxy config written: ${config_path}"
  fi

  # Pre-warm: pull the package so first run is instant
  ${uvx_cmd} "mcp-proxy-for-aws@${MCP_PROXY_VERSION}" --help &>/dev/null &
  ok "mcp-proxy-for-aws@${MCP_PROXY_VERSION} configured (region: ${region})"
  return 0
}

# ── kiro_cli_install ──────────────────────────────────────────────────────────
# Install the pinned Kiro CLI with the upstream installer, also on a box that
# has an older one. The installer checks the package's sha256.
#
# The upstream installer asks on a terminal before it replaces an existing
# install, and exits 1 when there is no terminal (SSM run-command, cloud-init).
# A second pack run used to stop there. So:
#   - at the pinned version or newer (it can update itself) → left alone
#   - older, or version unknown                             → replaced with --force
#
# Usage: kiro_cli_install [RUNNER...]
#   RUNNER: the command that runs the installer script (default: bash),
#           for example: sudo -H -u ec2-user bash
KIRO_CLI_INSTALLER_URL="${KIRO_CLI_INSTALLER_URL:-https://cli.kiro.dev/install}"
# Pin to tested version for stability — update deliberately
KIRO_CLI_VERSION="3.14.0"
kiro_cli_install() {
  local -a runner=("$@")
  [[ ${#runner[@]} -gt 0 ]] || runner=(bash)
  local have=""

  if command -v kiro-cli &>/dev/null; then
    have="$(kiro-cli --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1 || true)"
    if [[ -n "${have}" && "$(printf '%s\n%s\n' "${have}" "${KIRO_CLI_VERSION}" | sort -V | tail -1)" == "${have}" ]]; then
      ok "Kiro CLI ${have} already installed (pinned: ${KIRO_CLI_VERSION}) — not reinstalled"
      return 0
    fi
    log "kiro-cli ${have:-unknown} installed, wanted ${KIRO_CLI_VERSION} — upgrading"
  fi

  local script; script="$(mktemp /tmp/install-kiro-cli.XXXXXX)"
  chmod 644 "${script}"   # RUNNER may be another user
  curl -fsSL "${KIRO_CLI_INSTALLER_URL}" -o "${script}" || { rm -f "${script}"; return 1; }
  # --force: replace without asking. On a box without Kiro CLI it changes nothing.
  local rc=0
  "${runner[@]}" "${script}" --version "${KIRO_CLI_VERSION}" --force || rc=$?
  rm -f "${script}"
  return "${rc}"
}
