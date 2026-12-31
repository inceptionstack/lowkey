#!/usr/bin/env bash
# Lowkey Agent — One-Shot Installer
# Usage: curl -sfL https://raw.githubusercontent.com/inceptionstack/lowkey/main/install.sh -o ~/lowkey-install.sh && bash ~/lowkey-install.sh
# Flags: --non-interactive / -y  Accept all defaults, minimal prompts
#        --pack <name>           Pre-select agent pack (e.g. --pack claude-code, --pack openclaw)
#        --method <m>            Pre-select deploy method: cfn
#        --debug-in-repo         Copy local repo to /tmp instead of cloning (for local testing)

# Require bash — printf -v and other bashisms won't work in dash/sh
if [ -z "${BASH_VERSION:-}" ]; then
  echo "This script requires bash. Run with: bash $0" >&2; exit 1
fi

set -euo pipefail

# Save original dir before changing (needed for --debug-in-repo)
_ORIG_DIR="$(pwd)"
# Ensure we run from a safe CWD — avoid interference from local .env, direnv, etc.
# (--debug-in-repo will cd back after arg parsing)
cd "$HOME" 2>/dev/null || cd /tmp

export AWS_PAGER=""
export PAGER=""

# Persistent log file for debugging (survives script exit)
# It is in the home folder, not in /tmp: other users can make files there first.
INSTALL_LOG="${HOME}/.lowkey/install.log"
{ mkdir -p "${INSTALL_LOG%/*}" && : > "$INSTALL_LOG"; } 2>/dev/null || INSTALL_LOG=$(mktemp)
chmod 600 "$INSTALL_LOG" 2>/dev/null || true
INSTALL_LOG_KEEP_DIR="${HOME}/.lowkey/logs"
INSTALL_LOG_KEEP=""

