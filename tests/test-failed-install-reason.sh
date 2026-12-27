#!/usr/bin/env bash
# tests/test-failed-install-reason.sh — a failed install shows why.
# 1. install.sh: show_box_failure prints the end of this install's own log from
#    the SSM parameter /loki/setup-log, without secrets, links or control bytes.
# 2. deploy/bootstrap.sh: a failed machine sends that log before CloudFormation
#    learns of the failure, because the rollback then removes the machine.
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

# ── 1. install.sh ───────────────────────────────────────────────────────────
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
  cat <<'HEAD'
set -euo pipefail
RED=''; BOLD=''; NC=''; BLUE=''
INSTALL_LOG="$WORK/install.log"; _LOG_SECRETS=""
HEAD
  sed -n '/^log_register_secret() {/,/^}/p; /^_LOG_SECRET_NAME=/p; /^_log_redact() {/,/^}/p; /^_ilog() {/,/^}/p; /^aws() {/,/^}/p' "$INSTALL_SH"
  sed -n '/^log_stack_failures() {/,/^}/p; /^clean_remote_text() {/,/^}/p; /^show_box_failure() {/,/^}/p' "$INSTALL_SH"
  sed -n '/^deploy_cfn_stack() {/,/^}/p' "$INSTALL_SH"
  cat <<'TAIL'
info() { :; }
create_s3_bucket() { :; }
format_cfn_deploy_params() { :; }
aws() { :; }
cfn_deploy_with_progress() { return 255; }
fail() { echo "FAIL: $1"; exit 1; }
ENV_NAME=roundhouse-9-2e96; ACCOUNT_ID=111122223333
DEPLOY_REGION=ap-south-1; BEDROCK_REGION=us-east-1
log_register_secret "registered-value-1"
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
    LastModifiedUser: ("arn:aws:sts::111122223333:assumed-role/" + $who)}'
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

LONG='AAlowkeyNotARealTokenJustForThisTest00'
ESC=$'\033'
REASON=$'cut-line\n[STEP 26/27] 05:08:17 Running headless Telegram setup\n\n=====\n'"${ESC}[31m✗${ESC}[0m"$' Telegram API getMe failed: Unauthorized (token: 1234...st00)\n    at telegramApi (telegram.ts:44)\n[FAIL]  05:08:19 Pack \'roundhouse\' install failed'

printf '── this install'"'"'s fresh log ──\n'
run_deploy 0 "$(version 7 "$OWN" "$NEW" "$REASON")"
assert_eq "exit code is still 1" "1" "$RC"
assert_contains "the reason is on the screen" "✗ Telegram API getMe failed: Unauthorized" "$OUT"
assert_contains "the reason is in the installer log" "Telegram API getMe failed: Unauthorized" "$LOG"
assert_contains "it says that setup failed" "Setup failed on the machine" "$OUT"
assert_contains "today's message is still there" "FAIL: CloudFormation deployment failed" "$OUT"
assert_not_contains "the cut first line is left out" "cut-line" "$OUT"
assert_not_contains "stack traces are left out" "at telegramApi" "$OUT"
assert_contains "read in the region the machine writes to" "--region us-east-1" "$(grep history "${WORK}/aws.calls")"

printf '── another install wrote later ──\n'
run_deploy 0 "$(version 7 "$OWN" "$NEW" "$REASON")" "$(version 8 "$OTHER" "$NEW" $'x\nother install\nother install')"
assert_contains "our version is shown" "Unauthorized" "$OUT"
assert_not_contains "theirs is not" "other install" "$OUT"

printf '── a log from before the failure ──\n'
run_deploy 0 "$(version 7 "$OWN" "$NEW" $'x\n[INFO]  Installing pack: roundhouse')"
assert_contains "it says the reason may be missing" "They may not show why it failed" "$OUT"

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
run_deploy 0 "$(version 7 "$OWN" "$NEW" "one line only")"; quiet "one cut line"
for tool in sed jq; do
  mkdir -p "${WORK}/broken"
  # Works for the installer's own calls, fails on the text from the machine.
  printf '#!/usr/bin/env bash\ncase "$*" in *"link removed"*|*u001b*) cat; exit 1 ;; esac\nexec %s "$@"\n' \
    "$(command -v "$tool")" > "${WORK}/broken/${tool}"
  chmod +x "${WORK}/broken/${tool}"
  PATH="${WORK}/broken:${PATH}" run_deploy 0 "$(version 7 "$OWN" "$NEW" "$REASON")"; quiet "cleaning fails (${tool})"
  rm -f "${WORK}/broken/${tool}"
done

