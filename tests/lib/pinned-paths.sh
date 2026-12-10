#!/usr/bin/env bash
# tests/lib/pinned-paths.sh — Resolve pinned flake input paths for CPM tests.
# Sources the flake to find canonical store paths for network-labs.
# Results are cached per-session. Set NETWORK_LABS_PATH env var to override.
set -euo pipefail

_pinned_cache_dir="${TMPDIR:-/var/tmp}/cpm-pinned-paths-$$"
mkdir -p "${_pinned_cache_dir}"
# THE CACHE DIRECTORY USED TO OUTLIVE THE CASE. Every sourcing shell created a
# new `cpm-pinned-paths-$$` and nobody removed it: 66 of them had accumulated in
# /var/tmp here. Reaped on exit, including the paths where this file is sourced
# by a case that runs to completion.
trap 'rm -rf "${_pinned_cache_dir}"' EXIT

# A PATH THAT DID NOT RESOLVE MUST NOT BECOME AN EMPTY STRING.
#
# These helpers are consumed as `dir="$(pinned_hat_dir)"`. A `exit 1` inside
# `$( )` only ends the SUBSHELL, so a failure to resolve -- a transient `nix eval`
# failure under load was enough -- left `dir` EMPTY and the caller went on to
# probe `/GAMP/HAT/emulated-isp-residential-testnet`:
#
#   realpath: /GAMP/HAT/emulated-isp-residential-testnet/intent.nix: No such
#     file or directory
#   FAIL FS-270-HDS-010-SDS-010-SMS-040: exited 1 without a PASS/FAIL line
#
# which reads like a missing fixture rather than a resolution failure. Print the
# reason and exit non-zero from the CALLER's shell too, so the case stops at the
# line that actually failed.

_pinned_network_labs=""

_resolve_network_labs() {
  if [[ -n "${_pinned_network_labs}" ]]; then
    echo "${_pinned_network_labs}"
    return
  fi
  if [[ -n "${NETWORK_LABS_PATH:-}" ]]; then
    _pinned_network_labs="${NETWORK_LABS_PATH}"
    echo "${_pinned_network_labs}"
    return
  fi
  local cache_file="${_pinned_cache_dir}/network-labs-path"
  if [[ -f "${cache_file}" ]]; then
    _pinned_network_labs="$(cat "${cache_file}")"
    echo "${_pinned_network_labs}"
    return
  fi
  local resolved
  if resolved="$(nix eval --no-write-lock-file --impure --raw --expr '
    let flake = builtins.getFlake (toString ./.);
    in flake.inputs.network-labs.outPath or ""
  ' 2>/dev/null)"; then
    if [[ -n "${resolved}" ]]; then
      _pinned_network_labs="${resolved}"
      echo "${resolved}" > "${cache_file}"
      echo "${_pinned_network_labs}"
      return
    fi
  fi
  # A CLOSED STORE CANNOT FETCH, BUT IT CAN STILL ANSWER.
  #
  # The CI shard runs offline (NIX_OFFLINE=1, store closed), so `builtins.getFlake`
  # above cannot resolve a `github:` input and the whole case died with
  #   ERROR: cannot resolve network-labs flake input. Set NETWORK_LABS_PATH.
  #   FAIL FS-270-...-040: internal case ... exited 1 without a PASS/FAIL line
  # `nix flake archive --offline` reads the inputs the store already holds (the warm
  # job put them there) and needs no network. Measured: it returns
  #   .inputs["network-labs"].path = /nix/store/<hash>-source
  # with the store warm and the network closed.
  local repo_root arch resolved_arch
  repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
  if arch="$(nix flake archive --offline --no-write-lock-file --json "path:${repo_root}" 2>/dev/null)"; then
    resolved_arch="$(jq -r '.inputs["network-labs"].path // empty' <<<"${arch}" 2>/dev/null || true)"
    if [[ -n "${resolved_arch}" ]]; then
      _pinned_network_labs="${resolved_arch}"
      echo "${resolved_arch}" > "${cache_file}"
      echo "${_pinned_network_labs}"
      return
    fi
  fi
  echo "ERROR: cannot resolve network-labs flake input. Set NETWORK_LABS_PATH." >&2
  return 1
}

pinned_network_labs() { _resolve_network_labs; }

# The two directory helpers refuse to build a path out of an empty root.
_pinned_require_root() {
  local root
  root="$(_resolve_network_labs)" || return 1
  if [[ -z "${root}" ]]; then
    echo "ERROR: network-labs resolved to an empty path" >&2
    return 1
  fi
  printf '%s\n' "${root}"
}

pinned_hat_dir() {
  local root
  root="$(_pinned_require_root)" || return 1
  printf '%s/GAMP/HAT/emulated-isp-residential-testnet\n' "${root}"
}
pinned_sat_dir() {
  local root
  root="$(_pinned_require_root)" || return 1
  printf '%s/GAMP/SAT\n' "${root}"
}

# A pinned network-labs example directory.
#
# `network-*` repositories may not read fixtures from the `nixos` consumer
# repository; the fixture home for these repositories is `network-labs`, which is
# a pinned flake input. Cases that used to compile a production testing model
# call this instead and get the same store path CI resolves from the lock.
pinned_lab_example() {
  local example="$1"
  local dir
  dir="$(_resolve_network_labs)/examples/${example}"
  if [[ ! -f "${dir}/intent.nix" ]]; then
    echo "ERROR: network-labs example '${example}' has no intent.nix at ${dir}" >&2
    exit 1
  fi
  echo "${dir}"
}
