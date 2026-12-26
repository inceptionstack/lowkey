#!/usr/bin/env bash
# tests/test-builder-docker.sh — Docker is installed on the builder profile only
#
# Runs the real setup_docker / install_docker_plugin / docker_plugin_pin
# functions cut from deploy/bootstrap.sh, with dnf, docker, usermod, systemctl,
# sudo, curl and uname replaced by stubs on PATH that log each call. Nothing is
# installed and no network is used.
#
# Tests:
#   1. Profile gate: builder runs the Docker step, every other profile
#      (account_assistant, personal_assistant, empty, unknown) runs nothing
#   2. builder: compose missing and the package's buildx too old for it ->
#      both pinned downloads, checksum checked, installed where Docker looks
#      first
#   3. Re-run on a machine that already has the pinned plugins: no download,
#      no restart of ec2-user's systemd user manager (a first run restarts it)
#   4. Failures stop the step with a [FAIL] line and a non-zero return
#   5. Pins: one https URL + sha256 per plugin per architecture
#   6. Wiring in bootstrap.sh: after the mise step, failure fires the ERR trap
#
# Run: bash tests/test-builder-docker.sh

set -uo pipefail   # no -e: test assertions may expect non-zero exits

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BOOTSTRAP_SH="${REPO_ROOT}/deploy/bootstrap.sh"

PASS=0; FAIL=0

pass()      { printf "  \033[0;32m✓\033[0m %s\n" "$1"; PASS=$((PASS + 1)); }
fail_test() { printf "  \033[0;31m✗\033[0m %s\n" "$1"; FAIL=$((FAIL + 1)); }
header()    { printf "\n\033[1m%s\033[0m\n" "$1"; }

assert_eq() {
  if [[ "$2" == "$3" ]]; then pass "$1"; else fail_test "$1 (expected '$2', got '$3')"; fi
}
assert_contains() {
  if [[ "$3" == *"$2"* ]]; then pass "$1"; else fail_test "$1 (missing '$2')"; fi
}
assert_not_contains() {
  if [[ "$3" != *"$2"* ]]; then pass "$1"; else fail_test "$1 (found '$2')"; fi
}

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# ── The code under test: the real functions, cut from bootstrap.sh ───────────
FUNCTIONS="${WORK}/functions.sh"
{
  echo 'ok()   { echo "[OK]    $1"; }'
  echo 'fail() { echo "[FAIL]  $1"; }'
  echo 'info() { echo "[INFO]  $1"; }'
  sed -n '/^docker_plugin_pin() {/,/^}/p' "$BOOTSTRAP_SH"
  sed -n '/^install_docker_plugin() {/,/^}/p' "$BOOTSTRAP_SH"
  sed -n '/^setup_docker() {/,/^}/p' "$BOOTSTRAP_SH"
} > "$FUNCTIONS"

for fn in docker_plugin_pin install_docker_plugin setup_docker; do
  if grep -q "^${fn}() {" "$FUNCTIONS"; then
    pass "bootstrap.sh defines ${fn}"
  else
    fail_test "bootstrap.sh does not define ${fn}"
  fi
done

# ── Stubs ────────────────────────────────────────────────────────────────────
# Each stub appends its call to $CALLS. State lives in $STATE:
#   plugins/<name>  the plugin is present; the file holds what
#                   `docker <name> version` prints
#   manager-has-group  ec2-user's systemd user manager already holds the
#                   docker group (it started after the group was added)
#   no-user-manager ec2-user's systemd user manager is not running
#   fail/<cmd>      that command fails
#   payload         what the curl stub "downloads"
STUBS="${WORK}/stubs"
mkdir -p "$STUBS"

cat > "${STUBS}/dnf" <<'EOF'
#!/usr/bin/env bash
echo "dnf $*" >> "$CALLS"
[[ ! -e "$STATE/fail/dnf" ]]
EOF

cat > "${STUBS}/docker" <<'EOF'
#!/usr/bin/env bash
echo "docker $*" >> "$CALLS"
case "$1" in
  compose|buildx) cat "$STATE/plugins/$1" 2>/dev/null ;;
  ps)             [[ ! -e "$STATE/fail/docker-ps" ]] ;;
  --version)      echo "Docker version 25.0.0-stub" ;;