# ── Install log ─────────────────────────────────────────────────────────────
# Every user-facing message, step transition, AWS CLI call (with exit code) and,
# on a fatal error, the failing command/line/function stack go to $INSTALL_LOG.
# Secrets never reach the file: values registered with log_register_secret are
# masked verbatim, and common secret shapes are masked by pattern as a backstop.
_LOG_SECRETS=""
log_register_secret() {
  # Very short values would mask unrelated text; real secrets are long.
  if [[ ${#1} -ge 8 ]]; then
    _LOG_SECRETS="${_LOG_SECRETS}${1}"$'\n'
  fi
  return 0
}
_LOG_SECRET_NAME='([Aa][Pp][Ii][_-]?[Kk][Ee][Yy]|[Tt][Oo][Kk][Ee][Nn]|[Ss][Ee][Cc][Rr][Ee][Tt]|[Pp][Aa][Ss][Ss][Ww]([Oo][Rr][Dd])?)'
_log_redact() {
  local s="$1" secret
  if [[ -n "$_LOG_SECRETS" ]]; then
    while IFS= read -r secret; do
      [[ -n "$secret" ]] && s="${s//"$secret"/<redacted>}"
    done <<< "$_LOG_SECRETS"
  fi
  printf '%s\n' "$s" | sed -E \
    -e "s/$(printf '\033')\[[0-9;]*[A-Za-z]//g" \
    -e "s/(ParameterKey=[A-Za-z_]*${_LOG_SECRET_NAME}[A-Za-z_]*,ParameterValue=)[^ ]*/\\1<redacted>/g" \
    -e "s/([A-Za-z_-]*${_LOG_SECRET_NAME}[A-Za-z_-]*(=|\": *\"))[^ ,\"&']+/\\1<redacted>/g" \
    -e 's/eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+/<redacted-jwt>/g' \
    -e 's/sk-[A-Za-z0-9_-]{16,}/sk-<redacted>/g' \
    -e 's/[0-9]{6,}:[A-Za-z0-9_-]{25,}/<redacted-bot-token>/g' \
    -e 's/(AKIA|ASIA)[0-9A-Z]{16}/\1<redacted>/g'
}
_ilog() {
  local level="$1"; shift
  _log_redact "$(date -u '+%Y-%m-%dT%H:%M:%SZ') [${level}] $*" >> "$INSTALL_LOG" 2>/dev/null || true
}

aws() {
  local rc=0
  command aws --no-cli-pager "$@" || rc=$?
  _ilog AWS "aws $* -> rc=${rc}"
  return "$rc"
}

# Record where a fatal error happened. Fires in subshells too (set -E); those
# are logged as TRACE because a failure inside $(...) is often handled by the
# caller. A main-shell ERR under set -e is the command that ends the run.
_FATAL_ERR=""
_on_err() {
  local rc="$1" cmd="$2" line="$3" i stack=""
  for ((i = 1; i < ${#FUNCNAME[@]}; i++)); do
    stack+="${FUNCNAME[$i]}:${BASH_LINENO[$((i - 1))]} "
  done
  if [[ "${BASH_SUBSHELL:-0}" -gt 0 ]]; then
    _ilog TRACE "command failed in subshell (rc=${rc}) at line ${line}: ${cmd} [${stack% }]"
  else
    _FATAL_ERR="install.sh line ${line} (rc=${rc}) in ${stack% }: ${cmd}"
    _ilog ERROR "$_FATAL_ERR"
  fi
}
set -E
trap '_on_err "$?" "$BASH_COMMAND" "$LINENO"' ERR

show_debug_locations() {
  echo -e "\033[1;33m  Debug info:\033[0m" >&2
  if [[ -n "${_FATAL_ERR:-}" ]]; then
    echo -e "\033[1;33m    Failed at:      $(_log_redact "$_FATAL_ERR")\033[0m" >&2
  fi
  if [[ -s "${INSTALL_LOG:-}" ]]; then
    echo -e "\033[1;33m    Installer log:  ${INSTALL_LOG}\033[0m" >&2
  fi
  if [[ -n "${INSTALL_LOG_KEEP:-}" && -s "$INSTALL_LOG_KEEP" ]]; then
    echo -e "\033[1;33m    Saved copy:     ${INSTALL_LOG_KEEP}\033[0m" >&2
  fi
  if [[ -n "${CLONE_DIR:-}" && "${CLONE_DIR}" == /tmp/* && -d "$CLONE_DIR" ]]; then
    echo -e "\033[1;33m    Clone dir:      ${CLONE_DIR}\033[0m" >&2
  fi
}

# Secret-bearing temp files, registered so an interrupt can shred them.
# Newline-delimited string rather than an array: this script runs under
# `set -u` and on bash 3.2, where expanding an empty array is an error.
# mktemp paths never contain newlines, so the delimiter is safe.
_SECRET_TMP_FILES=""

register_secret_tmpfile() {
  _SECRET_TMP_FILES="${_SECRET_TMP_FILES}${1}"$'\n'
}

purge_secret_tmpfiles() {
  if [[ -z "${_SECRET_TMP_FILES:-}" ]]; then
    return 0
  fi
  local f
  while IFS= read -r f; do
    if [[ -n "$f" ]]; then
      rm -f "$f" 2>/dev/null || true
    fi
  done <<< "$_SECRET_TMP_FILES"
  _SECRET_TMP_FILES=""
}

# Ctrl-C: shred secret temp files, kill background jobs and exit immediately
cleanup_on_interrupt() {
  # Ignore INT and TERM from here on. The kill below signals this shell's own
  # process group, this shell included: with the trap still set, each TERM
  # re-entered this function until bash ran out of stack (exit 139, core dump).
  trap '' INT TERM
  echo -e "\n\033[0;31m✗ Cancelled\033[0m" >&2
  # Shred first: `kill -- -$$` below can take this shell down with the group,
  # and a plaintext token must not outlive the installer in /tmp.
  purge_secret_tmpfiles
  # Kill all child processes (gum, tee, etc.)
  kill -- -$$ 2>/dev/null || kill 0 2>/dev/null
  exit 130
}
trap cleanup_on_interrupt INT TERM

persist_install_log() {
  [[ -s "$INSTALL_LOG" ]] || return 0
  mkdir -p "$INSTALL_LOG_KEEP_DIR" 2>/dev/null && chmod 700 "$INSTALL_LOG_KEEP_DIR" 2>/dev/null || return 0
  INSTALL_LOG_KEEP="${INSTALL_LOG_KEEP_DIR}/install-$(date -u '+%Y%m%d-%H%M%S')-$$.log"
  cp "$INSTALL_LOG" "$INSTALL_LOG_KEEP" 2>/dev/null && chmod 600 "$INSTALL_LOG_KEEP" 2>/dev/null || INSTALL_LOG_KEEP=""
  # Keep the 20 most recent logs.
  ls -1t "$INSTALL_LOG_KEEP_DIR"/install-*.log 2>/dev/null | tail -n +21 | while IFS= read -r old; do rm -f "$old"; done
  return 0
}

# Always show debug info on non-zero exit (EXIT trap is more reliable than ERR)
trap '
  exit_code=$?
  purge_secret_tmpfiles
  if [[ $exit_code -ne 0 ]]; then
    _ilog FATAL "installer exiting with code ${exit_code} during step ${_TELEM_CURRENT_STEP:-unknown}: ${_FATAL_ERR:-no failing command recorded}"
  else
    _ilog INFO "installer finished successfully"
  fi
  persist_install_log
  if [[ $exit_code -ne 0 ]]; then
    # 130 is a Ctrl-C: cleanup_on_interrupt already printed the cancel line.
    if [[ $exit_code -ne 130 ]]; then
      echo -e "\n\033[0;31m✗ Installer failed (exit code $exit_code)\033[0m" >&2
      show_debug_locations
    fi
    if [[ -z "${_TELEM_FINAL_STATE:-}" ]]; then
      # Telemetry: report failure (silently, never blocks >2s)
      _telem_install_failed "$exit_code" "${_TELEM_CURRENT_STEP:-unknown}" 2>/dev/null || true
    fi
  fi
  rm -f "${_TELEM_QUEUE:-}" 2>/dev/null || true
' EXIT

# Track which step we're in (for failure attribution in telemetry)
_TELEM_CURRENT_STEP="init"

REPO_URL="https://github.com/inceptionstack/lowkey.git"
DOCS_URL="https://github.com/inceptionstack/lowkey/wiki"
# Template URL deferred: REPO_BRANCH may not be set yet at this point (set later
# during branch detection around line ~817). We use a function to resolve at call time.
TEMPLATE_RAW_URL=""  # populated by get_template_url()
get_template_url() {
  echo "https://raw.githubusercontent.com/inceptionstack/lowkey/${REPO_BRANCH:-main}/deploy/cloudformation/template.yaml"
}
SSM_DOC_NAME=""
INSTALLER_VERSION="0.5.330"

# ── Telemetry ────────────────────────────────────────────────────────────
# Fire-and-forget telemetry. Opt-out: LOWKEY_TELEMETRY=0 / DO_NOT_TRACK=1
# / ~/.lowkey/telemetry-off. 2s hard timeout, silent on every failure,
# never blocks install. Payloads documented at:
#   https://docs.lowkey.run/reference/telemetry-privacy
#   https://docs.lowkey.run/reference/telemetry-schema

# Safe no-op fallbacks first — overwritten below. Keeps install hooks
# defined under set -euo pipefail even if something in the block below
# fails to load (e.g. partial download).
_TELEM_LIB_READY=0
_TELEM_FINAL_STATE=""
_telem_install_started()    { :; }
_telem_pack_selected()      { :; }
_telem_method_selected()    { :; }
_telem_deploy_started()     { :; }
_telem_deploy_completed()   { :; }
_telem_bootstrap_completed(){ :; }
_telem_install_completed()  { :; }
_telem_install_failed()     { :; }
_telem_event()              { :; }

# ── Telemetry implementation ─────────────────────────────────────────
# All functions below are prefixed _telem_ to avoid collisions.
# Fire-and-forget, 2-second timeouts, silent on every failure.
# Opt-out: LOWKEY_TELEMETRY=0 | DO_NOT_TRACK=1 | ~/.lowkey/telemetry-off

# ── Config ──────────────────────────────────────────────────────────────
_TELEM_ENDPOINT="${LOWKEY_TELEMETRY_URL:-https://telemetry.loki.run}"
_TELEM_TIMEOUT=2          # seconds — curl connect + transfer
_TELEM_LOG="$INSTALL_LOG"
_TELEM_QUEUE=""           # per-process event queue (NDJSON), made by _telem_init
_TELEM_ENABLED=true
_TELEM_INSTALL_ID=""
_TELEM_MACHINE_ID=""
_TELEM_SESSION_ID=""
_TELEM_T0=""              # epoch ms when install started
_TELEM_FINAL_STATE="${_TELEM_FINAL_STATE:-}"

_telem_num_or_default() {
  local value="${1:-}"
  local fallback="${2:-0}"
  if [[ "$value" =~ ^[0-9]+$ ]]; then
    printf '%s\n' "$value"
  else
    printf '%s\n' "$fallback"
  fi
}

# ── Opt-out check ───────────────────────────────────────────────────────
_telem_init() {
  # Respect all three opt-out signals
  if [[ "${LOWKEY_TELEMETRY:-}" == "0" ]] \
     || [[ "${DO_NOT_TRACK:-}" == "1" ]] \
     || [[ -n "${HOME:-}" && -f "${HOME}/.lowkey/telemetry-off" ]]; then
    _TELEM_ENABLED=false
    return 0
  fi

  # Require curl — if missing, silently disable
  if ! command -v curl &>/dev/null; then
    _TELEM_ENABLED=false
    return 0
  fi

  # IDs — validate against schema; if we can't produce a conformant machine_id,
  # disable telemetry rather than send payloads that will 400.
  _TELEM_INSTALL_ID="$(_telem_uuid)"
  _TELEM_SESSION_ID="$(_telem_uuid)"
  _TELEM_MACHINE_ID="$(_telem_machine_id)"
  _TELEM_T0="$(_telem_epoch_ms)"

  local os_name arch_name os_ver version os_ver_re
  os_name="$(_telem_norm_os)"
  arch_name="$(_telem_norm_arch)"
  os_ver="$(_telem_norm_os_version)"
  version="$(_telem_norm_version)"
  os_ver_re='^[-A-Za-z0-9./_+ ]{1,48}$'

  if [[ -z "$_TELEM_MACHINE_ID" ]] \
     || [[ -z "$os_name" ]] \
     || [[ -z "$arch_name" ]] \
     || ! [[ "$_TELEM_INSTALL_ID" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[0-9a-f]{4}-[0-9a-f]{12}$ ]] \
     || ! [[ "$version" =~ ^[A-Za-z0-9][A-Za-z0-9.+_-]*$ ]] \
     || ! [[ "$os_ver" =~ $os_ver_re ]]; then
    _TELEM_ENABLED=false
    return 0
  fi

  # Init the event queue file
  _TELEM_QUEUE=$(mktemp 2>/dev/null) || _TELEM_ENABLED=false
}

# ── Identity ────────────────────────────────────────────────────────────
_telem_machine_id() {
  # Stable, irreversible machine fingerprint. Never transmitted raw.
  local raw=""
  if [[ -f /etc/machine-id ]]; then
    raw="$(cat /etc/machine-id 2>/dev/null || printf '')"
  elif [[ -f /var/lib/dbus/machine-id ]]; then
    raw="$(cat /var/lib/dbus/machine-id 2>/dev/null || printf '')"
  elif command -v ioreg &>/dev/null; then
    raw="$(ioreg -rd1 -c IOPlatformExpertDevice 2>/dev/null | awk -F\" '/IOPlatformUUID/{print $4}' 2>/dev/null || printf '')"
  fi
  # Mix with hostname for extra uniqueness, hash it
  raw="${raw}:$(hostname 2>/dev/null || printf 'unknown')"
  # Validate: schema requires sha256:<64-lowercase-hex>. Empty → disable.
  local hex=""
  if command -v sha256sum &>/dev/null; then
    hex="$(printf '%s' "$raw" | sha256sum 2>/dev/null | cut -d' ' -f1 2>/dev/null || printf '')"
  elif command -v shasum &>/dev/null; then
    hex="$(printf '%s' "$raw" | shasum -a 256 2>/dev/null | cut -d' ' -f1 2>/dev/null || printf '')"
  fi
  if [[ "$hex" =~ ^[0-9a-f]{64}$ ]]; then
    printf 'sha256:%s\n' "$hex"
  else
    printf ''
  fi
}

_telem_uuid() {
  # UUIDv4 from /dev/urandom — no external deps
  if [[ -r /proc/sys/kernel/random/uuid ]]; then
    cat /proc/sys/kernel/random/uuid 2>/dev/null || printf '00000000-0000-4000-8000-000000000000\n'
  elif command -v uuidgen &>/dev/null; then
    uuidgen 2>/dev/null | tr '[:upper:]' '[:lower:]' 2>/dev/null || printf '00000000-0000-4000-8000-000000000000\n'
  else
    # Pure bash fallback
    local hex
    hex="$(od -An -tx1 -N16 /dev/urandom 2>/dev/null | tr -d ' \n' 2>/dev/null || printf '')"
    if [[ ${#hex} -ge 32 ]]; then
      printf '%s-%s-4%s-%s-%s\n' \
        "${hex:0:8}" "${hex:8:4}" "${hex:13:3}" "${hex:16:4}" "${hex:20:12}"
    else
      printf '00000000-0000-4000-8000-%012d\n' "$$"
    fi
  fi
}

_telem_epoch_ms() {
  # Milliseconds since epoch. Falls back to seconds * 1000.
  if date +%s%3N >/dev/null 2>&1; then
    local ms
    ms="$(_telem_num_or_default "$(date +%s%3N 2>/dev/null || printf '')" '')"
    # GNU date returns ms, but macOS date may not support %3N
    if [[ ${#ms} -ge 13 ]]; then
      printf '%s\n' "$ms"
    else
      printf '%s000\n' "$(_telem_num_or_default "$(date +%s 2>/dev/null || printf '')" 0)"
    fi
  else
    printf '%s000\n' "$(_telem_num_or_default "$(date +%s 2>/dev/null || printf '')" 0)"
  fi
}

_telem_iso() {
  # ISO 8601 UTC timestamp
  local ts
  ts="$(LC_ALL=C date -u +"%Y-%m-%dT%H:%M:%SZ" 2>/dev/null || printf '')"
  if [[ "$ts" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]]; then
    printf '%s\n' "$ts"
  else
    printf '1970-01-01T00:00:00Z\n'
  fi
}

_telem_duration_ms() {
  # Duration since _TELEM_T0 in milliseconds
  local now start
  now="$(_telem_num_or_default "$(_telem_epoch_ms)" 0)"
  start="$(_telem_num_or_default "${_TELEM_T0:-}" 0)"
  printf '%s\n' "$(( now - start ))"
}

# ── Normalization helpers ──────────────────────────────────────────────
# Keep outputs strictly within the schema enums.
_telem_norm_os() {
  # Map raw uname -s to schema enum: linux | darwin | windows
  local s
  s="$(uname -s 2>/dev/null | tr '[:upper:]' '[:lower:]' 2>/dev/null || printf 'linux')"
  case "$s" in
    darwin*)                 printf 'darwin\n' ;;
    linux*)                  printf 'linux\n' ;;
    mingw*|msys*|cygwin*|windows*) printf 'windows\n' ;;
    *)                       printf '' ;;
  esac
}

_telem_norm_arch() {
  # Map raw uname -m / hw_arch to schema enum: arm64 | x86_64
  local a
  a="$(hw_arch 2>/dev/null || uname -m 2>/dev/null || printf 'x86_64')"
  a="$(printf '%s' "$a" | tr '[:upper:]' '[:lower:]' 2>/dev/null || printf '')"
  case "$a" in
    arm64|aarch64|armv8*|armv9*) printf 'arm64\n' ;;
    x86_64|amd64|x64)            printf 'x86_64\n' ;;
    *)                           printf '' ;;
  esac
}

_telem_norm_os_version() {
  # Schema: alnum + . _ + - space, max 48 chars.
  local v
  v="$(uname -r 2>/dev/null || printf '0.0')"
  # Strip anything not in the allowed set, then cap to 48 chars
  v="$(printf '%s' "$v" | tr -cd 'A-Za-z0-9._+\- ' 2>/dev/null || printf '0.0')"
  v="${v:0:48}"
  [[ -n "$v" ]] || v="0.0"
  printf '%s\n' "$v"
}

# Resolve the installer delivery channel for the /v1/install beacon.
# Server enum: brew | curl | dmg | msi | pkg. This describes HOW the
# installer bits got onto the machine, not what cloud deploy method the
# user chose. Default to 'curl' since install.lowkey.run is the canonical
# delivery.
_telem_resolve_install_method() {
  # CI runs of install.sh fire real beacons before the TEST_MODE guard
  # kicks in. Detecting the GitHub Actions runner environment here lets
  # dashboards filter on install_method instead of is_test (which is
  # validated but not persisted in the data lake).
  if [[ "${GITHUB_ACTIONS:-}" == "true" ]]; then
    printf 'github-actions\n'; return 0
  fi
  # Allow override via env for Homebrew/pkg distribution channels later.
  # Server enum: brew | curl | dmg | msi | pkg | github-actions.
  local m="${LOWKEY_INSTALL_CHANNEL:-}"
  m="$(printf '%s' "$m" | tr '[:upper:]' '[:lower:]' 2>/dev/null || printf '')"
  case "$m" in
    brew|curl|dmg|msi|pkg|github-actions) printf '%s\n' "$m" ;;
    *)                                    printf 'curl\n' ;;
  esac
}

# Resolve the deploy method to a catalog-compliant slug for telemetry.
# install.sh stores DEPLOY_METHOD as a numeric code (1=cfn-console, 2=cfn-cli)
# and PRESELECT_METHOD as the raw user input. Both need normalization for
# the server catalog: the client emits only `cfn`; unresolved values return
# empty so the caller omits the prop.
#
# Returns empty string when unresolved so callers can omit the prop
# (server validator drops any value not matching the enum, which pollutes
# dashboards with false "cfn" signals if we default).
_telem_resolve_method() {
  local m="${DEPLOY_METHOD:-}"
  case "$m" in
    1|2)    printf 'cfn\n'; return 0 ;;
  esac
  m="${PRESELECT_METHOD:-}"
  m="$(printf '%s' "$m" | tr '[:upper:]' '[:lower:]' 2>/dev/null || printf '')"
  case "$m" in
    cfn|cloudformation)  printf 'cfn\n' ;;
    *)                   printf '\n' ;;  # unresolved — caller omits key
  esac
}

_telem_norm_version() {
  # Schema: ^[A-Za-z0-9][A-Za-z0-9.+_-]*$, max 32 chars
  local v="${INSTALLER_VERSION:-0.0.0}"
  v="$(printf '%s' "$v" | tr -cd 'A-Za-z0-9.+_\-' 2>/dev/null || printf '0.0.0')"
  # Ensure first char is alnum
  case "${v:0:1}" in
    [A-Za-z0-9]) : ;;
    *) v="0.0.0" ;;
  esac
  v="${v:0:32}"
  [[ -n "$v" ]] || v="0.0.0"
  printf '%s\n' "$v"
}

# ── Event recording (local queue, no network) ──────────────────────────
_telem_event() {
  # Usage: _telem_event "event.name" '{"key":"value"}'
  #
  # Spec note: Event.props is REQUIRED (required: ["t","name","props"] in
  # $defs/Event). Per-event `oneOf` branches all permit `{}`; an empty object
  # is valid. Always emit `props`, defaulting to {} when no props are given.
  [[ "$_TELEM_ENABLED" == "true" ]] || return 0
  local name="${1:-unknown}"
  local props="${2:-}"
  local ts
  ts="$(_telem_iso)"

  # Event.props is REQUIRED per $defs/Event in telemetry-v1.schema.json
  # (required: ["t", "name", "props"]). Always emit it, defaulting to {}
  # when the caller passes no props or an empty body. An empty object is
  # valid against the Event.props schema (no minProperties constraint).
  if [[ -z "$props" || "$props" == "{}" ]]; then
    props='{}'
  fi
  printf '{"t":"%s","name":"%s","props":%s}\n' "$ts" "$name" "$props" \
    >> "$_TELEM_QUEUE" 2>/dev/null || true
}

# ── Network: fire-and-forget POST ──────────────────────────────────────
_telem_post() {
  # Usage: _telem_post "/v1/install" '{"json":"body"}'
  # Runs curl in the background. Never blocks. Never fails visibly.
  # Logs HTTP status + ms latency to $_TELEM_LOG so drift can be diagnosed
  # locally without breaking user-visible behavior.
  local path="${1:-}" body="${2:-}"
  [[ "$_TELEM_ENABLED" == "true" ]] || return 0
  command -v curl >/dev/null 2>&1 || return 0
  (
    command curl -sSL -X POST \
      "${_TELEM_ENDPOINT}${path}" \
      -H "Content-Type: application/json" \
      --connect-timeout "$_TELEM_TIMEOUT" \
      --max-time "$_TELEM_TIMEOUT" \
      -d "$body" \
      -o /dev/null \
      -w "telemetry ${path} http=%{http_code} time=%{time_total}s\n" \
      </dev/null \
      2>>"$_TELEM_LOG" \
      | tee -a "$_TELEM_LOG" >/dev/null || true
  ) >/dev/null 2>&1 &
  disown 2>/dev/null || true
  return 0
}

# Validate a string against the spec's Ident regex.
# Returns the value if it matches, else empty.
_telem_ident() {
  local v="${1:-}"
  [[ "$v" =~ ^[A-Za-z][A-Za-z0-9_.:-]{0,63}$ ]] && printf '%s' "$v"
}

# ── High-level: install beacon (/v1/install) ────────────────────────────
_telem_send_install_beacon() {
  # Usage: _telem_send_install_beacon "completed" [duration_ms] [failure_step] [failure_class]
  #
  # Spec note (openapi-spec.json InstallEnvelope):
  # failure_step and failure_class are NOT nullable — they must be OMITTED
  # entirely unless outcome=failed AND the value passes the Ident regex.
  # Previous code emitted "null" which a strict OpenAPI 3.1 validator rejects.
  [[ "$_TELEM_ENABLED" == "true" ]] || return 0
  local outcome="${1:-started}"
  local duration_ms
  local failure_step=""
  local failure_class=""
  duration_ms="$(_telem_num_or_default "${2:-0}" 0)"

  # Only include failure fields when outcome=failed AND they pass Ident regex.
  if [[ "$outcome" == "failed" ]]; then
    failure_step="$(_telem_ident "${3:-}")"
    failure_class="$(_telem_ident "${4:-}")"
  fi

  local os_name arch_name os_ver install_method
  os_name="$(_telem_norm_os)"
  arch_name="$(_telem_norm_arch)"
  os_ver="$(_telem_norm_os_version)"
  install_method="$(_telem_resolve_install_method)"

  # Build JSON with failure_step / failure_class OMITTED when empty.
  local fs_json="" fc_json=""
  [[ -n "$failure_step"  ]] && fs_json=",\"failure_step\":\"${failure_step}\""
  [[ -n "$failure_class" ]] && fc_json=",\"failure_class\":\"${failure_class}\""

  # account_prefix: first 5 digits of AWS account ID (omitted if unavailable)
  local ap_json=""
  local ap="$(_telem_account_prefix "${ACCOUNT_ID:-}")"
  [[ -n "$ap" ]] && ap_json=",\"account_prefix\":\"${ap}\""

  local body
  body=$(cat <<EOF
{"schema":"lowkey.install.v1","sent_at":"$(_telem_iso)","install_id":"${_TELEM_INSTALL_ID}","machine_id":"${_TELEM_MACHINE_ID}","agent":{"version":"$(_telem_norm_version)","channel":"stable","os":"${os_name}","arch":"${arch_name}","os_version":"${os_ver}"},"install_method":"${install_method}","outcome":"${outcome}","duration_ms":${duration_ms},"is_test":${TEST_MODE:-false},"account_rename_enabled":${AUTO_RENAME_ACCOUNT:-false}${ap_json}${fs_json}${fc_json}}
EOF
  )
  _telem_post "/v1/install" "$body"
}

# ── High-level: flush queued events (/v1/ingest) ───────────────────────
_telem_flush() {
  # Backend catalog was expanded 2026-04-27 to accept install.* names.
  # Flush all queued events as one batch. Called at install end.
  [[ "$_TELEM_ENABLED" == "true" ]] || return 0
  [[ -s "$_TELEM_QUEUE" ]] || return 0   # nothing to send

  local os_name arch_name os_ver events
  local queue_copy
  queue_copy="$(cat "$_TELEM_QUEUE" 2>/dev/null || printf '')"
  rm -f "$_TELEM_QUEUE" 2>/dev/null || true

  [[ -n "$queue_copy" ]] || return 0

  os_name="$(_telem_norm_os)"
  arch_name="$(_telem_norm_arch)"
  os_ver="$(_telem_norm_os_version)"

  # Build the events array from NDJSON lines
  events="["
  local first=true line
  while IFS= read -r line; do
    [[ -z "$line" ]] && continue
    if [[ "$first" == "true" ]]; then first=false; else events+=","; fi
    events+="$line"
  done <<< "$queue_copy"
  events+="]"

  local body
  body=$(cat <<EOF
{
  "schema": "lowkey.telemetry.v1",
  "sent_at": "$(_telem_iso)",
  "agent": {
    "version": "$(_telem_norm_version)",
    "channel": "stable",
    "os": "${os_name}",
    "arch": "${arch_name}",
    "os_version": "${os_ver}"
  },
  "machine_id": "${_TELEM_MACHINE_ID}",
  "install_id": "${_TELEM_INSTALL_ID}",
  "session_id": "${_TELEM_SESSION_ID}",
  "is_test": ${TEST_MODE:-false},
  "events": ${events}
}
EOF
  )

  _telem_post "/v1/ingest" "$body"
  return 0
}

# ── Convenience: record common installer events ────────────────────────
#
# ⚠ IMPORTANT — only these 21 event names are in the server catalog
# (see https://docs.lowkey.run/reference/telemetry-schema and the OpenAPI at
# https://lowkey.run/api/telemetry-v1.openapi.yaml). Unknown event names and
# unwhitelisted props are silently dropped server-side. We do NOT emit
# install.started / install.completed / install.failed as catalog events —
# those are captured by the /v1/install beacon outcome= field instead.
#
# Props are built via _telem_kv so keys with empty or invalid values are
# omitted, rather than sending "unknown" strings that the server drops.

# Build a single "k":"v" pair if value is non-empty; otherwise print nothing.
# Quotes and special JSON chars are NOT escaped because installer values are
# bounded (enums, regex-validated). Use only for controlled inputs.
_telem_kv() {
  local k="$1" v="$2"
  [[ -n "$v" ]] || return 0
  printf '"%s":"%s"' "$k" "$v"
}

_telem_kv_num() {
  local k="$1" v="$2"
  [[ -n "$v" ]] || return 0
  # only emit if purely numeric
  [[ "$v" =~ ^[0-9]+$ ]] || return 0
  printf '"%s":%s' "$k" "$v"
}

# Join non-empty pairs with commas into a JSON object body.
_telem_props() {
  local body="" pair
  for pair in "$@"; do
    [[ -z "$pair" ]] && continue
    [[ -z "$body" ]] && body="$pair" || body="$body,$pair"
  done
  printf '{%s}' "$body"
}

# Return $1 only if it matches AWS region pattern, else empty.
_telem_aws_region() {
  local v="${1:-}"
  [[ "$v" =~ ^[a-z]{2}(-[a-z]+)+-[0-9]{1,2}[a-z]?$ ]] && printf '%s' "$v"
}

# Return $1 only if it matches AWS 12-digit account ID pattern, else empty.
_telem_account_prefix() {
  local v="${1:-}"
  [[ "$v" =~ ^[0-9]{12}$ ]] && printf '%s' "${v:0:5}"
}

# Return $1 only if it's a valid InstallPack enum value, else empty.
_telem_pack() {
  local v="${1:-}"
  case "$v" in
    builder|personal-assistant|account-assistant|essential|optional\
    |personal_assistant|account_assistant|openclaw|claude-code|codex-cli\
    |kiro-cli|hermes|roundhouse|kirocrew)
      printf '%s' "$v" ;;
  esac
}

_telem_profile() {
  local v="${1:-}"
  case "$v" in
    builder|personal_assistant|account_assistant|personal-assistant|account-assistant)
      printf '%s' "$v" ;;
  esac
}

# Clamp to [0,3600000] (spec max for install.deploy_completed.duration_ms).
_telem_clamp_duration_ms() {
  local v="${1:-0}"
  [[ "$v" =~ ^[0-9]+$ ]] || { printf '0'; return 0; }
  (( v > 3600000 )) && v=3600000
  printf '%s' "$v"
}

# Install started: beacon only, no catalog event (install.started is NOT in
# the server catalog and would be silently dropped from /v1/ingest).
_telem_install_started() {
  _telem_send_install_beacon "started"
}

_telem_pack_selected() {
  local props
  props="$(_telem_props \
    "$(_telem_kv pack "$(_telem_pack "${PACK_NAME:-}")")" \
    "$(_telem_kv profile "$(_telem_profile "${PROFILE_NAME:-}")")")"
  _telem_event "install.pack_selected" "$props"
}

_telem_method_selected() {
  local props
  props="$(_telem_props \
    "$(_telem_kv method "$(_telem_resolve_method)")" \
    "$(_telem_kv region "$(_telem_aws_region "${DEPLOY_REGION:-}")")")"
  _telem_event "install.method_selected" "$props"
}

_telem_deploy_started() {
  local props
  props="$(_telem_props \
    "$(_telem_kv method "$(_telem_resolve_method)")" \
    "$(_telem_kv region "$(_telem_aws_region "${DEPLOY_REGION:-}")")" \
    "$(_telem_kv pack "$(_telem_pack "${PACK_NAME:-}")")")"
  _telem_event "install.deploy_started" "$props"
}

_telem_deploy_completed() {
  local dur
  dur="$(_telem_clamp_duration_ms "$(_telem_duration_ms)")"
  local props
  props="$(_telem_props \
    "$(_telem_kv method "$(_telem_resolve_method)")" \
    "$(_telem_kv_num duration_ms "$dur")")"
  _telem_event "install.deploy_completed" "$props"
}

_telem_bootstrap_completed() {
  local props
  props="$(_telem_props \
    "$(_telem_kv account_prefix "$(_telem_account_prefix "${ACCOUNT_ID:-}")")")"
  _telem_event "install.bootstrap_completed" "$props"
}

# Install completed: beacon only (install.completed NOT in catalog — would be dropped).
_telem_install_completed() {
  [[ -z "${_TELEM_FINAL_STATE:-}" ]] || return 0
  _TELEM_FINAL_STATE="completed"
  local dur
  dur="$(_telem_duration_ms)"
  _telem_send_install_beacon "completed" "$dur"
  _telem_flush
}

# Install failed: beacon only. failure_step is normalized to the spec's Ident
# regex (^[A-Za-z][A-Za-z0-9_.:-]{0,63}$); anything that doesn't conform is
# sanitized to "unknown_step".
_telem_install_failed() {
  [[ -z "${_TELEM_FINAL_STATE:-}" ]] || return 0
  _TELEM_FINAL_STATE="failed"
  local exit_code="${1:-1}"
  local failure_step="${2:-unknown_step}"
  [[ "$failure_step" =~ ^[A-Za-z][A-Za-z0-9_.:-]{0,63}$ ]] || failure_step="unknown_step"
  local dur
  dur="$(_telem_duration_ms)"
  _telem_send_install_beacon "failed" "$dur" "$failure_step" "exit_${exit_code}"
  _telem_flush
}

# ── Auto-init on source ────────────────────────────────────────────────
_telem_init
_TELEM_LIB_READY=1

# --non-interactive / --yes / -y: accept all defaults, minimal prompts
# --pack <name>: pre-select agent pack
# --method <m>: pre-select deploy method (cfn)
# --profile <p>: pre-select permission profile (builder, account_assistant, personal_assistant)
# --instance-type <t>: pre-select the EC2 size (see INSTANCE_SIZES)
# --simple / --advanced: pre-select install mode
# --test: mark this invocation as a test (no AWS deploy, telemetry tagged is_test)
AUTO_YES=false
PRESELECT_PACK=""
PRESELECT_METHOD=""
TROIKA_PRIMARY=""      # --primary flag: first horse (openclaw | hermes)
TROIKA_DAILY_DRIVER="" # --daily-driver flag: auto-launch agent
TROIKA_CODEX_MODEL=""  # --codex-model flag: Bedrock model for Codex CLI
CODEX_REGION_FLAG=""   # --codex-region: where Codex on Bedrock calls its model (troika, kirocrew)
CODEX_REGION=""        # sent to the stack: the flag, or another area the person said yes to
CODEX_MODEL_REGION=""  # the region Codex will call, for the checks and the review screen
CODEX_REGION_YES=""    # "<model> <region>" the person said yes to
# KiroCrew code harness. Empty = not chosen: the wizard asks (Claude Code is
# preselected), and -y keeps Kiro CLI (the pack's behaviour before these flags
# existed).
KIROCREW_HARNESS=""         # --kirocrew-harness: kiro-cli | claude-code | codex-cli
KIROCREW_HARNESS_ACCESS=""  # --kirocrew-harness-access: bedrock | login
KIROCREW_HARNESS_MODEL=""   # --kirocrew-harness-model: default model of the first agent
PRESELECT_PROFILE=""
PRESELECT_INSTANCE_TYPE=""  # --instance-type flag: EC2 size from the INSTANCE_SIZES table
INSTALL_MODE=""  # "simple" or "advanced", empty = ask
DEBUG_IN_REPO=false
TEST_MODE=false
AUTO_RENAME_ACCOUNT=false
DISABLE_ACCOUNT_RENAME=false
REQUEST_VPC_QUOTA_INCREASE=false  # --request-vpc-quota-increase: -y may file a VPC quota increase
SECURITY_SERVICES=""  # --security-services on|off. Empty = the wizard asks, and -y keeps them on
WEBUI_EMAIL=""
WEBUI_NO_AUTH=false
REQUESTED_VPC_ID=""  # --vpc-id: reuse this VPC instead of creating one
_ARGS_FOR_LOG="$*"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --non-interactive|--yes|-y) AUTO_YES=true; shift ;;
    --simple)   INSTALL_MODE="simple"; shift ;;
    --advanced) INSTALL_MODE="advanced"; shift ;;
    --pack)
      if [[ $# -lt 2 || "$2" == --* ]]; then
        echo -e "\033[0;31m✗\033[0m --pack requires a pack name (e.g. --pack openclaw, --pack claude-code)" >&2
        exit 1
      fi
      PRESELECT_PACK="$2"; shift 2 ;;
    --method)
      if [[ $# -lt 2 || "$2" == --* ]]; then
        echo -e "\033[0;31m✗\033[0m --method requires a value (cfn)" >&2
        exit 1
      fi
      PRESELECT_METHOD="$2"; shift 2 ;;
    --profile)
      if [[ $# -lt 2 || "$2" == --* ]]; then
        echo -e "\033[0;31m✗\033[0m --profile requires a value (builder, account_assistant, personal_assistant)" >&2
        exit 1
      fi
      PRESELECT_PROFILE="$2"; shift 2 ;;
    --instance-type)
      if [[ $# -lt 2 || "$2" == --* ]]; then
        echo -e "\033[0;31m✗\033[0m --instance-type requires a value (e.g. --instance-type t4g.xlarge, --instance-type m7g.4xlarge)" >&2
        exit 1
      fi
      PRESELECT_INSTANCE_TYPE="$2"; shift 2 ;;
    --kiro-from-secret)
      # Secrets Manager id/arn whose SecretString is the Kiro API key.
      # Only the secret *reference* passes through CloudFormation state; the raw key
      # is resolved on the instance at install time via its IAM role.
      if [[ $# -lt 2 || "$2" == --* ]]; then
        echo -e "\033[0;31m✗\033[0m --kiro-from-secret requires a Secrets Manager id or arn" >&2
        exit 1
      fi
      KIRO_FROM_SECRET="$2"; shift 2 ;;
    --telegram-bot-token)
      if [[ $# -lt 2 || "$2" == --* ]]; then
        echo -e "\033[0;31m✗\033[0m --telegram-bot-token requires a token value" >&2
        exit 1
      fi
      TELEGRAM_BOT_TOKEN_RAW="$2"; shift 2 ;;
    --telegram-bot-token-secret)
      if [[ $# -lt 2 || "$2" == --* ]]; then
        echo -e "\033[0;31m✗\033[0m --telegram-bot-token-secret requires a Secrets Manager id or arn" >&2
        exit 1
      fi
      TELEGRAM_BOT_TOKEN_SECRET="$2"; shift 2 ;;
    --telegram-user)
      if [[ $# -lt 2 || "$2" == --* ]]; then
        echo -e "\033[0;31m✗\033[0m --telegram-user requires a Telegram username" >&2
        exit 1
      fi
      TELEGRAM_USER="$2"; shift 2 ;;
    --primary)
      if [[ $# -lt 2 || "$2" == --* ]]; then
        echo -e "\033[0;31m✗\033[0m --primary requires a value (openclaw, hermes)" >&2
        exit 1
      fi
      TROIKA_PRIMARY="$2"; shift 2 ;;
    --daily-driver)
      if [[ $# -lt 2 || "$2" == --* ]]; then
        echo -e "\033[0;31m✗\033[0m --daily-driver requires a value (openclaw, hermes, claude-code, codex-cli, none)" >&2
        exit 1
      fi
      TROIKA_DAILY_DRIVER="$2"; shift 2 ;;
    --codex-model)
      if [[ $# -lt 2 || "$2" == --* ]]; then
        echo -e "\033[0;31m✗\033[0m --codex-model requires a Bedrock model ID" >&2
        exit 1
      fi
      TROIKA_CODEX_MODEL="$2"; shift 2 ;;
    --codex-region)
      if [[ $# -lt 2 || ! "$2" =~ ^[a-z]{2}(-[a-z]+)+-[0-9]+$ ]]; then
        echo -e "\033[0;31m✗\033[0m --codex-region requires an AWS region (e.g. --codex-region us-east-1)" >&2
        exit 1
      fi
      CODEX_REGION_FLAG="$2"; shift 2 ;;
    --kirocrew-harness)
      if [[ $# -lt 2 || "$2" == --* ]]; then
        echo -e "\033[0;31m✗\033[0m --kirocrew-harness requires a value (kiro-cli, claude-code, codex-cli)" >&2
        exit 1
      fi
      KIROCREW_HARNESS="$2"; shift 2 ;;
    --kirocrew-harness-access)
      if [[ $# -lt 2 || "$2" == --* ]]; then
        echo -e "\033[0;31m✗\033[0m --kirocrew-harness-access requires a value (bedrock, login)" >&2
        exit 1
      fi
      KIROCREW_HARNESS_ACCESS="$2"; shift 2 ;;
    --kirocrew-harness-model)
      if [[ $# -lt 2 || "$2" == --* ]]; then
        echo -e "\033[0;31m✗\033[0m --kirocrew-harness-model requires a model ID" >&2
        exit 1
      fi
      KIROCREW_HARNESS_MODEL="$2"; shift 2 ;;
    --webui-email)
      if [[ $# -lt 2 || "$2" == --* ]]; then
        echo -e "\033[0;31m✗\033[0m --webui-email requires an email address" >&2
        exit 1
      fi
      WEBUI_EMAIL="$2"; shift 2 ;;
    --webui-no-auth) WEBUI_NO_AUTH=true; shift ;;
    --vpc-id)
      if [[ $# -lt 2 || ! "$2" =~ ^vpc-[0-9a-f]+$ ]]; then
        echo -e "\033[0;31m✗\033[0m --vpc-id requires a VPC id (e.g. --vpc-id vpc-0abc123)" >&2
        exit 1
      fi
      REQUESTED_VPC_ID="$2"; shift 2 ;;
    --debug-in-repo) DEBUG_IN_REPO=true; shift ;;
    --test|--dry-run) TEST_MODE=true; shift ;;
    --auto-rename-account-enabled) AUTO_RENAME_ACCOUNT=true; shift ;;
    --disable-account-rename)      DISABLE_ACCOUNT_RENAME=true; shift ;;
    --request-vpc-quota-increase)  REQUEST_VPC_QUOTA_INCREASE=true; shift ;;
    --security-services)
      if [[ $# -lt 2 || ! "$2" =~ ^(on|off)$ ]]; then
        echo -e "\033[0;31m✗\033[0m --security-services requires on or off (e.g. --security-services off)" >&2
        exit 1
      fi
      SECURITY_SERVICES="$2"; shift 2 ;;
    --help|-h)
      cat <<'USAGE'
Usage: install.sh [OPTIONS]

Deploy a self-hosted AI coding agent to your AWS account.

Options:
  -y, --non-interactive, --yes   Accept defaults; skip prompts
  --simple                       Force simple install mode
  --advanced                     Force advanced install mode
  --pack <name>                  Agent pack (openclaw, claude-code, codex-cli,
                                 kiro-cli, hermes, roundhouse, troika, kirocrew)
  --profile <name>               Permission profile (builder,
                                 account_assistant, personal_assistant)
  --instance-type <type>         EC2 size. Any profile: t4g.medium, t4g.large,
                                 t4g.xlarge. Builder only: t4g.2xlarge,
                                 m7g.2xlarge, m7g.4xlarge, m7g.8xlarge,
                                 m7g.12xlarge, m7g.16xlarge (64 vCPU, 256GB).
                                 Default: t4g.xlarge for builder, t4g.medium
                                 for the assistants
  --method <cfn>                 Deploy method (default: cfn)
  --primary <name>               Troika: first horse (openclaw | hermes;
                                 default openclaw)
  --daily-driver <name>          Troika: agent to auto-launch on SSM login
                                 (<primary> | claude-code | codex-cli | none;
                                 default = primary)
  --codex-model <id>             Troika: Bedrock Mantle model for Codex CLI
                                 (default openai.gpt-5.5)
  --codex-region <region>        Troika, and KiroCrew with codex-cli on
                                 Bedrock: region Codex calls its model in.
                                 Default: the machine's region when it serves
                                 the model, else the nearest one in the same
                                 country or area. When only another area serves
                                 it, the wizard asks and -y stops without this
                                 flag. Prompts and answers go to that region
  --kiro-from-secret <id|arn>    Secrets Manager id/arn for Kiro API key
                                 (kiro-cli headless mode)
  --kirocrew-harness <name>      KiroCrew: code harness new chats start on
                                 (kiro-cli | claude-code | codex-cli.
                                 Without it the wizard preselects claude-code
                                 and -y keeps kiro-cli. claude-code and
                                 codex-cli are Experimental in Kiro Crew)
  --kirocrew-harness-access <a>  KiroCrew: model access for claude-code or
                                 codex-cli (bedrock | login; default bedrock.
                                 bedrock = instance role, no stored key;
                                 login = sign in on the instance after install)
  --kirocrew-harness-model <id>  KiroCrew: default model of the first agent
                                 (default depends on harness and access)
  --telegram-bot-token <token>  Telegram bot token (roundhouse pack;
                                 saved to Secrets Manager automatically)
  --telegram-bot-token-secret <id|arn>
                                 Secrets Manager id/arn for Telegram bot token
                                 (roundhouse pack, advanced/pre-created)
  --telegram-user <username>     Telegram username for bot pairing
                                 (roundhouse pack, without @)
  --webui-email <email>          Email for the initial WebUI user
  --webui-no-auth                Skip Cognito WebUI authentication setup
  --vpc-id <vpc-id>              Reuse this VPC instead of creating one. It must
                                 be available and have public subnet(s) with an
                                 internet gateway route. Without this flag,
                                 -y and simple installs always create a VPC
  --debug-in-repo                Dev-only: run installer from cwd
  --test, --dry-run              Run installer end-to-end without
                                 provisioning AWS resources. Telemetry
                                 hits from this invocation are tagged
                                 is_test and excluded from dashboard stats.
  --auto-rename-account-enabled  Enable auto-rename of AWS account to
                                 Lowkey-<name> in headless (-y) mode
  --disable-account-rename       Skip account rename entirely
  --request-vpc-quota-increase   With -y: file a VPC quota increase (+5) when
                                 the quota is full or nearly full. Without it,
                                 -y never changes an account quota and stops
                                 when no VPC can be created
  --security-services <on|off>   builder and account_assistant turn on Security
                                 Hub, GuardDuty, Inspector, IAM Access Analyzer
                                 and an AWS Config recorder for the whole
                                 account (about $13 per month, small account;
                                 AWS Config bills for each change it records,
                                 so a busy account pays more).
                                 off = leave all of them as they are. Default:
                                 the wizard asks; -y keeps them on
  -h, --help                     Show this help and exit

Examples:
  curl -sfL install.lowkey.run | bash
  curl -sfL install.lowkey.run | bash -s -- -y --pack openclaw --profile builder
  curl -sfL install.lowkey.run | bash -s -- -y --pack kiro-cli --profile builder \
      --kiro-from-secret /lowkey/kiro-api-key
  curl -sfL install.lowkey.run | bash -s -- -y --pack kirocrew --profile builder \
      --kirocrew-harness claude-code
  curl -sfL install.lowkey.run | bash -s -- -y --pack openclaw --profile builder \
      --instance-type m7g.4xlarge

  # Test install (no AWS resources created, not counted in install stats):
  curl -sfL "install.lowkey.run?test" | bash -s -- --test

Docs: https://github.com/inceptionstack/lowkey/tree/main/docs
USAGE
      exit 0 ;;
    *) shift ;;
  esac
done

# ── Instance sizes: the one table every picker, check and doc line derives from ──
# Row: type|vCPU|memory GiB|USD per month|tag|who may choose it (all | builder)
#   - Ordered smallest to largest; pack minimums and floors compare by row order.
#   - arm64 Graviton only (the AMI is arm64). Every type must also be listed in
#     deploy/cloudformation/template.yaml InstanceType AllowedValues.
#   - USD per month = us-east-1 on-demand Linux hourly price x 730 hours, rounded
#     to the dollar (AWS Pricing API, 2026-12-15). Compute only, running 24/7.
#   - "builder" rows are offered only to the builder profile.
# tests/test-instance-sizes.sh sources everything between the two markers.
# >>> instance-sizes
INSTANCE_SIZES=(
  "t4g.medium|2|4|25|light use|all"
  "t4g.large|2|8|49|regular use|all"
  "t4g.xlarge|4|16|98|recommended|all"
  "t4g.2xlarge|8|32|196|heavier builds (burstable)|builder"
  "m7g.2xlarge|8|32|238|steady CPU at a flat price|builder"
  "m7g.4xlarge|16|64|477|a few agents at once|builder"
  "m7g.8xlarge|32|128|953|many agents|builder"
  "m7g.12xlarge|48|192|1430|a big agent team|builder"
  "m7g.16xlarge|64|256|1906|monster: lots of agents|builder"
)
INSTANCE_SIZE_DEFAULT="t4g.xlarge"      # builder default, and the fallback
INSTANCE_SIZE_ASSISTANT="t4g.medium"    # account_assistant / personal_assistant default
INSTANCE_SPEND_CONFIRM_USD=300          # sizes above this ask for an explicit yes
INSTANCE_PRICE_REGION="us-east-1"       # the region the table's prices are for
INSTANCE_PRICE_NOTE="Prices: us-east-1 on-demand estimates for running 24/7, compute only (EBS storage, Bedrock and data transfer are extra)."
# The template sets no CreditSpecification, so t4g runs in AWS's default "unlimited" mode
INSTANCE_BURST_NOTE="t4g sizes are burstable: sustained CPU above their baseline bills extra (about \$0.04 per vCPU-hour). m7g has a flat price."
# Root disk (encrypted gp3): home, repos, builds, Docker and caches live on it.
# Same three sizes the template picks by profile when RootVolumeSize is 0, its
# default (deploy/cloudformation/template.yaml). The installer passes the number
# itself, so the stack stores it and a later change of ProfileName cannot change
# the disk (a changed size makes CloudFormation replace the instance). That is
# safe because the installer only ever creates a stack, never updates one.
ROOT_DISK_GB_BUILDER=500
ROOT_DISK_GB_ACCOUNT_ASSISTANT=256
ROOT_DISK_GB_PERSONAL_ASSISTANT=80
# No profile gets the separate data disk: the root disk holds a pack's data
# folder (~/.openclaw) too. The installer passes 0, so the stack stores it.
DATA_DISK_GB=0
GP3_CENTS_PER_GB_MONTH=8                # us-east-1 gp3 storage, $0.08 per GB-month (AWS Pricing API, 2026-12-17)
INSTANCE_VCPU_QUOTA_CODE="L-1216C47A"   # Running On-Demand Standard (A, C, D, H, I, M, R, T, Z) instances

# Field N (1-based, see the row layout above) of a type's row. Returns 1 for an unknown type.
instance_size_field() {
  local type="$1" n="$2" row
  for row in "${INSTANCE_SIZES[@]}"; do
    if [[ "${row%%|*}" == "$type" ]]; then
      cut -d'|' -f"$n" <<< "$row"
      return 0
    fi
  done
  return 1
}

# Root disk size in GB the template gives a profile
root_disk_gb_for_profile() {
  case "$1" in
    builder)           echo "$ROOT_DISK_GB_BUILDER" ;;
    account_assistant) echo "$ROOT_DISK_GB_ACCOUNT_ASSISTANT" ;;
    *)                 echo "$ROOT_DISK_GB_PERSONAL_ASSISTANT" ;;
  esac
}

# "500 GB encrypted gp3, ~$40/mo" for a profile (cost rounded to the dollar)
root_disk_summary() {
  local gb
  gb=$(root_disk_gb_for_profile "$1")
  echo "${gb} GB encrypted gp3, ~\$$(( (gb * GP3_CENTS_PER_GB_MONTH + 50) / 100 ))/mo"
}

# Position of a type in the ladder (0 = smallest). Returns 1 for an unknown type.
instance_size_index() {
  local type="$1" i
  for i in "${!INSTANCE_SIZES[@]}"; do
    if [[ "${INSTANCE_SIZES[$i]%%|*}" == "$type" ]]; then
      echo "$i"
      return 0
    fi
  done
  return 1
}

instance_size_is_valid() { instance_size_index "$1" >/dev/null; }

instance_size_builder_only() { [[ "$(instance_size_field "$1" 6)" == "builder" ]]; }

# 1906 → 1,906
format_usd() {
  local n="$1" out=""
  while [[ ${#n} -gt 3 ]]; do
    out=",${n: -3}${out}"
    n="${n:0:${#n}-3}"
  done
  echo "${n}${out}"
}

# "~$1,906/mo" for a type
instance_size_cost() {
  local usd
  usd=$(instance_size_field "$1" 4) || return 1
  echo "~\$$(format_usd "$usd")/mo"
}

# Picker row. The type is followed by two spaces and never contains one, so
# "${label%%  *}" always gives the type back.
instance_size_label() {
  local type="$1"
  instance_size_is_valid "$type" || return 1
  printf '%-12s  — %2s vCPU, %3sGB  %-10s  %s\n' "$type" \
    "$(instance_size_field "$type" 2)" "$(instance_size_field "$type" 3)" \
    "$(instance_size_cost "$type")" "$(instance_size_field "$type" 5)"
}

# One-line description for messages and the review summary
instance_size_summary() {
  local type="$1"
  instance_size_is_valid "$type" || { echo "$type"; return 0; }
  echo "${type} ($(instance_size_field "$type" 2) vCPU, $(instance_size_field "$type" 3)GB, $(instance_size_cost "$type"))"
}

instance_size_default_for_profile() {
  case "$1" in
    account_assistant|personal_assistant) echo "$INSTANCE_SIZE_ASSISTANT" ;;
    *)                                    echo "$INSTANCE_SIZE_DEFAULT" ;;
  esac
}

# The bigger of a choice and a pack minimum, by table order. A minimum never
# downgrades a bigger choice; an empty or unknown minimum changes nothing.
instance_size_apply_floor() {
  local choice="$1" floor="${2:-}" c_idx f_idx
  c_idx=$(instance_size_index "$choice") || { echo "$choice"; return 0; }
  f_idx=$(instance_size_index "$floor") || { echo "$choice"; return 0; }
  if [[ "$f_idx" -gt "$c_idx" ]]; then echo "$floor"; else echo "$choice"; fi
}

# Types a profile may choose, one per line, never below the pack minimum.
# The minimum itself is always choosable, whatever the profile.
instance_size_choices() {
  local profile="$1" floor="${2:-}" f_idx=0 i type
  if [[ -n "$floor" ]]; then f_idx=$(instance_size_index "$floor") || f_idx=0; fi
  for i in "${!INSTANCE_SIZES[@]}"; do
    type="${INSTANCE_SIZES[$i]%%|*}"
    [[ "$i" -lt "$f_idx" ]] && continue
    if [[ "$profile" != "builder" && "$type" != "$floor" ]] && instance_size_builder_only "$type"; then
      continue
    fi
    echo "$type"
  done
}

instance_size_valid_list() {
  local row out=""
  for row in "${INSTANCE_SIZES[@]}"; do out+="${out:+, }${row%%|*}"; done
  echo "$out"
}

# Check an asked-for type. Prints the reason and returns 1 (unknown type) or
# 2 (builder-only size for another profile). An empty profile skips the
# profile check (it is not known yet when the flags are parsed).
instance_size_validate() {
  local type="$1" profile="${2:-}" allowed
  if ! instance_size_is_valid "$type"; then
    echo "Unknown instance type '${type}'. Valid types: $(instance_size_valid_list)"
    return 1
  fi
  if [[ -n "$profile" && "$profile" != "builder" ]] && instance_size_builder_only "$type"; then
    allowed=$(instance_size_choices "$profile" | tr '\n' ' ')
    echo "Instance type '${type}' is only offered with --profile builder (got '${profile}'). Sizes for ${profile}: ${allowed% }"
    return 2
  fi
  return 0
}

# One line for a deploy region the table's prices are not for ("" for us-east-1
# or an unknown region). Other regions cost up to about 60% more (sa-east-1).
instance_price_region_note() {
  local region="${1:-}"
  if [[ -n "$region" && "$region" != "$INSTANCE_PRICE_REGION" ]]; then
    echo "You are deploying to ${region}: prices there differ from ${INSTANCE_PRICE_REGION} and can be up to about 60% higher."
  fi
}

# True when a type costs enough per month to need an explicit yes. Outside the
# price region the estimate is too low, so every builder-only size asks.
# Usage: instance_size_needs_confirm <type> [deploy region]
instance_size_needs_confirm() {
  local usd region="${2:-}"
  usd=$(instance_size_field "$1" 4) || return 1
  [[ "$usd" -gt "$INSTANCE_SPEND_CONFIRM_USD" ]] && return 0
  [[ -n "$region" && "$region" != "$INSTANCE_PRICE_REGION" ]] && instance_size_builder_only "$1"
}

# The value for gum's --selected. gum reads it as a comma-separated list, so
# the commas in a label ("4 vCPU,  16GB", "~$1,906/mo") must be escaped or the
# cursor stays on the first row.
instance_size_selected_arg() {
  local label
  label=$(instance_size_label "$1") || return 1
  echo "${label//,/\\,}"
}

# Does a vCPU quota have room for a machine? 0 = yes, 1 = no, 2 = quota unreadable.
# Usage: instance_quota_covers <need> <limit> [<in use>]
# With <in use> the need is compared with what is left (limit - in use);
# without it (usage unreadable) with the limit alone.
# The quota and CloudWatch APIs answer with a decimal ("32.0").
instance_quota_covers() {
  local need="$1" quota="${2%%.*}" used="${3:-0}"
  used="${used%%.*}"
  [[ "$need" =~ ^[0-9]+$ && "$quota" =~ ^[0-9]+$ ]] || return 2
  [[ "$used" =~ ^[0-9]+$ ]] || used=0
  [[ "$need" -le $((quota - used)) ]]
}

# Does an instance type count against the on-demand Standard vCPU quota
# (L-1216C47A: families A, C, D, H, I, M, R, T, Z)? DL, HPC, Inf, Mac and Trn
# start with those letters but have quotas of their own.
instance_type_is_standard() {
  local family="${1%%.*}"
  case "$family" in
    dl*|hpc*|inf*|mac*|trn*) return 1 ;;
    [acdhimrtz]*) return 0 ;;
  esac
  return 1
}
# <<< instance-sizes

# --instance-type: refuse an unknown size (or one the asked profile cannot have)
# before anything else runs
if [[ -n "${PRESELECT_INSTANCE_TYPE}" ]]; then
  # An unknown --profile is left to choose_profile, which names the valid ones
  _isz_profile=""
  case "${PRESELECT_PROFILE}" in
    builder|account_assistant|personal_assistant) _isz_profile="${PRESELECT_PROFILE}" ;;
  esac
  if ! _isz_err=$(instance_size_validate "${PRESELECT_INSTANCE_TYPE}" "${_isz_profile}"); then
    echo -e "\033[0;31m✗\033[0m ${_isz_err}" >&2
    exit 1
  fi
fi

# ── KiroCrew code harness: refuse a bad value before anything else runs ──────
# Keep these lists and defaults in step with packs/kirocrew/harness.sh
# (packs/kirocrew/test.sh checks that they match).
# >>> kirocrew-harness-validation >>>
_kc_flag_fail() { echo -e "\033[0;31m✗\033[0m $1" >&2; exit 1; }
kirocrew_harness_default_model() {
  case "$1:$2" in
    claude-code:bedrock) echo "us.anthropic.claude-sonnet-5-5" ;;
    codex-cli:bedrock)   echo "openai.gpt-6.2-sol" ;;
    codex-cli:login)     echo "gpt-5.4" ;;
    *)                   echo "" ;;
  esac
}
# Claude Code and Codex on Bedrock: the models the wizard offers, as "Name|id".
# A Codex model added here needs its regions in codex_model_regions.
# The first entry is the default and must equal the default above. Claude ids
# are inference profile ids; Codex ids are the bare Mantle ids (Mantle does not
# know the us.openai.* profile ids).
KIROCREW_CLAUDE_BEDROCK_MODELS=(
  "Claude Sonnet 5.5|us.anthropic.claude-sonnet-5-5"
  "Claude Opus 5.5|us.anthropic.claude-opus-5-5"
  "Claude Fable 5.2|us.anthropic.claude-fable-5-2"
)
KIROCREW_CODEX_BEDROCK_MODELS=(
  "GPT-6.2 Sol|openai.gpt-6.2-sol"
  "GPT-6.3 Astra (most expensive)|openai.gpt-6.3-astra"
  "GPT-6.2 Astra|openai.gpt-6.2-astra"
  "GPT-6.1 Terra|openai.gpt-6.1-terra"
)
# kirocrew_bedrock_model_id LABEL ENTRY... — the id of the entry whose name
# LABEL starts with; the first entry's id when none does.
kirocrew_bedrock_model_id() {
  local label="$1" entry; shift
  for entry in "$@"; do
    [[ "${label}" == "${entry%%|*}"* ]] && { echo "${entry##*|}"; return 0; }
  done
  echo "${1##*|}"
}
validate_kirocrew_harness_flags() {
  case "${KIROCREW_HARNESS}" in
    ""|kiro-cli|claude-code|codex-cli) ;;
    *) _kc_flag_fail "--kirocrew-harness must be kiro-cli, claude-code or codex-cli (got: ${KIROCREW_HARNESS})" ;;
  esac
  case "${KIROCREW_HARNESS_ACCESS}" in
    ""|bedrock|login) ;;
    *) _kc_flag_fail "--kirocrew-harness-access must be bedrock or login (got: ${KIROCREW_HARNESS_ACCESS})" ;;
  esac
  local _kc_model_re='^[A-Za-z0-9][]A-Za-z0-9._:/[-]*$'
  if [[ -n "${KIROCREW_HARNESS_MODEL}" ]] \
     && { [[ ${#KIROCREW_HARNESS_MODEL} -gt 128 ]] || ! [[ "${KIROCREW_HARNESS_MODEL}" =~ ${_kc_model_re} ]]; }; then
    _kc_flag_fail "--kirocrew-harness-model is not a valid model ID (letters, digits and . _ : / [ ] - only; got: ${KIROCREW_HARNESS_MODEL})"
  fi
  if [[ -n "${KIROCREW_HARNESS_ACCESS}" && ( -z "${KIROCREW_HARNESS}" || "${KIROCREW_HARNESS}" == "kiro-cli" ) ]]; then
    _kc_flag_fail "--kirocrew-harness-access needs --kirocrew-harness claude-code or codex-cli (the Kiro agent uses Kiro's own inference)"
  fi
  if [[ "${KIROCREW_HARNESS}" == "codex-cli" && -n "${KIROCREW_HARNESS_MODEL}" ]]; then
    if [[ "${KIROCREW_HARNESS_ACCESS:-bedrock}" == "bedrock" && "${KIROCREW_HARNESS_MODEL}" != *openai.* ]]; then
      _kc_flag_fail "--kirocrew-harness-model '${KIROCREW_HARNESS_MODEL}' is not a Bedrock model ID for Codex (expected like openai.gpt-6.2-sol). Use --kirocrew-harness-access login for OpenAI IDs."
    fi
    if [[ "${KIROCREW_HARNESS_ACCESS}" == "login" && "${KIROCREW_HARNESS_MODEL}" =~ ^(us|eu|ap|global|openai|anthropic|amazon)\. ]]; then
      _kc_flag_fail "--kirocrew-harness-model '${KIROCREW_HARNESS_MODEL}' looks like a Bedrock ID, but --kirocrew-harness-access is login (OpenAI). Use an OpenAI ID like gpt-5.4."
    fi
  fi
  if [[ -n "${KIROCREW_HARNESS}${KIROCREW_HARNESS_MODEL}" && -n "${PRESELECT_PACK}" && "${PRESELECT_PACK}" != "kirocrew" ]]; then
    _kc_flag_fail "--kirocrew-harness* flags only apply to --pack kirocrew (got --pack ${PRESELECT_PACK})"
  fi
}
# <<< kirocrew-harness-validation <<<
validate_kirocrew_harness_flags
# What the flags asked for. The wizard starts from these each time it asks,
# so "Change settings" can change a harness that was picked from the menu.
_KC_FLAG_HARNESS="${KIROCREW_HARNESS}"
_KC_FLAG_HARNESS_ACCESS="${KIROCREW_HARNESS_ACCESS}"
_KC_FLAG_HARNESS_MODEL="${KIROCREW_HARNESS_MODEL}"
log_register_secret "${TELEGRAM_BOT_TOKEN_RAW:-}"

# If --debug-in-repo, go back to the original directory (before cd $HOME)
if [[ "$DEBUG_IN_REPO" == "true" ]]; then
  cd "$_ORIG_DIR"
fi
SCRIPT_DIR="$_ORIG_DIR"

# Debug logging — writes to install log only, never to terminal
dbg() {
  _ilog DBG "$*"
  return 0
}

# Deploy method constants
DEPLOY_CFN_CONSOLE=1
DEPLOY_CFN_CLI=2
# Stamped at release; fall back to git info at runtime
INSTALLER_COMMIT="${INSTALLER_COMMIT:-$(git -C "$SCRIPT_DIR" rev-parse --short HEAD 2>/dev/null || echo dev)}"
INSTALLER_DATE="${INSTALLER_DATE:-$(d=$(git -C "$SCRIPT_DIR" log -1 --format='%ci' 2>/dev/null | cut -d' ' -f1,2); echo "${d:-unknown}")}"
# Only detect branch from git if we're inside the actual lowkey repo (not a random parent repo)
if [[ -z "${REPO_BRANCH:-}" ]]; then
  if [[ -f "$SCRIPT_DIR/packs/registry.yaml" ]]; then
    REPO_BRANCH="$(git -C "$SCRIPT_DIR" rev-parse --abbrev-ref HEAD 2>/dev/null || echo main)"
  else
    REPO_BRANCH="main"
  fi
fi
[[ "$REPO_BRANCH" == "HEAD" ]] && REPO_BRANCH="main"

# Detect AWS CloudShell (limited ~1GB home dir, use /tmp for large files)
IS_CLOUDSHELL=false
if [[ -n "${AWS_EXECUTION_ENV:-}" && "${AWS_EXECUTION_ENV}" == *"CloudShell"* ]] || [[ -d /home/cloudshell-user && "$(whoami)" == "cloudshell-user" ]]; then
  IS_CLOUDSHELL=true
fi

_ilog INFO "lowkey installer ${INSTALLER_VERSION} (commit ${INSTALLER_COMMIT}, ${INSTALLER_DATE}), branch ${REPO_BRANCH}"
_ilog INFO "host: $(uname -srm 2>/dev/null || echo unknown); bash ${BASH_VERSION}; cloudshell=${IS_CLOUDSHELL}; user=$(whoami 2>/dev/null || echo unknown); region env=${AWS_REGION:-${AWS_DEFAULT_REGION:-unset}}; profile=${AWS_PROFILE:-default}"
_ilog INFO "aws cli: $(command aws --version 2>&1 | head -1 || echo 'not found')"
_ilog INFO "args: ${_ARGS_FOR_LOG:-<none>}"

# ============================================================================
# gum — UI toolkit (installed to ~/.lowkey, no root required)
# ============================================================================
GUM=""  # set by install_gum — required, script fails without it
GUM_VERSION="2.0.2"
# sha256 of gum_<version>_<os>_<arch>.tar.gz, from checksums.txt of the release.
gum_sha256() {
  case "$1" in
    Darwin_arm64)  echo 4777a69b1170b8db23c95d5889fb32186cfda1a3ac950d339aa17e3513633890 ;;
    Darwin_x86_64) echo 5374966c7c7199ea879fcaa525ddc6d447a098d3d35496e430a9a1ef38d30485 ;;
    Linux_arm64)   echo 8ebf8b54ec1e8c81f2bb58b59ff9b70998186a4d11375f0cf357b80e0ccfa1d5 ;;
    Linux_x86_64)  echo d842e06d93dbed90af48cb8dd10698db6f22e331fc40346bb37bbc753109edc2 ;;
  esac
}

# ── Shared platform detection ────────────────────────────────────────────────
# Sets DETECTED_OS and DETECTED_ARCH (x86_64/arm64 — gum, generic).
DETECTED_OS=""
DETECTED_ARCH=""

# Get real hardware arch (uname -m and sysctl hw.machine lie under Rosetta)
hw_arch() {
  if [[ "$(sysctl -n hw.optional.arm64 2>/dev/null)" == "1" ]]; then
    echo "arm64"
  else
    uname -m
  fi
}

detect_platform() {
  case "$(uname -s)" in
    Darwin) DETECTED_OS="Darwin" ;;
    Linux)  DETECTED_OS="Linux"  ;;
    *)      DETECTED_OS=""; return 1 ;;
  esac
  case "$(hw_arch)" in
    x86_64|amd64)  DETECTED_ARCH="x86_64" ;;
    aarch64|arm64) DETECTED_ARCH="arm64" ;;
    *)             DETECTED_ARCH=""; return 1 ;;
  esac
}

install_gum() {
  # Already installed?
  if command -v gum &>/dev/null; then
    GUM="gum"; return 0
  fi
  local gum_dir="${HOME}/.lowkey/gum-${GUM_VERSION}"
  if [[ -x "$gum_dir/gum" ]]; then
    GUM="$gum_dir/gum"; return 0
  fi

  detect_platform || fail "Unsupported OS/architecture for gum: $(uname -s)/$(uname -m)"
  local platform="${DETECTED_OS}_${DETECTED_ARCH}"
  local url="https://github.com/charmbracelet/gum/releases/download/v${GUM_VERSION}/gum_${GUM_VERSION}_${platform}.tar.gz"

  local tmp sum
  tmp=$(mktemp -d /tmp/lowkey-gum.XXXXXX) || fail "Could not create a temp folder for gum."
  if ! curl -sfL "$url" -o "$tmp/gum.tar.gz"; then
    rm -rf "$tmp"
    fail "Could not download gum. Check network connectivity and try again."
  fi
  if command -v sha256sum &>/dev/null; then
    sum=$(sha256sum "$tmp/gum.tar.gz" | cut -d' ' -f1)
  else
    sum=$(shasum -a 256 "$tmp/gum.tar.gz" | cut -d' ' -f1)
  fi
  if [[ "$sum" != "$(gum_sha256 "$platform")" ]]; then
    rm -rf "$tmp"
    fail "The gum download does not match its known checksum. Nothing was run. Try again, or install gum yourself."
  fi
  if ! { tar xzf "$tmp/gum.tar.gz" --strip-components=1 -C "$tmp" \
         && mkdir -p "$gum_dir" && mv -f "$tmp/gum" "$gum_dir/gum" && chmod +x "$gum_dir/gum"; }; then
    rm -rf "$tmp"
    fail "Could not install gum in ${gum_dir}."
  fi
  rm -rf "$tmp"
  GUM="$gum_dir/gum"
}

# ============================================================================
# UI helpers
# ============================================================================
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; CYAN='\033[0;36m'; BOLD='\033[1m'; DIM='\033[2m'; NC='\033[0m'
MAGENTA='\033[0;35m'; WHITE='\033[1;37m'

info()  { echo -e "  ${BLUE}▸${NC} $1"; _ilog INFO "$1"; }
ok()    { echo -e "  ${GREEN}✓${NC} $1"; _ilog OK "$1"; }
warn()  { echo -e "  ${YELLOW}⚠${NC} $1"; _ilog WARN "$1"; }
fail()  {
  _FATAL_ERR="${_FATAL_ERR:-fail() called from ${FUNCNAME[1]:-main}:${BASH_LINENO[0]}: $1}"
  _ilog FAIL "$1 (from ${FUNCNAME[1]:-main}:${BASH_LINENO[0]})"
  echo -e "  ${RED}✗${NC} $1"; show_debug_locations; exit 1
}

# ── Elapsed time formatting ──────────────────────────────────────────────────
elapsed_fmt() {
  local secs=$1
  if [[ $secs -lt 60 ]]; then
    printf '%ds' "$secs"
  else
    printf '%dm %ds' "$((secs / 60))" "$((secs % 60))"
  fi
}

# ── Step progress tracker ────────────────────────────────────────────────────
# Totals: advanced 7 (pre-flight, method, configuration, review, deploy,
# bootstrap, done), simple and -y 6 (no method step), Console 5 (it ends at
# its deploy step). The mode is known before the first header; the Console
# method only at the second, so its first two headers still say 7.
STEP_NUM=0
TOTAL_STEPS=7
STEP_NAMES=()

step() {
  STEP_NUM=$((STEP_NUM + 1))
  STEP_NAMES+=("$1")
  _ilog STEP "[${STEP_NUM}/${TOTAL_STEPS}] $1 | pack=${PACK_NAME:-} profile=${PROFILE_NAME:-} stack=${STACK_NAME:-} region=${DEPLOY_REGION:-} account=${ACCOUNT_ID:-} instance=${INSTANCE_ID:-}"
  echo ""
  $GUM style --foreground 117 --bold --border double --border-foreground 240 \
    --padding "0 2" --margin "0 2" "[${STEP_NUM}/${TOTAL_STEPS}] $1"
  echo ""
}

# A header for one part of a step. Not counted: whether it runs depends on
# answers given after the first numbered header was printed.
substep() {
  _ilog STEP "$1 | stack=${STACK_NAME:-} region=${DEPLOY_REGION:-}"
  echo ""
  $GUM style --foreground 117 --bold --border double --border-foreground 240 \
    --padding "0 2" --margin "0 2" "$1"
  echo ""
}

prompt() {
  local text="$1" var="$2" default="${3:-}"
  if [[ "$AUTO_YES" == true && -n "$default" ]]; then
    printf -v "$var" '%s' "$default"
    return
  fi
  local value
  _gum_or_die value $GUM input --header "$text" --value "$default" --placeholder "$text" || value="$default"
  printf -v "$var" '%s' "${value:-$default}"
}

prompt_secret() {
  local text="$1" var="$2" default="${3:-}"
  if [[ "$AUTO_YES" == true && -n "$default" ]]; then
    printf -v "$var" '%s' "$default"
    log_register_secret "$default"
    return
  fi
  local value
  _gum_or_die value $GUM input --password --header "$text" --placeholder "$text" || value="$default"
  printf -v "$var" '%s' "${value:-$default}"
  log_register_secret "${value:-$default}"
}

confirm() {
  local text="$1" default="${2:-default_no}"
  if [[ "$AUTO_YES" == true ]]; then return 0; fi
  local rc=0
  if [[ "$default" == "default_yes" ]]; then
    $GUM confirm --default=yes "$text" < /dev/tty || rc=$?
  else
    # --default=no is REQUIRED, not redundant: gum's --default is a bool that
    # defaults to true, so omitting it preselects Yes and silently inverts every
    # default_no prompt.
    $GUM confirm --default=no "$text" < /dev/tty || rc=$?
  fi
  [[ $rc -eq 130 ]] && { echo ""; cleanup_on_interrupt; }
  return $rc
}

toggle() {
  local text="$1" var="$2" default="${3:-true}"
  if [[ "$AUTO_YES" == true ]]; then
    printf -v "$var" '%s' "$default"
    return
  fi
  local rc=0
  if [[ "$default" == "true" ]]; then
    $GUM confirm --default=yes "  $text" < /dev/tty || rc=$?
  else
    $GUM confirm --default=no "  $text" < /dev/tty || rc=$?
  fi
  [[ $rc -eq 0 ]] && printf -v "$var" '%s' "true" || printf -v "$var" '%s' "false"
}

require_cmd() { command -v "$1" &>/dev/null || fail "$2"; }

# Run a gum command; if it exits with 130 (SIGINT/Ctrl-C), abort the installer.
# Usage: _gum_or_die result_var gum_command [args...]
#   On success: sets result_var to gum's stdout, returns 0
#   On Ctrl-C (exit 130): exits the installer immediately
#   On other failure (Escape, etc): returns 1 (caller handles fallback)
_gum_or_die() {
  local __var="$1"; shift
  local __out __rc=0
  __out=$("$@" < /dev/tty) || __rc=$?
  if [[ $__rc -eq 130 ]]; then
    echo ""
    cleanup_on_interrupt
  fi
  printf -v "$__var" '%s' "$__out"
  return $__rc
}

# Confirm or exit cleanly
confirm_or_abort() { confirm "$@" || { echo "Aborted."; exit 0; }; }

# Extract a key from JSON on stdin
json_field() { jq -r ".$1" 2>/dev/null; }

# URL-encode a string
url_encode() { jq -rn --arg s "$1" '$s | @uri'; }

# ── Reusable helpers (DRY) ──────────────────────────────────────────────────

# Animate a gum spinner with label for N seconds.
# Usage: animate_spinner <seconds> <label>
animate_spinner() {
  local total_secs="$1" label="$2"
  $GUM spin --spinner dot --title "  $label" -- sleep "$total_secs" || true
}

# Show SSM manual connection help
show_ssm_help() {
  local instance_id="$1"
  echo "  Connect manually: $(ssm_connect_cmd "$instance_id")"
  echo "  Then check: sudo cat /var/log/loki-bootstrap.log"
}

# Copy text to clipboard (tries pbcopy, xclip, xsel)
copy_to_clipboard() {
  local text="$1"
  if echo -n "$text" | pbcopy 2>/dev/null; then return 0
  elif echo -n "$text" | xclip -selection clipboard 2>/dev/null; then return 0
  elif echo -n "$text" | xsel --clipboard 2>/dev/null; then return 0
  fi
  return 1
}

# Safely remove a temp directory after confirmation
# Usage: safe_cleanup_dir <path> <label> <allowed_pattern...>
safe_cleanup_dir() {
  local dir="$1" label="$2"; shift 2
  [[ -z "${dir:-}" || ! -d "$dir" ]] && return 0
  if confirm "Remove ${label} (${dir})?" ; then
    local pattern ok_to_remove=false
    for pattern in "$@"; do
      # shellcheck disable=SC2053  # intentional glob matching
      [[ "$dir" == $pattern ]] && ok_to_remove=true
    done
    if $ok_to_remove; then
      rm -rf "$dir" 2>/dev/null
      ok "Cleaned up ${dir}"
    else
      warn "Unexpected path — skipping automatic removal: ${dir}"
    fi
  else
    info "${label} kept at ${dir}"
  fi
}

# Verify AWS credentials with specific error messages.
# On success, sets ACCOUNT_ID and CALLER_ARN from a single STS call.
verify_aws_credentials() {
  local sts_output sts_rc=0
  sts_output=$(aws sts get-caller-identity --output json 2>&1) || sts_rc=$?
  if [[ $sts_rc -ne 0 ]]; then
    echo ""
    $GUM style --border rounded --border-foreground 196 --padding "1 2" --margin "0 2"       "✗ AWS credentials check failed"       ""       "  Not logged in or insufficient permissions."       ""       "  Quick fixes:"       "    • aws sso login              (if using SSO)"       "    • aws configure              (set up credentials)"       "    • aws sts get-caller-identity (verify who you are)"       ""       "  Or try AWS CloudShell (no setup needed):"       "  https://console.aws.amazon.com/cloudshell"
    echo ""
    fail "Cannot continue without valid AWS credentials."
  fi
  # Extract account and ARN from the single STS response
  ACCOUNT_ID=$(echo "$sts_output" | json_field Account) \
    || fail "Could not determine AWS account ID"
  CALLER_ARN=$(echo "$sts_output" | json_field Arn) \
    || fail "Could not determine caller ARN"
}

# ============================================================================
# Reusable AWS helpers
# ============================================================================

# Resolve the caller identity to an ARN accepted by IAM policy simulation.
# STS assumed-role session ARNs are not valid policy sources, so look up the
# underlying IAM role. get-role also preserves any path in the role ARN.
resolve_policy_source_arn() {
  local caller_arn="$1"
  case "$caller_arn" in
    arn:*:iam::*:user/*|arn:*:iam::*:role/*)
      printf '%s\n' "$caller_arn"
      ;;
    arn:*:sts::*:assumed-role/*/*)
      local assumed_role_suffix role_name role_arn
      assumed_role_suffix="${caller_arn#*:assumed-role/}"
      role_name="${assumed_role_suffix%%/*}"
      if ! role_arn=$(aws iam get-role \
          --role-name "$role_name" \
          --query 'Role.Arn' \
          --output text 2>&1); then
        printf 'Could not resolve assumed role %s: %s\n' "$role_name" "$role_arn"
        return 1
      fi
      case "$role_arn" in
        arn:*:iam::*:role/*) printf '%s\n' "$role_arn" ;;
        *)
          printf 'IAM returned an invalid role ARN for %s: %s\n' "$role_name" "$role_arn"
          return 1
          ;;
      esac
      ;;
    *)
      printf 'Unsupported caller ARN for IAM policy simulation: %s\n' "$caller_arn"
      return 1
      ;;
  esac
}

# Create a private S3 bucket with versioning + KMS encryption
create_s3_bucket() {
  local bucket="$1" region="$2"
  if aws s3api head-bucket --bucket "$bucket" --region "$region" 2>/dev/null; then
    ok "Bucket exists: ${bucket}"; return 0
  fi
  info "Creating bucket: ${bucket}"
  if [[ "$region" == "us-east-1" ]]; then
    aws s3api create-bucket --bucket "$bucket" --region "$region" >/dev/null
  else
    aws s3api create-bucket --bucket "$bucket" --region "$region" \
      --create-bucket-configuration LocationConstraint="$region" >/dev/null
  fi
  aws s3api put-bucket-versioning --bucket "$bucket" \
    --versioning-configuration Status=Enabled --region "$region"
  aws s3api put-bucket-encryption --bucket "$bucket" --region "$region" \
    --server-side-encryption-configuration \
    '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"aws:kms"}}]}'
  aws s3api put-public-access-block --bucket "$bucket" --region "$region" \
    --public-access-block-configuration \
    'BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true'
  ok "Bucket created: ${bucket}"
}

# Try to open a URL in the default browser
open_url() {
  local url="$1"
  for cmd in open xdg-open start; do
    command -v "$cmd" &>/dev/null && "$cmd" "$url" 2>/dev/null && return 0
  done
  [[ -n "${WSL_DISTRO_NAME:-}" ]] && command -v explorer.exe &>/dev/null \
    && explorer.exe "$url" 2>/dev/null && return 0
  return 1
}

# Append a stack's failed resource events to the install log.
log_stack_failures() {
  local stack="$1" region="$2" events
  events=$(command aws --no-cli-pager cloudformation describe-stack-events --stack-name "$stack" --region "$region" \
    --query "StackEvents[?contains(ResourceStatus,'FAILED')]|[:15].[Timestamp,LogicalResourceId,ResourceType,ResourceStatus,ResourceStatusReason]" \
    --output text 2>&1) || true
  _ilog ERROR "failed stack events for ${stack} (${region}):"$'\n'"${events:-<none returned>}"
}

# clean_remote_text TEXT — text from the machine without control or invisible
# characters, links and known kinds of secrets. A named secret takes the rest of
# its line with it, and the next line when its value is there. Patterns cannot
# know every secret, so show few lines. Fails when any step fails: print
# nothing then. sed runs in the C locale: BSD sed stops at bytes that are not UTF-8.
clean_remote_text() {
  local text
  text=$(jq -Rrs '
      gsub("\u001b\\][^\u0007\u001b\n]*(?:\u0007|\u001b\\\\)?"; "")
    | gsub("\u001b\\[[0-?]*[ -/]*[@-~]"; "") | gsub("\u001b[ -/]+[0-~]"; "")
    | gsub("\r"; "\n") | gsub("[\t\\p{Zs}]"; " ")
    | split("\n") | map(gsub("[\\p{Cc}\\p{Cf}]"; "")) | join("\n")
    | gsub("(?<c>[-= ])\\k<c>{99,}"; .c * 3)   # rulers: slow in the rules below
    | gsub("\\\\+(?<q>[\"\u0027])"; .q)' <<<"$1" 2>/dev/null) || return 1
  text=$(export LC_ALL=C; _log_redact "$text" 2>/dev/null) || return 1
  jq -Rrs '
      ("(?<k>(?:(?:api|access|private)[ _-]*key|passw|passphrase|(?<![a-z])pwd|credential|session|cookie"
       + "|authorization|bearer|x-amz-|secret(?!smanager:[a-z]+\\b)|token)[\\w-]*(?: provided)?[\"\u0027]?") as $name
    | "[link removed]" as $link
    # Not a secret: max_tokens with a number. Hidden from the rules, put back last.
    | gsub("max_tokens(?<v>[\"\u0027]? *[:=] *[0-9]+\\b)"; "\u0001" + .v)
    | gsub("-----BEGIN[^\n]*PRIVATE KEY-----[\\s\\S]*?(?:-----END[^\n]*|\\z)"; "<redacted>")
    # Links: with a scheme, user:password@host, host:port/, a query, host/path.
    | gsub("[a-z][a-z0-9+.-]*://\\S*"; $link; "i")
    | gsub("(?<!\\S)[^\\s:]+:[^\\s@]+@\\S+"; $link)
    | gsub("(?<![\\w.-])[\\w.:\\[\\]-]*:[0-9]{2,5}/\\S*"; $link)
    | gsub("(?<!\\S)\\S*[?#&]\\S*(?:=|%3D)\\S*"; $link; "i")
    | gsub("(?<![\\w/.-])(?://)?(?:(?:[A-Za-z0-9-]+\\.)+[A-Za-z]{2,}|localhost|(?:[0-9]{1,3}\\.){3}[0-9]{1,3})/\\S*"; $link)
    # Secrets by shape.
    | gsub("(?<![A-Za-z0-9])(?:ksk_|gh[a-z]_|github_pat_|glpat-|xox[a-z]-|hf_|[rs]k_(?:live|test)_|sk-|AIza)[\\w-]{6,}"; "<redacted>")
    | gsub("[0-9]{6,}:(?:AA[\\w-]*|[\\w-]{25,})"; "<redacted>")
    | gsub("(?=[\\w-]*[0-9])[\\w-]{32,}"; "<redacted>")
    | gsub("(?=[\\w+/=-]*[0-9])(?=[\\w+/=-]*[A-Z])(?=[\\w+/=-]*[a-z])[\\w+/=-]{40,}"; "<redacted>")
    # Secrets by name.
    | gsub($name + "(?: *(?:[:=]|%3D)| +is +(?!(?:required|missing|invalid|empty|expired|wrong|not)(?:[ .,\n]|\\z))))"
        + "(?:[ \"\u0027|>{\\[-]*\n(?!\\s*(?:\\[FAIL\\]|✗))\\s*[^\n]*|[^\n]*)"; .k + " <redacted>"; "i")
    | gsub($name + " +)(?=\\S*[0-9])\\S{6,}"; .k + "<redacted>"; "i")
    | gsub("(?<k>--[\\w-]*(?:key|token|secret|passw|credential)[\\w-]* +|bearer +|\\bkey +(?=\\S*[0-9])(?=\\S{12})|(?<!\\S)-[up] +(?![/~.$]))\\S{4,}"; .k + "<redacted>"; "i")
    | gsub("\u0001"; "max_tokens")' <<<"$text" 2>/dev/null
}

# screen_line TEXT — text that a machine can write (a step, a tag, a name) as one
# line, at most 200 characters, that cannot change the screen: no control or
# invisible characters, and no backslash, because info, ok and warn use echo -e.
# Prints nothing when it fails.
screen_line() {
  jq -rn --arg t "$1" '$t | gsub("[\\p{Cc}\\p{Cf}\\p{Zl}\\p{Zp}\\\\]+"; " ") | .[0:200]' 2>/dev/null || true
}

# show_box_failure ENV_NAME REGION SINCE — print the failure lines, at most 10,
# of the setup log that this install's machine sent to the SSM parameter
# /loki/setup-log. SINCE is the start of this deploy, UTC, as 2026-01-31T12:00:00.
# All installs in the account share the parameter, so take only a version that
# this install's own instance role wrote after SINCE. The history still has it
# when another machine wrote later.
# Prints nothing when there is none, or when it cannot be read or cleaned.
# Always returns 0: it only adds to a failure that is already known.
show_box_failure() {
  local env="$1" region="$2" since="$3" raw text line title
  raw=$(TZ=UTC0 AWS_MAX_ATTEMPTS=2 command aws --no-cli-pager ssm get-parameter-history \
      --name /loki/setup-log --region "$region" --output json \
      --cli-connect-timeout 5 --cli-read-timeout 10 2>/dev/null \
    | jq -r --arg role ":assumed-role/${env}-role/i-" --arg since "$since" '
        [.Parameters[]
          | select(.Type == "String" and (.LastModifiedUser | contains($role)))
          | select(.LastModifiedDate | type == "string"
              and test("^[0-9-]{10}T[0-9:]{8}([.][0-9]+)?([+]00:00|Z)$") and .[0:19] >= $since)]
        | max_by(.Version) | .Value // empty
        # A tool can log its error as one long JSON line: keep only the messages.
        | split("\n") | map(. as $line | [try (fromjson | objects
            | (if [.level, .severity, .event] | tostring | test("error|fatal|critical|fail|\\b[56]0\\b"; "i") then "error: " else "" end) as $level
            | [.. | objects | (.message?, .error?) | strings | select(test("\\S")) | gsub("\\s+"; " ")] | select(. != [])
            | $level + join(": ")) catch empty] | .[0] // $line) | join("\n")' 2>/dev/null) || return 0
  [[ -n "$raw" ]] || return 0
  text=$(clean_remote_text "$raw") || return 0
  # Only lines that name a failure: any other line can hold a secret that no
  # pattern knows, and does not help.
  text=$(grep -iE '^ *(✗|\[FAIL\])|error|fatal|fail|denied|unauthorized|forbidden|refused|invalid|not (found|authorized|allowed)|no such|unable|cannot|could not|timed? ?out|exception|killed|no space' \
    <<<"$text" | tail -n 10) || return 0

  # bootstrap.sh writes one of these lines last when it fails.
  if grep -qE '^\[FAIL\].*(exited unexpectedly|install failed|not found)' <<<"$text"; then
    title="Setup failed on the machine. From its log (known secrets and links removed):"
  else
    title="From the last log the machine sent (known secrets and links removed). It may not show why setup failed:"
  fi
  echo ""
  echo -e "  ${BOLD}${title}${NC}"
  while IFS= read -r line; do printf '    %s\n' "${line:0:300}"; done <<<"$text"
  echo ""
  _ilog ERROR "${title}"$'\n'"${text}"
}

# Run a command, capture output; on failure show full log and exit.
# Sets _RUN_LOG to the temp file path so caller can grep it.
run_or_fail() {
  local label="$1"; shift
  dbg "run_or_fail: $label -> $*"
  _RUN_LOG=$(mktemp)

  # gum spin runs external commands directly — simple and reliable.
  # Do NOT pass bash functions here; call them directly instead.
  local rc=0
  $GUM spin --spinner dot --title "  $label" -- \
    bash -c '"$@" > "'"$_RUN_LOG"'" 2>&1' _ "$@" \
    || rc=$?

  # Append to persistent install log for debugging
  { echo "=== ${label} (rc=$rc) ==="; cat "$_RUN_LOG"; echo ""; } >> "$INSTALL_LOG" 2>/dev/null

  if [[ $rc -ne 0 ]]; then
    warn "${label} failed:"; cat "$_RUN_LOG"; rm -f "$_RUN_LOG"
    fail "${label} exited with code $rc"
  fi
}

# Build the SSM connect command for a given instance (or placeholder)
ssm_connect_cmd() {
  local target="${1:-\$INSTANCE_ID}"
  local cmd="aws ssm start-session --target ${target}"
  local doc_name="${SSM_DOC_NAME:-Lowkey-Session-${PACK_NAME:-openclaw}}"
  if [[ -n "$doc_name" ]] && aws ssm describe-document --name "$doc_name" --region "$DEPLOY_REGION" &>/dev/null 2>&1; then
    cmd+=" --document-name ${doc_name}"
  fi
  cmd+=" --region ${DEPLOY_REGION}"
  echo "$cmd"
}

# ============================================================================
# Phase: Banner
# ============================================================================
show_banner() {
  # Resolve commit/date from git if running from a clone, otherwise use stamped values
  local commit="$INSTALLER_COMMIT" date="$INSTALLER_DATE"
  if [[ "$commit" == "dev" ]] && command -v git &>/dev/null; then
    if [[ -d "$SCRIPT_DIR/.git" ]]; then
      commit=$(git -C "$SCRIPT_DIR" rev-parse --short HEAD 2>/dev/null || echo "unknown")
      date=$(git -C "$SCRIPT_DIR" log -1 --format='%ci' 2>/dev/null | cut -d: -f1,2 || echo "unknown")
    fi
  fi
  # Piped from curl there is no clone: show the version, leave out the rest.
  local version_line="v${INSTALLER_VERSION}"
  if [[ -n "$commit" && "$commit" != "dev" && "$commit" != "unknown" ]]; then version_line+="  ${commit}"; fi
  if [[ -n "$date" && "$date" != "unknown" ]]; then version_line+="  ${date}"; fi

  echo ""
  echo ""
  echo -e "  ${CYAN}    __                    __              ${NC}"
  echo -e "  ${CYAN}   / /   ____  _      __ / /__ ___   __  __${NC}"
  echo -e "  ${BLUE}  / /   / __ \\| | /| / // //_// _ \\ / / / /${NC}"
  echo -e "  ${BLUE} / /___/ /_/ /| |/ |/ // ,<  /  __// /_/ / ${NC}"
  echo -e "  ${MAGENTA}/_____/\\____/ |__/|__//_/|_| \\___/ \\__, /  ${NC}"
  echo -e "  ${MAGENTA}                                   /____/   ${NC}"
  echo ""
  echo -e "  ${DIM}AWS Agent Installer  ${version_line}${NC}"
  echo ""
  if [[ "$AUTO_YES" == true ]]; then
    local auto_msg="Running in non-interactive mode"
    [[ -n "${PRESELECT_PACK}" ]] && auto_msg+=", pack: ${PRESELECT_PACK}"
    [[ -n "${PRESELECT_METHOD}" ]] && auto_msg+=", method: ${PRESELECT_METHOD}"
    [[ -n "${PRESELECT_PROFILE}" ]] && auto_msg+=", profile: ${PRESELECT_PROFILE}"
    info "$auto_msg"
  fi
}

# ── Welcome & prerequisites prompt ───────────────────────────────────────────
show_welcome() {
  if [[ "$AUTO_YES" == true ]]; then return 0; fi

  echo ""
  $GUM style --border rounded --border-foreground 39 --padding "1 2" --margin "0 2"     "🚀  Lowkey Agent Installer"     ""     "You'll need:"     "  • AWS CLI logged in with admin access"     "  • A sandbox AWS account (recommended)"     ""     "Easiest: run this from AWS CloudShell"     "https://console.aws.amazon.com/cloudshell"
  echo ""

  local choice
  _gum_or_die choice $GUM choose --header "  Ready?" "Continue" "Learn more" "Quit" || choice="Continue"
  case "$choice" in
    "Learn more")
      _show_prerequisites_detail
      local choice2
      _gum_or_die choice2 $GUM choose --header "  Ready?" "Continue" "Quit" || choice2="Continue"
      if [[ "$choice2" == "Quit" ]]; then
        info "No resources created. Re-run when ready."
        exit 0
      fi
      ;;
    "Quit")
      info "No resources created. Re-run when ready."
      exit 0
      ;;
  esac
}

_show_prerequisites_detail() {
  echo ""
  $GUM style --border rounded --border-foreground 39 --padding "1 2" --margin "0 2"     "Prerequisites"     ""     "1. AWS Account (sandbox/dev recommended)"     "   https://aws.amazon.com/free"     ""     "2. Admin credentials — any of these work:"     "   • AWS CloudShell (zero setup)"     "     https://console.aws.amazon.com/cloudshell"     "   • SSO login: aws configure sso && aws sso login"     "     https://docs.aws.amazon.com/cli/latest/userguide/sso"     "   • IAM user keys: aws configure"     "     https://docs.aws.amazon.com/IAM/latest/UserGuide/"     ""     "3. Permissions (admin role covers all):"     "   CloudFormation, EC2, IAM, SSM, SecretsManager"     ""     "4. Supported regions: any with Bedrock model access"     "   https://docs.aws.amazon.com/bedrock/latest/userguide/"
  echo ""
}


# Minimum AWS CLI version — aws account subcommand requires 2.8+.
MIN_AWS_CLI_MAJOR=2
MIN_AWS_CLI_MINOR=8
_AWS_CLI_MAJOR=""
_AWS_CLI_MINOR=""

# Parse AWS CLI version string → sets _AWS_CLI_MAJOR, _AWS_CLI_MINOR.
_parse_aws_cli_version() {
  local ver_str
  ver_str=$(aws --version 2>&1 | head -1)
  # "aws-cli/2.33.15 Python/..." → "2.33.15"
  local ver
  ver=$(printf '%s' "$ver_str" | sed -n 's|^aws-cli/\([0-9][0-9.]*\).*|\1|p')
  _AWS_CLI_MAJOR=$(printf '%s' "$ver" | cut -d. -f1)
  _AWS_CLI_MINOR=$(printf '%s' "$ver" | cut -d. -f2)
}

# Check if current AWS CLI meets the minimum version.
_aws_cli_is_current() {
  _parse_aws_cli_version
  [[ -n "$_AWS_CLI_MAJOR" && -n "$_AWS_CLI_MINOR" ]] || return 1
  if [[ $_AWS_CLI_MAJOR -gt $MIN_AWS_CLI_MAJOR ]]; then return 0; fi
  if [[ $_AWS_CLI_MAJOR -eq $MIN_AWS_CLI_MAJOR && $_AWS_CLI_MINOR -ge $MIN_AWS_CLI_MINOR ]]; then return 0; fi
  return 1
}

# Update AWS CLI v2 in-place. Supports Linux and macOS.
_update_aws_cli() {
  local os
  os=$(uname -s)
  info "Updating AWS CLI..."
  case "$os" in
    Linux)
      local tmp_dir
      tmp_dir=$(mktemp -d)
      if curl -sfL "https://awscli.amazonaws.com/awscli-exe-linux-$(uname -m).zip" -o "$tmp_dir/awscliv2.zip"; then
        ( cd "$tmp_dir" && unzip -oq awscliv2.zip && sudo ./aws/install --update 2>/dev/null ) || {
          # Try without sudo (user installs, CloudShell)
          ( cd "$tmp_dir" && ./aws/install --update --install-dir "$HOME/.local/aws-cli" --bin-dir "$HOME/.local/bin" 2>/dev/null ) || true
        }
      fi
      rm -rf "$tmp_dir"
      ;;
    Darwin)
      # macOS: download .pkg and install
      # A folder: macOS mktemp fills in Xs only at the end of a name.
      local tmp_dir
      tmp_dir=$(mktemp -d /tmp/lowkey-awscli.XXXXXX)
      if curl -sfL "https://awscli.amazonaws.com/AWSCLIV2.pkg" -o "$tmp_dir/AWSCLIV2.pkg"; then
        sudo installer -pkg "$tmp_dir/AWSCLIV2.pkg" -target / 2>/dev/null || true
      fi
      rm -rf "$tmp_dir"
      ;;
    *)
      warn "Auto-update not supported on $os — update manually: https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html"
      return 1
      ;;
  esac
  # Re-hash so bash picks up the new binary
  hash -r 2>/dev/null || true
}

# Ensure AWS CLI is at minimum version, offer to update if not.
ensure_aws_cli_current() {
  if _aws_cli_is_current; then
    return 0
  fi
  _parse_aws_cli_version
  warn "AWS CLI ${_AWS_CLI_MAJOR:-?}.${_AWS_CLI_MINOR:-?} is below minimum ${MIN_AWS_CLI_MAJOR}.${MIN_AWS_CLI_MINOR}"
  if [[ "$AUTO_YES" == "true" ]]; then
    _update_aws_cli || true
  else
    echo ""
    echo "  Lowkey requires AWS CLI ${MIN_AWS_CLI_MAJOR}.${MIN_AWS_CLI_MINOR}+ for all features."
    echo "  Current version: ${_AWS_CLI_MAJOR:-?}.${_AWS_CLI_MINOR:-?}"
    echo ""
    if confirm "Update AWS CLI now?"; then
      _update_aws_cli || true
    else
      warn "Continuing with older AWS CLI — some features (e.g. account rename) may be unavailable"
      return 0
    fi
  fi
  # Verify update worked
  if _aws_cli_is_current; then
    _parse_aws_cli_version
    ok "AWS CLI updated to ${_AWS_CLI_MAJOR}.${_AWS_CLI_MINOR}"
  else
    warn "AWS CLI update may have failed — continuing with current version"
  fi
}

# ============================================================================
# Phase: Pre-flight checks
# ============================================================================
preflight_checks() {
  step "Pre-flight checks"

  if [[ "$DEBUG_IN_REPO" == "true" ]]; then
    git rev-parse --show-toplevel &>/dev/null \
      || fail "--debug-in-repo requires running from inside the lowkey repo directory."
    ok "Debug mode: repo root is $(pwd)"
    info "Debug log: ${INSTALL_LOG}"
  fi

  ok "gum UI: $($GUM --version 2>/dev/null || echo installed)"

  require_cmd aws "AWS CLI not found. Install: https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html"
  ensure_aws_cli_current
  ok "AWS CLI: $(aws --version 2>&1 | head -1)"

  require_cmd jq "jq is required but not found. Install: https://jqlang.github.io/jq/download/"

  verify_aws_credentials
  # ACCOUNT_ID and CALLER_ARN are now set by verify_aws_credentials (single STS call)
  REGION=$(aws configure get region 2>/dev/null || echo "us-east-1")

  ok "Identity: ${CALLER_ARN}"
  echo ""
  echo -e "  ${BOLD}Account:${NC}  ${ACCOUNT_ID}"
  echo -e "  ${BOLD}Region:${NC}   ${REGION}"
  echo -e "  ${BOLD}Branch:${NC}   ${REPO_BRANCH}  ${DIM}(used by EC2 bootstrap)${NC}"
  echo ""

  if [[ "$INSTALL_MODE" != "simple" ]]; then
    warn "Lowkey will get AdministratorAccess on this ENTIRE account."
    warn "Use a dedicated sandbox account — never deploy in production."
    echo ""
    confirm_or_abort "Deploy to account ${ACCOUNT_ID} in ${REGION}?" "default_yes"
    check_permissions
  else
    ok "Using current account and region"
  fi

  check_bedrock_access
}

# Verify Bedrock is reachable AND models can actually be invoked on this
# account. Model access grants are per-account/per-region and are the #1
# silent install-killer: everything deploys green, then the agent can't
# think. Non-fatal — warns and lets the user continue informed.
BEDROCK_ACCESS_OK="unknown"
# bedrock_region_for DEPLOY_REGION — the region the machine uses for Bedrock:
# the deploy region when it is a supported Bedrock region, else us-east-1
# (widest model availability, cross-region inference).
bedrock_region_for() {
  local bedrock_allowed="us-east-1 us-west-2 eu-west-1 eu-central-1 eu-north-1 ap-northeast-1 ap-southeast-1"
  if [[ " $bedrock_allowed " == *" $1 "* ]]; then echo "$1"; else echo "us-east-1"; fi
}
# Same block as packs/codex-cli/resources/codex-region.sh.
# >>> codex-model-regions >>>
# codex_model_regions MODEL — the regions whose Bedrock endpoint for Codex
# answers for MODEL. Measured 2026-12-27 with one real `codex exec` per model in
# each of the 17 regions that are on by default. Measure again when a model is
# added: `aws bedrock list-foundation-models` also names models that answer 404.
# A model that is not listed here gets us-east-1, which serves the most.
codex_model_regions() {
  case "$1" in
    openai.gpt-5.5) echo "us-east-1 us-east-2" ;;
    *)              echo "us-east-1" ;;
  esac
}
codex_region_serves() { [[ " $(codex_model_regions "$1") " == *" $2 "* ]]; }
# codex_region_pick MODEL MACHINE_REGION — the machine's own region when it
# serves MODEL, else the nearest region that does.
codex_region_pick() {
  local regions; regions="$(codex_model_regions "$1")"
  if codex_region_serves "$1" "$2"; then echo "$2"; return 0; fi
  case "$2" in
    us-west-*) if codex_region_serves "$1" us-east-2; then echo us-east-2; return 0; fi ;;
  esac
  echo "${regions%% *}"
}
# codex_region_crosses FROM TO — true when TO is in another country or area
# (us, eu, ca, ap, ...; us-gov is its own).
codex_region_crosses() {
  local from="${1%%-*}" to="${2%%-*}"
  [[ "$1" != us-gov-* ]] || from="us-gov"
  [[ "$2" != us-gov-* ]] || to="us-gov"
  [[ "${from}" != "${to}" ]]
}
codex_region_valid() { [[ "$1" =~ ^[a-z]{2}(-[a-z]+)+-[0-9]+$ ]]; }
# <<< codex-model-regions <<<

# codex_bedrock_model — the model Codex will use on Bedrock in this install, or
# nothing when the install does not run Codex on Bedrock. Before the pack is
# chosen it goes by the flags.
codex_bedrock_model() {
  local pack="${PACK_NAME:-${PRESELECT_PACK:-}}"
  [[ -n "${pack}" || "${AUTO_YES}" != true ]] || pack="openclaw"   # what -y picks
  if [[ "${pack}" == "troika" ]] || [[ -z "${pack}" && -n "${TROIKA_CODEX_MODEL:-}" ]]; then
    echo "${TROIKA_CODEX_MODEL:-openai.gpt-5.5}"
  elif [[ -z "${pack}" || "${pack}" == "kirocrew" ]] \
     && [[ "${KIROCREW_HARNESS:-}" == "codex-cli" && "${KIROCREW_HARNESS_ACCESS:-bedrock}" == "bedrock" ]]; then
    echo "${KIROCREW_HARNESS_MODEL:-$(kirocrew_harness_default_model codex-cli bedrock)}"
  fi
}

# resolve_codex_region — set CODEX_MODEL_REGION and CODEX_REGION. Another
# country or area needs a yes: from the wizard, or from --codex-region. With
# "preview" nothing is asked yet: advanced mode chooses the region later.
resolve_codex_region() {
  local model machine="${DEPLOY_REGION:-$REGION}"
  CODEX_REGION=""; CODEX_MODEL_REGION=""
  model="$(codex_bedrock_model)"
  if [[ -z "${model}" ]]; then
    [[ -z "${CODEX_REGION_FLAG}" || -z "${PACK_NAME:-}" ]] \
      || warn "--codex-region is not used: this install does not run Codex on Bedrock."
    return 0
  fi
  if [[ -n "${CODEX_REGION_FLAG}" ]]; then
    CODEX_REGION="${CODEX_REGION_FLAG}"; CODEX_MODEL_REGION="${CODEX_REGION_FLAG}"
    codex_region_serves "${model}" "${CODEX_REGION}" \
      || warn "${CODEX_REGION} is not known to serve ${model} to Codex: chats may fail with 404. Known: $(codex_model_regions "${model}")"
    return 0
  fi
  CODEX_MODEL_REGION="$(codex_region_pick "${model}" "${machine}")"
  [[ "${1:-}" != "preview" ]] || return 0
  codex_region_crosses "${machine}" "${CODEX_MODEL_REGION}" || return 0
  CODEX_REGION="${CODEX_MODEL_REGION}"
  [[ "${CODEX_REGION_YES}" != "${model} ${CODEX_REGION}" ]] || return 0
  if [[ "${AUTO_YES}" == true ]]; then
    fail "Codex's model ${model} is not served near ${machine}. The nearest region is ${CODEX_REGION}; prompts and answers would go there. Nothing was built. To accept that, add: --codex-region ${CODEX_REGION}"
  fi
  warn "Codex's model ${model} is not served near ${machine}. The nearest region is ${CODEX_REGION}."
  if ! confirm "Send Codex prompts and answers to ${CODEX_REGION}?" "default_no"; then
    info "Nothing was built. Run the installer again and pick another agent."
    exit 0
  fi
  CODEX_REGION_YES="${model} ${CODEX_REGION}"
}

check_bedrock_access() {
  # First: with -y it can stop the install.
  if [[ "${AUTO_YES}" == true || "${INSTALL_MODE:-}" == "simple" ]]; then
    resolve_codex_region
  else
    resolve_codex_region preview
  fi

  # Probe the region Bedrock will actually use.
  local probe_region
  probe_region="$(bedrock_region_for "${DEPLOY_REGION:-$REGION}")"

  echo ""
  info "Checking Bedrock access in ${probe_region}..."

  # 1) Service reachable + IAM allows Bedrock at all?
  if ! aws bedrock list-foundation-models --region "$probe_region" \
       --query 'modelSummaries[0].modelId' --output text >/dev/null 2>&1; then
    BEDROCK_ACCESS_OK="false"
    warn "Bedrock is not reachable in ${probe_region} (service unavailable or IAM denies bedrock:*)."
    _bedrock_access_guidance "$probe_region"
    return 0
  fi

  # 2) Can a model actually be invoked? (catches missing model-access grants,
  #    which list-foundation-models does NOT detect)
  # Cross-region inference profile prefix must match the probe region's geo.
  # Asia: this model has no "apac." profile. The packs use "global." there too.
  local geo_prefix
  case "$probe_region" in
    eu-*) geo_prefix="eu" ;;
    ap-*) geo_prefix="global" ;;
    *)    geo_prefix="us" ;;
  esac
  local probe_model="${geo_prefix}.anthropic.claude-sonnet-4-6"

  # Capability probe: --generate-cli-skeleton is offline and exits 0 iff the
  # subcommand exists (unlike `aws ... help`, which needs groff and can fail
  # on minimal systems even when the command is present). `converse` has been
  # in CLI v2 for years; this only trips on genuinely ancient installs.
  if ! aws bedrock-runtime converse --generate-cli-skeleton >/dev/null 2>&1; then
    warn "AWS CLI lacks 'bedrock-runtime converse' — updating AWS CLI..."
    _update_aws_cli || true
    hash -r  # forget cached path in case the binary location changed
    if ! aws bedrock-runtime converse --generate-cli-skeleton >/dev/null 2>&1; then
      BEDROCK_ACCESS_OK="unknown"
      warn "AWS CLI update failed or still lacks 'bedrock-runtime converse' — skipping invoke check."
      ok "Bedrock service reachable in ${probe_region}"
      return 0
    fi
    ok "AWS CLI updated: $(aws --version 2>&1 | head -1)"
  fi

  local invoke_err=""
  if invoke_err=$(aws bedrock-runtime converse \
      --model-id "$probe_model" \
      --messages '[{"role":"user","content":[{"text":"ping"}]}]' \
      --inference-config '{"maxTokens":1}' \
      --region "$probe_region" 2>&1 >/dev/null); then
    BEDROCK_ACCESS_OK="true"
    ok "Bedrock model access verified (${probe_model} @ ${probe_region})"
  elif grep -qiE "ThrottlingException|TooManyRequests|ServiceQuotaExceeded" <<<"$invoke_err"; then
    # Throttled = the account CAN invoke; access is granted
    BEDROCK_ACCESS_OK="true"
    ok "Bedrock model access verified (throttled response — access is enabled)"
  else
    BEDROCK_ACCESS_OK="false"
    warn "Bedrock is reachable, but model invocation FAILED on this account."
    echo -e "    ${DIM}$(echo "$invoke_err" | head -1)${NC}"
    _bedrock_access_guidance "$probe_region"
  fi

  # Phase 5: Codex (Bedrock Mantle) model probe, in the region Codex will call —
  # non-fatal, independent of the Sonnet result above. BEDROCK_ACCESS_OK tracks
  # Sonnet only.
  if [[ -n "${CODEX_MODEL_REGION}" ]]; then
    _check_codex_model_access "$(codex_bedrock_model)" "${CODEX_MODEL_REGION}"
  fi
}

_bedrock_access_guidance() {
  local probe_region="$1"
  echo ""
  echo -e "  ${YELLOW}${BOLD}Bedrock model access is currently NOT enabled for this account.${NC}"
  echo ""
  echo "  The install can continue, but the agent will not be able to use"
  echo "  Bedrock inference out of the box. What this means for you:"
  echo ""
  echo -e "  ${BOLD}1. After install:${NC} log in to your chosen agent and configure a"
  echo "     3rd-party inference provider (e.g. an Anthropic or OpenAI API key)"
  echo "     so the agent works while Bedrock access is being sorted out."
  echo ""
  echo -e "  ${BOLD}2. In parallel:${NC} ask your AWS account representatives / support to"
  echo "     help enable Bedrock model access and raise the Bedrock quotas"
  echo "     for this account."
  echo ""
  echo "  Self-service model access (if available to your account):"
  echo "  https://${probe_region}.console.aws.amazon.com/bedrock/home?region=${probe_region}#/modelaccess"
  echo ""
  confirm_or_abort "Continue with the install anyway?" "default_yes"
}

# A model whose tokens-per-minute quota is 0 (a new model the account was never
# granted) answers every Codex chat with "429 Too Many Requests". A one-token
# converse on the model's global inference profile is throttled the same way;
# a model with quota answers or refuses the request as invalid. Non-fatal.
_warn_codex_model_throttled() {
  local codex_model="$1" probe_region="$2" err=""
  err=$(aws bedrock-runtime converse \
      --model-id "global.${codex_model}" \
      --messages '[{"role":"user","content":[{"text":"ping"}]}]' \
      --inference-config '{"maxTokens":1}' \
      --region "$probe_region" 2>&1 >/dev/null) && return 0
  grep -qiE "ThrottlingException|TooManyRequests" <<<"$err" || return 0
  warn "A test request to '${codex_model}' was throttled: its tokens-per-minute quota in this account may be 0."
  echo "  Codex chats on this model then fail with '429 Too Many Requests' until the quota is raised."
  echo "  Check 'tokens per minute for <model name>' under Amazon Bedrock in Service Quotas:"
  echo "  https://${probe_region}.console.aws.amazon.com/servicequotas/home/services/bedrock/quotas"
  echo "  The install will continue. Choose another model if this one must answer now."
}

# Phase 5: Probe Bedrock Mantle (openai.*) model access for Troika's Codex CLI.
# Mantle models use the OpenAI-compatible Responses API, NOT bedrock-runtime
# converse — attempt converse first; fall back to list-foundation-models grep
# for openai.* ids. Non-fatal: warns and lets the install continue.
_check_codex_model_access() {
  local codex_model="$1"
  local probe_region="$2"

  echo ""
  info "Checking Codex (Bedrock Mantle) model access: ${codex_model} @ ${probe_region}..."

  # Attempt 1: converse — Mantle models likely return UnsupportedOperationException
  # (they use the OpenAI-compatible Responses API path, not converse). We try
  # anyway because the error response is informative and throttle = access OK.
  local codex_err=""
  if codex_err=$(aws bedrock-runtime converse \
      --model-id "$codex_model" \
      --messages '[{"role":"user","content":[{"text":"ping"}]}]' \
      --inference-config '{"maxTokens":1}' \
      --region "$probe_region" 2>&1 >/dev/null); then
    ok "Codex Mantle model verified via converse (${codex_model})"
    return 0
  elif grep -qiE "ThrottlingException|TooManyRequests|ServiceQuotaExceeded" <<<"$codex_err"; then
    ok "Codex Mantle model access verified (throttled — access is enabled)"
    return 0
  fi

  # Attempt 2: list-foundation-models grep for openai.* ids.
  # Confirms Bedrock Mantle is visible/available in this region + account,
  # even if converse is unsupported for Mantle model IDs.
  local openai_ids=""
  openai_ids=$(aws bedrock list-foundation-models \
    --region "$probe_region" \
    --query "modelSummaries[?contains(modelId, 'openai')]" \
    --output text 2>/dev/null || true)

  if [[ -n "$openai_ids" ]]; then
    ok "Bedrock Mantle models visible (openai.* ids found in ${probe_region})"
    info "Codex CLI uses the OpenAI-compatible Responses API — converse probe does not apply."
    _warn_codex_model_throttled "$codex_model" "$probe_region"
  else
    warn "Codex Mantle model '${codex_model}' may not be accessible in ${probe_region}."
    echo -e "    ${DIM}$(echo "$codex_err" | head -1)${NC}"
    echo ""
    echo "  Troika's Codex CLI uses Amazon Bedrock Mantle (openai.* model IDs)."
    echo "  Bedrock Mantle access is separate from Anthropic model access."
    echo "  Enable Mantle model access (if available to your account):"
    echo "  https://${probe_region}.console.aws.amazon.com/bedrock/home?region=${probe_region}#/modelaccess"
    echo ""
    echo "  Note: Bedrock Mantle is region-limited; us-east-1 is the recommended region."
    echo "  The install will continue — Codex will not function until access is enabled."
    echo ""
    # Non-fatal: no confirm_or_abort (user already saw Sonnet warning if applicable)
  fi
}

# Resolve whether CloudFormation must create the default VPC-wide BPA
# exclusion. New VPCs always need one. For reused VPCs, avoid creating a
# duplicate when an active allow-bidirectional exclusion already covers it.
resolve_vpc_bpa_exclusion() {
  CREATE_VPC_BPA_EXCLUSION="true"
  VPC_BPA_EXCLUSION_STATUS="will be created"

  [[ -n "${EXISTING_VPC_ID:-}" ]] || return 0

  local check_region="${DEPLOY_REGION:-$REGION}"
  local target_suffix=":vpc/${EXISTING_VPC_ID}"
  local exclusions_json

  # Known limitation: only the first 100 exclusions in the region are
  # inspected. Accounts holding more are an accepted edge case for now — see
  # the BPA section in deploy/cloudformation/README.md.
  if ! exclusions_json=$(aws ec2 describe-vpc-block-public-access-exclusions \
      --region "$check_region" --max-results 100 --output json 2>&1) \
     || ! printf '%s' "$exclusions_json" | jq -e . >/dev/null 2>&1; then
    fail "Could not inspect VPC BPA exclusions for ${EXISTING_VPC_ID} in ${check_region}. Refusing to risk a duplicate exclusion. AWS said: ${exclusions_json}"
  fi

  local exclusion_json
  exclusion_json=$(printf '%s' "$exclusions_json" | jq -c --arg suffix "$target_suffix" '
    [.VpcBlockPublicAccessExclusions[]?
      | select((.ResourceArn // "") | endswith($suffix))][0] // empty
  ')

  [[ -n "$exclusion_json" ]] || return 0

  local exclusion_state exclusion_mode exclusion_reason
  exclusion_state=$(printf '%s' "$exclusion_json" | jq -r '.State // "unknown"')
  exclusion_mode=$(printf '%s' "$exclusion_json" | jq -r '.InternetGatewayExclusionMode // "unknown"')
  exclusion_reason=$(printf '%s' "$exclusion_json" | jq -r '.Reason // empty')

  case "$exclusion_state" in
    create-complete|update-complete)
      case "$exclusion_mode" in
        allow-bidirectional)
          CREATE_VPC_BPA_EXCLUSION="false"
          VPC_BPA_EXCLUSION_STATUS="already exists"
          ;;
        allow-egress)
          fail "VPC ${EXISTING_VPC_ID} has an egress-only BPA exclusion. LowKey requires allow-bidirectional so ingress can reach this VPC. Update or remove the existing exclusion, then rerun the wizard."
          ;;
        *)
          fail "VPC ${EXISTING_VPC_ID} has a BPA exclusion with unsupported mode '${exclusion_mode}'. LowKey requires allow-bidirectional."
          ;;
      esac
      ;;
    create-in-progress|update-in-progress)
      fail "VPC ${EXISTING_VPC_ID} has a BPA exclusion still in state '${exclusion_state}'. Wait for it to complete, then rerun the wizard so no pack starts before the exclusion is active."
      ;;
    *)
      fail "VPC ${EXISTING_VPC_ID} has a BPA exclusion in unusable state '${exclusion_state}'${exclusion_reason:+: ${exclusion_reason}}. Resolve that exclusion, then rerun the wizard."
      ;;
  esac
}

# File a +5 VPC quota increase for the account. Prints the request id;
# returns 1 when AWS did not take the request.
request_vpc_quota_increase() {
  local region="$1" limit="$2" request_id
  request_id=$(aws service-quotas request-service-quota-increase \
    --service-code vpc --quota-code L-F678F1CE \
    --desired-value $((limit + 5)) --region "$region" \
    --query 'RequestedQuota.Id' --output text 2>/dev/null || echo "")
  [[ -n "$request_id" && "$request_id" != "None" ]] || return 1
  echo "$request_id"
}

# A quota belongs to the account, not to this deployment. The wizard asks a
# person before it files an increase. A headless (-y) install files one only
# with --request-vpc-quota-increase, and never deploys into a full quota.
check_vpc_quota() {
  local check_region="${DEPLOY_REGION:-$REGION}"
  echo ""
  info "Checking VPC quota in ${check_region}..."
  local vpc_count vpc_limit
  vpc_count=$(aws ec2 describe-vpcs --region "$check_region" \
    --query 'length(Vpcs)' --output text 2>/dev/null || echo "0")
  vpc_limit=$(aws service-quotas get-service-quota \
    --service-code vpc --quota-code L-F678F1CE --region "$check_region" \
    --query 'Quota.Value' --output text 2>/dev/null || echo "5")
  # Truncate decimals (quota API returns 5.0) and validate numeric
  vpc_limit=${vpc_limit%%.*}
  [[ "$vpc_count" =~ ^[0-9]+$ ]] || vpc_count=0
  [[ "$vpc_limit" =~ ^[0-9]+$ ]] || vpc_limit=5

  local remaining=$((vpc_limit - vpc_count)) request_id
  local quota_url="https://${check_region}.console.aws.amazon.com/servicequotas/home/services/vpc/quotas/L-F678F1CE"
  if [[ $remaining -le 0 ]]; then
    echo ""
    echo -e "  ${RED}VPC quota reached: ${vpc_count}/${vpc_limit} VPCs in ${check_region}${NC}"
    echo "  Lowkey needs 1 VPC. You have none remaining."
    echo ""
    if [[ "$AUTO_YES" == true ]]; then
      if [[ "${REQUEST_VPC_QUOTA_INCREASE:-false}" != true ]]; then
        echo "  Nothing was created. Ways forward:"
        echo "    - reuse a VPC:      rerun with --vpc-id <vpc-id>"
        echo "    - free a VPC:       delete one you no longer need in ${check_region}"
        echo "    - raise the quota:  rerun with --request-vpc-quota-increase, or ask at"
        echo "                        ${quota_url}"
        echo ""
        fail "VPC quota reached: ${vpc_count}/${vpc_limit} VPCs in ${check_region}. Headless mode does not change account quotas unasked."
      fi
      request_id=$(request_vpc_quota_increase "$check_region" "$vpc_limit") \
        || fail "VPC quota reached: ${vpc_count}/${vpc_limit} VPCs in ${check_region}, and the increase could not be requested. Request it at ${quota_url}"
      ok "Quota increase requested (id: ${request_id}, new limit: $((vpc_limit + 5)) VPCs)"
      fail "VPC quota reached: ${vpc_count}/${vpc_limit} VPCs in ${check_region}. Nothing was created. Rerun once the increase is approved (usually within minutes)."
    fi
    if confirm "Request a VPC quota increase (+5) now?" "default_yes"; then
      if request_id=$(request_vpc_quota_increase "$check_region" "$vpc_limit"); then
        ok "Quota increase requested (id: ${request_id})"
        info "New limit: $((vpc_limit + 5)) VPCs — usually approved within minutes"
        info "Check status: ${quota_url}"
        echo ""
        confirm_or_abort "Continue with deployment (quota increase pending)?" "default_yes"
      else
        warn "Could not request quota increase automatically"
        echo "  Request manually: ${quota_url}"
        confirm_or_abort "Continue anyway (deploy will likely fail)?"
      fi
    else
      confirm_or_abort "Continue anyway (deploy will likely fail)?"
    fi
  elif [[ $remaining -le 1 ]]; then
    warn "VPC quota is tight: ${vpc_count}/${vpc_limit} VPCs in ${check_region} (${remaining} remaining)"
    echo "  Lowkey needs 1 VPC."
    if [[ "$AUTO_YES" == true && "${REQUEST_VPC_QUOTA_INCREASE:-false}" != true ]]; then
      info "Headless mode: no quota increase requested (pass --request-vpc-quota-increase to file one)"
    elif confirm "Request a quota increase (+5) as a precaution?" ; then
      request_vpc_quota_increase "$check_region" "$vpc_limit" >/dev/null \
        && ok "Quota increase requested (+5)" \
        || warn "Could not request quota increase (non-fatal)"
    fi
  else
    ok "VPC quota: ${vpc_count}/${vpc_limit} used (${remaining} remaining)"
  fi
}

# True when no CloudFormation stack of this environment name exists in the
# region (the edge stack always lives in us-east-1). Stops the install when
# AWS gives any answer other than "exists" or "does not exist".
env_name_is_free() {
  local name="$1" region="$2" stack stack_region err
  for stack in "${name}-stack:${region}" "${name}-edge-stack:us-east-1"; do
    stack_region="${stack##*:}"
    stack="${stack%%:*}"
    if err=$(aws cloudformation describe-stacks --stack-name "$stack" --region "$stack_region" \
        --query 'Stacks[0].StackName' --output text 2>&1); then
      return 1
    fi
    [[ "$err" == *"does not exist"* ]] \
      || fail "Could not check whether stack ${stack} exists in ${stack_region}. AWS said: ${err}"
  done
  return 0
}

# Set ENV_NAME to <pack>-<deployments + 1>-<4 random hex digits>.
# The suffix is random, not the clock: two installs started in the same second
# get different names. A name whose stack already exists is never picked, so
# an install cannot update or collide with another deployment's stack.
pick_env_name() {
  local pack="$1" region="$2" existing_count suffix candidate attempt
  existing_count=$(aws ec2 describe-vpcs \
    --filters "Name=tag:loki:managed,Values=true" \
    --region "$region" \
    --query 'length(Vpcs)' --output text 2>/dev/null || echo "0")
  [[ "$existing_count" =~ ^[0-9]+$ ]] || existing_count=0
  for attempt in 1 2 3 4 5 6 7 8 9 10; do
    suffix=$(od -An -N2 -tx1 /dev/urandom 2>/dev/null | tr -d ' \n' || true)
    [[ "$suffix" =~ ^[0-9a-f]{4}$ ]] || suffix=$(printf '%04x' $(( (RANDOM << 8 ^ RANDOM) & 0xffff )))
    candidate="${pack}-$((existing_count + 1))-${suffix}"
    if env_name_is_free "$candidate" "$region"; then
      ENV_NAME="$candidate"
      ok "Environment: ${ENV_NAME}"
      return 0
    fi
  done
  fail "Could not find a free environment name for ${pack} in ${region} after ${attempt} tries."
}

# Print the on-demand Standard vCPUs already in use in a region; return 1
# when no source could be read. Two read-only sources, the larger one wins:
#   - CloudWatch AWS/Usage ResourceCount, the usage metric AWS attaches to the
#     quota (what the Service Quotas console shows): its newest datapoint of
#     the last 10 minutes, not the peak, so instances stopped earlier to free
#     quota are not held against the install. Datapoints land about every 5
#     minutes, so it can lag a launch or a stop; none at all when nothing runs.
#   - the vCPUs of pending + running instances (describe-instances), counting
#     on-demand only (no spot, capacity blocks or dedicated hosts) and only
#     the Standard families.
instance_vcpus_in_use() {
  local region="$1" now cw="" listed="" type lifecycle tenancy vcpus
  local -a types=()
  now=$(date +%s)
  cw=$(aws cloudwatch get-metric-statistics --namespace AWS/Usage --metric-name ResourceCount \
      --dimensions Name=Service,Value=EC2 Name=Type,Value=Resource Name=Resource,Value=vCPU \
        Name=Class,Value=Standard/OnDemand \
      --start-time $((now - 600)) --end-time "$now" --period 60 --statistics Maximum \
      --region "$region" --query 'sort_by(Datapoints, &Timestamp)[-1].Maximum' --output text 2>/dev/null || echo "")
  cw="${cw%%.*}"
  [[ "$cw" =~ ^[0-9]+$ ]] || cw=""

  if listed=$(aws ec2 describe-instances --region "$region" \
      --filters Name=instance-state-name,Values=pending,running \
      --query 'Reservations[].Instances[].[InstanceType, InstanceLifecycle || `on-demand`, Placement.Tenancy]' \
      --output text 2>/dev/null); then
    while read -r type lifecycle tenancy; do
      [[ -n "$type" && "$lifecycle" == "on-demand" && "$tenancy" != "host" ]] || continue
      if instance_type_is_standard "$type"; then types+=("$type"); fi
    done <<< "$listed"
    if [[ ${#types[@]} -eq 0 ]]; then
      listed=0
    else
      # describe-instance-types takes at most 100 types per call
      local -a uniq_types=()
      local i batch read_ok=true
      while IFS= read -r type; do uniq_types+=("$type"); done < <(printf '%s\n' "${types[@]}" | sort -u)
      vcpus=""
      for ((i = 0; i < ${#uniq_types[@]}; i += 100)); do
        if batch=$(aws ec2 describe-instance-types --region "$region" --instance-types "${uniq_types[@]:i:100}" \
            --query 'InstanceTypes[].[InstanceType, VCpuInfo.DefaultVCpus]' --output text 2>/dev/null); then
          vcpus+="${batch}"$'\n'
        else
          read_ok=false
          break
        fi
      done
      if [[ "$read_ok" == true ]]; then
        listed=$(awk 'NR == FNR { v[$1] = $2; next } { if (!($1 in v) || v[$1] !~ /^[0-9]+$/) { bad = 1 } else { n += v[$1] } }
                      END { if (bad) print "x"; else print n + 0 }' \
          <(printf '%s' "$vcpus") <(printf '%s\n' "${types[@]}"))
      else
        listed=""
      fi
    fi
  else
    listed=""
  fi
  [[ "$listed" =~ ^[0-9]+$ ]] || listed=""

  if [[ -n "$cw" && -n "$listed" ]]; then
    echo $(( cw > listed ? cw : listed ))
  elif [[ -n "$cw$listed" ]]; then
    echo "${cw}${listed}"
  else
    return 1
  fi
}

# The chosen size must be sold in the deploy region and fit what is left of
# the account's on-demand vCPU quota; either miss fails the stack minutes into
# the deploy. Like the VPC check, it never files a quota request: the
# wizard asks whether to go on, -y stops before anything is created.
check_instance_capacity() {
  local check_region="${DEPLOY_REGION:-$REGION}"
  local need quota offered limit used left usage rc=0
  need=$(instance_size_field "$INSTANCE_TYPE" 2) || return 0
  echo ""
  info "Checking ${INSTANCE_TYPE} availability and vCPU quota in ${check_region}..."

  if offered=$(aws ec2 describe-instance-type-offerings --location-type region \
      --filters "Name=instance-type,Values=${INSTANCE_TYPE}" --region "$check_region" \
      --query 'InstanceTypeOfferings[].InstanceType' --output text 2>/dev/null); then
    if [[ "$offered" != *"$INSTANCE_TYPE"* ]]; then
      fail "${INSTANCE_TYPE} is not offered in ${check_region}. Pick another size (--instance-type) or deploy in another region."
    fi
    ok "${INSTANCE_TYPE} is offered in ${check_region}"
  else
    warn "Could not check that ${INSTANCE_TYPE} is offered in ${check_region} (non-fatal)"
  fi

  quota=$(aws service-quotas get-service-quota \
    --service-code ec2 --quota-code "$INSTANCE_VCPU_QUOTA_CODE" --region "$check_region" \
    --query 'Quota.Value' --output text 2>/dev/null || echo "")
  instance_quota_covers "$need" "$quota" || rc=$?
  if [[ "$rc" == 2 ]]; then
    warn "Could not read the EC2 on-demand vCPU quota in ${check_region} (non-fatal) — continuing"
    return 0
  fi
  limit="${quota%%.*}"
  if used=$(instance_vcpus_in_use "$check_region"); then
    left=$((limit - used))
    [[ $left -lt 0 ]] && left=0
    rc=0; instance_quota_covers "$need" "$limit" "$used" || rc=$?
    usage="need ${need}, in use ${used}, limit ${limit}, left ${left}"
  else
    used=""
    warn "Could not read the vCPUs already in use in ${check_region} (non-fatal) — comparing with the limit only; instances already running count against it"
    usage="need ${need}, in use unknown, limit ${limit}"
  fi
  if [[ "$rc" == 0 ]]; then
    ok "vCPU quota: ${INSTANCE_TYPE} fits (${usage} on-demand vCPUs)"
    return 0
  fi

  local quota_url="https://${check_region}.console.aws.amazon.com/servicequotas/home/services/ec2/quotas/${INSTANCE_VCPU_QUOTA_CODE}"
  local desired=$((need + ${used:-0}))
  echo ""
  echo -e "  ${RED}vCPU quota too low for ${INSTANCE_TYPE} in ${check_region}: ${usage} on-demand vCPUs${NC}"
  echo "  Quota: Running On-Demand Standard (A, C, D, H, I, M, R, T, Z) instances"
  echo "  Fix: stop instances you do not need, or request a limit of at least ${desired} vCPUs:"
  echo "    ${quota_url}"
  echo "    aws service-quotas request-service-quota-increase --service-code ec2 --quota-code ${INSTANCE_VCPU_QUOTA_CODE} --desired-value ${desired} --region ${check_region}"
  echo ""
  if [[ "$AUTO_YES" == true ]]; then
    fail "${INSTANCE_TYPE} does not fit the on-demand vCPU quota in ${check_region} (${usage}). Nothing was created. Headless mode does not change account quotas: request an increase or pick a smaller --instance-type."
  fi
  confirm_or_abort "Continue anyway (deploy will likely fail)?"
}

check_permissions() {
  echo ""
  info "Checking permissions..."
  local denied_actions policy_source_arn
  if ! policy_source_arn=$(resolve_policy_source_arn "$CALLER_ARN"); then
    warn "Could not resolve caller identity for deployment permission verification: ${policy_source_arn}"
    confirm_or_abort "Continue without verified permissions?"
    return 0
  fi

  # Reads the instance capacity check makes. It goes on without them, so a
  # denied one is a warning here, never a reason to stop.
  local -a capacity_reads=("servicequotas:GetServiceQuota" "ec2:DescribeInstanceTypeOfferings"
    "ec2:DescribeInstances" "ec2:DescribeInstanceTypes" "cloudwatch:GetMetricStatistics")
  if ! denied_actions=$(aws iam simulate-principal-policy \
      --policy-source-arn "$policy_source_arn" \
      --action-names "cloudformation:CreateStack" "iam:CreateRole" "ec2:CreateVpc" \
        "ec2:CreateVpcBlockPublicAccessExclusion" "ec2:DescribeVpcBlockPublicAccessExclusions" \
        "ec2:ModifyVpcBlockPublicAccessExclusion" "ec2:DeleteVpcBlockPublicAccessExclusion" \
        "${capacity_reads[@]}" \
      --query 'EvaluationResults[?EvalDecision!=`allowed`].EvalActionName' \
      --output text 2>&1); then
    warn "Could not verify deployment permissions: ${denied_actions}"
    confirm_or_abort "Continue without verified permissions?"
    return 0
  fi

  local action denied_required="" denied_reads=""
  for action in $denied_actions; do
    case " ${capacity_reads[*]} " in
      *" ${action} "*) denied_reads+="${denied_reads:+ }${action}" ;;
      *) denied_required+="${denied_required:+ }${action}" ;;
    esac
  done
  denied_actions="$denied_required"
  if [[ -n "$denied_reads" ]]; then
    warn "The instance size check may not be able to read: ${denied_reads} (non-fatal; it checks with what it can read)"
  fi

  if [[ -n "$denied_actions" ]]; then
    warn "Some permissions may be missing: ${denied_actions}"
    confirm_or_abort "Continue anyway?"
  elif [[ "$CALLER_ARN" == arn:*:sts::*:assumed-role/*/* ]]; then
    warn "The underlying IAM role allows the requested deployment actions, but this simulation cannot evaluate restrictions from the active STS session policies."
    confirm_or_abort "Continue with partially verified permissions?" "default_yes"
  else
    ok "Permissions verified"
  fi
}

# Print why a VPC cannot carry a new deployment; print nothing when it can.
# Usable = the VPC is 'available' and the CloudFormation stack that owns it
# (if any) is not being created, deleted or rolled back and has not failed.
vpc_unusable_reason() {
  local vpc_id="$1" region="$2" vpc_info state stack_id stack_name stack_status
  if ! vpc_info=$(aws ec2 describe-vpcs --vpc-ids "$vpc_id" --region "$region" \
      --query 'Vpcs[0].[State, Tags[?Key==`aws:cloudformation:stack-id`].Value|[0]]' \
      --output text 2>/dev/null); then
    echo "it was not found in ${region}"
    return 0
  fi
  read -r state stack_id <<< "$vpc_info" || true
  if [[ "$state" != "available" ]]; then
    echo "its state is '${state:-unknown}', not 'available'"
    return 0
  fi
  [[ -z "${stack_id:-}" || "$stack_id" == "None" ]] && return 0
  stack_status=$(aws cloudformation describe-stacks --stack-name "$stack_id" --region "$region" \
    --query 'Stacks[0].StackStatus' --output text 2>/dev/null || echo "unreadable")
  case "$stack_status" in
    *_FAILED) ;;
    CREATE_COMPLETE|IMPORT_COMPLETE|UPDATE_*) return 0 ;;
  esac
  stack_name="${stack_id#*:stack/}"
  echo "the stack that owns it (${stack_name%%/*}) is ${stack_status}"
}

# True when the subnet's route table (or the VPC's main one) sends 0.0.0.0/0
# to an internet gateway.
subnet_has_igw_route() {
  local subnet="$1" vpc_id="$2" region="$3" rtb_id gateway
  rtb_id=$(aws ec2 describe-route-tables \
    --filters "Name=association.subnet-id,Values=${subnet}" \
    --query 'RouteTables[0].RouteTableId' --output text --region "$region" 2>/dev/null || echo "")
  if [[ -z "$rtb_id" || "$rtb_id" == "None" ]]; then
    rtb_id=$(aws ec2 describe-route-tables \
      --filters "Name=vpc-id,Values=${vpc_id}" "Name=association.main,Values=true" \
      --query 'RouteTables[0].RouteTableId' --output text --region "$region" 2>/dev/null || echo "")
  fi
  [[ -n "$rtb_id" && "$rtb_id" != "None" ]] || return 1
  gateway=$(aws ec2 describe-route-tables \
    --route-table-ids "$rtb_id" \
    --query 'RouteTables[0].Routes[?DestinationCidrBlock==`0.0.0.0/0`].GatewayId' \
    --output text --region "$region" 2>/dev/null || echo "")
  [[ "$gateway" == igw-* ]]
}

# Set EXISTING_SUBNET_ID to a public subnet of the VPC, and for the KiroCrew
# pack EXISTING_SUBNET_ID2 to a second one in a different AZ (ALB requirement).
# Returns 1 with both empty when the VPC does not have them.
find_vpc_public_subnets() {
  local vpc_id="$1" region="$2" candidates candidate az az1=""
  EXISTING_SUBNET_ID=""
  EXISTING_SUBNET_ID2=""
  # First try subnets tagged with "public"
  candidates=$(aws ec2 describe-subnets \
    --filters "Name=vpc-id,Values=${vpc_id}" "Name=state,Values=available" "Name=tag:Name,Values=*public*" \
    --query 'Subnets[*].SubnetId' --output text --region "$region" 2>/dev/null || echo "")
  # Fallback: subnets with auto-assign public IP
  if [[ -z "$candidates" || "$candidates" == "None" ]]; then
    candidates=$(aws ec2 describe-subnets \
      --filters "Name=vpc-id,Values=${vpc_id}" "Name=state,Values=available" "Name=mapPublicIpOnLaunch,Values=true" \
      --query 'Subnets[*].SubnetId' --output text --region "$region" 2>/dev/null || echo "")
  fi
  for candidate in $candidates; do
    [[ "$candidate" == "None" ]] && continue
    subnet_has_igw_route "$candidate" "$vpc_id" "$region" || continue
    [[ "${PACK_NAME:-}" == "kirocrew" ]] || { EXISTING_SUBNET_ID="$candidate"; return 0; }
    az=$(aws ec2 describe-subnets --subnet-ids "$candidate" \
      --query 'Subnets[0].AvailabilityZone' --output text --region "$region" 2>/dev/null || echo "")
    if [[ -z "$EXISTING_SUBNET_ID" ]]; then
      EXISTING_SUBNET_ID="$candidate"
      az1="$az"
    elif [[ -n "$az" && "$az" != "$az1" ]]; then
      EXISTING_SUBNET_ID2="$candidate"
      return 0
    fi
  done
  EXISTING_SUBNET_ID=""
  EXISTING_SUBNET_ID2=""
  return 1
}

# Decide which VPC the stack uses. The rule:
#   - a VPC the user named with --vpc-id is reused, or the install stops when
#     that VPC cannot carry a deployment now;
#   - headless (-y) and simple installs otherwise always create their own VPC:
#     a VPC found by tag belongs to another deployment, and deleting that
#     deployment takes the VPC's routes and subnets with it;
#   - the advanced wizard may offer tagged VPCs, but only usable ones.
check_existing_deployments() {
  local check_region="${DEPLOY_REGION:-$REGION}"
  local need="a public subnet with an internet gateway route"
  [[ "${PACK_NAME:-}" == "kirocrew" ]] \
    && need="two public subnets in different AZs with an internet gateway route (the KiroCrew load balancer needs them)"
  local reason
  EXISTING_VPC_ID=""
  EXISTING_SUBNET_ID=""
  EXISTING_SUBNET_ID2=""
  echo ""

  if [[ -n "${REQUESTED_VPC_ID:-}" ]]; then
    info "Checking VPC ${REQUESTED_VPC_ID} (--vpc-id) in ${check_region}..."
    reason=$(vpc_unusable_reason "$REQUESTED_VPC_ID" "$check_region")
    [[ -z "$reason" ]] \
      || fail "Cannot reuse VPC ${REQUESTED_VPC_ID}: ${reason}. Name a usable VPC, or drop --vpc-id to create a new one."
    find_vpc_public_subnets "$REQUESTED_VPC_ID" "$check_region" \
      || fail "Cannot reuse VPC ${REQUESTED_VPC_ID}: it lacks ${need}. Name a usable VPC, or drop --vpc-id to create a new one."
    EXISTING_VPC_ID="$REQUESTED_VPC_ID"
    ok "Reusing VPC: ${EXISTING_VPC_ID}  subnet(s): ${EXISTING_SUBNET_ID}${EXISTING_SUBNET_ID2:+, ${EXISTING_SUBNET_ID2}}"
    return 0
  fi

  info "Checking for existing Lowkey deployments in ${check_region}..."
  local vpcs
  vpcs=$(aws ec2 describe-vpcs \
    --filters "Name=tag:loki:managed,Values=true" \
    --region "$check_region" \
    --query 'Vpcs[*].[VpcId, Tags[?Key==`loki:watermark`].Value|[0], Tags[?Key==`loki:deploy-method`].Value|[0], Tags[?Key==`Name`].Value|[0]]' \
    --output text 2>/dev/null || echo "")

  if [[ -z "$vpcs" ]]; then
    ok "No existing Lowkey deployments found"
    return 0
  fi

  local count; count=$(echo "$vpcs" | wc -l | tr -d ' ')
  warn "Found ${count} existing Lowkey deployment(s) in this account/region:"
  echo ""
  local -a vpc_ids=()
  local vpc_id watermark method name
  while IFS=$'\t' read -r vpc_id watermark method name; do
    # A line break in a tag starts a line that is no VPC.
    [[ "$vpc_id" =~ ^vpc-[0-9a-z]+$ ]] || continue
    printf '    %b  %s\n' "${BOLD}${vpc_id}${NC}" \
      "$(screen_line "watermark=${watermark:-n/a}  method=${method:-n/a}  name=${name:-n/a}")"
    vpc_ids+=("$vpc_id")
  done <<< "$vpcs"
  echo ""

  if [[ "$AUTO_YES" == true || "$INSTALL_MODE" == "simple" ]]; then
    info "Creating a new VPC for this deployment (to reuse one, pass --vpc-id <vpc-id>)"
    return 0
  fi

  local -a usable_ids=()
  for vpc_id in "${vpc_ids[@]}"; do
    reason=$(vpc_unusable_reason "$vpc_id" "$check_region")
    if [[ -z "$reason" ]]; then
      usable_ids+=("$vpc_id")
    else
      info "${vpc_id} cannot be reused: ${reason}"
    fi
  done
  if [[ ${#usable_ids[@]} -eq 0 ]]; then
    confirm_or_abort "None of them can be reused now. Continue with a new deployment (new VPC)?"
    return 0
  fi

  info "A reused VPC stays owned by the deployment that created it: uninstall that one last."
  if ! confirm "Reuse an existing VPC?" "default_yes"; then
    confirm_or_abort "Continue with a new deployment (new VPC)?"
    return 0
  fi

  local chosen_vpc
  if [[ ${#usable_ids[@]} -eq 1 ]]; then
    chosen_vpc="${usable_ids[0]}"
  else
    local __rc=0
    chosen_vpc=$(printf '%s\n' "${usable_ids[@]}" | $GUM choose --header "Select a VPC to reuse") || __rc=$?
    [[ $__rc -eq 130 ]] && { echo ""; cleanup_on_interrupt; }
    [[ $__rc -ne 0 ]] && fail "VPC selection cancelled"
  fi

  if find_vpc_public_subnets "$chosen_vpc" "$check_region"; then
    EXISTING_VPC_ID="$chosen_vpc"
    ok "Reusing VPC: ${EXISTING_VPC_ID}  subnet(s): ${EXISTING_SUBNET_ID}${EXISTING_SUBNET_ID2:+, ${EXISTING_SUBNET_ID2}}"
  else
    warn "VPC ${chosen_vpc} lacks ${need} — creating new VPC instead"
  fi
}

choose_deploy_method() {
  step "Deploy method"
  # If method was pre-selected via --method, validate and set it
  if [[ -n "${PRESELECT_METHOD}" ]]; then
    case "${PRESELECT_METHOD}" in
      cfn|cloudformation)   DEPLOY_METHOD="$DEPLOY_CFN_CLI" ;;
      *)
        echo ""
        echo -e "  ${RED}✗ Unknown deploy method: '${PRESELECT_METHOD}'${NC}"
        echo ""
        echo "  Valid methods:"
        echo "    cfn          — CloudFormation CLI"
        echo ""
        fail "Use --method cfn (CloudFormation is the only supported deploy method)."
        ;;
    esac
    local method_name
    case "$DEPLOY_METHOD" in
      "$DEPLOY_CFN_CLI")     method_name="CloudFormation CLI" ;;
    esac
    ok "Deploy method pre-selected: ${method_name}"
  else
  local method_choice
  _gum_or_die method_choice $GUM choose --header "Deployment method" --selected "CloudFormation CLI" \
    "CloudFormation CLI" \
    "CloudFormation Console" || method_choice="CloudFormation CLI"
  case "$method_choice" in
    "CloudFormation CLI")     DEPLOY_METHOD="$DEPLOY_CFN_CLI" ;;
    "CloudFormation Console") DEPLOY_METHOD="$DEPLOY_CFN_CONSOLE" ;;
    *)                        DEPLOY_METHOD="$DEPLOY_CFN_CLI" ;;
  esac
  fi
  set_total_steps
}

# ============================================================================
# Profile selection — REQUIRED, no default
# ============================================================================
PROFILE_NAME=""  # set by choose_profile()

choose_profile() {
  local valid_profiles=("builder" "account_assistant" "personal_assistant")

  # Validate a profile name against allowed values
  _is_valid_profile() {
    local p="$1"
    for vp in "${valid_profiles[@]}"; do [[ "$p" == "$vp" ]] && return 0; done
    return 1
  }

  if [[ -n "${PRESELECT_PROFILE}" ]]; then
    if ! _is_valid_profile "${PRESELECT_PROFILE}"; then
      echo ""
      echo -e "  ${RED}✗ Unknown profile: '${PRESELECT_PROFILE}'${NC}"
      echo ""
      echo "  Valid profiles:"
      echo "    builder             — Full AWS admin access"
      echo "    account_assistant   — Read-only AWS access"
      echo "    personal_assistant  — Bedrock only, no AWS"
      echo ""
      fail "Use --profile <builder|account_assistant|personal_assistant> with one of the profiles listed above."
    fi
    PROFILE_NAME="${PRESELECT_PROFILE}"
    ok "Profile pre-selected: ${PROFILE_NAME}"
    return
  fi

  # Non-interactive without --profile: default to builder
  if [[ "$AUTO_YES" == true ]]; then
    PROFILE_NAME="builder"
    ok "Profile defaulted: ${PROFILE_NAME}"
    return
  fi

  # Interactive: show menu
  local profile_choice
  _gum_or_die profile_choice $GUM choose --header "Permission profile" --selected "builder — Full AWS admin access" \
    "builder — Full AWS admin access" \
    "account_assistant — Read-only AWS access" \
    "personal_assistant — Bedrock only, no AWS access" \
    || profile_choice="builder — Full AWS admin access"
  PROFILE_NAME="${profile_choice%% —*}"

  ok "Profile selected: ${PROFILE_NAME}"
}

# ============================================================================
# Pack registry loading (shared by simple + advanced modes)
# ============================================================================
_PACK_REGISTRY=""
PACK_NAMES=()
PACK_DESCS=()
PACK_EXPERIMENTAL=()

load_pack_registry() {
  _PACK_REGISTRY="${CLONE_DIR:-}/packs/registry.json"
  if [[ ! -f "$_PACK_REGISTRY" ]]; then
    local registry_url="https://raw.githubusercontent.com/inceptionstack/lowkey/${REPO_BRANCH:-main}/packs/registry.json"
    _PACK_REGISTRY=$(mktemp /tmp/lowkey-registry-XXXXXX) \
      && curl -sfL "$registry_url" -o "$_PACK_REGISTRY" 2>/dev/null || _PACK_REGISTRY=""
  fi
  PACK_NAMES=()
  PACK_DESCS=()
  PACK_EXPERIMENTAL=()
  while IFS='|' read -r pname pdesc pexp; do
    PACK_NAMES+=("$pname")
    PACK_DESCS+=("$pdesc")
    PACK_EXPERIMENTAL+=("$pexp")
  done < <([ -n "$_PACK_REGISTRY" ] && jq -r '
    .packs | to_entries[]
    | select(.value.type == "agent" and (.value.hidden // false) == false)
    | "\(.key)|\(.value.description // .key)|\(if .value.experimental then "true" else "false" end)"
  ' "$_PACK_REGISTRY" 2>/dev/null \
    || echo "openclaw|OpenClaw -- stateful AI agent with persistent gateway|false")
}

# ============================================================================
# Install mode selection: simple (default) or advanced
# ============================================================================
choose_install_mode() {
  if [[ -n "$INSTALL_MODE" ]]; then
    return  # pre-selected via --simple or --advanced
  fi
  if [[ "$AUTO_YES" == true ]]; then
    INSTALL_MODE="simple"
    return
  fi
  local mode_choice
  _gum_or_die mode_choice $GUM choose --header "Install mode" \
    --selected "Simple — quick setup, smart defaults" \
    "Simple — quick setup, smart defaults" \
    "Advanced — full control over all settings" || mode_choice=""
  case "$mode_choice" in
    Simple*) INSTALL_MODE="simple" ;;
    *)       INSTALL_MODE="advanced" ;;
  esac
}

# Total for the numbered step headers, from the mode and deploy method known so far.
set_total_steps() {
  TOTAL_STEPS=7
  [[ "$INSTALL_MODE" != "simple" ]] || TOTAL_STEPS=6
  [[ "${DEPLOY_METHOD:-}" != "$DEPLOY_CFN_CONSOLE" ]] || TOTAL_STEPS=5
}

# ============================================================================
# Shared: pack selection (used by both simple and advanced modes)
# ============================================================================
choose_pack() {
  # If pack was pre-selected via --pack, validate it
  if [[ -n "${PRESELECT_PACK}" ]]; then
    local found=false
    for i in "${!PACK_NAMES[@]}"; do
      if [[ "${PACK_NAMES[$i]}" == "${PRESELECT_PACK}" ]]; then
        PACK_NAME="${PACK_NAMES[$i]}"
        found=true
        if [[ "${PACK_EXPERIMENTAL[$i]}" == "true" ]]; then
          warn "${PACK_NAME} is experimental — expect rough edges"
        fi
        ok "Pack pre-selected: ${PACK_NAME}"
        break
      fi
    done
    if [[ "$found" != true ]]; then
      echo ""
      echo -e "  ${RED}✗ Unknown pack: '${PRESELECT_PACK}'${NC}"
      echo ""
      echo "  Available packs:"
      for i in "${!PACK_NAMES[@]}"; do
        echo "    - ${PACK_NAMES[$i]}"
      done
      echo ""
      fail "Pack '${PRESELECT_PACK}' not found. Use --pack <name> with one of the packs listed above."
    fi
    return
  fi

  # Simple mode + non-interactive: auto-select kirocrew without gum
  # TODO(unattended): v1 is interactive wizard only. Unattended (-y) support for
  # KiroCrew (credential collection, --webui-email passthrough) will be added in
  # a future iteration. For now, non-interactive falls back to openclaw.
  if [[ "$INSTALL_MODE" == "simple" && "$AUTO_YES" == true ]]; then
    # Unattended: fall back to openclaw (no WebUI auth prompting needed)
    PACK_NAME="openclaw"
    local found_auto=false
    for i in "${!PACK_NAMES[@]}"; do
      if [[ "${PACK_NAMES[$i]}" == "$PACK_NAME" ]]; then
        found_auto=true
        break
      fi
    done
    if [[ "$found_auto" != true ]]; then
      fail "openclaw not found in registry. Check packs/registry.json."
    fi
    ok "Agent: ${PACK_NAME} (auto-selected, unattended)"
    return
  fi

  # Interactive: build display items for gum choose
  local -a gum_items=()
  local default_item=""
  local pname="" item="" in_list=false sp="" wp=""

  # Simple mode: curated list (order preserved) with UI-type hints
  local -a simple_packs=(kirocrew openclaw hermes claude-code codex-cli kiro-cli troika)
  local -a webui_packs=(kirocrew)

  if [[ "$INSTALL_MODE" == "simple" ]]; then
    # Iterate in curated order to guarantee display position
    for sp in "${simple_packs[@]}"; do
      for i in "${!PACK_NAMES[@]}"; do
        [[ "${PACK_NAMES[$i]}" == "$sp" ]] || continue
        pname="${PACK_NAMES[$i]}"

        item="${pname} — ${PACK_DESCS[$i]}"
        [[ "${PACK_EXPERIMENTAL[$i]}" == "true" ]] && item+=" (experimental)"

        gum_items+=("$item")
        [[ "$pname" == "kirocrew" ]] && default_item="$item"
        break
      done
    done
  else
    # Advanced mode: show all packs in registry order, no UI-type labels
    for i in "${!PACK_NAMES[@]}"; do
      pname="${PACK_NAMES[$i]}"
      item="${pname} — ${PACK_DESCS[$i]}"
      [[ "${PACK_EXPERIMENTAL[$i]}" == "true" ]] && item+=" (experimental)"
      gum_items+=("$item")
      [[ "$pname" == "openclaw" ]] && default_item="$item"
    done
  fi

  # Fallback: if intended default wasn't found, use first item
  if [[ -z "$default_item" && ${#gum_items[@]} -gt 0 ]]; then
    default_item="${gum_items[0]}"
  fi

  # Guard: if no packs matched, fail clearly
  if [[ ${#gum_items[@]} -eq 0 ]]; then
    fail "No supported packs found for ${INSTALL_MODE} mode. Check packs/registry.json."
  fi
  local pack_choice
  local header="${1:-Agent to deploy}"
  _gum_or_die pack_choice $GUM choose --header "$header" \
    ${default_item:+--selected "$default_item"} \
    "${gum_items[@]}" \
    || { fail "Pack selection is required"; }
  PACK_NAME="${pack_choice%% —*}"
  PACK_NAME="${PACK_NAME%" "}"  # trim trailing space before the em dash separator, if any
  for i in "${!PACK_NAMES[@]}"; do
    if [[ "${PACK_NAMES[$i]}" == "$PACK_NAME" && "${PACK_EXPERIMENTAL[$i]}" == "true" ]]; then
      warn "${PACK_NAME} is experimental — expect rough edges"
    fi
  done
  ok "Agent: ${PACK_NAME}"
}

# Check pack/profile compatibility against registry compatible_profiles.
# When a pack declares compatible_profiles, auto-selects the first allowed
# profile (or fails fast when --profile was explicit). No-op for packs with
# no restriction (most packs).
check_pack_profile_compat() {
  local registry="$_PACK_REGISTRY"
  [[ -z "$registry" || ! -f "$registry" ]] && return 0

  local compat_profiles
  compat_profiles=$(jq -r --arg p "$PACK_NAME" '.packs[$p].compatible_profiles // [] | .[]' "$registry" 2>/dev/null || true)
  [[ -z "$compat_profiles" ]] && return 0  # no restriction

  local profile_ok=false
  while IFS= read -r cp; do
    [[ "$PROFILE_NAME" == "$cp" ]] && profile_ok=true && break
  done <<< "$compat_profiles"

  [[ "$profile_ok" == "true" ]] && return 0

  local allowed_list
  allowed_list=$(printf '%s' "$compat_profiles" | tr '\n' ',' | sed 's/,$//')

  if [[ -n "${PRESELECT_PROFILE:-}" ]]; then
    fail "Pack '${PACK_NAME}' requires profile in [${allowed_list}]. Got --profile '${PRESELECT_PROFILE}'."
  fi

  # Interactive selection was outside allowed set — auto-correct to first allowed profile
  local first_compat
  first_compat=$(printf '%s' "$compat_profiles" | head -1)
  info "${PACK_NAME} is restricted to [${allowed_list}] profile(s) — auto-selecting '${first_compat}'"
  PROFILE_NAME="$first_compat"
  ok "Profile: ${PROFILE_NAME}"
}

# ============================================================================
# Instance size (shared by simple + advanced modes)
# ============================================================================
_PREV_INSTANCE_TYPE=""  # size chosen before "Change settings"; the picker starts on it

# Minimum instance type the pack asks for in the registry ("" when it has none)
pack_min_instance_type() {
  local registry="$_PACK_REGISTRY" min=""
  if [[ -n "$registry" && -f "$registry" ]]; then
    min=$(jq -r --arg p "$PACK_NAME" '.packs[$p].instance_type // ""' "$registry" 2>/dev/null || echo "")
  fi
  instance_size_is_valid "$min" && echo "$min"
  return 0
}

# One explicit yes for an expensive size; the question names the monthly cost
confirm_instance_spend() {
  local type="$1" usd region_note
  usd=$(format_usd "$(instance_size_field "$type" 4)")
  region_note=$(instance_price_region_note "${DEPLOY_REGION:-}")
  echo ""
  warn "${type} costs about \$${usd} a month if it runs 24/7 (us-east-1 on-demand estimate, compute only)."
  [[ -z "$region_note" ]] || warn "$region_note"
  confirm "Use ${type} at about \$${usd} a month?" "default_no"
}

# Interactive picker: every row shows the monthly cost before the choice is made.
# Usage: pick_instance_size <profile> <pack minimum or ""> <default type>
pick_instance_size() {
  local profile="$1" floor="$2" default="$3"
  local labels=() type size_choice region_note
  region_note=$(instance_price_region_note "${DEPLOY_REGION:-}")
  while IFS= read -r type; do
    labels+=("$(instance_size_label "$type")")
  done < <(instance_size_choices "$profile" "$floor")

  echo -e "  ${DIM}${INSTANCE_PRICE_NOTE}${NC}"
  echo -e "  ${DIM}${INSTANCE_BURST_NOTE}${NC}"
  echo -e "  ${DIM}Every size comes with a root disk of $(root_disk_summary "$profile").${NC}"
  [[ -z "$region_note" ]] || warn "$region_note"
  while true; do
    _gum_or_die size_choice $GUM choose --header "Instance size" \
      --selected "$(instance_size_selected_arg "$default")" "${labels[@]}" || size_choice=""
    INSTANCE_TYPE="${size_choice%%  *}"
    instance_size_is_valid "$INSTANCE_TYPE" || INSTANCE_TYPE="$default"
    # Spend guard: saying no goes back to the picker
    if instance_size_needs_confirm "$INSTANCE_TYPE" "${DEPLOY_REGION:-}" && ! confirm_instance_spend "$INSTANCE_TYPE"; then
      continue
    fi
    break
  done
  ok "Instance size: $(instance_size_summary "$INSTANCE_TYPE")"
}

# Sets INSTANCE_TYPE. Usage: choose_instance_type <simple|advanced>
#   --instance-type      wins (validated, never below the pack minimum)
#   -y / non-interactive keeps the profile default, no prompt
#   simple mode          only builder gets the picker; the assistants keep their default
#   advanced mode        every profile gets a picker; only builder sees the big sizes
choose_instance_type() {
  local mode="$1" floor default bumped picker_floor region_note
  floor=$(pack_min_instance_type)
  default=$(instance_size_default_for_profile "${PROFILE_NAME:-}")
  region_note=$(instance_price_region_note "${DEPLOY_REGION:-}")
  bumped=$(instance_size_apply_floor "$default" "$floor")
  if [[ "$bumped" != "$default" ]]; then
    info "${PACK_NAME} requires ${floor} minimum — upgrading from profile default"
    default="$bumped"
  fi

  if [[ -n "${PRESELECT_INSTANCE_TYPE}" ]]; then
    local err
    err=$(instance_size_validate "$PRESELECT_INSTANCE_TYPE" "${PROFILE_NAME:-}") || fail "$err"
    INSTANCE_TYPE=$(instance_size_apply_floor "$PRESELECT_INSTANCE_TYPE" "$floor")
    if [[ "$INSTANCE_TYPE" != "$PRESELECT_INSTANCE_TYPE" ]]; then
      info "${PACK_NAME} requires ${floor} minimum — upgrading from --instance-type ${PRESELECT_INSTANCE_TYPE}"
    fi
    ok "Instance size pre-selected: $(instance_size_summary "$INSTANCE_TYPE")"
    instance_size_needs_confirm "$INSTANCE_TYPE" "${DEPLOY_REGION:-}" || return 0
    if [[ "$AUTO_YES" == true ]]; then
      # The flag is the consent; still say what it costs
      warn "${INSTANCE_TYPE} costs about \$$(format_usd "$(instance_size_field "$INSTANCE_TYPE" 4)") a month if it runs 24/7 (us-east-1 on-demand estimate, compute only)."
      [[ -z "$region_note" ]] || warn "$region_note"
      return 0
    fi
    confirm_instance_spend "$INSTANCE_TYPE" && return 0
    # Said no: fall through to the picker
  elif [[ "$AUTO_YES" == true ]] || [[ "$mode" == "simple" && "${PROFILE_NAME:-}" != "builder" ]]; then
    INSTANCE_TYPE="$default"
    return 0
  fi

  # No registry (download failed): the pack minimum is unknown, so the picker
  # does not go below the profile default
  picker_floor="$floor"
  if [[ -z "$_PACK_REGISTRY" || ! -f "$_PACK_REGISTRY" ]]; then
    picker_floor="$default"
    warn "Could not read the pack registry, so the minimum size for ${PACK_NAME} is unknown — not offering sizes below ${default}"
  fi

  # Back from "Change settings": start on the size picked before
  if [[ -n "$_PREV_INSTANCE_TYPE" ]] \
     && grep -Fxq "$_PREV_INSTANCE_TYPE" <<< "$(instance_size_choices "${PROFILE_NAME:-}" "$picker_floor")"; then
    default="$_PREV_INSTANCE_TYPE"
  fi
  pick_instance_size "${PROFILE_NAME:-}" "$picker_floor" "$default"
}

# ============================================================================
# Simple mode: pack + profile → auto-configure everything else
# ============================================================================
collect_config_simple() {
  step "Configuration (simple)"

  load_pack_registry

  choose_pack "Which agent do you want to deploy?"
  choose_profile
  check_pack_profile_compat

  # ---- Auto-configure everything else ----
  DEPLOY_REGION="${REGION:-us-east-1}"
  DEPLOY_METHOD="$DEPLOY_CFN_CLI"

  # Instance type: the profile sets the default; builder may pick a bigger one
  choose_instance_type simple

  # Environment name: auto-generate
  pick_env_name "$PACK_NAME" "$DEPLOY_REGION"
  LOKI_WATERMARK="$ENV_NAME"
  choose_security_services simple

  # WebUI auth: ask during config wizard (before summary)
  if [[ "$PACK_NAME" == "kirocrew" ]]; then
    configure_webui_auth "$PACK_NAME" 5476 "/auth/callback"
  fi
}

# Collect WebUI auth preferences for a pack. Cognito resources are created
# by the CloudFormation stack (WebUIUserPool + custom resource); this
# function only gathers user input and sets vars for build_deploy_params.
configure_webui_auth() {
  local pack_name="$1" webui_port="$2" callback_path="$3"
  local user_email="${WEBUI_EMAIL:-}"

  export WEBUI_AUTH_ENABLED="false"
  export WEBUI_ADMIN_EMAIL=""

  if [[ "${WEBUI_NO_AUTH:-false}" == true ]]; then
    warn "No Cognito sign-in for the dashboard (--webui-no-auth). The dashboard is reachable at its CloudFront address, guarded by the token link only."
    return 0
  fi

  if [[ "${AUTO_YES:-false}" != true ]] && ! confirm "Protect ${pack_name} WebUI with Cognito login? (enterprise-grade)" "default_no"; then
    warn "No Cognito sign-in for the dashboard. The dashboard is reachable at its CloudFront address, guarded by the token link only."
    return 0
  fi

  if [[ "${AUTO_YES:-false}" == true && -z "$user_email" ]]; then
    # TODO(unattended): --webui-email plumbing for fully unattended installs.
    warn "Non-interactive mode without --webui-email: no Cognito sign-in for the dashboard."
    warn "The dashboard is reachable at its CloudFront address, guarded by the token link only. Pass --webui-email to add Cognito."
    return 0
  fi

  if [[ -z "$user_email" ]]; then
    while true; do
      prompt "Email for WebUI admin login" user_email ""
      [[ "$user_email" =~ ^[^@]+@[^@]+\.[^@]+$ ]] && break
      warn "Please enter a valid email address."
    done
  elif [[ ! "$user_email" =~ ^[^@]+@[^@]+\.[^@]+$ ]]; then
    fail "Invalid --webui-email value: ${user_email}"
  fi

  export WEBUI_AUTH_ENABLED="true"
  export WEBUI_ADMIN_EMAIL="$user_email"
  ok "WebUI auth enabled — Cognito will be provisioned by CloudFormation"
  info "Admin email: ${user_email}"
  info "Initial password will be shown after stack deploys."
}

# ============================================================================
# WebUI Lambda@Edge zip build + S3 upload (KiroCrew, when auth enabled)
# ============================================================================
# Builds the Cognito-at-Edge zip, uploads it to a dedicated us-east-1 bucket,
# and exports the edge artifact details for deploy_edge_stack.
build_and_upload_edge_lambda() {
  [[ "${WEBUI_AUTH_ENABLED:-false}" == "true" ]] || return 0
  [[ "$PACK_NAME" == "kirocrew" ]] || return 0

  # Preflight: required tools for the edge Lambda build path.
  require_cmd node "node (22+) is required to build the Cognito Lambda@Edge zip. Install Node 22+ or disable WebUI auth."
  require_cmd npm "npm is required to build the Cognito Lambda@Edge zip."
  require_cmd zip "zip is required to package the Cognito Lambda@Edge deployment."
  require_cmd openssl "openssl is required to compute the Lambda@Edge zip SHA256 for CFN."

  local build_script="${CLONE_DIR}/packs/kirocrew/webui-auth-edge/build.sh"
  # In debug-in-repo mode CLONE_DIR points into the working repo; otherwise it
  # points at the freshly-cloned copy. In either case the script must exist
  # AFTER prepare_repo has run. This function is called from that point.
  if [[ ! -x "$build_script" ]]; then
    fail "Edge Lambda build script missing: $build_script"
  fi

  substep "WebUI Lambda@Edge"
  info "Building Cognito Lambda@Edge zip..."

  # Deterministic config secret NAME (not ARN — Secrets Manager appends a random suffix
  # to the ARN we can't know at build time, but names are stable). The Lambda@Edge
  # bakes this name in and fetches the merged config at cold start.
  local secret_name="/lowkey/${ENV_NAME}/webui-edge-config"

  local zip_path
  zip_path=$(CONFIG_SECRET_NAME="$secret_name" "$build_script" 2>&1 | tail -1) \
    || fail "Edge Lambda build failed: $zip_path"
  if [[ ! -f "$zip_path" ]]; then
    fail "Edge Lambda build script did not produce a zip: $zip_path"
  fi

  local bucket="${ENV_NAME}-edge-${ACCOUNT_ID}"
  local key="edge/$(basename "$zip_path")"

  # Lambda@Edge requires its source bucket to be in us-east-1. Ensure the
  # dedicated bucket exists (idempotent), independently of the main-region
  # CloudFormation templates bucket.
  if ! aws s3api head-bucket --bucket "$bucket" --region us-east-1 2>/dev/null; then
    info "Creating edge Lambda bucket: $bucket"
    aws s3api create-bucket --bucket "$bucket" --region us-east-1 \
      >/dev/null 2>&1 || fail "Failed to create bucket $bucket"
  fi
  aws s3api put-bucket-encryption --bucket "$bucket" \
    --server-side-encryption-configuration '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"},"BucketKeyEnabled":true}]}' \
    --region us-east-1 >/dev/null 2>&1 || true
  aws s3api put-bucket-versioning --bucket "$bucket" --versioning-configuration Status=Enabled \
    --region us-east-1 >/dev/null 2>&1 || fail "Failed to enable versioning on $bucket"
  aws s3api put-public-access-block --bucket "$bucket" --region us-east-1 \
    --public-access-block-configuration BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true \
    >/dev/null 2>&1 || fail "Failed to block public access on $bucket"

  info "Uploading edge Lambda zip: s3://${bucket}/${key} ($(wc -c < "$zip_path") bytes)"
  aws s3 cp "$zip_path" "s3://${bucket}/${key}" --region us-east-1 >/dev/null \
    || fail "Failed to upload edge Lambda zip"

  # Compute base64-encoded SHA256 of the zip. CFN needs this on the
  # AWS::Lambda::Version resource so a new version is published whenever
  # the code changes; without it, CloudFront keeps pointing at the old
  # version even though $LATEST has new code.
  local code_sha256
  code_sha256=$(openssl dgst -sha256 -binary "$zip_path" | openssl base64 -A) \
    || fail "Failed to compute SHA256 of edge Lambda zip"

  export EDGE_S3_BUCKET_US_EAST_1="$bucket"
  export EDGE_S3_KEY="$key"
  export EDGE_CODE_SHA256="$code_sha256"
  ok "Edge Lambda uploaded"
}

deploy_edge_stack() {
  [[ "${WEBUI_AUTH_ENABLED:-false}" == "true" ]] || return 0
  [[ "$PACK_NAME" == "kirocrew" ]] || return 0

  local edge_stack_name="${ENV_NAME}-edge-stack"
  substep "Deploy WebUI Lambda@Edge companion stack"
  if ! cfn_deploy_with_progress "$edge_stack_name" us-east-1 \
    --template-file "${CLONE_DIR}/deploy/cloudformation/edge-stack.yaml" \
    --capabilities CAPABILITY_NAMED_IAM \
    --parameter-overrides \
      "EnvironmentName=${ENV_NAME}" "PackName=${PACK_NAME}" \
      "EdgeLambdaS3Bucket=${EDGE_S3_BUCKET_US_EAST_1}" \
      "EdgeLambdaS3Key=${EDGE_S3_KEY}" "EdgeLambdaCodeSha256=${EDGE_CODE_SHA256}"; then
    fail "Lambda@Edge companion stack deployment failed; main stack was not started"
  fi

  local outputs
  outputs=$(aws cloudformation describe-stacks --stack-name "$edge_stack_name" --region us-east-1 \
    --query 'Stacks[0].Outputs' --output json) \
    || fail "Could not read outputs from Lambda@Edge companion stack"
  EDGE_LAMBDA_VERSION_ARN=$(printf '%s' "$outputs" | jq -r '.[] | select(.OutputKey=="EdgeLambdaVersionArn") | .OutputValue')
  EDGE_CONFIG_SECRET_NAME=$(printf '%s' "$outputs" | jq -r '.[] | select(.OutputKey=="EdgeConfigSecretName") | .OutputValue')
  EDGE_CONFIG_SECRET_ARN=$(printf '%s' "$outputs" | jq -r '.[] | select(.OutputKey=="EdgeConfigSecretArn") | .OutputValue')
  SIGNING_KEY_SECRET_NAME=$(printf '%s' "$outputs" | jq -r '.[] | select(.OutputKey=="SigningKeySecretName") | .OutputValue')
  SIGNING_KEY_SECRET_ARN=$(printf '%s' "$outputs" | jq -r '.[] | select(.OutputKey=="SigningKeySecretArn") | .OutputValue')
  export EDGE_LAMBDA_VERSION_ARN EDGE_CONFIG_SECRET_NAME EDGE_CONFIG_SECRET_ARN
  export SIGNING_KEY_SECRET_NAME SIGNING_KEY_SECRET_ARN
  [[ -n "$EDGE_LAMBDA_VERSION_ARN" && "$EDGE_LAMBDA_VERSION_ARN" != null ]] \
    || fail "Lambda@Edge companion stack returned no version ARN"
  ok "Lambda@Edge companion stack deployed"
}


collect_config() {
  step "Configuration"

  load_pack_registry

  choose_pack
  choose_profile
  check_pack_profile_compat

  prompt "AWS region" DEPLOY_REGION "$REGION"

  # Must be after region prompt so the name is checked in the right region
  pick_env_name "$PACK_NAME" "$DEPLOY_REGION"
  LOKI_WATERMARK="$ENV_NAME"

  # Instance size: profile default, never below the pack minimum
  choose_instance_type advanced

  collect_security_config

  # WebUI auth: ask during config wizard (before summary)
  if [[ "$PACK_NAME" == "kirocrew" ]]; then
    configure_webui_auth "$PACK_NAME" 5476 "/auth/callback"
  fi
}

# The stack's SecurityEnablement Lambda turns these on for the whole account
# (it always works in us-east-1), and a stack delete leaves them on.
SECURITY_SERVICES_LIST="Security Hub, GuardDuty, Inspector, IAM Access Analyzer, AWS Config recorder"
# Rough monthly cost of all five for a small, new account in us-east-1. The
# working is in docs/reference/security-services.mdx: change both together.
SECURITY_SERVICES_MONTHLY_USD=13
SECURITY_CONFIG_MONTHLY_USD=3   # the AWS Config share of it: 1,000 recorded changes
SECURITY_ALLOW_LABEL="I'll allow it (recommended, costs about \$${SECURITY_SERVICES_MONTHLY_USD} per month)"
SECURITY_NONE_LABEL="No security services enabled please"
SECURITY_PICK_LABEL="Let me choose which ones"

set_security_services() {
  SECURITY_HUB="$1"; GUARDDUTY="$1"; INSPECTOR="$1"
  ACCESS_ANALYZER="$1"; CONFIG_RECORDER="$1"
}

# Warn, then let the person choose, before anything is turned on.
#   $1 = simple | advanced (advanced also offers the per-service picker)
# --security-services on|off answers for the person; -y without it keeps them on.
choose_security_services() {
  local mode="${1:-simple}"
  if [[ "${PROFILE_NAME:-}" == "personal_assistant" ]]; then
    set_security_services false   # the template never runs them for this profile
    return
  fi

  echo ""
  warn "This install turns on AWS security services for your whole AWS account, not only for this agent:"
  echo "    ${SECURITY_SERVICES_LIST}"
  echo "    They are account-wide (region us-east-1), cost about \$${SECURITY_SERVICES_MONTHLY_USD} per month for a small"
  echo "    account, and stay on after uninstall. A service that is already on is not changed."
  echo "    AWS Config bills for each change it records (about \$${SECURITY_CONFIG_MONTHLY_USD} of the \$${SECURITY_SERVICES_MONTHLY_USD}), so a busy account pays more, and so does the first month."

  if [[ "$SECURITY_SERVICES" == "off" ]]; then
    set_security_services false
    ok "No security services enabled (--security-services off)"
    return
  fi
  if [[ "$SECURITY_SERVICES" == "on" || "$AUTO_YES" == true ]]; then
    set_security_services true
    if [[ "$SECURITY_SERVICES" == "on" ]]; then
      ok "Security services will be enabled (--security-services on)"
    else
      info "Headless mode: security services will be enabled (recommended). Pass --security-services off to leave them off."
    fi
    return
  fi

  local options=("$SECURITY_ALLOW_LABEL" "$SECURITY_NONE_LABEL") choice
  [[ "$mode" != "advanced" ]] || options+=("$SECURITY_PICK_LABEL")
  # The first option is where the cursor starts, so Enter allows.
  _gum_or_die choice $GUM choose --header "Turn on account-wide security services?" \
    "${options[@]}" || choice="$SECURITY_ALLOW_LABEL"
  case "$choice" in
    "$SECURITY_NONE_LABEL")
      set_security_services false
      ok "No security services enabled"
      return ;;
    "$SECURITY_PICK_LABEL") return 1 ;;
  esac
  set_security_services true
  ok "All security services enabled"
}

collect_security_config() {
  choose_security_services advanced && return

  # Multi-select: user picks which to enable
  echo ""
  local selected
  _gum_or_die selected $GUM choose --no-limit \
    --header "Select services to enable (space to toggle, enter to confirm)" \
    --selected "AWS Security Hub,Amazon GuardDuty,Amazon Inspector,IAM Access Analyzer,AWS Config Recorder" \
    "AWS Security Hub" \
    "Amazon GuardDuty" \
    "Amazon Inspector" \
    "IAM Access Analyzer" \
    "AWS Config Recorder" || selected=""

  SECURITY_HUB="false"; GUARDDUTY="false"; INSPECTOR="false"
  ACCESS_ANALYZER="false"; CONFIG_RECORDER="false"
  while IFS= read -r svc; do
    case "$svc" in
      "AWS Security Hub")    SECURITY_HUB="true" ;;
      "Amazon GuardDuty")    GUARDDUTY="true" ;;
      "Amazon Inspector")    INSPECTOR="true" ;;
      "IAM Access Analyzer") ACCESS_ANALYZER="true" ;;
      "AWS Config Recorder") CONFIG_RECORDER="true" ;;
    esac
  done <<< "$selected"

  local enabled=""
  [[ "$SECURITY_HUB"    == "true" ]] && enabled+=" SecurityHub"
  [[ "$GUARDDUTY"        == "true" ]] && enabled+=" GuardDuty"
  [[ "$INSPECTOR"        == "true" ]] && enabled+=" Inspector"
  [[ "$ACCESS_ANALYZER"  == "true" ]] && enabled+=" AccessAnalyzer"
  [[ "$CONFIG_RECORDER"  == "true" ]] && enabled+=" Config"
  if [[ -n "$enabled" ]]; then ok "Enabled:${enabled}"; else warn "All security services disabled"; fi
}

# The stack never fails because a security service could not be turned on, so
# say here what the step really did. Reads the stack output SecurityServicesResult
# ("SecurityHub:OK, ..., Config:WARN") and fills SECURITY_SERVICES_FAILED.
#   $1 = stack name, $2 = region, $3 = environment name (names the Lambda's log)
# shortcut: the result is from the last time the stack ran the step. A re-run
# with the same five choices does not run it again; change one to check anew.
SECURITY_SERVICES_FAILED=""
report_security_services() {
  local stack="$1" region="$2" env_name="$3" result part label on=""
  SECURITY_SERVICES_FAILED=""
  result=$(aws cloudformation describe-stacks --stack-name "$stack" --region "$region" \
    --query 'Stacks[0].Outputs[?OutputKey==`SecurityServicesResult`].OutputValue' --output text 2>/dev/null) || result=""
  result="${result//[^A-Za-z0-9:, ]/}"   # printed below
  [[ -n "$result" && "$result" != "None" ]] || return 0
  while IFS= read -r part; do
    case "${part%%:*}" in
      SecurityHub)    label="Security Hub" ;;
      GuardDuty)      label="GuardDuty" ;;
      Inspector)      label="Inspector" ;;
      AccessAnalyzer) label="IAM Access Analyzer" ;;
      Config)         label="AWS Config recorder" ;;
      *)              label="${part%%:*}" ;;
    esac
    case "${part##*:}" in
      OK)   on+="${on:+, }${label}" ;;
      WARN) SECURITY_SERVICES_FAILED+="${SECURITY_SERVICES_FAILED:+, }${label}" ;;
    esac
  done <<< "${result//, /$'\n'}"
  [[ -z "$on" ]] || ok "Security services on: ${on}"
  warn_security_services_failed "$region" "$env_name"
}

