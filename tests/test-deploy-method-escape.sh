#!/usr/bin/env bash
# tests/test-deploy-method-escape.sh — Escape in the "Deployment method" gum menu
# must fall back to the default instead of aborting the installer under set -e.
# Run: bash tests/test-deploy-method-escape.sh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
INSTALL_SH="${SCRIPT_DIR}/install.sh"

TMPDIR=$(mktemp -d)
trap 'rm -rf "$TMPDIR"' EXIT

# Extract the two functions under test from install.sh (avoids running the installer).
awk '/^_gum_or_die\(\) \{/,/^\}/' "$INSTALL_SH" > "$TMPDIR/functions.sh"
awk '/^choose_deploy_method\(\) \{/,/^\}/' "$INSTALL_SH" >> "$TMPDIR/functions.sh"
# CI and this sandbox have no controlling tty; the stub ignores stdin anyway.
sed -i 's|< /dev/tty|< /dev/null|' "$TMPDIR/functions.sh"

cat > "$TMPDIR/run.sh" << 'RUN'
#!/usr/bin/env bash
set -euo pipefail
NC="" RED="" GREEN="" YELLOW="" BLUE="" CYAN="" BOLD="" DIM="" MAGENTA=""
DEPLOY_CFN_CONSOLE=1
DEPLOY_CFN_CLI=2
PRESELECT_METHOD=""
DEPLOY_METHOD=""
step() { :; }
ok() { :; }
info() { :; }
cleanup_on_interrupt() { exit 130; }
# Stub gum: behaves like pressing Escape (exit 1, no output).
fake_gum_escape() { return 1; }
GUM="fake_gum_escape"
source "$1"
choose_deploy_method
echo "DEPLOY_METHOD=${DEPLOY_METHOD}"
RUN

set +e
OUT=$(bash "$TMPDIR/run.sh" "$TMPDIR/functions.sh" 2>&1)
RC=$?
set -e

PASS=0
FAIL=0
if [[ $RC -eq 0 && "$OUT" == *"DEPLOY_METHOD=2"* ]]; then
  echo "  ✓ Escape at Deployment method falls back to CloudFormation CLI"
  PASS=1
else
  echo "  ✗ Escape at Deployment method aborted the installer"
  echo "    exit code: ${RC}"
  echo "    output: ${OUT}"
fi

if [[ $PASS -eq 1 ]]; then
  echo "All tests passed."
  exit 0
fi
echo "Test failed."
exit 1
