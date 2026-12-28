#!/usr/bin/env bash
# tests/test-failed-install-reason.sh — a failed install shows why.
# 1. install.sh: clean_remote_text removes links, known secrets, control bytes.
# 2. install.sh: show_box_failure prints the failure lines of this install's own
#    log from the SSM parameter /loki/setup-log.
# 3. deploy/bootstrap.sh: a failed machine sends that log, masked, before
#    CloudFormation learns of the failure: the rollback removes the machine.
# Uses a stubbed `aws`. BASH_UNDER_TEST=/path/to/bash picks another bash (3.2).
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
INSTALL_SH="${REPO_ROOT}/install.sh"
BOOTSTRAP_SH="${REPO_ROOT}/deploy/bootstrap.sh"
TEST_BASH="${BASH_UNDER_TEST:-bash}"

PASS=0
FAIL=0
pass() { printf '  ✓ %s\n' "$1"; PASS=$((PASS + 1)); }
fail_test() { printf '  ✗ %s\n' "$1"; FAIL=$((FAIL + 1)); }
assert_eq() {
  if [[ "$2" == "$3" ]]; then pass "$1"; else fail_test "$1 (expected: $2, actual: $3)"; fi
}
assert_contains() {
  if [[ "$3" == *"$2"* ]]; then pass "$1"; else fail_test "$1 (missing: $2)"; fi
}
assert_not_contains() {
  if [[ "$3" != *"$2"* ]]; then pass "$1"; else fail_test "$1 (unexpected: $2)"; fi
}

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "${WORK}/bin"
export WORK
ESC=$'\033'

# ── 1. The redactor ─────────────────────────────────────────────────────────
{
  printf 'set -euo pipefail\n_LOG_SECRETS=""\n'
  sed -n '/^log_register_secret() {/,/^}/p; /^_LOG_SECRET_NAME=/p; /^_log_redact() {/,/^}/p' "$INSTALL_SH"
  sed -n '/^clean_remote_text() {/,/^}/p' "$INSTALL_SH"
} > "${WORK}/clean.sh"
printf 'log_register_secret "registered-value-1"\nclean_remote_text "$1"\n' > "${WORK}/clean-run.sh"
cat "${WORK}/clean.sh" "${WORK}/clean-run.sh" > "${WORK}/clean-one.sh"
clean() { "$TEST_BASH" "${WORK}/clean-one.sh" "$1" 2>&1 || echo "clean_remote_text failed"; }

# Made-up values, put together here so that no secret scanner stops on this file.
M='madeup'
MIX='FAKEfake0123456789FAKEfake0123456789'
BOT="AA${M}NotARealToken${M}${M}${M}1"
# gone <what> <text> <what must be gone>: "kept" on another line must stay.
gone() {
  local out; out=$(clean "$2"$'\nkept')
  assert_not_contains "removed: $1" "$3" "$out"
  [[ "$out" == *kept* ]] || fail_test "$1: the next line is gone too ($out)"
}
# gone_next <what> <text> <what must be gone>: the value is on the next line.
gone_next() { assert_not_contains "removed: $1" "$3" "$(clean "$2")"; }
# same <what> <text>: must not change.
same() { assert_eq "not touched: $1" "$2" "$(clean "$2")"; }

printf '── secrets by name ──\n'
gone "API key: with a space" "Kiro API key: ${M}12345" "$M"
gone "access key: with a space" "Secret access key: ${M}12345" "$M"
gone "password is" "The admin password is ${M}-pass-1" "$M"
gone "password and a space" "password ${M}-pass-1" "$M"
gone "password, quoted, with spaces" 'password = "open sesame now"' "sesame"
gone "pwd" "DB_PWD=${M}-pass-1" "$M"
gone "passphrase" "passphrase: ${M}-pass-1" "$M"
gone "credentials" "credentials: ${M}-pass-1" "$M"
gone "cookie" "Set-Cookie: session=${M}12345; Path=/" "$M"
gone "session" "session_id=${M}12345" "$M"
gone "Authorization" "Authorization: Basic ${M}" "$M"
gone "Bearer" "Bearer ${M}.def" "$M"
gone "secret in JSON" '{"client_secret": "open sesame"}' "sesame"
gone "escaped JSON" "{\\\"token\\\":\\\"${M}-value-1\\\"}" "$M"
gone "single quotes" "token':'${M}1'" "$M"
gone "no-break space" $'token\xc2\xa0: '"${M}1" "$M"
gone "token flag" "--telegram-bot-token ${M}" "$M"
gone "flag with =" "--api-key=${M}1 next" "$M"
gone "-p flag" "-p ${M}-pass-1" "$M"
gone "-u flag" "curl -u admin:${M}-pass-1 failed" "$M"
gone "registered value" "x registered-value-1" "registered-value"
gone_next "JSON value on the next line" $'{"password":\n  "'"${M}"$'-pass-1"}' "$M"
gone_next "prompt, then the value" $'Password:\n'"${M}-pass-1" "$M"
gone_next "carriage return, then the value" $'Password: \r'"${M}-pass-1" "$M"
gone_next "YAML block" $'token: |\n  '"${M}-value-1" "$M"
assert_contains "a prompt does not hide the failure line" "[FAIL] x" "$(clean $'Token:\n[FAIL] x')"