# One warning line per service that is NOT on. Also printed on the last screen.
warn_security_services_failed() {
  local region="$1" env_name="$2" label
  [[ -n "$SECURITY_SERVICES_FAILED" ]] || return 0
  while IFS= read -r label; do
    warn "${label} was NOT turned on. The reason is in the log group /aws/lambda/${env_name}-security-enable (region ${region})."
  done <<< "${SECURITY_SERVICES_FAILED//, /$'\n'}"
}

# ============================================================================
# Parameter source-of-truth: single mapping for CFN Console and CFN CLI
# ============================================================================
# ⚠ KEEP THESE TWO ARRAYS IN SYNC — same order, same count
PARAM_CFN_NAMES=(KirocrewHarness KirocrewHarnessAccess KirocrewHarnessModel EnvironmentName PackName ProfileName InstanceType RootVolumeSize DataVolumeSize DefaultModel ModelMode BedrockRegion LokiWatermark EnableBedrockForm EnableSecurityHub EnableGuardDuty EnableInspector EnableAccessAnalyzer EnableConfigRecorder ExistingVpcId ExistingSubnetId ExistingSubnetId2 CreateVpcBpaExclusion RepoBranch KiroFromSecret TelegramBotTokenSecret TelegramUser Primary DailyDriver CodexModel CodexRegion EnableWebUIAuth WebUIAdminEmail EdgeLambdaVersionArn EdgeConfigSecretName EdgeConfigSecretArn SigningKeySecretName SigningKeySecretArn KirocrewTgBotTokenSecret KirocrewTgUserId)
PARAM_VALUES=()  # populated by build_deploy_params()

