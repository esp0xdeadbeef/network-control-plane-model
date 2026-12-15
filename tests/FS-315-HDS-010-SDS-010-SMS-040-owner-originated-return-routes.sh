#!/usr/bin/env bash
# GAMP-ID: FS-315-HDS-010-SDS-010-SMS-040
# GAMP-SCOPE: construction-test
#
# A router-originated ICMP error has no ingress selector. The target-originated
# selection must name a table that exists after lane-table stamping, and each
# modeled return prefix must also have a destination-scoped rule without `iif`
# that selects a table carrying a modeled route to that prefix.
set -euo pipefail
repo_root="${SMS_TEST_REPO_ROOT:-$(git -C "$(dirname "${BASH_SOURCE[0]}")" rev-parse --show-toplevel)}"
source "${repo_root}/tests/lib/direct-test-guard.sh"
cd "${repo_root}"

report="$(
  REPO_ROOT="${repo_root}" nix eval --no-write-lock-file --impure --json --expr '
    let
      root = builtins.getEnv "REPO_ROOT";
      flake = builtins.getFlake ("path:" + root);
      system = builtins.currentSystem;
      labs = flake.inputs.network-labs.outPath;
      fixture = labs + "/examples/s-router-overlay-dns-lane-policy";
      built = flake.libBySystem.${system}.compileAndBuildFromPaths {
        inputPath = fixture + "/intent.nix";
        inventoryPath = fixture + "/inventory-nixos.nix";
        validateForwardingModel = false;
        validateRuntimeModel = false;
      };
      cp = built.control_plane_model;
      rules = cp.canonicalPolicyRules or [ ];
      routes = cp.canonicalRoutes or [ ];
      targets = builtins.concatMap (
        enterprise:
        builtins.concatMap (
          site:
          map (name:
            let
              target = cp.data.${enterprise}.${site}.runtimeTargets.${name};
              eff = target.effectiveRuntimeRealization or { };
              interfaces = eff.interfaces or { };
              selection = eff.targetOriginatedSelection or null;
            in {
              inherit enterprise site name target interfaces selection;
            }) (builtins.attrNames (cp.data.${enterprise}.${site}.runtimeTargets or { }))
        ) (builtins.attrNames (cp.data.${enterprise} or { }))
      ) (builtins.attrNames (cp.data or { }));
      checkTarget = t:
        let
          selection = t.selection;
          owner = if selection == null then null else selection.ownerInterface or null;
          ownerAlloc =
            if owner != null && builtins.hasAttr owner t.interfaces then
              (t.interfaces.${owner}.policyRoutingAllocation or { }).tableId or null
            else null;
          selectionOk = selection == null || (builtins.isInt ownerAlloc && selection.tableId == ownerAlloc);
          targetName = "${t.enterprise}/${t.site}/${t.name}";
          targetRules = builtins.filter (r:
            (r.enterprise or null) == t.enterprise
            && (r.site or null) == t.site
            && (r.target or null) == t.name) rules;
          targetRoutes = builtins.filter (r: (r.target or null) == t.name) routes;
          globalReturn = builtins.filter (r:
            (r.to or null) != null
            && !(builtins.isString (r.iif or null))) targetRules;
          routeTableHas = prefix: family: table:
            builtins.any (r:
              (r.tableId or null) == table
              && (r.dst or null) == prefix
              && (if family == null then true else (r.family or null) == family)) targetRoutes;
          badReturns = builtins.filter (r:
            !(routeTableHas (r.to or null) (r.family or null) (r.table or null))) globalReturn;
        in {
          inherit targetName selectionOk;
          badReturnCount = builtins.length badReturns;
          badReturns = map (r: { to = r.to or null; table = r.table or null; family = r.family or null; }) badReturns;
        };
      checked = map checkTarget targets;
      failures = builtins.filter (x: !(x.selectionOk) || x.badReturnCount > 0) checked;
    in {
      ok = failures == [ ];
      targetCount = builtins.length targets;
      globalReturnCount = builtins.length (builtins.filter (r: (r.to or null) != null && !(builtins.isString (r.iif or null))) rules);
      failures = failures;
    }
  '
)" || { echo "FAIL owner-originated-return-routes: nix eval failed" >&2; exit 1; }

python3 - "${report}" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
if d.get("targetCount", 0) == 0:
    raise SystemExit("FAIL owner-originated-return-routes: fixture has no targets")
if d.get("globalReturnCount", 0) == 0:
    raise SystemExit("FAIL owner-originated-return-routes: no target-originated destination return rules emitted")
if not d.get("ok"):
    print("FAIL owner-originated-return-routes: " + json.dumps(d["failures"], indent=2), file=sys.stderr)
    raise SystemExit(1)
print("PASS owner-originated-return-routes: target-originated selection resolves and return prefixes select a table carrying the route")
PY
