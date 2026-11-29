#!/usr/bin/env bash
# GAMP-SCOPE: construction-test
#
# Fail-closed verdicts in the control plane.
#
# A relation that omits `action` used to be read as `allow` in eighteen files in
# src/cpm -- the DNS policy, the runtime targets, the firewall intent and the
# endpoint bindings. Because CPM publishes the facts every renderer consumes, an
# unstated action granted DNS service access and firewall permission upstream of
# every target: the model never said "allow", but the control plane published it.
#
# The rule now: `allow` and `accept` permit, everything else denies.
#
# WHAT THIS MUST NOT BREAK. DNS, DHCP, IPv6 neighbour discovery, router
# advertisements and PMTUD are required for the node to work at all; denying them
# does not harden anything, it removes connectivity. Those flows are derived from
# the advertisement/topology model, not from a relation's action, and the
# contract tests that own them are listed below and must stay runnable:
#   tests/test-access-ipv6-ra-slaac-flags-contract.sh
#   tests/test-access-dhcpv6-advertisement-contract.sh
#   tests/test-dns-service-policy-routes.sh
#   tests/test-dns-killswitch-policy-matrix.sh
# This test asserts the separate property that matters here: the verdict mapping
# fails closed, and no control-plane source reads an absent action as allow.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fail() {
  echo "FAIL cpm-fail-closed-verdicts: $*" >&2
  exit 1
}

# --- 1. the mapping fails closed -------------------------------------------
nix eval --impure --json --expr "
  let v = import ${repo_root}/src/cpm/ControlModule/lib/verdicts.nix; in {
    allow = v.permits \"allow\";
    accept = v.permits \"accept\";
    absent = v.permits null;
    empty = v.permits \"\";
    garbage = v.permits \"permit\";
    deny = v.denies \"deny\";
    relationAbsent = v.relationPermits { };
    relationAllow = v.relationPermits { action = \"allow\"; };
    relationAccept = v.relationPermits { action = \"accept\"; };
  }
" > /tmp/cpm-verdicts.json || fail "could not evaluate the verdict mapping"

python3 - /tmp/cpm-verdicts.json <<'PYCHECK' || fail "the verdict mapping does not fail closed"
import json, sys
d = json.load(open(sys.argv[1]))
expected = {
  "allow": True, "accept": True,
  "absent": False, "empty": False, "garbage": False,
  "deny": True,
  "relationAbsent": False, "relationAllow": True, "relationAccept": True,
}
bad = {k: (v, expected[k]) for k, v in d.items() if v != expected[k]}
if bad:
    for k, (got, want) in bad.items(): print(f"  {k}: {got}, expected {want}", file=sys.stderr)
    raise SystemExit(1)
PYCHECK

# --- 2. no control-plane source reads an absent action as allow ------------
fail_open="$(
  grep -rn --include='*.nix' -E 'action[[:space:]]*(or|else)[[:space:]]*"allow"' "${repo_root}/src" || true
)"
if [[ -n "${fail_open}" ]]; then
  echo "${fail_open}" >&2
  fail "a control-plane source still defaults an absent action to allow"
fi

# --- 3. the required-plumbing contracts still exist ------------------------
# MATCH THE SUBJECT, NOT THE SPELLING. Entrypoints are named after the chain they cite
# (`FS-230-HDS-010-SDS-010-SMS-040-access-ipv6-ra-slaac-flags-contract.sh`), so a pinned
# filename makes a rename look like a deletion -- measured: this check failed on main with
# "required connectivity contract tests/test-access-ipv6-ra-slaac-flags-contract.sh is
# missing" while three files covering RA/SLAAC flags were present. What must survive is the
# contract, so each required subject is satisfied by any tracked entrypoint that ends with it.
for subject in \
  access-ipv6-ra-slaac-flags-contract \
  access-dhcpv6-advertisement-contract \
  dns-service-policy-routes \
  dns-killswitch-policy-matrix; do
  shopt -s nullglob
  # shellcheck disable=SC2206  # a glob is the point: one or more entrypoints
  matches=( "${repo_root}"/tests/*"${subject}"*.sh )
  shopt -u nullglob
  (( ${#matches[@]} > 0 )) \
    || fail "required connectivity contract ${subject} is missing; fail-closed policy must not be achieved by deleting DNS/IPv6 coverage"
done

# --- 4. the CPM module is a projection, not the authority ----------------
# The path-backed verdict belongs to network-forwarding-model. CPM may only
# project it, and must deny without published evidence even when the relation
# says "allow": a permission needs both the modeled allow and a validated path.
nix eval --impure --json --expr "
  let v = import ${repo_root}/src/cpm/ControlModule/lib/verdicts.nix;
      published = { byRelationId = {
        r-permits = { permission = true; pathBacked = true; };
        r-permitted-unroutable = { permission = true; pathBacked = false; };
        r-denies = { permission = false; pathBacked = true; };
      }; };
  in {
    evidencePermits = v.projectedPermits published { id = \"r-permits\"; action = \"allow\"; };
    evidenceDenies = v.projectedPermits published { id = \"r-denies\"; action = \"allow\"; };
    permittedButUnroutable = v.projectedPermits published { id = \"r-permitted-unroutable\"; action = \"allow\"; };
    noEvidence = v.projectedPermits published { id = \"r-missing\"; action = \"allow\"; };
    noMap = v.projectedPermits { } { id = \"r-permits\"; action = \"allow\"; };
  }
" > /tmp/cpm-projection.json || fail "could not evaluate the projection API"

python3 - /tmp/cpm-projection.json <<'PYPROJ' || fail "the CPM module can still grant without NFM evidence"
import json, sys
d = json.load(open(sys.argv[1]))
# FS-323: permission is projected on its own. A permitted-but-unroutable flow
# stays permitted -- the missing route is a reachability defect for the owning
# layer, never a silent deny. Reachability alone grants nothing.
expected = {"evidencePermits": True, "evidenceDenies": False,
            "permittedButUnroutable": True, "noEvidence": False, "noMap": False}
bad = {k: (v, expected[k]) for k, v in d.items() if v != expected[k]}
if bad:
    for k, (got, want) in bad.items(): print(f"  {k}: {got}, expected {want}", file=sys.stderr)
    raise SystemExit(1)
PYPROJ

echo "PASS cpm-fail-closed-verdicts: allow/accept permit, absent and unknown deny, required DNS/IPv6 coverage intact, grants must project NFM evidence"