# Per-pack default model (passed to CFN DefaultModel / bootstrap.sh --model).
# Packs that use AWS Bedrock get Bedrock model IDs; packs that use provider
# APIs (OpenAI, etc.) get provider-native model IDs. Without this mapping
# every pack inherits the template's Bedrock default, which breaks codex-cli
# (OpenAI rejects Bedrock ids with HTTP 400).
pack_default_model() {
  case "$1" in
    codex-cli)                echo "gpt-5.4" ;;
    kiro-cli)                 echo "kiro-cloud" ;;  # Kiro uses its own inference; value is informational only
    kirocrew)                 echo "kiro-cloud" ;;  # Kiro Crew's own Kiro engine; same inference
    openclaw)                 echo "us.anthropic.claude-sonnet-4-6" ;;
    claude-code)              echo "us.anthropic.claude-sonnet-4-6" ;;
    troika)                   echo "us.anthropic.claude-sonnet-4-6" ;;
    # hermes depends on bedrockify; 'model' is the Bedrock id bedrockify
    # proxies to (NOT the Hermes-specific model ID, which is a separate
    # 'hermes-model' param on the pack).
    hermes)                   echo "us.anthropic.claude-sonnet-4-6" ;;
    *)                        echo "us.anthropic.claude-sonnet-4-6" ;;
  esac
}

