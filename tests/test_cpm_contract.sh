#!/usr/bin/env bash
# FS IDs: FS-010 FS-020 FS-025 FS-050 FS-060 FS-080 FS-100 FS-110 FS-168 FS-170 FS-180 FS-181 FS-190 FS-200 FS-210 FS-220 FS-230 FS-240 FS-250 FS-255 FS-260 FS-265 FS-267 FS-270 FS-275 FS-280 FS-290 FS-300 FS-305 FS-315 FS-322 FS-323 FS-330 FS-340 FS-350 FS-360 FS-370 FS-380 FS-381 FS-390 FS-400 FS-410 FS-420 FS-430 FS-440 FS-450 FS-460 FS-465 FS-470 FS-480 FS-481 FS-482 FS-483 FS-490 FS-500 FS-510 FS-520 FS-525 FS-530 FS-540 FS-550 FS-560 FS-570 FS-580 FS-590 FS-600 FS-610 FS-620 FS-625 FS-810 FS-820 FS-830 FS-840 FS-860 FS-870 FS-880 FS-890 FS-900 FS-910 FS-920 FS-970
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
workspace_root="$(cd "${repo_root}/.." && pwd)"
tmp="$(mktemp -d "${TMPDIR:-/var/tmp}/cpm-contract.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

dual_example="${workspace_root}/network-labs/examples/dual-wan"
cat > "${tmp}/dual-wan-liveness.nix" <<NIX
let
  base = (import ${dual_example}/intent.nix).esp0xdeadbeef.site-a;
  withBehaviors = name:
    base.topology.nodes.\${name} // {
      behaviors = [ "liveness" "equal-cost-multipath" ];
    };
in
{
  esp0xdeadbeef.site-a = base // {
    communicationContract = base.communicationContract // {
      trafficTypes = base.communicationContract.trafficTypes ++ [
        {
          name = "bfd";
          match = [ { proto = "udp"; dports = [ 3784 ]; family = "any"; } ];
        }
      ];
    };
    topology = base.topology // {
      nodes = base.topology.nodes // {
        s-router-access-adm = withBehaviors "s-router-access-adm";
        s-router-access-mgmt = withBehaviors "s-router-access-mgmt";
      };
    };
  };
}
NIX
cat > "${tmp}/dual-wan-no-bfd.nix" <<NIX
let
  base = (import ${dual_example}/intent.nix).esp0xdeadbeef.site-a;
  withBehaviors = name:
    base.topology.nodes.\${name} // {
      behaviors = [ "liveness" "equal-cost-multipath" ];
    };
in
{
  esp0xdeadbeef.site-a = base // {
    topology = base.topology // {
      nodes = base.topology.nodes // {
        s-router-access-adm = withBehaviors "s-router-access-adm";
        s-router-access-mgmt = withBehaviors "s-router-access-mgmt";
      };
    };
  };
}
NIX

