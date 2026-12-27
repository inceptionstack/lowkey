#!/usr/bin/env bash
# packs/kirocrew/test.sh — offline tests for kirocrew pack
# Validates manifest structure, install.sh syntax, arg parser, feature signals,
# Phase 1 + Phase 2 coverage, shell profile, systemd unit, and registry consistency.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="${SCRIPT_DIR}"
REPO_DIR="$(cd "${PACK_DIR}/../.." && pwd)"

passed=0
failed=0
pass() { printf "  \033[0;32m✓\033[0m %s\n" "$1"; passed=$((passed+1)); }
fail() { printf "  \033[0;31m✗\033[0m %s\n" "$1"; failed=$((failed+1)); }
header() { printf "\n\033[1;36m── %s ──\033[0m\n" "$1"; }

# ── manifest.yaml ────────────────────────────────────────────────────────────
header "manifest.yaml"
MANIFEST="${PACK_DIR}/manifest.yaml"

if [[ -f "${MANIFEST}" ]]; then
  pass "manifest.yaml exists"
else
  fail "manifest.yaml missing"; exit 1
fi

if python3 -c "import yaml; yaml.safe_load(open('${MANIFEST}'))" 2>/dev/null; then
  pass "manifest.yaml is valid YAML"
else
  fail "manifest.yaml is invalid YAML"
fi

for key in name version type description deps requirements params health_check provides; do
  if python3 -c "import yaml; d=yaml.safe_load(open('${MANIFEST}')); exit(0 if '$key' in d else 1)" 2>/dev/null; then
    pass "manifest has '$key' key"
  else
    fail "manifest missing '$key' key"
  fi
done

if python3 -c "
import yaml
d = yaml.safe_load(open('${MANIFEST}'))
assert d['name'] == 'kirocrew', f\"name is {d['name']}\"
" 2>/dev/null; then
  pass "manifest name is kirocrew"
else
  fail "manifest name != kirocrew"
fi

if python3 -c "
import yaml
d = yaml.safe_load(open('${MANIFEST}'))
assert d.get('deps', []) == [], 'deps should be []'
" 2>/dev/null; then
  pass "manifest deps is empty (no kiro-cli dep)"
else
  fail "manifest deps should be empty"
fi

if python3 -c "
import yaml
d = yaml.safe_load(open('${MANIFEST}'))
names = [p['name'] for p in d.get('params', [])]
assert 'from-secret' in names, f\"missing from-secret param (got {names})\"
" 2>/dev/null; then
  pass "manifest has 'from-secret' param"
else
  fail "manifest missing 'from-secret' param"
fi

if python3 -c "
import yaml
d = yaml.safe_load(open('${MANIFEST}'))
names = [p['name'] for p in d.get('params', [])]
assert 'channel' in names, f\"missing channel param\"
" 2>/dev/null; then
  pass "manifest has 'channel' param"
else
  fail "manifest missing 'channel' param"
fi

if python3 -c "
import yaml
d = yaml.safe_load(open('${MANIFEST}'))
names = [p['name'] for p in d.get('params', [])]
assert 'extras' in names
assert 'start-gateway' in names
assert 'gateway-port' in names
assert 'kirocrew-home' in names
" 2>/dev/null; then
  pass "manifest has all Phase 2 params (extras, start-gateway, gateway-port, kirocrew-home)"
else
  fail "manifest missing Phase 2 params"
fi

if python3 -c "
import yaml
d = yaml.safe_load(open('${MANIFEST}'))
for p in d.get('params', []):
    assert 'default' in p, f\"param {p.get('name','?')} missing default\"
" 2>/dev/null; then
  pass "all params have defaults"
else
  fail "some params missing default"
fi

if python3 -c "
import yaml
d = yaml.safe_load(open('${MANIFEST}'))
for p in d.get('params', []):
    if p['name'] == 'start-gateway':
        assert p['default'] == 'true', f\"start-gateway default is {p['default']}\"
" 2>/dev/null; then
  pass "start-gateway defaults to 'true'"
else
  fail "start-gateway default is not 'true'"
fi

if python3 -c "
import yaml
d = yaml.safe_load(open('${MANIFEST}'))
cmds = d.get('provides', {}).get('commands', [])
assert 'kirocrew' in cmds and 'kiro-cli' not in cmds
" 2>/dev/null; then
  pass "provides kirocrew, and no kiro-cli (the pack does not install it)"
else
  fail "provides.commands must have kirocrew and not kiro-cli"
fi

if python3 -c "
import yaml
d = yaml.safe_load(open('${MANIFEST}'))
svcs = d.get('provides', {}).get('services', [])
assert 'kirocrew-gateway' in svcs
" 2>/dev/null; then
  pass "provides services include kirocrew-gateway"
else
  fail "provides.services missing kirocrew-gateway"
fi

# ── install.sh ───────────────────────────────────────────────────────────────
header "install.sh"
INSTALL="${PACK_DIR}/install.sh"

if [[ -f "${INSTALL}" ]]; then
  pass "install.sh exists"
else
  fail "install.sh missing"; exit 1
fi

if [[ -x "${INSTALL}" ]]; then
  pass "install.sh is executable"
else
  fail "install.sh is NOT executable"
fi

if bash -n "${INSTALL}" 2>/dev/null; then
  pass "install.sh bash syntax OK"
else
  fail "install.sh has bash syntax errors"
fi

if grep -q "set -euo pipefail" "${INSTALL}"; then
  pass "install.sh uses set -euo pipefail"
else
  fail "install.sh missing set -euo pipefail"
fi

if grep -q 'source "${SCRIPT_DIR}/../common.sh"' "${INSTALL}"; then
  pass "install.sh sources common.sh"
else
  fail "install.sh does not source common.sh"
fi

if grep -q 'write_done_marker' "${INSTALL}"; then
  pass "install.sh calls write_done_marker"
else
  fail "install.sh does not call write_done_marker"
fi

if bash "${INSTALL}" --help >/dev/null 2>&1; then
  pass "install.sh --help exits 0"
else
  fail "install.sh --help does not exit 0"
fi

# ── overnight update off, engine in place, before any gateway start ─────────
header "before the first gateway start"

line_of() { grep -nE "$1" "${INSTALL}" | head -1 | cut -d: -f1; }
FIRST_GATEWAY_LINE="$(line_of 'kirocrew gateway( --|[[:space:]]*&)')"
for want in 'kirocrew config set --local overnight_update false' 'kirocrew kas install 2>&1'; do
  got="$(line_of "${want}")"
  if [[ -n "${got}" && -n "${FIRST_GATEWAY_LINE}" && "${got}" -lt "${FIRST_GATEWAY_LINE}" ]]; then
    pass "'${want% 2>&1}' runs before the first gateway start"
  else
    fail "'${want}' must run before the first gateway start (line='${got}', gateway line='${FIRST_GATEWAY_LINE}')"
  fi
done

# Step 10b, run with a stub: a box from an older pack has auto_update in
# config.local.json. It goes, everything else stays, and only `kirocrew config
# set` writes the file (Kiro Crew holds an edit made by another program).
STEP10B="$(sed -n '/^# ── Step 10b:/,/^# ── Step 11:/p' "${INSTALL}" | sed '$d')"
OT="$(mktemp -d)"
overnight_unit() {
  ( set -euo pipefail
    HOME="${OT}"; KIROCREW_HOME="${OT}/crew"
    step() { :; }; ok() { :; }; warn() { echo "WARN $*"; }
    kirocrew() {
      echo "$*" | sed 's|--file .*|--file FILE|' >> "${OT}/calls"
      [[ -z "${REFUSE:-}" ]] || return 1
      [[ -z "${OLD_CREW:-}" || "$*" != *overnight_update* ]] || return 1
      [[ "$*" != *--file* ]] || cat "${!#}" > "${OT}/loaded.json"
    }
    : > "${OT}/calls"; eval "${STEP10B}" ) && cat "${OT}/calls"
}
if [[ -n "${STEP10B}" && "$(overnight_unit)" == "config set --local overnight_update false" ]]; then
  pass "fresh box: overnight_update=false is the only setting written"
else
  fail "fresh box, step 10b: $(overnight_unit)"
fi
echo '{"auto_update":false,"agent":{"sandbox":"off"}}' > "${OT}/crew/config.local.json"
overnight_unit > "${OT}/out"
if grep -qx 'config set --local --file FILE' "${OT}/out" \
   && [[ "$(jq -c . "${OT}/loaded.json")" == '{"agent":{"sandbox":"off"}}' ]] \
   && [[ "$(cat "${OT}/crew/config.local.json")" == '{"auto_update":false,"agent":{"sandbox":"off"}}' ]]; then
  pass "older box: the retired auto_update goes, other settings stay, no direct edit"
else
  fail "older box, step 10b: $(cat "${OT}/out") / $(cat "${OT}/loaded.json" 2>/dev/null)"
fi
if REFUSE=1 overnight_unit > "${OT}/out" && [[ "$(grep -c '^WARN' "${OT}/out")" == 1 ]]; then
  pass "Kiro Crew refuses the save (an edit is held): warned, install goes on"
else
  fail "refused save, step 10b: $(cat "${OT}/out")"
fi
rm -f "${OT}/loaded.json"; OLD_CREW=1 overnight_unit > "${OT}/out"
if [[ "$(tail -1 "${OT}/out")" == "config set --local auto_update false" && ! -e "${OT}/loaded.json" ]]; then
  pass "older version pinned with --kirocrew-version: auto_update stays off, not removed"
else
  fail "older pinned version, step 10b: $(cat "${OT}/out")"
fi

# Step 10a: no engine, no Kiro chats. The default harness stops the install.
STEP10A="$(sed -n '/^# ── Step 10a:/,/^# ── Step 10b:/p' "${INSTALL}" | sed '$d')"
engine_unit() {  # HARNESS RC
  ( set -euo pipefail; HARNESS="$1"; rc="$2"
    step() { :; }; log() { :; }; ok() { echo OK; }; warn() { echo WARN; }; fail() { echo FAIL; exit 1; }
    kirocrew() { [[ "$*" == "kas install" ]] || return 9; return "${rc}"; }
    eval "${STEP10A}" ) || true
}
if [[ "$(engine_unit kiro-cli 0),$(engine_unit kiro-cli 1),$(engine_unit codex-cli 1)" == "OK,FAIL,WARN" ]]; then
  pass "Kiro engine missing: the default harness stops the install, another harness warns"
else
  fail "step 10a: $(engine_unit kiro-cli 0),$(engine_unit kiro-cli 1),$(engine_unit codex-cli 1)"
fi

# kirocrew_python and the extras step, with a venv under another name (a box
# that updated itself) and with the /bin/sh first line pip writes for a path
# with a space.
VT="${OT}/crew-venv-9.9.9"; mkdir -p "${VT}/bin" "${OT}/b" "${OT}/sp ace/bin"
printf '#!/bin/sh\n' > "${VT}/bin/python3"; cp "${VT}/bin/python3" "${OT}/sp ace/bin/python3"
printf '#!/bin/sh\necho "$*" >> "%s/pip"\n' "${OT}" > "${VT}/bin/pip"
printf '#!%s/bin/python3\n' "${VT}" > "${VT}/bin/kirocrew"; printf '#!/bin/sh\n' > "${OT}/sp ace/bin/kirocrew"
chmod +x "${VT}/bin/"* "${OT}/sp ace/bin/"*
py_of() { ln -sfn "$1" "${OT}/b/kirocrew"; ( PATH="${OT}/b:/usr/bin:/bin"; source "${PACK_DIR}/options.sh"; kirocrew_python ); }
if [[ "$(py_of "${OT}/sp ace/bin/kirocrew")" == "${OT}/sp ace/bin/python3" && "$(py_of "${VT}/bin/kirocrew")" == "${VT}/bin/python3" ]]; then
  pass "kirocrew_python finds the venv's Python, also with a space in the path"
else
  fail "kirocrew_python: $(py_of "${OT}/sp ace/bin/kirocrew") / $(py_of "${VT}/bin/kirocrew")"
fi
STEP11="$(sed -n '/^# ── Step 11:/,/^# ── Step 12:/p' "${INSTALL}" | sed '$d')"
( set -euo pipefail; PATH="${OT}/b:/usr/bin:/bin"; EXTRAS=aws; source "${PACK_DIR}/options.sh"
  step() { :; }; ok() { :; }; warn() { :; }; log() { :; }; eval "${STEP11}" ) || true
if grep -q 'install .*boto3' "${OT}/pip" 2>/dev/null; then
  pass "extras go into the venv the kirocrew command runs from (crew-venv-<version> after a self-update)"
else
  fail "extras were not installed into ${VT}"
fi
rm -rf "${OT}"

# ── version pin consistency ──────────────────────────────────────────────────
# options.sh is where the version is set; manifest.yaml repeats it. A stale copy
# misleads operators into passing a channel/version pair that was never
# published (403 install).
header "version pin consistency"

PIN_MANIFEST="$(python3 -c "
import yaml
d = yaml.safe_load(open('${MANIFEST}'))
print(next(p['default'] for p in d.get('params', []) if p['name'] == 'kirocrew-version'))
" 2>/dev/null || true)"

PIN_CODE="$(sed -n 's/^KIROCREW_VERSION_DEFAULT="\([^"]*\)"$/\1/p' "${PACK_DIR}/options.sh" | head -1)"

PIN_HELP="$(bash "${INSTALL}" --help 2>/dev/null \
  | sed -n 's/.*--kirocrew-version .*\[default: \([^]]*\)\].*/\1/p' | head -1)"

if [[ -n "${PIN_MANIFEST}" && -n "${PIN_CODE}" && -n "${PIN_HELP}" ]]; then
  pass "pinned version is discoverable in manifest, code, and help"
else
  fail "could not extract pin (manifest='${PIN_MANIFEST}' code='${PIN_CODE}' help='${PIN_HELP}')"
fi

if [[ "${PIN_MANIFEST}" == "${PIN_CODE}" && "${PIN_CODE}" == "${PIN_HELP}" ]]; then
  pass "pin agrees across manifest, code fallback, and help (${PIN_CODE})"
else
  fail "pin disagrees: manifest='${PIN_MANIFEST}' code='${PIN_CODE}' help='${PIN_HELP}'"
fi

# No other copy: a version number beside the name Kiro Crew, anywhere in the
# pack or the docs, is the pin or it is stale. "0.17" and "0.17+" say since when
# something holds and are not copies.
STALE="$(grep -rnoiE '(kiro ?crew|kirocrew-version|default: )[^0-9]{0,14}[0-9]+\.[0-9]+\.[0-9]+' \
    "${PACK_DIR}" "${REPO_DIR}/docs" "${REPO_DIR}/README.md" --include='*.sh' --include='*.yaml' --include='*.md' --include='*.mdx' --exclude=test.sh \
  | grep -iE 'kiro ?crew' | grep -vF "${PIN_CODE}" | grep -v '/webui-auth-edge/\|gh.sh' || true)"
if [[ -z "${STALE}" ]]; then
  pass "no other KiroCrew version is written down in the pack or the docs"
else
  fail "stale KiroCrew version: ${STALE}"
fi

# ── arg parser exit codes ────────────────────────────────────────────────────
header "arg parser exit codes"

run_ec() { ( bash "${INSTALL}" "$@" >/dev/null 2>&1 ); echo $?; }

ec=$(run_ec --bogus)
[[ "$ec" == "2" ]] && pass "--bogus → exit 2" || fail "--bogus exit $ec (want 2)"

ec=$(run_ec --kiro-api-key)
[[ "$ec" == "2" ]] && pass "--kiro-api-key (no value) → exit 2" || fail "--kiro-api-key no-value exit $ec (want 2)"

ec=$(run_ec some_positional)
[[ "$ec" == "2" ]] && pass "positional arg → exit 2" || fail "positional exit $ec (want 2)"

ec=$(run_ec --kiro-api-key --from-secret foo)
[[ "$ec" == "2" ]] && pass "--kiro-api-key with flag-like value → exit 2" || fail "flag-like --kiro-api-key exit $ec"

ec=$(run_ec --model)
[[ "$ec" == "2" ]] && pass "--model (no value) → exit 2" || fail "--model no-value exit $ec (want 2)"

# CRITICAL: --model must be ACCEPTED (bootstrap passes it to all packs)
ec=$(run_ec --model kiro-cloud --help)
[[ "$ec" == "0" ]] && pass "--model kiro-cloud accepted (not rejected)" || fail "--model kiro-cloud rejected (exit $ec, want 0)"

ec=$(run_ec --region --something)
[[ "$ec" == "2" ]] && pass "--region with flag-like value → exit 2" || fail "flag-like --region exit $ec"

ec=$(run_ec --from-secret --bogus)
[[ "$ec" == "2" ]] && pass "--from-secret with flag-like value → exit 2" || fail "flag-like --from-secret exit $ec"

ec=$(run_ec --channel)
[[ "$ec" == "2" ]] && pass "--channel (no value) → exit 2" || fail "--channel no-value exit $ec (want 2)"

ec=$(run_ec --channel invalid)
[[ "$ec" == "2" ]] && pass "--channel invalid → exit 2" || fail "--channel invalid exit $ec (want 2)"

ec=$(run_ec --channel stable --help)
[[ "$ec" == "0" ]] && pass "--channel stable accepted" || fail "--channel stable rejected (exit $ec)"

ec=$(run_ec --channel nightly --help)
[[ "$ec" == "0" ]] && pass "--channel nightly accepted" || fail "--channel nightly rejected (exit $ec)"

ec=$(run_ec --channel insider --help)
[[ "$ec" == "0" ]] && pass "--channel insider accepted" || fail "--channel insider rejected (exit $ec)"

ec=$(run_ec --gateway-port abc)
[[ "$ec" == "2" ]] && pass "--gateway-port abc → exit 2" || fail "--gateway-port abc exit $ec (want 2)"

ec=$(run_ec --start-gateway maybe)
[[ "$ec" == "2" ]] && pass "--start-gateway maybe → exit 2" || fail "--start-gateway maybe exit $ec (want 2)"

# ── Phase 1 feature signals ─────────────────────────────────────────────────
header "Phase 1 feature signals"

if grep -q "KIRO_API_KEY" "${INSTALL}"; then
  pass "install.sh references KIRO_API_KEY (headless mode)"
else
  fail "install.sh missing KIRO_API_KEY"
fi

if grep -q '\-\-from\-secret' "${INSTALL}"; then
  pass "install.sh supports --from-secret"
else
  fail "install.sh missing --from-secret"
fi

# (The one line that may name the old sign-in is the one that replaces it.)
if ! grep -hE 'kiro_cli_install|kiro-cli login --|cli\.kiro\.dev' "${INSTALL}" "${PACK_DIR}/resources/shell-profile.sh" | grep -qv '^sed -i '; then
  pass "the pack neither installs Kiro CLI nor sends anyone to its sign-in"
else
  fail "the pack still installs Kiro CLI or names its sign-in (Kiro Crew 0.17 uses neither)"
fi

if grep -q 'umask 077' "${INSTALL}"; then
  pass "install.sh uses umask 077 for env file"
else
  fail "install.sh missing umask 077"
fi

if grep -q 'chmod 600' "${INSTALL}"; then
  pass "install.sh chmod 600 on env file"
else
  fail "install.sh missing chmod 600"
fi

if grep -q 'install_aws_mcp_proxy' "${INSTALL}"; then
  pass "install.sh calls install_aws_mcp_proxy"
else
  fail "install.sh missing install_aws_mcp_proxy"
fi

if grep -q 'ensure_skills_clone' "${INSTALL}"; then
  pass "install.sh calls ensure_skills_clone"
else
  fail "install.sh missing ensure_skills_clone"
fi

# ── Phase 2 feature signals ─────────────────────────────────────────────────
header "Phase 2 feature signals"

if grep -q "download.crew.kiro.dev/cli.sh" "${INSTALL}"; then
  pass "install.sh references KiroCrew installer URL"
else
  fail "install.sh missing KiroCrew installer URL"
fi

if grep -q '\-\-channel' "${INSTALL}"; then
  pass "install.sh supports --channel"
else
  fail "install.sh missing --channel"
fi

if grep -q 'python3.12' "${INSTALL}" && grep -q 'Python ≥3.12' "${INSTALL}"; then
  pass "install.sh checks Python ≥3.12 candidates"
else
  fail "install.sh missing Python ≥3.12 check"
fi

if grep -q 'kirocrew doctor' "${INSTALL}"; then
  pass "install.sh runs kirocrew doctor"
else
  fail "install.sh missing kirocrew doctor"
fi

if grep -q '\-t 0\|isatty\|TTY' "${INSTALL}"; then
  pass "install.sh has TTY guard for kirocrew setup"
else
  fail "install.sh missing TTY guard for setup"
fi

if grep -q 'pipx' "${INSTALL}"; then
  pass "install.sh handles pipx"
else
  fail "install.sh missing pipx handling"
fi

if grep -q 'kirocrew-gateway.service' "${INSTALL}"; then
  pass "install.sh references systemd service"
else
  fail "install.sh missing systemd service reference"
fi

if grep -q 'firewall-cmd' "${INSTALL}"; then
  pass "install.sh opens firewall port"
else
  fail "install.sh missing firewall-cmd"
fi

if grep -q 'Preload\|preload\|embedding.*model\|model.*download' "${INSTALL}"; then
  pass "install.sh has embedding model preload"
else
  fail "install.sh missing embedding model preload"
fi

# A box from before 0.17 has the old alias in .bashrc.
BT="$(mktemp -d)"; printf 'alias kiro-login="kiro-cli login --use-device-flow"\nalias mine="x"\n' > "${BT}/.bashrc"
( HOME="${BT}"; eval "$(grep '^sed -i .*kiro-login' "${INSTALL}")" )
if [[ "$(cat "${BT}/.bashrc")" == $'alias kiro-login="kirocrew kas login"\nalias mine="x"' ]]; then
  pass "re-run on an older box: kiro-login in .bashrc opens Kiro Crew's sign-in, other lines stay"
else
  fail "kiro-login in .bashrc: $(cat "${BT}/.bashrc")"
fi
rm -rf "${BT}"

# playwright-cli ignores these keys outside "browser", and then wants Chrome,
# which is not on the box.
if [[ "$(jq -c '[.browser.browserName, .browser.launchOptions.args]' "${PACK_DIR}/resources/playwright-cli.config.json")" == '["chromium",["--no-sandbox"]]' ]]; then
  pass "Playwright config: browser settings sit under \"browser\""
else
  fail "playwright-cli.config.json: browser settings must sit under \"browser\""
fi

# The login link is for a person at the terminal, not for a log.
NOTICE_STEP="$(sed -n '/^# Generate a dashboard login token/,/^# ── Remember what this run used/p' "${INSTALL}")"
notice_out="$( ( set -euo pipefail
  START_GATEWAY=true KIROCREW_HOST=h GATEWAY_PORT=5476 HARNESS=claude-code HARNESS_ACCESS=bedrock PACK_ARG_API_KEY=""
  kirocrew() { echo made-up-token; }; gh() { :; }; eval "${NOTICE_STEP}" ) | cat)"