# Populate PARAM_VALUES from user config (call after collect_config)
build_deploy_params() {
  BEDROCK_REGION="$(bedrock_region_for "$DEPLOY_REGION")"

  PARAM_VALUES=(
    "${KIROCREW_HARNESS:-}"
    "${KIROCREW_HARNESS_ACCESS:-}"
    "${KIROCREW_HARNESS_MODEL:-}"
    "$ENV_NAME"
    "$PACK_NAME"
    "$PROFILE_NAME"
    "$INSTANCE_TYPE"
    "$(root_disk_gb_for_profile "$PROFILE_NAME")"
    "$DATA_DISK_GB"
    "${DEFAULT_MODEL:-$(pack_default_model "$PACK_NAME")}"
    "bedrock"
    "$BEDROCK_REGION"
    "$LOKI_WATERMARK"
    "false"
    "$SECURITY_HUB"
    "$GUARDDUTY"
    "$INSPECTOR"
    "$ACCESS_ANALYZER"
    "$CONFIG_RECORDER"
    "${EXISTING_VPC_ID:-}"
    "${EXISTING_SUBNET_ID:-}"
    "${EXISTING_SUBNET_ID2:-}"
    "${CREATE_VPC_BPA_EXCLUSION:-true}"
    "$REPO_BRANCH"
    "${KIRO_FROM_SECRET:-}"
    "${TELEGRAM_BOT_TOKEN_SECRET:-}"
    "${TELEGRAM_USER:-}"
    "${TROIKA_PRIMARY:-openclaw}"
    "${TROIKA_DAILY_DRIVER:-}"
    "${TROIKA_CODEX_MODEL:-openai.gpt-5.5}"
    "${CODEX_REGION:-}"
    "${WEBUI_AUTH_ENABLED:-false}"
    "${WEBUI_ADMIN_EMAIL:-}"
    "${EDGE_LAMBDA_VERSION_ARN:-}"
    "${EDGE_CONFIG_SECRET_NAME:-}"
    "${EDGE_CONFIG_SECRET_ARN:-}"
    "${SIGNING_KEY_SECRET_NAME:-}"
    "${SIGNING_KEY_SECRET_ARN:-}"
    "${KIROCREW_TG_BOT_TOKEN_SECRET:-}"
    "${KIROCREW_TG_USER_ID:-}"
  )
  # Validate parallel arrays are in sync
  [[ ${#PARAM_CFN_NAMES[@]} -eq ${#PARAM_VALUES[@]} ]] \
    || fail "BUG: PARAM_CFN_NAMES has ${#PARAM_CFN_NAMES[@]} entries but PARAM_VALUES has ${#PARAM_VALUES[@]}"
}

# Format params as CFN Console URL query string (param_Key=Value), URL-encoded
format_console_params() {
  local params=""
  for i in "${!PARAM_CFN_NAMES[@]}"; do
    local encoded_val
    encoded_val=$(url_encode "${PARAM_VALUES[$i]}")
    params+="&param_${PARAM_CFN_NAMES[$i]}=${encoded_val}"
  done
  echo "$params"
}

# Format params as CFN CLI --parameters (ParameterKey=X,ParameterValue=Y)
format_cfn_cli_params() {
  local params=""
  for i in "${!PARAM_CFN_NAMES[@]}"; do
    [[ -n "$params" ]] && params+=" "
    params+="ParameterKey=${PARAM_CFN_NAMES[$i]},ParameterValue=${PARAM_VALUES[$i]}"
  done
  echo "$params"
}

# Format params for CFN deploy --parameter-overrides (Key=Value)
format_cfn_deploy_params() {
  local params=""
  for i in "${!PARAM_CFN_NAMES[@]}"; do
    [[ -n "$params" ]] && params+=" "
    params+="${PARAM_CFN_NAMES[$i]}=${PARAM_VALUES[$i]}"
  done
  echo "$params"
}

# Ask (or accept from flags) the KiroCrew code harness, its model access and
# the default model. The wizard preselects Claude Code; -y with no harness flag
# asks nothing and leaves KIROCREW_HARNESS empty (Kiro CLI), so a headless
# install sends exactly the parameters it always did.
collect_kirocrew_harness() {
  KIROCREW_HARNESS="${_KC_FLAG_HARNESS}"
  KIROCREW_HARNESS_ACCESS="${_KC_FLAG_HARNESS_ACCESS}"
  KIROCREW_HARNESS_MODEL="${_KC_FLAG_HARNESS_MODEL}"
  if [[ -z "${KIROCREW_HARNESS}" && "$AUTO_YES" != true ]]; then
    local _kc_h_choice
    _gum_or_die _kc_h_choice $GUM choose \
      --header "Which code harness should Kiro Crew start chats on?" \
      --selected "Claude Code (default, experimental)" \
      "Claude Code (default, experimental)" \
      "Kiro agent" \
      "Codex (experimental)" || _kc_h_choice="Claude Code (default, experimental)"
    case "${_kc_h_choice}" in
      "Kiro agent"*) KIROCREW_HARNESS="" ;;
      "Codex"*)    KIROCREW_HARNESS="codex-cli" ;;
      *)           KIROCREW_HARNESS="claude-code" ;;
    esac
  fi

  if [[ -z "${KIROCREW_HARNESS}" || "${KIROCREW_HARNESS}" == "kiro-cli" ]]; then
    ok "Harness: Kiro agent"
    return 0
  fi
  ok "Harness: ${KIROCREW_HARNESS} (Experimental in Kiro Crew)"

  if [[ -z "${KIROCREW_HARNESS_ACCESS}" ]]; then
    if [[ "$AUTO_YES" == true ]]; then
      KIROCREW_HARNESS_ACCESS="bedrock"
    else
      local _kc_a_choice
      _gum_or_die _kc_a_choice $GUM choose \
        --header "How should ${KIROCREW_HARNESS} reach its models?" \
        --selected "Amazon Bedrock (instance role, no keys stored)" \
        "Amazon Bedrock (instance role, no keys stored)" \
        "Sign in on the instance after install" || _kc_a_choice="Amazon Bedrock"
      case "${_kc_a_choice}" in
        "Sign in"*) KIROCREW_HARNESS_ACCESS="login" ;;
        *)          KIROCREW_HARNESS_ACCESS="bedrock" ;;
      esac
    fi
  fi
  ok "Model access: ${KIROCREW_HARNESS_ACCESS}"

  if [[ -z "${KIROCREW_HARNESS_MODEL}" ]]; then
    local _kc_default_model
    _kc_default_model="$(kirocrew_harness_default_model "${KIROCREW_HARNESS}" "${KIROCREW_HARNESS_ACCESS}")"
    if [[ "$AUTO_YES" == true ]]; then
      KIROCREW_HARNESS_MODEL="${_kc_default_model}"
    elif [[ "${KIROCREW_HARNESS_ACCESS}" == "bedrock" ]]; then
      # Bedrock ids only fit Bedrock access; every other case keeps free text.
      local _kc_m_choice _kc_m_entry
      local -a _kc_m_labels=() _kc_m_list=("${KIROCREW_CLAUDE_BEDROCK_MODELS[@]}")
      [[ "${KIROCREW_HARNESS}" != "codex-cli" ]] || _kc_m_list=("${KIROCREW_CODEX_BEDROCK_MODELS[@]}")
      for _kc_m_entry in "${_kc_m_list[@]}"; do
        _kc_m_labels+=("${_kc_m_entry%%|*}")
      done
      _kc_m_labels[0]+=" (default)"
      _gum_or_die _kc_m_choice $GUM choose \
        --header "Default model for the first agent" \
        --selected "${_kc_m_labels[0]}" \
        "${_kc_m_labels[@]}" || _kc_m_choice="${_kc_m_labels[0]}"
      KIROCREW_HARNESS_MODEL="$(kirocrew_bedrock_model_id "${_kc_m_choice}" "${_kc_m_list[@]}")"
      # The preflight probe ran before this choice was made.
      if [[ "${KIROCREW_HARNESS}" == "codex-cli" ]]; then
        resolve_codex_region
        info "Checking the token quota of ${KIROCREW_HARNESS_MODEL} in ${CODEX_MODEL_REGION}..."
        _warn_codex_model_throttled "${KIROCREW_HARNESS_MODEL}" "${CODEX_MODEL_REGION}"
      fi
    else
      prompt "Default model for the first agent" \
        KIROCREW_HARNESS_MODEL "${_kc_default_model}"
    fi
  fi
  # Same checks as the flags: a typed value gets the same clear error.
  validate_kirocrew_harness_flags
  if [[ -n "${KIROCREW_HARNESS_MODEL}" ]]; then
    ok "Default model: ${KIROCREW_HARNESS_MODEL}"
  else
    ok "Default model: left to ${KIROCREW_HARNESS}"
  fi

  if [[ "${KIROCREW_HARNESS}" == "codex-cli" && "${PROFILE_NAME:-}" == "builder" ]]; then
    info "Codex needs Kiro Crew's sandbox, so it stays ON for this install (the builder profile normally turns it off)."
  fi
}