cat > "${tmp}/check.nix" <<'NIX'
lib: let
  unique = values: builtins.foldl' (acc: value: if builtins.elem value acc then acc else acc ++ [ value ]) [ ] values;
  ws = builtins.getEnv "CPM_TEST_WORKSPACE";
  compileExample = ex: lib.compileAndBuildFromPaths {
    inputPath = "${ws}/network-labs/examples/${ex}/intent.nix";
    inventoryPath = "${ws}/network-labs/examples/${ex}/inventory-nixos.nix";
  };
  protected = compileExample "protected-reservation-publication";
  overlay = compileExample "wireguard-provider-overlay";
  protectedAgain = compileExample "protected-reservation-publication";
  dual = lib.compileAndBuildFromPaths {
    inputPath = builtins.getEnv "CPM_TEST_DUAL_LIVENESS_INTENT";
    inventoryPath = "${ws}/network-labs/examples/dual-wan/inventory-nixos.nix";
  };
  noBfd = builtins.tryEval (builtins.deepSeq (lib.compileAndBuildFromPaths {
    inputPath = builtins.getEnv "CPM_TEST_DUAL_NO_BFD_INTENT";
    inventoryPath = "${ws}/network-labs/examples/dual-wan/inventory-nixos.nix";
  }) true);
  c = protected.control_plane_model;
  o = overlay.control_plane_model;
  dcRaw = dual.control_plane_model;
  dualPolicyTargetNames = builtins.filter (
    n: builtins.match ".*-policy" n != null
  ) (map (t: t.target or "") (dcRaw.canonicalRuntimeTargets.targets or [ ]));
  dualPolicyTarget = builtins.head dualPolicyTargetNames;
  dc = dcRaw // { canonicalPolicyTarget = dualPolicyTarget; };
  fw = c.canonicalFirewallRules;
  targets = c.canonicalRuntimeTargets.targets;
  targetNames = map (t: t.target) targets;
  fwTargetNames = map (t: t.target) fw;
  validAction = action: action == "accept" || action == "drop";
  allRulesValid = builtins.all (t:
    builtins.all (p: validAction (p.action or null)) (t.forwardPairs or [ ])
    && builtins.all (p: validAction (p.action or null)) (t.inputPairs or [ ])) fw;
  natIfEmptyNoSources = builtins.all (t:
    if (t.natInterfaces4 or [ ]) == [ ] then (t.nat4SourcePrefixes or [ ]) == [ ] else true
    && (if (t.nat6Interfaces or [ ]) == [ ] then (t.nat6SourcePrefixes or [ ]) == [ ] else true)) fw;
  coreNats =
    builtins.any (t:
      builtins.match ".*-core-wan" (t.target or "") != null
      && builtins.length (t.natInterfaces4 or [ ]) > 0
      && builtins.length (t.nat4SourcePrefixes or [ ]) > 0) fw;
  policyTargetsKnown = builtins.all (r: builtins.elem (r.target or "") targetNames) c.canonicalPolicyRules;
  routeTargetsKnown = builtins.all (r: builtins.elem (r.target or "") targetNames) c.canonicalRoutes;
  runtimeTargetsShape = builtins.all (t:
    (t ? logicalNode) && (t ? roles) && (t ? interfaces) && (t ? services) && (t ? forwardingIntent) && (t ? natIntent)) targets;
  dnsPresent = builtins.any (t: builtins.isAttrs ((t.services or { }).dns or null)) targets;
  overlayPresent = builtins.length (o.canonicalOverlays.overlays or [ ]) >= 1
    && (o.canonicalOverlays.byOverlay ? nebula) && (o.canonicalOverlays.byOverlay ? wg-egress);
  secretBoundaries =
    c.secretAuthorization.allAuthorized == true
    && c.secretPlaintextGuard.allPlaintextFree == true
    && c.secretPolicyBoundary.allPolicyNeutral == true
    && c.secretReadiness.allMaterialReady == true
    && o.secretAuthorization.allAuthorized == true
    && o.secretPlaintextGuard.allPlaintextFree == true
    && o.secretPolicyBoundary.allPolicyNeutral == true;
  dualPolicyDefaults = builtins.filter (
    r:
    (builtins.match ".*-policy" (r.target or "") != null)
    && (r.facts.intent.source or null) == "policy-ingress-default"
    && (r.dst or null) == "0.0.0.0/0"
  ) dc.canonicalRoutes;
  dualPolicyDefaultInterfaces = unique (map (r: r.interface) dualPolicyDefaults);
  dualPolicyTargets = builtins.filter (
    t: builtins.match ".*-policy" ((t.logicalNode.name or t.target or "")) != null
  ) (dc.canonicalRuntimeTargets.targets or [ ]);
  dualPolicyInterfaces = builtins.foldl' (
    acc: t:
      acc // (t.interfaces or { })
  ) { } dualPolicyTargets;
  dualPolicyDefaultsOnEgressCarrier = builtins.all (
    r:
      let
        iface = dualPolicyInterfaces.${r.interface or ""} or { };
      in
      ((iface.backingRef or { }).lane.kind or null) == "access-uplink"
  ) dualPolicyDefaults;
  dualPolicyDefaultsEnough = builtins.length dualPolicyDefaults >= 2;
  dualPolicyInterfacesDistinct = builtins.length dualPolicyDefaultInterfaces >= 2;
  dualPolicyDefaultsMultipath = builtins.all (
    r: builtins.isString ((r.facts.multipath.authority or null))
  ) dualPolicyDefaults;
  dualSelectorLiveness = builtins.filter (
    r:
    (builtins.match ".*-upstream-selector" (r.target or "") != null)
    && builtins.isAttrs (r.facts.liveness or null)
    && (r.facts.liveness.required or false) == true
    && (r.facts.liveness.controlPlaneTrafficType or "") == "bfd"
  ) dc.canonicalRoutes;
  dualSelectorMultipathLiveness = builtins.filter (
    r: builtins.isAttrs (r.facts.multipath or null)
  ) dualSelectorLiveness;
  dualPolicyFabricAccessByRendered = builtins.listToAttrs (
    builtins.filter (e: e.value != null) (
      map (
        n:
        let
          i = dualPolicyInterfaces.${n};
          lane = (i.backingRef or { }).lane or { };
        in
        {
          name = i.renderedIfName or n;
          value = if (lane.kind or null) == "access" then lane.access or null else null;
        }
      ) (builtins.attrNames dualPolicyInterfaces)
    )
  );
  dualPolicySourceRulesOwnLane = builtins.all (
    r:
    let
      ingressAccess = dualPolicyFabricAccessByRendered.${r.iif or ""} or null;
      targetIface = dualPolicyInterfaces.${r.interface or ""} or { };
      targetAccess = ((targetIface.backingRef or { }).lane or { }).access or null;
    in
    ingressAccess == null
    || targetAccess == null
    || !(r ? from)
    || (r ? to)
    || targetAccess == ingressAccess
  ) (
    builtins.filter (
      r:
      builtins.match ".*-policy" (r.target or "") != null
    ) dc.canonicalPolicyRules
  );
  dualBfdInputPairs = builtins.concatMap (
    t: builtins.filter (
      p:
      (p.comment or "") == "allow-bfd-control-plane"
      && builtins.any (
        m: (m.proto or null) == "udp" && builtins.elem 3784 (m.dports or [ ])
      ) (p.matches or [ ])
    ) (t.inputPairs or [ ])
  ) dc.canonicalFirewallRules;
  dualBfdOutputPairs = builtins.concatMap (
    t: builtins.filter (
      p:
      (p.comment or "") == "allow-bfd-control-plane-output"
      && builtins.any (
        m: (m.proto or null) == "udp" && builtins.elem 3784 (m.dports or [ ])
      ) (p.matches or [ ])
    ) (t.outputPairs or [ ])
  ) dc.canonicalFirewallRules;
  dualPolicyFabricInterfaces = builtins.filter (
    e:
    ((e.iface.backingRef or { }).lane.kind or null) == "access"
    && ((e.iface.interfaceClass or { }).fabricFacing or false) == true
  ) (
    map (
      n: {
        inherit n;
        iface = dualPolicyInterfaces.${n};
      }
    ) (builtins.attrNames dualPolicyInterfaces)
  );
  dualPolicyCrossTenantRulesPresent = builtins.all (
    ingressEntry:
    builtins.all (
      destEntry:
      if ingressEntry.n == destEntry.n then
        true
      else
        let
          destAccess = (destEntry.iface.backingRef or { }).lane.access or null;
          destTable = (destEntry.iface.policyRoutingAllocation or { }).tableId or null;
          destPrefixes = unique (
            map (r: r.dst) (
              builtins.filter (
                r:
                (r.target or "") == dc.canonicalPolicyTarget
                && (r.interface or "") == destEntry.n
                && ((r.facts or { }).intent.accessNode or null) == destAccess
                && builtins.match ".*/24" (r.dst or "") != null
              ) dc.canonicalRoutes
            )
          );
          ingressRules = builtins.filter (
            r:
            (r.target or "") == dc.canonicalPolicyTarget
            && (r.iif or "") == (ingressEntry.iface.renderedIfName or "")
            && (r.table or null) == destTable
            && (r ? to)
            && builtins.elem (r.to or "") destPrefixes
          ) dc.canonicalPolicyRules;
          sourcePriorities = map (r: r.priority) (
            builtins.filter (
              r:
              (r.target or "") == dc.canonicalPolicyTarget
              && (r.iif or "") == (ingressEntry.iface.renderedIfName or "")
              && (r ? from)
              && !(r ? to)
            ) dc.canonicalPolicyRules
          );
        in
        destPrefixes != [ ]
        && ingressRules != [ ]
        && sourcePriorities != [ ]
        && builtins.all (
          rule: builtins.all (sourcePriority: rule.priority < sourcePriority) sourcePriorities
        ) ingressRules
    ) dualPolicyFabricInterfaces
  ) dualPolicyFabricInterfaces;
  failingFixture = lib.compileAndBuildFromPaths {
    inputPath = "${ws}/network-control-plane-model/fixtures/failing/no-guessing/interface-missing-kind/input.nix";
    inventoryPath = "${ws}/network-control-plane-model/fixtures/failing/no-guessing/interface-missing-kind/inventory.nix";
  };