printf '── secrets by shape ──\n'
gone "bot token" "123456789:${BOT}" "$M"
gone "bot token, short" "123456:AA${M}-short-cut" "$M"
gone "bot token, colored in the middle" "123456789:AA${M}${ESC}[1m${M}Tail" "$M"
gone "bot token, charset change in the middle" "123456789:AA${M}${ESC}(B${M}Tail" "$M"
gone "bot token, zero-width space in the middle" "123456789:AA${M}"$'\xe2\x80\x8b'"${M}Tail" "$M"
gone "AWS key id" "AKIA${MIX:0:4}ABCDEFGH1234" "ABCDEFGH1234"
gone "AWS secret key" "${MIX}/+aB" "FAKEfake"
gone "GitHub token" "ghp_${MIX}" "FAKEfake"
gone "GitLab token" "glpat-${M}${M}12" "$M"
gone "Kiro key" "ksk_${M}${M}" "$M"
gone "Anthropic key" "sk-ant-${M}123" "$M"
gone "Stripe key" "sk_live_${M}${M}" "$M"
gone "Google key" "AIza${M}${M}${M}" "$M"
gone "Hugging Face token" "hf_${M}${M}" "$M"
gone "JWT" "eyJ${MIX:0:12}.${MIX:0:12}.sigsigsig" "sigsigsig"
gone "32 hex digits" "0123456789abcdef""0123456789abcdef" "0123456789"
gone "UUID" "01234567-89ab-cdef-0123-456789abcdef" "89ab"
gone "43 url-safe characters" "mAdeUp-1234567890-abcdefghij_KLMNOPQRST-uvw12" "abcdefghij"
gone_next "private key" "-----BEGIN PRIVATE"$' KEY-----\n'"${M}"$'\nshortTail99==' "shortTail"

printf '── links ──\n'
gone "https" "(https://example.com/a?sig=abc)" "example"
gone "https with a quote" "https://d1.example.com/a\"b?sig=${M}" "$M"
gone "no https" "d111.cloudfront.net/x" "cloudfront"
gone "host and #" "d111.cloudfront.net#t=${M}" "$M"
gone "localhost, port and #" "localhost:18789#t=${M}" "$M"
gone "host:port/" "myhost:8080/${M}" "$M"
gone "IPv6" "[::1]:8080/?t=${M}" "$M"
gone "IPv4" "10.0.0.1/x" "10.0.0.1"
gone "user:password@host" "clone admin:${M}1@example.com failed" "$M"
gone "encoded =" "path=/?token%3D${M}1" "$M"
gone "signed query" "X-Amz-Signature=${M}&x=1" "$M"
gone "terminal link" "${ESC}]8;;https://example.com/x"$'\a'"text${ESC}]8;;"$'\a' "example"

printf '── control bytes ──\n'
assert_eq "all removed" "a end" "$(clean "a ${ESC}[2J${ESC}]0;title"$'\a\b\x7f\xc2\x9b'"end")"
assert_eq "an open title does not swallow the next line" $'before \nreason' "$(clean "before ${ESC}]0;title"$'\nreason')"
same "escape written as text" 'x \033[2J'

printf '── what a reader needs stays ──\n'
same "max_tokens" "ValidationException: max_tokens: 9 is above the limit"
same "missing permission" "User: arn:aws:sts::123456789012:assumed-role/x-role/i-1 is not authorized to perform: secretsmanager:GetSecretValue on resource: /lowkey/x because"
same "long path" "cannot open /opt/lowkey/packs/roundhouse/node_modules/something/index: No such file or directory"
same "paths with dots" "Failed: /etc/systemd/system/docker.service.d/override.conf /tmp/foo.d/bar.conf node_modules/big.js/index.js"
same "file and line" "packs/roundhouse/install.sh:12: boom"
same "a required token" "Telegram bot token is required."
same "an invalid token" "401 Unauthorized — token is invalid or revoked"

# ── 2. A failed deploy ──────────────────────────────────────────────────────
cat > "${WORK}/bin/aws" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "$WORK/aws.calls"
case " $* " in
  *" get-parameter-history "*) cat "$WORK/history.json"; exit "$(cat "$WORK/history.rc")" ;;
  *) echo "stub: no answer" >&2; exit 254 ;;
esac
STUB
chmod +x "${WORK}/bin/aws"

# deploy.sh runs the real deploy_cfn_stack with a deploy that fails.
{
  cat "${WORK}/clean.sh"
  printf "RED=''; BOLD=''; NC=''; BLUE=''; INSTALL_LOG=\"\$WORK/install.log\"\n"
  sed -n '/^_ilog() {/,/^}/p; /^log_stack_failures() {/,/^}/p; /^show_box_failure() {/,/^}/p; /^deploy_cfn_stack() {/,/^}/p' "$INSTALL_SH"
  cat <<'TAIL'
info() { :; }
create_s3_bucket() { :; }
format_cfn_deploy_params() { :; }
aws() { :; }
cfn_deploy_with_progress() { return 255; }
fail() { echo "FAIL: $1"; exit 1; }
ENV_NAME=roundhouse-9-2e96; ACCOUNT_ID=123456789012
DEPLOY_REGION=ap-south-1; BEDROCK_REGION=us-east-1
deploy_cfn_stack "$0" CAPABILITY_NAMED_IAM
TAIL
} > "${WORK}/deploy.sh"

OWN='roundhouse-9-2e96-role/i-0df113f5078b30283'
OTHER='kirocrew-1-aaaa-role/i-0aaaaaaaaaaaaaaaa'
NEW='2999-01-01T00:00:00.123000+00:00'
OLD='2020-01-01T00:00:00.123000+00:00'
# version <n> <role/instance> <date> <log text>
version() {
  jq -n --argjson v "$1" --arg who "$2" --arg date "$3" --arg value "$4" '{Name: "/loki/setup-log",
    Type: "String", Version: $v, LastModifiedDate: $date, Value: $value,
    LastModifiedUser: ("arn:aws:sts::123456789012:assumed-role/" + $who)}'
}
# run_deploy <aws exit code> <version ...>: sets OUT, RC and LOG
run_deploy() {
  echo "$1" > "${WORK}/history.rc"; shift
  printf '%s\n' "$@" | jq -s '{Parameters: .}' > "${WORK}/history.json"
  : > "${WORK}/install.log"; : > "${WORK}/aws.calls"
  RC=0
  OUT=$(PATH="${WORK}/bin:${PATH}" "$TEST_BASH" "${WORK}/deploy.sh" 2>&1) || RC=$?
  LOG=$(cat "${WORK}/install.log")
}

