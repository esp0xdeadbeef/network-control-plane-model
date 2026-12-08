#!/usr/bin/env bash
# GAMP-SCOPE: construction-test
#
# FS-310-HDS-010-SDS-010-SMS-110 / FS-310-HDS-040-SDS-010-SMS-101:
# the ENTRY SET of canonicalFirewallRules is the model's, not the renderer's.
#
# A target gets an entry when CPM resolved firewall intent for it -- a
# `forwardingIntent` or a `natIntent` record -- EVEN WHEN that record authorizes
# nothing. An empty entry says "no modelled allow"; the renderer materializes it
# as the emission layer's base rules plus `policy drop`, which is the explicit
# fail-closed no-forward endpoint a zero-rule core is allowed to be
# (SMT-CPM-FIREWALL-ROLE-POLICY-001). If the producer omitted the entry instead,
# the renderer would have to decide whether the target has a firewall at all:
# either it invents transit policy the model never authorized (FS-310 forbids
# it) or it drops the firewall, turning a closed endpoint into an open one.
#
# The complement is equally load-bearing: a target whose model states no
# forwarding and no NAT intent gets NO entry. A renderer may not add one.
#
# Seeded negative: compute the entry set from non-empty pairs/NAT instead of the
# intent record (the defect this test was added with) and this test fails on
# `empty-no-forward` -- no renderer is involved, so the failure is the producer's.
#
# Evidence boundary: construction. Evaluation of the producer module only.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "${repo_root}/tests/lib/direct-test-guard.sh"

fail() {
  echo "FAIL FS-310-HDS-010-SDS-010-SMS-110-canonical-firewall-rule-set: $*" >&2
  exit 1
}

out="$(mktemp)"
trap 'rm -f "${out}"' EXIT

cd "${repo_root}"
nix eval --impure --json --expr "
  let
    flake = builtins.getFlake (\"path:\" + toString ./.);
    pkgs = import flake.inputs.nixpkgs { system = builtins.currentSystem; };
    lib = pkgs.lib;
    build = import ./src/cpm/canonical-firewall-rules.nix { inherit lib; };

    cpm = {
      data.ent.site.runtimeTargets = {
        # A core that terminates an overlay and realizes no uplink forwarding
        # interface: zero rules, zero NAT. It is a firewall target because the
        # model resolved both intent records for it.
        empty-no-forward = {
          role = \"core\";
          forwardingIntent = {
            rules = [ ];
            uplinkInterfaces = [ ];
          };
          natIntent = {
            enabled = false;
            masqueradeInterfaces4 = [ ];
            masqueradeSourcePrefixes4 = [ ];
            masqueradeInterfaces6 = [ ];
            masqueradeSourcePrefixes6 = [ ];
          };
        };

        # A forwarding target: the record's rules are the entry's content.
        forwarding = {
          role = \"core\";
          forwardingIntent = {
            rules = [
              {
                fromInterface = \"eth0\";
                toInterface = \"eth1\";
                action = \"accept\";
                relationId = \"relation-a\";
              }
            ];
          };
        };

        # No firewall intent record at all: the model states nothing, so the
        # producer publishes nothing.
        no-intent = {
          role = \"access\";
        };
      };
    };

    entries = build cpm;
    byTarget = builtins.listToAttrs (
      map (entry: { name = entry.target; value = entry; }) entries
    );
  in
  {
    targets = map (entry: entry.target) entries;
    shapes = builtins.mapAttrs (_: entry: builtins.attrNames entry) byTarget;
    empty = byTarget.empty-no-forward;
    forwarded = byTarget.forwarding;
  }
" >"${out}" || fail "could not evaluate the canonical firewall rule set producer"

python3 - "${out}" <<'PYCHECK' || fail "the published entry set is not the model's firewall-intent set"
import json
import sys

d = json.load(open(sys.argv[1]))
problems = []

targets = d["targets"]
if targets != ["empty-no-forward", "forwarding"]:
    problems.append("entry set is %r; expected the two targets that carry a firewall intent record" % (targets,))

expected_shape = sorted([
    "enterprise",
    "forwardPairs",
    "inputPairs",
    "nat4SourcePrefixes",
    "nat6Interfaces",
    "nat6SourcePrefixes",
    "natInterfaces4",
    "runtimeAddressSets",
    "site",
    "target",
])
for target, shape in d["shapes"].items():
    if sorted(shape) != expected_shape:
        problems.append("%s entry shape is %r; expected %r" % (target, sorted(shape), expected_shape))

empty = d["empty"]
if empty["forwardPairs"] != [] or empty["inputPairs"] != []:
    problems.append("empty-no-forward published pairs the model did not authorize: %r/%r"
                    % (empty["forwardPairs"], empty["inputPairs"]))
for key in ("natInterfaces4", "nat4SourcePrefixes", "nat6Interfaces", "nat6SourcePrefixes"):
    if empty[key] != []:
        problems.append("empty-no-forward published %s the model did not authorize: %r" % (key, empty[key]))
if empty["runtimeAddressSets"] != {}:
    problems.append("empty-no-forward published runtimeAddressSets the model did not authorize: %r"
                    % (empty["runtimeAddressSets"],))
if empty["enterprise"] != "ent" or empty["site"] != "site":
    problems.append("empty-no-forward lost its enterprise/site provenance: %r/%r"
                    % (empty["enterprise"], empty["site"]))

forwarded = d["forwarded"]
if len(forwarded["forwardPairs"]) != 1:
    problems.append("forwarding published %d forward pairs; expected 1" % len(forwarded["forwardPairs"]))
else:
    pair = forwarded["forwardPairs"][0]
    if pair.get("iifname") != "eth0" or pair.get("oifname") != "eth1" or pair.get("action") != "accept":
        problems.append("forwarding pair does not carry the model's rule: %r" % (pair,))

if problems:
    for problem in problems:
        print("  " + problem, file=sys.stderr)
    sys.exit(1)

print("PASS: an intent-carrying zero-rule target keeps its (empty, closed) entry; "
      "a target with no intent record publishes none")
PYCHECK
