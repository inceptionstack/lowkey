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

# ── AWS toolkit plugin ───────────────────────────────────────────────────────
header "AWS toolkit plugin at a fixed commit"
TOOLKIT="$(sed -n '/^step "Installing AWS Agent Toolkit plugin/,/^fi$/p' "${INSTALL}")"
# toolkit <case> — what codex was asked, and the messages.
#   none: a new box        other: there at another commit, and on
#   off: as other, but the owner turned aws-core off
#   offline                half: as other, and the second download fails
#   badplugin              nouv: uv does not install
toolkit() {
  local d; d="$(mktemp -d)"
  case "$1" in other|off|half) touch "${d}/there" ;; esac
  AWS_TOOLKIT_COMMIT=c0ffee D="${d}" bash -c 'set -euo pipefail
    step() { :; }; log() { echo "log" >> "$D/calls"; }; ok() { echo "ok" >> "$D/calls"; }; warn() { echo "warn $*" >> "$D/calls"; }
    kind="$2"; install_uv() { echo "uv" >> "$D/calls"; [[ "$kind" != nouv ]]; }
    codex() {
      if [[ "$*" == "plugin list --marketplace agent-toolkit-for-aws" ]]; then
        case "$kind" in off) state="installed, disabled" ;; other) state="installed, enabled" ;; *) state="not installed" ;; esac
        printf "%s\n" "mine@x                          installed, disabled  1.0" "aws-core@agent-toolkit-for-aws  $state  1.5.0"; return 0
      fi
      echo "$*" >> "$D/calls"
      case "$2 $3" in
        "marketplace add")
          [[ "$kind" != offline ]] || { echo "Error: git clone failed"; return 1; }
          [[ ! -e "$D/there" ]] || { echo "Error: already added from a different source"; return 1; }
          [[ "$kind" != half ]] || { echo "Error: git clone failed"; return 1; } ;;
        "marketplace remove") rm "$D/there"; [[ "$kind" != half ]] ;;
        "add "*) [[ "$kind" != badplugin ]] || { echo "Error: bad plugin"; return 1; } ;;
      esac
    }
    eval "$1"; echo FINISHED >> "$D/calls"' _ "${TOOLKIT}" "$1" >/dev/null 2>&1 || true
  tr '\n' ';' < "${d}/calls"; rm -rf "${d}"
}
ADD="plugin marketplace add aws/agent-toolkit-for-aws --ref c0ffee;"
AGAIN="${ADD}log;plugin marketplace remove agent-toolkit-for-aws;${ADD}"
PLUG="plugin add aws-core@agent-toolkit-for-aws;"
# toolkit_is <case> <pattern of what must come out> <what that proves>
toolkit_is() {
  local got; got="$(toolkit "$1")"
  # shellcheck disable=SC2053  # a pattern
  if [[ "${got}" == $2 ]]; then pass "$3"; else fail "toolkit, $1: ${got}"; fi
}
toolkit_is none "${ADD}${PLUG}ok;uv;FINISHED;" "new box: the marketplace at the fixed commit, the plugin, uv"
toolkit_is other "${AGAIN}${PLUG}ok;uv;FINISHED;" "a marketplace at another commit is replaced, and the plugin installed from it"
toolkit_is off "${AGAIN}log;uv;FINISHED;" "a plugin the owner turned off is not turned on"
toolkit_is offline "${ADD}warn *git clone failed;uv;FINISHED;" "offline: nothing is removed, a warning, and the pack goes on"
toolkit_is half "${AGAIN}warn *git clone failed;uv;FINISHED;" "the second download fails: a warning, and the pack goes on"
toolkit_is badplugin "${ADD}${PLUG}warn *bad plugin;uv;FINISHED;" "a plugin that does not install is a warning, and the pack goes on"
toolkit_is nouv "${ADD}${PLUG}ok;uv;warn *;FINISHED;" "uv does not install: a warning, and the pack goes on"
if grep -qE '^AWS_TOOLKIT_COMMIT="[0-9a-f]{40}"' "${PACK_DIR}/../common.sh"; then
  pass "common.sh names the commit in full"