LAST=$'[FAIL]  05:08:19 Pack \'roundhouse\' install failed'
REASON=$'[STEP 26/27] 05:08:17 Running headless Telegram setup\nunknown shape: hunter-two\n'"${ESC}[31m✗${ESC}[0m"$' Telegram API getMe failed: Unauthorized (token: 1234...st00)\n    at telegramApi (telegram.ts:44)\n'"$LAST"

printf '── this install'"'"'s fresh log ──\n'
run_deploy 0 "$(version 7 "$OWN" "$NEW" "$REASON")"
assert_eq "exit code is still 1" "1" "$RC"
assert_contains "the reason is on the screen" "✗ Telegram API getMe failed: Unauthorized" "$OUT"
assert_contains "the reason is in the installer log" "Telegram API getMe failed: Unauthorized" "$LOG"
assert_contains "it says that setup failed" "Setup failed on the machine" "$OUT"
assert_contains "today's message is still there" "FAIL: CloudFormation deployment failed" "$OUT"
for word in hunter-two telegram.ts "STEP 26"; do
  assert_not_contains "lines that name no failure are not on the screen ($word)" "$word" "$OUT"
  assert_not_contains "lines that name no failure are not in the log ($word)" "$word" "$LOG"
done
assert_contains "read in the stack's region" "--region ap-south-1" "$(grep history "${WORK}/aws.calls")"

run_deploy 0 "$(version 7 "$OWN" "$NEW" "$(printf 'error %s.\n' $(seq 1 10))"$'\n'"$LAST")"
assert_not_contains "at most 10 lines" "error 1." "$OUT"
assert_contains "the newest lines" "error 2." "$OUT"

run_deploy 0 "$(version 7 "$OWN" "$NEW" $'1234 Killed   npm install\nNo space left on device\ntimeout waiting for docker\nKiro API key:\n\n'"$LAST")"
for word in Killed "No space left" "timeout waiting" "install failed"; do assert_contains "a failure in other words ($word)" "$word" "$OUT"; done
run_deploy 0 "$(version 7 "$OWN" "$NEW" $'Error: key madeupMADEUP1234 rejected\ninvalid API key provided: madeup-12\n'"$LAST")"
assert_not_contains "a bare key, and a key that was provided" "madeup" "$OUT"

run_deploy 0 "$(version 7 "$OWN" "$NEW" $'x\nerror token: '"${M}"$'1 https://example.com/x\n'"$LAST")"
assert_not_contains "screen: no secret" "$M" "$OUT"
assert_not_contains "screen: no link" "example" "$OUT"
assert_not_contains "installer log: no secret" "$M" "$LOG"

printf '── another install wrote later ──\n'
run_deploy 0 "$(version 7 "$OWN" "$NEW" "$REASON")" "$(version 8 "$OTHER" "$NEW" $'x\nother install error\nother install error')"
assert_contains "our version is shown" "Unauthorized" "$OUT"
assert_not_contains "theirs is not" "other install" "$OUT"
assert_eq "no install deletes the log of another" "" \
  "$(grep -n 'delete-parameter --name "/loki/setup-log"' "$INSTALL_SH" || true)"

printf '── a log from before the failure ──\n'
run_deploy 0 "$(version 7 "$OWN" "$NEW" $'x\nnpm error: retrying')"
assert_contains "it says the reason may be missing" "It may not show why setup failed" "$OUT"

printf '── nothing to show ──\n'
quiet() { # quiet <what>
  assert_eq "$1: exit code is still 1" "1" "$RC"
  assert_eq "$1: only today's message" "FAIL: CloudFormation deployment failed" "$OUT"
  assert_not_contains "$1: nothing in the installer log" "Unauthorized" "$LOG"
}
run_deploy 0 "$(version 7 "$OWN" "$OLD" "$REASON")"; quiet "older run of the same name"
run_deploy 0 "$(version 7 "$OTHER" "$NEW" "$REASON")"; quiet "another install only"
run_deploy 0 "$(version 7 "x$OWN" "$NEW" "$REASON")"; quiet "a name that ends the same"
run_deploy 254; quiet "missing parameter or no permission"
# As a real machine sent it: roundhouse logs JSON, with the reason behind 300 other characters.
JSON='{"ts":"2026-12-27T06:52:33.002Z","level":"error","event":"setup.failed","diagnostics":{"node":"v26.15.1","platform":"linux","arch":"arm64","cwd":"/","roundhouseDir":"/home/ec2-user/.roundhouse","configExists":false,"envExists":true,"pairingStatus":"not found","serviceState":"unknown","error":{"name":"Error","message":"Telegram API getMe failed: Unauthorized (token: 1234...st00)","stack":"Error: Telegram API\\n    at telegramApi (telegram.ts:45:11)"}}}'
run_deploy 0 "$(version 7 "$OWN" "$NEW" '{"level":"info","message":"Preflight passed"}'$'\n'"$JSON"$'\n'"$LAST")"
assert_contains "a reason in a long JSON line" "error: Telegram API getMe failed: Unauthorized" "$OUT"
assert_not_contains "only the message of a JSON line" "telegram.ts" "$OUT"
assert_not_contains "a JSON line: no part of the token" "st00" "$OUT"
for line in '{"level":"fatal","message":"disk is full"}' '{"level":50,"message":"disk is full"}' '{"severity":"ERROR","message":"disk is full"}' \
  '{"event":"setup.failed","message":"disk is full"}' '{"level":"error","message":"","error":"disk is full"}' '{"level":"error","message":"stopped","error":"disk is full"}'; do
  run_deploy 0 "$(version 7 "$OWN" "$NEW" "$line"$'\n'"$LAST")"; assert_contains "a failure in JSON: $line" "disk is full" "$OUT"
