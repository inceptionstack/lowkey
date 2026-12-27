#!/usr/bin/env bash
# packs/kirocrew/harness.sh — which code harness Kiro Crew starts new chats on.
# Source this file (after ../common.sh); do not execute it.
#
# Kiro Crew picks the harness per new session from `agent.acp_backend`
# (Settings → Agent Harness). Its own Kiro engine is the default (this pack calls
# that choice "kiro-cli", the name from when it ran Kiro CLI); every other
# harness is marked Experimental upstream: https://kiro.dev/docs/crew/features/agent-backends/
#
#   harness      agent.acp_backend   what Crew needs on the box
#   kiro-cli     ""  (no choice:     Crew's own Kiro engine         (install.sh step 10a)
#                Crew's default)
#   claude-code  "claude"            claude CLI + claude-agent-acp adapter
#   codex-cli    "codex"             codex CLI  + codex-acp adapter, and a sandbox
#                                    floor for Codex (Crew refuses Codex unsandboxed)
#
# The CLIs come from the sibling packs (packs/claude-code, packs/codex-cli):
# this file runs their install.sh, it does not copy them. LOWKEY_PARENT_PACK
# tells the sibling it runs inside this pack (step count, see common.sh).

# shellcheck source=../codex-cli/resources/codex-region.sh
source "$(dirname "${BASH_SOURCE[0]}")/../codex-cli/resources/codex-region.sh"

KIROCREW_HARNESSES=(kiro-cli claude-code codex-cli)
KIROCREW_HARNESS_ACCESSES=(bedrock login)

# ACP adapters, pinned to the versions the pinned Kiro Crew (options.sh) was
# tested against, not to the newest: Kiro Crew names a tested range. Read them
# from its wheel: CLAUDE_ACP_TESTED_VERSION in acp/client_claude_session.py and
# the codex-acp pin in agent_sdk/backends_launch.py.
# codex-acp must be 2.17.0 or newer (Kiro Crew's range is 2.x): the first one
# with the external-sandbox mode that kirocrew_harness_codex_one_sandbox needs.
KIROCREW_CLAUDE_ACP_PKG="@agentclientprotocol/claude-agent-acp"
KIROCREW_CLAUDE_ACP_VERSION="0.115.0"
KIROCREW_CODEX_ACP_PKG="@agentclientprotocol/codex-acp"
KIROCREW_CODEX_ACP_VERSION="2.17.0"
# Oldest Claude Code the default models (Sonnet 5.5, Opus 5.5, Fable 5.2)
# accept. An older one installs fine and then fails every chat with
# "400 ... version 2.1.280 or newer is required". The version itself is
# pinned in packs/claude-code/install.sh.
KIROCREW_CLAUDE_CODE_MIN_VERSION="2.1.280"

# kirocrew_harness_valid NAME — 0 when NAME is a supported harness.
kirocrew_harness_valid() {
  local h
  for h in "${KIROCREW_HARNESSES[@]}"; do [[ "$1" == "$h" ]] && return 0; done
  return 1
}

# kirocrew_harness_access_valid NAME — 0 when NAME is a supported access type.
kirocrew_harness_access_valid() {
  local a
  for a in "${KIROCREW_HARNESS_ACCESSES[@]}"; do [[ "$1" == "$a" ]] && return 0; done
  return 1
}

