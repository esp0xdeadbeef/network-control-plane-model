#!/usr/bin/env bash
# GAMP-ID: FS-370-HDS-010-SDS-010-SMS-120
# GAMP-SCOPE: software-module-test
#
# The NixOS renderer refuses a lane whose published policy table is not the
# table the lane's own default route installs into. That check found the
# s-router-overlay-dns-lane-policy failure:
#
#   lane 's-router-access-admin' on interface
#   'p2p-s-router-access-admin-s-router-downstream-selector'
#   publishes tableId 1001, but the modeled canonical routes for that lane
#   install tables 1007
#
# The lane table is a CPM fact (FS-370-HDS-010-SDS-010-SMS-120). This case
# compiles the same fixture and compares, per target, every published lane
# table with the tables that target's defaults actually install for that lane.
# It is deliberately per-target: a table that exists somewhere else on the
# target is not a table this lane can select.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "${repo_root}/tests/lib/direct-test-guard.sh"

work="$(mktemp -d "${TMPDIR:-/var/tmp}/fs370-lane-table.XXXXXX")"
trap 'rm -rf "${work}"' EXIT

if [[ -n "${NETWORK_LABS_ROOT:-}" ]]; then
  labs_path="${NETWORK_LABS_ROOT}"
else
  flake-archive-offline --json "path:${repo_root}" > "${work}/archive.json"
  labs_path="$(
    ARCHIVE_JSON="${work}/archive.json" nix eval --no-write-lock-file --impure --raw --expr '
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
fi

lab_dir="${labs_path}/examples/s-router-overlay-dns-lane-policy"
[[ -f "${lab_dir}/intent.nix" && -f "${lab_dir}/inventory-nixos.nix" ]] || {
  printf 'FAIL FS-370-HDS-010-SDS-010-SMS-120: missing fixture %s\n' "${lab_dir}" >&2
  exit 1
}

cat > "${work}/expr.nix" <<'NIX'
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

  attrsOrEmpty = value: if builtins.isAttrs value then value else { };
  listOrEmpty = value: if builtins.isList value then value else [ ];
  laneOf = iface: attrsOrEmpty ((attrsOrEmpty (iface.backingRef or null)).lane or null);
  laneKeysOf =
    lane:
    lib.unique (
      builtins.filter (value: builtins.isString value && value != "") [
        (lane.access or null)
        (lane.scope or null)
      ]
    );
  routesOf =
    iface:
    listOrEmpty ((attrsOrEmpty (iface.routes or null)).ipv4 or null)
    ++ listOrEmpty ((attrsOrEmpty (iface.routes or null)).ipv6 or null);
  defaultsOf =
    iface:
    builtins.filter
      (route: builtins.elem (route.dst or null) [ "0.0.0.0/0" "::/0" ])
      (routesOf iface);
  targetsWithNames =
    builtins.concatMap
      (enterprise:
        builtins.concatMap
          (site:
            let targets = attrsOrEmpty (m.data.${enterprise}.${site}.runtimeTargets or null);
            in map
              (name: { inherit name; target = targets.${name}; })
              (builtins.attrNames targets))
          (builtins.attrNames m.data.${enterprise}))
      (builtins.attrNames m.data);
  inspectTarget =
    entry:
    let
      target = entry.target;
      ifaces = attrsOrEmpty ((attrsOrEmpty (target.effectiveRuntimeRealization or null)).interfaces or null);
      ifaceNames = builtins.attrNames ifaces;
      allDefaults = builtins.concatMap
        (ifName:
          let
            iface = ifaces.${ifName};
            ownTable = (attrsOrEmpty (iface.policyRoutingAllocation or null)).tableId or null;
          in
          map
            (route: {
              inherit ifName route;
              lane = laneOf iface;
              table = if builtins.isInt (route.tableId or null) then route.tableId else ownTable;
            })
            (defaultsOf iface))
        ifaceNames;
      checkInterface =
        ifName:
        let
          iface = ifaces.${ifName};
          lane = laneOf iface;
          published = lane.tableId or null;
          keys = laneKeysOf lane;
          localDefaults = builtins.filter
            (default:
              builtins.any
                (key: builtins.elem key (laneKeysOf default.lane))
                keys)
            allDefaults;
          tables = lib.unique (map (default: default.table) localDefaults);
          lanes =
            if !(builtins.isString (lane.access or null))
               || (lane.policyRouting or null) == "none"
               || !(builtins.isInt published)
            then [ ]
            else [
              {
                target = entry.name;
                interface = ifName;
                lane = lane.access;
                published = published;
                defaultTables = tables;
                consistent = tables != [ ] && builtins.elem published tables;
              }
            ];
        in
        lanes;
      lanes = builtins.concatMap checkInterface ifaceNames;
    in
    {
      inherit lanes;
      offenders = builtins.filter (lane: !lane.consistent) lanes;
      admin = builtins.filter
        (lane: lane.interface == "p2p-s-router-access-admin-s-router-downstream-selector")
        lanes;
    };
  inspected = map inspectTarget targetsWithNames;
in
{
  checked = builtins.length inspected;
  offenders = builtins.concatMap (entry: entry.offenders) inspected;
  admin = builtins.concatMap (entry: entry.admin) inspected;
}
NIX

if ! REPO_ROOT="${repo_root}" LAB_PATH="${lab_dir}" \
  nix eval --no-write-lock-file \
    --extra-experimental-features 'nix-command flakes' \
    --impure --json -f "${work}/expr.nix" > "${work}/result.json" 2> "${work}/err"; then
  printf 'FAIL FS-370-HDS-010-SDS-010-SMS-120: nix eval failed:\n' >&2
  cat "${work}/err" >&2
  exit 1
fi

python3 - "${work}/result.json" <<'PY'
import json
import sys

result = json.load(open(sys.argv[1]))
if result["checked"] == 0:
    sys.exit("FAIL FS-370-HDS-010-SDS-010-SMS-120: no policy-routed lane was inspected")
if not result["admin"]:
    sys.exit(
        "FAIL FS-370-HDS-010-SDS-010-SMS-120: the access-admin lane is missing "
        "from the downstream-selector fixture"
    )
if result["offenders"]:
    lines = []
    for lane in result["offenders"]:
        lines.append(
            "%s/%s: lane '%s' publishes tableId %s, but that target's defaults "
            "for the lane install %s"
            % (
                lane["target"],
                lane["interface"],
                lane["lane"],
                lane["published"],
                ",".join(str(table) for table in lane["defaultTables"]) or "none",
            )
        )
    sys.exit(
        "FAIL FS-370-HDS-010-SDS-010-SMS-120: published lane tables do not "
        "match the lane's own default tables:\n  " + "\n  ".join(lines)
    )
admin = result["admin"][0]
print(
    "PASS FS-370-HDS-010-SDS-010-SMS-120: %s policy-routed lane(s); "
    "access-admin publishes table %s and its defaults install %s"
    % (
        result["checked"],
        admin["published"],
        ",".join(str(table) for table in admin["defaultTables"]),
    )
)
PY
