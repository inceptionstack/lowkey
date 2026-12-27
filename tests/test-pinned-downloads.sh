#!/usr/bin/env bash
# tests/test-pinned-downloads.sh — download_verified and install_uv in
# packs/common.sh: a file with the wrong sha256 is never kept or installed.
# No network. Run standalone or via CI (discovered by pack-tests.yml).
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
passed=0; failed=0
pass() { printf '  \033[0;32m✓\033[0m %s\n' "$1"; passed=$((passed+1)); }
fail() { printf '  \033[0;31m✗\033[0m %s\n' "$1"; failed=$((failed+1)); }
T="$(mktemp -d)"; trap 'rm -rf "${T}"' EXIT
mkdir -p "${T}/bin" "${T}/home"
# A fake curl that writes "payload" to the file after -o.
printf '#!/usr/bin/env bash\nwhile [[ $# -gt 0 ]]; do [[ "$1" == "-o" ]] && out="$2"; shift; done\nprintf payload > "${out}"\n' > "${T}/bin/curl"
chmod +x "${T}/bin/curl"
run() { env -i HOME="${T}/home" PATH="${T}/bin:/usr/bin:/bin" bash -c "set -euo pipefail; source '${REPO_DIR}/packs/common.sh'; $1" > "${T}/out" 2>&1; }
SUM="$(printf payload | sha256sum | cut -d' ' -f1)"

if run "download_verified http://x/f ${SUM} '${T}/good'" && [[ "$(cat "${T}/good")" == "payload" ]]; then
  pass "right sha256: the file is kept"
else fail "right sha256 was refused: $(cat "${T}/out")"; fi

if ! run "download_verified http://x/f ${SUM/?/x} '${T}/bad'" && [[ ! -e "${T}/bad" ]]; then
  pass "wrong sha256: returns non-zero and leaves no file"
else fail "wrong sha256 was accepted"; fi

if ! run "install_uv" && [[ ! -e "${T}/home/.local/bin/uv" ]] && grep -q "checksum mismatch" "${T}/out"; then
  pass "install_uv installs nothing when the sha256 is wrong"
else fail "install_uv with a wrong download: $(cat "${T}/out")"; fi

printf '#!/bin/sh\necho uv 9\n' > "${T}/bin/uv"; chmod +x "${T}/bin/uv"
if run "install_uv" && ! grep -q "Installing uv" "${T}/out"; then
  pass "install_uv leaves a uv that is already there"
else fail "install_uv did not keep the uv on PATH: $(cat "${T}/out")"; fi

printf '\n  Passed: %d  Failed: %d\n' "${passed}" "${failed}"
[[ ${failed} -eq 0 ]]
