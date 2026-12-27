#!/usr/bin/env bash
# packs/kirocrew/options.sh — what a run of this pack does about an option it
# was not given. Source this file (after ../common.sh and harness.sh).
#
# deploy/bootstrap.sh deletes the pack config when the first install ends. A
# pack run again by hand (`bash packs/kirocrew/install.sh`) then saw no harness
# and no region: it moved a Claude Code or Codex box back to the Kiro agent and
# pointed it at us-east-1.
#
# Now every option not given on this run comes from, in this order:
#   1. the options remembered from the last run (pack_options_save, common.sh)
#   2. what is in effect on the box — for a box installed before options were
#      remembered: the harness marker this pack wrote, Kiro Crew's agent.model,
#      and the region deploy/bootstrap.sh wrote for login shells
#   3. the pack default
# An option given on this run always wins, so `--harness kiro-cli` still moves
# a box back to the Kiro agent, and `--harness-model` still changes the model.
# A harness or model changed in Kiro Crew's own settings since the install is
# kept as well: a run that was not given one does not put the old one back.
#
# Not remembered, on purpose:
#   kiro-api-key, telegram-bot-token   secrets
#   telegram-user-id                   only used together with the bot token
#   channel, kirocrew-version          when they are the pack's own pin, so a
#                                      newer pack still upgrades Kiro Crew

# The one place the version is set. manifest.yaml repeats it (test.sh compares
# them). The ACP adapters in harness.sh go with it.
KIROCREW_VERSION_DEFAULT="0.17.0"
KIROCREW_CHANNEL_DEFAULT="stable"

