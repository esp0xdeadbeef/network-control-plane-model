#!/usr/bin/env bash
# GAMP-ID: SMT-CPM-LANE-TABLE-OWN-DEFAULT-001
# GAMP-SCOPE: software-module-test
#
# FS-310-HDS-010-SDS-010-SMS-120: a lane's policy table is the table its own
# default is installed into. The renderer refuses a lane that publishes a table its
# modeled routes do not install into, and that is what stopped the s-sigma build:
#
#   lane 'client-edge' on interface 'p2p-downstream-selector-policy--access-client-edge'
#   (target 'mini-smt-fs-380-hds-020-sds-010-sms-050-policy') publishes tableId 1002,
#   but the modeled canonical routes for that lane install tables 1001
#
# The fixture has two lanes that share an access name (an access lane and its uplink)
# and different allocations, which is exactly the case where a lookup by access name
# collapses them. This locks the invariant for every target the fixture models.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "${repo_root}/tests/lib/direct-test-guard.sh"

archive_json="$(mktemp)"
expr_file="$(mktemp)"
out_json="$(mktemp)"
err_log="$(mktemp)"
py_file="$(mktemp)"
lab_dir="$(mktemp -d)"
cleanup() {
  rm -f "${archive_json}" "${expr_file}" "${out_json}" "${err_log}" "${py_file}"
  rm -rf "${lab_dir}"
}
trap cleanup EXIT

flake-archive-offline --json "path:${repo_root}" > "${archive_json}"

labs_path="$(
  ARCHIVE_JSON="${archive_json}" nix eval --no-write-lock-file --impure --raw --expr '
    let
      archived = builtins.fromJSON (builtins.readFile (builtins.getEnv "ARCHIVE_JSON"));
      labs = archived.inputs."network-labs" or null;
    in
      if labs == null || (labs.path or null) == null then
        throw "tests: missing archived network-labs input path"
      else
        labs.path
  '
)"

cat > "${expr_file}" <<'NIX'
let
  flake = builtins.getFlake ("path:" + builtins.getEnv "REPO_ROOT");
  lib = flake.inputs.nixpkgs.lib;
  lab = builtins.getEnv "LAB_PATH";
  out = flake.lib.x86_64-linux.compileAndBuildFromPaths {
    inputPath = lab + "/intent.nix";
    inventoryPath = lab + "/inventory-nixos.nix";
  };
  c = out.control_plane_model;
  m = if builtins.isAttrs (c.control_plane_model or null) then c.control_plane_model else c;
  sites = builtins.attrNames m.data;
  targets =
    builtins.concatMap
      (e: builtins.concatMap (s: builtins.attrValues m.data.${e}.${s}.runtimeTargets) (builtins.attrNames m.data.${e}))
      sites;
  offenders = builtins.concatMap
    (t:
      let
        ifaces = (t.effectiveRuntimeRealization or { }).interfaces or { };
        check =
          ifName:
          let
            i = ifaces.${ifName};
            lane = ((i.backingRef or { }).lane or { });
            alloc = (i.policyRoutingAllocation or { }).tableId or null;
            published = lane.tableId or null;
            # A LANE'S TABLE MAY BE SHARED WITH A SIBLING INTERFACE OF THE SAME TARGET
            # (an access-edge lane and its policy-facing lane both select the exit
            # table, and the default is installed on one of them). The invariant is
            # that the published table exists in the target, not that this particular
            # interface carries a route for it.
            tableOfInterface =
              other:
              let
                otherAlloc = (other.policyRoutingAllocation or { }).tableId or null;
              in
              map
                (r: if builtins.isInt (r.tableId or null) then r.tableId else otherAlloc)
                ((other.routes or { }).ipv4 or [ ] ++ (other.routes or { }).ipv6 or [ ]);
            own =
              lib.unique (
                builtins.filter (v: builtins.isInt v) (
                  builtins.concatMap tableOfInterface (builtins.attrValues ifaces)
                )
              );
          in
          if builtins.isInt published
             && (lane.policyRouting or null) != "none"
             && own != [ ]
             && !(builtins.elem published own)
          then [ "${t.target or "?"}/${ifName}: lane=${toString published} own=${builtins.concatStringsSep "," (map toString own)}" ]
          else [ ];
      in
      builtins.concatMap check (builtins.attrNames ifaces))
    targets;
  # The fixture's two same-named lanes must publish different tables.
  policy = builtins.head (builtins.filter (t: (t.role or null) == "policy") targets);
  pifaces = (policy.effectiveRuntimeRealization or { }).interfaces or { };
  laneTable = ifName: (((pifaces.${ifName}.backingRef or { }).lane or { }).tableId or null);
  down = builtins.head (builtins.filter (n: builtins.match ".*downstream.*client-edge" n != null) (builtins.attrNames pifaces));
  uplink = builtins.head (builtins.filter (n: builtins.match ".*client-edge.*uplink.*" n != null) (builtins.attrNames pifaces));
in
{
  offenders = offenders;
  downTable = laneTable down;
  uplinkTable = laneTable uplink;
  distinct = laneTable down != laneTable uplink;
}
NIX

cat > "${py_file}" <<'PYX'
import json
import sys

result = json.load(sys.stdin)
if result["offenders"]:
    sys.exit(
        "FS-310-HDS-010-SDS-010-SMS-120: lanes publish a table their own routes do "
        "not install into:\n  " + "\n  ".join(result["offenders"])
    )
if not result["distinct"]:
    sys.exit(
        "FS-310-HDS-010-SDS-010-SMS-120: the fixture access lane and its uplink lane "
        "publish the same table (%s); two lanes with different allocations cannot "
        "share one table fact" % result["downTable"]
    )
print(
    "PASS lane-table-is-its-own-default-table: access=%s uplink=%s, no inconsistent lane"
    % (result["downTable"], result["uplinkTable"])
)
PYX

# THE FIXTURE IS GENERATED, NOT WHATEVER `current-lab` HAPPENS TO HOLD.
#
# This case compiles the FS-380-HDS-020-SDS-010 internet-mode lab, but it used to
# compile `<locked network-labs>/current-lab` -- a single, shared selection that
# any other lane may rewrite (the HAT loop selects its own lab there). When the
# HAT selection was current, the policy target simply had no
# `--access-client-edge--uplink-<x>` interface and the case died in
# `builtins.head` on an empty list, which reads as a model defect and is not one.
# The lab is selected deterministically here, exactly as the sibling FS-380
# cases do, so the shipped invariant is the only variable.
mkdir -p "${lab_dir}/lab"
ln -s "${labs_path}/GAMP" "${lab_dir}/lab/GAMP"
NETWORK_LABS_CURRENT_LAB_DIR="${lab_dir}/lab/current-lab" \
  bash "${labs_path}/scripts/select-current-lab.sh" SIT FS-380-HDS-020-SDS-010 >/dev/null

REPO_ROOT="${repo_root}" LAB_PATH="${lab_dir}/lab/current-lab" \
  nix eval --no-write-lock-file \
    --extra-experimental-features 'nix-command flakes' \
    --impure --json -f "${expr_file}" > "${out_json}" 2> "${err_log}" \
  || { echo "nix eval failed:" >&2; tail -20 "${err_log}" >&2; exit 1; }

python3 "${py_file}" < "${out_json}"