# kirocrew_harness_model_valid ID — 0 when ID is safe to write into JSON, TOML
# and a shell env file. Model ids are letters, digits and . _ : / [ ] -
# (for example us.anthropic.claude-sonnet-5-5, openai.gpt-6.2-sol, name[1m]).
kirocrew_harness_model_valid() {
  # In a bracket expression "]" must come first and "-" last.
  local re='^[A-Za-z0-9][]A-Za-z0-9._:/[-]*$'
  [[ ${#1} -le 128 && "$1" =~ ${re} ]]
}

# kirocrew_harness_version_ge HAVE MIN — 0 when version HAVE is MIN or newer.
kirocrew_harness_version_ge() {
  [[ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -1)" == "$2" ]]
}

# kirocrew_harness_backend HARNESS — the value Kiro Crew stores in agent.acp_backend.
kirocrew_harness_backend() {
  case "$1" in
    claude-code) echo "claude" ;;
    codex-cli)   echo "codex" ;;
    *)           echo "" ;;
  esac
}

# kirocrew_harness_default_model HARNESS ACCESS — the first agent's model when
# none was chosen. Empty means "leave it to the harness" (Kiro Crew: auto).
kirocrew_harness_default_model() {
  case "$1:$2" in
    claude-code:bedrock) echo "us.anthropic.claude-sonnet-5-5" ;;  # Bedrock inference profile
    codex-cli:bedrock)   echo "openai.gpt-6.2-sol" ;;              # Bedrock (Mantle) model id
    codex-cli:login)     echo "gpt-5.4" ;;                         # OpenAI model id
    *)                   echo "" ;;                                # kiro-cli, claude-code:login
  esac
}

# kirocrew_harness_validate HARNESS ACCESS MODEL — print one clear error and
# return 2 on the first bad value. An empty HARNESS means "not chosen".
kirocrew_harness_validate() {
  local harness="$1" access="$2" model="$3"
  if [[ -n "${harness}" ]] && ! kirocrew_harness_valid "${harness}"; then
    echo "error: --harness must be one of: ${KIROCREW_HARNESSES[*]} (got: ${harness})" >&2
    return 2
  fi
  if [[ -n "${access}" ]] && ! kirocrew_harness_access_valid "${access}"; then
    echo "error: --harness-access must be one of: ${KIROCREW_HARNESS_ACCESSES[*]} (got: ${access})" >&2
    return 2
  fi
  if [[ -n "${model}" ]] && ! kirocrew_harness_model_valid "${model}"; then
    echo "error: --harness-model is not a valid model id (letters, digits and . _ : / [ ] - only; got: ${model})" >&2
    return 2
  fi
  # Catch the two mix-ups that would otherwise fail on the first chat: an
  # OpenAI id sent to Bedrock, or a Bedrock id sent to OpenAI.
  if [[ "${harness}" == "codex-cli" && -n "${model}" ]]; then
    if [[ "${access:-bedrock}" == "bedrock" && "${model}" != *openai.* ]]; then
      echo "error: --harness-model '${model}' is not a Bedrock model id for Codex (expected like openai.gpt-6.2-sol). Use --harness-access login for OpenAI ids." >&2
      return 2
    fi
    if [[ "${access}" == "login" && "${model}" == *.* && "${model}" =~ ^(us|eu|ap|global|openai|anthropic|amazon)\. ]]; then
      echo "error: --harness-model '${model}' looks like a Bedrock id, but --harness-access is login (OpenAI). Use an OpenAI id like gpt-5.4." >&2
      return 2
    fi
  fi
  return 0
}

# kirocrew_harness_sandbox_floor CFG_DIR — make Codex sessions always run in
# Kiro Crew's sandbox, whatever agent.sandbox says (the builder profile sets
# it to "off", and Kiro Crew refuses to start Codex unsandboxed). Other
# harnesses keep the profile's setting; floors already set for them are kept.
#
# Written with `kirocrew config set`: Kiro Crew holds a config file edited by
# another program for review, and a held edit is not in effect.
kirocrew_harness_sandbox_floor() {
  local file="$1/config.local.json" floors='{"codex":"auto"}'
  if [[ -s "${file}" ]]; then
    floors="$(jq -c '((.agent.harness_sandbox // {}) | if type == "object" then . else {} end) + {codex: "auto"}' "${file}" 2>/dev/null)" \
      || floors='{"codex":"auto"}'
  fi
  kirocrew config set --local agent.harness_sandbox "${floors}" >/dev/null \
    || fail "kirocrew config set --local agent.harness_sandbox failed"
  ok "agent.harness_sandbox.codex=auto (Codex sessions always run in Kiro Crew's sandbox)"
}

