#!/usr/bin/env bash
# GAMP-ID: FS-267-HDS-010-SDS-010-SMS-010
# GAMP-SCOPE: software-module-test
#
# The overlay runtime adapter must bind the DEVICE THE PROVIDER CREATES.
#
# Measured defect (cobalt HAT, 2026-12-01): the nebula daemon rendered
# `tun.dev: nebula-garnet` inside the terminator container, and the control plane
# published the same interface as `overlay-garnet`. Every consumer keys on
# `runtimeIfName`, so
#
#   * the renderer's provider-route/rule units and the interface watcher waited
#     for `/sys/class/net/overlay-garnet`, which never appears
#     (`s88-provider-interface-overlay-garnet.service` blocked forever), and the
#     imported overlay routes were never installed;
#   * the carrier route (`<peer addr>/32`) was bound to the non-existent device;
#   * IPv6 went with IPv4: `fd42:1::/64` and `fd42:dead:beef:3::/64` are the
#     peer's tenant prefixes on the overlay, so the cross-site path was dark in
#     both families while every single-site probe still passed.
#
# Cause: the adapter read the device name off `overlay.runtimeNodes.<node>` -- a
# ledger this construction never populates -- so an explicitly modelled overlay
# fell back to the logical name, and a site that then declared `runtimeNodes`
# collided with the explicit entry. No inventory shape both compiled and named a
# real device.
#
# The fix publishes both facts: `providerDevice` (the daemon's device, from
# `nodes.<node>.service.interface`) and `runtimeIfName` (the modelled identity),
# and the renderer binds the first to the second at runtime.
set -euo pipefail

repo_root="${SMS_TEST_REPO_ROOT:-$(git -C "$(dirname "${BASH_SOURCE[0]}")" rev-parse --show-toplevel)}"
source "${repo_root}/tests/lib/direct-test-guard.sh"
source "${repo_root}/tests/lib/pinned-paths.sh"

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || {
    echo "missing required command: $1" >&2
    exit 1
  }
}

require_cmd jq
require_cmd nix

tmp_dir="$(mktemp -d)"
trap 'rm -rf "${tmp_dir}"' EXIT

hat_dir="$(pinned_hat_dir)"
intent_path="${hat_dir}/intent.nix"
nixos_output="${tmp_dir}/nixos-cpm.json"
clab_output="${tmp_dir}/clab-cpm.json"

build_cpm() {
  local inventory="$1"
  local output="$2"

  nix run --no-write-lock-file \
    --extra-experimental-features 'nix-command flakes' \
    "${repo_root}#compile-and-build-control-plane-model" -- \
    "${intent_path}" \
    "${inventory}" \
    "${output}" >/dev/null
}