printf '── secrets, links and control bytes ──\n'
# Fake values, put together here so that no secret scanner stops on this file.
BODY='FAKEfake0123456789FAKEfake0123456789'
# check <what> <line> <text that must be gone> [text that must stay]
check() {
  run_deploy 0 "$(version 7 "$OWN" "$NEW" $'cut\nbefore\n'"$2"$'\n[FAIL]  05:08:19 Pack \'roundhouse\' install failed')"
  assert_not_contains "$1: not on the screen" "$3" "$OUT"
  assert_not_contains "$1: not in the installer log" "$3" "$LOG"
  assert_contains "$1: the line is still there" "${4:-kept}" "$OUT"
  assert_contains "$1: the other lines are still there" "install failed" "$OUT"
}
check "bot token" "kept 123456789:${LONG} rejected" "$LONG" "rejected"
check "bot token, colored in the middle" "kept 123456789:AAlowkey${ESC}[1mNotARealTokenJustForThisTest00" "NotAReal"
check "bot token with a zero-width space" "kept 123456789:AAlowkey"$'\xe2\x80\x8b'"NotARealTokenJustForThisTest00" "NotAReal"
check "bot token in a link" "kept https://api.telegram.org/bot123456789:${LONG}/getMe" "telegram.org"
check "link" "kept (https://example.com/a?sig=abc)" "example"
check "link without https" "kept d111.cloudfront.net/?x=abc" "cloudfront"
check "link to an address" "kept http://10.0.0.1:8080/x and 10.0.0.1:8080/x" "10.0.0.1"
check "hidden terminal link" "kept ${ESC}]8;;https://example.com/x"$'\a'"text${ESC}]8;;"$'\a' "example"
check "AWS key id" "kept AKIA${BODY:0:4}ABCDEFGH1234" "ABCDEFGH1234"
check "AWS secret key alone" "kept ${BODY}/+aB" "$BODY"
check "GitHub token" "kept ghp_${BODY}" "$BODY"
check "Kiro key" "kept ksk_${BODY:0:20}" "${BODY:0:20}"
check "sk- key" "kept sk-ant-${BODY:0:20}" "${BODY:0:20}"
check "JWT" "kept eyJ${BODY:0:12}.${BODY:0:12}.sigsigsig" "sigsigsig"
check "password=" "kept password=hunter2" "hunter2"
check "password, quoted, with spaces" "kept password = \"open sesame now\"" "sesame"
check "secret in JSON" "kept {\"client_secret\": \"open sesame\"}" "sesame"
check "api_key:" "kept api_key: abc" "abc"
check "token flag" "kept --telegram-bot-token shortvalue" "shortvalue"
check "Authorization header" "kept Authorization: Basic dXNlcjpwYXNz" "dXNlcjpwYXNz"
check "Bearer" "kept Bearer abc.def" "abc.def"
check "registered secret" "kept registered-value-1" "registered-value-1"
check "control bytes" "kept ${ESC}[2J${ESC}]0;title"$'\a\b\x7f'"end" "$ESC" "kept end"
check "C1 control byte" "kept "$'\xc2\x9b'"31mend" $'\xc2\x9b'
check "escape written as text stays text" 'kept \033[2J' "$ESC" '\033[2J'

# ── 2. bootstrap.sh ─────────────────────────────────────────────────────────
printf '── the machine sends its log before the failure signal ──\n'
# The stub writes down each call, and the log text that was sent.
cat > "${WORK}/bin/aws" <<'STUB'
#!/usr/bin/env bash
case " $* " in
  *" /loki/setup-log "*) echo log >> "$WORK/order"; printf '%s' "$*" > "$WORK/sent"; [[ ! -e "$WORK/log-fails" ]] || exit 1 ;;
  *" signal-resource "*) echo signal >> "$WORK/order" ;;
esac
STUB
{
  printf 'set -euo pipefail\nLOGFILE="$WORK/box.log"; REGION=us-east-1; STACK_NAME=s; PACK_CONFIG="$WORK/config"\n'
  printf 'exec > >(tee "$LOGFILE") 2>&1\nget_instance_id() { echo i-1; }\ntouch() { :; }\n'
  sed -n '/^publish_setup_log() {/,/^}/p' "$BOOTSTRAP_SH"
  sed -n "/^trap '\$/,/^' ERR/p" "$BOOTSTRAP_SH" | sed 's#/opt/aws/bin/cfn-signal#/nonexistent/cfn-signal#g'
  grep "^trap '_exit_rc=" "$BOOTSTRAP_SH"
  printf 'echo "the real reason token=abc"\ncase "$1" in err) false ;; exit) exit 3 ;; esac\n'
} > "${WORK}/box.sh"
# run_box <err|exit|ok>: then user data signals, as the template does.
run_box() {
  : > "${WORK}/order"; rm -f "${WORK}/sent"; echo secret > "${WORK}/config"
  RC=0
  PATH="${WORK}/bin:${PATH}" bash "${WORK}/box.sh" "$1" >/dev/null 2>&1 || RC=$?
  [[ "$RC" -eq 0 ]] || echo signal >> "${WORK}/order"
  ORDER=$(tr '\n' ' ' < "${WORK}/order")
}
run_box err
assert_eq "a failed command: log first, then signal" "log signal" "${ORDER:0:10}"
assert_eq "a failed command: exit code" "1" "$RC"
assert_contains "a failed command: the reason is sent, masked" "the real reason token=***" "$(cat "${WORK}/sent")"
run_box exit
assert_eq "a failed pack: log first, then signal" "log signal " "$ORDER"
assert_eq "a failed pack: exit code" "3" "$RC"
assert_contains "a failed pack: the reason is sent" "the real reason" "$(cat "${WORK}/sent")"
assert_eq "a failed pack: pack config removed" "no" "$([[ -e "${WORK}/config" ]] && echo yes || echo no)"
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

printf '\nPassed: %d  Failed: %d\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