done
run_deploy 0 "$(version 7 "$OWN" "$NEW" "$LAST")"; assert_contains "a log of one line is shown" "install failed" "$OUT"
run_deploy 0 "$(version 7 "$OWN" "$NEW" $'x\n[INFO] Installing pack')"; quiet "no line names a failure"
# A tool that prints its input and then fails: nothing of the log may be shown.
broken() { # broken <tool> <case pattern for its arguments and input>
  { echo '#!/usr/bin/env bash'; echo 'in=$(cat)'
    printf 'case "$* $in" in %s) printf "%%s\\n" "$in"; exit 1 ;; esac\n' "$2"
    printf 'printf "%%s\\n" "$in" | %s "$@"\n' "$(command -v "$1")"; } > "${WORK}/bin/$1"
  chmod +x "${WORK}/bin/$1"   # on the PATH of deploy.sh only
  run_deploy 0 "$(version 7 "$OWN" "$NEW" "$REASON")"
  rm -f "${WORK}/bin/$1"
}
broken jq 'matches-nothing'
assert_contains "control: the stub tool works when it does not fail" "Unauthorized" "$OUT"
broken jq '*"link removed"*';        quiet "removing secrets fails"
broken jq '*u001b*';                 quiet "removing control bytes fails"
broken sed '*"getMe failed"*';       quiet "masking registered secrets fails"

# ── 3. bootstrap.sh ─────────────────────────────────────────────────────────
printf '── the machine sends its log before the failure signal ──\n'
# The stub writes down each call, and the log text that was sent.
export RULES="${REPO_ROOT}/deploy/mask-log.sed"
cat > "${WORK}/bin/aws" <<'STUB'
#!/usr/bin/env bash
case " $* " in
  *" /loki/setup-log "*) echo log >> "$WORK/order"; printf '%s' "$*" > "$WORK/sent"; [[ ! -e "$WORK/log-fails" ]] || exit 1 ;;
  *" signal-resource "*) echo signal >> "$WORK/order" ;;
esac
STUB
{
  printf 'set -euo pipefail\nLOGFILE="$WORK/box.log"; REGION=us-east-1; STACK_NAME=s; PACK_CONFIG="$WORK/config"\n'
  printf 'exec > >(tee "$LOGFILE") 2>&1\nget_instance_id() { echo i-1; }\n'
  printf 'fail() { echo "[FAIL] $1"; }; info() { echo "$1"; }\n'
  # The real line, with this repo's file in place of the one beside box.sh.
  grep '^MASK_RULES=' "$BOOTSTRAP_SH" | sed 's#\$(dirname "\${BASH_SOURCE\[0\]}")/mask-log.sed#$RULES#'
  sed -n '/^publish_setup_log() {/,/^}/p' "$BOOTSTRAP_SH"
  sed -n "/^trap '\$/,/^' ERR/p" "$BOOTSTRAP_SH" | sed 's#/opt/aws/bin/cfn-signal#/nonexistent/cfn-signal#g'
  grep "^trap '_exit_rc=" "$BOOTSTRAP_SH"
  printf 'echo "first line"; echo "the real reason"; cat "$WORK/lines"\ncase "$1" in err) false ;; exit) exit 3 ;; pack)\n'
  printf 'PACK_NAME=nope; REGISTRY="$WORK/registry"; echo "  other:" > "$REGISTRY"\n'
  sed -n '/^if ! grep -q "^  ${PACK_NAME}:"/,/^fi/p' "$BOOTSTRAP_SH"
  printf ';; esac\n'
} | sed "s#/tmp/loki-bootstrap-done#${WORK}/done#g" > "${WORK}/box.sh"
: > "${WORK}/lines"
# run_box <err|exit|pack|ok>: then user data signals, as the template does.
run_box() {
  : > "${WORK}/order"; rm -f "${WORK}/sent"; echo secret > "${WORK}/config"
  RC=0
  PATH="${WORK}/bin:${PATH}" bash "${WORK}/box.sh" "$1" >/dev/null 2>&1 || RC=$?
  [[ "$RC" -eq 0 ]] || echo signal >> "${WORK}/order"
  ORDER=$(tr '\n' ' ' < "${WORK}/order")
  SENT=$(cat "${WORK}/sent" 2>/dev/null || true)
}
run_box err
assert_eq "a failed command: log first, then signal" "log signal" "${ORDER:0:10}"
assert_eq "a failed command: exit code" "1" "$RC"
assert_contains "a failed command: the reason is sent" "the real reason" "$SENT"
run_box exit
assert_eq "a failed pack: log first, then signal" "log signal " "$ORDER"
assert_eq "a failed pack: exit code" "3" "$RC"
assert_contains "a failed pack: the reason is sent" "the real reason" "$SENT"
assert_eq "a failed pack: pack config removed" "no" "$([[ -e "${WORK}/config" ]] && echo yes || echo no)"
run_box pack
assert_eq "an unknown pack: log first, then signal" "log signal " "$ORDER"
assert_contains "an unknown pack: the reason is sent" "[FAIL] Pack 'nope' not found" "$SENT"
line_of() { grep -n "$1" "$BOOTSTRAP_SH" | head -1 | cut -d: -f1; }
assert_eq "the trap is set before the pack is looked up" "yes" \
  "$([[ "$(line_of "^trap '_exit_rc=")" -lt "$(line_of '^if ! grep -q "^  ${PACK_NAME}:"')" ]] && echo yes || echo no)"
assert_eq "one EXIT trap only" "1" "$(grep -c '^trap .*EXIT$' "$BOOTSTRAP_SH")"
: > "${WORK}/log-fails"
run_box err
assert_eq "the log cannot be sent: still signals" "log signal" "${ORDER:0:10}"
run_box exit
assert_eq "the log cannot be sent: exit code" "3" "$RC"
rm -f "${WORK}/log-fails"
run_box ok
assert_eq "success: no extra log, exit code 0" "0:" "${RC}:${ORDER}"
assert_eq "success: pack config removed" "no" "$([[ -e "${WORK}/config" ]] && echo yes || echo no)"
assert_contains "sending the log is bounded" "timeout 15 aws ssm put-parameter" \
  "$(sed -n '/^publish_setup_log() {/,/^}/p' "$BOOTSTRAP_SH")"