if [[ "${notice_out}" == *"run on this machine: kirocrew token"* && "${notice_out}" != *"token="* && "${notice_out}" != *made-up-token* ]]; then
  pass "output is not a terminal: no login link is made or printed"
else
  fail "login link printed without a terminal, or the notice is gone: ${notice_out}"
fi

# ── shell-profile.sh ─────────────────────────────────────────────────────────
header "resources/shell-profile.sh"
PROFILE="${PACK_DIR}/resources/shell-profile.sh"

if [[ -f "${PROFILE}" ]]; then
  pass "shell-profile.sh exists"
else
  fail "shell-profile.sh missing"
fi

# Must NOT contain a KIRO_API_KEY assignment (world-readable in /etc/profile.d)
if grep -qE '^[^#]*KIRO_API_KEY=[^}]' "${PROFILE}" 2>/dev/null; then
  fail "shell-profile.sh contains a KIRO_API_KEY assignment (leaks to world-readable)"
else
  pass "shell-profile.sh does not write KIRO_API_KEY (stays secret-free)"
fi

if grep -q 'kirocrew' "${PROFILE}"; then
  pass "shell-profile.sh references kirocrew command"
else
  fail "shell-profile.sh missing kirocrew reference"
fi

# Verify profile is installed with unique name (not kiro-cli.sh)
if grep -q 'kirocrew.sh' "${INSTALL}"; then
  pass "install.sh installs profile as kirocrew.sh (no collision)"
else
  fail "install.sh does not use unique profile filename"
fi

# ── systemd unit ─────────────────────────────────────────────────────────────
header "resources/kirocrew-gateway.service"
UNIT="${PACK_DIR}/resources/kirocrew-gateway.service"

if [[ -f "${UNIT}" ]]; then
  pass "kirocrew-gateway.service exists"
else
  fail "kirocrew-gateway.service missing"
fi

if grep -q '__PORT__' "${UNIT}"; then
  pass "unit has __PORT__ placeholder"
else
  fail "unit missing __PORT__ placeholder"
fi

if grep -q '__HOME__' "${UNIT}"; then
  pass "unit has __HOME__ placeholder"
else
  fail "unit missing __HOME__ placeholder"
fi

if grep -q '__BINPATH__' "${UNIT}"; then
  pass "unit has __BINPATH__ placeholder"
else
  fail "unit missing __BINPATH__ placeholder"
fi

if grep -q 'User=ec2-user' "${UNIT}"; then
  pass "unit runs as ec2-user"
else
  fail "unit not running as ec2-user"
fi

# The template carries the flag; install.sh takes it out for the builder
# profile only (proved below, "gateway unit by profile").
if [[ "$(grep -c '^NoNewPrivileges=true$' "${UNIT}")" == "1" ]]; then
  pass "unit template has NoNewPrivileges hardening (kept for every profile but builder)"
else
  fail "unit template missing NoNewPrivileges=true"
fi

# KiroCrew 0.7+ issues owner login tokens only to callers in the gateway's
# mount namespace; any of these directives gives the gateway a private one and
# makes host-side `kirocrew token` fail with HTTP 403.
NS_DIRECTIVES='^(ProtectSystem|ProtectHome|ReadWritePaths|ReadOnlyPaths|InaccessiblePaths|PrivateTmp|PrivateDevices|PrivateMounts|BindPaths|BindReadOnlyPaths|TemporaryFileSystem|ProtectKernelTunables|ProtectKernelModules|ProtectControlGroups|PrivateUsers)='
NS_HITS="$(cat "${UNIT}" "${PACK_DIR}"/resources/kirocrew-gateway.service.d/*.conf 2>/dev/null | grep -E "${NS_DIRECTIVES}" || true)"
if [[ -z "${NS_HITS}" ]]; then
  pass "unit + drop-ins create no private mount namespace (kirocrew token works from the host)"
else
  fail "unit or drop-in creates a private mount namespace: ${NS_HITS//$'\n'/ }"
fi

if grep -Fxq 'Alias=kirocrew.service' "${UNIT}"; then
  pass "unit exposes canonical kirocrew.service alias for service-aware restart"
else
  fail "unit missing kirocrew.service alias; kirocrew restart would bypass systemd"
fi

# ── GitHub CLI (gh.sh) ───────────────────────────────────────────────────────
header "GitHub CLI (gh.sh)"
GH_SH="${PACK_DIR}/gh.sh"
GT="$(mktemp -d)"

if bash -n "${GH_SH}" 2>/dev/null; then pass "gh.sh passes bash -n"; else fail "gh.sh has syntax errors"; fi

if grep -q 'source "${SCRIPT_DIR}/gh.sh"' "${INSTALL}" && grep -q '^step "Installing GitHub CLI (gh)"' "${INSTALL}"; then
  pass "install.sh sources gh.sh and has a GitHub CLI step"
else
  fail "install.sh does not source gh.sh or has no GitHub CLI step"
fi

# gh is optional: a failed install warns and the pack goes on.
if grep -qE '^kirocrew_gh_install \|\| warn ' "${INSTALL}"; then
  pass "a failed gh install is a warning, not a pack failure"
else
  fail "install.sh must run 'kirocrew_gh_install || warn ...'"
fi

if grep -q 'Next step: gh auth login' "${INSTALL}"; then
  pass "post-install notice names 'gh auth login' as the next step"
else
  fail "post-install notice does not name 'gh auth login'"
fi

if python3 -c "
import yaml
d = yaml.safe_load(open('${MANIFEST}'))
assert 'gh' in d.get('provides', {}).get('commands', [])
" 2>/dev/null; then
  pass "manifest provides the gh command"
else
  fail "manifest provides.commands missing gh"
fi

