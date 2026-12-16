#!/usr/bin/env bash
# tests/test-interrupt.sh — Ctrl-C stops the installer once and cleanly.
# Runs cleanup_on_interrupt() from install.sh the three ways it is reached:
# called after gum returns 130 (Ctrl-C at a question), from the INT trap, and
# from the TERM trap. Each must exit 130, say "Cancelled" once, and delete the
# registered secret temp file. Before the fix the handler signalled its own
# process group with its trap still set, re-entered itself about 2500 times and
# bash died with a segmentation fault (exit 139).
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
INSTALL_SH="${REPO_ROOT}/install.sh"

PASS=0
FAIL=0
pass() { printf '  ✓ %s\n' "$1"; PASS=$((PASS + 1)); }
fail_test() { printf '  ✗ %s\n' "$1"; FAIL=$((FAIL + 1)); }
assert_eq() {
  local description="$1" expected="$2" actual="$3"
  if [[ "$expected" == "$actual" ]]; then
    pass "$description"
  else
    fail_test "$description (expected: $expected, actual: $actual)"
  fi
}

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# child.sh <how>: the installer's own handler and traps, then one interrupt.
{
  printf 'set -euo pipefail\n_SECRET_TMP_FILES=""\n'
  sed -n '/^register_secret_tmpfile() {/,/^}/p' "$INSTALL_SH"
  sed -n '/^purge_secret_tmpfiles() {/,/^}/p' "$INSTALL_SH"
  sed -n '/^cleanup_on_interrupt() {/,/^}/p' "$INSTALL_SH"
  cat <<'CHILD'
trap cleanup_on_interrupt INT TERM
trap 'echo "$?" > "$WORK/rc"' EXIT
register_secret_tmpfile "$WORK/secret"
case "$1" in
  call) cleanup_on_interrupt ;;
  INT|TERM) kill -s "$1" $$; sleep 5 ;;
esac
echo "went on" > "$WORK/went-on"
CHILD
} > "${WORK}/child.sh"

# run_case <how> <leader|member>
#   leader: the installer leads its process group, as `bash install.sh` does.
#   member: it does not, as in `curl ... | bash`, so the handler falls back to
#           `kill 0`. That also ends the wrapper here, which is expected.
run_case() {
  local how="$1" group="$2" label="$1, group $2" i
  rm -f "${WORK}/rc" "${WORK}/went-on"
  echo "token" > "${WORK}/secret"
  set -m   # give the background job its own process group
  if [[ "$group" == "leader" ]]; then
    WORK="$WORK" bash "${WORK}/child.sh" "$how" > "${WORK}/out" 2>&1 &
  else
    WORK="$WORK" bash -c 'bash "$WORK/child.sh" "$1"; true' _ "$how" > "${WORK}/out" 2>&1 &
  fi
  wait $! 2>/dev/null || true
  set +m
  # In the member case the wrapper can end a moment before the installer does.
  for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25; do
    [[ -s "${WORK}/rc" ]] && break
    sleep 0.2
  done
  assert_eq "${label}: exit code 130" "130" "$(cat "${WORK}/rc" 2>/dev/null || echo "no exit trap ran")"
  assert_eq "${label}: says Cancelled once" "1" "$(grep -c 'Cancelled' "${WORK}/out" || true)"
  assert_eq "${label}: secret temp file deleted" "no" "$([[ -e "${WORK}/secret" ]] && echo yes || echo no)"
  assert_eq "${label}: nothing ran after it" "no" "$([[ -e "${WORK}/went-on" ]] && echo yes || echo no)"
}

echo "cleanup_on_interrupt"
for group in leader member; do
  for how in call INT TERM; do
    run_case "$how" "$group"
  done
done

echo ""
echo "Results: ${PASS} passed, ${FAIL} failed"
[[ $FAIL -eq 0 ]]