# kirocrew_harness_codex_one_sandbox CFG_DIR — let Kiro Crew's sandbox be the
# only one around Codex. In its read-only mode Codex starts a second sandbox
# (bwrap) inside Kiro Crew's, whose seccomp filter refuses the mount, so the
# first try of every command fails ("bwrap: Failed to make / slave").
# In external-sandbox mode Codex starts none and asks Kiro Crew before each
# command it does not count as a plain read. Kiro Crew refuses to start Codex
# when its own sandbox is off, so Codex never runs without one.
# An owner who set the option to false keeps that.
kirocrew_harness_codex_one_sandbox() {
  local file
  for file in "$1/config.local.json" "$1/config.json"; do
    if jq -e '.agent.codex_external_sandbox == false' "${file}" &>/dev/null; then
      warn "agent.codex_external_sandbox is false in ${file}; kept. The first try of each Codex command will fail."
      return 0
    fi
  done
  # Not fatal: a Kiro Crew before 0.17 (--kirocrew-version) has no such option.
  if kirocrew config set --local agent.codex_external_sandbox true >/dev/null 2>&1; then
    ok "agent.codex_external_sandbox=true (Codex starts no second sandbox of its own)"
  else
    warn "agent.codex_external_sandbox not set: the first try of each Codex command will fail"
  fi
}

# kirocrew_harness_npm_global PKG@VERSION — npm install -g, the way the
# codex-cli pack does it: directly when the prefix is user-writable (mise),
# else with sudo.
kirocrew_harness_npm_global() {
  local spec="$1" prefix
  prefix="$(npm prefix -g 2>/dev/null || echo /usr/local)"
  if [[ -w "${prefix}" ]]; then
    npm install -g "${spec}"
  else
    sudo --preserve-env=PATH npm install -g "${spec}"
  fi
}

# kirocrew_harness_link_bin NAME — put an npm-global command where the
# kirocrew-gateway unit's PATH finds it (~/.local/bin).
kirocrew_harness_link_bin() {
  local name="$1"
  pack_link_tool "${name}" "${HOME}/.local/bin" || fail "${name} not found on PATH after install"
}