printf '── a failed setup is never reported as COMPLETE ──\n'
# The real traps, publisher and last line; the done file is in $WORK and the
# waits are short. A status counts when the call ends, 0.2 seconds after its start.
mkdir -p "${WORK}/status-bin"
cat > "${WORK}/status-bin/aws" <<'STUB'
#!/usr/bin/env bash
[[ " $* " != *" FAILED "* ]] || ! grep -qx COMPLETE "$WORK/done" 2>/dev/null || echo yes > "$WORK/stale"
case " $* " in *" /loki/setup-status "*) sleep 0.2; for v in FAILED IN_PROGRESS COMPLETE; do [[ " $* " != *" $v "* ]] || echo "$v" >> "$WORK/status"; done ;; esac
STUB
chmod +x "${WORK}/status-bin/aws"
{
  printf 'set -euo pipefail\nREGION=us-east-1; PACK_CONFIG="$WORK/config"; LOGFILE=/dev/null; MASK_RULES=""; ok() { :; }\n'
  sed -n '/^publish_setup_log() {/,/^}/p' "$BOOTSTRAP_SH"
  sed -n "/^trap '\$/,/^' ERR/p" "$BOOTSTRAP_SH"
  grep "^trap '_exit_rc=" "$BOOTSTRAP_SH"
  printf 'case "$1" in early-err) false ;; early-exit) exit 3 ;; esac\n'
  sed -n '/^# ---- SSM log publisher/,/^set +m/p' "$BOOTSTRAP_SH"
  printf 'until [[ -s "$WORK/status" ]]; do sleep 0.02; done; sleep "$2"\n'
  printf 'case "$1" in err) false ;; exit) exit 3 ;; kill) kill -9 $$ ;; esac\n'
  tail -n 1 "$BOOTSTRAP_SH"
} | sed -e "s#/tmp/loki-bootstrap-done#${WORK}/done#g" -e 's/sleep 30/sleep 0.1/; s/sleep 1 /sleep 0.1 /' > "${WORK}/status.sh"
# last_status <how it ends> <seconds after the first status>: OWN_STATUS is what
# stays after bootstrap alone, LAST_STATUS after user data did its part too. The
# done file of an earlier good run is there.
last_status() {
  : > "${WORK}/status"; echo COMPLETE > "${WORK}/done"
  local rc=0
  PATH="${WORK}/status-bin:${PATH}" bash "${WORK}/status.sh" "$1" "$2" >/dev/null 2>&1 || rc=$?
  sleep 0.6   # time for a late status to come over FAILED
  OWN_STATUS=$(tail -n 1 "${WORK}/status"); DONE_WORD=$(cat "${WORK}/done" 2>/dev/null || true)
  if [[ "$rc" -ne 0 ]]; then echo FAILED >> "${WORK}/status"; touch "${WORK}/done"; fi
  sleep 0.8
  STATUSES=$(sort -u "${WORK}/status" | tr '\n' ' ')
  LAST_STATUS=$(tail -n 1 "${WORK}/status")
}
for after in 0 0.12 0.15; do
  for how in err exit; do
    last_status "$how" "$after"
    assert_eq "${how} after ${after}s: the status stays FAILED" "FAILED" "$LAST_STATUS"
    assert_eq "${how} after ${after}s: it never was COMPLETE" "FAILED IN_PROGRESS " "$STATUSES"
    assert_eq "${how} after ${after}s: also without user data" "FAILED" "$OWN_STATUS"
    [[ "$how" == err ]] || assert_eq "exit after ${after}s: no done file before user data" "" "$DONE_WORD"
  done
done
# The publisher of an earlier good run can still wait to read the done file.
for how in early-err early-exit; do
  rm -f "${WORK}/stale"
  last_status "$how" 0
  assert_eq "${how}: that COMPLETE goes before FAILED is sent" "no" "$([[ -e "${WORK}/stale" ]] && echo yes || echo no)"
  assert_eq "${how}: COMPLETE of the earlier run is gone from the done file" "FAILED" "$DONE_WORD"
  assert_eq "${how}: the status is FAILED, also without user data" "FAILED" "$OWN_STATUS"
done
last_status kill 0.1
assert_not_contains "bootstrap is killed: never COMPLETE" "COMPLETE" "$STATUSES"
last_status ok 0.1
assert_eq "a good setup: COMPLETE" "COMPLETE" "$LAST_STATUS"
assert_eq "a good setup: never FAILED" "COMPLETE IN_PROGRESS " "$STATUSES"
assert_eq "only the last line reports success" "$(wc -l < "$BOOTSTRAP_SH" | tr -d ' ')" \
  "$(grep -n '^[^#]*echo COMPLETE' "$BOOTSTRAP_SH" | cut -d: -f1)"

printf '── the setup log does not go to the console output ──\n'
# The template's own call, with a stand-in that logs as bootstrap.sh does.
{
  echo 'echo "cannot start" >&2'
  echo "LOGFILE='${WORK}/console.log'"
  grep '^exec > >(tee' "$BOOTSTRAP_SH"
  echo 'echo "a line of the log"; echo "an error in the log" >&2; sleep 0.2'
} > "${WORK}/stand-in.sh"
sed -n '/^ *bash \/tmp\/lowkey\/deploy\/bootstrap.sh/,/[^\\]$/p' "${REPO_ROOT}/deploy/cloudformation/template.yaml" \
  | sed "s#/tmp/lowkey/deploy/bootstrap.sh#${WORK}/stand-in.sh#" > "${WORK}/user-data.sh"
CONSOLE=$(bash "${WORK}/user-data.sh" 2>&1)
assert_eq "user data prints only what comes before the log" "cannot start" "$CONSOLE"
assert_eq "the log file has all of it" $'a line of the log\nan error in the log' "$(cat "${WORK}/console.log")"