esac
EOF

cat > "${STUBS}/usermod" <<'EOF'
#!/usr/bin/env bash
echo "usermod $*" >> "$CALLS"
[[ ! -e "$STATE/fail/usermod" ]]
EOF

cat > "${STUBS}/systemctl" <<'EOF'
#!/usr/bin/env bash
echo "systemctl $*" >> "$CALLS"
case "$1" in
  show)      if [[ -e "$STATE/no-user-manager" ]]; then echo 0; else echo 4242; fi ;;
  restart)   [[ ! -e "$STATE/fail/restart" ]] ;;
  *)         [[ ! -e "$STATE/fail/systemctl" ]] ;;
esac
EOF

cat > "${STUBS}/id" <<'EOF'
#!/usr/bin/env bash
echo 1000
EOF

# getent group docker -> gid 991, unless the group is missing
cat > "${STUBS}/getent" <<'EOF'
#!/usr/bin/env bash
[[ -e "$STATE/no-docker-group" ]] || echo "docker:x:991:ec2-user"
EOF

# ps -o supgid= -p <pid>: the groups the user manager process holds. 9911 and
# 99 are there so that a substring match on 991 would be caught.
cat > "${STUBS}/ps" <<'EOF'
#!/usr/bin/env bash
echo "ps $*" >> "$CALLS"
if [[ -e "$STATE/manager-has-group" ]]; then echo "4,10,991,1000"; else echo "4,10,99,9911,1000"; fi
EOF

# sudo -u ec2-user <cmd...>: log it, then run the command (a stub) as ourselves
cat > "${STUBS}/sudo" <<'EOF'
#!/usr/bin/env bash
echo "sudo $*" >> "$CALLS"
[[ "$1" == "-u" ]] && shift 2
exec "$@"
EOF

cat > "${STUBS}/uname" <<'EOF'
#!/usr/bin/env bash
echo "${STUB_ARCH:-aarch64}"
EOF

