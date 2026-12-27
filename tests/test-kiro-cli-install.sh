#!/usr/bin/env bash
# tests/test-kiro-cli-install.sh — kiro_cli_install in packs/common.sh: which
# version it installs, and what it does on a box that already has Kiro CLI.
# No network, no AWS. Run standalone or via CI (discovered by pack-tests.yml).
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
COMMON_SH="${REPO_DIR}/packs/common.sh"
PIN="$(sed -nE 's/^KIRO_CLI_VERSION="([0-9]+\.[0-9]+\.[0-9]+)"$/\1/p' "${COMMON_SH}")"
passed=0; failed=0
pass() { printf '  \033[0;32m✓\033[0m %s\n' "$1"; passed=$((passed+1)); }
fail() { printf '  \033[0;31m✗\033[0m %s\n' "$1"; failed=$((failed+1)); }
RT="$(mktemp -d)"; trap 'rm -rf "${RT}"' EXIT

# unit HAVE — run kiro_cli_install with no terminal (setsid), with a fake
# kiro-cli that reports HAVE ("" = not installed). The fake installer behaves
# like the upstream one: it exits 1 on an existing install unless it gets
# --force. ${RT}/ran records its arguments.
unit() {
  rm -rf "${RT:?}"/*; mkdir -p "${RT}/bin"
  if [[ -n "$1" ]]; then
    printf '#!/bin/sh\necho "kiro-cli %s"\n' "$1" > "${RT}/bin/kiro-cli"; chmod +x "${RT}/bin/kiro-cli"
  fi
  cat > "${RT}/bin/curl" <<CURL
#!/usr/bin/env bash
while [[ \$# -gt 0 ]]; do [[ "\$1" == "-o" ]] && out="\$2"; shift; done
cat > "\${out}" <<'INSTALLER'
echo "installer \$*" >> "${RT}/ran"
case " \$* " in *" --force "*) ;; *) [ ! -x "${RT}/bin/kiro-cli" ] || exit 1 ;; esac
INSTALLER
CURL
  chmod +x "${RT}/bin/curl"
  PATH="${RT}/bin:/usr/bin:/bin" setsid bash -c 'set -euo pipefail; source "$1"; kiro_cli_install bash' _ "${COMMON_SH}" > "${RT}/out" 2>&1
}
seen() { cat "${RT}/out" "${RT}/ran" 2>/dev/null | tr '\n' ';'; }

[[ -n "${PIN}" ]] && pass "Kiro CLI is pinned to an exact version (${PIN})" || fail "no exact KIRO_CLI_VERSION in common.sh"

if unit "" && grep -qxF "installer --version ${PIN} --force" "${RT}/ran"; then
  pass "no Kiro CLI on the box: the pinned version is installed"
else fail "first install: $(seen)"; fi

if unit "${PIN}" && [[ ! -e "${RT}/ran" ]] && grep -q "not reinstalled" "${RT}/out"; then
  pass "pinned version already there: installer not run"
else fail "pinned version was not skipped: $(seen)"; fi

if unit "2.0.0" && grep -qxF "installer --version ${PIN} --force" "${RT}/ran"; then
  pass "older version, no terminal: replaced with the pinned one"
else fail "older version: $(seen)"; fi

if unit "99.0.0" && [[ ! -e "${RT}/ran" ]]; then
  pass "newer version (it updated itself) is not downgraded"
else fail "newer version was replaced: $(seen)"; fi

f="${REPO_DIR}/packs/kiro-cli/install.sh"
if grep -q '^ *kiro_cli_install ' "${f}" && ! grep -q 'cli.kiro.dev/install' <(grep -v '^ *#' "${f}"); then
  pass "kiro-cli/install.sh installs Kiro CLI through kiro_cli_install only"
else fail "kiro-cli/install.sh runs the upstream installer directly"; fi

printf '\n  Passed: %d  Failed: %d\n' "${passed}" "${failed}"
[[ ${failed} -eq 0 ]]
