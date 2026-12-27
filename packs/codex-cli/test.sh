#!/usr/bin/env bash
# packs/codex-cli/test.sh — offline tests for codex-cli pack
# Validates manifest structure, install.sh syntax, shell-profile completeness.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PACK_DIR="${SCRIPT_DIR}"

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
  fail "manifest.yaml missing"
  exit 1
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
assert d['name'] == 'codex-cli', f\"name is {d['name']}\"
" 2>/dev/null; then
  pass "manifest name is codex-cli"
else
  fail "manifest name != codex-cli"
fi

if python3 -c "
import yaml
d = yaml.safe_load(open('${MANIFEST}'))
assert d.get('deps', []) == [], 'deps should be []'
" 2>/dev/null; then
  pass "manifest deps is empty (no bedrockify)"
else
  fail "manifest deps should be empty"
fi

if python3 -c "
import yaml
d = yaml.safe_load(open('${MANIFEST}'))
for p in d.get('params', []):
    assert 'default' in p, f\"param {p.get('name','?')} missing default\"
" 2>/dev/null; then
  pass "all params have default"
else
  fail "some params missing default"
fi

# ── install.sh ───────────────────────────────────────────────────────────────
header "install.sh"
INSTALL="${PACK_DIR}/install.sh"

if [[ -f "${INSTALL}" ]]; then
  pass "install.sh exists"
else
  fail "install.sh missing"
  exit 1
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

# ── shell-profile.sh ─────────────────────────────────────────────────────────
header "second run: config.toml merge"
# The merge script inside install.sh, run for real on a file shaped like the
# one a first run leaves: Codex wrote its marketplace table above our END line.
CT="$(mktemp -d)"
sed -n "/<<'PYEOF'/,/^PYEOF/p" "${INSTALL}" | sed '1d;$d' > "${CT}/merge.py"
cat > "${CT}/config.toml" <<'TOML'
# >>> managed by lowkey codex-cli pack >>>
# Keys below are managed by packs/codex-cli/install.sh (builder agent).
# Edits inside this block will be overwritten on pack re-run.
approval_policy = "never"
sandbox_mode = "danger-full-access"

[marketplaces.agent-toolkit-for-aws]
source_type = "git"
source = "https://github.com/aws/agent-toolkit-for-aws.git"
# <<< managed by lowkey codex-cli pack <<<
TOML
if [[ -s "${CT}/merge.py" ]] && PACK_MODEL=gpt-5.4 python3 "${CT}/merge.py" "${CT}/config.toml" >/dev/null \
   && grep -q '^\[marketplaces.agent-toolkit-for-aws\]' "${CT}/config.toml" \
   && grep -q '^source = "https://github.com/aws/agent-toolkit-for-aws.git"' "${CT}/config.toml"; then
  pass "second run keeps a table Codex wrote inside the managed block"
else
  fail "second run dropped the marketplace table Codex wrote"
fi
cp "${CT}/config.toml" "${CT}/after-second.toml"
if PACK_MODEL=gpt-5.4 python3 "${CT}/merge.py" "${CT}/config.toml" >/dev/null && cmp -s "${CT}/config.toml" "${CT}/after-second.toml" \
   && [[ "$(grep -c '^approval_policy' "${CT}/config.toml")" == "1" && "$(grep -c '^\[marketplaces' "${CT}/config.toml")" == "1" ]]; then
  pass "third run changes nothing in config.toml (no duplicate keys or tables)"
else
  fail "third run changed config.toml: $(tr '\n' ';' < "${CT}/config.toml")"
fi
# Bare keys must stay above the first [table], or TOML scopes them into it.
if [[ "$(awk '/^\[/{t=1} /^(model|approval_policy|sandbox_mode) =/{ if (t) bad=1; n++ } END{ print (bad ? "bad" : n) }' "${CT}/config.toml")" == "3" ]]; then
  pass "managed keys stay at the top level, above the kept table"
else
  fail "managed keys ended up under a table: $(tr '\n' ';' < "${CT}/config.toml")"
fi
# Codex on Bedrock: both merges run on every pack run, and Codex drops the
# comment line above a [table] it re-adds, which is the END line of whichever
# block is last. The file must stay one valid, unchanged file run after run.
BEDROCK_PY="${PACK_DIR}/resources/bedrock-config.py"
cat > "${CT}/config.toml" <<'TOML'
# >>> managed by lowkey kirocrew pack (bedrock) >>>
# Bedrock provider — managed by packs/kirocrew/install.sh.
# Edits inside this block will be overwritten on pack re-run.
model_provider = "amazon-bedrock"
model = "openai.gpt-5.5"
model_providers.amazon-bedrock.aws.region = "us-east-1"
# <<< managed by lowkey kirocrew pack (bedrock) <<<

