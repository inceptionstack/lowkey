#!/usr/bin/env bash
# Show that the gate check can fail: run it on each broken variant listed in
# mutants.js and require that it reports the property that variant breaks.
# The real index.js is never edited: each variant is a temporary copy.
#   mutants.sh          all variants (quick bounds, about half a minute)
#   mutants.sh <name>   one variant, with the checker's full output
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(git -C "$HERE" rev-parse --show-toplevel)"
INDEX="${REPO_ROOT}/packs/kirocrew/webui-auth-edge/index.js"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/gate-mutants.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
ONLY="${1:-}"

# Writes one file per variant, <name>.js, and a list "name<TAB>breaks<TAB>why".
node - "$INDEX" "$WORK" "${HERE}/mutants.js" <<'JS'
const fs = require('fs');
const [index, work, list] = process.argv.slice(2);
const src = fs.readFileSync(index, 'utf8');
const rows = [];
let stale = 0;
for (const m of require(list)) {
  if (src.split(m.from).length !== 2) {
    console.error(`STALE  ${m.name}: its "from" text is not in index.js exactly once. Update check/mutants.js.`);
    stale += 1;
    continue;
  }
  fs.writeFileSync(`${work}/${m.name}.js`, src.replace(m.from, () => m.to));
  rows.push([m.name, m.breaks, m.why].join('\t'));
}
fs.writeFileSync(`${work}/list.tsv`, rows.join('\n') + '\n');
process.exit(stale ? 3 : 0);
JS

fail=0
ran=0
while IFS=$'\t' read -r name breaks why; do
  [[ -n "$name" ]] || continue
  [[ -z "$ONLY" || "$ONLY" == "$name" ]] || continue
  ran=$((ran + 1))
  out="$("${HERE}/run.sh" --quick --file "${WORK}/${name}.js" 2>&1)" && rc=0 || rc=$?
  [[ -z "$ONLY" ]] || printf '%s\n' "$out"
  if [[ "$rc" == "1" ]] && grep -Eq "^BROKEN: .*\b${breaks}\b" <<< "$out"; then
    printf '  caught   %-36s breaks %-8s (%s)\n' "$name" "$breaks" "$why"
  elif [[ "$rc" == "0" ]]; then
    printf '  MISSED   %-36s the check passed, but this variant breaks %s\n' "$name" "$breaks"; fail=1
  else
    printf '  WRONG    %-36s expected %s, got: %s\n' "$name" "$breaks" "$(grep -E '^(BROKEN:|ERROR)' <<< "$out" | head -1)"; fail=1
  fi
done < "${WORK}/list.tsv"

[[ "$ran" -gt 0 ]] || { echo "mutants: no variant named '${ONLY}'. Names are in check/mutants.js" >&2; exit 2; }
[[ "$fail" == "0" ]] && echo "mutants: every broken variant was caught" || { echo "mutants: the check missed a broken variant"; exit 1; }
