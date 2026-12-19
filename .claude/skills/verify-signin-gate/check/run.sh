#!/usr/bin/env bash
# Run the sign-in gate check on the real packs/kirocrew/webui-auth-edge/index.js.
#   run.sh            full bounds (about half a minute)
#   run.sh --quick    smaller bounds (a few seconds)
#   run.sh --file <path-to-index.js>   check another copy of the handler (used by mutants.sh)
# The locked dependencies are installed once per package-lock.json and reused.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(git -C "$HERE" rev-parse --show-toplevel)"
SRC="${REPO_ROOT}/packs/kirocrew/webui-auth-edge"
INDEX="${SRC}/index.js"
SCALE=full
while [[ $# -gt 0 ]]; do
  case "$1" in
    --quick) SCALE=quick; shift ;;
    --file)  INDEX="$2"; shift 2 ;;
    *) echo "usage: run.sh [--quick] [--file <index.js>]" >&2; exit 2 ;;
  esac
done

command -v node >/dev/null || { echo "node is required (18 or later)" >&2; exit 2; }
command -v npm  >/dev/null || { echo "npm is required" >&2; exit 2; }

lock_hash="$(sha256sum "${SRC}/package-lock.json" | cut -c1-16)"
CACHE="${GATE_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/lowkey-signin-gate}/${lock_hash}"
if [[ ! -d "${CACHE}/node_modules/cognito-at-edge" ]]; then
  mkdir -p "$CACHE"
  cp "${SRC}/package.json" "${SRC}/package-lock.json" "${SRC}/.npmrc" "$CACHE/"
  (cd "$CACHE" && npm ci --omit=dev --no-audit --no-fund --loglevel=error)
fi
# Stand-in for the AWS SDK that the Lambda runtime provides. It answers the one
# Secrets Manager read from a value that gate-check.js sets.
mkdir -p "${CACHE}/node_modules/@aws-sdk/client-secrets-manager"
cat > "${CACHE}/node_modules/@aws-sdk/client-secrets-manager/index.js" <<'JS'
class SecretsManagerClient {
  async send() {
    const s = globalThis.__GATE_SECRET__;
    if (!s || s.fail) throw new Error('secret unreadable');
    return { SecretString: s.value };
  }
}
class GetSecretValueCommand { constructor(input) { this.input = input; } }
module.exports = { SecretsManagerClient, GetSecretValueCommand };
JS

RUN="$(mktemp -d "${CACHE}/run.XXXXXX")"
trap 'rm -rf "$RUN"' EXIT
cp "$INDEX" "${RUN}/index.js"
ln -s "${CACHE}/node_modules" "${RUN}/node_modules"

echo "sign-in gate check: $(realpath --relative-to="$REPO_ROOT" "$INDEX" 2>/dev/null || echo "$INDEX"), node $(node -v), cognito-at-edge $(node -p "require('${CACHE}/node_modules/cognito-at-edge/package.json').version")"
EDGE_DIR="$RUN" GATE_SCALE="$SCALE" node "${HERE}/gate-check.js"
