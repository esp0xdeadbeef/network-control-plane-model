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

# An overlay whose inventory declares the provider's device for that node. Those
# are the adapters this contract governs: the device is a runtime fact and must be
# published beside the modelled identity, never derived from the logical name.
def declared_devices:
  [
    (.control_plane_model.canonicalOverlays.overlays // [])[] as $ov
    | ($ov.facts.runtimeNodes // $ov.runtimeNodes // {}) | to_entries[]
    | { site: $ov.site, overlay: $ov.overlay, node: .key, device: (.value.service.interface // null) }
    | select(.device != null)
  ];

(declared_devices) as $declared
| [
    interfaces[] as $iface
    | select($iface.sourceKind == "overlay")
    | select(any($declared[]; .overlay == $iface.overlay and .device == $iface.runtimeIfName) or $iface.providerDevice != null)
    | {
        target: $iface.target,
        overlay: ($iface.overlay // ""),
        logicalNode: ($iface.logicalNode // ""),
        logicalInterface: $iface.logicalInterface,
        runtimeIfName: ($iface.runtimeIfName // ""),
        providerDevice: ($iface.providerDevice // null),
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

# Seeded negative: remove the provider device from the ledger that declares it and
# the compile must FAIL naming the missing fact. Silently keeping the logical name
# is exactly the defect this case exists for, so accepting the build here would
# make the case vacuous.
assert_missing_device_rejected() {
  local label="$1"
  local output="${tmp_dir}/${label}.no-device.json"
  local stderr_file="${tmp_dir}/${label}.no-device.stderr"
  # The fixture imports `../../SAT/inventory.nix` RELATIVE TO ITS OWN LOCATION, so
  # copying only the fixture directory breaks that import and the compile fails for
  # an unrelated reason ("path '/tmp/SAT/intent.nix' does not exist"). Copy the tree
  # the fixture expects to sit in: GAMP/ and SAT/ keep their relative positions.
  local root="${tmp_dir}/${label}-root"
  local fixture="${root}/GAMP/HAT/$(basename "${hat_dir}")"

  # `hat_dir` is <tree>/GAMP/HAT/<fixture>; reproduce exactly that shape so the
  # fixture's own `../../SAT/...` import still resolves.
  # The pinned fixture lives at <tree>/GAMP/HAT/<fixture> and imports
  # `../../SAT/...`, which resolves to <tree>/GAMP/SAT. Both are copied, and the
  # copies are made writable: a store tree is read-only, so an un-mode-changed copy
  # cannot be mutated and cannot even be removed.
  local gamp="${root}/GAMP"
  mkdir -p "${gamp}"
  cp -r --no-preserve=mode,ownership "$(dirname "${hat_dir}")" "${gamp}/HAT"
  cp -r --no-preserve=mode,ownership "$(dirname "$(dirname "${hat_dir}")")/SAT" "${gamp}/SAT"
  chmod -R u+w "${root}"

  python3 - "${fixture}/overlay-vpn-runtime-adapters.nix" <<'PY'
import re
import sys

path = sys.argv[1]
text = open(path, encoding="utf-8").read()
# Each overlay node declares its device as `service = { interface = ...; ... };`.
# Removing that block leaves the node (and its addresses) in place and makes the
# device fact absent, which is the only thing this negative is about.
mutated, count = re.subn(r"\n[ \t]*service = \{[^}]*\};", "", text)
if count == 0:
    sys.stderr.write(
        "seeded negative could not be applied: no 'service' block in %s\n" % path
    )
    sys.exit(2)
open(path, "w", encoding="utf-8").write(mutated)
print("seeded: removed %d provider device block(s)" % count)
PY

  if nix run --no-write-lock-file \
      --extra-experimental-features 'nix-command flakes' \
      "${repo_root}#compile-and-build-control-plane-model" -- \
      "${fixture}/intent.nix" \
      "${fixture}/inventory-nixos.nix" \
      "${output}" >/dev/null 2>"${stderr_file}"; then
    echo "FAIL FS-267-HDS-010-SDS-010-SMS-010 ${label}: an overlay with no provider device was accepted" >&2
    exit 1
  fi

  if ! grep -qiE "runtimeNodes|service\.interface|no provider device|device is declared" "${stderr_file}"; then
    echo "FAIL FS-267-HDS-010-SDS-010-SMS-010 ${label}: the build failed, but not with a missing-device diagnostic" >&2
    tail -40 "${stderr_file}" >&2
    exit 1
  fi

  echo "PASS FS-267-HDS-010-SDS-010-SMS-010 ${label}: seeded missing provider device rejected"
}

build_cpm "${hat_dir}/inventory-nixos.nix" "${nixos_output}"
build_cpm "${hat_dir}/inventory-clab.nix" "${clab_output}"

assert_adapter_binds_device "${nixos_output}" "nixos"
assert_adapter_binds_device "${clab_output}" "clab"

assert_missing_device_rejected "nixos"

echo "PASS fs267-overlay-adapter-binds-provider-device"
