#!/usr/bin/env bash
# GAMP-ID: FS-540-HDS-010-SDS-010-SMS-040
# GAMP-SCOPE: software-integration-test
#
# P6  A policy table carries the defaults of ONE modeled access lane.
#
# FS-540-HDS-010-SDS-010-SMS-040: "Key every service route by ... policy table,
# outgoing lane, and selected next-hop identity ... equal-prefix atoms with
# different lane or next-hop identity shall fail as ambiguous. For per-requester
# policy tables, select only the next hop on that requester's modeled upstream
# lane. Do not fan a shared resolver /32 or /128 out over sibling VLAN, tenant,
# or access lanes."
#
# FS-315-HDS-010-SDS-010-SMS-020: "Permit the same destination in different
# tables only when each occurrence has an explicit owner, relation, and lane."
#
# The 2026-12-04 upstream-selector core/exit slot sharing merged the branch and
# hostile tenants' defaults into one table; two `::/0` records with different
# next hops in one table are an ECMP/one-wins choice, not the modeled lane. The
# control plane is the first layer holding both facts
# (FS-381-HDS-010-SDS-010-SMS-020), so this case asserts the join here, on the
# canonical routes the renderer consumes.
set -euo pipefail

repo_root="${SMS_TEST_REPO_ROOT:-$(git -C "$(dirname "${BASH_SOURCE[0]}")" rev-parse --show-toplevel)}"
source "${repo_root}/tests/lib/direct-test-guard.sh"

require_cmd() { command -v "$1" >/dev/null 2>&1 || { echo "missing required command: $1" >&2; exit 1; }; }
require_cmd jq
require_cmd nix

fail() { echo "FAIL FS-540-HDS-010-SDS-010-SMS-040 lane-default-table: $*" >&2; exit 1; }

archive_json="$(mktemp)"
output_json="$(mktemp)"
trap 'rm -f "${archive_json}" "${output_json}"' EXIT

flake-archive-offline --json "path:${repo_root}" >"${archive_json}"

labs_path="$(
  ARCHIVE_JSON="${archive_json}" nix eval --no-write-lock-file --impure --raw --expr '
    let
      archived = builtins.fromJSON (builtins.readFile (builtins.getEnv "ARCHIVE_JSON"));
      labs = archived.inputs."network-labs" or null;
    in
      if labs == null then
        throw "tests: missing archived network-labs input path"
      else
        labs.path or (throw "tests: network-labs archive has no path")
  '
)"

REPO_ROOT="${repo_root}" \
INTENT_PATH="${labs_path}/examples/s-router-overlay-dns-lane-policy/intent.nix" \
INVENTORY_PATH="${labs_path}/examples/s-router-overlay-dns-lane-policy/inventory-nixos.nix" \
  nix eval --no-write-lock-file --impure --raw --expr '
    let
      flake = builtins.getFlake ("path:" + builtins.getEnv "REPO_ROOT");
      lib = flake.inputs.nixpkgs.lib;
      out = flake.libBySystem.${builtins.currentSystem}.compileAndBuildFromPaths {
        inputPath = builtins.getEnv "INTENT_PATH";
        inventoryPath = builtins.getEnv "INVENTORY_PATH";
      };
      target = "espbranch-site-b-b-router-upstream-selector";
      routes = builtins.filter (r: (r.target or null) == target) (out.control_plane_model.canonicalRoutes or [ ]);
      defaults = builtins.filter
        (r: (r.dst or "") == "0.0.0.0/0" || (r.dst or "") == "::/0")
        routes;
      accessOf = r: (lib.attrByPath [ "facts" "lane" "access" ] null r);
      grouped = builtins.groupBy
        (r: "${r.dst}|${toString (r.tableId or 0)}")
        defaults;
      namedAccesses =
        key:
        lib.unique (
          builtins.filter (value: value != null) (map accessOf grouped.${key})
        );
      conflicts = builtins.filter
        (key: builtins.length (namedAccesses key) > 1)
        (builtins.attrNames grouped);
    in
    builtins.toJSON {
      target = target;
      defaultCount = builtins.length defaults;
      conflicts = conflicts;
      groups = builtins.mapAttrs
        (key: rs: map (r: { inherit key; access = accessOf r; via = r.gateway or null; }) rs)
        grouped;
    }
  ' >"${output_json}"

conflict_count="$(jq -r '.conflicts | length' "${output_json}")"
default_count="$(jq -r '.defaultCount' "${output_json}")"

(( default_count > 0 )) || fail "the fixture publishes no canonical defaults for the upstream selector; the case would be vacuous"

if (( conflict_count > 0 )); then
  jq '.conflicts, .groups' "${output_json}" >&2
  fail "${conflict_count} policy table(s) carry equal-prefix defaults from more than one modeled access lane; the lane table and its next hop must be one fact (FS-540-HDS-010-SDS-010-SMS-040, FS-315-HDS-010-SDS-010-SMS-020)"
fi

echo "PASS FS-540-HDS-010-SDS-010-SMS-040 lane-default-table: ${default_count} default(s), one modeled access lane per table"
