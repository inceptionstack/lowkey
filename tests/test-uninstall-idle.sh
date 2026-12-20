#!/usr/bin/env bash
# tests/test-uninstall-idle.sh — uninstall-idle.sh must remove on-instance scripts
# from the same home directory install-idle.sh uses (getent passwd), not /home/<user>.
# Run: bash tests/test-uninstall-idle.sh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
UNINSTALL="${SCRIPT_DIR}/bootstraps/optional/idle-shutdown/uninstall-idle.sh"

STUB_DIR="$(mktemp -d)"
trap 'rm -rf "$STUB_DIR"' EXIT

# Stub aws: returns the account id for sts get-caller-identity and empty output otherwise.
cat > "$STUB_DIR/aws" <<'EOF'
#!/usr/bin/env bash
if [[ "$1 $2" == "sts get-caller-identity" ]]; then echo "123456789012"; fi
exit 0
EOF
chmod +x "$STUB_DIR/aws"

# The script requires jq to be installed; --dry-run never calls it, so a no-op stub
# is enough when jq is missing from this machine.
if ! command -v jq >/dev/null 2>&1; then
  printf '#!/usr/bin/env bash\nexit 0\n' > "$STUB_DIR/jq"
  chmod +x "$STUB_DIR/jq"
fi

# Run as root's install: SUDO_USER=root, so the loop must resolve root's home via getent (/root).
OUT="$(PATH="$STUB_DIR:$PATH" SUDO_USER=root bash "$UNINSTALL" --instance-id i-0123456789abcdef0 --dry-run 2>&1)" || true

if [[ "$OUT" == *"/home/root/"* ]]; then
  echo "FAIL: uninstall-idle still targets /home/root/ for user root; install uses getent home /root"
  exit 1
fi

if [[ "$OUT" != *"/root/.openclaw/workspace/idle-check.sh"* ]]; then
  echo "FAIL: expected removal of /root/.openclaw/workspace/idle-check.sh"
  echo "$OUT"
  exit 1
fi

echo "PASS: uninstall-idle removes scripts from the getent home for root"
