#!/usr/bin/env bash
# packs/kirocrew/gh.sh — GitHub CLI (gh) for the kirocrew pack.
# Source this file; do not execute directly.
#
# Install only: gh is never signed in here, no token is stored and git
# credentials are left alone. The owner runs 'gh auth login' later.
#
# Source: the official release tarball on github.com/cli/cli, pinned to one
# version and checked against the sha256 that release publishes in
# gh_<version>_checksums.txt. One tarball covers every OS the pack supports
# (AL2023, Ubuntu 22.04); there is one per CPU architecture.
#
# To bump: change the version and both sums together, from
#   https://github.com/cli/cli/releases/download/v<version>/gh_<version>_checksums.txt

KIROCREW_GH_VERSION="2.107.0"
KIROCREW_GH_SHA256_ARM64="2aa49071b5cc4665ae6f3af7d513f874fa9a648daf0aa4107f0630444ffbca1f"
KIROCREW_GH_SHA256_AMD64="3ff57ee1d323cf8ccb836f8fa4e59b9490aec0ebf596478e90f2ddd796bbb270"
# On the gateway unit's PATH and every login shell's PATH.
KIROCREW_GH_BIN="/usr/local/bin/gh"

# kirocrew_gh_arch — print the release name of this CPU (arm64 | amd64).
kirocrew_gh_arch() {
  case "$(uname -m)" in
    aarch64|arm64) echo arm64 ;;
    x86_64|amd64)  echo amd64 ;;
    *) return 1 ;;
  esac
}

# kirocrew_gh_install — make 'gh' available. Returns non-zero when it could
# not; the caller decides what that means (the pack treats gh as optional).
kirocrew_gh_install() {
  local arch sha name url tmp dest
  # shortcut: a gh already on PATH is never replaced, whatever its version;
  # to move to the pinned version, remove it and run the pack again.
  if command -v gh >/dev/null 2>&1 && gh --version >/dev/null 2>&1; then
    ok "GitHub CLI already present: $(gh --version | head -1) — left as it is"
    return 0
  fi

  arch="$(kirocrew_gh_arch)" || { warn "GitHub CLI: unsupported CPU $(uname -m)"; return 1; }
  case "${arch}" in
    arm64) sha="${KIROCREW_GH_SHA256_ARM64}" ;;
    amd64) sha="${KIROCREW_GH_SHA256_AMD64}" ;;
  esac
  name="gh_${KIROCREW_GH_VERSION}_linux_${arch}"
  url="https://github.com/cli/cli/releases/download/v${KIROCREW_GH_VERSION}/${name}.tar.gz"
  tmp="$(mktemp -d)"

  log "Downloading ${url}"
  if ! curl -fsSL --retry 3 --connect-timeout 15 --max-time 180 -o "${tmp}/gh.tar.gz" "${url}"; then
    rm -rf "${tmp}"; warn "GitHub CLI: download failed"; return 1
  fi
  if ! echo "${sha}  ${tmp}/gh.tar.gz" | sha256sum -c - >/dev/null 2>&1; then
    rm -rf "${tmp}"; warn "GitHub CLI: sha256 of the download does not match the pinned value — not installed"; return 1
  fi
  if ! tar -xzf "${tmp}/gh.tar.gz" -C "${tmp}" "${name}/bin/gh"; then
    rm -rf "${tmp}"; warn "GitHub CLI: could not unpack the download"; return 1
  fi

  # /usr/local/bin needs root; without sudo fall back to the user's own bin,
  # which is on the gateway unit's PATH too.
  dest="${KIROCREW_GH_BIN}"
  if ! sudo -n install -m 0755 "${tmp}/${name}/bin/gh" "${dest}" 2>/dev/null; then
    dest="${HOME}/.local/bin/gh"
    if ! install -D -m 0755 "${tmp}/${name}/bin/gh" "${dest}"; then
      rm -rf "${tmp}"; warn "GitHub CLI: could not write ${KIROCREW_GH_BIN} or ${dest}"; return 1
    fi
  fi
  rm -rf "${tmp}"

  if ! "${dest}" --version >/dev/null 2>&1; then
    warn "GitHub CLI: ${dest} does not run"; return 1
  fi
  ok "GitHub CLI installed: $("${dest}" --version | head -1) (${dest})"
}