printf '── the log is masked and goes to the region of the stack ──\n'
cat > "${WORK}/lines" <<LINES
open https://d1.cloudfront.net/?token=${M}+rest/of=token
open https://x/?token%3D${M}2
GET https://api.telegram.org/bot123456789:${BOT}/getMe
{"token": "${M}3"} password=${M}4
https://b.s3.amazonaws.com/k?X-Amz-Credential=${M}5&X-Amz-Signature=${M}6&X-Amz-Security-Token=${M}7
LINES
STACK_REGION=ap-south-1 run_box exit
assert_not_contains "no secret is sent" "$M" "$SENT"
assert_contains "the rest of the line is sent" "/getMe" "$SENT"
assert_contains "sent to the stack's region, not the Bedrock region" "--region ap-south-1" "$SENT"
assert_not_contains "the cut first line is not sent" "first line" "$SENT"

# The same rules in both ways out of the machine: the parameter, and the Run
# Command that the installer sends when setup failed.
{
  sed -n '/^box_log_command() {/,/^}/p' "$INSTALL_SH"
  printf 'CLONE_DIR="$1"; box_log_command\n'
} > "${WORK}/command.sh"
"$TEST_BASH" "${WORK}/command.sh" "$REPO_ROOT" | jq -r '.commands[0]' \
  | sed "s#/var/log/loki-bootstrap.log#${WORK}/log#" > "${WORK}/remote.sh"
# out <lines>: what the Run Command returns for these lines.
out() { printf 'cut\n%s\n' "$1" > "${WORK}/log"; sh "${WORK}/remote.sh"; }
# The parameter gets the same text. (One run of box.sh takes a second.)
grep -E '^(hide|keep)' "${REPO_ROOT}/tests/helpers/mask-log-cases.txt" | grep -v '\\[en]' > "${WORK}/lines"; run_box exit
SENT="${SENT#*the real reason$'\n'}"
assert_eq "both ways out send the same text" "$(out "$(cat "${WORK}/lines")" | tail -n 5)" "$(tail -n 5 <<<"${SENT%% --type String*}")"
assert_not_contains "and it is masked" "LEAK" "$SENT"
masked() { assert_eq "masked on the machine: $1" "$3" "$(out "$2")"; }
kept() { assert_eq "stays readable: $1" "$2" "$(out "$2")"; }
KEY_BEGIN="-----BEGIN PRIVATE"" KEY-----" KEY_END="-----END PRIVATE"" KEY-----"

printf '── one set of rules masks both ways out: by name ──\n'
masked "API key" "api_key=${M}1 next" "api_key=*** next"
masked "API key with a space" "Kiro API key: ${M}1" "Kiro API key: ***"
masked "API key provided" "invalid API key provided: ${M}-12" "invalid API key provided: ***"
masked "provider key" "export PROVIDER_KEY=${M}" "export PROVIDER_KEY=***"
masked "no sign, a digit" "Error: key ${M}${M}12 rejected" "Error: key *** rejected"
masked "JSON" "{\"apiKey\": \"${M} \\\"1\", \"n\": 5}" '{"apiKey": "***", "n": 5}'
masked "JSON list" "{\"tokens\": [\"${M}\", \"${M}\"], \"n\": 5}" '{"tokens": [***], "n": 5}'
masked "JSON in JSON" "{\"m\":\"{\\\"token\\\":\\\"${M}\\\"}\"}" '{"m":"{\"token\":\"***\"}"}'
masked "Python" "{'password': '${M} 1', 'n': 5}" "{'password': '***', 'n': 5}"
masked "quoted, with spaces" "token = \"${M} two\" x" 'token = *** x'
masked "password with spaces" "Password: open sesame ${M}" "Password: ***"
masked "arrow" "token => ${M}" "token => ***"
masked "secret access key" "AWS_SECRET_ACCESS_KEY=${MIX}/+aB" "AWS_SECRET_ACCESS_KEY=***"
masked "color between name and value" "token${ESC}[0m: ${ESC}[33m${M}${ESC}[0m x" "token: *** x"
masked "flag" "run --bot-token ${M} --yes" "run --bot-token *** --yes"
masked "curl -u" "curl -u admin:${M} failed" "curl -u *** failed"
masked "value on the next line" $'Token:\n'"${M}" $'Token:\n***'
masked "JSON value on the next line" $'"password":\n  "'"${M}\"" $'"password":\n***'
masked "two names, then a value" $'Token:\nPassword:\n'"${M}" $'Token:\nPassword:\n***'

printf '── one set of rules masks both ways out: headers, links, shapes ──\n'
masked "Authorization" "Authorization: Basic ${M}" "Authorization: ***"
masked "Authorization in JSON in JSON" "{\\\"Authorization\\\":\\\"Basic ${M}\\\"}" '{\"Authorization\":\"***\"}'
masked "Bearer" "sent Bearer ${M}.x to" "sent Bearer *** to"
masked "user:password@host" "clone https://me:${M}@example.com/x" "clone https://***@example.com/x"
masked "password with @ and /" "clone https://me:${M}@a/${M}@example.com/x" "clone https://***@example.com/x"
masked "user:password@host, no scheme" "to me:${M}@example.com" "to ***@example.com"
masked "database link" "postgres://u:${M}@10.0.0.1:5432/db" "postgres://***@10.0.0.1:5432/db"
masked "signed link" "GET https://b.example.com/k?X-Amz-Signature=${M}&x=1 403" "GET https://b.example.com/k?*** 403"
masked "signed link, no scheme" "k?X-Amz-Signature=${M}" "k?X-Amz-Signature=***"
masked "short signature" "k?sig=${M}" "k?sig=***"
masked "login link" "open http://localhost:1/#t=${M}" "open http://localhost:1/#***"
masked "encoded =" "?token%3D${M}" "?token%3D***"
masked "GitHub token" "got ghp_${MIX}" "got ***"
masked "Kiro key" "got ksk_${M}${M}" "got ***"
masked "AWS key id" "got AKIA${MIX:0:4}ABCDEFGH1234 x" "got *** x"
masked "JWT" "got eyJ${MIX:0:12}.${MIX:0:12}.sig x" "got *** x"
masked "bot token" "GET /bot123456789:${BOT}/getMe" "GET /bot***/getMe"
masked "private key" "${KEY_BEGIN}"$'\n'"${M}"$'\n'"short=="$'\n'"${KEY_END}"$'\nafter' $'***\n***\n***\n***\nafter'
masked "private key on one line" "x ${KEY_BEGIN}\\n${M}\\n${KEY_END}\\n"$'\nafter' $'x ***\\n\nafter'
masked "private key without an end" "${KEY_BEGIN}"$'\n'"${M}"$'\n[FAIL]  stopped' $'***\n***\n[FAIL]  stopped'
masked "private key after its name" $'private_key:\n'"${KEY_BEGIN}"$'\n'"${M}"$'\n'"${KEY_END}" $'private_key:\n***\n***\n***'