else
  fail "common.sh names no 40-character AWS_TOOLKIT_COMMIT"
fi

# ── shell-profile.sh ─────────────────────────────────────────────────────────
header "second run: config.toml merge"
# The merge script inside install.sh, run for real on a file shaped like the
# one a first run leaves: Codex wrote its marketplace table above our END line.
CT="$(mktemp -d)"
sed -n "/<<'PYEOF'/,/^PYEOF/p" "${INSTALL}" | sed '1d;$d' > "${CT}/merge.py"
export PYTHONPATH="${PACK_DIR}/resources"   # as install.sh does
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

# ── Any order of pack runs gives a file Codex can read ───────────────────────
header "config.toml after any order of pack runs"
# codex_run: the codex-cli pack. Its last step runs `codex plugin marketplace
# add`, which drops the comments above the table it writes again.
codex_run() {
  PACK_MODEL=gpt-5.4 python3 "${CT}/merge.py" "$1" >/dev/null
  python3 - "$1" <<'PY'
import re, sys
s = open(sys.argv[1]).read()
if "[marketplaces.t]" in s:
    s = re.sub(r"(?:#[^\n]*\n|\n)+(\[marketplaces)", r"\n\1", s)
else:
    s = s.replace("\n[", '\n[marketplaces.t]\nsource = "x"\n\n[', 1)
    s = re.sub(r"(?:#[^\n]*\n|\n)+(\[marketplaces)", r"\n\1", s)
open(sys.argv[1], "w").write(s)
PY
}
bedrock_run() { python3 "${BEDROCK_PY}" "$1" openai.gpt-5.5 --owner "$2" --region us-east-2 >/dev/null; }
# Codex saves a new top-level setting after the last one, inside our block.
save_setting() {
  python3 - "$1" "$2" <<'PY'
import sys
lines = open(sys.argv[1]).read().split("\n")
top = lines[: next(i for i, l in enumerate(lines) if l.startswith("["))]
at = max(i for i, l in enumerate(top) if " = " in l and not l.startswith("#"))
lines.insert(at + 1, sys.argv[2])
open(sys.argv[1], "w").write("\n".join(lines))
PY
}
# reads FILE any|bedrock MODEL [LINE...]: each top-level key and each table is
# there once, with that provider and model, and each LINE is still there.
reads() {
  local f="$1" kind="$2" model="$3" line dup; shift 3
  dup="$(awk '/^\[/{t=1; print} !t && /^[A-Za-z_."-]+ *=/{sub(/ *=.*/, ""); print}' "$f" | sort | uniq -d)"
  [[ -z "${dup}" ]] || return 1
  grep -qxF "model = \"${model}\"" "$f" || return 1
  if [[ "${kind}" == bedrock ]]; then grep -qxF 'model_provider = "amazon-bedrock"' "$f" || return 1; fi
  for line in "$@"; do [[ "$(grep -cxF -- "${line}" "$f")" == 1 ]] || return 1; done
  python3 - "$f" <<'PY'
import sys
try:
    import tomllib
except ImportError:
    sys.exit(0)   # Python < 3.11: the checks above still ran