in {
  deterministic = protected == protectedAgain;
  hasCanonicalInterfaces = builtins.length c.canonicalInterfaces >= 20;
  hasCanonicalRoutes = builtins.length c.canonicalRoutes >= 200;
  hasCanonicalPolicyRules = builtins.length c.canonicalPolicyRules >= 200;
  hasCanonicalRuntimeTargets = builtins.length targets == 7 && runtimeTargetsShape;
  hasCanonicalFirewallRules = builtins.length fw == 7 && allRulesValid && natIfEmptyNoSources;
  firewallTargetsMatch = builtins.sort builtins.lessThan fwTargetNames == builtins.sort builtins.lessThan targetNames;
  natExplicit = coreNats;
  policyTargetsKnown = policyTargetsKnown;
  routeTargetsKnown = routeTargetsKnown;
  dnsPresent = dnsPresent;
  sitesPresent = c.canonicalSites ? byEnterprise && c.canonicalSites.byEnterprise ? esp0xdeadbeef;
  forwardingPresent = builtins.isAttrs c.canonicalForwarding && c.canonicalForwarding ? relations;
  overlayExampleValid = overlayPresent && builtins.length o.canonicalRoutes >= 200 && builtins.length o.canonicalPolicyRules >= 200;
  secretBoundaries = secretBoundaries;
  schemaVersion = builtins.isInt (c.version or null);
  failingInputFailsClosed = !(builtins.tryEval (builtins.deepSeq failingFixture true)).success;
  dualPolicyIngressHasEcmpOwners =
    dualPolicyDefaultsEnough
    && dualPolicyInterfacesDistinct
    && dualPolicyDefaultsMultipath
    && dualPolicyDefaultsOnEgressCarrier;
  dualSelectorHasLivenessEcmp =
    builtins.length dualSelectorLiveness >= 2
    && builtins.length dualSelectorMultipathLiveness >= 2;
  dualSelectorRouteCarriersDistinct = builtins.length (
    unique (map (r: r.interface) dualSelectorMultipathLiveness)
  ) >= 2;
  dualBfdFirewallAuthorized =
    builtins.length dualBfdInputPairs >= 2
    && builtins.length dualBfdOutputPairs >= 2;
  dualPolicyRulesSelectOwnLane = dualPolicySourceRulesOwnLane;
  dualPolicyCrossTenantRules = dualPolicyCrossTenantRulesPresent;
  livenessWithoutBfdFailsClosed = !noBfd.success;
}
NIX