# The jq program lives in a file, not in a shell single-quoted string: it uses
# both quote characters, so inlining it closed the string early
# (`syntax error near unexpected token ('`) and this case never ran.
cat > "${tmp_dir}/overlay-adapters.jq" <<'JQ'
def interfaces:
  [
    .control_plane_model.data
    | to_entries[] as $enterprise
    | $enterprise.value
    | to_entries[] as $site
    | $site.value.runtimeTargets
    | to_entries[] as $target
    | (($target.value.effectiveRuntimeRealization.interfaces // {}) | to_entries[]?)
    | .value + { target: $target.key, site: $site.key, logicalInterface: .key }
  ];

def overlays:
  .control_plane_model.canonicalOverlays.overlays // [];

# The device a provider node binds is recorded by the engine that owns the
# provider, next to the node's overlay address.
def provider_device($site; $overlay; $node):
  (overlays
    | map(select(.site == $site and .overlay == $overlay))
    | .[0].facts.nodes[$node].service.interface) // null;

[
  interfaces[] as $iface
  | select($iface.sourceKind == "overlay")
  | {
      target: $iface.target,
      overlay: ($iface.overlay // ""),
      logicalNode: ($iface.logicalNode // ""),
      logicalInterface: $iface.logicalInterface,
      runtimeIfName: ($iface.runtimeIfName // ""),
      providerDevice: provider_device($iface.site; ($iface.overlay // ""); ($iface.logicalNode // "")),
      addr4: ($iface.addr4 // ""),
      addr6: ($iface.addr6 // "")
    }
] as $adapters
| {
    count: ($adapters | length),
    # The adapter must bind the provider's device, never the logical name alone.
    misbound: [
      $adapters[]
      | select(.providerDevice == null or .runtimeIfName != .providerDevice)
    ],
    # Both families carry the overlay subnet; the peer link route needs it.
    withoutSubnet: [ $adapters[] | select(.addr4 == "" or .addr6 == "") ],
    adapters: $adapters
  }
JQ

assert_adapter_binds_device() {
  local input="$1"
  local label="$2"
  local report="${tmp_dir}/${label}.overlay-adapters.json"

  jq -f "${tmp_dir}/overlay-adapters.jq" "${input}" > "${report}"

  if [[ "$(jq -r '.count' "${report}")" -eq 0 ]]; then
    echo "FAIL FS-267-HDS-010-SDS-010-SMS-010 ${label}: the fixture models no overlay adapter, so this case proves nothing" >&2
    exit 1
  fi

  if [[ "$(jq -r '.misbound | length' "${report}")" -ne 0 ]]; then
    echo "FAIL FS-267-HDS-010-SDS-010-SMS-010 ${label}: an overlay runtime adapter does not bind its provider device" >&2
    jq '.misbound' "${report}" >&2
    exit 1
  fi

  if [[ "$(jq -r '.withoutSubnet | length' "${report}")" -ne 0 ]]; then
    echo "FAIL FS-267-HDS-010-SDS-010-SMS-010 ${label}: an overlay adapter lost its modelled subnet (both families required)" >&2
    jq '.withoutSubnet' "${report}" >&2
    exit 1
  fi

  echo "PASS FS-267-HDS-010-SDS-010-SMS-010 ${label}: $(jq -r '.count' "${report}") overlay adapter(s) bind the provider device, both families"
}

# Seeded negative: remove the modelled device from the inventory and the compile
# must FAIL naming the missing fact. A silently-invented name is exactly the
# defect this case exists for, so accepting the build here makes it vacuous.
assert_missing_device_rejected() {
  local input_inventory="$1"
  local label="$2"
  local stripped="${tmp_dir}/${label}.no-device.nix"
  local output="${tmp_dir}/${label}.no-device.json"
  local stderr_file="${tmp_dir}/${label}.no-device.stderr"

  python3 - "${input_inventory}" "${stripped}" <<'PY'
import re
import sys

source, target = sys.argv[1], sys.argv[2]
text = open(source, encoding="utf-8").read()
# The provider device is declared as a `service` attrset whose `interface` names
# the tun device. Removing it leaves the node (and its addresses) in place and
# makes the device fact absent.
mutated, count = re.subn(r"\n[ \t]*service = \{[^}]*\};", "\n", text)
if count == 0:
    sys.stderr.write(
        f"seeded negative could not be applied: no provider 'service' block in {source}\n"
    )
    sys.exit(2)
open(target, "w", encoding="utf-8").write(mutated)
PY

  if nix run --no-write-lock-file \
      --extra-experimental-features 'nix-command flakes' \
      "${repo_root}#compile-and-build-control-plane-model" -- \
      "${intent_path}" \
      "${stripped}" \
      "${output}" >/dev/null 2>"${stderr_file}"; then
    echo "FAIL FS-267-HDS-010-SDS-010-SMS-010 ${label}: an overlay with no provider device was accepted" >&2
    exit 1
  fi

  if ! grep -q "no provider device is declared for it" "${stderr_file}"; then
    echo "FAIL FS-267-HDS-010-SDS-010-SMS-010 ${label}: the build failed, but not with the missing-device diagnostic" >&2
    tail -40 "${stderr_file}" >&2
    exit 1
  fi

  echo "PASS FS-267-HDS-010-SDS-010-SMS-010 ${label}: seeded missing provider device rejected"
}

build_cpm "${hat_dir}/inventory-nixos.nix" "${nixos_output}"
build_cpm "${hat_dir}/inventory-clab.nix" "${clab_output}"

assert_adapter_binds_device "${nixos_output}" "nixos"
assert_adapter_binds_device "${clab_output}" "clab"

assert_missing_device_rejected "${hat_dir}/inventory-nixos.nix" "nixos"

echo "PASS fs267-overlay-adapter-binds-provider-device"