# Official source, pinned version, pinned sha256 for both CPU architectures.
if ( source "${GH_SH}"
     [[ "${KIROCREW_GH_VERSION}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] &&
     [[ "${KIROCREW_GH_SHA256_ARM64}" =~ ^[0-9a-f]{64}$ ]] &&
     [[ "${KIROCREW_GH_SHA256_AMD64}" =~ ^[0-9a-f]{64}$ ]] &&
     [[ "${KIROCREW_GH_SHA256_ARM64}" != "${KIROCREW_GH_SHA256_AMD64}" ]] ); then
  pass "gh version and both sha256 sums are pinned"
else
  fail "gh.sh must pin a version and a 64-hex sha256 per architecture"
fi

# Install only: nothing in gh.sh signs in, stores a token or touches git credentials.
if grep -vE '^\s*#' "${GH_SH}" | grep -qE 'gh auth|GH_TOKEN|GITHUB_TOKEN|credential|git config'; then
  fail "gh.sh must not sign in, store a token or configure git credentials"
else
  pass "gh.sh does not sign in, store a token or configure git credentials"
fi

# A fake release: one tarball per architecture, each holding a 'gh' that
# prints a version line.
for a in arm64 amd64; do
  mkdir -p "${GT}/rel/gh_9.9.9_linux_${a}/bin"
  printf '#!/bin/sh\necho "gh version 9.9.9 (fake %s)"\n' "$a" > "${GT}/rel/gh_9.9.9_linux_${a}/bin/gh"
  chmod +x "${GT}/rel/gh_9.9.9_linux_${a}/bin/gh"
  tar -czf "${GT}/rel/gh_9.9.9_linux_${a}.tar.gz" -C "${GT}/rel" "gh_9.9.9_linux_${a}"
done
mkdir -p "${GT}/bin"

# gh_unit — run kirocrew_gh_install with gh.sh sourced and outside commands
# stubbed. curl calls and ok/warn lines are recorded in ${GT}/calls.
#   GH_UNAME=<machine>  CPU that uname -m reports        (default aarch64)
#   GH_CURL_FAIL=1      the download fails
#   GH_NO_SUDO=1        sudo is refused
#   GH_BAD_SUM=1        the pinned sha256 does not match the download
#   GH_PRESENT=1        a gh is already on PATH
gh_unit() {
  rm -rf "${GT}/home" "${GT}/root" "${GT}/calls" "${GT}/bin/gh"
  mkdir -p "${GT}/home" "${GT}/root"; : > "${GT}/calls"
  if [[ "${GH_PRESENT:-}" == "1" ]]; then
    printf '#!/bin/sh\necho "gh version 1.2.3 (already here)"\n' > "${GT}/bin/gh"; chmod +x "${GT}/bin/gh"
  fi
  ( set -euo pipefail
    export HOME="${GT}/home"
    ok() { echo "ok: $*" >> "${GT}/calls"; }
    warn() { echo "warn: $*" >> "${GT}/calls"; }
    log() { :; }
    source "${GH_SH}"
    KIROCREW_GH_VERSION="9.9.9"
    KIROCREW_GH_SHA256_ARM64="$(sha256sum "${GT}/rel/gh_9.9.9_linux_arm64.tar.gz" | cut -d' ' -f1)"
    KIROCREW_GH_SHA256_AMD64="$(sha256sum "${GT}/rel/gh_9.9.9_linux_amd64.tar.gz" | cut -d' ' -f1)"
    if [[ "${GH_BAD_SUM:-}" == "1" ]]; then
      KIROCREW_GH_SHA256_ARM64="${KIROCREW_GH_SHA256_AMD64}"
    fi
    KIROCREW_GH_BIN="${GT}/root/gh"
    uname() { echo "${GH_UNAME:-aarch64}"; }
    sudo() { if [[ "${GH_NO_SUDO:-}" == "1" ]]; then return 1; fi; shift; "$@"; }   # drops -n
    curl() {
      local out="" url=""
      while [[ $# -gt 0 ]]; do
        case "$1" in
          -o) out="$2"; shift 2 ;;
          http*) url="$1"; shift ;;
          *) shift ;;
        esac
      done
      echo "curl ${url}" >> "${GT}/calls"
      if [[ "${GH_CURL_FAIL:-}" == "1" ]]; then return 22; fi
      cp "${GT}/rel/${url##*/}" "${out}"
    }
    # Only the test's own gh counts as "already on PATH", not one this machine has.
    command() {
      if [[ "${1:-}" == "-v" && "${2:-}" == "gh" ]]; then [[ -x "${GT}/bin/gh" ]]; return; fi
      builtin command "$@"
    }
    gh() { "${GT}/bin/gh" "$@"; }
    kirocrew_gh_install
  )
}

# Fresh box, arm64: downloads the official arm64 tarball and installs it.
if gh_unit && [[ -x "${GT}/root/gh" ]] \
   && grep -qx 'curl https://github.com/cli/cli/releases/download/v9.9.9/gh_9.9.9_linux_arm64.tar.gz' "${GT}/calls" \
   && "${GT}/root/gh" --version | grep -q 'fake arm64'; then
  pass "fresh arm64 box: gh comes from the official release URL and is installed"
else
  fail "fresh arm64 box: gh was not installed from the official release URL: $(cat "${GT}/calls")"
fi

# x86_64 picks the amd64 tarball.
if GH_UNAME=x86_64 gh_unit && "${GT}/root/gh" --version | grep -q 'fake amd64' \
   && grep -q 'gh_9.9.9_linux_amd64.tar.gz' "${GT}/calls"; then
  pass "x86_64 box: the amd64 tarball is installed"
else
  fail "x86_64 box: wrong or no tarball: $(cat "${GT}/calls")"
fi

# Unknown CPU: refused with a warning, nothing downloaded.
if ! GH_UNAME=riscv64 gh_unit && ! grep -q '^curl' "${GT}/calls" && [[ ! -e "${GT}/root/gh" ]]; then
  pass "unsupported CPU: nothing is downloaded or installed"
else
  fail "unsupported CPU was not refused: $(cat "${GT}/calls")"
fi

# No sudo: falls back to the user's own bin.
if GH_NO_SUDO=1 gh_unit && [[ -x "${GT}/home/.local/bin/gh" && ! -e "${GT}/root/gh" ]]; then
  pass "no sudo: gh is installed to ~/.local/bin"
else
  fail "no sudo: gh was not installed to ~/.local/bin: $(cat "${GT}/calls")"
fi

# Wrong checksum: refused, nothing installed.
if ! GH_BAD_SUM=1 gh_unit && [[ ! -e "${GT}/root/gh" && ! -e "${GT}/home/.local/bin/gh" ]] \
   && grep -q 'warn: .*sha256' "${GT}/calls"; then
  pass "sha256 mismatch: gh is not installed"
else
  fail "sha256 mismatch did not stop the install: $(cat "${GT}/calls")"
fi

# Download fails (no route to GitHub): non-zero with a warning, nothing installed.
if ! GH_CURL_FAIL=1 gh_unit && [[ ! -e "${GT}/root/gh" ]] && grep -q 'warn: .*download failed' "${GT}/calls"; then
  pass "download failure: returns non-zero with a warning, nothing installed"
else
  fail "download failure was not reported: $(cat "${GT}/calls")"
fi

# gh already present (a second run, or a box that came with gh): no download.
if GH_PRESENT=1 gh_unit && ! grep -q '^curl' "${GT}/calls" && [[ ! -e "${GT}/root/gh" ]] \
   && grep -q 'ok: .*already present: gh version 1.2.3' "${GT}/calls"; then
  pass "gh already present: nothing is downloaded or replaced"
else
  fail "gh already present but the installer acted: $(cat "${GT}/calls")"
fi
rm -rf "${GT}"

# ── Code harness choice (harness.sh) ─────────────────────────────────────────
header "code harness choice"

HARNESS_SH="${PACK_DIR}/harness.sh"
WIZARD="${REPO_DIR}/install.sh"
BEDROCK_CFG="${REPO_DIR}/packs/codex-cli/resources/bedrock-config.py"
HT="$(mktemp -d)"
trap 'rm -rf "${HT}"' EXIT

if bash -n "${HARNESS_SH}" 2>/dev/null; then pass "harness.sh passes bash -n"; else fail "harness.sh has syntax errors"; fi

KIROCREW_CLAUDE_ACP_VERSION="$(sed -n 's/^KIROCREW_CLAUDE_ACP_VERSION="\(.*\)"$/\1/p' "${HARNESS_SH}")"
KIROCREW_CODEX_ACP_VERSION="$(sed -n 's/^KIROCREW_CODEX_ACP_VERSION="\(.*\)"$/\1/p' "${HARNESS_SH}")"

# Manifest declares the three params, all defaulting to "" (= not chosen).
if python3 -c "
import yaml
d = yaml.safe_load(open('${MANIFEST}'))
p = {x['name']: x.get('default') for x in d['params']}
for k in ('harness', 'harness-access', 'harness-model'):
    assert p.get(k) == '', (k, p.get(k))
" 2>/dev/null; then
  pass "manifest declares harness, harness-access, harness-model (default empty)"
else
  fail "manifest must declare harness, harness-access, harness-model with default \"\""
fi

# Bad values are refused (exit 2) before anything is installed.
ec=$(run_ec --harness bogus)
[[ "$ec" == "2" ]] && pass "--harness bogus → exit 2" || fail "--harness bogus exit $ec (want 2)"
ec=$(run_ec --harness)
[[ "$ec" == "2" ]] && pass "--harness (no value) → exit 2" || fail "--harness no-value exit $ec (want 2)"
ec=$(run_ec --harness claude-code --harness-access apikey)
[[ "$ec" == "2" ]] && pass "--harness-access apikey → exit 2" || fail "--harness-access apikey exit $ec (want 2)"
ec=$(run_ec --harness claude-code --harness-model 'bad model')
[[ "$ec" == "2" ]] && pass "--harness-model with a space → exit 2" || fail "--harness-model with space exit $ec (want 2)"
ec=$(run_ec --harness claude-code --harness-model 'a;b')
[[ "$ec" == "2" ]] && pass "--harness-model with shell characters → exit 2" || fail "--harness-model shell chars exit $ec (want 2)"
ec=$(run_ec --harness codex-cli --harness-model gpt-5.4)
[[ "$ec" == "2" ]] && pass "codex-cli on bedrock with an OpenAI id → exit 2" || fail "codex bedrock + OpenAI id exit $ec (want 2)"
ec=$(run_ec --harness codex-cli --harness-access login --harness-model openai.gpt-5.5)
[[ "$ec" == "2" ]] && pass "codex-cli on login with a Bedrock id → exit 2" || fail "codex login + Bedrock id exit $ec (want 2)"
err="$( (bash "${INSTALL}" --harness bogus 2>&1 >/dev/null) || true)"
if [[ "${err}" == *"kiro-cli claude-code codex-cli"* && "${err}" == *"bogus"* ]]; then
  pass "bad --harness error names the valid values and the bad one"
else
  fail "bad --harness error is not clear: ${err}"
fi
# A bad value from the pack config (CloudFormation path) is refused the same way.
echo '{"harness":"bogus"}' > "${HT}/bad-config.json"
ec=$( (PACK_CONFIG="${HT}/bad-config.json" bash "${INSTALL}" >/dev/null 2>&1); echo $? )
[[ "$ec" == "2" ]] && pass "bad harness from PACK_CONFIG → exit 2" || fail "bad harness from PACK_CONFIG exit $ec (want 2)"

# Every valid value is accepted by the parser.
for h in kiro-cli claude-code codex-cli; do
  ec=$(run_ec --harness "$h" --help)
  [[ "$ec" == "0" ]] && pass "--harness $h accepted" || fail "--harness $h rejected (exit $ec)"
done
for a in bedrock login; do
  ec=$(run_ec --harness claude-code --harness-access "$a" --help)
  [[ "$ec" == "0" ]] && pass "--harness-access $a accepted" || fail "--harness-access $a rejected (exit $ec)"
done
ec=$(run_ec --harness claude-code --harness-model 'us.anthropic.claude-sonnet-5-5[1m]' --help)
[[ "$ec" == "0" ]] && pass "--harness-model with a Bedrock profile id accepted" || fail "valid --harness-model rejected (exit $ec)"

# harness_unit SCRIPT — run SCRIPT with harness.sh sourced and every outside
# command stubbed. Calls are recorded in ${HT}/calls; HOME is a temp dir.
harness_unit() {
  rm -rf "${HT}/home" "${HT}/calls"; mkdir -p "${HT}/home"; : > "${HT}/calls"
  ( set -euo pipefail
    export HOME="${HT}/home" CALLS="${HT}/calls" PACKS_DIR_REAL="${REPO_DIR}/packs"
    ok() { :; }; warn() { :; }; step() { :; }
    fail() { echo "FAIL: $*" >> "${CALLS}"; exit 1; }
    require_cmd() { :; }
    kirocrew() { echo "kirocrew $*" >> "${CALLS}"; }
    source "${HARNESS_SH}"
    # Outside commands the installer runs: record instead of running.
    bash() { echo "bash ${1#"${PACKS_DIR_REAL}/"} ${*:2}" >> "${CALLS}"; }
    python3() { echo "python3 ${1#"${PACKS_DIR_REAL}/"} ${*:2}" >> "${CALLS}"; mkdir -p "${HOME}/.codex"; : > "${HOME}/.codex/config.toml"; }
    codex_region_check() { echo "codex-check $*" >> "${CALLS}"; }
    kirocrew_harness_npm_global() { echo "npm-global $*" >> "${CALLS}"; }
    kirocrew_harness_link_bin() { echo "link $*" >> "${CALLS}"; }
    npm() { echo "${HOME}/npm"; }
    claude() { echo "${CLAUDE_STUB_VERSION:-2.1.332} (Claude Code)"; }
    eval "$1"
  )
}
calls_has() { grep -qxF -- "$1" "${HT}/calls"; }
calls_dump() { tr '\n' ';' < "${HT}/calls"; }

# The harness step of install.sh, run for real below with stubs around it.
STEP14B="$(sed -n '/^# ── Step 14b:/,/^# ── Step 15:/p' "${INSTALL}" | sed '$d')"
if [[ -n "${STEP14B}" ]]; then pass "install.sh has the harness step (14b)"; else fail "install.sh harness step (14b) not found"; fi

# Default path: nothing chosen → the harness step makes no call at all.
harness_unit '
  kirocrew_harness_install() { echo "install $*" >> "${CALLS}"; }
  KIROCREW_HOME="${HOME}/crew"; HARNESS=kiro-cli; HARNESS_ACCESS=""; HARNESS_MODEL=""; PACK_ARG_HARNESS=""; REGION=us-east-1
  '"${STEP14B}"
if [[ ! -s "${HT}/calls" && ! -e "${HT}/home/crew" ]]; then
  pass "nothing chosen: harness step runs no command and writes no file (kiro-cli path unchanged)"
else
  fail "nothing chosen: harness step did something: $(calls_dump)"
fi

# kiro-cli asked for by name on a fresh box: still no config change.
harness_unit '
  KIROCREW_HOME="${HOME}/crew"; HARNESS=kiro-cli; HARNESS_ACCESS=""; HARNESS_MODEL=""; PACK_ARG_HARNESS="kiro-cli"; REGION=us-east-1
  '"${STEP14B}"
if [[ ! -s "${HT}/calls" ]]; then pass "--harness kiro-cli on a fresh box changes no Kiro Crew config"; else fail "--harness kiro-cli made calls: $(calls_dump)"; fi

# Claude Code on Bedrock.
harness_unit '
  KIROCREW_HOME="${HOME}/crew"; HARNESS=claude-code; HARNESS_ACCESS=bedrock; HARNESS_MODEL=us.anthropic.claude-sonnet-5-5; PACK_ARG_HARNESS=claude-code; REGION=us-west-2
  '"${STEP14B}"
if calls_has "bash claude-code/install.sh --region us-west-2 --access bedrock --tool-approvals ask --model us.anthropic.claude-sonnet-5-5" \
   && calls_has "npm-global @agentclientprotocol/claude-agent-acp@${KIROCREW_CLAUDE_ACP_VERSION}" \
   && calls_has "link claude-agent-acp" \
   && calls_has "kirocrew config set agent.acp_backend claude" \
   && calls_has "kirocrew config set agent.model us.anthropic.claude-sonnet-5-5" \
   && [[ "$(cat "${HT}/home/crew/.lowkey-harness" 2>/dev/null)" == "claude-code" ]]; then
  pass "claude-code: runs the claude-code pack, installs the adapter, sets backend=claude and the model"
else
  fail "claude-code harness calls wrong: $(calls_dump)"
fi
if [[ ! -e "${HT}/home/crew/config.local.json" ]]; then pass "claude-code: Kiro Crew sandbox setting untouched"; else fail "claude-code must not write config.local.json"; fi

# A Claude Code older than the default models accept stops the install.
harness_unit '
  CLAUDE_STUB_VERSION=2.1.197
  KIROCREW_HOME="${HOME}/crew"; HARNESS=claude-code; HARNESS_ACCESS=bedrock; HARNESS_MODEL=us.anthropic.claude-sonnet-5-5; PACK_ARG_HARNESS=claude-code; REGION=us-west-2
  '"${STEP14B}" || true
if grep -q "^FAIL: Claude Code 2.1.197 is older than 2.1.280" "${HT}/calls" && ! grep -q "agent.acp_backend" "${HT}/calls"; then
  pass "claude-code: a Claude Code below 2.1.280 fails the install before Kiro Crew is pointed at it"
else
  fail "claude-code: an old Claude Code was not refused: $(calls_dump)"
fi
vge() { ( source "${HARNESS_SH}"; kirocrew_harness_version_ge "$1" "$2" ) && echo yes || echo no; }
if [[ "$(vge 2.1.280 2.1.280)$(vge 2.1.332 2.1.280)$(vge 2.2.0 2.1.280)$(vge 2.1.279 2.1.280)$(vge 2.1.99 2.1.280)$(vge 0 2.1.280)" == "yesyesyesnonono" ]]; then
  pass "version check: 2.1.280 and newer pass, older and unknown fail"
else
  fail "version check is wrong"
fi
PIN="$(sed -n 's/^CLAUDE_CODE_VERSION_DEFAULT="\(.*\)"$/\1/p' "${REPO_DIR}/packs/claude-code/install.sh")"
if [[ -n "${PIN}" && "$(vge "${PIN}" "$( (source "${HARNESS_SH}"; echo "${KIROCREW_CLAUDE_CODE_MIN_VERSION}") )")" == "yes" ]]; then
  pass "claude-code pack pins Claude Code ${PIN}, new enough for the default models"
else
  fail "claude-code pack pin '${PIN}' is older than the default models accept"
fi

# Claude Code with login: no model forced on the sibling pack, no credentials.
harness_unit '
  KIROCREW_HOME="${HOME}/crew"; HARNESS=claude-code; HARNESS_ACCESS=login; HARNESS_MODEL=""; PACK_ARG_HARNESS=claude-code; REGION=us-east-1
  '"${STEP14B}"
if calls_has "bash claude-code/install.sh --region us-east-1 --access login --tool-approvals ask" \
   && calls_has "kirocrew config set agent.acp_backend claude" \
   && ! grep -q "agent.model" "${HT}/calls"; then
  pass "claude-code + login: pack run with --access login, agent.model left to the harness"
else
  fail "claude-code + login calls wrong: $(calls_dump)"
fi

# Codex on Bedrock.
harness_unit '
  KIROCREW_HOME="${HOME}/crew"; HARNESS=codex-cli; HARNESS_ACCESS=bedrock; HARNESS_MODEL=openai.gpt-5.5; PACK_ARG_HARNESS=codex-cli; REGION=us-west-2; CODEX_REGION=us-east-2
  '"${STEP14B}"
if calls_has "bash codex-cli/install.sh --region us-west-2 --model openai.gpt-5.5" && calls_has "codex-check us-east-2" \
   && calls_has "python3 codex-cli/resources/bedrock-config.py ${HT}/home/.codex/config.toml openai.gpt-5.5 --owner kirocrew --region us-east-2" \
   && calls_has "npm-global @agentclientprotocol/codex-acp@${KIROCREW_CODEX_ACP_VERSION}" \
   && calls_has "link codex" && calls_has "link codex-acp" \
   && calls_has "kirocrew config set agent.acp_backend codex" \
   && calls_has "kirocrew config set agent.model openai.gpt-5.5"; then
  pass "codex-cli: runs the codex-cli pack, points it at Bedrock, installs the adapter, sets backend=codex and the model"
else
  fail "codex-cli harness calls wrong: $(calls_dump)"
fi
if calls_has 'kirocrew config set --local agent.harness_sandbox {"codex":"auto"}' && ! grep -q "agent.sandbox " "${HT}/calls"; then
  pass "codex-cli: sandbox floor set for Codex only, through kirocrew config set (agent.sandbox untouched)"
else
  fail "codex-cli must set agent.harness_sandbox with kirocrew config set --local: $(calls_dump)"
fi
if grep -A1 -F 'agent.harness_sandbox {"codex":"auto"}' "${HT}/calls" | grep -qF 'kirocrew config set --local agent.codex_external_sandbox true'; then
  pass "codex-cli: Codex's own second sandbox is off, set after Kiro Crew's floor"
else
  fail "codex-cli must set agent.codex_external_sandbox right after the floor: $(calls_dump)"
fi
if [[ "$(printf '2.17.0\n%s\n' "${KIROCREW_CODEX_ACP_VERSION}" | sort -V | head -1)" == "2.17.0" ]]; then
  pass "codex-acp ${KIROCREW_CODEX_ACP_VERSION} has the external-sandbox mode (2.17.0 or newer)"
else
  fail "codex-acp ${KIROCREW_CODEX_ACP_VERSION} is older than 2.17.0: Codex commands fail on the first try"
fi
mode="$(stat -c '%a' "${HT}/home/.codex/config.toml" 2>/dev/null || stat -f '%Lp' "${HT}/home/.codex/config.toml" 2>/dev/null)"
[[ "${mode}" == "600" ]] && pass "codex-cli: ~/.codex/config.toml is 600" || fail "codex config.toml mode is ${mode} (want 600)"

# Codex with login: Bedrock is not configured.
harness_unit '
  KIROCREW_HOME="${HOME}/crew"; HARNESS=codex-cli; HARNESS_ACCESS=login; HARNESS_MODEL=gpt-5.4; PACK_ARG_HARNESS=codex-cli; REGION=us-east-1
  '"${STEP14B}"
if calls_has "bash codex-cli/install.sh --region us-east-1 --model gpt-5.4" \
   && calls_has "python3 codex-cli/resources/bedrock-config.py ${HT}/home/.codex/config.toml --remove --owner kirocrew" \
   && calls_has "kirocrew config set agent.model gpt-5.4"; then
  pass "codex-cli + login: no Bedrock provider written, an earlier one removed"
else
  fail "codex-cli + login calls wrong: $(calls_dump)"
fi

# The harness step itself no longer undoes a harness when none is named: a
# bare re-run reaches it with HARNESS already filled from the box (see the
# "re-run keeps the box's options" tests below).
harness_unit '
  KIROCREW_HOME="${HOME}/crew"; mkdir -p "${KIROCREW_HOME}"; echo claude-code > "${KIROCREW_HOME}/.lowkey-harness"
  HARNESS=kiro-cli; HARNESS_ACCESS=""; HARNESS_MODEL=""; PACK_ARG_HARNESS=""; REGION=us-east-1
  '"${STEP14B}"
if [[ ! -s "${HT}/calls" && "$(cat "${HT}/home/crew/.lowkey-harness" 2>/dev/null)" == "claude-code" ]]; then
  pass "harness step with no harness named: nothing is switched back, marker kept"
else
  fail "harness step switched a box back without being asked: $(calls_dump)"
fi

# --harness kiro-cli, by name, on a box the pack moved to Claude Code → back to Kiro CLI.
harness_unit '
  KIROCREW_HOME="${HOME}/crew"; mkdir -p "${KIROCREW_HOME}"; echo claude-code > "${KIROCREW_HOME}/.lowkey-harness"
  HARNESS=kiro-cli; HARNESS_ACCESS=""; HARNESS_MODEL=""; PACK_ARG_HARNESS="kiro-cli"; REGION=us-east-1
  '"${STEP14B}"
if calls_has "kirocrew config set agent.acp_backend " && calls_has "kirocrew config set agent.model auto" \
   && [[ ! -e "${HT}/home/crew/.lowkey-harness" ]]; then
  pass "--harness kiro-cli on a box this pack moved: back to Kiro CLI, marker removed"
else
  fail "switch back to kiro-cli wrong: $(calls_dump)"
fi

# Codex -> Claude Code with login (no model): the Codex model id does not stay behind.
harness_unit '
  KIROCREW_HOME="${HOME}/crew"; mkdir -p "${KIROCREW_HOME}"; echo codex-cli > "${KIROCREW_HOME}/.lowkey-harness"
  kirocrew_harness_apply_config "${KIROCREW_HOME}" claude-code ""'
if calls_has "kirocrew config set agent.model auto" && calls_has "kirocrew config set agent.acp_backend claude"; then
  pass "switching harness with no model resets agent.model to auto"
else
  fail "stale agent.model left after a harness switch: $(calls_dump)"
fi

# Re-run with the same harness is idempotent (same calls, marker kept).
harness_unit '
  KIROCREW_HOME="${HOME}/crew"
  kirocrew_harness_apply_config "${KIROCREW_HOME}" claude-code us.anthropic.claude-sonnet-5-5
  kirocrew_harness_apply_config "${KIROCREW_HOME}" claude-code us.anthropic.claude-sonnet-5-5'
if [[ "$(grep -c 'agent.acp_backend claude' "${HT}/calls")" == "2" && "$(cat "${HT}/home/crew/.lowkey-harness" 2>/dev/null)" == "claude-code" ]]; then
  pass "re-run with the same harness sets the same values again"
else
  fail "re-run with same harness wrong: $(calls_dump)"
fi

# A floor already set for another harness is kept.
harness_unit '
  mkdir -p "${HOME}/crew"; echo "{\"agent\":{\"harness_sandbox\":{\"claude\":\"strict\"}}}" > "${HOME}/crew/config.local.json"
  kirocrew_harness_sandbox_floor "${HOME}/crew"'
if calls_has 'kirocrew config set --local agent.harness_sandbox {"claude":"strict","codex":"auto"}'; then
  pass "Codex sandbox floor keeps floors set for other harnesses"
else
  fail "Codex sandbox floor dropped other floors: $(calls_dump)"
fi
# An owner's "false" is kept, in either file.
for f in config.json config.local.json; do
  harness_unit '
    mkdir -p "${HOME}/crew"; echo "{\"agent\":{\"codex_external_sandbox\":false}}" > "${HOME}/crew/'"${f}"'"
    kirocrew_harness_codex_one_sandbox "${HOME}/crew"'
  if calls_has 'agent.codex_external_sandbox'; then
    fail "codex_external_sandbox=false in ${f} was overwritten: $(calls_dump)"
  else
    pass "codex_external_sandbox=false in ${f} is kept"
  fi
done
# A Kiro Crew that does not know the option must not stop the install.
harness_unit '
  kirocrew() { return 1; }
  kirocrew_harness_codex_one_sandbox "${HOME}/crew"; echo went-on >> "${HT}/calls"'
if calls_has "went-on"; then
  pass "an older Kiro Crew without codex_external_sandbox: the install goes on"
else
  fail "an older Kiro Crew without codex_external_sandbox stops the install"
fi

# ── A re-run keeps what the box was installed with (options.sh) ──────────────
# deploy/bootstrap.sh deletes the pack config after the first install. A pack
# run again by hand used to see no harness and no region, move a Claude Code
# or Codex box back to Kiro CLI and point it at us-east-1.
header "re-run keeps the box's options"

OPTIONS_SH="${PACK_DIR}/options.sh"
if bash -n "${OPTIONS_SH}" 2>/dev/null; then pass "options.sh passes bash -n"; else fail "options.sh has syntax errors"; fi
HARNESS_PICK="$(sed -n '/^# Code harness: refuse a bad value/,/^# Warn about argv-leak/p' "${INSTALL}" | sed '$d')"
STEP14C="$(sed -n '/^# ── Remember what this run used/,/^# ── Done/p' "${INSTALL}" | sed '$d')"
STEP16="$(sed -n '/^# ── Step 16:/,/^# ── Shell profile/p' "${INSTALL}" | sed '$d')"
if [[ -n "${STEP16}" ]]; then pass "install.sh has the systemd service step (16)"; else fail "install.sh systemd service step (16) not found"; fi
if [[ -n "${HARNESS_PICK}" && -n "${STEP14C}" ]]; then
  pass "install.sh has the harness pick and the remember step"
else
  fail "install.sh harness pick or remember step not found"
fi
save_line="$(grep -n '^kirocrew_options_save ' "${INSTALL}" | head -1 | cut -d: -f1)"
last_fail="$(grep -n 'fail "' "${INSTALL}" | tail -1 | cut -d: -f1)"
if [[ -n "${save_line}" && "${save_line}" -gt "${last_fail:-0}" ]]; then
  pass "options are remembered last: an install that fails part-way is not remembered"
else
  fail "kirocrew_options_save (line ${save_line:-none}) must come after the last step that can fail (line ${last_fail:-none})"
fi
if grep -q '^kirocrew_options_resolve$' "${INSTALL}" \
   && ! grep -qE 'pack_config_get (region|harness|harness-access|harness-model) "[^"]' "${INSTALL}"; then
  pass "install.sh resolves options not given on the run (no default taken straight from the pack config)"
else
  fail "install.sh must call kirocrew_options_resolve and read region/harness with an empty default"
fi

# One box: its HOME lives from run to run. box_run 'OPTIONS' is one pack run:
# OPTIONS sets what the run was given (PACK_ARG_*, as PACK_CONFIG and the
# command line do), then the real resolve, harness pick, harness step, service
# step and remember step of install.sh run with every outside command stubbed.
# The unit file the service step installs lands in ${BOX_UNIT}.
RT="$(mktemp -d)"
trap 'rm -rf "${HT}" "${RT}"' EXIT
OPTS_FILE="${RT}/home/.lowkey/packs/kirocrew/install-options.json"
BOX_UNIT="${RT}/home/installed-kirocrew-gateway.service"
box_new() { rm -rf "${RT}/home" "${RT}/etc"; mkdir -p "${RT}/home" "${RT}/etc"; }
box_run() {
  : > "${RT}/calls"
  ( set -euo pipefail
    export HOME="${RT}/home" CALLS="${RT}/calls" BOX_ETC="${RT}/etc" PACK_DIR_REAL="${PACK_DIR}"
    unset PACK_CONFIG KIROCREW_HOME
    source "${REPO_DIR}/packs/common.sh"; source "${HARNESS_SH}"; source "${OPTIONS_SH}"
    ok() { :; }; warn() { :; }; log() { :; }; step() { :; }
    fail() { echo "FAIL: $*" >> "${CALLS}"; exit 1; }
    # Kiro Crew: remembers agent.model, records every other call.
    kirocrew() {
      if [[ "$*" == "config get agent.model" ]]; then cat "${HOME}/crew-model" 2>/dev/null || echo auto; return 0; fi
      if [[ "$*" == "config get agent.acp_backend" ]]; then cat "${HOME}/crew-backend" 2>/dev/null || true; return 0; fi
      echo "kirocrew $*" >> "${CALLS}"
      if [[ "${1:-} ${2:-} ${3:-}" == "config set agent.model" ]]; then echo "$4" > "${HOME}/crew-model"; fi
      if [[ "${1:-} ${2:-} ${3:-}" == "config set agent.acp_backend" ]]; then echo "${4:-kas}" > "${HOME}/crew-backend"; fi
    }
    kirocrew_harness_install() { echo "install $*" >> "${CALLS}"; }
    eval "real_$(declare -f kirocrew_region_in_effect)"
    kirocrew_region_in_effect() { real_kirocrew_region_in_effect "${BOX_ETC}/loki-aws.sh" "${HOME}/.kiro/settings/mcp.json"; }
    PACK_ARG_REGION=""; PACK_ARG_FROM_SECRET=""; PACK_ARG_API_KEY=""; PACK_ARG_CHANNEL=""
    PACK_ARG_KIROCREW_VERSION=""; PACK_ARG_EXTRAS=""; PACK_ARG_GATEWAY_PORT=""; PACK_ARG_START_GATEWAY=""
    PACK_ARG_KIROCREW_HOME=""; PACK_ARG_PROFILE=""; PACK_ARG_TG_BOT_TOKEN=""; PACK_ARG_TG_USER_ID=""
    PACK_ARG_HARNESS=""; PACK_ARG_HARNESS_ACCESS=""; PACK_ARG_HARNESS_MODEL=""; PACK_ARG_CODEX_REGION=""
    codex_machine_region() { echo "${BOX_REGION:-us-east-1}"; }
    eval "$1"
    kirocrew_options_resolve
    REGION="${PACK_ARG_REGION}"
    eval "${HARNESS_PICK}"
    eval "${STEP14B}"
    # Service step: sudo, systemctl and sleep stubbed; the unit lands in BOX_UNIT.
    # test, grep, cmp and cp on the installed unit act on BOX_UNIT; the rest is a no-op.
    sudo() {
      local a=() x
      for x in "$@"; do [[ "${x}" != "/etc/systemd/system/kirocrew-gateway.service" ]] || x="${BOX_UNIT}"; a+=("${x}"); done
      case "$1" in
        test|grep|cmp) "${a[@]}" ;;
        cp) [[ "${a[2]}" != "${BOX_UNIT}" ]] || cp "${a[1]}" "${BOX_UNIT}" ;;
      esac
    }
    log() { [[ "$1" != *"unit file changed"* ]] || echo "restart-hint" >> "${CALLS}"; }
    systemctl() { :; }; sleep() { :; }
    export BOX_UNIT="${HOME}/installed-kirocrew-gateway.service"
    START_GATEWAY=true; GATEWAY_PORT=5476; KIROCREW_REPLACED=false; SCRIPT_DIR="${PACK_DIR_REAL}"
    eval "${STEP16}"
    # A run that dies after the service step: nothing is remembered.
    [[ -z "${DIE_BEFORE_REMEMBER:-}" ]] || exit 0
    eval "${STEP14C}"
    [[ -z "${CODEX_REGION:-}" ]] || echo "codex-region-used ${CODEX_REGION}" >> "${CALLS}"
    echo "result harness=${HARNESS} access=${HARNESS_ACCESS} model=${HARNESS_MODEL} region=${REGION} kept=[${KIROCREW_OPTIONS_KEPT}]" >> "${CALLS}"
  )
}
box_has() { grep -qxF -- "$1" "${RT}/calls"; }
box_dump() { tr '\n' ';' < "${RT}/calls"; }
box_marker() { cat "${RT}/home/.kiro/crew/.lowkey-harness" 2>/dev/null || echo none; }

# Claude Code box (non-default model, region other than us-east-1), then a bare re-run.
box_new
box_run 'PACK_ARG_HARNESS=claude-code; PACK_ARG_HARNESS_MODEL=us.anthropic.claude-opus-5-5; PACK_ARG_REGION=us-west-2; PACK_ARG_PROFILE=personal_assistant'
box_run ''
if box_has "install claude-code bedrock us.anthropic.claude-opus-5-5 us-west-2" \
   && box_has "kirocrew config set agent.acp_backend claude" \
   && box_has "kirocrew config set agent.model us.anthropic.claude-opus-5-5" \
   && ! box_has "kirocrew config set agent.acp_backend " && ! box_has "kirocrew config set agent.model auto" \
   && [[ "$(box_marker)" == "claude-code" ]]; then
  pass "bare re-run on a Claude Code box: still Claude Code, same access, model and region"
else
  fail "bare re-run on a Claude Code box changed it: $(box_dump)"
fi
if box_has "result harness=claude-code access=bedrock model=us.anthropic.claude-opus-5-5 region=us-west-2 kept=[region=us-west-2 profile=personal_assistant harness=claude-code harness-access=bedrock harness-model=us.anthropic.claude-opus-5-5]"; then
  pass "bare re-run names what it kept from the box (region, profile, harness, access, model)"
else
  fail "bare re-run did not report what it kept: $(box_dump)"
fi
before="$(cat "${OPTS_FILE}")"; box_run ''
if [[ "$(cat "${OPTS_FILE}")" == "${before}" ]] && box_has "install claude-code bedrock us.anthropic.claude-opus-5-5 us-west-2"; then
  pass "a second bare re-run changes nothing either (remembered options identical)"
else
  fail "second bare re-run drifted: $(cat "${OPTS_FILE}") / $(box_dump)"
fi

# The remembered-options file: private, and no secret in it.
mode_f="$(stat -c '%a' "${OPTS_FILE}" 2>/dev/null || stat -f '%Lp' "${OPTS_FILE}" 2>/dev/null)"
mode_d="$(stat -c '%a' "$(dirname "${OPTS_FILE}")" 2>/dev/null || stat -f '%Lp' "$(dirname "${OPTS_FILE}")" 2>/dev/null)"
if [[ "${mode_f}" == "600" && "${mode_d}" == "700" && "$(stat -c '%U' "${OPTS_FILE}" 2>/dev/null || stat -f '%Su' "${OPTS_FILE}")" == "$(id -un)" ]]; then
  pass "remembered options: file 600 in a 700 directory, owned by the user the pack runs as"
