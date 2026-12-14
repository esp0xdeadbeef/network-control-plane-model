#!/usr/bin/env bash
# GAMP-ID: FS-370-HDS-010-SDS-010-SMS-101
# GAMP-SCOPE: software-module-test
#
# An unscoped table-select rule is a fallback. It must not be installed before
# the destination-scoped return-path rules, or the lowest lane table on a shared
# ingress captures every reply.
#
# This is the producer-side regression for the 2026-12-13 cobalt HAT failure:
# the upstream-selector's core ingress published
#
#   1  from all                     iif p2p-cor-ups-sel lookup 1001
#   2  from all to 10.2.30.0/24     iif p2p-cor-ups-sel lookup 1006
#
# so `ip route get 10.2.30.100 from 1.1.1.1 iif p2p-cor-ups-sel` selected table
# 1001 and sent the reply back to the core. Every tenant probe (ping, DNS,
# HTTPS, IPv6, Tang) failed while the forward path, NAT and the core were all
# correct. Removing the 1001 catch-all made the probe pass 3/3.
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
    unscoped = builtins.filter
      (rule:
        (rule.from or null) == null
        && (rule.to or null) == null
        && (rule.table or 254) != 254)
      rules;
    destination = builtins.filter (rule: (rule.to or null) != null) rules;

    # A fallback shadows a return rule when the fallback has the smaller
    # priority on the same target and ingress. `ip rule` checks the smallest
    # number first.
    shadows =
      builtins.filter
        (fallback:
          builtins.any
            (rule:
              (rule.target or null) == (fallback.target or null)
              && (rule.iif or null) == (fallback.iif or null)
              && (fallback.priority or 0) < (rule.priority or 0))
            destination)
        unscoped;

    describe =
      rule: {
        inherit (rule) target;
        iif = rule.iif or null;
        priority = rule.priority or null;
        table = rule.table or null;
        from = rule.from or null;
        to = rule.to or null;
      };
    diagnostics = {
      unscopedRules = builtins.length unscoped;
      destinationRules = builtins.length destination;
      shadowing = map describe (lib.take 8 shadows);
    };
  in
    if unscoped == [ ] then
      throw "FS-370-HDS-010-SDS-010-SMS-101: no unscoped table-select rule in the fixture; the regression check would be vacuous: ${builtins.toJSON diagnostics}"
    else if destination == [ ] then
      throw "FS-370-HDS-010-SDS-010-SMS-101: no destination-scoped return rule in the fixture; the regression check would be vacuous: ${builtins.toJSON diagnostics}"
    else if shadows == [ ] then
      builtins.trace "FS-370-HDS-010-SDS-010-SMS-101: unscoped table-select rules sort after destination-scoped return rules" true
    else
      throw ("FS-370-HDS-010-SDS-010-SMS-101: an unscoped table-select rule shadows a destination-scoped return rule: " + builtins.toJSON diagnostics)
' >/dev/null

echo "PASS fs370-sms101-unscoped-rule-order"
