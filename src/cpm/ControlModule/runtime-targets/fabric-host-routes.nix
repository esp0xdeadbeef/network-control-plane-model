# FS-540-HDS-010-SDS-010-SMS-045 D4: the modeled internal return path.
#
# The fabric allocates two pools per site (declared in the intent, not inferred
# here):
#
#   pools.p2p      -- the /31 (IPv4) and /127 (IPv6) attachment addresses
#   pools.loopback -- the node-stable service identities
#
# The loopback pool is already carried as internal-reachability routes on every
# hop (the service-endpoint and DNS service routes). The p2p pool was not: a hop
# could reach a directly connected peer, and nothing else. Measured 2026-12-02 on
# the cobalt HAT, host-side capture:
#
#   policy 10.1.0.40 -> core 10.1.1.8:53   the query arrives, the core answers
#   core 10.1.1.8 -> 10.1.0.40:53          the reply leaves by cor-wan-eca (WAN)
#
# because the core has no route to 10.1.0.40 -- `10.1.0.*` existed only as /31s
# connected on their own links. The reply then went out the default, the tenant
# got SERVFAIL for public names, and the resolver identity itself was never the
# problem.
#
# The routes are the other targets' p2p host addresses, installed on the target's
# OWN exit lane toward that lane's on-link peer. Two rules keep it safe:
#
#   * an address inside one of this target's own interface prefixes is excluded --
#     a /32 would otherwise beat the connected /31 and send a neighbour's address
#     up the uplink, breaking the fabric;
#   * only the exit lane carries them -- a selector's downstream links are already
#     connected, and routing toward the exit is the fabric's own hierarchy.
#
# Nothing is derived from a name or an order: the addresses and prefixes are the
# allocated realization facts, and the lane is the interface's modeled class.
{ lib, ipam }:
{ runtimeTargets }:
let
  attrsOrEmpty = value: if builtins.isAttrs value then value else { };
  listOrEmpty = value: if builtins.isList value then value else [ ];

  interfacesOf = target: attrsOrEmpty ((attrsOrEmpty (target.effectiveRuntimeRealization or null)).interfaces or null);

  splitCidr =
    value:
    let
      parts = builtins.split "/" value;
      pieces = builtins.filter builtins.isString parts;
    in
    if builtins.length pieces != 2 then
      null
    else
      {
        addr = builtins.head pieces;
        prefixLen = builtins.fromJSON (builtins.elemAt pieces 1);
      };

  isV6 = value: builtins.match ".*:.*" value != null;

  # Nix has no hex literal parser, so map the one alphabet the renderer emits.
  hexDigit = builtins.listToAttrs (
    lib.imap0 (index: char: { name = char; value = index; }) (lib.stringToCharacters "0123456789abcdef")
  );
  hexToInt =
    value:
    builtins.foldl'
      (acc: char: acc * 16 + (hexDigit.${lib.toLower char} or 0))
      0
      (lib.stringToCharacters value);

  numericAddress =
    family: addr:
    if family == 4 then
      let
        octets = map builtins.fromJSON (builtins.filter builtins.isString (builtins.split "[.]" addr));
      in
      if builtins.length octets != 4 then
        null
      else
        builtins.foldl' (acc: octet: acc * 256 + octet) 0 octets
    else
      let
        hextets = map hexToInt (builtins.filter builtins.isString (builtins.split ":" addr));
      in
      if builtins.length hextets != 8 then
        null
      else
        builtins.foldl' (acc: hextet: acc * 65536 + hextet) 0 hextets;

  blockSize = prefixLen: exp: builtins.foldl' (acc: _: acc * 2) 1 (builtins.genList (i: i) exp);

  prefixContains =
    family: cidr: addr:
    let
      parsed = splitCidr cidr;
      prefixBase = if parsed == null then null else numericAddress family parsed.addr;
      candidate = numericAddress family addr;
      bits = if family == 4 then 32 else 128;
    in
    parsed != null
    && prefixBase != null
    && candidate != null
    && parsed.prefixLen >= 0
    && parsed.prefixLen <= bits
    && builtins.div prefixBase (blockSize parsed.prefixLen (bits - parsed.prefixLen))
    == builtins.div candidate (blockSize parsed.prefixLen (bits - parsed.prefixLen));

  # The p2p host addresses of EVERY target, per family: the realization's own
  # allocated facts. The loopback pool is not repeated here.
  p2pHostAddresses =
    family:
    builtins.sort builtins.lessThan (
      lib.unique (
        builtins.concatMap
          (
            target:
            builtins.concatMap
              (
                iface:
                let
                  value = if family == 4 then (iface.addr4 or null) else (iface.addr6 or null);
                  parsed = if builtins.isString value then splitCidr value else null;
                in
                lib.optional
                  ((iface.sourceKind or null) == "p2p" && parsed != null && (isV6 parsed.addr == (family == 6)))
                  parsed.addr
              )
              (builtins.attrValues (interfacesOf target))
          )
          (builtins.attrValues runtimeTargets)
      )
    );

  ownInterfacePrefixes =
    target:
    family:
    builtins.filter
      (value: builtins.isString value && isV6 (builtins.head (builtins.filter builtins.isString (builtins.split "/" value))) == (family == 6))
      (
        builtins.concatMap
          (iface: [
            (iface.addr4 or null)
            (iface.addr6 or null)
          ])
          (builtins.attrValues (interfacesOf target))
      );

  peerAddress =
    family: cidr:
    let
      parsed = if builtins.isString cidr then splitCidr cidr else null;
      expected = if family == 4 then 31 else 127;
      addrInt = if parsed == null || parsed.prefixLen != expected then null else numericAddress family parsed.addr;
    in
    if addrInt == null then
      null
    else if family == 4 then
      let
        peerInt = if lib.mod addrInt 2 == 0 then addrInt + 1 else addrInt - 1;
      in
      builtins.concatStringsSep "." [
        (builtins.toString (builtins.div peerInt (256 * 256 * 256)))
        (builtins.toString (builtins.div (lib.mod peerInt (256 * 256 * 256)) (256 * 256)))
        (builtins.toString (builtins.div (lib.mod peerInt (256 * 256)) 256))
        (builtins.toString (lib.mod peerInt 256))
      ]
    else
      let
        hextets = lib.genList
          (index: builtins.div addrInt (builtins.foldl' (acc: _: acc * 65536) 1 (lib.genList (i: i) (7 - index))))
          8;
        lastHextet = lib.mod addrInt 65536;
        peerHextet = if lib.mod lastHextet 2 == 0 then lastHextet + 1 else lastHextet - 1;
      in
      builtins.concatStringsSep ":" (
        map builtins.toString (lib.take 7 hextets) ++ [ (builtins.toString peerHextet) ]
      );

  isExitLane =
    iface:
    (iface.sourceKind or null) == "p2p"
    && ((attrsOrEmpty (iface.interfaceClass or null)).uplinkLane or false);

  exitLaneIfaces = target: builtins.filter isExitLane (builtins.attrValues (interfacesOf target));

  routesFor =
    target: family: iface:
    let
      via = peerAddress family (if family == 4 then (iface.addr4 or null) else (iface.addr6 or null));
      ownPrefixes = ownInterfacePrefixes target family;
      candidates = builtins.filter
        (addr: !(builtins.any (prefix: prefixContains family prefix addr) ownPrefixes))
        (p2pHostAddresses family);
      suffix = if family == 4 then "/32" else "/128";
    in
    if via == null then
      [ ]
    else
      map
        (addr: {
          dst = addr + suffix;
          inherit family;
          proto = "internal";
          intent = {
            kind = "internal-reachability";
            source = "fabric-host-return";
          };
          lane = attrsOrEmpty ((attrsOrEmpty (iface.backingRef or null)).lane or null);
          ${if family == 4 then "via4" else "via6"} = via;
        })
        candidates;

  addRoutes =
    target:
    let
      effective = attrsOrEmpty (target.effectiveRuntimeRealization or null);
      interfaces = attrsOrEmpty (effective.interfaces or null);
      exitNames = builtins.filter
        (ifName: isExitLane (attrsOrEmpty (interfaces.${ifName} or null)))
        (builtins.attrNames interfaces);
    in
    if exitNames == [ ] then
      target
    else
      target
      // {
        effectiveRuntimeRealization = effective // {
          interfaces = builtins.mapAttrs
            (
              ifName: iface:
              if !(builtins.elem ifName exitNames) then
                iface
              else
                let
                  routes = attrsOrEmpty (iface.routes or null);
                  existing4 = listOrEmpty (routes.ipv4 or null);
                  existing6 = listOrEmpty (routes.ipv6 or null);
                  existingDsts = map (route: route.dst or null) (existing4 ++ existing6);
                  added4 = builtins.filter (route: !(builtins.elem route.dst existingDsts)) (routesFor target 4 iface);
                  added6 = builtins.filter (route: !(builtins.elem route.dst existingDsts)) (routesFor target 6 iface);
                in
                if added4 == [ ] && added6 == [ ] then
                  iface
                else
                  iface
                  // {
                    routes = routes // {
                      ipv4 = existing4 ++ added4;
                      ipv6 = existing6 ++ added6;
                    };
                  }
            )
            interfaces;
        };
      };
in
{
  inherit addRoutes;
}
