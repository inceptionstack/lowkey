#!/usr/bin/env bash
# tests/test-installer-headers.sh — the installer's banner line and its
# numbered step headers ("[n/total] name") in install.sh.
#   - the banner shows the version it knows and leaves out a commit or date it
#     does not know (piped from curl there is no clone to read them from)
#   - the total in a step header matches the number of numbered steps on the
#     path taken: advanced 7, simple and -y 6, Console 5
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
INSTALL_SH="${REPO_ROOT}/install.sh"

PASS=0
FAIL=0
pass() { printf '  ✓ %s\n' "$1"; PASS=$((PASS + 1)); }
fail_test() { printf '  ✗ %s\n' "$1"; FAIL=$((FAIL + 1)); }
assert_eq() {
  if [[ "$2" == "$3" ]]; then pass "$1"; else fail_test "$1 (expected: $2, actual: $3)"; fi
}

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# The real functions, with gum and the log stubbed.
{
  cat <<'STUBS'
set -euo pipefail
CYAN=""; BLUE=""; MAGENTA=""; DIM=""; NC=""
GUM=gum_stub
gum_stub() { printf '%s\n' "${@: -1}"; }   # `gum style ... "text"` → text
_ilog() { :; }
info() { :; }
DEPLOY_CFN_CONSOLE=1; DEPLOY_CFN_CLI=2
STEP_NUM=0; TOTAL_STEPS=7; STEP_NAMES=()
INSTALL_MODE=""; DEPLOY_METHOD=""; AUTO_YES=false; SCRIPT_DIR=/nonexistent
STUBS
  sed -n '/^show_banner() {/,/^}/p' "$INSTALL_SH"
  sed -n '/^step() {/,/^}/p' "$INSTALL_SH"
  sed -n '/^substep() {/,/^}/p' "$INSTALL_SH"
  sed -n '/^set_total_steps() {/,/^}/p' "$INSTALL_SH"
} > "${WORK}/functions.sh"

run() { bash -c 'source "$1"; shift; eval "$*"' _ "${WORK}/functions.sh" "$@" 2>&1; }
banner_line() { run "$@" 'show_banner' | grep 'AWS Agent Installer' | sed -E 's/^ +//; s/ +$//'; }

printf '── banner line ──\n'
assert_eq "piped from curl: version only" "AWS Agent Installer  v1.2.3" \
  "$(banner_line 'INSTALLER_VERSION=1.2.3; INSTALLER_COMMIT=dev; INSTALLER_DATE=unknown;')"
assert_eq "commit known, date not" "AWS Agent Installer  v1.2.3  abc1234" \
  "$(banner_line 'INSTALLER_VERSION=1.2.3; INSTALLER_COMMIT=abc1234; INSTALLER_DATE=unknown;')"
assert_eq "commit and date known" "AWS Agent Installer  v1.2.3  abc1234  2026-01-02 03:04" \
  "$(banner_line 'INSTALLER_VERSION=1.2.3; INSTALLER_COMMIT=abc1234; INSTALLER_DATE="2026-01-02 03:04";')"
assert_eq "no network call for the banner" "0" \
  "$(sed -n '/^show_banner() {/,/^}/p' "$INSTALL_SH" | grep -v '^ *#' | grep -cE 'curl|wget|aws ' || true)"

printf '── step totals ──\n'
# headers <setup> <step|substep name>... → the headers printed, one per line
headers() {
  local setup="$1" cmd=""; shift
  local s
  for s in "$@"; do
    case "$s" in
      sub:*) cmd+="substep '${s#sub:}'; " ;;
      *)     cmd+="step '${s}'; " ;;
    esac
  done
  run "$setup" 'set_total_steps;' "$cmd" | grep -v '^$' | tr '\n' ',' | sed 's/,$//'
}

assert_eq "advanced, CloudFormation CLI: 7 of 7" \
  "[1/7] Pre-flight checks,[2/7] Deploy method,[3/7] Configuration,[4/7] Review & confirm,[5/7] Deploy,[6/7] Bootstrap,[7/7] Done!" \
  "$(headers 'INSTALL_MODE=advanced; DEPLOY_METHOD=$DEPLOY_CFN_CLI;' "Pre-flight checks" "Deploy method" "Configuration" "Review & confirm" "Deploy" "Bootstrap" "Done!")"
assert_eq "advanced with sign-in: the two edge headers are not counted" \
  "[4/7] Review & confirm,[5/7] Deploy,WebUI Lambda@Edge,Deploy WebUI Lambda@Edge companion stack,[6/7] Bootstrap,[7/7] Done!" \
  "$(headers 'INSTALL_MODE=advanced; DEPLOY_METHOD=$DEPLOY_CFN_CLI; STEP_NUM=3;' "Review & confirm" "Deploy" "sub:WebUI Lambda@Edge" "sub:Deploy WebUI Lambda@Edge companion stack" "Bootstrap" "Done!")"
assert_eq "simple and -y: 6 of 6" \
  "[1/6] Pre-flight checks,[2/6] Configuration (simple),[3/6] Review & confirm,[4/6] Deploy,[5/6] Bootstrap,[6/6] Done!" \
  "$(headers 'INSTALL_MODE=simple; DEPLOY_METHOD=$DEPLOY_CFN_CLI;' "Pre-flight checks" "Configuration (simple)" "Review & confirm" "Deploy" "Bootstrap" "Done!")"
assert_eq "Console, once the method is chosen: ends at 5 of 5" \
  "[3/5] Configuration,[4/5] Review & confirm,[5/5] Deploy (Console)" \
  "$(headers 'INSTALL_MODE=advanced; DEPLOY_METHOD=$DEPLOY_CFN_CONSOLE; STEP_NUM=2;' "Configuration" "Review & confirm" "Deploy (Console)")"
assert_eq "simple, then 'Change settings': the advanced pass counts to 7" \
  "[2/7] Deploy method,[3/7] Configuration,[4/7] Review & confirm,[5/7] Deploy,[6/7] Bootstrap,[7/7] Done!" \
  "$(headers 'INSTALL_MODE=advanced; DEPLOY_METHOD=""; STEP_NUM=1;' "Deploy method" "Configuration" "Review & confirm" "Deploy" "Bootstrap" "Done!")"

printf '── the installer still has exactly the steps the totals assume ──\n'
# A new numbered step must come with a new total (set_total_steps).
assert_eq "numbered steps in install.sh" \
  "Bootstrap,Configuration,Configuration (simple),Deploy,Deploy (Console),Deploy method,Done!,Pre-flight checks,Review & confirm" \
  "$(grep -oE '^ +step "[^"]+"' "$INSTALL_SH" | sed -E 's/^ +step "//; s/"$//' | sort | tr '\n' ',' | sed 's/,$//')"
assert_eq "edge headers are unnumbered" "2" "$(grep -cE '^ +substep "(WebUI Lambda@Edge|Deploy WebUI Lambda@Edge companion stack)"' "$INSTALL_SH")"
assert_eq "total is set once the mode is known, before the first header" "1" \
  "$(sed -n '/^main() {/,/^}/p' "$INSTALL_SH" | grep -A1 '^  choose_install_mode' | grep -c '^  set_total_steps$')"
assert_eq "total is set again once the deploy method is known" "1" \
  "$(sed -n '/^choose_deploy_method() {/,/^}/p' "$INSTALL_SH" | grep -c '^  set_total_steps$')"

printf '\nPassed: %d  Failed: %d\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
