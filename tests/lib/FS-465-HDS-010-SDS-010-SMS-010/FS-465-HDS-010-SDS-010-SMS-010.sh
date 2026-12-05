#!/usr/bin/env bash
# GAMP-ID: FS-465-HDS-010-SDS-010-SMS-010
# GAMP-SCOPE: software-module-test
#
# SPEC:   GAMP/SMS/FS-465-HDS-010-SDS-010-SMS-010.md
# OWNER:  network-control-plane-model
# MODULE: technology-independent overlay path MTU resolver
#
# FS-465 applies the overlay transport contract to every selected overlay
# technology, not to one implementation. The case proves both directions:
#
#   positive 1  a provider-contract overlay's declared MTU reaches BOTH source
#               advertisement surfaces, and the contract names its technology
#   positive 2  a Nebula overlay's modeled tun MTU is read by the same resolver
#   negative 1  two technologies with different MTUs on one advertisement fail
#               closed with ACCESS_OVERLAY_PATH_MTU_AMBIGUOUS and no value
#   negative 2  an overlay with no modeled MTU contributes no advertisement
#
# The Nebula *source-prefix selector* is not modeled by the inventory contract
# yet (recorded as the SMS known weakness); positive 2 therefore proves the MTU
# source and the technology naming at the resolver, and the renderer leg is
# FS-465-HDS-010-SDS-010-SMS-020.
set -euo pipefail

repo_root="${SMS_TEST_REPO_ROOT:-$(git -C "$(dirname "${BASH_SOURCE[0]}")" rev-parse --show-toplevel)}"
source "${repo_root}/tests/lib/direct-test-guard.sh"
source "${repo_root}/tests/lib/pinned-paths.sh"
system="${NIX_SYSTEM:-$(nix eval --no-write-lock-file --impure --raw --expr 'builtins.currentSystem')}"

require_cmd() { command -v "$1" >/dev/null 2>&1 || { echo "missing required command: $1" >&2; exit 1; }; }
require_cmd jq

example_dir="$(pinned_lab_example wireguard-provider-overlay)"
intent_path="${example_dir}/intent.nix"
inventory_path="${example_dir}/inventory-nixos.nix"
[[ -f "${intent_path}" ]] || { echo "FAIL overlay-mtu-resolver: no fixture at ${intent_path}" >&2; exit 1; }
[[ -f "${inventory_path}" ]] || { echo "FAIL overlay-mtu-resolver: no inventory at ${inventory_path}" >&2; exit 1; }

tmp_dir="$(mktemp -d)"
trap 'rm -rf "${tmp_dir}"' EXIT
report="${tmp_dir}/report.json"

nix eval --no-write-lock-file --impure --json --expr '
  let
    flake = builtins.getFlake "'"path:${repo_root}"'";
    system = "'"${system}"'";
    lib = flake.inputs.nixpkgs.lib;
    api = flake.libBySystem.${system};

    # The resolver unit: a stub IPAM canonicalizer and no site overlays, because
    # the unit feeds the source records directly. providerMtu reads the modeled
    # technology-specific MTU declaration.
    unit = import ("'"${repo_root}"'" + "/src/cpm/ControlModule/runtime-targets/access-overlay-path-mtu.nix") {
      inherit lib;
      ipam.canonicalNetworkPrefix = prefix: prefix;
      siteOverlays = { };
    };

    nebulaOverlay = {
      provider = "nebula";
      nebula.tun.mtu = 1300;
    };
    wireguardOverlay = {
      provider = "wireguard";
      providerContract.profile.generatedPeer.mtu = 1320;
    };

    source = provider: overlayName: mtu: { inherit provider overlayName mtu; };

    nebulaContract = unit.resolveMtu "unit" [ (source "nebula" "nebula" 1300) ];
    wireguardContract = unit.resolveMtu "unit" [ (source "wireguard" "wg-egress" 1320) ];
    mixedContract = unit.resolveMtu "unit" [
      (source "wireguard" "wg-egress" 1320)
      (source "nebula" "nebula" 1300)
    ];
    noSource = unit.resolveMtu "unit" [ ];

    built = api.compileAndBuildFromPaths {
      inputPath = "'"${intent_path}"'";
      inventoryPath = "'"${inventory_path}"'";
    };
    site = built.control_plane_model.data.esp0xdeadbeef.site-a;
    targets = site.runtimeTargets or { };
    allDhcp = builtins.concatMap (t: t.advertisements.dhcp4 or [ ]) (builtins.attrValues targets);
    allRa = builtins.concatMap (t: t.advertisements.ipv6Ra or [ ]) (builtins.attrValues targets);
    withDhcpMtu = builtins.filter (a: (a.interfaceMtu or null) != null) allDhcp;
    withRaMtu = builtins.filter (a: (a.pathMtu or null) != null) allRa;
    noMtuDhcp = builtins.filter
      (a: (a.interfaceMtu or null) == null && (a.interfaceMtuDiagnostic or null) == null)
      allDhcp;
    describe = c: { value = c.value or null; source = c.source or null; sourceService = c.sourceService or null; };
  in
  {
    nebulaMtu = unit.providerMtu nebulaOverlay;
    wireguardMtu = unit.providerMtu wireguardOverlay;
    noMtu = unit.providerMtu { provider = "nebula"; };
    nebulaContract = describe nebulaContract;
    wireguardContract = describe wireguardContract;
    mixedDiagnostic = mixedContract.diagnostic or null;
    noSource = noSource;
    advertisements = {
      dhcpWithMtu = map (a: describe a.interfaceMtu) withDhcpMtu;
      raWithMtu = map (a: describe a.pathMtu) withRaMtu;
      dhcpWithoutMtuCount = builtins.length noMtuDhcp;
      dhcpTotal = builtins.length allDhcp;
      declaredMtu = unit.providerMtu (
        builtins.head (builtins.filter (o: (o.provider or null) == "wireguard") (builtins.attrValues site.overlays))
      );
    };
  }