else
  fail "remembered options file mode ${mode_f}, directory ${mode_d} (want 600, 700)"
fi
box_new
box_run 'PACK_ARG_HARNESS=claude-code; PACK_ARG_API_KEY=ksk_TESTSECRETVALUE; PACK_ARG_TG_BOT_TOKEN=123456:TESTBOTTOKEN; PACK_ARG_TG_USER_ID=424242; PACK_ARG_PROFILE=builder'
if ! grep -q 'TESTSECRETVALUE\|TESTBOTTOKEN\|424242' "${OPTS_FILE}" \
   && python3 -c "
import json, sys
d = json.load(open(sys.argv[1]))
allowed = {'region', 'profile', 'harness', 'harness-access', 'harness-model', 'from-secret',
           'channel', 'kirocrew-version', 'extras', 'gateway-port', 'start-gateway', 'kirocrew-home'}
assert set(d) <= allowed, set(d) - allowed
assert all(isinstance(v, str) for v in d.values())
assert d['harness'] == 'claude-code' and d['profile'] == 'builder' and d['region'] == 'us-east-1'
assert 'channel' not in d and 'kirocrew-version' not in d   # the pack's own pin is not frozen
" "${OPTS_FILE}" 2>/dev/null; then
  pass "remembered options hold no key and no token, only known option names (pinned version not frozen)"
else
  fail "remembered options hold something they must not: $(cat "${OPTS_FILE}" 2>/dev/null)"
fi
( export HOME="${RT}/home"; source "${REPO_DIR}/packs/common.sh"; warn() { :; }
  pack_options_save probe region eu-west-1 kiro-api-key ksk_X telegram-bot-token 1:T password p provider_key k from-secret my/secret-name )
if [[ "$(jq -c . "${RT}/home/.lowkey/packs/probe/install-options.json" 2>/dev/null)" == '{"region":"eu-west-1","from-secret":"my/secret-name"}' ]]; then
  pass "pack_options_save refuses option names that look like a secret (a secret's name is kept, never its value)"
else
  fail "pack_options_save wrote a secret-looking option: $(cat "${RT}/home/.lowkey/packs/probe/install-options.json" 2>/dev/null)"
fi

# A remembered builder profile is not applied again (sandbox and deny-list are
# written only on a run that is handed the profile).
if box_run '' && box_has "result harness=claude-code access=bedrock model=us.anthropic.claude-sonnet-5-5 region=us-east-1 kept=[region=us-east-1 profile=builder harness=claude-code harness-access=bedrock harness-model=us.anthropic.claude-sonnet-5-5]" \
   && ! grep -q 'agent.sandbox\|denied_commands' "${RT}/calls" \
   && grep -q 'PACK_ARG_PROFILE:-}" == "builder"' "${INSTALL}" && ! grep -q 'PACK_ARG_PROFILE=' "${OPTIONS_SH}"; then
  pass "bare re-run on a builder box: profile remembered, sandbox and deny-list settings not written again"
else
  fail "bare re-run on a builder box: $(box_dump)"
fi

# Gateway unit by profile. Every agent shell is a child of the gateway, so
# NoNewPrivileges in its unit decides whether `sudo` works for the agent. Only
# the builder profile loses the flag, and a re-run that is handed no profile
# goes by the remembered one (the unit is written on every run).
unit_nnp() { grep -c '^NoNewPrivileges=' "${BOX_UNIT}" 2>/dev/null || true; }
for prof in "" unknown account_assistant personal_assistant; do
  box_new
  box_run "PACK_ARG_PROFILE=${prof}"; first="$(unit_nnp)/$(grep -c '^NoNewPrivileges=true$' "${BOX_UNIT}" || true)"
  box_run ''
  if [[ "${first}" == "1/1" && "$(unit_nnp)" == "1" ]]; then
    pass "gateway unit, profile '${prof}': keeps NoNewPrivileges=true, also after a bare re-run"
  else
    fail "gateway unit, profile '${prof}': NoNewPrivileges lines first run ${first}, re-run $(unit_nnp) (want 1/1 and 1)"
  fi
done
cp "${BOX_UNIT}" "${RT}/unit-other"
box_new
box_run 'PACK_ARG_PROFILE=builder'
if [[ "$(unit_nnp)" == "0" ]] && ! grep -q '__PORT__\|__HOME__\|__BINPATH__' "${BOX_UNIT}" \
   && [[ "$(diff "${RT}/unit-other" "${BOX_UNIT}" | grep -c '^[<>]')" == "2" ]] \
   && [[ "$(diff "${RT}/unit-other" "${BOX_UNIT}" | grep '^<' | cut -c1-11 | tr '\n' '|')" == "< # Hardeni|< NoNewPriv|" ]] \
   && ! grep -qi 'install.sh removes\|line above\|lines above' "${BOX_UNIT}"; then
  pass "gateway unit, profile builder: no NoNewPrivileges (sudo works for the agent), no leftover comment, nothing else differs"
else
  fail "gateway unit, profile builder: $(diff "${RT}/unit-other" "${BOX_UNIT}" | tr '\n' ';')"
fi
if ! box_has "restart-hint"; then
  pass "gateway unit, first install: no 'unit file changed' hint (there was no unit before)"
else
  fail "gateway unit, first install printed the 'unit file changed' hint"
fi
box_run ''; rerun1="$(unit_nnp)"; hint1="$(grep -c '^restart-hint$' "${RT}/calls" || true)"; box_run ''
if [[ "${hint1}" == "0" ]] && ! box_has "restart-hint"; then
  pass "gateway unit, re-run with the same unit: no 'unit file changed' hint"
else
  fail "gateway unit, re-run with the same unit printed the 'unit file changed' hint"
fi
if [[ "${rerun1}" == "0" && "$(unit_nnp)" == "0" ]]; then
  pass "gateway unit, builder box, bare re-runs (no profile handed): NoNewPrivileges stays off"
else
  fail "gateway unit, builder box: a bare re-run put NoNewPrivileges back (${rerun1}, $(unit_nnp))"
fi
box_run 'PACK_ARG_PROFILE=personal_assistant'
if [[ "$(unit_nnp)" == "1" ]]; then
  pass "gateway unit: a builder box re-run as personal_assistant gets NoNewPrivileges back"
else
  fail "gateway unit: re-run as personal_assistant left NoNewPrivileges off"
fi
if [[ "$(grep -c '^restart-hint$' "${RT}/calls")" == "1" ]]; then
  pass "gateway unit, re-run that changes an existing unit: the 'unit file changed' restart hint is printed once"
else
  fail "gateway unit, re-run that changed the unit did not print the restart hint once: $(box_dump)"
fi
# The profile is remembered only at the end of a whole run. A first builder
# run that dies after the service step leaves nothing remembered; the next
# bare run must not put the flag back.
box_new
box_run 'PACK_ARG_PROFILE=builder; DIE_BEFORE_REMEMBER=1'; died="$(unit_nnp)/$([[ -e "${OPTS_FILE}" ]] && echo remembered || echo none)"
box_run ''; rerun1="$(unit_nnp)"; box_run ''
if [[ "${died}" == "0/none" && "${rerun1}" == "0" && "$(unit_nnp)" == "0" ]]; then
  pass "gateway unit, first builder run died before the profile was remembered: bare re-runs keep NoNewPrivileges off"
else
  fail "gateway unit, builder run died before remember: first ${died}, re-runs ${rerun1}, $(unit_nnp) (want 0/none, 0, 0)"
fi
box_run 'PACK_ARG_PROFILE=personal_assistant'
[[ "$(unit_nnp)" == "1" ]] && pass "gateway unit, after that: a run handed personal_assistant still gets NoNewPrivileges back" \
  || fail "gateway unit: a run handed personal_assistant on the died-builder box left NoNewPrivileges off"
box_new
box_run 'PACK_ARG_PROFILE=personal_assistant; DIE_BEFORE_REMEMBER=1'; box_run ''
[[ "$(unit_nnp)" == "1" ]] && pass "gateway unit, first personal_assistant run died before remember: bare re-run keeps NoNewPrivileges" \
  || fail "gateway unit, personal_assistant run died before remember: bare re-run lost NoNewPrivileges"
for h in kiro-cli claude-code codex-cli; do
  box_new
  box_run "PACK_ARG_PROFILE=builder; PACK_ARG_HARNESS=${h}"; first="$(unit_nnp)"
  box_run ''
  box_run "PACK_ARG_HARNESS=${h}"
  if [[ "${first}" == "0" && "$(unit_nnp)" == "0" ]]; then
    pass "gateway unit, builder with --kirocrew-harness ${h}: no NoNewPrivileges, also on re-runs"
  else
    fail "gateway unit, builder with harness ${h}: NoNewPrivileges lines ${first}, re-run $(unit_nnp)"
  fi
  box_new
  box_run "PACK_ARG_PROFILE=personal_assistant; PACK_ARG_HARNESS=${h}"
  [[ "$(unit_nnp)" == "1" ]] && pass "gateway unit, personal_assistant with --kirocrew-harness ${h}: keeps NoNewPrivileges" \
    || fail "gateway unit, personal_assistant with harness ${h}: NoNewPrivileges missing"
done
box_new
box_run 'PACK_ARG_PROFILE=builder; PACK_ARG_HARNESS=codex-cli'
if box_has 'kirocrew config set --local agent.harness_sandbox {"codex":"auto"}'; then
  pass "builder with Codex: the Codex sandbox floor is still set (Kiro Crew refuses Codex without it)"
else
  fail "builder with Codex lost the sandbox floor: $(box_dump)"
fi

# Codex box, then a bare re-run.
box_new
box_run 'PACK_ARG_HARNESS=codex-cli; PACK_ARG_REGION=us-east-2'
box_run ''
if box_has "install codex-cli bedrock openai.gpt-6.2-sol us-east-2" && box_has "kirocrew config set agent.acp_backend codex" \
   && box_has 'kirocrew config set --local agent.harness_sandbox {"codex":"auto"}' \
   && ! box_has "kirocrew config set agent.acp_backend " && [[ "$(box_marker)" == "codex-cli" ]]; then
  pass "bare re-run on a Codex box: still Codex, same model and region, sandbox floor kept"
else
  fail "bare re-run on a Codex box changed it: $(box_dump)"
fi

# Kiro CLI box, then a bare re-run: no Kiro Crew setting is touched.
box_new
box_run 'PACK_ARG_REGION=eu-west-1'
box_run ''
if ! grep -q '^kirocrew \|^install ' "${RT}/calls" && [[ "$(box_marker)" == "none" ]] \
   && box_has "result harness=kiro-cli access= model= region=eu-west-1 kept=[region=eu-west-1]"; then
  pass "bare re-run on a Kiro CLI box: still Kiro CLI, no Kiro Crew setting touched, region kept"
else
  fail "bare re-run on a Kiro CLI box did something: $(box_dump)"
fi

# An option given on the re-run wins.
box_new
box_run 'PACK_ARG_HARNESS=claude-code; PACK_ARG_HARNESS_MODEL=us.anthropic.claude-opus-5-5; PACK_ARG_REGION=us-west-2'
box_run 'PACK_ARG_HARNESS=codex-cli'
if box_has "install codex-cli bedrock openai.gpt-6.2-sol us-west-2" && box_has "kirocrew config set agent.acp_backend codex" \
   && box_has "kirocrew config set agent.model openai.gpt-6.2-sol" && [[ "$(box_marker)" == "codex-cli" ]]; then
  pass "re-run with another harness named: switches, takes that harness's model (not the old one), keeps the region"
else
  fail "re-run with --harness codex-cli on a Claude Code box: $(box_dump)"
fi
box_run ''
if box_has "install codex-cli bedrock openai.gpt-6.2-sol us-west-2" && [[ "$(box_marker)" == "codex-cli" ]]; then
  pass "the switch is remembered: the next bare re-run stays on the new harness"
else
  fail "bare re-run after a switch: $(box_dump)"
fi
box_run 'PACK_ARG_HARNESS=kiro-cli'
if box_has "kirocrew config set agent.acp_backend " && box_has "kirocrew config set agent.model auto" \
   && ! grep -q '^install ' "${RT}/calls" && [[ "$(box_marker)" == "none" ]]; then
  pass "re-run with --harness kiro-cli, by name: back to Kiro CLI, marker removed"
else
  fail "--harness kiro-cli did not switch back: $(box_dump)"
fi
box_run ''
if ! grep -q '^kirocrew \|^install ' "${RT}/calls" && box_has "result harness=kiro-cli access= model= region=us-west-2 kept=[region=us-west-2]"; then
  pass "after the switch back a bare re-run stays on Kiro CLI"
else
  fail "bare re-run after switching back: $(box_dump)"
fi

# A model given on the re-run: harness, access and region kept, model changed, and remembered.
box_new
box_run 'PACK_ARG_HARNESS=claude-code; PACK_ARG_REGION=us-west-2'
box_run 'PACK_ARG_HARNESS_MODEL=us.anthropic.claude-opus-5-5'
if box_has "install claude-code bedrock us.anthropic.claude-opus-5-5 us-west-2" \
   && box_has "kirocrew config set agent.model us.anthropic.claude-opus-5-5" && [[ "$(box_marker)" == "claude-code" ]]; then
  pass "re-run with a model named: model changes, harness and region kept"
else
  fail "re-run with --harness-model: $(box_dump)"
fi
box_run ''
if box_has "install claude-code bedrock us.anthropic.claude-opus-5-5 us-west-2"; then
  pass "the new model is remembered by the next bare re-run"
else
  fail "bare re-run lost the model given on the run before: $(box_dump)"
fi
# Access changed by name: the Bedrock model id does not follow to login.
box_run 'PACK_ARG_HARNESS_ACCESS=login'
if box_has "install claude-code login  us-west-2" && ! grep -q 'config set agent.model us\.' "${RT}/calls"; then
  pass "re-run with another access named: the old access's model id is not carried over"
else
  fail "re-run with --harness-access login: $(box_dump)"
fi
# A region given on the re-run wins and is remembered.
box_run 'PACK_ARG_REGION=eu-central-1'; box_run ''
if box_has "install claude-code login  eu-central-1"; then
  pass "re-run with a region named: region changes and the next bare re-run keeps it"
else
  fail "region given on a re-run was not kept: $(box_dump)"
fi

# Kiro Crew's own settings, changed by the owner after the install, are not undone.
box_new
box_run 'PACK_ARG_HARNESS=claude-code; PACK_ARG_REGION=us-west-2'
echo us.anthropic.claude-opus-5-5 > "${RT}/home/crew-model"     # Settings: another model
box_run ''
if box_has "install claude-code bedrock us.anthropic.claude-opus-5-5 us-west-2" \
   && box_has "kirocrew config set agent.model us.anthropic.claude-opus-5-5" \
   && ! grep -q 'claude-sonnet-5-5' "${RT}/calls" && [[ "$(jq -r '.["harness-model"]' "${OPTS_FILE}")" == "us.anthropic.claude-opus-5-5" ]]; then
  pass "model changed in Kiro Crew's settings since the install: a bare re-run keeps it"
else
  fail "bare re-run put the installed model back over the owner's choice: $(box_dump)"
fi
echo auto > "${RT}/home/crew-model"                             # Settings: model "auto"
box_run ''
if box_has "install claude-code bedrock  us-west-2" && ! grep -q 'config set agent.model' "${RT}/calls" \
   && grep -q 'harness-model=auto\]' "${RT}/calls"; then
  pass "model set to auto in Kiro Crew's settings: a bare re-run sets no model"
else
  fail "bare re-run put a model back over 'auto': $(box_dump)"
fi
box_run ''
if box_has "install claude-code bedrock  us-west-2" && ! grep -q 'config set agent.model' "${RT}/calls"; then
  pass "and the next bare re-run leaves 'auto' alone as well"
else
  fail "second bare re-run after 'auto': $(box_dump)"
fi
box_run 'PACK_ARG_HARNESS_MODEL=us.anthropic.claude-opus-5-5'
if box_has "kirocrew config set agent.model us.anthropic.claude-opus-5-5"; then
  pass "a model named on the run still wins over 'auto'"
else
  fail "--harness-model after 'auto': $(box_dump)"
fi
echo kas > "${RT}/home/crew-backend"                            # Settings: back to Kiro CLI
box_run ''
if ! grep -q '^kirocrew \|^install ' "${RT}/calls" && grep -q "kept=\[region=us-west-2 harness=(Kiro Crew's own setting 'kas'" "${RT}/calls"; then
  pass "harness changed in Kiro Crew's settings since the install: a bare re-run leaves it alone"
else
  fail "bare re-run put the installed harness back over the owner's choice: $(box_dump)"
fi
box_run 'PACK_ARG_HARNESS=claude-code'
if box_has "install claude-code bedrock us.anthropic.claude-sonnet-5-5 us-west-2" && box_has "kirocrew config set agent.acp_backend claude"; then
  pass "and a harness named on the run still wins over that setting"
else
  fail "--harness claude-code after a settings change: $(box_dump)"
fi

# Boxes installed before options were remembered: no file. What is in effect
# on the box is kept: harness marker, access, Kiro Crew's agent.model, region.
old_box() {   # HARNESS MODEL REGION — a box as the pack left it before this fix
  box_new
  mkdir -p "${RT}/home/.kiro/crew" "${RT}/home/.kiro/settings" "${RT}/home/.claude" "${RT}/home/.codex"
  [[ "$1" == "kiro-cli" ]] || echo "$1" > "${RT}/home/.kiro/crew/.lowkey-harness"
  echo "$2" > "${RT}/home/crew-model"
  case "$1" in claude-code) echo claude ;; codex-cli) echo codex ;; *) echo kas ;; esac > "${RT}/home/crew-backend"
  printf 'export AWS_PROFILE="${AWS_PROFILE:-default}"\nexport AWS_DEFAULT_REGION="${AWS_DEFAULT_REGION:-%s}"\n' "$3" > "${RT}/etc/loki-aws.sh"
  # What a bare re-run from before the fix left behind: the wrong region.
  printf '{"mcpServers":{"aws":{"args":["x","https://aws-mcp.us-east-1.api.aws/mcp","--metadata","AWS_REGION=us-east-1"]}}}\n' > "${RT}/home/.kiro/settings/mcp.json"
}
old_box claude-code us.anthropic.claude-opus-5-5 us-west-2
echo '{"env":{"CLAUDE_CODE_USE_BEDROCK":"1"}}' > "${RT}/home/.claude/settings.json"
box_run ''
if box_has "install claude-code bedrock us.anthropic.claude-opus-5-5 us-west-2" && box_has "kirocrew config set agent.acp_backend claude" \
   && ! box_has "kirocrew config set agent.acp_backend " && [[ "$(box_marker)" == "claude-code" ]] \
   && [[ "$(jq -r '.harness + " " + .["harness-access"] + " " + .["harness-model"] + " " + .region' "${OPTS_FILE}")" == "claude-code bedrock us.anthropic.claude-opus-5-5 us-west-2" ]]; then
  pass "box from before the fix, Claude Code: bare re-run keeps harness, access, model and region, and remembers them"
else
  fail "old Claude Code box: $(box_dump) file: $(cat "${OPTS_FILE}" 2>/dev/null)"
fi
old_box claude-code auto us-east-1
echo '{}' > "${RT}/home/.claude/settings.json"
box_run ''
if box_has "install claude-code login  us-east-1" && ! grep -q 'config set agent.model' "${RT}/calls"; then
  pass "box from before the fix, Claude Code with login: stays on login, no Bedrock model forced"
else
  fail "old Claude Code login box: $(box_dump)"
fi
old_box codex-cli openai.gpt-5.5 eu-west-1
printf 'model_provider = "amazon-bedrock"\n' > "${RT}/home/.codex/config.toml"
box_run ''
if box_has "install codex-cli bedrock openai.gpt-5.5 eu-west-1" && box_has "kirocrew config set agent.acp_backend codex" \
   && ! box_has "kirocrew config set agent.acp_backend " && [[ "$(box_marker)" == "codex-cli" ]]; then
  pass "box from before the fix, Codex: bare re-run keeps harness, access, model and region"
else
  fail "old Codex box: $(box_dump)"
fi
# The fault this cures: Codex pointed at the machine's own region, which answers 404.
codex_box() {  # codex_box REGION_IN_CODEX_CONFIG — a box in us-west-2 from before codex-region was remembered
  old_box codex-cli openai.gpt-6.2-sol us-west-2
  python3 "${BEDROCK_CFG}" "${RT}/home/.codex/config.toml" openai.gpt-6.2-sol --owner kirocrew --region "$1" >/dev/null
  sed -i.bak "/^# Region written/d" "${RT}/home/.codex/config.toml"
}
codex_opts() { jq -r '[.["codex-region"] // "-", .region] | join(" ")' "${OPTS_FILE}" 2>/dev/null; }
codex_calls() { grep -o "codex-region-used .*" "${RT}/calls"; }
codex_box us-west-2
BOX_REGION=us-west-2 box_run ''
if [[ "$(codex_opts) $(codex_calls)" == "- us-west-2 codex-region-used us-east-1" ]]; then
  pass "old Codex box in us-west-2: a bare re-run moves only Codex's model region, to us-east-1"
else
  fail "old Codex box in us-west-2: $(codex_opts); $(box_dump)"
fi
old_box codex-cli openai.gpt-6.2-sol us-west-2
printf 'model_provider = "amazon-bedrock"\n[model_providers.amazon-bedrock.aws]\nregion = "us-east-2"\n' > "${RT}/home/.codex/config.toml"
BOX_REGION=us-west-2 box_run ''
if [[ "$(codex_opts) $(codex_calls)" == "us-east-2 us-west-2 codex-region-used us-east-2" ]]; then
  pass "old Codex box: a model region set by hand stays, and is remembered"
else
  fail "old Codex box, region by hand: $(codex_opts); $(box_dump)"