tomllib.load(open(sys.argv[1], "rb"))
PY
}
OWN='model_reasoning_effort = "high"'
OWN_TABLE='command = "mine"'
order() {   # NAME RUNS — c: codex-cli, t: troika, k: kirocrew, s: the owner saves a setting in Codex
  local f="${CT}/order.toml" i kind=any model=gpt-5.4 want=("${OWN_TABLE}")
  printf '[mcp_servers.mine]\n%s\n' "${OWN_TABLE}" > "$f"
  for (( i = 0; i < ${#2}; i++ )); do
    case "${2:i:1}" in
      c) codex_run "$f"; kind=any; model=gpt-5.4 ;;
      t) bedrock_run "$f" troika; kind=bedrock; model=openai.gpt-5.5 ;;
      k) bedrock_run "$f" kirocrew; kind=bedrock; model=openai.gpt-5.5 ;;
      s) save_setting "$f" "${OWN}"; want+=("${OWN}") ;;
    esac
  done
  if reads "$f" "${kind}" "${model}" "${want[@]}"; then pass "$1"; else fail "$1: $(tr '\n' ';' < "$f")"; fi
}
order "codex-cli, troika"                                          ct
order "codex-cli twice, then troika"                               cct
order "codex-cli four times, troika three times"                   ccccttt
order "codex-cli twice, KiroCrew twice"                            cckk
order "troika and KiroCrew on one box"                             cctckct
order "a setting saved in Codex stays, codex-cli again"            cscc
order "a setting saved in Codex stays, troika and codex-cli again" csctcct
order "a setting saved while codex-cli ran last on a troika box"   ctcstt
# No table below the block: its END line stays, and Codex saves a setting above it.
for merge in codex-cli troika; do
  rm -f "${CT}/n.toml"
  again() { if [[ "${merge}" == troika ]]; then bedrock_run "${CT}/n.toml" troika; else PACK_MODEL=gpt-5.4 python3 "${CT}/merge.py" "${CT}/n.toml" >/dev/null; fi; }
  again; sed '/^# <<< managed/i '"${OWN//\"/\\\"}" "${CT}/n.toml" > "${CT}/n2.toml"; mv "${CT}/n2.toml" "${CT}/n.toml"; again; again
  if [[ "$(grep -cxF "${OWN}" "${CT}/n.toml") $(grep -c '^model = ' "${CT}/n.toml") $(grep -c '^# <<< managed' "${CT}/n.toml")" == "1 1 1" ]]; then
    pass "a setting Codex saved above the END line stays (${merge})"
  else
    fail "setting above the END line, ${merge}: $(tr '\n' ';' < "${CT}/n.toml")"
  fi
done

# A file the older packs broke: two model lines, and Codex refuses it.
broken() {
  cat <<'TOML'
# >>> managed by lowkey troika pack (bedrock) >>>
# Bedrock provider — managed by packs/troika/install.sh.
# Edits inside this block will be overwritten on pack re-run.
# Region written by this pack: us-east-2
model_provider = "amazon-bedrock"
model = "openai.gpt-5.5"
model_providers.amazon-bedrock.aws.region = "us-east-2"
# <<< managed by lowkey troika pack (bedrock) <<<

# >>> managed by lowkey codex-cli pack >>>
# Keys below are managed by packs/codex-cli/install.sh (builder agent).
# Edits inside this block will be overwritten on pack re-run.
model = "gpt-5.4"
approval_policy = "never"
sandbox_mode = "danger-full-access"
model_reasoning_effort = "high"

[marketplaces.t]
source = "x"

[mcp_servers.mine]
command = "mine"
TOML
}
broken > "${CT}/b.toml"
if reads "${CT}/b.toml" bedrock openai.gpt-5.5; then fail "the check does not see a broken file"; fi
for owner in troika kirocrew; do
  broken > "${CT}/b.toml"; bedrock_run "${CT}/b.toml" "${owner}"
  if reads "${CT}/b.toml" bedrock openai.gpt-5.5 "${OWN}" "${OWN_TABLE}" 'approval_policy = "never"'; then
    pass "a file that is already broken is repaired by the ${owner} pack alone"
  else
    fail "broken file, ${owner}: $(tr '\n' ';' < "${CT}/b.toml")"
  fi
done

# The owner's text and arrays are not taken for keys or tables.
printf '%s\n' 'developer_instructions = """' '[not a table]' 'model = "in a text"' '"""' \
  'notify = [' '  ["a", "]"],' ']' "'model' = 'mine'" 'model_provider="mine" # own' '' '[profiles.p]' 'model = "in a table"' > "${CT}/t.toml"