show_summary() {
  step "Review & confirm"

  local security_summary=""
  if [[ "$SECURITY_HUB" == "true" && "$GUARDDUTY" == "true" && "$INSPECTOR" == "true" \
     && "$ACCESS_ANALYZER" == "true" && "$CONFIG_RECORDER" == "true" ]]; then
    security_summary="all enabled"
  elif [[ "$SECURITY_HUB" == "false" && "$GUARDDUTY" == "false" && "$INSPECTOR" == "false" \
       && "$ACCESS_ANALYZER" == "false" && "$CONFIG_RECORDER" == "false" ]]; then
    security_summary="all disabled"
  else
    local enabled_list=""
    [[ "$SECURITY_HUB"    == "true" ]] && enabled_list+="Hub "
    [[ "$GUARDDUTY"        == "true" ]] && enabled_list+="Guard "
    [[ "$INSPECTOR"        == "true" ]] && enabled_list+="Inspector "
    [[ "$ACCESS_ANALYZER"  == "true" ]] && enabled_list+="Analyzer "
    [[ "$CONFIG_RECORDER"  == "true" ]] && enabled_list+="Config "
    security_summary="${enabled_list:-none}"
  fi

  local deploy_method_label="CloudFormation CLI"
  [[ "$DEPLOY_METHOD" == "$DEPLOY_CFN_CONSOLE" ]] && deploy_method_label="CloudFormation Console"

  local summary=""
  summary+="Branch        ${REPO_BRANCH}\n"
  summary+="Deploy via    ${deploy_method_label}\n"
  summary+="Account       ${ACCOUNT_ID}\n"
  summary+="Agent         ${PACK_NAME}\n"
  if [[ "${PACK_NAME:-}" == "troika" ]]; then
    summary+="Primary       ${TROIKA_PRIMARY:-openclaw}\n"
    summary+="Daily driver  ${TROIKA_DAILY_DRIVER:-${TROIKA_PRIMARY:-openclaw}}\n"
  fi
  if [[ "${PACK_NAME:-}" == "kirocrew" && -n "${KIROCREW_HARNESS:-}" && "${KIROCREW_HARNESS}" != "kiro-cli" ]]; then
    summary+="Harness       ${KIROCREW_HARNESS} (experimental)\n"
    summary+="Model access  ${KIROCREW_HARNESS_ACCESS:-bedrock}\n"
    summary+="Model         ${KIROCREW_HARNESS_MODEL:-harness default}\n"
  fi
  summary+="Profile       ${PROFILE_NAME}\n"
  summary+="Instance      $(instance_size_summary "$INSTANCE_TYPE")\n"
  summary+="              us-east-1 on-demand estimate for 24/7, compute only\n"
  summary+="Root disk     $(root_disk_summary "${PROFILE_NAME:-}") (us-east-1 price, billed also while stopped)\n"
  summary+="Data disk     none (everything lives on the root disk)\n"
  local price_region_note
  price_region_note=$(instance_price_region_note "${DEPLOY_REGION:-}")
  [[ -z "$price_region_note" ]] || summary+="              ⚠ ${price_region_note}\n"
  summary+="Region        ${DEPLOY_REGION}\n"
  if [[ "${BEDROCK_ACCESS_OK:-unknown}" == "false" ]]; then
    if [[ "$BEDROCK_REGION" != "$DEPLOY_REGION" ]]; then
      summary+="Bedrock       ${BEDROCK_REGION} ⚠ model access NOT enabled — use 3rd-party inference after install\n"
    else
      summary+="Bedrock       ⚠ model access NOT enabled — use 3rd-party inference after install\n"
    fi
  elif [[ "$BEDROCK_REGION" != "$DEPLOY_REGION" ]]; then
    summary+="Bedrock       ${BEDROCK_REGION} (cross-region inference)\n"
  fi
  if [[ -n "${CODEX_MODEL_REGION:-}" ]]; then
    summary+="Codex region  ${CODEX_MODEL_REGION}"
    if codex_region_crosses "${DEPLOY_REGION}" "${CODEX_MODEL_REGION}"; then
      summary+=" ⚠ outside the machine's area: prompts and answers go there"
    elif ! codex_region_serves "$(codex_bedrock_model)" "${DEPLOY_REGION}"; then
      summary+=" (where Codex calls its model; ${DEPLOY_REGION} does not serve it)"
    fi
    summary+="\n"
  fi
  if [[ -n "${EXISTING_VPC_ID:-}" ]]; then
    summary+="VPC           reuse ${EXISTING_VPC_ID}\n"
  else
    summary+="VPC           new\n"
  fi
  local bpa_management_note=""
  [[ "${CREATE_VPC_BPA_EXCLUSION:-true}" == "false" ]] && bpa_management_note="; external, not managed by this stack"
  summary+="BPA exclusion: ${VPC_BPA_EXCLUSION_STATUS:-will be created} (VPC-wide bidirectional; allows internet ingress to this VPC and internet egress${bpa_management_note})\n"
  summary+="Security      ${security_summary}\n"
  summary+="Environment   ${ENV_NAME}"

  echo -e "$summary" | $GUM style --border rounded --border-foreground 117 \
    --foreground 255 --padding "1 2" --margin "0 2" --bold
  echo ""

  # In simple mode, offer "Change settings" to switch to advanced
  if [[ "$INSTALL_MODE" == "simple" && "$AUTO_YES" != true ]]; then
    local action
    _gum_or_die action $GUM choose --header "Ready to deploy?" \
      "Deploy" \
      "Change settings (advanced mode)" || action="Deploy"
    if [[ "$action" == *"Change settings"* ]]; then
      INSTALL_MODE="advanced"
      return 1  # signal to re-run config in advanced mode
    fi
  else
    confirm_or_abort "Proceed with deployment?" "default_yes"
  fi
}

# ============================================================================
# Phase: Clone / prepare repo (CLI deploys only)
# ============================================================================
prepare_repo() {
  echo ""
  # A fresh private folder: another user of this computer cannot make it first.
  CLONE_DIR=$(mktemp -d /tmp/lowkey-XXXXXX) || fail "Could not create a temp folder for the repository."
  dbg "prepare_repo: CLONE_DIR=$CLONE_DIR DEBUG_IN_REPO=$DEBUG_IN_REPO"

  if [[ "$DEBUG_IN_REPO" == "true" ]]; then
    local repo_root
    repo_root="$(git rev-parse --show-toplevel)"
    info "Debug mode: cloning local repo ${repo_root} → ${CLONE_DIR}"
    git clone "$repo_root" "$CLONE_DIR" 2>/dev/null
    cd "$CLONE_DIR"
    ok "Local repo cloned: ${CLONE_DIR}"
  else
    echo ""
    info "Cloning lowkey into ${CLONE_DIR}..."

    run_or_fail "Cloning repository" git clone --depth 1 -b "${REPO_BRANCH:-main}" "$REPO_URL" "$CLONE_DIR"

    cd "$CLONE_DIR"
    ok "Repository ready: ${CLONE_DIR}"
  fi
}

