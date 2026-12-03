#!/usr/bin/env bash
# GAMP-ID: SMT-CPM-FS540-045-FABRIC-RETURN-HOSTS-001
# GAMP-SCOPE: software-module-test
#
# FS-540-HDS-010-SDS-010-SMS-045 D4: a resolver's reply must retain the modeled
# internal return path. On the cobalt HAT (2026-12-02) the core answered the policy
# node's query and the reply left by the WAN, because no hop carried a route to a
# fabric host address: the p2p pool was only ever connected as /31s on their own
# links.
#
# This locks both fixes in `fabric-host-routes.nix`:
#   * both ends of a /31 (and /127) are fabric hosts -- the reply destination is
#     usually the peer end, not the interface's own address;
#   * containment is a division, not a parity test -- a /31 that ends mid-octet
#     must not "contain" every even (or odd) address of the site.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "${repo_root}/tests/lib/direct-test-guard.sh"

archive_json="$(mktemp)"
expr_file="$(mktemp)"
trap 'rm -f "'"${archive_json}"'" "'"${expr_file}"'"' EXIT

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
  out = flake.lib.x86_64-linux.compileAndBuildFromPaths {
    inputPath = builtins.getEnv "INTENT_PATH";
    inventoryPath = builtins.getEnv "INVENTORY_PATH";
  };
  data = out.control_plane_model.data;
  enterprises = builtins.attrNames data;
  sites = builtins.concatMap
    (e: map (s: data.${e}.${s}) (builtins.attrNames data.${e}))
    enterprises;
  targets = builtins.foldl' (acc: site: acc // (site.runtimeTargets or { })) { } sites;
  targetNames = builtins.attrNames targets;
  ifacesOf = name:
    let t = targets.${name};
    in if builtins.isAttrs (t.effectiveRuntimeRealization or null)
       && builtins.isAttrs ((t.effectiveRuntimeRealization or { }).interfaces or null)
       then (t.effectiveRuntimeRealization or { }).interfaces else { };
  isP2P = i: (i.sourceKind or null) == "p2p";
  cls = i: if builtins.isAttrs (i.interfaceClass or null) then i.interfaceClass else { };
  splitCidr = value:
    let pieces = builtins.filter builtins.isString (builtins.split "/" value);
    in { addr = builtins.head pieces; prefixLen = builtins.fromJSON (builtins.elemAt pieces 1); };
  isV6 = s: builtins.match ".*:.*" s != null;
  parts4 = addr: map builtins.fromJSON (builtins.filter builtins.isString (builtins.split "[.]" addr));
  hexDigit = builtins.listToAttrs (builtins.imap0
    (i: c: { name = c; value = i; })
    (builtins.filter builtins.isString (builtins.split "" "0123456789abcdef")));
  hexToInt = value: builtins.foldl'
    (acc: c: acc * 16 + (hexDigit.${builtins.toLowerCase c} or 0))
    0
    (builtins.filter builtins.isString (builtins.split "" value));
  parts6 = addr: map hexToInt (builtins.filter builtins.isString (builtins.split ":" addr));
  peerOf = addr:
    let parsed = splitCidr addr;
        v6 = isV6 parsed.addr;
        bits = if v6 then parts6 parsed.addr else parts4 parsed.addr;
        count = builtins.length bits;
        last = builtins.elemAt bits (count - 1);
        peerLast = if builtins.bitAnd last 1 == 0 then last + 1 else last - 1;
        replaced = builtins.genList (i: if i == count - 1 then peerLast else builtins.elemAt bits i) count;
    in if v6 then builtins.concatStringsSep ":" (map builtins.toString replaced)
       else builtins.concatStringsSep "." (map builtins.toString replaced);
  addrOf = family: i: if family == 4 then (i.addr4 or null) else (i.addr6 or null);
  coreNames = builtins.filter (n: (targets.${n}.role or null) == "core") targetNames;
  coreName = builtins.head coreNames;
  coreIfaces = ifacesOf coreName;
  coreFabric = builtins.filter
    (n: let i = coreIfaces.${n}; in isP2P i && ((cls i).coreFacing or false))
    (builtins.attrNames coreIfaces);
  corePrefixes = family:
    builtins.filter
      (x: builtins.isString x
        && isV6 (builtins.head (builtins.filter builtins.isString (builtins.split "/" x))) == (family == 6))
      (builtins.concatMap
        (n: [ (coreIfaces.${n}.addr4 or null) (coreIfaces.${n}.addr6 or null) ])
        (builtins.attrNames coreIfaces));
  routesOf = family: n:
    let r = (coreIfaces.${n}.routes or { }); in
    if family == 4 then (r.ipv4 or [ ]) else (r.ipv6 or [ ]);
  fabricRoutes = family: builtins.concatMap (n: routesOf family n) coreFabric;
  isFabric = r: ((r.intent or { }).source or "") == "fabric-host-return";
  hasHostRoute = family: addr:
    let suffix = if family == 4 then "/32" else "/128"; in
    builtins.any (r: (r.dst or "") == addr + suffix && isFabric r) (fabricRoutes family);
  siteHosts = family:
    builtins.concatMap
      (name:
        builtins.concatMap
          (i:
            let a = addrOf family i;
            in if isP2P i && builtins.isString a
               then [ (splitCidr a).addr (peerOf a) ]
               else [ ])
          (builtins.attrValues (ifacesOf name)))
      targetNames;
  sameBlock = family: cidr: addr:
    let p = splitCidr cidr;
        base = if family == 4 then parts4 p.addr else parts6 p.addr;
        a = if family == 4 then parts4 addr else parts6 addr;
        count = builtins.length a;
    in builtins.all (i: builtins.elemAt base i == builtins.elemAt a i) (builtins.genList (i: i) (count - 1))
       && builtins.div (builtins.elemAt base (count - 1)) 2 == builtins.div (builtins.elemAt a (count - 1)) 2;
  onOwnLink = family: addr:
    builtins.any (cidr: sameBlock family cidr addr) (corePrefixes family);
  expected = family:
    builtins.filter (addr: !(onOwnLink family addr) && !(hasHostRoute family addr)) (siteHosts family);
  missing4 = expected 4;
  missing6 = expected 6;
  leakedOnLink = family:
    builtins.filter
      (r: onOwnLink family (splitCidr (r.dst or "0.0.0.0/32")).addr)
      (builtins.filter isFabric (fabricRoutes family));