# >>> managed by lowkey codex-cli pack >>>
# Keys below are managed by packs/codex-cli/install.sh (builder agent).
# Edits inside this block will be overwritten on pack re-run.
approval_policy = "never"
sandbox_mode = "danger-full-access"

[marketplaces.agent-toolkit-for-aws]
source_type = "git"
source = "https://github.com/aws/agent-toolkit-for-aws.git"
# <<< managed by lowkey codex-cli pack <<<
TOML
bedrock_rerun() {
  PACK_MODEL=gpt-5.4 python3 "${CT}/merge.py" "${CT}/config.toml" >/dev/null || return 1
  # Stand-in for Codex: the comment and blank lines above the table go.
  python3 - "${CT}/config.toml" <<'PY' || return 1
import re, sys
s = open(sys.argv[1]).read()
open(sys.argv[1], "w").write(re.sub(r"(?:#[^\n]*\n|\n)+(\[marketplaces)", r"\n\1", s))
PY
  python3 "${BEDROCK_PY}" "${CT}/config.toml" openai.gpt-5.5 --owner kirocrew --region us-east-1 >/dev/null
}
one_of_each() {
  [[ "$(grep -c '^model_provider = ' "${CT}/config.toml")" == "1" \
     && "$(grep -c '^model = ' "${CT}/config.toml")" == "1" \
     && "$(grep -c '^approval_policy = ' "${CT}/config.toml")" == "1" \
     && "$(grep -c '^# >>> managed by lowkey kirocrew pack (bedrock) >>>' "${CT}/config.toml")" == "1" \
     && "$(grep -c '^# >>> managed by lowkey codex-cli pack >>>' "${CT}/config.toml")" == "1" \
     && "$(grep -c '^\[marketplaces' "${CT}/config.toml")" == "1" ]]
}
if bedrock_rerun && bedrock_rerun && one_of_each; then
  pass "Bedrock: a lost END line leaves no second model_provider key or headless block"
else
  fail "Bedrock: re-run left duplicate keys or blocks: $(tr '\n' ';' < "${CT}/config.toml")"
fi
cp "${CT}/config.toml" "${CT}/after-second.toml"
if bedrock_rerun && cmp -s "${CT}/config.toml" "${CT}/after-second.toml"; then
  pass "Bedrock: a further run changes nothing (no blank lines added)"
else
  fail "Bedrock: a further run changed config.toml: $(tr '\n' ';' < "${CT}/config.toml")"
fi
if python3 "${BEDROCK_PY}" "${CT}/config.toml" --remove --owner kirocrew >/dev/null \
   && ! grep -q 'bedrock' "${CT}/config.toml" && grep -q '^approval_policy = ' "${CT}/config.toml"; then
  pass "Bedrock: --remove takes the whole block out, with or without its END line"
else
  fail "Bedrock: --remove left lines behind: $(tr '\n' ';' < "${CT}/config.toml")"
fi
rm -rf "${CT}"

header "resources/shell-profile.sh"
PROFILE="${PACK_DIR}/resources/shell-profile.sh"

if [[ -f "${PROFILE}" ]]; then
  pass "shell-profile.sh exists"
else
  fail "shell-profile.sh missing"
fi

for var in PACK_ALIASES PACK_BANNER_NAME PACK_BANNER_EMOJI PACK_BANNER_COMMANDS; do
  if grep -q "^${var}=" "${PROFILE}" 2>/dev/null; then
    pass "shell-profile defines ${var}"
  else
    fail "shell-profile missing ${var}"
  fi
done

# ── Registry consistency ──────────────────────────────────────────────────────
header "registry consistency"
REPO_DIR="$(cd "${PACK_DIR}/../.." && pwd)"

if grep -q "^  codex-cli:" "${REPO_DIR}/packs/registry.yaml" 2>/dev/null; then
  pass "codex-cli listed in registry.yaml"
else
  fail "codex-cli NOT in registry.yaml"
fi

if python3 -c "
import json
d = json.load(open('${REPO_DIR}/packs/registry.json'))
assert 'codex-cli' in d.get('packs', {}), 'not in packs'
" 2>/dev/null; then
  pass "codex-cli listed in registry.json"
else
  fail "codex-cli NOT in registry.json"
fi

# ── Version pin ──────────────────────────────────────────────────────────────
header "version pin"
if grep -qE '^CODEX_CLI_VERSION="\$\{CODEX_CLI_VERSION:-[0-9]+\.[0-9]+\.[0-9]+\}"$' "${PACK_DIR}/install.sh"; then
  pass "Codex CLI default is an exact version"
else
  fail "Codex CLI default is not an exact version"
fi

# ── Summary ──────────────────────────────────────────────────────────────────
printf "\n\033[1;36m────────────────────────────────────────\033[0m\n"
printf "  Passed: \033[0;32m%d\033[0m\n" "${passed}"
printf "  Failed: \033[0;31m%d\033[0m\n" "${failed}"
if [[ ${failed} -gt 0 ]]; then
  exit 1
fi