printf '── the reason of a failure stays readable ──\n'
kept "missing permission" "User: arn:aws:sts::123456789012:assumed-role/x-role/i-1 is not authorized to perform: secretsmanager:GetSecretValue on resource: arn:aws:secretsmanager:us-east-1:123456789012:secret:/lowkey/x"
kept "max_tokens" "ValidationException: max_tokens: 9 is above the limit"
kept "an AWS error with token in its name" "ExpiredTokenException: The security token included in the request is expired"
kept "no credentials" "Unable to locate credentials. You can configure credentials by running aws login"
kept "a required token" "Telegram bot token is required."
kept "a missing secret" "Secret /lowkey/roundhouse-1-4546/telegram-bot-token was not found"
kept "JSON number" '{"tokens": 5, "level": "error"}'
kept "words that end in sk-" "task-runner-failed at disk-cleanup-step"
kept "npm package link" "npm error 404 Not Found - GET https://registry.npmjs.org/@openclaw%2ffoo - Not found"
kept "paths, versions and ports" "npm:string-width@^4 /opt/lowkey/packs/roundhouse/install.sh:12: git@github.com:o/r localhost:8080 docker -p 1:1"
kept "a prompt before the failure" $'Kiro API key:\n[FAIL]  05:08:19 Pack x install failed'
kept "a message after a name" $'Could not read token:\n  permission denied'

# One case per line: hide or keep, a tab, the text. After it comes a failure
# line of our own log, which must always stay.
OUR_LINE='[FAIL]  05:08:19 Pack x install failed'
while IFS=$'\t' read -r want text; do
  [[ "$want" == hide || "$want" == keep ]] || continue
  text="${text//\\e/$ESC}"; text="${text//\\n/$'\n'}"
  if [[ "$want" == keep ]]; then kept "${text:0:60}" "$text"$'\n'"$OUR_LINE"; continue; fi
  masked_text=$(out "$text"$'\n'"$OUR_LINE")
  assert_not_contains "masked: ${text:0:60}" "LEAK" "$masked_text"
  assert_eq "our own line stays after it" "$OUR_LINE" "${masked_text##*$'\n'}"
done < "${REPO_ROOT}/tests/helpers/mask-log-cases.txt"

masked "color codes take no text with them" "${ESC}[2K${ESC}[1GERROR 404 ${ESC}(B${ESC}[mDISK FULL" "ERROR 404 DISK FULL"
masked "a list ends at ]" $'"tokens": [\n  "a"\n]\nafter' $'"tokens": [\n***\n***\nafter'
masked "our own line ends an open list" $'"tokens": [\n  "a",\n[INFO] x\n  after' $'"tokens": [\n***\n[INFO] x\n  after'
masked "an error ends an open list" $'    tokens = [\nTypeError: x' $'    tokens = ***\nTypeError: x'
masked "a YAML block ends with its indent" $'token: |\n  a\nnext: x\n  after' $'token: ***\n***\nnext: x\n  after'
masked "a YAML list ends" $'tokens:\n  - a\n  - b\nnext: x\n  - after' $'tokens:\n***\n***\nnext: x\n  - after'
masked "one item after a name" $'  "x-api-key",\n  "a",\n  "after"' $'  "x-api-key",\n***\n  "after"'
masked "one line after a name" $'Token:\na\nafter' $'Token:\n***\nafter'

echo 's/broken' > "${WORK}/broken.sed"
echo '# end of rules' >> "${WORK}/broken.sed"
head -n 20 "$RULES" > "${WORK}/half.sed"
for bad in /nonexistent "${WORK}/broken.sed" "${WORK}/half.sed"; do
  RULES="$bad" run_box exit
  assert_eq "rules ${bad##*/}, a failed pack: no log is sent" "3:signal " "$RC:$ORDER"
  RULES="$bad" run_box err
  assert_eq "rules ${bad##*/}, a failed command: no log, bootstrap signals" "1:signal signal " "$RC:$ORDER"
done
assert_eq "no rules: no Run Command" "1:" \
  "$(rc=0; o=$("$TEST_BASH" "${WORK}/command.sh" /nonexistent) || rc=$?; echo "$rc:$o")"
assert_eq "the rules hold no single quote" "0" "$(grep -c "'" "$RULES" || true)"