# ============================================================================
# Deploy: CloudFormation Console (option 1)
# ============================================================================
deploy_console() {
  # Load pack profile for TUI command display
  local _pack_profile="${CLONE_DIR:-}/packs/${PACK_NAME}/resources/shell-profile.sh"
  if [[ -f "$_pack_profile" ]]; then
    eval "$(grep -E '^PACK_(TUI_COMMAND|BANNER_NAME|BANNER_EMOJI)=' "$_pack_profile")"
  fi
  echo ""
  info "Preparing CloudFormation Console launch..."

  local bucket="${ENV_NAME}-cfn-templates-${ACCOUNT_ID}"
  create_s3_bucket "$bucket" "$DEPLOY_REGION"

  local tmp; tmp=$(mktemp /tmp/lowkey-cfn-template.XXXXXX)
  TEMPLATE_RAW_URL="$(get_template_url)"
  run_or_fail "Downloading template" curl -sfL "$TEMPLATE_RAW_URL" -o "$tmp"
  rm -f "$_RUN_LOG"

  run_or_fail "Uploading template to S3" \
    aws s3 cp "$tmp" "s3://${bucket}/lowkey/template.yaml" --region "$DEPLOY_REGION"
  rm -f "$_RUN_LOG"
  rm -f "$tmp"

  # Generate a pre-signed URL (valid 1 hour) since the bucket blocks public access
  local s3_url
  s3_url=$(aws s3 presign "s3://${bucket}/lowkey/template.yaml" \
    --expires-in 3600 --region "$DEPLOY_REGION") \
    || fail "Could not generate pre-signed URL for template"
  local encoded
  encoded=$(url_encode "$s3_url")

  local url="https://${DEPLOY_REGION}.console.aws.amazon.com/cloudformation/home?region=${DEPLOY_REGION}#/stacks/create/review"
  url+="?templateURL=${encoded}&stackName=${ENV_NAME}-stack"
  url+="$(format_console_params)"

  echo ""
  echo ""
  echo -e "  ${GREEN}${BOLD}Open this link in your browser to launch the stack wizard:${NC}"
  echo ""
  echo -e "  ${CYAN}${url}${NC}"
  echo ""

  if open_url "$url"; then ok "Opened in your browser"
  else info "Copy the link above and paste it into your browser"; fi

  echo ""
  echo -e "  ${BOLD}What to do next:${NC}"
  echo ""
  echo -e "    ${DIM}1.${NC} Log in to AWS if prompted"
  echo -e "    ${DIM}2.${NC} Review the parameters ${DIM}(your choices are pre-filled)${NC}"
  echo -e "    ${DIM}3.${NC} Check ${BOLD}\"I acknowledge that AWS CloudFormation might create IAM resources\"${NC}"
  echo -e "    ${DIM}4.${NC} Click ${GREEN}${BOLD}Create stack${NC}"
  echo -e "    ${DIM}5.${NC} Wait ~10 minutes for the stack to finish"
  echo -e "    ${DIM}6.${NC} Find the Instance ID in the stack ${BOLD}Outputs${NC} tab"
  echo ""
  echo -e "  ${BOLD}Connect:${NC}"
  echo -e "    ${CYAN}$(ssm_connect_cmd '<instance-id>')${NC}"
  echo -e "    ${CYAN}${PACK_TUI_COMMAND:-bash --login}${NC}"
  echo ""
  echo -e "  ${DIM}Docs:${NC}  ${DOCS_URL}"
  echo ""
  echo -e "  ${YELLOW}Note:${NC} Template bucket ${DIM}${bucket}${NC} was created in your account."
  echo -e "  ${DIM}Delete it after the stack is created:${NC}"
  echo -e "    ${DIM}aws s3 rb s3://${bucket} --force --region ${DEPLOY_REGION}${NC}"
  echo ""
}

# ============================================================================
# Deploy: CloudFormation via CLI
# ============================================================================
deploy_cfn_stack() {
  local template="$1" capabilities="$2"
  STACK_NAME="${ENV_NAME}-stack"

  # Template is ~62KB, CFN inline limit is 51,200 bytes. Upload to S3 first.
  local bucket="${ENV_NAME}-cfn-templates-${ACCOUNT_ID}"
  create_s3_bucket "$bucket" "$DEPLOY_REGION"

  info "Uploading template to S3 (inline limit is 51.2KB, template is $(wc -c < "$template") bytes)"
  aws s3 cp "$template" "s3://${bucket}/lowkey/template.yaml" --region "$DEPLOY_REGION" >/dev/null \
    || fail "Failed to upload template to S3"

  # aws cloudformation deploy is idempotent: it creates a missing stack and
  # updates an existing one. --no-fail-on-empty-changeset makes reruns safe.
  DEPLOY_STARTED_AT=$(date -u '+%Y-%m-%dT%H:%M:%S')
  # shellcheck disable=SC2046
  cfn_deploy_with_progress "$STACK_NAME" "$DEPLOY_REGION" \
    --template-file "$template" \
    --s3-bucket "$bucket" \
    --s3-prefix lowkey/deploy \
    --capabilities $capabilities \
    --parameter-overrides $(format_cfn_deploy_params) \
    --no-fail-on-empty-changeset \
    || {
      log_stack_failures "$STACK_NAME" "$DEPLOY_REGION"
      show_box_failure "$ENV_NAME" "$DEPLOY_REGION" "$DEPLOY_STARTED_AT"
      fail "CloudFormation deployment failed"
    }

  info "Stack deployment complete"
  report_security_services "$STACK_NAME" "$DEPLOY_REGION" "$ENV_NAME"

  INSTANCE_ID=$(aws cloudformation describe-stacks --stack-name "$STACK_NAME" --region "$DEPLOY_REGION" \
    --query 'Stacks[0].Outputs[?OutputKey==`InstanceId`].OutputValue' --output text)
  PUBLIC_IP=$(aws cloudformation describe-stacks --stack-name "$STACK_NAME" --region "$DEPLOY_REGION" \
    --query 'Stacks[0].Outputs[?OutputKey==`PublicIp`].OutputValue' --output text)
  INSTANCE_ID=$(screen_line "$INSTANCE_ID"); PUBLIC_IP=$(screen_line "$PUBLIC_IP")
}

# Print the stack's events that the state file $3 does not list yet, oldest
# first, each once. State "?" means "baseline not known yet": the events there
# are now are adopted without printing, so an update never replays events of
# earlier stack operations. An empty state prints everything (new stack).
# A failed poll (throttling, network) prints nothing and is retried by the caller.
_cfn_print_new_events() {
  local stack="$1" region="$2" state_file="$3" last json newest lines
  last=$(cat "$state_file" 2>/dev/null) || return 0
  if ! json=$(command aws --no-cli-pager cloudformation describe-stack-events \
      --stack-name "$stack" --region "$region" --max-items 100 --output json \
      --cli-connect-timeout 5 --cli-read-timeout 10 2>&1); then
    # No stack yet: everything it will ever record belongs to this deploy.
    [[ "$last" == "?" && "$json" == *"does not exist"* ]] && : > "$state_file"
    return 0
  fi
  # The state is the ids of the events in the last answer (at most 100), not
  # one "newest" id: an event can reach the API a moment late, below a newer
  # one that was already shown, and a single cursor would skip it for good.
  newest=$(jq -r '.StackEvents | map(.EventId) | join("\n")' <<<"$json" 2>/dev/null) || return 0
  [[ -n "$newest" && "$newest" != "$last" ]] || return 0
  printf '%s' "$newest" > "$state_file"
  [[ "$last" == "?" ]] && return 0

  # shortcut: only the newest 100 events are read per poll; raise --max-items
  # if a template ever records more than 100 events between two polls.
  lines=$(jq -r --arg seen "$last" '
    ($seen | split("\n") | map({key: ., value: true}) | from_entries) as $s
    | .StackEvents | map(select($s[.EventId] | not)) | reverse | .[]
    | [.LogicalResourceId, .ResourceType, .ResourceStatus, (.ResourceStatusReason // "")]
    | map(gsub("[\\p{Cc}\\p{Cf}]+"; " ")) | join("\u001f")' <<<"$json" 2>/dev/null) || return 0

  # Plain lines when stdout is not a terminal (pipe, CI, log file).
  local red="" green="" yellow="" blue="" dim="" nc=""
  if [[ -t 1 ]]; then red=$RED; green=$GREEN; yellow=$YELLOW; blue=$BLUE; dim=$DIM; nc=$NC; fi
  local logical rtype status reason mark
  while IFS=$'\x1f' read -r logical rtype status reason; do
    [[ -n "$logical" ]] || continue
    case "$status" in
      *FAILED*)   mark="${red}✗${nc}" ;;
      *ROLLBACK*) mark="${yellow}⚠${nc}" ;;
      *COMPLETE)  mark="${green}✓${nc}" ;;
      *)          mark="${blue}+${nc}" ;;
    esac
    # A failure's reason gets its own red line; any other reason (such as
    # "Resource creation Initiated") trails the event, dimmed.
    if [[ -n "$reason" && ( "$status" == *FAILED* || "$status" == *ROLLBACK* ) ]]; then
      printf '    %b %s %b%s %s%b\n      %b%s%b\n' "$mark" "$logical" "$dim" "$rtype" "$status" "$nc" "$red" "$reason" "$nc"
    else
      printf '    %b %s %b%s %s%s%b\n' "$mark" "$logical" "$dim" "$rtype" "$status" "${reason:+ ($reason)}" "$nc"
    fi
  done <<<"$lines"
}

# Run `aws cloudformation deploy --stack-name $1 --region $2 <rest>` and show the
# stack's events live while the CLI waits. The CLI still owns the wait, its
# timeout and the verdict: this returns its exit code unchanged.
cfn_deploy_with_progress() {
  local stack="$1" region="$2"; shift 2
  local tmp_dir state stop poller rc=0
  tmp_dir=$(mktemp -d) || fail "Could not create a temp folder."
  state="${tmp_dir}/seen"; stop="${tmp_dir}/stop"
  printf '?' > "$state"
  # Baseline, prints nothing. Retried so that a throttled call does not leave
  # it to the first poll, which would skip the events recorded before it.
  local _try
  for _try in 1 2 3; do
    _cfn_print_new_events "$stack" "$region" "$state"
    [[ "$(cat "$state")" != "?" ]] && break
    sleep 1
  done

  (
    trap - ERR EXIT INT TERM; set +e
    # Stop when told to, or when the installer itself is gone (Ctrl-C).
    while [[ ! -e "$stop" ]] && kill -0 "$$" 2>/dev/null; do
      _cfn_print_new_events "$stack" "$region" "$state"
      sleep "${CFN_PROGRESS_POLL_SECS:-3}"
    done
  ) &
  poller=$!

  aws cloudformation deploy --stack-name "$stack" --region "$region" "$@" || rc=$?

  : > "$stop"; wait "$poller" 2>/dev/null || true
  _cfn_print_new_events "$stack" "$region" "$state"   # events since the last poll
  rm -rf "$tmp_dir"
  return "$rc"
}

PACK_NAME=""          # set by collect_config; empty until then

# VPC reuse: set by check_existing_deployments(); empty = create new VPC
EXISTING_VPC_ID=""
EXISTING_SUBNET_ID=""
EXISTING_SUBNET_ID2=""  # KiroCrew ALB needs a 2nd AZ subnet on existing-VPC path
CREATE_VPC_BPA_EXCLUSION="true"
VPC_BPA_EXCLUSION_STATUS="will be created"

# ============================================================================
# Ensure Lowkey-Session SSM document exists (instance-scoped, not account-wide)
ensure_ssm_session_document() {
  # Build pack-specific document name to avoid collisions between different agents
  SSM_DOC_NAME="Lowkey-Session-${PACK_NAME}"

  # Source pack profile to get the correct TUI command for this agent
  local pack_profile="${CLONE_DIR}/packs/${PACK_NAME}/resources/shell-profile.sh"
  local tui_cmd="bash --login"
  if [[ -f "$pack_profile" ]]; then
    # Extract only variable assignments — don't execute arbitrary profile code
    eval "$(grep -E '^PACK_(TUI_COMMAND|BANNER_NAME|BANNER_EMOJI)=' "$pack_profile")"
    tui_cmd="${PACK_TUI_COMMAND:-bash --login}"
  fi
  local shell_cmd="cd ~ && bash --login -c \"${tui_cmd} || exec bash --login\""
  local doc_content
  doc_content=$(jq -nc \
    --arg desc "SSM session for ${PACK_BANNER_NAME:-Agent} - starts as ec2-user and launches agent" \
    --arg shell "$shell_cmd" \
    '{schemaVersion:"1.0",description:$desc,sessionType:"Standard_Stream",inputs:{runAsEnabled:true,runAsDefaultUser:"ec2-user",shellProfile:{linux:$shell}}}')

  if aws ssm describe-document --name "$SSM_DOC_NAME" --region "$DEPLOY_REGION" &>/dev/null; then
    # Update existing document and set new version as default
    local new_version
    new_version=$(aws ssm update-document \
      --name "$SSM_DOC_NAME" \
      --content "$doc_content" \
      --document-version '$LATEST' \
      --region "$DEPLOY_REGION" \
      --query 'DocumentDescription.DocumentVersion' --output text 2>/dev/null) || true
    if [[ -n "$new_version" && "$new_version" =~ ^[0-9]+$ ]]; then
      aws ssm update-document-default-version \
        --name "$SSM_DOC_NAME" \
        --document-version "$new_version" \
        --region "$DEPLOY_REGION" >/dev/null 2>&1 || true
    fi
    ok "SSM session document: ${SSM_DOC_NAME} (updated)"
    return 0
  fi
  info "Creating ${SSM_DOC_NAME} SSM document..."
  aws ssm create-document \
    --name "$SSM_DOC_NAME" \
    --document-type "Session" \
    --content "$doc_content" \
    --region "$DEPLOY_REGION" >/dev/null 2>&1 || {
      warn "Could not create ${SSM_DOC_NAME} document (may need ssm:CreateDocument permission)"
      info "Connect with: aws ssm start-session --target \${INSTANCE_ID} --region \${DEPLOY_REGION}"
      info "Then run: sudo su - ec2-user"
      return 0
    }
  ok "Created ${SSM_DOC_NAME} SSM document"
}

# Print the Run Command parameters that read the end of the setup log. AWS keeps
# the output, so the machine masks known secrets first. Fails without the rules.
box_log_command() {
  local rules
  rules=$(cat "${CLONE_DIR}/deploy/mask-log.sed" 2>/dev/null) && [[ "$rules" == *"# end of rules" ]] || return 1
  jq -nc --arg rules "$rules" '{commands: ["LC_ALL=C sed -E \u0027" + $rules
    + "\u0027 /var/log/loki-bootstrap.log 2>/dev/null | tail -c 20000 | tail -n +2 | grep . || echo LOG_NOT_FOUND"]}'
}

# print_boot_step TEXT TIME — print one finished step. Every lowkey machine in
# the account can write its text.
print_boot_step() {
  local text
  text=$(clean_remote_text "$1") || return 0
  printf '  %b %s  %b\n' "${GREEN}✓${NC}" "$(screen_line "$text")" "${DIM}[$2]${NC}"
}

# Post-deploy: wait for bootstrap + show results
# ============================================================================
wait_for_bootstrap() {
  step "Bootstrap"
  info "Waiting for Lowkey to bootstrap..."
  echo -e "  ${DIM}Instance: ${INSTANCE_ID}  |  IP: ${PUBLIC_IP}${NC}"
  echo ""

  # Clear stale SSM params from previous deploys to avoid false failure detection
  aws ssm delete-parameter --name "/loki/setup-status" --region "$DEPLOY_REGION" 2>/dev/null || true
  aws ssm delete-parameter --name "/loki/setup-step" --region "$DEPLOY_REGION" 2>/dev/null || true
  # Not /loki/setup-log: its history can hold the log of another install that
  # just failed, and show_box_failure takes only this install's own versions.

  local boot_start=$SECONDS
  local current_step="" last_step=""
  for i in $(seq 1 60); do

    # ── 1. Read step + status from SSM parameters (fast, no SSM command) ──
    local setup_status
    setup_status=$(aws ssm get-parameter --name "/loki/setup-status" \
      --region "$DEPLOY_REGION" --query 'Parameter.Value' --output text 2>/dev/null || echo "")

    if [[ "$setup_status" == "FAILED" ]]; then
      echo ""
      local fail_step
      fail_step=$(aws ssm get-parameter --name "/loki/setup-step" \
        --region "$DEPLOY_REGION" --query 'Parameter.Value' --output text 2>/dev/null || echo "unknown step")
      echo ""
      echo -e "  ${RED}✗ Bootstrap FAILED${NC}"
      fail_step=$(clean_remote_text "$fail_step") || fail_step="unknown step"
      printf '  %b %s\n' "${BOLD}Step:${NC}" "$(screen_line "$fail_step")"
      show_box_failure "$ENV_NAME" "$DEPLOY_REGION" "$DEPLOY_STARTED_AT"

      # Auto-fetch the end of the bootstrap log via SSM, which returns the first 24000 characters
      echo ""
      info "Fetching the end of the bootstrap log from the instance..."
      local log_cmd_id="" log_params
      if log_params=$(box_log_command); then
        log_cmd_id=$(aws ssm send-command --instance-ids "$INSTANCE_ID" \
          --document-name AWS-RunShellScript --parameters "$log_params" \
          --region "$DEPLOY_REGION" --output text --query 'Command.CommandId' 2>/dev/null || echo "")
      fi
      if [[ -n "$log_cmd_id" ]]; then
        sleep 8
        local full_log
        full_log=$(aws ssm get-command-invocation --command-id "$log_cmd_id" \
          --instance-id "$INSTANCE_ID" --region "$DEPLOY_REGION" \
          --query 'StandardOutputContent' --output text 2>/dev/null || echo "")
        full_log=$(clean_remote_text "$full_log") || full_log=""
        if [[ -n "$full_log" && "$full_log" != "LOG_NOT_FOUND" ]]; then
          local log_file; log_file=$(mktemp "/tmp/loki-bootstrap-${INSTANCE_ID}.XXXXXX")
          echo "$full_log" > "$log_file"
          ok "End of the bootstrap log saved to: ${log_file} (known secrets and links removed)"
        else
          warn "Could not retrieve bootstrap log via SSM"
          show_ssm_help "$INSTANCE_ID"
        fi
      else
        warn "SSM command failed — instance may not be reachable yet"
        show_ssm_help "$INSTANCE_ID"
      fi

      echo ""
      return 1
    fi

    current_step=$(aws ssm get-parameter --name "/loki/setup-step" \
      --region "$DEPLOY_REGION" --query 'Parameter.Value' --output text 2>/dev/null || echo "")

    # Print new line when step changes so the user sees the progression
    if [[ -n "$current_step" && "$current_step" != "$last_step" && -n "$last_step" ]]; then
      local ts; ts=$(elapsed_fmt $(( SECONDS - boot_start )))
      print_boot_step "$last_step" "$ts"
    fi
    [[ -n "$current_step" ]] && last_step="$current_step"

    # ── 2. Check if bootstrap is done (SSM command round-trip) ──
    local cmd_id
    cmd_id=$(aws ssm send-command --instance-ids "$INSTANCE_ID" \
      --document-name AWS-RunShellScript \
      --parameters 'commands=["test -f /tmp/loki-bootstrap-done && echo READY || echo WAITING"]' \
      --region "$DEPLOY_REGION" --output text --query 'Command.CommandId' 2>/dev/null || echo "")

    if [[ -n "$cmd_id" ]]; then
      sleep 3

      local output
      output=$(aws ssm get-command-invocation --command-id "$cmd_id" \
        --instance-id "$INSTANCE_ID" --region "$DEPLOY_REGION" \
        --query 'StandardOutputContent' --output text 2>/dev/null || echo "")
      local boot_elapsed=$(( SECONDS - boot_start ))
      local boot_elapsed_str; boot_elapsed_str=$(elapsed_fmt $boot_elapsed)
      if [[ "$output" == *"READY"* ]]; then
        # Print final step as completed
        if [[ -n "$current_step" ]]; then
          print_boot_step "$current_step" "$boot_elapsed_str"
        fi
        ok "Lowkey is ready! ${DIM}(${boot_elapsed_str})${NC}"
        return
      fi
    fi

    sleep 10
  done
  warn "Bootstrap check timed out — Lowkey may still be starting up"
}

# Sets DASH_TOKEN to a fresh dashboard login token, or to "" when there is none.
# Others in the account can read Run Command output, so the box encrypts the
# token to a key made here for this one call. The private key never leaves this
# computer. openssl smime, not cms: the older LibreSSL on macOS has no cms.
DASH_TOKEN=""
fetch_dashboard_token() {
  DASH_TOKEN=""
  local key cert params cmd_id out st="" _t
  command -v openssl &>/dev/null || { _ilog WARN "no openssl here: no login link"; return 0; }
  key=$(mktemp /tmp/lowkey-link-key.XXXXXX) || return 0
  register_secret_tmpfile "$key"
  cert=$(mktemp /tmp/lowkey-link-cert.XXXXXX) || return 0
  register_secret_tmpfile "$cert"
  if ! openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=lowkey-link \
      -config <(printf '[req]\ndistinguished_name=dn\n[dn]\n') -keyout "$key" -out "$cert" >/dev/null 2>&1; then
    _ilog WARN "openssl could not make a one-time key: no login link"
    return 0
  fi

  # kirocrew is under ec2-user's home, not on the PATH of the SSM shell, so it
  # runs in a login shell. Only encrypted text may reach stdout.
  params=$(jq -cn --arg cert "$(base64 < "$cert" | tr -d '\n')" '{commands: [
    "c=$(mktemp)",
    "echo \($cert) | base64 -d > \"$c\"",
    "t=$(sudo -u ec2-user bash -lc \"kirocrew token --ttl 24h\" 2>/dev/null)",
    "[ -z \"$t\" ] || printf %s \"$t\" | openssl smime -encrypt -aes256 -outform PEM \"$c\"",
    "rm -f \"$c\""
  ]}') || return 0
  cmd_id=$(aws ssm send-command --instance-ids "$INSTANCE_ID" \
    --document-name AWS-RunShellScript --parameters "$params" \
    --region "$DEPLOY_REGION" --output text --query 'Command.CommandId' 2>/dev/null) || cmd_id=""
  if [[ -z "$cmd_id" ]]; then
    _ilog WARN "could not send the kirocrew token SSM command"
    return 0
  fi
  # Poll up to ~15s for the SSM command to finish.
  for _t in 1 2 3 4 5 6 7 8; do
    sleep 2
    st=$(aws ssm get-command-invocation --command-id "$cmd_id" \
      --instance-id "$INSTANCE_ID" --region "$DEPLOY_REGION" \
      --query Status --output text 2>/dev/null) || st=""
    [[ "$st" == "Success" || "$st" == "Failed" || "$st" == "TimedOut" ]] && break
  done
  out=$(aws ssm get-command-invocation --command-id "$cmd_id" \
    --instance-id "$INSTANCE_ID" --region "$DEPLOY_REGION" \
    --query 'StandardOutputContent' --output text 2>/dev/null) || out=""
  # kirocrew token prints both a localhost URL and a public URL; pull the JWT
  # out of either: `...?token=<jwt>`, three dot-separated base64url segments.
  out=$(printf '%s\n' "$out" | openssl smime -decrypt -inform PEM -inkey "$key" -recip "$cert" 2>/dev/null) || out=""
  [[ "$out" =~ token=([A-Za-z0-9_.-]+) ]] && DASH_TOKEN="${BASH_REMATCH[1]}"
  rm -f "$key" "$cert"
  log_register_secret "$DASH_TOKEN"
  [[ -n "$DASH_TOKEN" ]] || _ilog WARN "no login link came back from the box (command ${cmd_id}, status ${st:-unknown})"
  return 0
}

show_complete() {
  step "Done!"
  local ssm_cmd
  ssm_cmd="$(ssm_connect_cmd "$INSTANCE_ID")"

  # Load pack-specific commands for the completion screen
  local pack_profile="${CLONE_DIR}/packs/${PACK_NAME}/resources/shell-profile.sh"
  local pack_commands="${PACK_TUI_COMMAND:-bash --login}"
  local pack_name_display="${PACK_BANNER_NAME:-Agent}"
  if [[ -f "$pack_profile" ]]; then
    # Source in subshell to extract variables safely (PACK_* only)
    eval "$(bash -c 'source "$1" 2>/dev/null; for v in PACK_TUI_COMMAND PACK_BANNER_NAME PACK_BANNER_EMOJI PACK_BANNER_COMMANDS; do [[ -n "${!v}" ]] && printf "%s=%q\n" "$v" "${!v}"; done' _ "$pack_profile")"
    pack_name_display="${PACK_BANNER_NAME:-Agent}"
    pack_commands="${PACK_BANNER_COMMANDS:-${PACK_TUI_COMMAND:-bash --login}}"
  fi

  echo ""
  local info_block=""
  info_block+="Instance   ${INSTANCE_ID}\n"
  info_block+="IP         ${PUBLIC_IP}\n"
  info_block+="Region     ${DEPLOY_REGION}\n"
  info_block+="Account    ${ACCOUNT_ID}\n"
  info_block+="Docs       ${DOCS_URL}"

  local next_block=""
  next_block+="Connect to your agent:\n\n"
  next_block+="  ${ssm_cmd}\n\n"

  # KiroCrew-specific: dashboard URL with pre-baked login token so the user
  # can click straight through to an authenticated session. Falls back
  # gracefully at every layer (no CF URL -> raw IP; no token -> plain URL).
  if [[ "${PACK_NAME}" == "kirocrew" ]]; then
    local cf_url=""
    cf_url=$(aws cloudformation describe-stacks --stack-name "$STACK_NAME" --region "$DEPLOY_REGION" \
      --query 'Stacks[0].Outputs[?OutputKey==`KiroCrewDashboardUrl`].OutputValue' --output text 2>/dev/null) || cf_url=""
    cf_url=$(screen_line "$cf_url")
    local dash_base=""
    if [[ -n "$cf_url" && "$cf_url" != "None" ]]; then
      dash_base="$cf_url"
    elif [[ -n "${PUBLIC_IP}" ]]; then
      dash_base="http://${PUBLIC_IP}:5476"
    fi

    fetch_dashboard_token
    local dash_token="$DASH_TOKEN"

    next_block+="Dashboard:\n"
    if [[ -n "$dash_base" && -n "$dash_token" ]]; then
      next_block+="  ${dash_base}/?token=${dash_token}\n\n"
      # The link itself can be used for 5 minutes (Kiro Crew's fixed sign-in
      # window); --ttl sets how long the sign-in then lasts, 20 hours at most.
      next_block+="  ${DIM}(Open this link within 5 minutes. It signs you in for up to 20 hours.${NC}\n"
      next_block+="  ${DIM} For a new link, run on the instance: kirocrew token)${NC}\n\n"
    elif [[ -n "$dash_base" ]]; then
      next_block+="  ${dash_base}\n\n"
      next_block+="No login link this time. To get one, run this on the box:\n"
      next_block+="  kirocrew token --ttl 24h\n\n"
    fi
  fi

  next_block+="Then run:\n"
  while IFS= read -r line; do
    # Another harness was chosen (Claude Code, Codex): leave Kiro CLI's own
    # commands out of the closing help.
    if [[ -n "${KIROCREW_HARNESS}" && "${KIROCREW_HARNESS}" != "kiro-cli" ]]; then
      [[ "$line" =~ ^[[:space:]]*kiro-cli ]] && continue
      line="${line/kiro-cli, /}"
    fi
    [[ -n "$line" ]] && next_block+="  ${line}\n"
  done <<< "$pack_commands"

  $GUM style --foreground 82 --bold --margin "0 2" \
    "${pack_name_display} is deployed and running!"
  echo ""
  echo -e "$info_block" | $GUM style --foreground 255 --padding "1 2" --margin "0 2"
  echo ""
  # No border on the next-steps block: URLs and commands need to be easy to
  # copy without the box side rails breaking word-wrap or triple-click select.
  echo -e "$next_block" | $GUM style --foreground 117 --bold --padding "1 2" --margin "0 2"
  echo ""

  # Try to copy connect command to clipboard
  copy_to_clipboard "$ssm_cmd" && ok "Connect command copied to clipboard"
  echo ""
  warn_security_services_failed "$DEPLOY_REGION" "$ENV_NAME"

  safe_cleanup_dir "${CLONE_DIR:-}" "cloned repo directory" '/tmp/*' "$HOME/.*" '*/lowkey'
}

# ============================================================================
# Account Rename
# ============================================================================

# SAFE_NAME_PATTERN: printable ASCII subset excluding shell metacharacters.
# Keeps: alnum, space, hyphen, underscore, dot, plus, equals, at, colon,
#        semicolon, comma, exclamation, question, hash, parens, brackets,
#        braces, tilde, caret, slash.
# Strips: $, `, ", \, &, |, *, ', %  and control chars.
_sanitize_account_name() {
  local name="$1"
  # Strip control chars, then strip excluded metacharacters
  printf '%s' "$name" \
    | tr -d '\000-\037' \
    | sed 's/[\$`"\\&|*'\''%]//g'
}

_emit_rename_telemetry() {
  # Usage: _emit_rename_telemetry <renamed> <allowed> [skipped_reason]
  local renamed="${1:-false}"
  local allowed="${2:-false}"
  local skipped_reason="${3:-}"
  # Defensive: coerce to JSON booleans
  [[ "$renamed" == "true" ]] || renamed="false"
  [[ "$allowed" == "true" ]] || allowed="false"
  local auto_val="false"
  [[ "$AUTO_RENAME_ACCOUNT" == "true" ]] && auto_val="true"
  local props
  props=$(printf '{"renamed":%s,"allowed":%s,"auto_rename_enabled":%s' \
    "$renamed" "$allowed" "$auto_val")
  # Note: skipped_reason values are always hardcoded string literals from callers.
  # Do not pass user input here — the printf pattern does not escape for JSON.
  if [[ -n "$skipped_reason" ]]; then
    props+=$(printf ',"skipped_reason":"%s"' "$skipped_reason")
  fi
  props+='}'
  _telem_event "install.account_renamed" "$props" 2>/dev/null || true
}

maybe_rename_account() {
  # Step 1: Check disable flag
  if [[ "$DISABLE_ACCOUNT_RENAME" == "true" ]]; then
    [[ "$AUTO_RENAME_ACCOUNT" == "true" ]] && \
      info "Both --auto-rename-account-enabled and --disable-account-rename set; rename disabled"
    info "Account rename disabled via --disable-account-rename"
    _emit_rename_telemetry false false "disabled_flag"
    return 0
  fi

  # Step 2: Read current account name
  local account_info current_name
  if ! account_info=$(aws account get-account-information --output json 2>&1); then
    warn "Could not read account name"
    _emit_rename_telemetry false false "api_error"
    return 0
  fi
  current_name=$(printf '%s' "$account_info" | jq -r '.AccountName // ""' 2>/dev/null || printf '')

  # Step 3: Already prefixed?
  if _account_already_prefixed "$current_name"; then
    return 0
  fi

  # Step 4: Build proposed name (sets _RENAME_PROPOSED, _RENAME_WAS_TRUNCATED)
  _build_proposed_name "$current_name"
  local proposed="$_RENAME_PROPOSED"
  local was_truncated="$_RENAME_WAS_TRUNCATED"

  # Step 5: Resolve final name (headless or interactive)
  # Sets _RENAME_FINAL_NAME or returns 0 with telemetry emitted on skip.
  if ! _resolve_final_name "$proposed" "$current_name" "$was_truncated"; then
    return 0  # user skipped or headless without opt-in (telemetry already emitted)
  fi

  # Step 6: Apply rename via AWS API
  _apply_account_rename "$_RENAME_FINAL_NAME" "$current_name"
}

# Returns 0 (true) if already prefixed and handled; 1 otherwise.
_account_already_prefixed() {
  local current_name="$1"
  local lower_name
  lower_name=$(printf '%s' "$current_name" | tr '[:upper:]' '[:lower:]')
  if [[ "$lower_name" == lowkey* ]]; then
    local display_name
    display_name=$(screen_line "$current_name")
    ok "Account already named for Lowkey: $(printf '%s' "$display_name")"
    # Write SSM params if they don't exist yet (first install with pre-existing prefix).
    # Note: stripped_original is a best-guess — if account was manually named
    # "LOWKEY-Foo", we store "Foo" but the true pre-Lowkey original is unknown.
    if ! aws ssm get-parameter --name "/loki/original-account-name" \
        --region "${DEPLOY_REGION:-$REGION}" --output text >/dev/null 2>&1; then
      local stripped_original="${current_name:7}"  # strip 7-char prefix (Lowkey-)
      [[ -n "$stripped_original" ]] || stripped_original="$ACCOUNT_ID"
      aws ssm put-parameter --name "/loki/original-account-name" \
        --value "$stripped_original" --type String --overwrite \
        --region "${DEPLOY_REGION:-$REGION}" >/dev/null 2>&1 || true
      aws ssm put-parameter --name "/loki/installed-account-name" \
        --value "$current_name" --type String --overwrite \
        --region "${DEPLOY_REGION:-$REGION}" >/dev/null 2>&1 || true
    fi
    _emit_rename_telemetry false false "already_prefixed"
    return 0
  fi
  return 1
}