fi
old_box codex-cli openai.gpt-6.2-sol eu-west-1
printf 'model_provider = "amazon-bedrock"\n' > "${RT}/home/.codex/config.toml"
if ! BOX_REGION=eu-west-1 box_run '' 2>/dev/null && [[ ! -s "${RT}/calls" ]]; then
  pass "Codex box in Europe, no region chosen: stops before it changes anything"
else
  fail "Codex box in Europe went on: $(box_dump)"
fi
BOX_REGION=eu-west-1 box_run 'PACK_ARG_CODEX_REGION=us-east-1'
if [[ "$(codex_opts) $(codex_calls)" == "us-east-1 eu-west-1 codex-region-used us-east-1" ]]; then
  pass "Codex box in Europe, --codex-region us-east-1: goes on and remembers it"
else
  fail "Codex box in Europe with --codex-region: $(codex_opts); $(box_dump)"
fi
BOX_REGION=eu-west-1 box_run 'PACK_ARG_HARNESS=claude-code'
BOX_REGION=eu-west-1 box_run 'PACK_ARG_HARNESS=codex-cli'
if [[ "$(codex_opts) $(codex_calls)" == "us-east-1 eu-west-1 codex-region-used us-east-1" ]]; then
  pass "Codex box in Europe: the choice survives a stay on Claude Code"
else
  fail "Codex box in Europe, to Claude Code and back: $(codex_opts); $(box_dump)"
fi
old_box codex-cli gpt-5.4 us-east-1
: > "${RT}/home/.codex/config.toml"
box_run ''
if box_has "install codex-cli login gpt-5.4 us-east-1"; then
  pass "box from before the fix, Codex with login: stays on login with its OpenAI model"
else
  fail "old Codex login box: $(box_dump)"
fi
# Kiro CLI box from before the fix, whose owner picked a model in Kiro Crew's
# own settings: the pack never set a harness there and sets nothing now.
old_box kiro-cli claude-sonnet-4.5 ap-southeast-1
box_run ''
if ! grep -q '^kirocrew \|^install ' "${RT}/calls" && box_has "result harness=kiro-cli access= model= region=ap-southeast-1 kept=[region=ap-southeast-1]"; then
  pass "box from before the fix, Kiro CLI: no Kiro Crew setting touched, region kept"
else
  fail "old Kiro CLI box: $(box_dump)"
fi
# Options remembered as Kiro CLI, then a pack from before the fix moved the box
# to Claude Code (marker, no update to the remembered options): the marker wins.
box_new; box_run ''
mkdir -p "${RT}/home/.kiro/crew" "${RT}/home/.claude"; echo claude-code > "${RT}/home/.kiro/crew/.lowkey-harness"; echo claude > "${RT}/home/crew-backend"
echo us.anthropic.claude-sonnet-5-5 > "${RT}/home/crew-model"; echo '{"env":{"CLAUDE_CODE_USE_BEDROCK":"1"}}' > "${RT}/home/.claude/settings.json"
box_run ''
if box_has "install claude-code bedrock us.anthropic.claude-sonnet-5-5 us-east-1" && ! box_has "kirocrew config set agent.acp_backend " \
   && [[ "$(box_marker)" == "claude-code" && "$(jq -r .harness "${OPTS_FILE}")" == "claude-code" ]]; then
  pass "remembered Kiro CLI but the box was moved since by an older pack: the marker wins, the box is kept"
else
  fail "marker did not win over a remembered kiro-cli: $(box_dump)"
fi
# The marker file with something else in it is not a harness.
old_box kiro-cli auto us-east-1; echo 'not-a-harness' > "${RT}/home/.kiro/crew/.lowkey-harness"
box_run ''
if ! grep -q '^kirocrew \|^install ' "${RT}/calls"; then
  pass "a harness marker with an unknown value is ignored (nothing switched)"
else
  fail "a bad marker made the pack act: $(box_dump)"
fi

# Region of the box: the bootstrap's value for login shells first, then the
# pack's own AWS MCP config, else nothing (the pack default applies).
region_of() { ( export HOME="${RT}/home"; source "${REPO_DIR}/packs/common.sh"; source "${HARNESS_SH}"; source "${OPTIONS_SH}"; kirocrew_region_in_effect "$@" ); }
old_box kiro-cli auto eu-north-1
if [[ "$(region_of "${RT}/etc/loki-aws.sh" "${RT}/home/.kiro/settings/mcp.json")" == "eu-north-1" \
      && "$(region_of "${RT}/etc/none" "${RT}/home/.kiro/settings/mcp.json")" == "us-east-1" \
      && -z "$(region_of "${RT}/etc/none" "${RT}/etc/none2")" ]]; then
  pass "region in effect: bootstrap's login-shell region, else the AWS MCP config, else none"
else
  fail "kirocrew_region_in_effect is wrong"
fi
box_new; box_run ''
if box_has "result harness=kiro-cli access= model= region=us-east-1 kept=[]"; then
  pass "new box, nothing given, nothing to keep: the pack defaults (Kiro CLI, us-east-1)"
else
  fail "defaults on a new box: $(box_dump)"
fi

# The Kiro key's secret name is remembered; every other option not given and
# not remembered falls back to the pack default.
resolved="$( ( export HOME="${RT}/home"; source "${REPO_DIR}/packs/common.sh"; source "${HARNESS_SH}"; source "${OPTIONS_SH}"
  pack_options_save kirocrew from-secret my/kiro-key
  PACK_ARG_REGION=x; PACK_ARG_FROM_SECRET=""; PACK_ARG_API_KEY=""; PACK_ARG_CHANNEL=""; PACK_ARG_KIROCREW_VERSION=""
  PACK_ARG_EXTRAS=""; PACK_ARG_GATEWAY_PORT=""; PACK_ARG_START_GATEWAY=""; PACK_ARG_KIROCREW_HOME=""; PACK_ARG_PROFILE=""
  PACK_ARG_HARNESS=""; PACK_ARG_HARNESS_ACCESS=""; PACK_ARG_HARNESS_MODEL=""
  kirocrew_options_resolve
  echo "${PACK_ARG_FROM_SECRET} ${FROM_SECRET_REMEMBERED} ${PACK_ARG_CHANNEL} ${PACK_ARG_KIROCREW_VERSION} ${PACK_ARG_EXTRAS} ${PACK_ARG_GATEWAY_PORT} ${PACK_ARG_START_GATEWAY}" ) )"
if [[ "${resolved}" == "my/kiro-key true stable ${PIN_CODE} aws,voice 5476 true" ]] \
   && grep -q 'FROM_SECRET_REMEMBERED}" == "true"' "${INSTALL}"; then
  pass "the Kiro key's secret name is remembered (never the key); other options fall back to the pack defaults"
else
  fail "from-secret / default resolution is wrong: ${resolved}"
fi
rm -rf "${RT}"

# ── Step counter ─────────────────────────────────────────────────────────────
# The counter lives in /tmp and survives the bootstrap: a pack run again used
# to count on from it ("[52/36]").
header "step counter never passes its total"

ST="$(mktemp -d)"
cp /tmp/loki-step-counter "${ST}/saved-counter" 2>/dev/null || true
cp /tmp/loki-step-total "${ST}/saved-total" 2>/dev/null || true
cat > "${ST}/pack.sh" <<PACK
source "${REPO_DIR}/packs/common.sh"
aws() { :; }
pack_banner "probe" >/dev/null
step "one"
if true; then
  step "two (inside an if)"
fi
[[ -z "\${RUN_CHILD:-}" ]] || LOWKEY_PARENT_PACK=probe bash "${ST}/child.sh"
step "three"
PACK
cat > "${ST}/child.sh" <<PACK
source "${REPO_DIR}/packs/common.sh"
aws() { :; }
pack_banner "child" >/dev/null
step "child one"
step "child two"
PACK
steps_of() { grep -oE '\[[0-9]+/[0-9]+\]' | tr '\n' ' '; }
never_past() { awk -F'[][/ ]+' '{ for (i = 2; i < NF; i += 2) if ($i + 0 > $(i+1) + 0) bad = 1 } END { exit bad }'; }

echo 36 > /tmp/loki-step-counter; echo 36 > /tmp/loki-step-total
got="$(env -u LOWKEY_PARENT_PACK PACK_CONFIG="${ST}/no-such-config.json" bash "${ST}/pack.sh" | steps_of)"
if [[ "${got}" == "[1/3] [2/3] [3/3] " ]]; then
  pass "pack run by hand after a bootstrap: starts again at 1, total is its own steps (${got% })"
else
  fail "pack run by hand counted: ${got}"
fi
got="$(env -u LOWKEY_PARENT_PACK PACK_CONFIG="${ST}/no-such-config.json" bash "${ST}/pack.sh" | steps_of)"
[[ "${got}" == "[1/3] [2/3] [3/3] " ]] && pass "a second run by hand counts the same" || fail "second run by hand counted: ${got}"
got="$(env -u LOWKEY_PARENT_PACK PACK_CONFIG="${ST}/no-such-config.json" RUN_CHILD=1 bash "${ST}/pack.sh" | steps_of)"
if [[ "${got}" == "[1/3] [2/3] [3/5] [4/5] [5/5] " ]]; then
  pass "a pack run inside another pack adds its steps to the total (${got% })"
else
  fail "pack inside a pack counted: ${got}"
fi
# Under the bootstrap: it counted the top-level steps (2 here) and has 4 of its own.
echo '{}' > "${ST}/config.json"; echo 2 > /tmp/loki-step-counter; echo 6 > /tmp/loki-step-total
got="$(env -u LOWKEY_PARENT_PACK PACK_CONFIG="${ST}/config.json" RUN_CHILD=1 bash "${ST}/pack.sh" | steps_of)"
if [[ "${got}" == "[3/7] [4/7] [5/9] [6/9] [7/9] " ]] && echo "${got}" | never_past; then
  pass "first install under the bootstrap: steps it did not count are added, the counter is not reset (${got% })"
else
  fail "pack under the bootstrap counted: ${got}"
fi
# A step nothing counted still never shows above the total.
echo 9 > /tmp/loki-step-counter; echo 9 > /tmp/loki-step-total
got="$( (source "${REPO_DIR}/packs/common.sh"; aws() { :; }; step "extra"; step "extra") | steps_of)"
[[ "${got}" == "[10/10] [11/11] " ]] && pass "an uncounted step raises the total instead of passing it" || fail "uncounted step shows: ${got}"
if grep -q 'LOWKEY_PARENT_PACK=kirocrew bash "${packs_dir}/claude-code/install.sh"' "${HARNESS_SH}" \
   && grep -q 'LOWKEY_PARENT_PACK=kirocrew bash "${packs_dir}/codex-cli/install.sh"' "${HARNESS_SH}"; then
  pass "harness.sh runs the sibling packs as part of this pack (their steps are counted)"
else
  fail "harness.sh must run the sibling packs with LOWKEY_PARENT_PACK=kirocrew"
fi
rm -f /tmp/loki-step-counter /tmp/loki-step-total
[[ ! -f "${ST}/saved-counter" ]] || cp "${ST}/saved-counter" /tmp/loki-step-counter
[[ ! -f "${ST}/saved-total" ]] || cp "${ST}/saved-total" /tmp/loki-step-total
rm -rf "${ST}"

# Builder profile (steps 15 and 15b), run for real with stubs around them.
# Kiro Crew holds a settings file edited by another program: the sandbox and
# the deny rules would stay as they were while the installer reports them off.
STEP15="$(sed -n '/^# ── Step 15:/,/^# Step 15c:/p' "${INSTALL}" | sed '$d')"
if [[ -n "${STEP15}" ]]; then pass "install.sh has the builder steps (15, 15b)"; else fail "install.sh builder steps (15, 15b) not found"; fi

# kirocrew stub: records each call; `config pending list` prints what Kiro
# Crew prints when it holds denied_commands.json.
BUILDER_STUB='
  # HELD=after: held once the pack has written the file. HELD=before: an edit
  # of someone else is held already.
  kirocrew() {
    echo "kirocrew $*" >> "${CALLS}"
    [[ "$*" != "security deny-list" ]] || printf "  ✗ %s\n" ${IN_FORCE-a b}
    if [[ "$*" == "config pending list" ]] \
       && { [[ "${HELD:-}" == before ]] || [[ "${HELD:-}" == after && "$(grep -c "config pending list" "${CALLS}")" -gt 1 ]]; }; then
      echo "denied_commands.json was changed outside Kiro Crew; the saved version stays in effect."
      echo "  added \"disable_all\": true"
      echo "  Apply:   kirocrew config pending apply denied_commands.json abc123"
      echo "  Discard: kirocrew config pending discard denied_commands.json abc123"
    fi
    if [[ "$*" == "config pending list" && "${HELD:-}" == removed ]]; then
      echo "denied_commands.json was removed outside Kiro Crew; the saved version stays in effect."
      echo "  Discard: kirocrew config pending discard denied_commands.json removed"
    fi
  }
  # The Python behind the kirocrew command: prints the rule ids it is asked for.
  kirocrew_python() { echo rule_python; }
  rule_python() { echo "[\"rule-a\", \"rule-b\"]"; }
  KIROCREW_HOME="${HOME}/crew"'

harness_unit "${BUILDER_STUB}"'; PACK_ARG_PROFILE=builder; HELD=after
  mkdir -p "${HOME}/crew"; echo "{\"overnight_update\":false}" > "${HOME}/crew/config.local.json"
  '"${STEP15}"
if calls_has "kirocrew config set --local agent.sandbox off" \
   && [[ "$(cat "${HT}/home/crew/config.local.json")" == '{"overnight_update":false}' ]]; then
  pass "builder: agent.sandbox=off goes through kirocrew config set (config.local.json not edited directly)"
else
  fail "builder must set agent.sandbox with kirocrew config set --local: $(calls_dump)"
fi
if calls_has "kirocrew config pending apply denied_commands.json abc123" \
   && [[ "$(jq -r .disable_all "${HT}/home/crew/denied_commands.json" 2>/dev/null)" == "true" ]]; then
  pass "builder: a held denied_commands.json edit is applied, so the deny-list is really off"
else
  fail "builder must apply the held denied_commands.json edit: $(calls_dump)"
fi

harness_unit "${BUILDER_STUB}"'; PACK_ARG_PROFILE=builder; HELD=""
  '"${STEP15}"
if ! grep -q "config pending apply" "${HT}/calls" && ! grep -q "^FAIL" "${HT}/calls"; then
  pass "builder: nothing held → no pending apply, no failure"
else
  fail "builder with nothing held went wrong: $(calls_dump)"
fi

# Every other profile: Kiro Crew 0.17 ships its deny rules turned off, the pack
# turns them on, once.
denied_is() { [[ "$(jq -cS . "${HT}/home/crew/denied_commands.json" 2>/dev/null)" == "$1" ]]; }
RULES_ON='{"enabled_ids":["rule-a","rule-b"]}'
harness_unit "${BUILDER_STUB}"'; PACK_ARG_PROFILE=personal_assistant; KIROCREW_PROFILE=personal_assistant; HELD=after
  '"${STEP15}"
if denied_is "${RULES_ON}" && calls_has "kirocrew config pending apply denied_commands.json abc123" \
   && ! grep -q "agent.sandbox" "${HT}/calls"; then
  pass "non-builder profile: deny rules on (a held edit is applied), sandbox untouched"
else
  fail "non-builder profile, deny rules: $(calls_dump) $(cat "${HT}/home/crew/denied_commands.json" 2>/dev/null)"
fi
# rules_rerun FILE_BEFORE WANT_AFTER WHAT [PROFILE] — a bare re-run: no profile
# is handed over, only the remembered one (default account_assistant) is known.
rules_rerun() {
  harness_unit "${BUILDER_STUB}"'; PACK_ARG_PROFILE=""; KIROCREW_PROFILE="'"${4-account_assistant}"'"; HELD="${HELD_BY:-}"; KIROCREW_HAVE="${HAVE:-0.15.0}"
    mkdir -p "${HOME}/crew"; printf "%s" "${BEFORE}" > "${HOME}/crew/denied_commands.json"
    '"${STEP15}"
  if denied_is "$2"; then pass "$3"; else fail "$3: $(cat "${HT}/home/crew/denied_commands.json") $(calls_dump)"; fi
}
export BEFORE
BEFORE='{"disabled_ids":["rule-b"],"user_added":[{"pattern":"x"}]}'
rules_rerun "" '{"disabled_ids":["rule-b"],"enabled_ids":["rule-a","rule-b"],"user_added":[{"pattern":"x"}]}' \
  "re-run on a box from before 0.17: rules on, the owner's own rules and switched-off rules kept"
BEFORE='{"enabled_ids":[]}';      rules_rerun "" '{"enabled_ids":[]}' "re-run: rules the owner turned off since stay off"
BEFORE='{"disable_all":true}';    rules_rerun "" '{"disable_all":true}' "re-run: disable_all stays, no rules turned on"
BEFORE='{"disable_all":true}';    rules_rerun "" '{"disable_all":true}' "re-run on a builder box: deny rules stay off" builder
BEFORE='{"disable_all":false}';   rules_rerun "" '{"disable_all":false,"enabled_ids":["rule-a","rule-b"]}' "builder box from before 0.17 whose owner had the rules on: still on" builder
export HAVE=0.17.0
BEFORE='{"disable_all":false}';   rules_rerun "" '{"disable_all":false}' "builder box on 0.17: rules are not turned on" builder
unset HAVE
export HELD_BY=before
BEFORE='{"user_added":[]}';       rules_rerun "" '{"user_added":[]}' "an outside edit is held: the file is left alone"
if ! calls_has "kirocrew config pending apply denied_commands.json abc123"; then
  pass "an outside edit is held: the pack does not approve it"
else
  fail "the pack approved an edit it did not make"
fi
HELD_BY=removed
BEFORE='';                        rules_rerun "" '' "a removal of the file is held: no new file is approved over it"
unset HELD_BY
BEFORE='{"disable_all":"false"}'; rules_rerun "" '{"disable_all":"false","enabled_ids":["rule-a","rule-b"]}' "disable_all \"false\" as text: rules on"
BEFORE='{"disabled_ids":"x"}';    rules_rerun "" '{"disabled_ids":"x","enabled_ids":["rule-a","rule-b"]}' "disabled_ids that is no list: rules on, install goes on"
BEFORE='{"disable_all":"true"}';  rules_rerun "" '{"disable_all":"true"}' "disable_all as text counts as off, as Kiro Crew reads it"
BEFORE='{"enabled_ids":null}';    rules_rerun "" "${RULES_ON}" "enabled_ids that is no list: rules on"
BEFORE=$'\n';                     rules_rerun "" "${RULES_ON}" "file with only a newline: rules on"
BEFORE='{} {}';                   rules_rerun "" "${RULES_ON}" "two JSON values in the file: rules on"
BEFORE='{"user_added":[]}';       rules_rerun "" '{"enabled_ids":["rule-a","rule-b"],"user_added":[]}' "no profile known: rules on" ""
BEFORE='';                        rules_rerun "" "${RULES_ON}" "empty file: rules on"
BEFORE='{broken';                 rules_rerun "" "${RULES_ON}" "broken file: rules on"
if [[ "$(cat "${HT}/home/crew/denied_commands.json.invalid" 2>/dev/null)" == '{broken' ]]; then
  pass "broken file: the old text is kept beside it"
else
  fail "broken file: the old text is gone"
fi
unset BEFORE
harness_unit "${BUILDER_STUB}"'; IN_FORCE=a; PACK_ARG_PROFILE=""; KIROCREW_PROFILE=personal_assistant
  '"${STEP15}" || true
if grep -q "^FAIL: Kiro Crew enforces 1 of 2" "${HT}/calls"; then
  pass "Kiro Crew does not enforce what was written: the install stops"
else
  fail "rules not in force went unnoticed: $(calls_dump)"
fi
harness_unit "${BUILDER_STUB}"'; rule_python() { return 1; }; PACK_ARG_PROFILE=""; KIROCREW_PROFILE=personal_assistant
  '"${STEP15}" || true
if grep -q "^FAIL: could not read Kiro Crew" "${HT}/calls"; then
  pass "rule list cannot be read: the install stops, it does not go on with the rules off"
else
  fail "unreadable rule list went on: $(calls_dump)"
fi

# Config is never edited behind Kiro Crew's back (it would hold the edit for review).
if grep -qE '> *"?\$\{?(file|cfg|local_cfg)' "${HARNESS_SH}"; then
  fail "harness.sh writes a Kiro Crew config file directly; use kirocrew config set"
else
  pass "harness.sh changes Kiro Crew config only through kirocrew config set"
fi

# No secret handling: the harness code takes no key and writes none.
if grep -nE 'API_KEY|api[-_]key|SecretString|secretsmanager' "${HARNESS_SH}" >/dev/null; then
  fail "harness.sh handles a key or secret; access must be bedrock (instance role) or login"
else
  pass "harness.sh handles no key or secret"
fi

# Sibling packs are reused, not copied.
if grep -q 'claude-code/install.sh' "${HARNESS_SH}" && grep -q 'codex-cli/install.sh' "${HARNESS_SH}" \
   && ! grep -qE 'claude\.ai/install|npm install -g @openai/codex' "${HARNESS_SH}"; then
  pass "harness.sh runs the claude-code and codex-cli packs (no copied install logic)"
else
  fail "harness.sh must call the sibling packs' install.sh"
fi

# Codex Bedrock config helper (shared with the troika pack).
toml="${HT}/config.toml"
printf '# >>> managed by lowkey codex-cli pack >>>\nmodel = "gpt-5.4"\napproval_policy = "never"\n# <<< managed by lowkey codex-cli pack <<<\n\n[mcp_servers.x]\ncommand = "y"\n' > "${toml}"
python3 "${BEDROCK_CFG}" "${toml}" openai.gpt-5.5 --owner kirocrew --region us-east-2 >/dev/null
first="$(cat "${toml}")"
python3 "${BEDROCK_CFG}" "${toml}" openai.gpt-5.5 --owner kirocrew --region us-east-2 >/dev/null
if [[ "${first}" == "$(cat "${toml}")" ]]; then pass "bedrock-config.py is idempotent"; else fail "bedrock-config.py re-run changed the file"; fi
if python3 - "${toml}" <<'PY' 2>/dev/null
import sys
try:
    import tomllib