# ── 4. Text that another machine can write, on the installer's screen ───────
printf '── step, tag and account name on the screen ──\n'
{
  cat "${WORK}/clean.sh"; printf "GREEN=''; NC=''; DIM=''; BOLD=''\n"
  sed -n '/^screen_line() {/,/^}/p; /^print_boot_step() {/,/^}/p' "$INSTALL_SH"
  printf '"$@"\n'
} > "${WORK}/step.sh"
step_line() { "$TEST_BASH" "${WORK}/step.sh" print_boot_step "$1" 5s; }
C1=$'\xc2\x9b' BIDI=$'\xe2\x80\xae'
assert_eq "a step" "  ✓ 3/9 SSM Agent  [5s]" "$(step_line "3/9 SSM Agent")"
assert_eq "an escape written as text" '  ✓ x 033]0;t 007  [5s]' "$(step_line 'x\033]0;t\007')"
assert_eq "a real escape" "  ✓ xy  [5s]" "$(step_line "x${ESC}[2Jy")"
assert_eq "a line break, a carriage return" "  ✓ a b c  [5s]" "$(step_line $'a\nb\rc')"
assert_eq "C1 and right-to-left" "  ✓ a2Jbc  [5s]" "$(step_line "a${C1}2Jb${BIDI}c")"
assert_eq "at most 200 characters" "  ✓ $(printf 'ab %.0s' $(seq 1 66))ab  [5s]" "$(step_line "$(printf 'ab %.0s' $(seq 1 900))")"
assert_eq "a tag" "a  033[2J b [2Jc" "$("$TEST_BASH" "${WORK}/step.sh" screen_line 'a \033[2J '"b${ESC}[2Jc")"
# Stack outputs: the real lines that read them, with an answer that holds escapes.
{
  cat "${WORK}/step.sh" | sed '$d'
  printf 'STACK_NAME=s; DEPLOY_REGION=r\naws() { printf "%%s\\n" "x\\\\033[2J${ESC}[2J"; }\n'
  sed -n '/^  INSTANCE_ID=\$(aws/,/^}/p' "$INSTALL_SH" | sed '$d'
  sed -n '/^    cf_url=\$(aws/,/screen_line/p' "$INSTALL_SH"
  printf 'printf "%%b|" "$INSTANCE_ID" "$PUBLIC_IP" "$cf_url"\n'
} > "${WORK}/outputs.sh"
assert_eq "stack outputs" "x 033[2J [2J|x 033[2J [2J|x 033[2J [2J|" "$(ESC="$ESC" "$TEST_BASH" "${WORK}/outputs.sh")"
# The WebUI outputs, read by the real lines.
{
  printf 'stack_outputs=$(cat)\n'
  sed -n '/^    stack_outputs=\$(printf/,/|| echo/p' "$INSTALL_SH"
  printf 'printf "%%s" "$stack_outputs" | jq -r ".[0].OutputValue"\n'
} > "${WORK}/webui.sh"
assert_eq "WebUI outputs" "x 033[2J [2J" \
  "$(jq -n '{Stacks: [{Outputs: [{OutputKey: "k", OutputValue: "x\\033[2J\u001b[2J"}]}]}' | "$TEST_BASH" "${WORK}/webui.sh")"
# The whole wait, on a machine that fails in its third step.
{
  sed '$d' "${WORK}/step.sh"; printf "RED=''; BLUE=''; YELLOW=''\n"
  sed -n '/^box_log_command() {/,/^}/p; /^wait_for_bootstrap() {/,/^}/p' "$INSTALL_SH"
  cat <<'TAIL'
step() { :; }; info() { echo -e "$1"; }; ok() { echo -e "$1"; }; warn() { echo -e "$1"; }
sleep() { :; }; elapsed_fmt() { echo "$1s"; }; show_ssm_help() { :; }; show_box_failure() { :; }
INSTANCE_ID=i-1; PUBLIC_IP=1.2.3.4; DEPLOY_REGION=r; ENV_NAME=e; DEPLOY_STARTED_AT=x; CLONE_DIR="$1"
aws() {
  local n; n=$(cat "$WORK/polls")
  case "$*" in
    *get-parameter*setup-status*) echo $((n + 1)) > "$WORK/polls"; [[ "$n" -lt 2 ]] && echo IN_PROGRESS || echo FAILED ;;
    *get-parameter*setup-step*) printf '%s\n' "$n/3 a\\033[2J"$'\033[2Jb' ;;
    *send-command*) printf '%s\n' "$*" >> "$WORK/sent-commands"; echo cmd-1 ;;
    *get-command-invocation*) echo WAITING ;;
  esac
}
wait_for_bootstrap
TAIL
} > "${WORK}/wait.sh"
echo 0 > "${WORK}/polls"; : > "${WORK}/sent-commands"
OUT=$(cd "$WORK" && "$TEST_BASH" "${WORK}/wait.sh" "$REPO_ROOT" 2>&1) || true
assert_contains "the wait prints a finished step" "✓ 1/3 a 033[2Jb" "$OUT"
assert_contains "the wait prints the failed step" "Step: 3/3 a 033[2Jb" "$OUT"
assert_not_contains "no escape on the screen during the wait" "$ESC" "$OUT"
assert_eq "one command reads the log, with the rules" "1" \
  "$(grep 'loki-bootstrap.log' "${WORK}/sent-commands" | grep -c 'LC_ALL=C sed -E .*# end of rules')"
: > "${WORK}/sent-commands"; echo 0 > "${WORK}/polls"
(cd "$WORK" && "$TEST_BASH" "${WORK}/wait.sh" /nonexistent >/dev/null 2>&1) || true
assert_not_contains "no rules: the log is not asked for" "loki-bootstrap.log" "$(cat "${WORK}/sent-commands")"
rm -f /tmp/loki-bootstrap-i-1.*
# All real step texts of the packs come through whole.
steps=$(grep -hoE '^ *step "[^"$]*"' "$BOOTSTRAP_SH" "$REPO_ROOT"/packs/*/install.sh | sed 's/^ *step "//; s/"$//')
assert_eq "real step texts do not change" "$steps" \
  "$(while IFS= read -r s; do step_line "$s" | sed 's/^  ✓ //; s/  \[5s\]$//'; done <<<"$steps")"
assert_eq "no such text goes through echo -e" "" \
  "$(grep -nE '(echo -e|info|ok|warn|fail) .*\$\{?(last_step|current_step|fail_step|watermark|name|current_name)\b' "$INSTALL_SH" | grep -v screen_line || true)"

printf '\nPassed: %d  Failed: %d\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