in
if coreFabric == [ ] then
  throw "FS-540-045 D4: the core publishes no fabric interface (coreFacing), so the reply path cannot exist"
else if missing4 != [ ] then
  throw ("FS-540-045 D4: the core fabric interface has no internal-reachability host route for: " + builtins.concatStringsSep ", " missing4)
else if missing6 != [ ] then
  throw ("FS-540-045 D4 (IPv6): the core fabric interface has no internal-reachability host route for: " + builtins.concatStringsSep ", " missing6)
else if leakedOnLink 4 != [ ] || leakedOnLink 6 != [ ] then
  throw "FS-540-045 D4: a fabric host route points inside the core's own connected link (it would beat the connected /31)"
else
  {
    ok = true;
    core = coreName;
    fabricInterfaces = coreFabric;
    hostRoutes4 = builtins.length (builtins.filter isFabric (fabricRoutes 4));
    hostRoutes6 = builtins.length (builtins.filter isFabric (fabricRoutes 6));
  }
NIX

REPO_ROOT="${repo_root}" \
INTENT_PATH="${labs_path}/examples/single-wan/intent.nix" \
INVENTORY_PATH="${labs_path}/examples/single-wan/inventory-nixos.nix" \
  nix eval --no-write-lock-file \
    --extra-experimental-features 'nix-command flakes' \
    --impure --json -f "${expr_file}"