except ImportError:
    sys.exit(0)  # Python < 3.11: the line-count checks below still run
d = tomllib.load(open(sys.argv[1], "rb"))
assert d["model_provider"] == "amazon-bedrock"
assert d["model"] == "openai.gpt-5.5"
assert d["model_providers"]["amazon-bedrock"]["aws"]["region"] == "us-east-2"
assert d["approval_policy"] == "never"
assert d["mcp_servers"]["x"]["command"] == "y"
PY
then pass "bedrock-config.py writes valid TOML: provider, model, region; user keys kept"
else fail "bedrock-config.py output is wrong: $(cat "${toml}")"; fi
if [[ "$(grep -c '^model = ' "${toml}")" == "1" && "$(grep -c 'aws.region = "us-east-2"' "${toml}")" == "1" ]]; then
  pass "bedrock-config.py leaves exactly one top-level model and one region line"
else
  fail "bedrock-config.py left duplicate model/region lines"
fi

# --remove takes out only this owner's block (Codex bedrock -> login re-run).
python3 "${BEDROCK_CFG}" "${toml}" --remove --owner kirocrew >/dev/null
if ! grep -q "amazon-bedrock" "${toml}" && grep -q 'approval_policy = "never"' "${toml}" && grep -q "mcp_servers.x" "${toml}"; then
  pass "bedrock-config.py --remove drops the Bedrock block and keeps the rest"
else
  fail "bedrock-config.py --remove left the file wrong: $(cat "${toml}")"
fi

# The wizard validates the same flags; its lists and defaults must match harness.sh.
WIZ_BLOCK="$(sed -n '/^# >>> kirocrew-harness-validation >>>/,/^# <<< kirocrew-harness-validation <<</p' "${WIZARD}")"
if [[ -n "${WIZ_BLOCK}" ]]; then pass "wizard has the harness validation block"; else fail "wizard harness validation block not found"; fi
wiz_ec() {  # wiz_ec HARNESS ACCESS MODEL [PACK]
  ( KIROCREW_HARNESS="$1" KIROCREW_HARNESS_ACCESS="$2" KIROCREW_HARNESS_MODEL="$3" PRESELECT_PACK="${4:-}"
    eval "${WIZ_BLOCK}"; validate_kirocrew_harness_flags ) >/dev/null 2>&1; echo $?
}
[[ "$(wiz_ec "" "" "")" == "0" ]] && pass "wizard: no harness flags → accepted" || fail "wizard refused the no-flag case"
for h in kiro-cli claude-code codex-cli; do
  [[ "$(wiz_ec "$h" "" "" kirocrew)" == "0" ]] && pass "wizard: --kirocrew-harness $h accepted" || fail "wizard refused --kirocrew-harness $h"
done
[[ "$(wiz_ec bogus "" "")" == "1" ]] && pass "wizard: --kirocrew-harness bogus refused" || fail "wizard accepted --kirocrew-harness bogus"
[[ "$(wiz_ec claude-code apikey "")" == "1" ]] && pass "wizard: --kirocrew-harness-access apikey refused" || fail "wizard accepted a bad access"
[[ "$(wiz_ec claude-code "" 'a b')" == "1" ]] && pass "wizard: bad --kirocrew-harness-model refused" || fail "wizard accepted a bad model"
[[ "$(wiz_ec "" bedrock "")" == "1" ]] && pass "wizard: access without a harness refused" || fail "wizard accepted access without a harness"
[[ "$(wiz_ec codex-cli "" gpt-5.4)" == "1" ]] && pass "wizard: codex on bedrock with an OpenAI id refused" || fail "wizard accepted codex bedrock + OpenAI id"
[[ "$(wiz_ec claude-code "" "" openclaw)" == "1" ]] && pass "wizard: harness flag with another pack refused" || fail "wizard accepted a harness flag with --pack openclaw"
same=1
for pair in claude-code:bedrock claude-code:login codex-cli:bedrock codex-cli:login kiro-cli:; do
  w="$( (eval "${WIZ_BLOCK}"; kirocrew_harness_default_model "${pair%%:*}" "${pair##*:}") )"
  p="$( (source "${HARNESS_SH}"; kirocrew_harness_default_model "${pair%%:*}" "${pair##*:}") )"
  [[ "$w" == "$p" ]] || { same=0; fail "default model differs for ${pair}: wizard='${w}' pack='${p}'"; }
done
[[ "${same}" == "1" ]] && pass "wizard and pack agree on the default model per harness and access"

# Claude Code on Bedrock: the wizard offers exactly three models, Sonnet 5.5 first.
want_list="Claude Sonnet 5.5|us.anthropic.claude-sonnet-5-5
Claude Opus 5.5|us.anthropic.claude-opus-5-5
Claude Fable 5.2|us.anthropic.claude-fable-5-2"
got_list="$( (eval "${WIZ_BLOCK}"; printf '%s\n' "${KIROCREW_CLAUDE_BEDROCK_MODELS[@]}") )"
[[ "${got_list}" == "${want_list}" ]] && pass "wizard: Claude Code on Bedrock model list is Sonnet 5.5, Opus 5.5, Fable 5.2" \
  || fail "wizard: Claude Code on Bedrock model list is wrong: ${got_list}"
[[ "$( (source "${HARNESS_SH}"; kirocrew_harness_default_model claude-code bedrock) )" == "us.anthropic.claude-sonnet-5-5" ]] \
  && pass "pack: claude-code on bedrock defaults to Sonnet 5.5" || fail "pack: claude-code on bedrock default is not Sonnet 5.5"

# Codex on Bedrock: exactly four models, Sol first, Astra 6.3 marked most expensive.
# The ids are the bare Mantle ids: Mantle answers 404 for us.openai.*.
want_list="GPT-6.2 Sol|openai.gpt-6.2-sol
GPT-6.3 Astra (most expensive)|openai.gpt-6.3-astra
GPT-6.2 Astra|openai.gpt-6.2-astra
GPT-6.1 Terra|openai.gpt-6.1-terra"
got_list="$( (eval "${WIZ_BLOCK}"; printf '%s\n' "${KIROCREW_CODEX_BEDROCK_MODELS[@]}") )"
[[ "${got_list}" == "${want_list}" ]] && pass "wizard: Codex on Bedrock model list is Sol, Astra 6.3 (most expensive), Astra 6.2, Terra" \
  || fail "wizard: Codex on Bedrock model list is wrong: ${got_list}"
for side in wizard pack; do
  if [[ "${side}" == "wizard" ]]; then got="$( (eval "${WIZ_BLOCK}"; kirocrew_harness_default_model codex-cli bedrock) )"
  else got="$( (source "${HARNESS_SH}"; kirocrew_harness_default_model codex-cli bedrock) )"; fi
  [[ "${got}" == "openai.gpt-6.2-sol" ]] && pass "${side}: codex-cli on bedrock defaults to GPT-6.2 Sol" \
    || fail "${side}: codex-cli on bedrock default is '${got}', not openai.gpt-6.2-sol"
done

# A Codex model with no quota: the preflight warns (429) and goes on.
WIZ_THROTTLE="$(sed -n '/^_warn_codex_model_throttled() {/,/^}/p' "${WIZARD}")"
WIZ_AWS_ARGS="$(mktemp)"
wiz_throttle() {  # wiz_throttle AWS_OUTPUT AWS_RC → what the check printed, then its exit code
  ( eval "${WIZ_THROTTLE}"; warn() { echo "WARN $1"; }
    aws() { echo "$*" > "${WIZ_AWS_ARGS}"; echo "$AWS_OUT" >&2; return "$AWS_RC"; }
    AWS_OUT="$1" AWS_RC="$2"; _warn_codex_model_throttled openai.gpt-6.3-astra eu-west-1; echo "rc=$?" )
}
got="$(wiz_throttle "An error occurred (ThrottlingException) when calling the Converse operation: Too many tokens" 254)"
[[ "${got}" == "WARN "*"openai.gpt-6.3-astra"*"429 Too Many Requests"*"https://eu-west-1.console.aws.amazon.com/servicequotas/"*"rc=0" ]] \
  && pass "wizard: a throttled Codex model gets a 429 quota warning with its region's link, install goes on" \
  || fail "wizard: throttled Codex model: got '${got}'"
got="$(cat "${WIZ_AWS_ARGS}")"; rm -f "${WIZ_AWS_ARGS}"
[[ "${got}" == "bedrock-runtime converse --model-id global.openai.gpt-6.3-astra "*" --region eu-west-1" ]] \
  && pass "wizard: the quota check asks the model's global inference profile in the given region" \
  || fail "wizard: the quota check called: aws ${got}"
[[ "$(wiz_throttle "An error occurred (ValidationException): The provided request is not valid" 254)" == "rc=0" ]] \
  && pass "wizard: a Codex model with quota gets no quota warning" || fail "wizard: quota warning shown for a model that is not throttled"
[[ "$(wiz_throttle "" 0)" == "rc=0" ]] && pass "wizard: a Codex model that answers gets no quota warning" || fail "wizard: quota warning shown for a model that answered"

# The preflight: which model and region the Codex check gets, and that it runs the quota check.
WIZ_BR="$(sed -n '/^bedrock_region_for() {/,/^}/p; /^# >>> codex-model-regions >>>/,/^# <<< codex-model-regions <<</p; /^codex_bedrock_model() {/,/^}/p; /^resolve_codex_region() {/,/^}/p' "${WIZARD}")
CODEX_REGION_FLAG=''; CODEX_REGION_YES=''; confirm() { return 0; }; warn() { :; }; AUTO_YES=false; REGION=us-east-1"
WIZ_PREFLIGHT="$(sed -n '/^check_bedrock_access() {/,/^}/p' "${WIZARD}")"
WIZ_CODEX_CHECK="$(sed -n '/^_check_codex_model_access() {/,/^}/p' "${WIZARD}")"
wiz_preflight() {  # wiz_preflight DEPLOY_REGION HARNESS MODEL_FLAG [PACK] [TROIKA_MODEL] → "<model> <region>" the Codex check got
  ( eval "${WIZ_BLOCK}"; eval "${WIZ_BR}"; eval "${WIZ_PREFLIGHT}"
    ok() { :; }; info() { :; }; warn() { :; }; aws() { :; }
    _check_codex_model_access() { echo "$1 $2"; }
    DEPLOY_REGION="$1"; REGION="$1"; KIROCREW_HARNESS="$2"; KIROCREW_HARNESS_ACCESS=""; KIROCREW_HARNESS_MODEL="$3"
    PACK_NAME=""; PRESELECT_PACK="${4:-}"; TROIKA_CODEX_MODEL="${5:-}"
    check_bedrock_access | tail -1 )
}
pf_case() {  # pf_case NAME WANT ARGS...
  local name="$1" want="$2" got; shift 2
  got="$(wiz_preflight "$@")"
  [[ "${got}" == "${want}" ]] && pass "preflight: ${name}" || fail "preflight: ${name}: got '${got}', want '${want}'"
}
pf_case "Codex harness, no model flag → checks GPT-6.2 Sol"        "openai.gpt-6.2-sol us-east-1"   us-east-1  codex-cli ""
pf_case "Codex harness, model flag → checks that model"            "openai.gpt-6.3-astra us-east-1" us-east-1  codex-cli openai.gpt-6.3-astra
pf_case "Codex in us-west-2 → checks where its model is served"    "openai.gpt-6.2-sol us-east-1"   us-west-2  codex-cli ""
pf_case "Troika in us-west-2 → checks where its model is served"   "openai.gpt-5.5 us-east-2"       us-west-2  "" "" troika
pf_case "Codex in ap-south-1, yes in the wizard → us-east-1"         "openai.gpt-6.2-sol us-east-1"   ap-south-1 codex-cli ""
pf_case "Claude Code harness → no Codex check"                     ""                               us-east-1  claude-code ""
pf_case "Troika keeps its own default (openai.gpt-5.5)"            "openai.gpt-5.5 us-east-1"       us-east-1  "" "" troika
got="$( (eval "${WIZ_CODEX_CHECK}"; ok() { :; }; info() { :; }; warn() { :; }
  aws() { [[ "$2" == "converse" ]] && { echo "ValidationException" >&2; return 254; }; echo "openai.gpt-6.2-sol"; }
  _warn_codex_model_throttled() { echo "quota-check $1 $2"; }
  _check_codex_model_access openai.gpt-6.2-astra us-west-2 | grep quota-check || true) )"
[[ "${got}" == "quota-check openai.gpt-6.2-astra us-west-2" ]] && pass "preflight: the Codex check runs the quota check on its model and region" \
  || fail "preflight: the Codex check ran: '${got}'"
[[ "$( (eval "${WIZ_BR}"; for r in us-east-1 us-west-2 eu-west-1 eu-central-1 eu-north-1 ap-northeast-1 ap-southeast-1 us-east-2 ap-south-1; do printf '%s ' "$(bedrock_region_for "$r")"; done) )" \
   == "us-east-1 us-west-2 eu-west-1 eu-central-1 eu-north-1 ap-northeast-1 ap-southeast-1 us-east-1 us-east-1 " ]] \
  && pass "bedrock_region_for: a Bedrock region is kept, any other becomes us-east-1" || fail "bedrock_region_for maps a region wrongly"
grep -q 'BEDROCK_REGION="$(bedrock_region_for "$DEPLOY_REGION")"' "${WIZARD}" \
  && pass "the stack's BedrockRegion comes from the same mapping" || fail "build_deploy_params does not use bedrock_region_for"
bash "${INSTALL}" --help 2>/dev/null | grep -q "codex-cli+bedrock $( (source "${HARNESS_SH}"; kirocrew_harness_default_model codex-cli bedrock) )," \
  && pass "pack help names the pack's own codex-cli on bedrock default" || fail "pack help names another codex-cli on bedrock default"

# The model step itself, with gum stubbed. wiz_model HARNESS ACCESS PICK [MODEL_FLAG] [AUTO_YES]
# prints "<model>|<what the model step showed>". PICK is the 1-based entry of
# the model list to take; 0 presses Enter (takes the preselected entry).
WIZ_COLLECT="$(sed -n '/^collect_kirocrew_harness() {/,/^}/p' "${WIZARD}")"
wiz_model() {
  ( eval "${WIZ_BLOCK}"; eval "${WIZ_BR}"; eval "${WIZ_COLLECT}"
    ok() { :; }; info() { :; }; GUM=gum; shown=""; DEPLOY_REGION="${WIZ_DEPLOY_REGION:-eu-west-1}"
    _warn_codex_model_throttled() { echo "$1@$2" >> "${WIZ_PROBED}"; }
    AUTO_YES="${5:-false}"; PROFILE_NAME=""; PRESELECT_PACK=""; pick="$3"
    _KC_FLAG_HARNESS="$1"; _KC_FLAG_HARNESS_ACCESS="$2"; _KC_FLAG_HARNESS_MODEL="${4:-}"
    _gum_or_die() {  # VAR gum choose --header H --selected S CHOICE...
      local var="$1" selected="$7"; shift 7
      shown="list:$(IFS=,; echo "$*")"
      if [[ "${pick}" == "0" ]]; then printf -v "${var}" '%s' "${selected}"; else printf -v "${var}" '%s' "${!pick}"; fi
    }
    prompt() { shown="text:$3"; printf -v "$2" '%s' "$3"; }
    collect_kirocrew_harness >/dev/null
    echo "${KIROCREW_HARNESS_MODEL}|${shown}" )
}
WIZ_PROBED="$(mktemp)"
CC_LIST="list:Claude Sonnet 5.5 (default),Claude Opus 5.5,Claude Fable 5.2"
wiz_case() {  # wiz_case NAME WANT ARGS...
  local name="$1" want="$2" got; shift 2
  got="$(wiz_model "$@")"
  [[ "${got}" == "${want}" ]] && pass "wizard model step: ${name}" || fail "wizard model step: ${name}: got '${got}', want '${want}'"
}
wiz_case "Claude Code on Bedrock, Enter → Sonnet 5.5"   "us.anthropic.claude-sonnet-5-5|${CC_LIST}" claude-code bedrock 0
wiz_case "Claude Code on Bedrock, 2nd entry → Opus 5.5"  "us.anthropic.claude-opus-5-5|${CC_LIST}"   claude-code bedrock 2
wiz_case "Claude Code on Bedrock, 3rd entry → Fable 5.2" "us.anthropic.claude-fable-5-2|${CC_LIST}"  claude-code bedrock 3
wiz_case "Claude Code on Bedrock, -y → Sonnet 5.5, nothing asked" "us.anthropic.claude-sonnet-5-5|" claude-code bedrock 0 "" true
wiz_case "Claude Code on Bedrock, model flag kept, nothing asked" "us.anthropic.claude-haiku-4-5-20251001-v1:0|" claude-code bedrock 0 "us.anthropic.claude-haiku-4-5-20251001-v1:0"
wiz_case "Claude Code with login: free text, no Bedrock ids" "|text:"               claude-code login 0
CX_LIST="list:GPT-6.2 Sol (default),GPT-6.3 Astra (most expensive),GPT-6.2 Astra,GPT-6.1 Terra"
wiz_case "Codex on Bedrock, Enter → GPT-6.2 Sol"            "openai.gpt-6.2-sol|${CX_LIST}"   codex-cli bedrock 0
wiz_case "Codex on Bedrock, 2nd entry → GPT-6.3 Astra"      "openai.gpt-6.3-astra|${CX_LIST}" codex-cli bedrock 2
wiz_case "Codex on Bedrock, 3rd entry → GPT-6.2 Astra"      "openai.gpt-6.2-astra|${CX_LIST}" codex-cli bedrock 3
wiz_case "Codex on Bedrock, 4th entry → GPT-6.1 Terra"      "openai.gpt-6.1-terra|${CX_LIST}" codex-cli bedrock 4
wiz_case "Codex on Bedrock, -y → GPT-6.2 Sol, nothing asked" "openai.gpt-6.2-sol|" codex-cli bedrock 0 "" true
wiz_case "Codex on Bedrock, model flag kept, nothing asked" "openai.gpt-5.5|" codex-cli bedrock 0 "openai.gpt-5.5"
WIZ_DEPLOY_REGION=ap-south-1 wiz_model codex-cli bedrock 2 >/dev/null
[[ "$(tr '\n' ' ' < "${WIZ_PROBED}")" == "openai.gpt-6.2-sol@us-east-1 openai.gpt-6.3-astra@us-east-1 openai.gpt-6.2-astra@us-east-1 openai.gpt-6.1-terra@us-east-1 openai.gpt-6.3-astra@us-east-1 " ]] \
  && pass "wizard model step: a picked Codex model gets the quota check in the region Codex will call; Claude, -y and a model flag get none" \
  || fail "wizard model step: quota check ran for: $(tr '\n' ' ' < "${WIZ_PROBED}")"
rm -f "${WIZ_PROBED}"
wiz_case "Codex with login: free text, unchanged"           "gpt-5.4|text:gpt-5.4"   codex-cli login 0
wiz_case "Kiro CLI: no model step"                           "|"                      kiro-cli "" 0

# The harness step, with gum stubbed. wiz_harness PICK [HARNESS_FLAG] [AUTO_YES] [GUM_RC]
# prints "<harness>|<access>|<model>|<preselected harness entry>". PICK is a
# prefix of the harness entry to take; "" presses Enter there. Every later
# menu takes its preselected entry. An empty harness means Kiro CLI.
wiz_harness() {
  ( eval "${WIZ_BLOCK}"; eval "${WIZ_BR}"; eval "${WIZ_COLLECT}"
    ok() { :; }; info() { :; }; GUM=gum; preselected=""
    _warn_codex_model_throttled() { :; }
    AUTO_YES="${3:-false}"; PROFILE_NAME=""; PRESELECT_PACK=""; pick="$1"; gum_rc="${4:-0}"
    _KC_FLAG_HARNESS="${2:-}"; _KC_FLAG_HARNESS_ACCESS=""; _KC_FLAG_HARNESS_MODEL=""
    _gum_or_die() {  # VAR gum choose --header H --selected S CHOICE...
      local var="$1" header="$5" selected="$7" c; shift 7
      [[ "${gum_rc}" == "0" ]] || { printf -v "${var}" '%s' ""; return "${gum_rc}"; }
      printf -v "${var}" '%s' "${selected}"
      [[ "${header}" == "Which code harness"* ]] || return 0
      preselected="${selected}"
      [[ -n "${pick}" ]] || return 0
      for c in "$@"; do [[ "${c}" != "${pick}"* ]] || printf -v "${var}" '%s' "${c}"; done
    }
    prompt() { printf -v "$2" '%s' "$3"; }
    collect_kirocrew_harness >/dev/null
    echo "${KIROCREW_HARNESS}|${KIROCREW_HARNESS_ACCESS}|${KIROCREW_HARNESS_MODEL}|${preselected}" )
}
wiz_h_case() {  # wiz_h_case NAME WANT ARGS...
  local name="$1" want="$2" got; shift 2
  got="$(wiz_harness "$@")"
  [[ "${got}" == "${want}" ]] && pass "wizard harness step: ${name}" || fail "wizard harness step: ${name}: got '${got}', want '${want}'"
}
CC_PRE="Claude Code (default, experimental)"
wiz_h_case "Enter → Claude Code on Bedrock, Sonnet 5.5" "claude-code|bedrock|us.anthropic.claude-sonnet-5-5|${CC_PRE}" ""
wiz_h_case "Kiro agent picked by hand still works"        "|||${CC_PRE}"                                "Kiro agent"
wiz_h_case "Codex picked by hand still works"           "codex-cli|bedrock|openai.gpt-6.2-sol|${CC_PRE}"  "Codex"
wiz_h_case "menu fails (Escape) → the preselected Claude Code" "claude-code|bedrock|us.anthropic.claude-sonnet-5-5|" "" "" false 1
wiz_h_case "-y, no harness flag → Kiro CLI, nothing asked (headless default unchanged)" "|||" "" "" true
wiz_h_case "-y --kirocrew-harness kiro-cli → Kiro CLI, nothing asked"                  "kiro-cli|||" "" kiro-cli true
wiz_h_case "harness flag in the wizard → harness menu not shown" "codex-cli|bedrock|openai.gpt-6.2-sol|" "" codex-cli

