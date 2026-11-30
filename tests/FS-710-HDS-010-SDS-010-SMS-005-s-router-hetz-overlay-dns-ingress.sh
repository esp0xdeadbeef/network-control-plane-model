#!/usr/bin/env bash
# GAMP-ID: SMT-CPM-OVERLAY-HETZ-DNS-INGRESS-001
# GAMP-SCOPE: software-module-test
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "${repo_root}/tests/lib/direct-test-guard.sh"
cd "$repo_root"

expr='
let
  flake = builtins.getFlake ("path:" + toString ./.);
  system = builtins.currentSystem;
  labs = flake.inputs.network-labs.outPath;
  built = flake.lib.${system}.compileAndBuildFromPaths {
    inputPath = labs + "/examples/s-router-overlay-dns-lane-policy/intent.nix";
    inventoryPath = labs + "/examples/s-router-overlay-dns-lane-policy/inventory-nixos.nix";
  };
  site = built.control_plane_model.data.esp0xdeadbeef."site-c";
  upstream = site.runtimeTargets."esp0xdeadbeef-site-c-c-router-upstream-selector";
  upstreamIfs = upstream.effectiveRuntimeRealization.interfaces;
  upstreamRules = upstream.forwardingIntent.rules or [ ];
  # The overlay DNS ingress return route lands on the nebula core own egress
  # surface (FS-540: the resolver bound to the modeled egress surface), not on
  # the upstream selector fabric link.
  nebulaCoreIfs = site.runtimeTargets."esp0xdeadbeef-site-c-c-router-nebula-core".effectiveRuntimeRealization.interfaces;

  hasRule = relation: fromIf: toIf:
    builtins.any
      (rule:
        (rule.relationId or null) == relation
        && (rule.fromInterface or null) == fromIf
        && (rule.toInterface or null) == toIf
        && (rule.action or null) == "accept")
      upstreamRules;
  hasDnsReturnRule = relation: fromIf: toIf:
    builtins.any
      (rule:
        (rule.relationId or null) == relation
        && (rule.fromInterface or null) == fromIf
        && (rule.toInterface or null) == toIf
        && (rule.action or null) == "accept"
        && (rule.trafficType or null) == "dns"
        && builtins.elem { family = 4; prefix = "10.90.10.0/24"; } (rule.sourcePrefixes or [ ]))
      upstreamRules;
  hasRoute4 = routes: dst: via:
    builtins.any (route: (route.dst or null) == dst && (route.via4 or null) == via) (routes.ipv4 or [ ]);
in
  hasRule "allow-east-west-to-sitec-dmz-dns" "core-nebula" "pol-dmz-ew"
  && hasDnsReturnRule "allow-east-west-to-sitec-dmz-dns" "pol-dmz-ew" "core-nebula"
  # FS-460: the overlay termination node carries the relation-scoped return
  # route to the provider tenant prefix on its modeled underlay uplink lane.
  # Select the lane by its modeled kind/uplink instead of a snapshot interface
  # name, and require the modeled peer next hop.
  && builtins.any
    (iface:
      ((iface.backingRef.lane or { }).kind or "") == "uplink"
      && hasRoute4 (iface.routes or { }) "10.90.10.0/24" "10.80.0.11")
    (builtins.attrValues nebulaCoreIfs)
'

if nix eval --no-write-lock-file --extra-experimental-features 'nix-command flakes' --impure --expr "$expr" | grep -qx true; then
  echo "PASS s-router-hetz-overlay-dns-ingress"
else
  echo "FAIL s-router-hetz-overlay-dns-ingress" >&2
  exit 1
fi
