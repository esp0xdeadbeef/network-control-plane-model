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

  # Nix integers are 64-bit, so an address is compared as its parts: four
  # octets for IPv4, eight hextets for IPv6. This also keeps the comparison away
  # from a 128-bit fold, which overflows.
  addressParts =
    family: addr:
    if family == 4 then
      let
        octets = map builtins.fromJSON (builtins.filter builtins.isString (builtins.split "[.]" addr));
      in
      if builtins.length octets == 4 then octets else null
    else
      let
        hextets = map hexToInt (builtins.filter builtins.isString (builtins.split ":" addr));
      in
      if builtins.length hextets == 8 then hextets else null;

  prefixParts = family: cidr: splitCidr cidr;

  # Elementwise comparison of the first `count` parts, then a masked partial part
  # when the prefix does not end on a boundary.
  # CONTAINMENT IS A DIVISION, NOT A MASK COMPARISON.
  #
  # The partial part has to fall in the same block: `div value blockSize` for the
  # last element, where blockSize = 2^(bitsPer - remainder). Comparing `mod` was
  # wrong: a /31 ends mid-octet, so 10.1.0.16/31 "contained" 10.1.0.40 because both
  # are even -- and the host routes for the peer ends were silently dropped.
  #
  #   measured: p2pHostAddresses held 10.1.0.40 (the address the policy node's
  #   DNS queries come from) while the core's emitted routes held only the odd
  #   ends of every /31, so the reply still had no route.
  containsParts =
    count: blockSize: base: candidate:
    builtins.all (index: builtins.elemAt base index == builtins.elemAt candidate index) (lib.genList (i: i) count)
    && (
      if blockSize <= 1 then
        true
      else
        builtins.div (builtins.elemAt base count) blockSize == builtins.div (builtins.elemAt candidate count) blockSize
    );

  prefixContains =
    family: cidr: addr:
    let
      parsed = prefixParts family cidr;
      base = if parsed == null then null else addressParts family parsed.addr;
      candidate = addressParts family addr;
      bitsPer = if family == 4 then 8 else 16;
      fullParts = if parsed == null then 0 else builtins.div parsed.prefixLen bitsPer;
      remainder = if parsed == null then 0 else lib.mod parsed.prefixLen bitsPer;
      blockSize = if remainder == 0 then 1 else builtins.foldl' (acc: _: acc * 2) 1 (lib.genList (i: i) (bitsPer - remainder));
    in
    parsed != null
    && base != null
    && candidate != null
    && parsed.prefixLen >= 0
    && parsed.prefixLen <= (if family == 4 then 32 else 128)
    && containsParts fullParts blockSize base candidate;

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
                  # BOTH ENDS OF THE LINK ARE FABRIC HOSTS.
                  #
                  # The interface carries one address of the /31 (or /127); the
                  # other end belongs to the peer and is just as routable a
                  # return address. Taking only the interface's own address left
                  # exactly the peer out of the set:
                  #
                  #   measured on the cobalt model: the core's fabric routes held
                  #   10.1.0.3, .5, .7 ... .41, .43 (the odd ends of every /31)
                  #   and NOT 10.1.0.40 -- the address the policy node's DNS
                  #   query actually comes from.
                  peer = if parsed == null then null else peerAddress family value;
                  hosts = if parsed == null then [ ] else [ parsed.addr ] ++ lib.optional (peer != null) peer;
                in
                if (iface.sourceKind or null) == "p2p" then
                  builtins.filter (addr: isV6 addr == (family == 6)) hosts
                else
                  [ ]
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

  # The on-link peer of a /31 (IPv4) or /127 (IPv6): the other end of the same
  # link, differing in the last bit.
  peerAddress =
    family: cidr:
    let
      parsed = if builtins.isString cidr then splitCidr cidr else null;
      expected = if family == 4 then 31 else 127;
      parts = if parsed == null || parsed.prefixLen != expected then null else addressParts family parsed.addr;
      last = if parts == null then null else builtins.elemAt parts (if family == 4 then 3 else 7);
      peerLast = if last == null then null else if lib.mod last 2 == 0 then last + 1 else last - 1;
      replaced = if parts == null then null else lib.take (if family == 4 then 3 else 7) parts ++ [ peerLast ];
    in
    if replaced == null then
      null
    else if family == 4 then
      builtins.concatStringsSep "." (map builtins.toString replaced)
    else
      # HEXTETS ARE HEX. `builtins.toString` renders them in decimal
      # (fd42:dead:beef:2000:0:0:0:28 became 64834:57005:48879:8192:0:0:0:17),
      # which no route could ever match. Found by evaluating the module against a
      # synthetic core/policy pair with `nix eval --store dummy://`.
      builtins.concatStringsSep ":" (map (value: lib.toLower (lib.toHexString value)) replaced);

  # WHO CARRIES THE RETURN PATH: the core that terminates the fabric. FS-540-045 D4
  # is about the resolver's replies, so the route set belongs on the node that
  # answers -- installing it on every hop would need a direction fact the model
  # does not carry, and a misdirected /32 beats a connected /31.
  #
  # The surface is the modeled fabric interface (not the exit, not the WAN): the
  # core reaches every other node's attachment through it.
  # `coreFacing` is the modeled fact for "this interface faces the rest of the
  # fabric" (taxonomy.nix: the uplink lane, or an upstream-selector's backhaul).
  # Measured on the cobalt core: its p2p interface carries
  # `{ coreFacing = true; fabricFacing = false; exitFacing = false; }`, so keying
  # on `fabricFacing` selected nothing.
  isExitLane =
    iface:
    (iface.sourceKind or null) == "p2p"
    && ((attrsOrEmpty (iface.interfaceClass or null)).coreFacing or false)
    && !((attrsOrEmpty (iface.interfaceClass or null)).exitFacing or false);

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
    if (target.role or null) != "core" || exitNames == [ ] then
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
              # A ROUTE SET THIS MODULE DOES NOT UNDERSTAND IS LEFT ALONE.
              #
              # The canonical model carries `routes = { ipv4 = [...]; ipv6 = [...]; }`.
              # Rewriting a list-shaped `routes` into an attrset would silently
              # replace whatever the producer meant (verified with the synthetic
              # harness: a `routes = [ ]` came back as `{ ipv4 = [...]; ipv6 = [ ]; }`).
              # An interface whose routes are not the modeled shape therefore gets
              # nothing, rather than a rewrite.
              else if !(builtins.isAttrs (iface.routes or null)) then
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
