#!/usr/bin/env bash
# tests/test-dashboard-link.sh — the installer shows the dashboard login link,
# and the link never passes through Run Command in a readable form.
# No AWS: `aws` is a stub that runs the sent script here, with a stub kirocrew.
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
PASS=0; FAIL=0
check() { if [[ "$2" == "$3" ]]; then echo "  ok: $1"; PASS=$((PASS + 1)); else echo "  FAIL: $1: got '$2', want '$3'"; FAIL=$((FAIL + 1)); fi; }

# The functions under test, cut out of install.sh.
sed -n '/^_SECRET_TMP_FILES=""/,/^# Ctrl-C/p' "$REPO_ROOT/install.sh" > "$TMP/fn.sh"
sed -n '/^# Sets DASH_TOKEN/,/^}/p' "$REPO_ROOT/install.sh" >> "$TMP/fn.sh"

JWT="eyJhbGciOiJIUzI1NiJ9.$(printf 'payload%.0s' {1..60}).c2lnbmF0dXJl-_x"
mkdir "$TMP/bin"
# Stands for: sudo -u ec2-user bash -lc "kirocrew token --ttl 24h"
cat > "$TMP/bin/sudo" <<'S'
#!/usr/bin/env bash
[[ "$*" == '-u ec2-user bash -lc kirocrew token --ttl 24h' ]] || { echo "unexpected: $*"; exit 1; }
[[ "${BOX_FAILS:-}" == 1 ]] && { echo "gateway is down" >&2; exit 1; }
printf 'Local:  http://localhost:5476/?token=%s\nPublic: https://x.example/?token=%s\n' "$JWT" "$JWT"
S
chmod +x "$TMP/bin/sudo"

cat > "$TMP/run.sh" <<'S'
set -euo pipefail
INSTANCE_ID=i-1 DEPLOY_REGION=us-east-1
_ilog() { echo "$*" >> "$T/log"; }
log_register_secret() { :; }
sleep() { :; }
[[ "$MODE" != box-fails ]] || export BOX_FAILS=1
if [[ "$MODE" == no-openssl ]]; then
  command() { [[ "$*" == "-v openssl" ]] && return 1; builtin command "$@"; }
fi
# Everything AWS sees or keeps goes to $T/seen.
aws() {
  echo "$*" >> "$T/seen"
  case "$2" in
    send-command)
      [[ "$MODE" != send-fails ]] || return 1
      while [[ "$1" != --parameters ]]; do shift; done
      jq -r '.commands[]' <<< "$2" > "$T/script"
      bash "$T/script" > "$T/out" 2>> "$T/seen" || true
      echo cmd-1 ;;
    get-command-invocation)
      case "$*" in
        *"--query Status"*) echo Success ;;
        *) if [[ "$MODE" == garbled ]]; then echo garbage; else tee -a "$T/seen" < "$T/out"; fi ;;
      esac ;;
  esac
}
source "$T/fn.sh"
fetch_dashboard_token
files="$_SECRET_TMP_FILES"
purge_secret_tmpfiles
while IFS= read -r f; do [[ -z "$f" || ! -e "$f" ]] || echo "left behind: $f"; done <<< "$files"
printf '%s' "$DASH_TOKEN"
S

# run <mode>: prints the token that the installer got.
run() {
  : > "$TMP/seen"; : > "$TMP/log"; : > "$TMP/script"
  MODE="$1" JWT="$JWT" T="$TMP" PATH="$TMP/bin:$PATH" bash "$TMP/run.sh"
}
yes_if() { if "$@"; then echo yes; else echo no; fi; }

echo "dashboard login link"
check "the installer gets the token" "$(run ok)" "$JWT"
check "nothing that AWS keeps holds the token" "$(grep -c "$JWT" "$TMP/seen")" 0
check "what comes back is encrypted" "$(grep -c 'BEGIN PKCS7' "$TMP/seen")" 1
check "only a certificate is sent, no private key" \
  "$(sed -n 's/^echo \([^ ]*\) .*/\1/p' "$TMP/script" | base64 -d | grep -- '-----BEGIN')" "-----BEGIN CERTIFICATE-----"
cp "$TMP/script" "$TMP/first"
run ok > /dev/null
check "a second run uses a new key" "$(yes_if cmp -s "$TMP/first" "$TMP/script")" no
for mode in box-fails send-fails garbled no-openssl; do
  check "${mode}: no token, no error, nothing left behind" "$(run "$mode"; echo "rc=$?")" "rc=0"
done

check "without a token the screen says what to run on the box" \
  "$(grep -c 'To get one, run this on the box' "$REPO_ROOT/install.sh")" 1
check "no Run Command prints the install log unmasked" \
  "$(grep -c 'commands=\["cat /var/log' "$REPO_ROOT/install.sh")" 0

echo "passed: $PASS, failed: $FAIL"
[[ "$FAIL" -eq 0 ]]
