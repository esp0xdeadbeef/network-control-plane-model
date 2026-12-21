#!/usr/bin/env bash
# FS IDs: FS-010 FS-020 FS-025 FS-050 FS-060 FS-080 FS-100 FS-110 FS-168 FS-170 FS-180 FS-181 FS-190 FS-200 FS-210 FS-220 FS-230 FS-240 FS-250 FS-255 FS-260 FS-265 FS-267 FS-270 FS-275 FS-280 FS-290 FS-300 FS-305 FS-315 FS-322 FS-323 FS-330 FS-340 FS-350 FS-360 FS-370 FS-380 FS-381 FS-390 FS-400 FS-410 FS-420 FS-430 FS-440 FS-450 FS-460 FS-465 FS-470 FS-480 FS-481 FS-482 FS-483 FS-490 FS-500 FS-510 FS-520 FS-525 FS-530 FS-540 FS-550 FS-560 FS-570 FS-580 FS-590 FS-600 FS-610 FS-620 FS-625 FS-810 FS-820 FS-830 FS-840 FS-860 FS-870 FS-880 FS-890 FS-900 FS-910 FS-920 FS-970
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
workspace_root="$(cd "${repo_root}/.." && pwd)"
tmp="$(mktemp -d "${TMPDIR:-/var/tmp}/cpm-contract.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

cat > "${tmp}/check.nix" <<'NIX'
lib: let
  ws = builtins.getEnv "CPM_TEST_WORKSPACE";
  compileExample = ex: lib.compileAndBuildFromPaths {
    inputPath = "${ws}/network-labs/examples/${ex}/intent.nix";
    inventoryPath = "${ws}/network-labs/examples/${ex}/inventory-nixos.nix";
  };
  protected = compileExample "protected-reservation-publication";
  overlay = compileExample "wireguard-provider-overlay";
  protectedAgain = compileExample "protected-reservation-publication";
  c = protected.control_plane_model;
  o = overlay.control_plane_model;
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
  failingFixture = lib.compileAndBuildFromPaths {
    inputPath = "/home/deadbeef/github/network-control-plane-model/fixtures/failing/no-guessing/interface-missing-kind/input.nix";
    inventoryPath = "/home/deadbeef/github/network-control-plane-model/fixtures/failing/no-guessing/interface-missing-kind/inventory.nix";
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
}
NIX

result="$(CPM_TEST_WORKSPACE="$workspace_root" nix eval --extra-experimental-features 'nix-command flakes' --impure --json --no-write-lock-file \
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
print("PASS cpm contract (canonical interfaces/routes/policy/firewall/NAT/targets/overlays, secret boundaries, determinism, fail-closed)")
PY
