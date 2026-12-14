#!/usr/bin/env bash
# GAMP-ID: FS-310-HDS-010-SDS-010-SMS-110
# GAMP-SCOPE: construction-test
#
# A rule to a TENANT is forwarded; a rule to a service the box hosts is input.
#
# `canonical-firewall-rules.nix` used to decide input-versus-forward from the
# egress interface's `sourceKind=tenant`. That is true for a resolver the access
# node itself runs, and false for a Tang/workload endpoint in that tenant: the
# access node is a router there, so the pair belongs in `forwardPairs`. The
# model already states which one a rule is in `to.kind`.
#
# Measured on the cobalt HAT: `allow-clients-to-tang` was published as an input
# pair (no `oifname`) while the Tang box is a separate workload behind the
# `unlock` bridge, so the forward chain had no Tang rule and the request never
# arrived. DNS stayed green because its resolver really is on the access node.
#
# Seeded negative: make every tenant-interface rule input (the old predicate)
# and the Tang pair moves back to `inputPairs`; this test fails with no renderer
# in the loop.
#
# Evidence boundary: construction. Evaluation of the producer module only.
set -euo pipefail

repo_root="${SMS_TEST_REPO_ROOT:-$(git -C "$(dirname "${BASH_SOURCE[0]}")" rev-parse --show-toplevel)}"
source "${repo_root}/tests/lib/direct-test-guard.sh"

out="$(mktemp)"
trap 'rm -f "${out}"' EXIT

cd "${repo_root}"
nix eval --no-write-lock-file --impure --json --expr "
  let
    flake = builtins.getFlake (\"path:\" + toString ./.);
    pkgs = import flake.inputs.nixpkgs { system = builtins.currentSystem; };
    lib = pkgs.lib;
    build = import ./src/cpm/canonical-firewall-rules.nix { inherit lib; };

    cpm = {
      data.ent.site.runtimeTargets.access = {
        role = \"access\";
        effectiveRuntimeRealization.interfaces = {
          down = { sourceKind = \"p2p\"; runtimeIfName = \"access\"; renderedIfName = \"access\"; };
          unlock = { sourceKind = \"tenant\"; runtimeIfName = \"unlock\"; renderedIfName = \"unlock\"; };
        };
        forwardingIntent.rules = [
          {
            fromInterface = \"access\";
            toInterface = \"unlock\";
            action = \"accept\";
            relationId = \"allow-clients-to-tang\";
            to = { kind = \"tenant\"; name = \"cobalt-unlock\"; };
            matches = [ { proto = \"tcp\"; dports = [ 7500 ]; family = \"ipv4\"; } ];
            sourcePrefixes = [ { family = 4; prefix = \"10.2.30.0/24\"; } ];
          }
          {
            fromInterface = \"access\";
            toInterface = \"unlock\";
            action = \"accept\";
            relationId = \"allow-clients-to-clients-dns\";
            to = { kind = \"service\"; name = \"clients-dns\"; };
            matches = [ { proto = \"udp\"; dports = [ 53 ]; family = \"ipv4\"; } ];
            sourcePrefixes = [ { family = 4; prefix = \"10.2.30.0/24\"; } ];
          }
        ];
      };
    };

    entry = builtins.head (build cpm);
  in
  {
    forward = map (pair: pair.comment) entry.forwardPairs;
    input = map (pair: pair.comment) entry.inputPairs;
    forwardPair = builtins.head entry.forwardPairs;
  }
" >"${out}" || {
  echo "FAIL FS-310-HDS-010-SDS-010-SMS-110-canonical-access-forward-pairs: could not evaluate the producer" >&2
  exit 1
}

python3 - "${out}" <<'PYCHECK'
import json
import sys

d = json.load(open(sys.argv[1]))
problems = []
if d["forward"] != ["allow-clients-to-tang"]:
    problems.append("tenant-destination rule is not a forwardPair: %r" % (d["forward"],))
if d["input"] != ["allow-clients-to-clients-dns"]:
    problems.append("local-service rule is not an inputPair: %r" % (d["input"],))
pair = d["forwardPair"]
if pair.get("oifname") != "unlock":
    problems.append("forward pair lost its egress interface: %r" % (pair,))
if pair.get("iifname") != "access":
    problems.append("forward pair lost its ingress interface: %r" % (pair,))
if pair.get("comment") != "allow-clients-to-tang":
    problems.append("forward pair lost its relation identity: %r" % (pair,))
if problems:
    print("FAIL FS-310-HDS-010-SDS-010-SMS-110-canonical-access-forward-pairs: " + "; ".join(problems), file=sys.stderr)
    print(json.dumps(d, indent=2), file=sys.stderr)
    raise SystemExit(1)
PYCHECK

echo "PASS canonical-access-forward-pairs: tenant destinations are forwarded, hosted services are input"
