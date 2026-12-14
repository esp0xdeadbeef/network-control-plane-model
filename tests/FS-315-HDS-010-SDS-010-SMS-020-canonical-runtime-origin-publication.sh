#!/usr/bin/env bash
# GAMP-ID: FS-315-HDS-010-SDS-010-SMS-020
# GAMP-SCOPE: construction-test
#
# The canonical runtime-target projection publishes the resolver's origin
# contract as a NAMED field.
#
# `canonicalRuntimeTargets` deliberately publishes named facts rather than the
# whole target. `runtimeOriginEgress` was missing from that list: the model
# built it (enabled, source=dns-service, preferredSources and sourcePrefixes),
# the renderer and canonical-route/policy consumers looked for it on the
# canonical target, and found nothing. The booted access resolver then
# originated its local-namespace query from the kernel's ambient main table,
# whose only route for the unlock prefix is a lane-table occurrence, so Tang
# answered SERVFAIL even though its payload listener was healthy.
#
# Seeded negative: remove the field from the projection and this test fails;
# no renderer or booted guest is involved.
#
# Evidence boundary: construction. Evaluation of the projection module only.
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
    build = import ./src/cpm/canonical-runtime-targets.nix { inherit lib; };

    cpm = {
      data.ent.site.runtimeTargets.access = {
        role = \"access\";
        logicalNode = { enterprise = \"ent\"; site = \"site\"; name = \"access\"; };
        placement.host = \"host\";
        effectiveRuntimeRealization.interfaces = {
          down = { sourceKind = \"p2p\"; runtimeIfName = \"access\"; renderedIfName = \"access\"; };
        };
        runtimeOriginEgress = {
          enabled = true;
          source = \"dns-service\";
          preferredSources = { ipv4 = \"10.2.30.1\"; };
          sourcePrefixes = [ { family = 4; prefix = \"10.2.30.1/32\"; } ];
        };
      };
      data.ent.site.runtimeTargets.plain = {
        role = \"core\";
        logicalNode = { enterprise = \"ent\"; site = \"site\"; name = \"plain\"; };
        placement.host = \"host\";
      };
    };

    entries = (build cpm).targets;
    byTarget = builtins.listToAttrs (map (e: { name = e.target; value = e; }) entries);
    access = byTarget.access;
    plain = byTarget.plain;
  in
  {
    access = access.runtimeOriginEgress or null;
    plain = plain.runtimeOriginEgress or null;
  }
" >"${out}" || {
  echo "FAIL FS-315-HDS-010-SDS-010-SMS-020-canonical-runtime-origin-publication: could not evaluate the projection" >&2
  exit 1
}

python3 - "${out}" <<'PYCHECK'
import json
import sys

d = json.load(open(sys.argv[1]))
problems = []
roe = d.get("access")
if not isinstance(roe, dict):
    problems.append("enabled access target published no runtimeOriginEgress: %r" % (roe,))
else:
    if roe.get("enabled") is not True:
        problems.append("runtimeOriginEgress.enabled is not true: %r" % (roe,))
    if roe.get("source") != "dns-service":
        problems.append("runtimeOriginEgress.source is not dns-service: %r" % (roe,))
    if roe.get("preferredSources", {}).get("ipv4") != "10.2.30.1":
        problems.append("runtimeOriginEgress lost the preferred source: %r" % (roe,))
    if roe.get("sourcePrefixes") != [{"family": 4, "prefix": "10.2.30.1/32"}]:
        problems.append("runtimeOriginEgress lost the source prefix: %r" % (roe,))
if d.get("plain") is not None:
    problems.append("a target without the contract published one: %r" % (d.get("plain"),))
if problems:
    print("FAIL FS-315-HDS-010-SDS-010-SMS-020-canonical-runtime-origin-publication: " + "; ".join(problems), file=sys.stderr)
    print(json.dumps(d, indent=2), file=sys.stderr)
    raise SystemExit(1)
PYCHECK

echo "PASS canonical-runtime-origin-publication: the canonical target carries the model's origin contract, and absence stays absent"
