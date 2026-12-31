#!/usr/bin/env bash
# tests/test-idle-check-region.sh — idle-check.sh must use IDLE_REGION for AWS calls.
#
# Runs idle-check.sh past the idle decision with stub python3, curl and aws on
# PATH. The stub aws records its arguments. The test asserts that the
# stop-instances call goes to IDLE_REGION (eu-west-1 here), not us-east-1.
#
# No AWS required. Run standalone or via CI (discovered by pack-tests.yml).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
IDLE_SH="$REPO_ROOT/bootstraps/optional/idle-shutdown/idle-check.sh"

if [[ ! -f "$IDLE_SH" ]]; then
  echo "FAIL: idle-check.sh not found at $IDLE_SH" >&2
  exit 1
fi

RED='\033[0;31m'; GREEN='\033[0;32m'; BOLD='\033[1m'; NC='\033[0m'
PASS=0; FAIL=0

pass() { printf "${GREEN}  \xE2\x9C\x93${NC} %s\n" "$1"; PASS=$((PASS + 1)); }
fail() { printf "${RED}  \xE2\x9C\x97${NC} %s\n" "$1"; FAIL=$((FAIL + 1)); }

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
BIN="$TMP/bin"
HOME_DIR="$TMP/home"
mkdir -p "$BIN" "$HOME_DIR"
AWS_LOG="$TMP/aws.log"

# Stub python3: answers the idle-check.py modes the script asks for (the first
# argument is the idle-check.py path), so the script reaches the "alert already
# sent -> shut down" branch.
cat > "$BIN/python3" <<'STUB'
#!/usr/bin/env bash
case " $* " in
  *" --idle-hours "*)      echo "5.0 2026-01-01T00:00:00Z 0 0" ;;
  *" --should-shutdown "*) echo "yes" ;;
  *" --uptime-hours "*)    echo "5.0" ;;
  *" --float-lt "*)        echo "no" ;;
  *" --get-state "*)       echo "true" ;;
  *)                       exit 0 ;;
esac
STUB

# Stub curl: every call returns an instance id (metadata token and instance-id).
cat > "$BIN/curl" <<'STUB'
#!/usr/bin/env bash
echo "i-0123456789abcdef0"
STUB

# Stub aws: record the arguments of each call.
cat > "$BIN/aws" <<STUB
#!/usr/bin/env bash
echo "\$*" >> "$AWS_LOG"
STUB

chmod +x "$BIN/python3" "$BIN/curl" "$BIN/aws"

printf "${BOLD}idle-check.sh region handling${NC}\n"

IDLE_REGION="eu-west-1" HOME="$HOME_DIR" PATH="$BIN:$PATH" \
  bash "$IDLE_SH" > /dev/null 2>&1 || true

STOP_LINE="$(grep 'stop-instances' "$AWS_LOG" 2>/dev/null || true)"
if [[ -z "$STOP_LINE" ]]; then
  fail "idle-check.sh called stop-instances (no aws call recorded)"
elif [[ "$STOP_LINE" == *"--region eu-west-1"* ]]; then
  pass "stop-instances uses IDLE_REGION (eu-west-1)"
else
  fail "stop-instances sent to region us-east-1, expected eu-west-1 ($STOP_LINE)"
fi

# Install path: install-idle.sh must substitute ${REGION} into the unit, and the
# unit must export IDLE_REGION so idle-check.sh sees the --region value.
INSTALL_SH="$REPO_ROOT/bootstraps/optional/idle-shutdown/install-idle.sh"
UNIT_SRC="$REPO_ROOT/bootstraps/optional/idle-shutdown/systemd/idle-check.service"

printf "\n${BOLD}install path (install-idle.sh + systemd unit)${NC}\n"

if grep -Fq -- '-e "s|\${REGION}|${REGION}|g"' "$INSTALL_SH"; then
  pass "install-idle.sh substitutes \${REGION} into the unit"
else
  fail "install-idle.sh does not substitute \${REGION} into the unit"
fi

# Render the unit the same way install-idle.sh does (its sed expressions) with
# --region eu-west-1, then check the rendered unit carries IDLE_REGION.
RENDERED="$(sed -e "s|\${INSTALL_USER}|tester|g" \
  -e "s|\${INSTALL_HOME}|$HOME_DIR|g" \
  -e "s|\${REGION}|eu-west-1|g" "$UNIT_SRC")"
if grep -Fxq "Environment=IDLE_REGION=eu-west-1" <<< "$RENDERED"; then
  pass "rendered unit sets Environment=IDLE_REGION=eu-west-1"
else
  fail "rendered unit does not set Environment=IDLE_REGION=eu-west-1"
fi

printf "\n%d passed, %d failed\n" "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