# kirocrew_harness_install HARNESS ACCESS MODEL REGION — install the harness
# CLI (sibling pack), its model access, and the ACP adapter Kiro Crew spawns.
# Codex on Bedrock calls CODEX_REGION (set by install.sh), not REGION.
kirocrew_harness_install() {
  local harness="$1" access="$2" model="$3" region="$4"
  local packs_dir; packs_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  require_cmd npm node python3

  case "${harness}" in
    claude-code)
      # The sibling pack installs the CLI and writes the Bedrock settings
      # (instance role; no key) or, for login, no credentials at all.
      # --tool-approvals ask: tools pre-approved in Claude's own settings
      # would skip Kiro Crew's approval, deny and audit steps.
      local -a cc_args=(--region "${region}" --access "${access}" --tool-approvals ask)
      [[ -n "${model}" && "${access}" == "bedrock" ]] && cc_args+=(--model "${model}")
      LOWKEY_PARENT_PACK=kirocrew bash "${packs_dir}/claude-code/install.sh" "${cc_args[@]}"
      export PATH="${HOME}/.local/bin:${PATH}"
      # Fail here, not at the first chat: Kiro Crew's adapter runs this claude.
      local cc_have
      cc_have="$(claude --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1 || true)"
      kirocrew_harness_version_ge "${cc_have:-0}" "${KIROCREW_CLAUDE_CODE_MIN_VERSION}" \
        || fail "Claude Code ${cc_have:-not found} is older than ${KIROCREW_CLAUDE_CODE_MIN_VERSION}, the oldest version the default models accept. Raise the pin in packs/claude-code/install.sh."
      kirocrew_harness_npm_global "${KIROCREW_CLAUDE_ACP_PKG}@${KIROCREW_CLAUDE_ACP_VERSION}"
      export PATH="$(npm prefix -g)/bin:${PATH}"
      kirocrew_harness_link_bin claude-agent-acp
      ;;
    codex-cli)
      # Codex's own config needs a model also when Kiro Crew's is "auto".
      model="${model:-$(kirocrew_harness_default_model codex-cli "${access}")}"
      LOWKEY_PARENT_PACK=kirocrew bash "${packs_dir}/codex-cli/install.sh" --region "${region}" --model "${model}"
      export PATH="$(npm prefix -g)/bin:${PATH}"
      if [[ "${access}" == "bedrock" ]]; then
        # Codex's built-in amazon-bedrock provider uses the AWS credential
        # chain (the instance role). The region goes in the file because the
        # gateway service does not read the login shell's environment.
        python3 "${packs_dir}/codex-cli/resources/bedrock-config.py" \
          "${HOME}/.codex/config.toml" "${model}" --owner kirocrew --region "${CODEX_REGION:-${region}}"
        chmod 600 "${HOME}/.codex/config.toml"
        codex_region_check "${CODEX_REGION:-${region}}"
      else
        # login: an earlier Bedrock install must not keep Codex on Bedrock.
        python3 "${packs_dir}/codex-cli/resources/bedrock-config.py" \
          "${HOME}/.codex/config.toml" --remove --owner kirocrew
      fi
      kirocrew_harness_npm_global "${KIROCREW_CODEX_ACP_PKG}@${KIROCREW_CODEX_ACP_VERSION}"
      kirocrew_harness_link_bin codex
      kirocrew_harness_link_bin codex-acp
      ;;
  esac
}

# kirocrew_harness_apply_config CFG_DIR HARNESS MODEL — tell Kiro Crew which
# harness new chats start on and which model the first agent uses.
#
# Uses `kirocrew config set`, so the values land in config.json and stay
# changeable from Settings → Agent Harness. CFG_DIR/.lowkey-harness records
# what this pack set, so that only a box this pack moved OFF the Kiro agent is ever
# moved back: a plain kiro-cli install never touches agent.acp_backend.
kirocrew_harness_apply_config() {
  local cfg_dir="$1" harness="$2" model="$3"
  local marker="${cfg_dir}/.lowkey-harness" backend previous=""
  backend="$(kirocrew_harness_backend "${harness}")"
  [[ -f "${marker}" ]] && previous="$(cat "${marker}" 2>/dev/null || true)"

  if [[ -n "${backend}" ]]; then
    kirocrew config set agent.acp_backend "${backend}" >/dev/null \
      || fail "kirocrew config set agent.acp_backend ${backend} failed"
    # Coming from another harness with no model for this one: a model id of
    # the old harness must not stay behind as the default.
    if [[ -z "${model}" && -n "${previous}" && "${previous}" != "${harness}" ]]; then
      kirocrew config set agent.model auto >/dev/null || true
    fi
    mkdir -p "${cfg_dir}"
    printf '%s\n' "${harness}" > "${marker}"
    ok "Kiro Crew: new chats start on ${harness} (agent.acp_backend=${backend})"
  elif [[ -n "${previous}" && "${previous}" != "kiro-cli" ]]; then
    kirocrew config set agent.acp_backend "" >/dev/null \
      || fail "kirocrew config set agent.acp_backend '' failed"
    [[ -n "${model}" ]] || kirocrew config set agent.model auto >/dev/null || true
    rm -f "${marker}"
    ok "Kiro Crew: harness choice cleared, new chats start on Kiro Crew's default again (was ${previous})"
  fi

  if [[ -n "${model}" ]]; then
    kirocrew config set agent.model "${model}" >/dev/null \
      || fail "kirocrew config set agent.model ${model} failed"
    ok "Kiro Crew: default model of the first agent is ${model} (agent.model)"
  fi
}
