#!/usr/bin/env bash
# GAMP-ID: FS-370-HDS-010-SDS-010-SMS-101
# GAMP-SCOPE: software-module-test
#
# The canonical policy plan must carry the destination-scoped return-path rules
# SMS-101 requires, not only the source-scoped forward-path rules.
#
# FS-370-HDS-010-SDS-010-SMS-101: the policy node emits
#   `ip rule add to <lane-prefix> iif <upstream-face> ...`
# and the downstream-selector emits
#   `ip rule add to <access-subnet> iif <policy-face> ...`
# so return traffic for a tenant prefix selects the lane table that carries the
# forward path. The renderer maps `canonicalPolicyRules` one-to-one, so the
# destination fact has to be published by the producer.
set -euo pipefail

repo_root="${SMS_TEST_REPO_ROOT:-$(git -C "$(dirname "${BASH_SOURCE[0]}")" rev-parse --show-toplevel)}"
source "${repo_root}/tests/lib/direct-test-guard.sh"

REPO_ROOT="${repo_root}" nix eval --no-write-lock-file --impure --expr '
  let
    flake = builtins.getFlake ("path:" + builtins.getEnv "REPO_ROOT");
    system = builtins.currentSystem;
    lib = flake.inputs.nixpkgs.lib;
    labs = flake.inputs.network-labs.outPath;
    example = labs + "/examples/s-router-overlay-dns-lane-policy";

    cpm = flake.lib.${system}.compileAndBuildFromPaths {
      inputPath = example + "/intent.nix";
      inventoryPath = example + "/inventory-nixos.nix";
      validateForwardingModel = false;
      validateRuntimeModel = false;
    };

    rules = cpm.control_plane_model.canonicalPolicyRules or [ ];
    targetRules = suffix:
      builtins.filter
        (rule: lib.hasSuffix suffix (rule.target or ""))
        rules;
    hasDestination =
      prefix: suffix:
      builtins.any
        (rule:
          (rule.to or null) == prefix
          && builtins.isString (rule.iif or null)
          && builtins.isInt (rule.priority or null)
          && builtins.isInt (rule.table or null))
        (targetRules suffix);
    defaults =
      builtins.filter
        (rule: (rule.to or null) == "0.0.0.0/0" || (rule.to or null) == "::/0")
        rules;
    dsAdmin = hasDestination "10.20.15.0/24" "-s-router-downstream-selector";
    dsClient = hasDestination "10.20.20.0/24" "-s-router-downstream-selector";
    policyAdmin = hasDestination "10.20.15.0/24" "-s-router-policy";
    policyClient = hasDestination "10.20.20.0/24" "-s-router-policy";
    diagnostics = {
      inherit dsAdmin dsClient policyAdmin policyClient;
      defaultDestinations = map (rule: rule.to) defaults;
    };
  in
    if dsAdmin && dsClient && policyAdmin && policyClient && defaults == [ ] then
      builtins.trace "SMS-101: canonical policy plan carries destination-scoped return-path rules" true
    else
      throw ("FS-370-HDS-010-SDS-010-SMS-101: canonical policy plan is missing destination-scoped return-path rules: " + builtins.toJSON diagnostics)
' >/dev/null

echo "PASS fs370-sms101-canonical-destination-rules"