' >"${report}" 2>"${tmp_dir}/err" || {
  echo "FAIL overlay-mtu-resolver: the resolver or the pinned fixture did not evaluate:" >&2
  cat "${tmp_dir}/err" >&2
  exit 1
}

fail() { echo "FAIL overlay-mtu-resolver: $*" >&2; exit 1; }

# --- positive 2: the Nebula MTU is a modeled source, not a WireGuard special case
jq -e '.nebulaMtu == 1300 and .wireguardMtu == 1320 and .noMtu == null' "${report}" >/dev/null \
  || fail "P2 the resolver does not read each technology's own modeled MTU (nebula=$(jq -r .nebulaMtu "${report}"), wireguard=$(jq -r .wireguardMtu "${report}"), none=$(jq -r .noMtu "${report}"))"

jq -e '.nebulaContract == {value: 1300, source: "inventory-overlay", sourceService: "nebula"}' "${report}" >/dev/null \
  || fail "P2 a Nebula-named source did not produce a Nebula-named contract: $(jq -c .nebulaContract "${report}")"

jq -e '.wireguardContract == {value: 1320, source: "inventory-overlay", sourceService: "wireguard"}' "${report}" >/dev/null \
  || fail "P2 a provider-contract source did not keep its WireGuard name: $(jq -c .wireguardContract "${report}")"

# --- negative 1: two technologies with different MTUs fail closed
jq -e '
  .mixedDiagnostic.code == "ACCESS_OVERLAY_PATH_MTU_AMBIGUOUS"
  and .mixedDiagnostic.traceId == "FS-465-HDS-010-SDS-010-SMS-010"
  and (.mixedDiagnostic.message | test("wireguard/wg-egress=1320"))
  and (.mixedDiagnostic.message | test("nebula/nebula=1300"))
' "${report}" >/dev/null || fail "N1 the mixed-technology source set did not fail closed naming both sources: $(jq -c .mixedDiagnostic "${report}")"

# --- negative 2: no modeled MTU contributes nothing
jq -e '.noSource == null' "${report}" >/dev/null || fail "N2 an empty source set produced a value instead of nothing"

# --- positive 1: the provider-contract MTU reaches BOTH advertisement surfaces
jq -e '
  .advertisements as $a
  | ($a.declaredMtu == 1320)
  and ($a.dhcpWithMtu | length) > 0
  and ($a.raWithMtu | length) > 0
  and all($a.dhcpWithMtu[];
      .value == 1320 and .sourceService == "wireguard" and .source == "inventory-overlay")
  and all($a.raWithMtu[];
      .value == 1320 and .sourceService == "wireguard" and .source == "inventory-overlay")
' "${report}" >/dev/null || fail "P1 the declared overlay MTU did not reach both advertisement surfaces with its technology: $(jq -c .advertisements "${report}")"

# --- no default: advertisements with no overlay source carry no MTU
jq -e '.advertisements.dhcpWithoutMtuCount > 0' "${report}" >/dev/null \
  || fail "the fixture no longer has an access advertisement outside the overlay path, so the no-default direction is unproven"

echo "PASS overlay-mtu-resolver"