codex_run "${CT}/t.toml"; codex_run "${CT}/t.toml"; bedrock_run "${CT}/t.toml" troika
if [[ "$(for text in 'in a text' 'not a table' '  ["a", "]"],' 'in a table' mine; do grep -cF -- "${text}" "${CT}/t.toml" || true; done | tr '\n' ' ')" == "1 1 1 1 0 " \
      && "$(grep -c '^model_provider = ' "${CT}/t.toml")" == 1 ]]; then
  pass "multi-line text, nested arrays and a profile's model stay; the owner's own top-level model does not double"
else
  fail "text and arrays: $(tr '\n' ';' < "${CT}/t.toml")"
fi
printf '%s\n' "text = '''" 'model = "it is [ text"' "'''" "# it's [ a comment" 'model = "old"' '# ]' 'model = "gpt[5' 'personality = "friendly"' '' '[mcp_servers.mine]' "${OWN_TABLE}" > "${CT}/t.toml"
codex_run "${CT}/t.toml"
if [[ "$(grep -cxF -e 'model = "it is [ text"' -e "# it's [ a comment" -e 'personality = "friendly"' -e "${OWN_TABLE}" "${CT}/t.toml") $(grep -c '^model = ' "${CT}/t.toml")" == "4 2" ]]; then
  pass "a literal text, a comment with a bracket, and a line whose quote never closes: the rest of the file stays"
else
  fail "literal text, comment, open quote: $(tr '\n' ';' < "${CT}/t.toml")"
fi

# ── The region Codex calls its model in ──────────────────────────────────────
header "Codex model region"
REGION_SH="${PACK_DIR}/resources/codex-region.sh"
WIZARD="$(cd "${PACK_DIR}/../.." && pwd)/install.sh"
region_block() { sed -n '/^# >>> codex-model-regions >>>/,/^# <<< codex-model-regions <<</p' "$1"; }
if [[ -n "$(region_block "${REGION_SH}")" && "$(region_block "${REGION_SH}")" == "$(region_block "${WIZARD}")" ]]; then
  pass "install.sh and codex-region.sh hold the same model regions"
else
  fail "the codex-model-regions blocks of install.sh and codex-region.sh differ"
fi

# pick MODEL MACHINE → "<region> <same|crosses>"
pick() { ( source "${REGION_SH}"; r="$(codex_region_pick "$1" "$2")"; if codex_region_crosses "$2" "$r"; then echo "$r crosses"; else echo "$r same"; fi ); }
while read -r model machine want; do
  got="$(pick "${model}" "${machine}")"
  [[ "${got}" == "${want}" ]] && pass "${model} on a machine in ${machine} → ${want}" || fail "${model} in ${machine}: got '${got}', want '${want}'"
done <<'CASES'
openai.gpt-6.2-sol us-east-1 us-east-1 same
openai.gpt-6.2-sol us-east-2 us-east-1 same
openai.gpt-6.2-sol us-west-2 us-east-1 same
openai.gpt-6.3-astra us-west-1 us-east-1 same
openai.gpt-5.5 us-east-2 us-east-2 same
openai.gpt-5.5 us-west-2 us-east-2 same
openai.gpt-5.5 ca-central-1 us-east-1 crosses
openai.gpt-6.2-astra eu-west-1 us-east-1 crosses
openai.gpt-6.1-terra ap-southeast-2 us-east-1 crosses
openai.gpt-6.2-sol us-gov-west-1 us-east-1 crosses
openai.gpt-9-new us-west-2 us-east-1 same
CASES

# resolve MACHINE MODEL GIVEN CHOSEN → "<rc> <region> <chosen>"; the config is ${CT}/r.toml.
resolve() {
  ( source "${REGION_SH}"; log() { :; }; warn() { :; }
    box="$1"; codex_machine_region() { echo "${box}"; }
    rc=0; codex_region_resolve "$2" "$3" "$4" "${CT}/r.toml" kirocrew 2>"${CT}/r.err" || rc=$?
    echo "${rc} ${CODEX_REGION:--} ${CODEX_REGION_CHOSEN:--}" )
}
# r_case NAME WANT FILE ARGS... — FILE: "" (no region), "new:R" (this pack wrote
# R), "old:R" (a pack from before the region was recorded wrote R), "hand:R"
# (the pack wrote us-west-2, a person changed it to R).
r_case() {
  local name="$1" want="$2" file="$3" got region="${3#*:}"; shift 3
  : > "${CT}/r.toml"
  [[ -z "${file}" ]] || python3 "${BEDROCK_PY}" "${CT}/r.toml" openai.gpt-5.5 --owner kirocrew --region "${region}" >/dev/null
  case "${file}" in
    old:*)  grep -v '^# Region written' "${CT}/r.toml" > "${CT}/r2.toml"; mv "${CT}/r2.toml" "${CT}/r.toml" ;;
    hand:*) sed 's/^# Region written.*/# Region written by this pack: us-west-2/' "${CT}/r.toml" > "${CT}/r2.toml"; mv "${CT}/r2.toml" "${CT}/r.toml" ;;
  esac
  got="$(resolve "$@")"
  [[ "${got}" == "${want}" ]] && pass "region: ${name}" || fail "region: ${name}: got '${got}', want '${want}'"
}
SOL=openai.gpt-6.2-sol
r_case "new box in us-west-2 → us-east-1"                         "0 us-east-1 -"         ""             us-west-2 $SOL "" ""
r_case "old box, the pack wrote us-west-2 → fixed by a re-run"     "0 us-east-1 -"         old:us-west-2  us-west-2 $SOL "" ""
r_case "old box that calls us-east-1 already → kept"               "0 us-east-1 -"         old:us-east-1  us-west-2 $SOL "" ""
r_case "a region set by hand stays, known or not"                  "0 eu-west-1 eu-west-1" hand:eu-west-1 us-west-2 $SOL "" ""
r_case "--codex-region wins over a region set by hand"             "0 us-east-1 us-east-1" hand:eu-west-1 us-west-2 $SOL us-east-1 ""
r_case "a remembered choice is kept"                               "0 eu-west-1 eu-west-1" new:eu-west-1  us-west-2 $SOL "" eu-west-1
r_case "the pack's own pick follows a new model"                   "0 us-east-1 -"         new:us-east-2  us-west-2 $SOL "" ""
r_case "Europe, nobody chose → stops"                              "2 - -"                 ""             eu-west-1 $SOL "" ""
grep -q -- '--codex-region us-east-1' "${CT}/r.err" && pass "region: the stop names the flag to use" || fail "region: the stop does not name the flag: $(cat "${CT}/r.err")"
r_case "Europe, --codex-region us-east-1 → goes there"             "0 us-east-1 us-east-1" ""             eu-west-1 $SOL us-east-1 ""
r_case "Europe, old box that already calls us-east-1 → goes on"    "0 us-east-1 -"         old:us-east-1  eu-west-2 $SOL "" ""
r_case "the machine's region cannot be read → stops"               "2 - -"                 ""             ""        $SOL "" ""
r_case "a region that is not one is refused"                       "2 - -"                 ""             us-west-2 $SOL 'us-east-1"' ""

# A region the person wrote elsewhere in the file: changed in place, never twice.
in_place() {  # in_place NAME (TOML on stdin)
  cat > "${CT}/r.toml"
  local before after
  before="$(python3 "${BEDROCK_PY}" "${CT}/r.toml" --show-region)"; [[ -z "${before}" ]] || before="${before/% hand/}"
  python3 "${BEDROCK_PY}" "${CT}/r.toml" openai.gpt-5.5 --region us-east-1 >/dev/null
  python3 "${BEDROCK_PY}" "${CT}/r.toml" openai.gpt-5.5 --region us-east-1 >/dev/null
  after="$(python3 "${BEDROCK_PY}" "${CT}/r.toml" --show-region)"; after="${after/% pack/}"
  if [[ "${before}" == "$2" && "${after}" == "us-east-1" && "$(grep -c 'region = ' "${CT}/r.toml")" == "1" ]] \
     && python3 - "${CT}/r.toml" <<'PY'
import sys
try:
    import tomllib
except ImportError:
    sys.exit(0)  # Python < 3.11: the line count above still ran
d = tomllib.load(open(sys.argv[1], "rb"))
assert d["model_providers"]["amazon-bedrock"]["aws"]["region"] == "us-east-1"
PY
  then pass "region in the file: $1"; else fail "region in the file: $1: $(tr '\n' ';' < "${CT}/r.toml")"; fi
}
in_place "own table" eu-west-1 <<< $'[model_providers.amazon-bedrock.aws]\nprofile = "x"\nregion = "eu-west-1" # mine'
in_place "own table with no region" "" <<< $'[model_providers.amazon-bedrock.aws]\nprofile = "x"'
in_place "inline table" eu-west-1 <<< $'[model_providers.amazon-bedrock]\naws = { profile = "x", region = "eu-west-1" }'
in_place "inline table with no region" "" <<< $'[model_providers.amazon-bedrock]\naws = { profile = "x" }'
in_place "quoted dotted key" eu-west-1 <<< $'model_providers."amazon-bedrock".aws.region = "eu-west-1"'
in_place "a header with a comment" "" <<< $'[model_providers.amazon-bedrock.aws] # see [x]\nprofile = "x"'
in_place "empty inline table" "" <<< $'[model_providers.amazon-bedrock]\naws = {}'
in_place "whole provider inline" eu-west-1 <<< $'[model_providers]\namazon-bedrock = { aws = { region = "eu-west-1" } }'
in_place "bare parent table" "" <<< $'[model_providers]\n[model_providers.x]\nname = "x"'
in_place "aws table before its parent" "" <<< $'[model_providers.amazon-bedrock.aws]\nprofile = "x"\n[model_providers.amazon-bedrock]\nname = "b"'
in_place "a [[list]] after the provider's table" "" <<< $'[model_providers.amazon-bedrock.aws]\nprofile = "x"\n[[things]]\nregion_name = "x"'
printf 'model_providers = { x = { name = "x" } }\n' > "${CT}/r.toml"; cp "${CT}/r.toml" "${CT}/r2.toml"
if ! python3 "${BEDROCK_PY}" "${CT}/r.toml" openai.gpt-5.5 --region us-east-1 >/dev/null 2>&1 && cmp -s "${CT}/r.toml" "${CT}/r2.toml"; then
  pass "region in the file: a shape that cannot be changed safely stops, and the file stays as it was"
else
  fail "region in the file: an inline model_providers table was changed: $(cat "${CT}/r.toml")"
fi
in_place "another provider's region is left alone" "" <<< $'[mcp_servers.x.env]\nAWS_REGION = "eu-west-1"'

# The one real call: a role that may not call the region gets the exact cure.
check() {
  ( source "${REGION_SH}"; ok() { echo "OK $1"; }; warn() { echo "WARN $1"; }
    timeout() { shift 3; "$@"; }; codex() { echo "$OUT"; return "$RC"; }
    aws() { echo "arn:aws:sts::111122223333:assumed-role/box-role/i-0abc"; }
    OUT="$1" RC="$2"; codex_region_check us-east-1 )
}
[[ "$(check ok 0)" == "OK "*"us-east-1" ]] && pass "check: an answer is reported" || fail "check: an answer is not reported"
got="$(check "ERROR: unexpected status 403 Forbidden: not authorized" 1)"
[[ "${got}" == *"put-role-policy --role-name box-role"*"arn:aws:bedrock-mantle:us-east-1:111122223333:project/*"* ]] \
  && pass "check: a denied call names the role and the exact command" || fail "check: denied call: ${got}"
got="$(check "ERROR: unexpected status 404 Not Found" 1)"
[[ "${got}" == "WARN "*404* && "${got}" != *put-role-policy* ]] && pass "check: another error is shown, no role advice" || fail "check: 404: ${got}"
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