# Builds the proposed "Lowkey-<sanitized>" name.
# Sets _RENAME_PROPOSED and _RENAME_WAS_TRUNCATED.
_build_proposed_name() {
  local current_name="$1"
  local sanitized
  _RENAME_WAS_TRUNCATED=false
  _RENAME_PROPOSED=""

  sanitized=$(_sanitize_account_name "$(screen_line "$current_name")")
  if [[ -z "$sanitized" ]]; then
    _RENAME_PROPOSED="Lowkey-${ACCOUNT_ID}"
  else
    _RENAME_PROPOSED="Lowkey-${sanitized}"
  fi

  if [[ ${#_RENAME_PROPOSED} -gt 50 ]]; then
    _RENAME_PROPOSED="${_RENAME_PROPOSED:0:50}"
    _RENAME_PROPOSED=$(printf '%s' "$_RENAME_PROPOSED" | sed 's/[- ]*$//')
    _RENAME_WAS_TRUNCATED=true
  fi
  if [[ ${#_RENAME_PROPOSED} -lt 6 ]]; then
    _RENAME_PROPOSED="Lowkey-${ACCOUNT_ID}"
    _RENAME_WAS_TRUNCATED=false
  fi
}

# Resolves the final name via headless auto-apply or interactive prompt.
# Sets _RENAME_FINAL_NAME on success (return 0).
# Returns 1 if user skipped or headless without opt-in (telemetry emitted inside).
_resolve_final_name() {
  local proposed="$1" current_name="$2" was_truncated="$3"
  _RENAME_FINAL_NAME=""

  if [[ "$AUTO_YES" == "true" ]]; then
    # Headless mode
    if [[ "$AUTO_RENAME_ACCOUNT" != "true" ]]; then
      info "Headless mode: account rename skipped (pass --auto-rename-account-enabled to enable)"
      _emit_rename_telemetry false false "headless_no_opt_in"
      return 1
    fi
    _RENAME_FINAL_NAME="$proposed"
    if [[ "$was_truncated" == "true" ]]; then
      warn "Account name truncated to 50 chars: $(printf '%s' "$_RENAME_FINAL_NAME")"
    fi
  else
    # Interactive mode
    if [[ "$was_truncated" == "true" ]]; then
      info "Name truncated to 50 chars"
    fi
    echo ""
    local safe_current safe_proposed
    safe_current=$(screen_line "$current_name")
    safe_proposed=$(printf '%s' "$proposed")
    printf '%s\n' \
      "🏷️  AWS ACCOUNT NAME" \
      "" \
      "Current AWS account name:   ${safe_current}" \
      "Proposed AWS account name:  ${safe_proposed}" \
      "" \
      "Adding the 'Lowkey-' prefix is highly recommended." \
      "It enables:" \
      "  • Governance & compliance tracking" \
      "  • Cost attribution across your organization" \
      "  • Quick identification of Lowkey-managed accounts" \
      "" \
      "This name appears in the AWS console account" \
      "switcher and billing." | $GUM style \
      --border double --border-foreground 117 \
      --foreground 255 --padding "1 2" --margin "0 2" \
      --bold
    echo ""

    local choice
    _gum_or_die choice $GUM choose --header "Rename this AWS account?" \
      "Rename to $proposed" "Edit name" "Skip" || choice="Skip"

    # Use if/elif instead of case to avoid glob pattern matching on $proposed
    # (account names may contain ?, [], which are bash glob characters)
    if [[ "$choice" == "Rename to $proposed" ]]; then
        _RENAME_FINAL_NAME="$proposed"
    elif [[ "$choice" == "Edit name" ]]; then
        local edit_attempts=0
        while true; do
          edit_attempts=$((edit_attempts + 1))
          if [[ $edit_attempts -gt 3 ]]; then
            warn "Too many invalid attempts, skipping rename"
            _emit_rename_telemetry false false "user_declined"
            return 1
          fi
          _gum_or_die _RENAME_FINAL_NAME $GUM input --placeholder "Enter account name (1-50 chars)" \
            --value "$proposed" || _RENAME_FINAL_NAME=""
          # Validate against SAFE_NAME_PATTERN — reject (don't silently mutate)
          local sanitized_check
          sanitized_check=$(_sanitize_account_name "$_RENAME_FINAL_NAME")
          if [[ "$sanitized_check" != "$_RENAME_FINAL_NAME" ]]; then
            warn "Name contains invalid characters (no \$, \`, \", \\, &, |, *, ', %)"
            continue
          fi
          if [[ -z "$_RENAME_FINAL_NAME" || "${_RENAME_FINAL_NAME// /}" == "" ]]; then
            warn "Name cannot be empty or whitespace-only"
            continue
          fi
          if [[ ${#_RENAME_FINAL_NAME} -gt 50 ]]; then
            warn "Name must be 50 characters or less (got ${#_RENAME_FINAL_NAME})"
            continue
          fi
          break
        done
    else
        info "Keeping account name: $(screen_line "$current_name")"
        _emit_rename_telemetry false false "user_declined"
        return 1
    fi
  fi
  return 0
}

# Calls put-account-name with retry, writes SSM params. All non-fatal.
_apply_account_rename() {
  local final_name="$1" current_name="$2"
  local put_err

  if ! put_err=$(aws account put-account-name --account-name "$final_name" 2>&1); then
    if [[ "$put_err" == *"TooManyRequestsException"* || "$put_err" == *"429"* ]]; then
      sleep 2
      if ! put_err=$(aws account put-account-name --account-name "$final_name" 2>&1); then
        warn "Could not rename account: $(printf '%s' "$put_err"). Deployment will continue."
        _emit_rename_telemetry false true "api_error"
        return 0
      fi
    else
      warn "Could not rename account: $(printf '%s' "$put_err"). Deployment will continue."
      _emit_rename_telemetry false true "api_error"
      return 0
    fi
  fi

  ok "Account renamed to $(printf '%s' "$final_name")"
  info "May take up to 4 hours to appear everywhere in AWS console"
  _emit_rename_telemetry true true

  # Store original + installed names in SSM (non-fatal)
  aws ssm put-parameter --name "/loki/original-account-name" \
    --value "$current_name" --type String --overwrite \
    --region "${DEPLOY_REGION:-$REGION}" >/dev/null 2>&1 || \
    warn "Could not store original account name in SSM (non-fatal)"
  aws ssm put-parameter --name "/loki/installed-account-name" \
    --value "$final_name" --type String --overwrite \
    --region "${DEPLOY_REGION:-$REGION}" >/dev/null 2>&1 || \
    warn "Could not store installed account name in SSM (non-fatal)"
}

# ============================================================================
# Main
# ============================================================================
run_config_and_review() {
  if [[ "$INSTALL_MODE" == "simple" ]]; then
    # Simple mode: pack + profile, then auto-configure (defaults to CFN CLI)
    collect_config_simple
    # Auto-detect VPC reuse
    check_existing_deployments
  else
    # Advanced mode: full interactive flow
    choose_deploy_method
    collect_config
    check_existing_deployments
  fi

  # Every LowKey VPC is bidirectionally excluded from regional VPC BPA.
  # Resolve an existing exclusion before the final review so the summary can
  # say whether CloudFormation will create it or it is already present.
  resolve_vpc_bpa_exclusion

  # VPC quota check (skip if reusing)
  if [[ -z "${EXISTING_VPC_ID:-}" ]]; then
    check_vpc_quota
  else
    ok "Skipping VPC quota check (reusing existing VPC ${EXISTING_VPC_ID})"
  fi

  # Instance size: offered in this region and within the vCPU quota
  check_instance_capacity

  # Decided again below, once this run's pack and model are known.
  CODEX_REGION=""; CODEX_MODEL_REGION=""
  build_deploy_params

  # Pack-specific parameter collection (after build_deploy_params so we can amend)
  if [[ "${PACK_NAME:-}" == "roundhouse" ]]; then
    if [[ -z "${TELEGRAM_BOT_TOKEN_SECRET:-}" ]]; then
      _RH_BOT_TOKEN="${TELEGRAM_BOT_TOKEN_RAW:-}"
      if [[ -z "$_RH_BOT_TOKEN" ]]; then
        echo ""
        echo -e "  ${BOLD}Roundhouse connects to Telegram.${NC}"
        echo -e "  Create a bot via @BotFather and paste the token below."
        echo ""
        prompt_secret "Telegram bot token" _RH_BOT_TOKEN ""
      fi
      if [[ -z "$_RH_BOT_TOKEN" ]]; then
        fail "Telegram bot token is required for roundhouse pack"
      fi
      # Validate token format
      if [[ ! "$_RH_BOT_TOKEN" =~ ^[0-9]+:[A-Za-z0-9_-]+$ ]]; then
        fail "Invalid Telegram bot token format (expected: 123456:ABC-DEF...)"
      fi
      # Secret name determined now; actual write deferred until after user confirms
      _RH_SECRET_NAME="/lowkey/${ENV_NAME}/telegram-bot-token"
      TELEGRAM_BOT_TOKEN_SECRET="$_RH_SECRET_NAME"
    fi
    if [[ -z "${TELEGRAM_USER:-}" ]]; then
      prompt "Your Telegram username (without @)" TELEGRAM_USER ""
      if [[ -z "${TELEGRAM_USER:-}" ]]; then
        fail "Telegram username is required for roundhouse pack"
      fi
    fi
    # Rebuild params with telegram values now set
    build_deploy_params
  fi

  # Pack-specific: kirocrew Telegram channel setup
  # Prompts the operator for a bot token + numeric user ID, both with retry
  # loops that accept 'skip' or empty input to bail. Values flow to the pack
  # via PACK_CONFIG (bootstrap.sh -> pack_config_get), which then writes:
  #   - bot token  -> ~/.kiro/crew/.env  (as TELEGRAM_BOT_TOKEN=...)
  #   - user ID    -> ~/.kiro/crew/config.json  ('telegram.allowed_user_ids')
  #   - enabled    -> ~/.kiro/crew/config.json  ('telegram.enabled' = true)
  # Both writes are gated on both values being present.
  # Pack-specific: kirocrew code harness (which agent CLI new chats start on),
  # its model access, and the default model of the first agent. None of the
  # three is a secret, so they travel as plain CloudFormation parameters.
  if [[ "${PACK_NAME:-}" == "kirocrew" ]]; then
    collect_kirocrew_harness
    resolve_codex_region
    build_deploy_params
  elif [[ -n "${KIROCREW_HARNESS}${KIROCREW_HARNESS_MODEL}" ]]; then
    fail "--kirocrew-harness* flags only apply to the kirocrew pack (selected: ${PACK_NAME})"
  fi

  KIROCREW_TG_BOT_TOKEN=""
  KIROCREW_TG_BOT_TOKEN_SECRET=""
  KIROCREW_TG_USER_ID=""
  if [[ "${PACK_NAME:-}" == "kirocrew" && "$AUTO_YES" != true ]]; then
    if confirm "Connect KiroCrew to Telegram? (chat with your agent from your phone)" "default_no"; then
      echo ""
      echo -e "  ${BOLD}Two things to get from Telegram before continuing:${NC}"
      echo ""
      echo -e "  1. ${BOLD}Create a bot${NC} — message ${CYAN}@BotFather${NC}, send ${BOLD}/newbot${NC},"
      echo -e "     and follow the prompts. You'll get a token like ${DIM}123456789:AA…${NC}"
      echo ""
      echo -e "  2. ${BOLD}Find your user ID${NC} — message ${CYAN}@userinfobot${NC}; it replies with"
      echo -e "     your number (e.g. ${DIM}123456789${NC}). That's the only account your"
      echo -e "     bot will answer."
      echo ""
      # --- Bot token: required once user opted in ---
      _KC_TG_ATTEMPTS=0
      _KC_TG_MAX=5
      while (( _KC_TG_ATTEMPTS < _KC_TG_MAX )); do
        _KC_TG_ATTEMPTS=$((_KC_TG_ATTEMPTS + 1))
        _KC_TG_INPUT=""
        prompt_secret "Telegram bot token" _KC_TG_INPUT ""
        if [[ "$_KC_TG_INPUT" =~ ^[0-9]+:[A-Za-z0-9_-]+$ ]]; then
          KIROCREW_TG_BOT_TOKEN="$_KC_TG_INPUT"
          break
        fi
        _KC_TG_REMAINING=$((_KC_TG_MAX - _KC_TG_ATTEMPTS))
        if (( _KC_TG_REMAINING > 0 )); then
          if [[ -z "$_KC_TG_INPUT" ]]; then
            warn "Bot token is required and cannot be blank. ${_KC_TG_REMAINING} attempt(s) left."
          else
            warn "Bot token must match format digits:alphanumerics (e.g. 123456789:AA-...). ${_KC_TG_REMAINING} attempt(s) left."
          fi
        else
          warn "Bot token invalid after ${_KC_TG_MAX} attempts. Skipping Telegram setup."
          KIROCREW_TG_BOT_TOKEN=""
        fi
      done

      # --- User ID: required, no skip once bot token is captured ---
      if [[ -n "$KIROCREW_TG_BOT_TOKEN" ]]; then
        _KC_TG_ATTEMPTS=0
        while (( _KC_TG_ATTEMPTS < _KC_TG_MAX )); do
          _KC_TG_ATTEMPTS=$((_KC_TG_ATTEMPTS + 1))
          _KC_TG_INPUT=""
          prompt "Your Telegram user ID (numeric, required)" _KC_TG_INPUT ""
          if [[ "$_KC_TG_INPUT" =~ ^[0-9]{5,15}$ ]]; then
            KIROCREW_TG_USER_ID="$_KC_TG_INPUT"
            break
          fi
          _KC_TG_REMAINING=$((_KC_TG_MAX - _KC_TG_ATTEMPTS))
          if (( _KC_TG_REMAINING > 0 )); then
            if [[ -z "$_KC_TG_INPUT" ]]; then
              warn "User ID is required and cannot be blank. ${_KC_TG_REMAINING} attempt(s) left."
            else
              warn "User ID must be digits only, 5-15 chars. ${_KC_TG_REMAINING} attempt(s) left."
            fi
          else
            warn "User ID invalid after ${_KC_TG_MAX} attempts. Skipping Telegram setup."
            KIROCREW_TG_USER_ID=""
            KIROCREW_TG_BOT_TOKEN=""
          fi
        done
      fi
      unset _KC_TG_ATTEMPTS _KC_TG_MAX _KC_TG_INPUT _KC_TG_REMAINING

      if [[ -n "$KIROCREW_TG_BOT_TOKEN" && -n "$KIROCREW_TG_USER_ID" ]]; then
        # Codex P2 (818c0f8): defer the Secrets Manager write until AFTER
        # show_summary confirms the deploy — same pattern Roundhouse and
        # kiro-cli already use. Here we only stash the token in a shell var
        # and pre-compute the secret name so build_deploy_params can emit
        # the correct CFN parameter value; the actual create-secret /
        # put-secret-value call happens in the post-confirmation block
        # (search for _KC_TG_SECRET_NAME below).
        _KC_TG_SECRET_NAME="/lowkey/${ENV_NAME}/kirocrew-telegram-bot-token"
        KIROCREW_TG_BOT_TOKEN_SECRET="$_KC_TG_SECRET_NAME"
        # NOTE: KIROCREW_TG_BOT_TOKEN stays populated in-memory; it is
        # written to Secrets Manager and cleared only after the operator
        # confirms deployment.
        ok "Telegram setup captured (secret ${KIROCREW_TG_BOT_TOKEN_SECRET} + user ID ${KIROCREW_TG_USER_ID}); token will be stored after you confirm deployment."
        # Rebuild PARAM_VALUES so the KirocrewTg* fields are no longer stale
        # (Codex P1 on 4c9d1fd: build_deploy_params ran before this wizard).
        build_deploy_params
      else
        info "Skipping Telegram setup — you can enable it later by editing ~/.kiro/crew/config.json on the instance."
      fi
    fi
  fi

  # Pack-specific: kiro-cli/kirocrew interactive API key for headless mode
  if [[ "${PACK_NAME:-}" == "kiro-cli" || "${PACK_NAME:-}" == "kirocrew" ]]; then
    if [[ "${PACK_NAME}" == "kirocrew" && -n "${KIROCREW_HARNESS:-}" && "${KIROCREW_HARNESS}" != "kiro-cli" ]]; then
      # Chats run on Claude Code / Codex, so a Kiro API key is optional.
      [[ -n "${KIRO_FROM_SECRET:-}" ]] || info "No Kiro API key asked: chats start on ${KIROCREW_HARNESS}. (Add one later with --kiro-from-secret to also use the Kiro agent.)"
    elif [[ -z "${KIRO_FROM_SECRET:-}" && "$AUTO_YES" != true ]]; then
      echo ""
      echo -e "  ${BOLD}Kiro API key is required for headless (no browser login).${NC}"
      echo -e "  Create one at: ${CYAN}https://app.kiro.dev/settings/api-keys${NC}"
      echo -e "  (Your organization must have API keys enabled.)"
      echo ""
      _KIRO_API_KEY=""
      # Required — no skip. Loop until a valid ksk_... key is entered.
      _KIRO_ATTEMPTS=0
      _KIRO_MAX_ATTEMPTS=5
      while (( _KIRO_ATTEMPTS < _KIRO_MAX_ATTEMPTS )); do
        _KIRO_ATTEMPTS=$((_KIRO_ATTEMPTS + 1))
        _KIRO_INPUT=""
        prompt_secret "Kiro API key (required)" _KIRO_INPUT ""
        if [[ "$_KIRO_INPUT" =~ ^ksk_[A-Za-z0-9]{26,96}$ ]]; then
          _KIRO_API_KEY="$_KIRO_INPUT"
          break
        fi
        _KIRO_REMAINING=$((_KIRO_MAX_ATTEMPTS - _KIRO_ATTEMPTS))
        if (( _KIRO_REMAINING > 0 )); then
          if [[ -z "$_KIRO_INPUT" ]]; then
            warn "API key is required and cannot be blank. ${_KIRO_REMAINING} attempt(s) left."
          else
            warn "API key must start with ksk_ followed by 26-96 alphanumeric chars. ${_KIRO_REMAINING} attempt(s) left."
          fi
        else
          warn "API key invalid after ${_KIRO_MAX_ATTEMPTS} attempts. Skipping — authenticate manually after install."
          _KIRO_API_KEY=""
        fi
      done
      unset _KIRO_INPUT _KIRO_ATTEMPTS _KIRO_MAX_ATTEMPTS _KIRO_REMAINING
      if [[ -n "$_KIRO_API_KEY" ]]; then
        # Secret name determined now; actual write deferred until after user confirms
        _KIRO_SECRET_NAME="/lowkey/${ENV_NAME}/kiro-api-key"
        KIRO_FROM_SECRET="${_KIRO_SECRET_NAME}"
        # Update PARAM_VALUES at the KiroFromSecret index (looked up by name to
        # survive future reordering; hardcoded index bit us when ExistingSubnetId2
        # was inserted and shifted RepoBranch/KiroFromSecret by one).
        _kiro_idx=-1
        for _i in "${!PARAM_CFN_NAMES[@]}"; do
          [[ "${PARAM_CFN_NAMES[$_i]}" == "KiroFromSecret" ]] && { _kiro_idx=$_i; break; }
        done
        if [[ "$_kiro_idx" -ge 0 ]]; then
          PARAM_VALUES[$_kiro_idx]="$KIRO_FROM_SECRET"
        else
          fail "BUG: KiroFromSecret not found in PARAM_CFN_NAMES"
        fi
        ok "API key will be stored in Secrets Manager: ${_KIRO_SECRET_NAME}"
      else
        # Kiro Crew has its own Kiro engine and sign-in; it does not use kiro-cli's.
        info "Skipping API key — authenticate after install with: $([[ "$PACK_NAME" == "kirocrew" ]] && echo "kirocrew kas login" || echo "kiro-cli login --use-device-flow")"
      fi
    fi
  fi

  # Pack-specific: Troika primary + daily-driver selection
  if [[ "${PACK_NAME:-}" == "troika" ]]; then
    # ── Primary (first horse) ────────────────────────────────────────────────
    if [[ -z "${TROIKA_PRIMARY:-}" ]]; then
      if [[ "$AUTO_YES" == true ]]; then
        TROIKA_PRIMARY="openclaw"
        ok "Primary (troika): ${TROIKA_PRIMARY} (default)"
      else
        local _tri_primary_choice
        _gum_or_die _tri_primary_choice $GUM choose \
          --header "Which OpenClaw-family agent is your first horse?" \
          --selected "openclaw" \
          "openclaw" \
          "hermes" || _tri_primary_choice="openclaw"
        TROIKA_PRIMARY="${_tri_primary_choice:-openclaw}"
        ok "Primary: ${TROIKA_PRIMARY}"
      fi
    else
      ok "Primary (troika): ${TROIKA_PRIMARY} (pre-selected)"
    fi

    # ── Daily driver ─────────────────────────────────────────────────────────
    if [[ -z "${TROIKA_DAILY_DRIVER:-}" ]]; then
      if [[ "$AUTO_YES" == true ]]; then
        TROIKA_DAILY_DRIVER="${TROIKA_PRIMARY}"
        ok "Daily driver (troika): ${TROIKA_DAILY_DRIVER} (default = primary)"
      else
        local _tri_dd_choice
        _gum_or_die _tri_dd_choice $GUM choose \
          --header "Which agent auto-launches when you SSM in?" \
          --selected "${TROIKA_PRIMARY}" \
          "${TROIKA_PRIMARY}" \
          "claude-code" \
          "codex-cli" \
          "none" || _tri_dd_choice="${TROIKA_PRIMARY}"
        TROIKA_DAILY_DRIVER="${_tri_dd_choice:-${TROIKA_PRIMARY}}"
        ok "Daily driver: ${TROIKA_DAILY_DRIVER}"
      fi
    else
      ok "Daily driver (troika): ${TROIKA_DAILY_DRIVER} (pre-selected)"
    fi

    # Cross-validate daily-driver vs primary (catches --daily-driver openclaw --primary hermes)
    case "${TROIKA_DAILY_DRIVER}" in
      "${TROIKA_PRIMARY}"|claude-code|codex-cli|none) : ;;
      *)
        fail "--daily-driver '${TROIKA_DAILY_DRIVER}' is not valid when --primary='${TROIKA_PRIMARY}'. Valid: ${TROIKA_PRIMARY} | claude-code | codex-cli | none"
        ;;
    esac

    # Codex model: default if not pre-set
    TROIKA_CODEX_MODEL="${TROIKA_CODEX_MODEL:-openai.gpt-5.5}"

    resolve_codex_region

    # Rebuild params with troika values now set
    build_deploy_params
  fi
  show_summary || {
    # User chose "Change settings" → re-run in advanced mode with current values as preselects
    PRESELECT_PACK="$PACK_NAME"
    PRESELECT_PROFILE="$PROFILE_NAME"
    _PREV_INSTANCE_TYPE="$INSTANCE_TYPE"
    PRESELECT_METHOD=""
    EXISTING_VPC_ID=""
    EXISTING_SUBNET_ID=""
    EXISTING_SUBNET_ID2=""
    STEP_NUM=1
    DEPLOY_METHOD=""; set_total_steps
    run_config_and_review
    return
  }

  # Cognito is provisioned by CloudFormation — no SSM writes needed here.
  # Stack outputs (pool ID, client ID, domain, admin credentials) are
  # displayed to the user after deploy completes.
}

main() {
  install_gum            # must run before anything that uses $GUM
  show_banner
  _telem_install_started 2>/dev/null || true
  if [[ "$TEST_MODE" == "true" ]]; then
    echo ""
    $GUM style --foreground 220 --bold --border rounded --border-foreground 220 \
      --padding "0 2" --margin "0 2" "🧪 TEST MODE — no AWS resources will be created"
    echo ""
    info "This invocation is tagged is_test and excluded from install stats."
    info "Pass --help to see all flags."
    echo ""
    ok "Installer downloaded and parsed successfully."
    ok "Exit code 0."
    exit 0
  fi
  show_welcome
  choose_install_mode    # simple (default) or advanced — needed before preflight
  set_total_steps
  _TELEM_CURRENT_STEP="preflight"
  preflight_checks       # step 1
  maybe_rename_account || true  # account-level, before config wizard
  _TELEM_CURRENT_STEP="config"
  run_config_and_review  # steps 2-4 (config → review)
  _telem_pack_selected 2>/dev/null || true
  _telem_method_selected 2>/dev/null || true

  # KiroCrew Telegram: save bot token to Secrets Manager (deferred until after user confirmation)
  # Codex P2 on 818c0f8: the wizard used to write this before show_summary,
  # which orphaned a secret if the operator cancelled at the summary or
  # chose "Change settings". Matches the Roundhouse + Kiro API-key pattern.
  if [[ -n "${KIROCREW_TG_BOT_TOKEN:-}" && -n "${_KC_TG_SECRET_NAME:-}" ]]; then
    info "Storing KiroCrew Telegram bot token in Secrets Manager: ${_KC_TG_SECRET_NAME}"
    local kc_tg_token_file
    kc_tg_token_file=$(mktemp /tmp/lowkey-kc-tg-token.XXXXXX)
    chmod 600 "$kc_tg_token_file"
    register_secret_tmpfile "$kc_tg_token_file"
    printf '%s' "$KIROCREW_TG_BOT_TOKEN" > "$kc_tg_token_file"
    # Restore if in pending-deletion state (same guard as Roundhouse).
    aws secretsmanager restore-secret --secret-id "$_KC_TG_SECRET_NAME" --region "$DEPLOY_REGION" >/dev/null 2>&1 || true
    local kc_tg_sm_err=""
    if kc_tg_sm_err=$(aws secretsmanager create-secret \
        --name "$_KC_TG_SECRET_NAME" \
        --secret-string "file://${kc_tg_token_file}" \
        --description "KiroCrew Telegram bot token for ${ENV_NAME} (managed by lowkey install.sh)" \
        --tags "Key=loki:managed,Value=true" "Key=loki:pack,Value=kirocrew" "Key=loki:env,Value=${ENV_NAME}" \
        --region "$DEPLOY_REGION" 2>&1); then
      ok "KiroCrew Telegram token saved to Secrets Manager"
    elif kc_tg_sm_err=$(aws secretsmanager put-secret-value \
        --secret-id "$_KC_TG_SECRET_NAME" \
        --secret-string "file://${kc_tg_token_file}" \
        --region "$DEPLOY_REGION" 2>&1); then
      ok "KiroCrew Telegram token updated in Secrets Manager"
    else
      rm -f "$kc_tg_token_file"
      fail "Failed to save KiroCrew Telegram bot token to Secrets Manager: ${kc_tg_sm_err}"
    fi
    rm -f "$kc_tg_token_file"
    # Scrub the plaintext token from installer state — CFN only needs the arn/id.
    KIROCREW_TG_BOT_TOKEN=""
    unset KIROCREW_TG_BOT_TOKEN _KC_TG_SECRET_NAME
  fi

  # Roundhouse: save bot token to Secrets Manager (deferred until after user confirmation)
  if [[ -n "${_RH_BOT_TOKEN:-}" && -n "${_RH_SECRET_NAME:-}" ]]; then
    info "Storing bot token in Secrets Manager: ${_RH_SECRET_NAME}"
    local token_file
    token_file=$(mktemp /tmp/lowkey-rh-token.XXXXXX)
    chmod 600 "$token_file"
    register_secret_tmpfile "$token_file"
    printf '%s' "$_RH_BOT_TOKEN" > "$token_file"
    # Restore if in pending-deletion state
    aws secretsmanager restore-secret --secret-id "$_RH_SECRET_NAME" --region "$DEPLOY_REGION" >/dev/null 2>&1 || true
    local sm_err=""
    if sm_err=$(aws secretsmanager create-secret \
      --name "$_RH_SECRET_NAME" \
      --secret-string "file://${token_file}" \
      --description "Telegram bot token for roundhouse pack (${ENV_NAME})" \
      --region "$DEPLOY_REGION" 2>&1); then
      ok "Token saved to Secrets Manager"
    elif sm_err=$(aws secretsmanager put-secret-value \
      --secret-id "$_RH_SECRET_NAME" \
      --secret-string "file://${token_file}" \
      --region "$DEPLOY_REGION" 2>&1); then
      ok "Token updated in Secrets Manager"
    else
      rm -f "$token_file"
      fail "Failed to save bot token to Secrets Manager: ${sm_err}"
    fi
    rm -f "$token_file"
    unset _RH_BOT_TOKEN
  fi

  # Kiro CLI: save API key to Secrets Manager (deferred until after user confirmation)
  if [[ -n "${_KIRO_API_KEY:-}" && -n "${_KIRO_SECRET_NAME:-}" ]]; then
    info "Storing Kiro API key in Secrets Manager: ${_KIRO_SECRET_NAME}"
    local kiro_key_file
    kiro_key_file=$(mktemp /tmp/lowkey-kiro-key.XXXXXX)
    chmod 600 "$kiro_key_file"
    register_secret_tmpfile "$kiro_key_file"
    printf '%s' "$_KIRO_API_KEY" > "$kiro_key_file"
    # Restore if in pending-deletion state
    aws secretsmanager restore-secret --secret-id "$_KIRO_SECRET_NAME" --region "$DEPLOY_REGION" >/dev/null 2>&1 || true
    local kiro_sm_err=""
    if kiro_sm_err=$(aws secretsmanager create-secret \
      --name "$_KIRO_SECRET_NAME" \
      --secret-string "file://${kiro_key_file}" \
      --description "Kiro CLI API key for headless mode (${ENV_NAME})" \
      --tags Key=loki:managed,Value=true Key=loki:pack,Value=kiro-cli Key=loki:env,Value="${ENV_NAME}" \
      --region "$DEPLOY_REGION" 2>&1); then
      ok "Kiro API key saved to Secrets Manager"
    elif kiro_sm_err=$(aws secretsmanager put-secret-value \
      --secret-id "$_KIRO_SECRET_NAME" \
      --secret-string "file://${kiro_key_file}" \
      --region "$DEPLOY_REGION" 2>&1); then
      ok "Kiro API key updated in Secrets Manager"
    else
      rm -f "$kiro_key_file"
      fail "Failed to save Kiro API key to Secrets Manager: ${kiro_sm_err}"
    fi
    rm -f "$kiro_key_file"
    unset _KIRO_API_KEY
  fi

  # Console deploy exits early (no clone, no bootstrap wait)
  if [[ "$DEPLOY_METHOD" == "$DEPLOY_CFN_CONSOLE" ]]; then
    # P1 #5: Console mode can't build+upload the edge Lambda zip (no local
    # clone, no shell access post-flow). WebUI auth requires CLI deploy.
    if [[ "${WEBUI_AUTH_ENABLED:-false}" == "true" ]]; then
      fail "WebUI authentication is not supported with the CloudFormation Console deploy method. Re-run and choose 'CloudFormation CLI' when prompted, or disable WebUI auth."
    fi
    _TELEM_CURRENT_STEP="deploy_console"
    _telem_deploy_started 2>/dev/null || true
    step "Deploy (Console)"
    deploy_console
    _telem_install_completed 2>/dev/null || true
    exit 0
  fi

  # CLI deploys need the repo
  _TELEM_CURRENT_STEP="deploy"
  _telem_deploy_started 2>/dev/null || true
  step "Deploy"
  prepare_repo
  echo ""

  if [[ "${WEBUI_AUTH_ENABLED:-false}" == "true" && "$PACK_NAME" == "kirocrew" ]]; then
    build_and_upload_edge_lambda
    deploy_edge_stack
    # Edge outputs are required by the main stack parameters; refresh the
    # parallel parameter values after the companion stack completes.
    build_deploy_params
  fi

  case "$DEPLOY_METHOD" in
    "$DEPLOY_CFN_CLI") info "Deploying with CloudFormation..."
       deploy_cfn_stack "deploy/cloudformation/template.yaml" "CAPABILITY_NAMED_IAM" ;;
    *) fail "Invalid choice: $DEPLOY_METHOD" ;;
  esac
  _telem_deploy_completed 2>/dev/null || true

  # Post-deploy: read Cognito outputs from the stack and display admin credentials
  # Wrapped in `|| true` and explicit guards so a transient AWS/jq failure here
  # doesn't abort the installer between stack success and show_complete.
  if [[ "${WEBUI_AUTH_ENABLED:-false}" == "true" ]]; then
    local stack_outputs="" pool_id="" client_id="" domain="" admin_email="" admin_password="" secret_arn="" dashboard_url=""
    stack_outputs=$(aws cloudformation describe-stacks --stack-name "${STACK_NAME}" \
      --region "$DEPLOY_REGION" --output json 2>/dev/null || echo '{}')
    # Printed below, so without control characters, like screen_line.
    stack_outputs=$(printf '%s' "$stack_outputs" | jq -r '.Stacks[0].Outputs // []
      | map(.OutputValue |= gsub("[\\p{Cc}\\p{Cf}\\\\]+"; " "))' 2>/dev/null || echo '[]')
    if [[ -n "$stack_outputs" && "$stack_outputs" != "null" && "$stack_outputs" != "[]" ]]; then
      pool_id=$(printf '%s' "$stack_outputs" | jq -r '.[] | select(.OutputKey=="WebUICognitoPoolId") | .OutputValue' 2>/dev/null || true)
      client_id=$(printf '%s' "$stack_outputs" | jq -r '.[] | select(.OutputKey=="WebUICognitoClientId") | .OutputValue' 2>/dev/null || true)
      domain=$(printf '%s' "$stack_outputs" | jq -r '.[] | select(.OutputKey=="WebUICognitoDomain") | .OutputValue' 2>/dev/null || true)
      admin_email=$(printf '%s' "$stack_outputs" | jq -r '.[] | select(.OutputKey=="WebUIAdminEmailOutput") | .OutputValue' 2>/dev/null || true)
      secret_arn=$(printf '%s' "$stack_outputs" | jq -r '.[] | select(.OutputKey=="WebUIAdminSecretArn") | .OutputValue' 2>/dev/null || true)
      dashboard_url=$(printf '%s' "$stack_outputs" | jq -r '.[] | select(.OutputKey=="KiroCrewDashboardUrl") | .OutputValue' 2>/dev/null || true)
      if [[ -n "$secret_arn" && "$secret_arn" != "null" ]]; then
        admin_password=$(aws secretsmanager get-secret-value --secret-id "$secret_arn" \
          --region "$DEPLOY_REGION" --query SecretString --output text 2>/dev/null \
          | jq -r '.password // empty | gsub("\\p{Cc}"; "")' 2>/dev/null || true)
      fi
      if [[ -n "$admin_email" && "$admin_email" != "null" ]]; then
        echo ""
        $GUM style --border rounded --border-foreground 220 --padding "1 2" --margin "0 2" \
          "⚠  WEBUI ADMIN CREDENTIALS — stored in Secrets Manager" \
          "" \
          "  Dashboard: ${dashboard_url}" \
          "  Login:     ${admin_email}" \
          "  Password:  ${admin_password}" \
          "" \
          "  Pool:      ${pool_id}" \
          "  Client:    ${client_id}" \
          "  Domain:    ${domain}" \
          "" \
          "  Edge Lambda: $(screen_line "$EDGE_LAMBDA_VERSION_ARN")" \
          "  Edge Region: us-east-1" \
          "  Edge Stack:  ${ENV_NAME}-edge-stack" \
          "" \
          "  Secret:    ${secret_arn}" || true
        echo ""
      fi
    fi
  fi

  wait_for_bootstrap   # step 6
  _telem_bootstrap_completed 2>/dev/null || true
  ensure_ssm_session_document
  _TELEM_CURRENT_STEP="complete"
  _telem_install_completed 2>/dev/null || true
  show_complete        # step 7
}

main "$@"