# kirocrew_region_in_effect [FILE...] — the region this box was set up with:
# the default deploy/bootstrap.sh wrote for login shells, else the region this
# pack wrote into the AWS MCP config. Prints nothing when neither is there.
kirocrew_region_in_effect() {
  local -a files=("$@")
  [[ ${#files[@]} -gt 0 ]] || files=(/etc/profile.d/loki-aws.sh "${HOME}/.kiro/settings/mcp.json")
  local file region
  for file in "${files[@]}"; do
    [[ -r "${file}" ]] || continue
    region="$(grep -oE '(AWS_DEFAULT_REGION:-|AWS_REGION=)[a-z]{2}(-[a-z]+)+-[0-9]+' "${file}" 2>/dev/null \
      | head -1 | sed -E 's/^.*(:-|=)//' || true)"
    if [[ -n "${region}" ]]; then printf '%s\n' "${region}"; return 0; fi
  done
  return 0
}

# kirocrew_harness_in_effect CFG_DIR — the harness this pack moved the box to
# (its marker), or nothing. A box whose owner picked a harness in Kiro Crew's
# own settings has no marker: the pack never set agent.acp_backend there, and
# leaves it alone.
kirocrew_harness_in_effect() {
  local harness
  harness="$(cat "$1/.lowkey-harness" 2>/dev/null || true)"
  if [[ "${harness}" != "kiro-cli" ]] && kirocrew_harness_valid "${harness}"; then
    printf '%s\n' "${harness}"
  fi
  return 0
}

# kirocrew_harness_access_in_effect HARNESS — bedrock or login, read from the
# settings the harness's own pack wrote. No secret is read.
kirocrew_harness_access_in_effect() {
  case "$1" in
    claude-code)
      if grep -q 'CLAUDE_CODE_USE_BEDROCK' "${HOME}/.claude/settings.json" 2>/dev/null; then echo bedrock; else echo login; fi ;;
    codex-cli)
      if grep -q 'amazon-bedrock' "${HOME}/.codex/config.toml" 2>/dev/null; then echo bedrock; else echo login; fi ;;
  esac
  return 0
}

# kirocrew_model_in_effect CFG_DIR — Kiro Crew's agent.model: a model id, or
# "auto". Nothing when it cannot be read or Kiro Crew is not installed yet.
kirocrew_model_in_effect() {
  local model
  model="$(PATH="${HOME}/.local/bin:${PATH}" KIROCREW_HOME="$1" kirocrew config get agent.model 2>/dev/null | head -1 || true)"
  if kirocrew_harness_model_valid "${model}"; then
    printf '%s\n' "${model}"
  fi
  return 0
}

# kirocrew_backend_in_effect CFG_DIR — Kiro Crew's agent.acp_backend as it
# reports it (claude, codex, kas, ...), or nothing when it cannot be read.
kirocrew_backend_in_effect() {
  PATH="${HOME}/.local/bin:${PATH}" KIROCREW_HOME="$1" kirocrew config get agent.acp_backend 2>/dev/null | head -1 || true
}

# kirocrew_python — the Python that runs the installed `kirocrew` command, read
# from its first line. Its bin directory is Kiro Crew's venv. With a space in
# the path (or a very long one) pip writes "#!/bin/sh" there: then the python
# beside the real file.
kirocrew_python() {
  local cmd py
  cmd="$(command -v kirocrew)" || return 1
  py="$(sed -n '1s/^#![[:space:]]*//p' "${cmd}")"
  [[ "${py##*/}" == python* ]] || py="$(dirname "$(readlink -f "${cmd}")")/python3"
  [[ -x "${py}" ]] || return 1
  printf '%s\n' "${py}"
}

# kirocrew_options_resolve — fill every PACK_ARG_* that is still empty after
# PACK_CONFIG and the command line were read. Sets KIROCREW_OPTIONS_KEPT to a
# short list of what was kept from the box, for the log, and
# KIROCREW_MODEL_AUTO=true when Kiro Crew's agent.model is "auto" on a box
# that keeps its harness: the pack then sets no model at all.
kirocrew_options_resolve() {
  local pack=kirocrew cfg_dir was_harness was_access="" was_model=""
  KIROCREW_OPTIONS_KEPT=""
  KIROCREW_MODEL_AUTO=false
  FROM_SECRET_REMEMBERED=false

  PACK_ARG_KIROCREW_HOME="${PACK_ARG_KIROCREW_HOME:-$(pack_option_remembered "${pack}" kirocrew-home)}"
  cfg_dir="${PACK_ARG_KIROCREW_HOME:-${KIROCREW_HOME:-${HOME}/.kiro/crew}}"

  # Region: remembered, else the box's own, else the default.
  if [[ -z "${PACK_ARG_REGION}" ]]; then
    PACK_ARG_REGION="$(pack_option_remembered "${pack}" region)"
    PACK_ARG_REGION="${PACK_ARG_REGION:-$(kirocrew_region_in_effect)}"
    [[ -z "${PACK_ARG_REGION}" ]] || KIROCREW_OPTIONS_KEPT+=" region=${PACK_ARG_REGION}"
    PACK_ARG_REGION="${PACK_ARG_REGION:-us-east-1}"
  fi

  # The profile is remembered and shown, not applied again: the builder
  # profile's sandbox and deny-list settings are written only on a run that is
  # handed the profile (the first install). A re-run leaves them as they are.
  # The gateway unit is written on every run, so it does go by KIROCREW_PROFILE
  # (install.sh step 16: no NoNewPrivileges on builder).
  KIROCREW_PROFILE="${PACK_ARG_PROFILE:-$(pack_option_remembered "${pack}" profile)}"
  [[ -n "${PACK_ARG_PROFILE}" || -z "${KIROCREW_PROFILE}" ]] || KIROCREW_OPTIONS_KEPT+=" profile=${KIROCREW_PROFILE}"
  PACK_ARG_CHANNEL="${PACK_ARG_CHANNEL:-$(pack_option_remembered "${pack}" channel)}"
  PACK_ARG_CHANNEL="${PACK_ARG_CHANNEL:-${KIROCREW_CHANNEL_DEFAULT}}"
  PACK_ARG_KIROCREW_VERSION="${PACK_ARG_KIROCREW_VERSION:-$(pack_option_remembered "${pack}" kirocrew-version)}"
  PACK_ARG_KIROCREW_VERSION="${PACK_ARG_KIROCREW_VERSION:-${KIROCREW_VERSION_DEFAULT}}"
  PACK_ARG_EXTRAS="${PACK_ARG_EXTRAS:-$(pack_option_remembered "${pack}" extras)}"
  PACK_ARG_EXTRAS="${PACK_ARG_EXTRAS:-aws,voice}"
  PACK_ARG_GATEWAY_PORT="${PACK_ARG_GATEWAY_PORT:-$(pack_option_remembered "${pack}" gateway-port)}"
  PACK_ARG_GATEWAY_PORT="${PACK_ARG_GATEWAY_PORT:-5476}"
  PACK_ARG_START_GATEWAY="${PACK_ARG_START_GATEWAY:-$(pack_option_remembered "${pack}" start-gateway)}"
  PACK_ARG_START_GATEWAY="${PACK_ARG_START_GATEWAY:-true}"

  # The Kiro API key is never remembered, only the name of its secret. A key
  # given on this run is used as it is.
  if [[ -z "${PACK_ARG_FROM_SECRET}" && -z "${PACK_ARG_API_KEY}" ]]; then
    PACK_ARG_FROM_SECRET="$(pack_option_remembered "${pack}" from-secret)"
    [[ -z "${PACK_ARG_FROM_SECRET}" ]] || FROM_SECRET_REMEMBERED=true
  fi

  # Harness: what the box runs now. Empty means the Kiro agent, never moved. The
  # marker is asked when nothing else is remembered — also when "kiro-cli" is:
  # a pack from before options were remembered may have moved the box since.
  was_harness="$(pack_option_remembered "${pack}" harness)"
  [[ "${was_harness}" != "kiro-cli" ]] || was_harness=""
  if [[ -n "${was_harness}" ]]; then
    was_access="$(pack_option_remembered "${pack}" harness-access)"
    was_model="$(pack_option_remembered "${pack}" harness-model)"
  else
    was_harness="$(kirocrew_harness_in_effect "${cfg_dir}")"
    if [[ -n "${was_harness}" ]]; then
      was_access="$(kirocrew_harness_access_in_effect "${was_harness}")"
    else
      was_model="$(pack_option_remembered "${pack}" harness-model)"
    fi
  fi

  # Kiro Crew's own settings win over what the pack remembers: the harness and
  # the model can be changed there (Settings → Agent Harness) after the
  # install, and a run that was not told otherwise must not undo that.
  local now_backend now_model="" model_auto=false
  if [[ -n "${was_harness}" ]]; then
    now_backend="$(kirocrew_backend_in_effect "${cfg_dir}")"
    if [[ -n "${now_backend}" && "${now_backend}" != "$(kirocrew_harness_backend "${was_harness}")" ]]; then
      [[ -n "${PACK_ARG_HARNESS}" ]] \
        || KIROCREW_OPTIONS_KEPT+=" harness=(Kiro Crew's own setting '${now_backend}', changed since the pack set ${was_harness})"
      was_harness=""; was_access=""; was_model=""
    else
      # "auto" is a choice too: the pack then sets no model. A model id
      # replaces a remembered one, and is read on a box with nothing
      # remembered; where the pack remembers "no model" (login access) the
      # model is Kiro Crew's to keep. Unreadable: as remembered.
      now_model="$(kirocrew_model_in_effect "${cfg_dir}")"
      case "${now_model}" in
        "")   ;;
        auto) was_model=""; model_auto=true ;;
        *)    if [[ -n "${was_model}" || ! -f "$(pack_options_file "${pack}")" ]]; then was_model="${now_model}"; fi ;;
      esac
    fi
  fi

  if [[ -z "${PACK_ARG_HARNESS}" && -n "${was_harness}" ]]; then
    PACK_ARG_HARNESS="${was_harness}"
    KIROCREW_OPTIONS_KEPT+=" harness=${was_harness}"
  fi
  # Access and model belong to a harness: they are kept only while the harness
  # (and, for the model, the access) stays the one they were chosen for.
  local now_harness="${PACK_ARG_HARNESS}"
  [[ "${now_harness}" != "kiro-cli" ]] || now_harness=""
  if [[ "${now_harness}" == "${was_harness}" ]]; then
    if [[ -z "${PACK_ARG_HARNESS_ACCESS}" && -n "${was_access}" ]]; then
      PACK_ARG_HARNESS_ACCESS="${was_access}"
      KIROCREW_OPTIONS_KEPT+=" harness-access=${was_access}"
    fi
    if [[ -z "${PACK_ARG_HARNESS_MODEL}" && "${PACK_ARG_HARNESS_ACCESS:-bedrock}" == "${was_access:-bedrock}" ]]; then
      if [[ -n "${was_model}" ]]; then
        PACK_ARG_HARNESS_MODEL="${was_model}"
        KIROCREW_OPTIONS_KEPT+=" harness-model=${was_model}"
      elif [[ "${model_auto}" == "true" ]]; then
        KIROCREW_MODEL_AUTO=true
        KIROCREW_OPTIONS_KEPT+=" harness-model=auto"
      fi
    fi
  fi
  KIROCREW_OPTIONS_KEPT="${KIROCREW_OPTIONS_KEPT# }"
}