# Where Codex calls its model. wiz_region MACHINE AUTO_YES FLAG ANSWER [HARNESS] [PACK]
# prints "<rc> <sent to the stack> <region Codex calls> <times asked>".
wiz_region() {
  ( eval "${WIZ_BLOCK}"; eval "${WIZ_BR}"; asked=0
    ok() { :; }; info() { :; }; warn() { :; }; fail() { echo "stop: $1"; exit 1; }
    confirm() { asked=$((asked+1)); [[ "${answer}" == "yes" ]]; }
    DEPLOY_REGION="$1"; REGION="$1"; AUTO_YES="$2"; CODEX_REGION_FLAG="$3"; answer="$4"
    KIROCREW_HARNESS="${5-codex-cli}"; KIROCREW_HARNESS_ACCESS=bedrock; KIROCREW_HARNESS_MODEL=""
    PACK_NAME="${6:-kirocrew}"; TROIKA_CODEX_MODEL=""
    resolve_codex_region; resolve_codex_region
    echo "0 ${CODEX_REGION:--} ${CODEX_MODEL_REGION:--} ${asked}" )
}
wr_case() {  # wr_case NAME WANT ARGS...
  local name="$1" want="$2" got; shift 2
  got="$(wiz_region "$@" || true)"
  [[ "${got}" == ${want} ]] && pass "wizard Codex region: ${name}" || fail "wizard Codex region: ${name}: got '${got}', want '${want}'"
}
wr_case "us-west-2 → us-east-1, nothing asked"              "0 - us-east-1 0"         us-west-2 false "" no
wr_case "us-west-2 with -y → us-east-1"                     "0 - us-east-1 0"         us-west-2 true  "" no
wr_case "Europe → asked once, yes is sent to the stack"     "0 us-east-1 us-east-1 1" eu-west-1 false "" yes
wr_case "Europe, no → ends before anything is built"        ""                        eu-west-1 false "" no
wr_case "Europe with -y → stops and names the flag"         "stop: *--codex-region us-east-1" eu-west-1 true "" no
wr_case "Europe with -y and the flag → goes on"             "0 us-east-1 us-east-1 0" eu-west-1 true us-east-1 no
wr_case "Canada is not the US → asked"                      "0 us-east-1 us-east-1 1" ca-central-1 false "" yes
wr_case "Troika in Europe with -y → stops"                  "stop: *openai.gpt-5.5*"  eu-west-1 true "" no "" troika
wr_case "Claude Code → no Codex region, flag not sent"      "0 - - 0"                 eu-west-1 true us-east-1 no claude-code
[[ "$( (eval "${WIZ_BR}"; AUTO_YES=true; PACK_NAME=""; PRESELECT_PACK=""; TROIKA_CODEX_MODEL=openai.gpt-5.5; codex_bedrock_model) )" == "" ]] \
  && pass "wizard Codex region: -y with no pack installs openclaw, so a Codex flag stops nothing" || fail "wizard Codex region: -y with no pack is taken for troika"
wr_case "another pack → no Codex region"                    "0 - - 0"                 eu-west-1 true "" no codex-cli openclaw

# Plumbing: wizard flag → CloudFormation parameter → bootstrap flag → pack config key.
TEMPLATE="${REPO_DIR}/deploy/cloudformation/template.yaml"
BOOTSTRAP="${REPO_DIR}/deploy/bootstrap.sh"
plumb=1
for triple in "kirocrew-harness:KirocrewHarness:harness" "kirocrew-harness-access:KirocrewHarnessAccess:harness-access" "kirocrew-harness-model:KirocrewHarnessModel:harness-model" "codex-region:CodexRegion:codex-region"; do
  IFS=: read -r flag param key <<< "${triple}"
  grep -qE -- "^[[:space:]]*--${flag}\)" "${WIZARD}"    || { plumb=0; fail "wizard does not parse --${flag}"; }
  grep -qE "^  ${param}:" "${TEMPLATE}"                 || { plumb=0; fail "template has no ${param} parameter"; }
  grep -qF -- "--${flag} " "${TEMPLATE}"                || { plumb=0; fail "template does not pass --${flag} to bootstrap"; }
  grep -qE -- "^[[:space:]]*--${flag}\)" "${BOOTSTRAP}" || { plumb=0; fail "bootstrap does not parse --${flag}"; }
  grep -qE "\"?${key}\"?:" "${BOOTSTRAP}"               || { plumb=0; fail "bootstrap does not write '${key}' to the pack config"; }
done
[[ "${plumb}" == "1" ]] && pass "harness choice flows wizard → template → bootstrap → pack config"
if python3 - "${TEMPLATE}" <<'PY' 2>/dev/null
import re, sys
t = open(sys.argv[1]).read()
for name in ("KirocrewHarness", "KirocrewHarnessAccess", "KirocrewHarnessModel", "CodexRegion"):
    m = re.search(r"^  %s:\n((?:    .*\n)+)" % name, t, re.M)
    assert m, name
    assert re.search(r"Default: (''|\"\")", m.group(1)), name + " default must be empty"
PY
then pass "template harness parameters default to empty (existing stacks unchanged)"
else fail "template harness parameters must default to empty"; fi

# ── Registry consistency ─────────────────────────────────────────────────────
header "dashboard.url (stack Lambda)"

# The on-instance command of the stack's dashboard-config Lambda, rendered the
# way its f-string renders it, then run with every outside command stubbed.
# Kiro Crew holds a config.json edited by hand, so the dashboard would refuse
# the stack's own host ("Host header not allowed.").
TEMPLATE="${REPO_DIR}/deploy/cloudformation/template.yaml"
DT="$(mktemp -d)"; mkdir -p "${DT}/bin" "${DT}/crew"
DASH_URL="https://d111example.cloudfront.net"
if python3 - "${TEMPLATE}" "${DASH_URL}" "${DT}" > "${DT}/size" 2>/dev/null <<'PY'
import re, sys, yaml
class Loader(yaml.SafeLoader): pass
Loader.add_multi_constructor("!", lambda loader, suffix, node: None)
template, url, out = sys.argv[1:4]
doc = yaml.load(open(template), Loader)
code = doc["Resources"]["KiroCrewDashboardConfigFunction"]["Properties"]["Code"]["ZipFile"]
compile(code, "index.py", "exec")
body = re.search(r'command = f"""(.*?)"""', code, re.S).group(1)
cmd = body.replace("{dashboard_url}", url).replace("{{", "{").replace("}}", "}")
cmd = cmd.encode().decode("unicode_escape").replace("/home/ec2-user/.kiro/crew", out + "/crew")
open(out + "/cmd.sh", "w").write(cmd)
print(len(code))
PY
then
  pass "dashboard Lambda code compiles and its instance command renders"
else
  fail "could not render the dashboard Lambda's instance command"
fi
if [[ "$(cat "${DT}/size" 2>/dev/null || echo 9999)" -le 4096 ]]; then
  pass "dashboard Lambda inline code fits CloudFormation's 4096 characters"
else
  fail "dashboard Lambda inline code is over 4096 characters: $(cat "${DT}/size")"
fi

cat > "${DT}/bin/sudo" <<'STUB'
#!/bin/bash
# sudo -u ec2-user bash -lc CMD
exec bash -c "$5"
STUB
cat > "${DT}/bin/kirocrew" <<'STUB'
#!/bin/bash
echo "kirocrew $*" >> "${DT}/calls"
# A held config.json makes Kiro Crew refuse the save.
[[ ! -s "${DT}/held" ]]
STUB
cat > "${DT}/bin/systemctl" <<'STUB'
#!/bin/bash
echo "systemctl $*" >> "${DT}/calls"
STUB
cat > "${DT}/bin/curl" <<'STUB'
#!/bin/bash
echo "curl $*" >> "${DT}/calls"
cat "${DT}/body"
STUB
printf '#!/bin/bash\n' > "${DT}/bin/sleep"; cp "${DT}/bin/sleep" "${DT}/bin/chown"
chmod +x "${DT}/bin/"*

# dashcfg_run HELD BODY — run the command; exit code in ${DT}/ec.
dashcfg_run() {
  : > "${DT}/calls"; printf '%s' "$1" > "${DT}/held"; printf '%s' "$2" > "${DT}/body"
  ( DT="${DT}" PATH="${DT}/bin:${PATH}" bash "${DT}/cmd.sh" >/dev/null 2>&1; echo $? > "${DT}/ec" ) || true
}
dash_has() { grep -qxF -- "$1" "${DT}/calls"; }

dashcfg_run "" "<!DOCTYPE html>"
if dash_has "kirocrew config set dashboard.url ${DASH_URL}" && ! grep -q "pending apply" "${DT}/calls" \
   && dash_has "systemctl restart kirocrew-gateway" && [[ "$(cat "${DT}/ec")" == "0" ]]; then
  pass "fresh box: dashboard.url goes through kirocrew config set, then the gateway restarts"
else
  fail "fresh box: expected kirocrew config set dashboard.url: $(tr '\n' ';' < "${DT}/calls")"
fi
if dash_has "curl -s -m 3 -H Host: ${DASH_URL#https://} 127.0.0.1:5476/"; then
  pass "the dashboard is asked with the stack's exact host"
else
  fail "the host check does not send the stack's exact host: $(tr '\n' ';' < "${DT}/calls")"
fi

dashcfg_run "held" "<!DOCTYPE html>"
if [[ "$(cat "${DT}/ec")" != "0" ]] && ! grep -q "pending apply" "${DT}/calls" && ! grep -q "^systemctl restart" "${DT}/calls"; then
  pass "a refused save fails the stack; held settings are left for the owner to review"
else
  fail "a refused kirocrew config set must fail the command: $(tr '\n' ';' < "${DT}/calls")"
fi

dashcfg_run "" "Host header not allowed."
if [[ "$(cat "${DT}/ec")" != "0" ]]; then
  pass "a dashboard that refuses its own host fails the stack (no dead link printed)"
else
  fail "a refused host must fail the Lambda's command"
fi
rm -rf "${DT}"

# ── Second run of the pack (repeat-safe steps) ───────────────────────────────
COMMON_SH="${REPO_DIR}/packs/common.sh"
RT="$(mktemp -d)"

header "second run: Kiro Crew step (pinned version already present)"
STEP9="$(sed -n '/^# ── Step 9:/,/^# Refresh PATH$/p' "${INSTALL}" | sed '$d')"
# crew_step_unit HAVE WANT — run step 9 with kirocrew/curl/sh stubbed; prints
# the installer call (if any) and the final KIROCREW_REPLACED.
crew_step_unit() {
  ( set -euo pipefail
    HOME="${RT}"; CHANNEL=stable; KIROCREW_VERSION="$2"; KIROCREW_HOME_OVERRIDE=""; KIROCREW_PY=""
    step() { :; }; ok() { :; }; log() { :; }; fail() { echo "FAIL $*"; exit 1; }
    curl() { :; }; rm() { :; }; sh() { echo "installer ${*:2}"; }
    if [[ -n "$1" ]]; then eval "kirocrew() { echo \"kirocrew $1\"; }"
    else command() { [[ "$2" != kirocrew ]] && builtin command "$@"; }; fi  # hide a real one
    eval "${STEP9}"
    echo "replaced=${KIROCREW_REPLACED}" )
}
if [[ -n "${STEP9}" && "$(crew_step_unit 0.15.0 0.15.0 | tr '\n' ';')" == "replaced=false;" ]]; then
  pass "pinned Kiro Crew already installed: upstream installer not run"
else
  fail "pinned Kiro Crew already installed, but: $(crew_step_unit 0.15.0 0.15.0 | tr '\n' ';')"
fi
if [[ "$(crew_step_unit 0.14.2 0.15.0 | tr '\n' ';')" == "installer --channel stable --version 0.15.0;replaced=true;" ]]; then
  pass "Kiro Crew below the pin: upgraded, gateway marked for restart"
else
  fail "Kiro Crew below the pin: $(crew_step_unit 0.14.2 0.15.0 | tr '\n' ';')"
fi
if [[ "$(crew_step_unit "" 0.15.0 | tr '\n' ';')" == "installer --channel stable --version 0.15.0;replaced=false;" ]]; then
  pass "no Kiro Crew on the box: installer runs, no restart asked (first install)"
else
  fail "first Kiro Crew install: $(crew_step_unit "" 0.15.0 | tr '\n' ';')"
fi
if [[ "$(crew_step_unit "broken" 0.15.0 | tr '\n' ';')" == "installer --channel stable --version 0.15.0;replaced=true;" ]]; then
  pass "Kiro Crew present with an unreadable version: reinstalled, gateway marked for restart"
else
  fail "Kiro Crew with an unreadable version: $(crew_step_unit "broken" 0.15.0 | tr '\n' ';')"
fi
if grep -q '\[\[ "${KIROCREW_REPLACED}" == "true" \]\] && gw_action=restart' "${INSTALL}" \
   && grep -q 'sudo systemctl "${gw_action}" kirocrew-gateway.service' "${INSTALL}"; then
  pass "gateway service is restarted after an upgrade, started otherwise"
else
  fail "gateway service start/restart choice not found in install.sh"
fi

header "second run: embedding model preload (model already present)"
STEP14="$(sed -n '/^# ── Step 14:/,/^# ── Step 14b:/p' "${INSTALL}" | sed '$d')"
# preload_unit — run step 14 with kirocrew stubbed; prints every kirocrew call.
preload_unit() {
  ( set -euo pipefail
    HOME="${RT}/home"; GATEWAY_PORT=5476
    step() { :; }; ok() { :; }; log() { :; }; warn() { :; }; sleep() { :; }
    kirocrew() { echo "kirocrew $*"; }; timeout() { shift; "$@"; }
    eval "${STEP14}" )
}
rm -rf "${RT}/home"; mkdir -p "${RT}/home/.kiro/crew/models"
truncate -s 501M "${RT}/home/.kiro/crew/models/model.bin"   # sparse: takes no disk space
if [[ -n "${STEP14}" && -z "$(preload_unit)" ]]; then
  pass "embedding model already present: no gateway is started for a preload"
else
  fail "embedding model present, but the preload step ran: $(preload_unit | tr '\n' ';')"
fi
rm -rf "${RT}/home"
if [[ "$(preload_unit)" == *"kirocrew gateway"* ]]; then
  pass "no embedding model yet: the preload still runs (first install)"
else
  fail "first install: the preload step did not run"
fi

header "second run: Telegram step (no hand edit of config.json)"
STEP15C="$(sed -n '/^# Step 15c:/,/^# ── Step 16:/p' "${INSTALL}" | sed '$d')"
# telegram_unit USER_ID — run step 15c with kirocrew stubbed; prints its calls on one line.
telegram_unit() {
  ( set -euo pipefail
    HOME="${RT}/tg"; KIROCREW_HOME="${RT}/tg/crew"; KIRO_USER="$(id -un)"
    PACK_ARG_TG_BOT_TOKEN="000:made-up"; PACK_ARG_TG_USER_ID="$1"
    step() { :; }; ok() { :; }; warn() { :; }; fail() { echo "FAIL $*"; exit 1; }
    kirocrew() { echo "kirocrew $*" >> "${RT}/tg/calls"; }
    eval "${STEP15C}" ) || return 1
  tr '\n' ';' < "${RT}/tg/calls"; : > "${RT}/tg/calls"
}
rm -rf "${RT}/tg"; mkdir -p "${RT}/tg"
tg_first="$(telegram_unit 42)"; tg_second="$(telegram_unit 42)"
if [[ "${tg_first}" == "kirocrew config set telegram.allowed_user_ids [42];kirocrew config set telegram.enabled true;" ]]; then
  pass "Telegram settings go through 'kirocrew config set' (a hand edit is held by Kiro Crew)"
else
  fail "Telegram step calls: ${tg_first}"
fi
if [[ ! -e "${RT}/tg/crew/config.json" ]] && ! grep -q 'jq .*telegram' "${INSTALL}"; then
  pass "Telegram step never writes config.json by hand"
else
  fail "Telegram step still writes config.json by hand"
fi
if [[ "${tg_second}" == "${tg_first}" && "$(grep -c '^TELEGRAM_BOT_TOKEN=' "${RT}/tg/crew/.env")" == "1" ]]; then
  pass "Telegram step twice: same calls, one TELEGRAM_BOT_TOKEN line in .env"
else
  fail "Telegram step twice: ${tg_second} / $(grep -c '^TELEGRAM_BOT_TOKEN=' "${RT}/tg/crew/.env" 2>/dev/null) token lines"
fi
if [[ "$(telegram_unit 'x]' 2>&1)" == FAIL* ]]; then
  pass "Telegram user id that is not a number is refused"
else
  fail "Telegram user id that is not a number was accepted"
fi
rm -rf "${RT}"

# ── AWS Agent Toolkit skills step (install_aws_toolkit_skills, common.sh) ────
# 'npx skills add' writes ./.agents, ./.claude and skills-lock.json into its
# working directory. Packs start in "/" under cloud-init and SSM, so the step
# must give it a directory of its own and copy the skills to the target.
# ── Tool links in ~/.local/bin (pack_link_tool, common.sh) ───────────────────
# ~/.local/bin is first on PATH in the pack. On a second run `command -v node`
# is the link the first run made, and linking it again pointed it at itself.
header "tool links: first run, re-run, self-link, tool missing"
LT="$(mktemp -d)"
mkdir -p "${LT}/real" "${LT}/link"
printf '#!/bin/sh\necho v26.0.0\n' > "${LT}/real/node"; chmod +x "${LT}/real/node"
# link_unit PATH — run pack_link_tool node ${LT}/link with that PATH; prints its exit code.
link_unit() {
  PATH="$1" /bin/bash -c 'set -uo pipefail; source "$1"; pack_link_tool node "$2"; echo "rc=$?"' _ "${COMMON_SH}" "${LT}/link" 2>&1
}
link_ok() { [[ "$(readlink "${LT}/link/node")" == "${LT}/real/node" && "$("${LT}/link/node" 2>&1)" == "v26.0.0" ]]; }
LPATH="${LT}/link:${LT}/real:/usr/bin:/bin"

if [[ "$(link_unit "${LPATH}")" == "rc=0" ]] && link_ok; then
  pass "first run: the link points at the real node and runs"
else
  fail "first run did not link node: $(ls -la "${LT}/link" | tr '\n' ' ')"
fi
if [[ "$(link_unit "${LPATH}")" == "rc=0" && "$(link_unit "${LPATH}")" == "rc=0" ]] && link_ok; then
  pass "second and third run, link already there and first on PATH: still points at the real node"
else
  fail "re-run broke the link: node -> $(readlink "${LT}/link/node")"
fi
ln -sfn "${LT}/link/node" "${LT}/link/node"
if [[ "$(link_unit "${LPATH}")" == "rc=0" ]] && link_ok; then
  pass "link points at itself (left by an earlier broken re-run): repaired"
else
  fail "self-link was not repaired: node -> $(readlink "${LT}/link/node")"
fi
ln -sfn "${LT}/gone/node" "${LT}/link/node"
if [[ "$(link_unit "${LPATH}")" == "rc=0" ]] && link_ok; then
  pass "dangling link: repaired"
else
  fail "dangling link was not repaired: node -> $(readlink "${LT}/link/node")"
fi
if [[ "$(link_unit "${LT}/link:/usr/bin:/bin")" == "rc=0" ]] && link_ok; then
  pass "node only reachable through the link: the working link is kept"
else
  fail "a working link was dropped: $(ls -la "${LT}/link" | tr '\n' ' ')"
fi
ln -sfn "${LT}/link/node" "${LT}/link/node"
if [[ "$(link_unit "${LT}/link:/usr/bin:/bin")" == "rc=1" && ! -L "${LT}/link/node" && ! -e "${LT}/link/node" ]]; then
  pass "node missing: exit 1, and a self-link is removed, not left to break PATH"
else
  fail "missing node was not handled: $(ls -la "${LT}/link" | tr '\n' ' ')"
fi
if [[ "$(link_unit "${LT}/link:/usr/bin:/bin")" == "rc=1" && ! -e "${LT}/link/node" ]]; then
  pass "node missing, no link: exit 1, nothing made"
else
  fail "missing node made something: $(ls -la "${LT}/link" | tr '\n' ' ')"
fi
printf '#!/bin/sh\necho own\n' > "${LT}/link/node"; chmod +x "${LT}/link/node"
if [[ "$(link_unit "${LPATH}")" == "rc=0" && ! -L "${LT}/link/node" && "$("${LT}/link/node")" == "own" ]]; then
  pass "a real file at the link's place is left alone"
else
  fail "a real file was replaced by a link"
fi
rm -rf "${LT}"

if ! grep -nE 'ln -s[a-z]* .*command -v|ln -s[a-z]* "\$\{_(node|pw)_bin\}"' "${INSTALL}" "${PACK_DIR}/harness.sh" \
   && grep -q 'pack_link_tool node "${_PW_LINK_DIR}"' "${INSTALL}" \
   && grep -q 'pack_link_tool playwright-cli "${_PW_LINK_DIR}"' "${INSTALL}" \
   && grep -q 'pack_link_tool "${name}" "${HOME}/.local/bin"' "${PACK_DIR}/harness.sh"; then
  pass "install.sh and harness.sh make their ~/.local/bin links through pack_link_tool only"
else
  fail "a ~/.local/bin link is still made from a plain 'command -v'"
