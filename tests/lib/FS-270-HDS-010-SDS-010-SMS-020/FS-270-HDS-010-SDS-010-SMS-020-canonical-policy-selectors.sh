#!/usr/bin/env bash
# GAMP-ID: FS-270-HDS-010-SDS-010-SMS-020
# GAMP-SCOPE: compiler-through-CPM canonical policy plan
#
# FS-310-HDS-040-SDS-010-SMS-101: the model publishes the ordered rule set
# that selects a policy table, including the rules implied by modeled
# relations. FS-270-HDS-010-SDS-010-SMS-020 needs each relation-scoped
# selector to reach the renderer as that same canonical rule plan.
#
# The renderer no longer reconstructs relation selectors. If this case fails,
# the missing fact is in the producer (canonicalPolicyRules), not in the
# renderer.
set -euo pipefail

repo_root="${SMS_TEST_REPO_ROOT:-$(git -C "$(dirname "${BASH_SOURCE[0]}")" rev-parse --show-toplevel)}"
source "${repo_root}/tests/lib/direct-test-guard.sh"
cd "${repo_root}"

report="$({
  REPO_ROOT="${repo_root}" nix eval --no-write-lock-file --impure --json --expr '
    let
      flake = builtins.getFlake ("path:" + builtins.getEnv "REPO_ROOT");
      system = builtins.currentSystem;
      labs = flake.inputs.network-labs.outPath;
      traceId = "FS-270-HDS-010-SDS-010-SMS-020";
      row = labs + "/GAMP/SMT/${traceId}";
      built = flake.libBySystem.${system}.compileAndBuild {
        input = import (row + "/intent.nix");
        inventory = import (row + "/inventory-nixos.nix");
      };
      site = built.control_plane_model.data."mini-smt".${traceId};
      targetName = builtins.head (builtins.filter
        (name: (site.runtimeTargets.${name}.logicalNode.name or null) == "downstream-selector")
        (builtins.attrNames site.runtimeTargets));
      target = site.runtimeTargets.${targetName};
      selectors = target.effectiveRuntimeRealization.routeSelectionRules or [ ];
      plan = builtins.filter
        (rule: (rule.target or null) == targetName)
        built.control_plane_model.canonicalPolicyRules;
      matches = selector: builtins.any
        (rule:
          (rule.priority or null) == (selector.priority or null)
          && (rule.table or null) == (selector.tableId or null)
          && (rule.iif or null) == (selector.incomingInterface or null)
          && (rule.from or null) == (selector.sourcePrefix or null)
          && (rule.family or null) == (selector.family or null))
        plan;
      genericPriorities = builtins.map
        (iface: (iface.policyRoutingAllocation or { }).tableRulePriority or 2147483647)
        (builtins.attrValues (target.effectiveRuntimeRealization.interfaces or { }));
      minimumGeneric = builtins.head (builtins.sort builtins.lessThan genericPriorities);
      relationRules = builtins.filter (rule: (rule.priority or 0) < minimumGeneric) plan;
    in
    {
      selectorCount = builtins.length selectors;
      everySelectorInPlan = builtins.all matches selectors;
      relationRuleCount = builtins.length relationRules;
      relationRulesAreBounded = builtins.all
        (rule: !(builtins.elem (rule.from or "") [ "0.0.0.0/0" "::/0" ]))
        relationRules;
      relationRulesAreTargetBound = builtins.all
        (rule: (rule.target or null) == targetName)
        relationRules;
    }
  '
})"

if ! jq -e '
  .selectorCount == 4
  and .everySelectorInPlan
  and .relationRuleCount == 4
  and .relationRulesAreBounded
  and .relationRulesAreTargetBound
' <<<"${report}" >/dev/null; then
  jq . <<<"${report}" >&2
  echo "FAIL FS-270-HDS-010-SDS-010-SMS-020: canonicalPolicyRules omits modeled relation policy selectors" >&2
  exit 1
fi

echo "PASS FS-270-HDS-010-SDS-010-SMS-020: canonicalPolicyRules carries the modeled relation selectors"