# kirocrew_options_save HARNESS ACCESS MODEL — remember what this run used.
# Names, ids and choices only: no key and no token (see the list at the top).
kirocrew_options_save() {
  local channel="" version=""
  [[ "${PACK_ARG_CHANNEL}" == "${KIROCREW_CHANNEL_DEFAULT}" ]] || channel="${PACK_ARG_CHANNEL}"
  [[ "${PACK_ARG_KIROCREW_VERSION}" == "${KIROCREW_VERSION_DEFAULT}" ]] || version="${PACK_ARG_KIROCREW_VERSION}"
  # A channel and its version form one download path: keep both or neither.
  [[ -z "${channel}${version}" ]] || { channel="${PACK_ARG_CHANNEL}"; version="${PACK_ARG_KIROCREW_VERSION}"; }
  pack_options_save kirocrew \
    region "${PACK_ARG_REGION}" \
    profile "${KIROCREW_PROFILE:-}" \
    harness "$1" harness-access "$2" harness-model "$3" \
    codex-region "${CODEX_REGION_CHOSEN:-}" codex-region-written "${CODEX_REGION:-}" \
    from-secret "${PACK_ARG_FROM_SECRET}" \
    channel "${channel}" kirocrew-version "${version}" \
    extras "${PACK_ARG_EXTRAS}" \
    gateway-port "${PACK_ARG_GATEWAY_PORT}" \
    start-gateway "${PACK_ARG_START_GATEWAY}" \
    kirocrew-home "${PACK_ARG_KIROCREW_HOME}"
}