# curl ... -o <file> <url>: write the payload to <file>
cat > "${STUBS}/curl" <<'EOF'
#!/usr/bin/env bash
echo "curl $*" >> "$CALLS"
[[ -e "$STATE/fail/curl" ]] && exit 22
out=""
while [[ $# -gt 0 ]]; do
  [[ "$1" == "-o" ]] && out="$2"
  shift
done
cp "$STATE/payload" "$out"
EOF

# install -D -m 0755 <src> <dest>: log it, and the plugin is now what was
# downloaded (the stub payload names the versions it stands for)
cat > "${STUBS}/install" <<'EOF'
#!/usr/bin/env bash
echo "install $*" >> "$CALLS"
[[ -e "$STATE/fail/install" ]] && exit 1
args=("$@")
dest="${args[-1]}"; src="${args[-2]}"
cp "$src" "$STATE/plugins/${dest##*/docker-}"
EOF

chmod +x "${STUBS}"/*

# run_setup PROFILE — fresh call log, run setup_docker under bootstrap's own
# shell options. Sets $out, $rc and $calls.
run_setup() {
  : > "${WORK}/calls"
  out="$(PATH="${STUBS}:${PATH}" CALLS="${WORK}/calls" STATE="${WORK}/state" \
    bash -c 'set -euo pipefail; source "$1"; setup_docker "$2"' _ "$FUNCTIONS" "$1" 2>&1)" && rc=0 || rc=$?
  calls="$(cat "${WORK}/calls")"
}

# new_machine — no plugins, nothing failing, and a download that reports the
# pinned versions but whose hash matches no real pin
new_machine() {
  rm -rf "${WORK}/state"
  mkdir -p "${WORK}/state/plugins" "${WORK}/state/fail"
  echo "stub plugin v5.8.1 v0.39.1" > "${WORK}/state/payload"
}

# package_buildx — the old buildx the AL2023 docker package ships
package_buildx() {
  echo "github.com/docker/buildx 0.12.2-m.2 e9943654268c" > "${WORK}/state/plugins/buildx"
}

# pinned_plugins — both plugins already at the pinned versions
pinned_plugins() {
  echo "Docker Compose version v5.8.1" > "${WORK}/state/plugins/compose"
  echo "github.com/docker/buildx v0.39.1 a1b2c3" > "${WORK}/state/plugins/buildx"
}

# pin_payload_to PLUGIN — rewrite that plugin's pinned hashes in the copy under
# test to the hash of the stub payload, so the "good download" path can run
# without the real binary. The checksum code itself is untouched.
pin_payload_to() {
  local sha
  sha="$(sha256sum "${WORK}/state/payload" | cut -d' ' -f1)"
  sed -i -E "/^    $1:/ s/ [0-9a-f]{64}\"/ ${sha}\"/" "$FUNCTIONS"
}
PRISTINE="${WORK}/functions.pristine.sh"
cp "$FUNCTIONS" "$PRISTINE"

# ── Test 1: the profile gate ─────────────────────────────────────────────────
header "Test: other profiles get no Docker"

for profile in account_assistant personal_assistant "" unknown_profile Builder; do
  new_machine
  run_setup "$profile"
  label="profile '${profile}'"
  assert_eq "${label}: step succeeds" "0" "$rc"
  assert_eq "${label}: runs no command at all" "" "$calls"
  assert_contains "${label}: says Docker is not installed" "Docker not installed" "$out"
done

# ── Test 2: builder on a new machine (package has an old buildx, no compose) ─
header "Test: builder gets Docker, compose and a buildx that compose accepts"

new_machine
package_buildx
pin_payload_to compose
pin_payload_to buildx
run_setup builder

assert_eq "builder: step succeeds" "0" "$rc"
assert_contains "builder: installs the docker package" "dnf install -y docker" "$calls"
assert_contains "builder: downloads the pinned compose for arm64" \
  "https://github.com/docker/compose/releases/download/v5.8.1/docker-compose-linux-aarch64" "$calls"
assert_contains "builder: installs compose for all users" \
  "/usr/local/lib/docker/cli-plugins/docker-compose" "$calls"
assert_contains "builder: compose is mode 0755" "install -D -m 0755" "$calls"
assert_contains "builder: the package's old buildx is replaced by the pinned one" \
  "https://github.com/docker/buildx/releases/download/v0.39.1/buildx-v0.39.1.linux-arm64" "$calls"
assert_contains "builder: pinned buildx goes where Docker looks before the package's copy" \
  "/usr/local/lib/docker/cli-plugins/docker-buildx" "$calls"
assert_contains "builder: says buildx is the pinned version" "[OK]    docker buildx v0.39.1 installed" "$out"
assert_contains "builder: says compose is the pinned version" "[OK]    docker compose v5.8.1 installed" "$out"
assert_contains "builder: ec2-user joins the docker group" "usermod -aG docker ec2-user" "$calls"
assert_contains "builder: docker service enabled and started" "systemctl enable --now docker" "$calls"
assert_contains "builder: docker ps checked as ec2-user" "sudo -u ec2-user docker ps" "$calls"
assert_contains "builder: reports Docker ready" "[OK]    Docker ready for ec2-user" "$out"
assert_not_contains "builder: no [FAIL] line" "[FAIL]" "$out"

assert_contains "builder: ec2-user's user manager is restarted to pick up the group" \
  "systemctl restart user@1000.service" "$calls"

# The order matters: group before the user-manager restart, all before the check
order="$(grep -E '^(dnf install|usermod|systemctl enable|systemctl restart|sudo -u ec2-user docker ps)' "${WORK}/calls" | cut -d' ' -f1,2 | tr '\n' ',')"
assert_eq "builder: package, group, service, user-manager restart, then the ec2-user check" \
  "dnf install,usermod -aG,systemctl enable,systemctl restart,sudo -u," "$order"

new_machine
pinned_plugins
touch "${WORK}/state/no-user-manager"
run_setup builder
assert_eq "no user manager running: step succeeds" "0" "$rc"
assert_not_contains "no user manager running: nothing to restart" "systemctl restart" "$calls"

# A retry after a run that added the group and then failed: ec2-user is in the
# group already, but the running user manager still is not.
new_machine
pinned_plugins
run_setup builder
assert_eq "retry after a half-done run: step succeeds" "0" "$rc"
assert_contains "retry after a half-done run: the stale user manager is restarted" \
  "systemctl restart user@1000.service" "$calls"
assert_contains "retry after a half-done run: the manager's own groups are read" "ps -o supgid= -p 4242" "$calls"

header "Test: builder when the package has neither plugin, on x86_64"

new_machine
pin_payload_to compose
pin_payload_to buildx
STUB_ARCH=x86_64 run_setup builder
assert_eq "x86_64: step succeeds" "0" "$rc"
assert_contains "x86_64: compose binary is the x86_64 one" "docker-compose-linux-x86_64" "$calls"
assert_contains "x86_64: buildx binary is the amd64 one" "buildx-v0.39.1.linux-amd64" "$calls"
assert_contains "x86_64: buildx installed for all users" "/usr/local/lib/docker/cli-plugins/docker-buildx" "$calls"
assert_not_contains "x86_64: no arm64 download" "aarch64" "$calls"

# ── Test 3: re-run on a machine that already has it all ──────────────────────
header "Test: a second bootstrap run changes nothing"

cp "$PRISTINE" "$FUNCTIONS"
new_machine
pinned_plugins
touch "${WORK}/state/manager-has-group"
run_setup builder
assert_eq "re-run: step succeeds" "0" "$rc"
assert_not_contains "re-run: the user manager (and the services in it) is not restarted" "systemctl restart" "$calls"
assert_not_contains "re-run: downloads nothing" "curl" "$calls"
assert_not_contains "re-run: installs no plugin file" "install -D" "$calls"
assert_contains "re-run: says compose is already the pinned version" "docker compose v5.8.1 already installed" "$out"
assert_contains "re-run: says buildx is already the pinned version" "docker buildx v0.39.1 already installed" "$out"
assert_contains "re-run: still makes sure the service is on" "systemctl enable --now docker" "$calls"

# A machine set up before this fix: pinned compose, the package's old buildx.
new_machine
pinned_plugins
package_buildx
pin_payload_to buildx
touch "${WORK}/state/manager-has-group"
run_setup builder
assert_eq "machine with the old buildx: step succeeds" "0" "$rc"
assert_contains "machine with the old buildx: gets the pinned buildx" "buildx-v0.39.1.linux-arm64" "$calls"
assert_not_contains "machine with the old buildx: compose is not downloaded again" "compose/releases" "$calls"

# The pinned copy is installed but Docker still answers with the old one
# (say, a copy in a folder searched earlier): the step must not call it done.
cp "$PRISTINE" "$FUNCTIONS"
new_machine
pinned_plugins
package_buildx
echo "stub plugin that is still 0.12.2" > "${WORK}/state/payload"
pin_payload_to buildx
run_setup builder
assert_eq "old buildx still wins after install: step fails" "1" "$rc"
assert_contains "old buildx still wins after install: says so" "[FAIL]  docker buildx is not v0.39.1 after install" "$out"
assert_not_contains "old buildx still wins after install: no 'Docker ready'" "Docker ready" "$out"

# ── Test 4: failures are loud and stop the step ──────────────────────────────
header "Test: a failed Docker install stops the step"

# The real pins against a wrong binary: the checksum check must refuse it.
cp "$PRISTINE" "$FUNCTIONS"
new_machine
package_buildx
run_setup builder
assert_eq "bad checksum: step fails" "1" "$rc"
assert_contains "bad checksum: says so" "[FAIL]  docker compose plugin checksum mismatch" "$out"
assert_not_contains "bad checksum: the binary is not installed" "install -D" "$calls"
assert_not_contains "bad checksum: stops before the group change" "usermod" "$calls"
assert_not_contains "bad checksum: no 'Docker ready'" "Docker ready" "$out"

# fail_case NAME WHAT_FAILS EXPECTED_MESSAGE COMMAND_THAT_MUST_NOT_RUN
fail_case() {
  cp "$PRISTINE" "$FUNCTIONS"
  new_machine
  package_buildx
  pin_payload_to compose
  pin_payload_to buildx
  if [[ "$2" == no-docker-group ]]; then touch "${WORK}/state/$2"; else touch "${WORK}/state/fail/$2"; fi
  run_setup builder
  assert_eq "$1: step fails" "1" "$rc"
  assert_contains "$1: says so" "[FAIL]  $3" "$out"
  [[ -n "$4" ]] && assert_not_contains "$1: stops there ($4 not run)" "$4" "$calls"
  assert_not_contains "$1: no 'Docker ready'" "Docker ready" "$out"
}

fail_case "dnf fails"            dnf        "dnf install docker failed"                          "usermod"
fail_case "download fails"       curl       "docker compose plugin download failed"              "install -D"
fail_case "plugin copy fails"    install    "docker compose plugin could not be copied"          "usermod"
fail_case "usermod fails"        usermod    "Could not add ec2-user to the docker group"         "systemctl"
fail_case "service start fails"  systemctl  "Could not enable and start the docker service"      "docker ps"
fail_case "user manager restart fails" restart "Could not restart user@1000.service to pick up the docker group" "docker ps"
fail_case "docker group missing" no-docker-group "The docker group does not exist after installing docker" "systemctl restart"
fail_case "docker ps fails"     docker-ps  "ec2-user cannot run 'docker ps' without sudo"       ""

cp "$PRISTINE" "$FUNCTIONS"
new_machine
STUB_ARCH=riscv64 run_setup builder
assert_eq "unknown architecture: step fails" "1" "$rc"
assert_contains "unknown architecture: says so" "[FAIL]  No pinned docker compose plugin for architecture riscv64" "$out"
assert_not_contains "unknown architecture: downloads nothing" "curl" "$calls"

# ── Test 5: the pins ─────────────────────────────────────────────────────────
header "Test: every plugin is pinned by version and sha256"

for plugin in compose buildx; do
  for arch in aarch64 x86_64; do
    pin="$(bash -c 'source "$1"; docker_plugin_pin "$2" "$3"' _ "$PRISTINE" "$plugin" "$arch")"
    if [[ "$pin" =~ ^v[0-9.]+\ https://github\.com/docker/${plugin}/releases/download/(v[0-9]+\.[0-9]+\.[0-9]+)/[^\ ]+\ [0-9a-f]{64}$ ]] \
       && [[ "${pin%% *}" == "${BASH_REMATCH[1]}" ]]; then
      pass "${plugin} ${arch}: pinned version, matching release URL, sha256"
    else
      fail_test "${plugin} ${arch}: bad pin '${pin}'"
    fi
  done
done
assert_not_contains "no pin uses a 'latest' URL" "latest" "$(sed -n '/^docker_plugin_pin() {/,/^}/p' "$BOOTSTRAP_SH")"

# ── Test 6: wiring in bootstrap.sh ───────────────────────────────────────────
header "Test: bootstrap.sh runs the Docker step"

line_of() { grep -n -m1 -- "$1" "$BOOTSTRAP_SH" | cut -d: -f1; }
mise_line="$(line_of '^ok "mise + Node.js setup complete"')"
step_line="$(line_of '^step "Docker (builder profile only)"')"
call_line="$(line_of '^if ! setup_docker "${PROFILE_NAME:-}"; then')"
phase2_line="$(line_of '^step "Phase 2')"

if [[ -n "$step_line" && -n "$call_line" ]]; then
  pass "bootstrap.sh has the Docker step and passes it PROFILE_NAME"
else
  fail_test "bootstrap.sh: Docker step or its setup_docker call is missing"
fi
if [[ -n "$mise_line" && -n "$step_line" && -n "$call_line" && -n "$phase2_line" \
      && "$mise_line" -lt "$step_line" && "$step_line" -lt "$call_line" && "$call_line" -lt "$phase2_line" ]]; then
  pass "Docker step sits after mise and before the pack install (Phase 2)"
else
  fail_test "Docker step is not between mise and Phase 2 (mise=${mise_line} step=${step_line} call=${call_line} phase2=${phase2_line})"
fi

assert_eq "docker is not in the all-profile package list" "0" \
  "$(grep -E '^dnf install -y git ' "$BOOTSTRAP_SH" | grep -c docker || true)"
assert_eq "mise is still installed once, for every profile" "1" \
  "$(grep -c 'https://mise.run' "$BOOTSTRAP_SH")"
assert_eq "bootstrap installs the pinned Node.js" "1" \
  "$(grep -cxF 'mise use -g "node@${NODE_VERSION}"' "$BOOTSTRAP_SH")"
# The docs name both versions: they must be the ones bootstrap installs.
mise_pin="$(sed -nE 's/^export MISE_VERSION=(v[0-9.]+)$/\1/p' "$BOOTSTRAP_SH")"
node_pin="$(sed -nE 's/^NODE_VERSION=([0-9]+\.[0-9]+\.[0-9]+)$/\1/p' "$BOOTSTRAP_SH")"
assert_eq "docs/profiles/builder.mdx names the pinned mise and Node.js" "1" \
  "$(grep -cF "${mise_pin:-no mise pin} with Node.js ${node_pin:-no node pin}." "${REPO_ROOT}/docs/profiles/builder.mdx")"

# The lines from the step to the end of its `if`, run under bootstrap's shell
# options with an ERR trap, as bootstrap has: a failure must fire the trap and
# stop the script; a non-builder profile must carry on.
WIRING="${WORK}/wiring.sh"
{
  echo 'set -euo pipefail'
  echo 'trap '\''echo "ERR-TRAP-FIRED"'\'' ERR'
  echo 'step() { echo "[STEP] $1"; }'
  cat "$PRISTINE"
  sed -n "${step_line:-0},\$p" "$BOOTSTRAP_SH" | sed -n '1,/^fi$/p'
  echo 'echo "BOOTSTRAP-CONTINUES"'
} > "$WIRING"

run_wiring() {
  : > "${WORK}/calls"
  out="$(PATH="${STUBS}:${PATH}" CALLS="${WORK}/calls" STATE="${WORK}/state" PROFILE_NAME="$1" \
    bash "$WIRING" 2>&1)" && rc=0 || rc=$?
}

new_machine
touch "${WORK}/state/fail/dnf"
run_wiring builder
assert_eq "failed Docker step: bootstrap exits non-zero" "1" "$rc"
assert_contains "failed Docker step: the ERR trap fires (FAILED status + cfn-signal)" "ERR-TRAP-FIRED" "$out"
assert_not_contains "failed Docker step: bootstrap does not carry on" "BOOTSTRAP-CONTINUES" "$out"

new_machine
touch "${WORK}/state/fail/dnf"            # would fail, if it were called
run_wiring account_assistant
assert_eq "other profile: bootstrap carries on" "0" "$rc"
assert_contains "other profile: next step is reached" "BOOTSTRAP-CONTINUES" "$out"
assert_not_contains "other profile: ERR trap does not fire" "ERR-TRAP-FIRED" "$out"

new_machine
touch "${WORK}/state/fail/dnf"
( unset PROFILE_NAME; : > "${WORK}/calls"
  PATH="${STUBS}:${PATH}" CALLS="${WORK}/calls" STATE="${WORK}/state" bash "$WIRING" > "${WORK}/unset.out" 2>&1
  echo "$?" > "${WORK}/unset.rc" )
assert_eq "PROFILE_NAME unset: bootstrap carries on, no Docker" "0" "$(cat "${WORK}/unset.rc")"

# ── Summary ──────────────────────────────────────────────────────────────────
echo ""
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "  Builder Docker Tests"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
printf "  \033[0;32mPassed:\033[0m  %d\n" "${PASS}"
printf "  \033[0;31mFailed:\033[0m  %d\n" "${FAIL}"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

if [[ "${FAIL}" -gt 0 ]]; then
  printf "\033[0;31m✗ %d test(s) failed\033[0m\n\n" "${FAIL}"
  exit 1
else
  printf "\033[0;32m✓ All builder Docker tests passed\033[0m\n\n"
  exit 0
fi