fi
# The early repair, run as the pack runs it: a self-link and a dangling link go,
# a working link stays.
EARLY="$(sed -n '/^for _broken_link in/,/^done$/p' "${INSTALL}")"
ET="$(mktemp -d)"; mkdir -p "${ET}/.local/bin"
ln -s "${ET}/.local/bin/node" "${ET}/.local/bin/node"
ln -s "${ET}/gone" "${ET}/.local/bin/playwright-cli"
ln -s /bin/sh "${ET}/.local/bin/sh"
early_out="$(HOME="${ET}" /bin/bash -c 'set -euo pipefail; warn() { echo "warn: $1"; }; eval "$1"' _ "${EARLY}" 2>&1)" || early_out="failed: ${early_out}"
if [[ -n "${EARLY}" && ! -L "${ET}/.local/bin/node" && ! -L "${ET}/.local/bin/playwright-cli" && -L "${ET}/.local/bin/sh" ]] \
   && [[ "$(grep -c '^warn: Removed broken link' <<< "${early_out}")" == "2" ]] \
   && [[ "$(grep -n '^for _broken_link in' "${INSTALL}" | cut -d: -f1)" -lt "$(grep -n '^  if npm install -g' "${INSTALL}" | head -1 | cut -d: -f1)" ]]; then
  pass "a broken node or playwright-cli link is removed before the first step that needs node"
else
  fail "the early repair of ~/.local/bin/node is missing, wrong or too late: ${early_out}"
fi
rm -rf "${ET}"

header "skills step: working directory, user, re-run, HOME unset, failing npx"
ST="$(mktemp -d)"
# skills_unit NPX GIT TARGET [env args...] — run the step from ${ST}/start with
# npx and git stubbed. NPX: ok | fail | none. GIT: ok | fail.
# The npx stub records its working directory, user, HOME and arguments.
skills_unit() {
  local npx_mode="$1" git_mode="$2" target="$3"; shift 3
  rm -rf "${ST}/bin" "${ST}/npx.ran" "${ST}/git.ran" "${ST}/out" "${ST}/start"
  mkdir -p "${ST}/bin" "${ST}/start"
  if [[ "${npx_mode}" != "none" ]]; then
    cat > "${ST}/bin/npx" <<NPX
#!/usr/bin/env bash
{ echo "cwd=\$(pwd)"; echo "user=\$(id -un)"; echo "home=\${HOME:-}"; echo "args=\$*"; } > "${ST}/npx.ran"
echo "npm warn exec The following package was not found and will be installed: skills"
if [[ "${npx_mode}" == "fail" ]]; then
  for i in \$(seq 1 3000); do echo "EACCES: permission denied, mkdir '/.agents'" >&2; done
  exit 243
fi
mkdir -p .agents/skills/alpha .agents/skills/beta/references .claude/skills
echo "alpha from npx" > .agents/skills/alpha/SKILL.md
echo "beta from npx"  > .agents/skills/beta/SKILL.md
echo "ref" > .agents/skills/beta/references/notes.md
ln -s ../../.agents/skills/alpha .claude/skills/alpha
echo '{}' > skills-lock.json
NPX
    chmod +x "${ST}/bin/npx"
  fi
  cat > "${ST}/bin/git" <<GIT
#!/usr/bin/env bash
echo "git \$*" >> "${ST}/git.ran"
[[ "${git_mode}" == "ok" ]] || exit 128
if [[ "\$1" == "clone" ]]; then
  dest="\${@: -1}"
  mkdir -p "\${dest}/skills/core-skills/alpha" "\${dest}/skills/specialized-skills/data/gamma"
  echo "alpha from git" > "\${dest}/skills/core-skills/alpha/SKILL.md"
  echo "gamma from git" > "\${dest}/skills/specialized-skills/data/gamma/SKILL.md"
fi
GIT
  chmod +x "${ST}/bin/git"
  (cd "${ST}/start" && env "$@" PATH="${ST}/bin:/usr/bin:/bin" bash -c \
    'set -euo pipefail; source "$1"; install_aws_toolkit_skills "$2"' _ "${COMMON_SH}" "${target}") > "${ST}/out" 2>&1
}
skills_out() { { cat "${ST}/out" "${ST}/npx.ran" "${ST}/git.ran" 2>/dev/null || true; } | head -12 | tr '\n' ';'; }
ran() { sed -n "s/^$1=//p" "${ST}/npx.ran" 2>/dev/null; }

T1="${ST}/home/.kiro/skills"
if skills_unit ok ok "${T1}" HOME="${ST}/home" \
   && [[ "$(cat "${T1}/alpha/SKILL.md")" == "alpha from npx" && -f "${T1}/beta/references/notes.md" ]]; then
  pass "skills land in <target>/<skill-name>/SKILL.md"
else
  fail "skills did not land in the target: $(skills_out)"
fi
if [[ "$(ran cwd)" == "${T1}".staging.* && "$(ran cwd)" != "${ST}/start" ]]; then
  pass "npx runs in a staging directory beside the target, not in the caller's directory"
else
  fail "npx ran in the wrong directory: $(ran cwd)"
fi
if [[ -z "$(ls -A "${ST}/start")" ]] && ! compgen -G "${T1}.staging.*" > /dev/null \
   && [[ ! -e "${T1}/.agents" && ! -e "${T1}/skills-lock.json" ]]; then
  pass "nothing is left in the caller's directory, and the staging directory is removed"
else
  fail "the step left files behind: start=[$(ls -A "${ST}/start" | tr '\n' ' ')] $(ls -d "${T1}".staging.* 2>/dev/null)"
fi
if [[ "$(ran user)" == "$(id -un)" ]] && ! sed -n '/^install_aws_toolkit_skills()/,/^}/p' "${COMMON_SH}" | grep -q 'sudo'; then
  pass "npx runs as the pack's own user, without sudo"
else
  fail "npx ran as $(ran user), or the step uses sudo"
fi
if [[ "$(ran args)" =~ ^--yes\ skills(@[0-9.]+)?\ add\ aws/agent-toolkit-for-aws/skills\ --yes$ ]] && [[ ! -e "${ST}/git.ran" ]]; then
  pass "same source as before (aws/agent-toolkit-for-aws/skills); no git clone when npx works"
else
  fail "npx arguments changed, or git ran as well: $(skills_out)"
fi

# Target already there: an old copy of a toolkit skill, the user's own skill,
# and the folder tree earlier versions of this step left behind.
mkdir -p "${T1}/mine" "${T1}/core-skills/alpha"
echo "stale" > "${T1}/alpha/old-file.md"; echo "mine" > "${T1}/mine/SKILL.md"
echo "nested" > "${T1}/core-skills/alpha/SKILL.md"
if skills_unit ok ok "${T1}" HOME="${ST}/home" && skills_unit ok ok "${T1}" HOME="${ST}/home" \
   && [[ "$(cat "${T1}/alpha/SKILL.md")" == "alpha from npx" && ! -e "${T1}/alpha/old-file.md" ]] \
   && [[ "$(cat "${T1}/mine/SKILL.md")" == "mine" && ! -e "${T1}/core-skills" ]]; then
  pass "target already exists: toolkit skills replaced, other skills kept, old nested tree removed"
else
  fail "re-run over an existing target went wrong: $(ls -R "${T1}" | head -20 | tr '\n' ' ') $(skills_out)"
fi

# HOME unset, as cloud-init can leave it. npm and git need a HOME.
if skills_unit ok ok "${ST}/nohome/skills" -u HOME && [[ -f "${ST}/nohome/skills/alpha/SKILL.md" ]] \
   && [[ -n "$(ran home)" && "$(ran home)" == "$(getent passwd "$(id -u)" | cut -d: -f6)" ]]; then
  pass "HOME unset: npx gets the user's home from the passwd entry, skills still land in the target"
else
  fail "HOME unset was not handled: home=[$(ran home)] $(skills_out)"
fi
if skills_unit ok ok ".kiro/skills" -u HOME && [[ ! -e "${ST}/npx.ran" && -z "$(ls -A "${ST}/start")" ]] \
   && [[ "$(grep -c 'skipping' "${ST}/out")" == "1" ]]; then
  pass "a target that is not an absolute path (HOME was empty in the caller): one warning, nothing written, exit 0"
else
  fail "relative target was not refused cleanly: $(skills_out)"
fi

# npx fails with thousands of lines: one warning, then the git clone fallback.
T2="${ST}/home2/skills"
if skills_unit fail ok "${T2}" HOME="${ST}/home2" \
   && [[ "$(grep -c 'npx skills add failed (exit 243' "${ST}/out")" == "1" ]] \
   && [[ "$(grep -c 'EACCES' "${ST}/out")" -le 1 && "$(wc -l < "${ST}/out")" -lt 10 ]]; then
  pass "failing npx: reported once with its exit code and last line, not thousands of lines"
else
  fail "failing npx was not reported once: $(wc -l < "${ST}/out") lines; $(skills_out)"
fi
if [[ "$(cat "${T2}/alpha/SKILL.md" 2>/dev/null)" == "alpha from git" && -f "${T2}/gamma/SKILL.md" && ! -e "${T2}/core-skills" ]]; then
  pass "git clone fallback lands skills in the same flat layout"
else
  fail "fallback layout is wrong: $(ls -R "${T2}" 2>/dev/null | head -12 | tr '\n' ' ')"
fi
if skills_unit none ok "${ST}/home3/skills" HOME="${ST}/home3" && [[ -f "${ST}/home3/skills/gamma/SKILL.md" ]]; then
  pass "no npx on the box: git clone fallback, exit 0"
else
  fail "missing npx broke the step: $(skills_out)"
fi
if skills_unit fail fail "${ST}/home4/skills" HOME="${ST}/home4" \
   && [[ "$(grep -c 'git clone failed' "${ST}/out")" == "1" && -z "$(ls -A "${ST}/home4/skills")" ]] \
   && ! compgen -G "${ST}/home4/skills.staging.*" > /dev/null; then
  pass "npx and git both fail: two warnings, empty target, exit 0 (the pack goes on)"
else
  fail "double failure was not handled: $(skills_out)"
fi
rm -rf "${ST}"

# ── AWS CLI default profile (pack_aws_default_profile, common.sh) ────────────
# bootstrap exports AWS_PROFILE=default in /etc/profile.d/loki-aws.sh and
# ~/.bashrc. For personal_assistant it wrote no ~/.aws/config, so in a login
# shell `aws` stopped with "The config profile (default) could not be found".
header "AWS default profile: files written, each shell kind, re-run, old box"
AT="$(mktemp -d)"; mkdir -p "${AT}/bin" "${AT}/etc"
BOOTSTRAP="${REPO_DIR}/deploy/bootstrap.sh"
# The AWS CLI's own rule: a profile named in AWS_PROFILE must be in the config file.
cat > "${AT}/bin/aws" <<'STUB'
#!/bin/bash
cfg="${HOME}/.aws/config"
if [[ -n "${AWS_PROFILE:-}" ]] && ! grep -qE "^\[(profile )?${AWS_PROFILE}\]" "${cfg}" 2>/dev/null; then
  echo "The config profile (${AWS_PROFILE}) could not be found" >&2; exit 255
fi
echo "instance-role region=${AWS_DEFAULT_REGION:-$(sed -n 's/^region = //p' "${cfg}" 2>/dev/null | head -1)}"
STUB
chmod +x "${AT}/bin/aws"
# aws_render START_REGEX END_WORD — the AWS export lines of one bootstrap
# heredoc, rendered the way the heredoc renders them (REGION filled in).
aws_render() {
  REGION=us-west-2 /bin/bash -c 'eval "cat <<__EOF__
$(awk -v s="$1" -v e="$2" "\$0 ~ s {on=1; next} on && \$0 == e {exit} on" "$3" | grep "^export AWS_")
__EOF__"' _ "$1" "$2" "${BOOTSTRAP}"
}
aws_render 'cat > /etc/profile.d/loki-aws.sh' AWSPROFILE > "${AT}/etc/loki-aws.sh"
aws_render 'tee -a /home/ec2-user/.bashrc > /dev/null << ALIASES_BLOCK' ALIASES_BLOCK > "${AT}/etc/bashrc"
# aws_in KIND HOME — run `aws` the way that shell kind sees it.
aws_in() {
  local files=""
  case "$1" in
    login)     files="${AT}/etc/loki-aws.sh ${AT}/etc/bashrc" ;;  # sudo -iu ec2-user, an SSM session
    non-login) files="${AT}/etc/bashrc" ;;                        # bash started from a shell or a harness
    service)   files="" ;;                                        # systemd unit, SSM Run Command
  esac
  env -i HOME="$2" PATH="${AT}/bin:/usr/bin:/bin" /bin/bash -c 'for f in $1; do source "$f"; done; aws sts get-caller-identity' _ "${files}" 2>&1
}
# aws_profile_unit HOME — run the helper; prints its exit code.
aws_profile_unit() {
  HOME="$1" /bin/bash -c 'set -uo pipefail; source "$1"; pack_aws_default_profile; echo "rc=$?"' _ "${COMMON_SH}" 2>&1
}
AWS_ADDED=$'# LowKey: the profile AWS_PROFILE=default names. No keys: the instance role is used.\n[default]'
AWS_NOT_FOUND="The config profile (default) could not be found"
AWS_WORKS="instance-role region=us-west-2"

if grep -q '^export AWS_PROFILE=' "${AT}/etc/loki-aws.sh" && grep -q '^export AWS_PROFILE=' "${AT}/etc/bashrc" \
   && grep -qxF 'export AWS_DEFAULT_REGION="${AWS_DEFAULT_REGION:-us-west-2}"' "${AT}/etc/loki-aws.sh"; then
  pass "bootstrap's shell files still export AWS_PROFILE and the stack's region (unchanged)"
else
  fail "could not render bootstrap's shell files: $(cat "${AT}/etc/loki-aws.sh" "${AT}/etc/bashrc" | tr '\n' ' ')"
fi

mkdir -p "${AT}/old"
if [[ "$(aws_in login "${AT}/old")" == "${AWS_NOT_FOUND}" && "$(aws_in non-login "${AT}/old")" == "${AWS_NOT_FOUND}" \
   && "$(aws_in service "${AT}/old")" == "instance-role region=" ]]; then
  pass "box from before the fix: login and non-login shells fail, the service environment works"
else
  fail "old box not reproduced: login=$(aws_in login "${AT}/old") non-login=$(aws_in non-login "${AT}/old") service=$(aws_in service "${AT}/old")"
fi

if [[ "$(aws_profile_unit "${AT}/old")" == "rc=0" && "$(cat "${AT}/old/.aws/config")" == "${AWS_ADDED}" \
   && "$(stat -c '%a' "${AT}/old/.aws/config")" == "600" && "$(stat -c '%a' "${AT}/old/.aws")" == "700" \
   && "$(ls -A "${AT}/old/.aws")" == "config" ]]; then
  pass "pack run on that box: ~/.aws/config gets an empty [default], mode 600, and nothing else is written"
else
  fail "helper wrote: $(ls -lA "${AT}/old/.aws" 2>&1 | tr '\n' ' ') $(tr '\n' ' ' < "${AT}/old/.aws/config" 2>&1)"
fi
if ! grep -rqiE 'aws_access_key_id|aws_secret_access_key|aws_session_token|credential_process' "${AT}/old/.aws"; then
  pass "no key, token or credential command in ~/.aws (credentials stay with the instance role)"
else
  fail "~/.aws holds a credential setting"
fi
aws_all_ok=1
for kind in login non-login; do
  [[ "$(aws_in "${kind}" "${AT}/old")" == "${AWS_WORKS}" ]] || { aws_all_ok=0; fail "${kind} after the pack run: $(aws_in "${kind}" "${AT}/old")"; }
done
[[ "${aws_all_ok}" == "1" ]] && pass "after the pack run: aws works in a login shell and a non-login shell, region from the shell files"
if [[ "$(aws_in service "${AT}/old")" == "instance-role region=" ]]; then
  pass "after the pack run: the service environment works as before, and the file gives it no region of its own"
else
  fail "service environment after the pack run: $(aws_in service "${AT}/old")"
fi

AWS_CFG_SUM="$(sha256sum "${AT}/old/.aws/config")"
if [[ "$(aws_profile_unit "${AT}/old")" == "rc=0" && "$(aws_profile_unit "${AT}/old")" == "rc=0" \
   && "$(sha256sum "${AT}/old/.aws/config")" == "${AWS_CFG_SUM}" ]]; then
  pass "second and third run: the file is byte-for-byte the same (an existing [default] is never rewritten)"
else
  fail "re-run changed ~/.aws/config: $(tr '\n' ' ' < "${AT}/old/.aws/config")"
fi

mkdir -p "${AT}/own/.aws"; printf '[profile work]\nregion = eu-central-1' > "${AT}/own/.aws/config"
if [[ "$(aws_profile_unit "${AT}/own")" == "rc=0" \
   && "$(cat "${AT}/own/.aws/config")" == $'[profile work]\nregion = eu-central-1\n'"${AWS_ADDED}" \
   && "$(aws_in login "${AT}/own")" == "${AWS_WORKS}" ]]; then
  pass "config with the owner's own profile and no [default]: [default] is added, their profile is kept"
else
  fail "owner's config was not kept: $(tr '\n' ' ' < "${AT}/own/.aws/config")"
fi

# bootstrap's own step, cut out and run for the profile that used to be skipped.
mkdir -p "${AT}/fresh" "${AT}/builder/.aws"
printf '[default]\nregion = eu-west-1\noutput = json\n' > "${AT}/builder/.aws/config"
AWS_CFG_SUM="$(sha256sum "${AT}/builder/.aws/config")"
if [[ "$(aws_profile_unit "${AT}/builder")" == "rc=0" && "$(sha256sum "${AT}/builder/.aws/config")" == "${AWS_CFG_SUM}" ]]; then
  pass "box that already has [default] (builder, account_assistant, a fresh install): the pack run does not touch the file"
else
  fail "an existing [default] was changed: $(tr '\n' ' ' < "${AT}/builder/.aws/config")"
fi
awk '/^# ---- AWS CLI default profile ----$/ {on=1} /^# ---- Enable linger/ {on=0} on' "${BOOTSTRAP}" > "${AT}/aws-step.sh"
if [[ -s "${AT}/aws-step.sh" ]] \
   && OC_HOME="${AT}/fresh" REGION=us-west-2 PROFILE_NAME=personal_assistant /bin/bash -c 'set -euo pipefail; step() { :; }; ok() { :; }; info() { :; }; chown() { :; }; source "$1"' _ "${AT}/aws-step.sh" >/dev/null 2>&1 \
   && [[ "$(cat "${AT}/fresh/.aws/config")" == $'[default]\nregion = us-west-2\noutput = json' ]] \
   && [[ "$(stat -c '%a' "${AT}/fresh/.aws/config")" == "600" && "$(ls -A "${AT}/fresh/.aws")" == "config" ]] \
   && [[ "$(aws_in login "${AT}/fresh")" == "${AWS_WORKS}" ]]; then
  pass "fresh install, personal_assistant: bootstrap writes ~/.aws/config with the stack's region and a login shell works"
else
  fail "bootstrap's AWS CLI step did not write a default profile for personal_assistant"
fi
# bootstrap's step run again, and on a box whose config holds the owner's profile.
aws_bootstrap_step() {  # aws_bootstrap_step HOME
  OC_HOME="$1" REGION=us-west-2 PROFILE_NAME=personal_assistant /bin/bash -c 'set -euo pipefail; step() { :; }; ok() { :; }; info() { :; }; chown() { :; }; source "$1"' _ "${AT}/aws-step.sh" >/dev/null 2>&1
}
AWS_CFG_SUM="$(sha256sum "${AT}/fresh/.aws/config")"
mkdir -p "${AT}/sso/.aws"; printf '[profile work]\nsso_region = eu-central-1' > "${AT}/sso/.aws/config"  # no newline at the end
if aws_bootstrap_step "${AT}/fresh" && [[ "$(sha256sum "${AT}/fresh/.aws/config")" == "${AWS_CFG_SUM}" ]] \
   && aws_bootstrap_step "${AT}/sso" \
   && [[ "$(cat "${AT}/sso/.aws/config")" == $'[profile work]\nsso_region = eu-central-1\n[default]\nregion = us-west-2\noutput = json' ]]; then
  pass "bootstrap run again: the file is unchanged, and a config with the owner's own profile keeps it"
else
  fail "bootstrap's AWS CLI step rewrote an existing config: $(tr '\n' ' ' < "${AT}/sso/.aws/config")"
fi
# The repair has to come before the pack's first `aws` call (--from-secret),
# or a re-run from a login shell on an old box stops before it is repaired.
aws_fix_line="$(grep -nE '^if pack_aws_default_profile; then' "${INSTALL}" | head -1 | cut -d: -f1)"
aws_first_call="$(grep -nE '(^|[^[:alnum:]_"-])aws [a-z0-9-]+ [a-z]' "${INSTALL}" | grep -v '^[0-9]*:[[:space:]]*#' | head -1 | cut -d: -f1)"
if [[ -n "${aws_fix_line}" && -n "${aws_first_call}" && "${aws_fix_line}" -lt "${aws_first_call}" ]]; then
  pass "install.sh calls pack_aws_default_profile before its first aws call"
else
  fail "install.sh must call pack_aws_default_profile before its first aws call (helper line ${aws_fix_line:-none}, first aws call line ${aws_first_call:-none})"
fi
rm -rf "${AT}"

header "registry consistency"

if grep -q "^  kirocrew:" "${REPO_DIR}/packs/registry.yaml" 2>/dev/null; then
  pass "kirocrew listed in registry.yaml"
else
  fail "kirocrew NOT in registry.yaml"
fi

if python3 -c "
import json
d = json.load(open('${REPO_DIR}/packs/registry.json'))
assert 'kirocrew' in d.get('packs', {}), 'not in packs'
" 2>/dev/null; then
  pass "kirocrew listed in registry.json"
else
  fail "kirocrew NOT in registry.json"
fi

# ── Summary ──────────────────────────────────────────────────────────────────
printf "\n\033[1;36m────────────────────────────────────────\033[0m\n"
printf "  Passed: \033[0;32m%d\033[0m\n" "${passed}"
printf "  Failed: \033[0;31m%d\033[0m\n" "${failed}"
if [[ ${failed} -gt 0 ]]; then
  exit 1
fi