result="$(CPM_TEST_WORKSPACE="$workspace_root" CPM_TEST_DUAL_LIVENESS_INTENT="${tmp}/dual-wan-liveness.nix" CPM_TEST_DUAL_NO_BFD_INTENT="${tmp}/dual-wan-no-bfd.nix" nix eval --extra-experimental-features 'nix-command flakes' --impure --json --no-write-lock-file \
  --override-input network-labs "path:${workspace_root}/network-labs" \
  --override-input network-forwarding-model "path:${workspace_root}/network-forwarding-model" \
  --override-input network-compiler "path:${workspace_root}/network-compiler" \
  "path:${repo_root}#lib.x86_64-linux" --apply "$(cat "${tmp}/check.nix")" 2>"${tmp}/err")" || { cat "${tmp}/err" >&2; exit 1; }
python3 - "$result" <<'PY'
import json, sys
r = json.loads(sys.argv[1])
failed = [k for k, v in r.items() if v is not True]
if failed:
    raise SystemExit("FAIL cpm contract: " + ", ".join(failed) + "\n" + json.dumps(r, indent=2))
print("PASS cpm contract (canonical interfaces/routes/policy/firewall/NAT/targets/overlays, liveness route placement/BFD firewall, secret boundaries, determinism, fail-closed)")
PY
no_bfd_err="$(CPM_TEST_WORKSPACE="$workspace_root" CPM_TEST_DUAL_NO_BFD_INTENT="${tmp}/dual-wan-no-bfd.nix" CPM_TEST_INVENTORY="${workspace_root}/network-labs/examples/dual-wan/inventory-nixos.nix" nix eval --extra-experimental-features 'nix-command flakes' --impure --json --no-write-lock-file \
  --override-input network-labs "path:${workspace_root}/network-labs" \
  --override-input network-forwarding-model "path:${workspace_root}/network-forwarding-model" \
  --override-input network-compiler "path:${workspace_root}/network-compiler" \
  "path:${repo_root}#lib.x86_64-linux" --apply 'lib: lib.compileAndBuildFromPaths { inputPath = builtins.getEnv "CPM_TEST_DUAL_NO_BFD_INTENT"; inventoryPath = builtins.getEnv "CPM_TEST_INVENTORY"; }' 2>&1 || true)"
if ! grep -Fq 'FS-483' <<<"$no_bfd_err"; then
  echo "FAIL cpm contract: liveness without declared bfd traffic type did not fail with FS-483" >&2
  echo "$no_bfd_err" >&2
  exit 1
fi
