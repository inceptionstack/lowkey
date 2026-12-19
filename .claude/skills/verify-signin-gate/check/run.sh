#!/usr/bin/env bash
# Run the sign-in gate check on the real packs/kirocrew/webui-auth-edge/index.js.
#   run.sh            full bounds (about 45 seconds)
#   run.sh --quick    smaller bounds (a few seconds)
#   run.sh --file <path-to-index.js>   check another copy of the handler (used by mutants.sh)
# Exit codes: 0 pass, 1 a promise is broken, 2 the checker could not run,
# 3 a partial run (GATE_ONLY) held. Only 0 is a pass.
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
    --file)  [[ $# -ge 2 ]] || { echo "run.sh: --file needs a path" >&2; exit 2; }
             INDEX="$2"; shift 2 ;;
    *) echo "usage: run.sh [--quick] [--file <index.js>]" >&2; exit 2 ;;
  esac
done

[[ -f "$INDEX" ]] || { echo "run.sh: no such file: $INDEX" >&2; exit 2; }
command -v node >/dev/null || { echo "node is required (18 or later)" >&2; exit 2; }
command -v npm  >/dev/null || { echo "npm is required" >&2; exit 2; }

if command -v sha256sum >/dev/null; then
  lock_hash="$(sha256sum "${SRC}/package-lock.json" | cut -c1-16)"
else
  lock_hash="$(shasum -a 256 "${SRC}/package-lock.json" | cut -c1-16)"    # macOS
fi
CACHE="${GATE_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/lowkey-signin-gate}/${lock_hash}"
# One install per lock file hash, shared by all runs. A lock folder (mkdir is
# atomic) lets exactly one run install; the others wait for the marker, which
# is written only after a complete install. A cache without a marker is never
# used, and nothing deletes a cache that has one.
MARKER="${CACHE}/.installed"
LOCK="${CACHE}.lock"
HELD=0
RUN=""
cleanup() {
  [[ -z "$RUN" ]] || rm -rf "$RUN"
  [[ "$HELD" == "0" ]] || rmdir "$LOCK" 2>/dev/null || true
}
trap cleanup EXIT
if [[ ! -f "$MARKER" ]]; then
  mkdir -p "$(dirname "$CACHE")"
  waited=0
  until [[ -f "$MARKER" ]]; do
    if mkdir "$LOCK" 2>/dev/null; then HELD=1; break; fi
    # A lock older than 10 minutes belongs to a run that was killed.
    if [[ -n "$(find "$LOCK" -maxdepth 0 -mmin +10 2>/dev/null)" ]]; then rmdir "$LOCK" 2>/dev/null || true; continue; fi
    sleep 1; waited=$((waited + 1))
    [[ "$waited" -lt 300 ]] || { echo "run.sh: another run has held ${LOCK} for 5 minutes" >&2; exit 2; }
  done
  # Holding the lock, look again: another run may have finished the install
  # between our last look and our mkdir.
  if [[ "$HELD" == "1" && ! -f "$MARKER" ]]; then
    rm -rf "$CACHE"; mkdir -p "$CACHE"
    cp "${SRC}/package.json" "${SRC}/package-lock.json" "${SRC}/.npmrc" "$CACHE/"
    (cd "$CACHE" && npm ci --omit=dev --no-audit --no-fund --loglevel=error) \
      || { rm -rf "$CACHE"; echo "run.sh: npm ci failed" >&2; exit 2; }
    # Stand-in for the AWS SDK that the Lambda runtime provides. It answers the
    # one Secrets Manager read from a value that gate-check.js sets.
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
    touch "$MARKER"
  fi
  [[ "$HELD" == "0" ]] || { rmdir "$LOCK" 2>/dev/null || true; HELD=0; }
fi
# Run folders that a killed run left behind.
find "$CACHE" -maxdepth 1 -name 'run.*' -type d -mmin +60 -exec rm -rf {} + 2>/dev/null || true

RUN="$(mktemp -d "${CACHE}/run.XXXXXX")"
cp "$INDEX" "${RUN}/index.js"
ln -s "${CACHE}/node_modules" "${RUN}/node_modules"

echo "sign-in gate check: $(realpath --relative-to="$REPO_ROOT" "$INDEX" 2>/dev/null || echo "$INDEX"), node $(node -v), cognito-at-edge $(node -p "require('${CACHE}/node_modules/cognito-at-edge/package.json').version" 2>/dev/null || echo unknown)"
# Exit codes: 0 pass, 1 a promise is broken, 2 the checker could not run, 3 partial run (GATE_ONLY).
EDGE_DIR="$RUN" GATE_SCALE="$SCALE" node "${HERE}/gate-check.js"
