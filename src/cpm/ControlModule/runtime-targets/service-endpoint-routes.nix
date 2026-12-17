{
  lib,
  common,
  ipam,
  hasP2PPrefixLength,
  routeIntent,
}:

let
  inherit (common) attrsOrEmpty listOrEmpty;

  serviceRecords =
    services:
    builtins.listToAttrs (
      builtins.map
        (service: {
          name = service.name;
          value = service;
        })
        (builtins.filter
          (service: builtins.isAttrs service && builtins.isString (service.name or null) && service.name != "")
          (listOrEmpty services))
    );

  externalServiceRules =
    rules:
    builtins.filter
      (rule:
      (rule.action or null) == "accept"
      && ((attrsOrEmpty (rule.from or null)).kind or null) == "external"
      && ((attrsOrEmpty (rule.to or null)).kind or null) == "service")
      (listOrEmpty rules);

  providerAddresses =
    family: service:
    let
      field = if family == 4 then "ipv4" else "ipv6";
    in
    lib.unique (lib.concatMap (endpoint: listOrEmpty (endpoint.${field} or null)) (
      listOrEmpty (service.providerEndpoints or null)
    ));

  p2pPeerAddress =
    family: cidr:
    let
      parsed = if builtins.isString cidr then ipam.splitCIDR cidr else null;
      expectedPrefixLen = if family == 4 then 31 else 127;
      parsedAddress =
        if parsed == null || parsed.prefixLen != expectedPrefixLen then
          null
        else if family == 4 then
          ipam.parseIPv4 parsed.addr
        else
          ipam.parseIPv6 parsed.addr;
      ipv4PeerInt =
        if parsedAddress == null || family != 4 then
          null
        else
          let
            addrInt = ipam.ipv4ToInt parsedAddress;
          in
          if lib.mod addrInt 2 == 0 then addrInt + 1 else addrInt - 1;
      ipv6Peer =
        if parsedAddress == null || family != 6 then
          null
        else
          builtins.genList
            (
              idx:
              if idx == 7 then
                if lib.mod (builtins.elemAt parsedAddress 7) 2 == 0 then
                  (builtins.elemAt parsedAddress 7) + 1
                else
                  (builtins.elemAt parsedAddress 7) - 1
              else
                builtins.elemAt parsedAddress idx
            )
            8;
    in
    if parsedAddress == null then
      null
    else if family == 4 then
      ipam.renderIPv4 (ipam.ipv4FromInt ipv4PeerInt)
    else
      ipam.renderIPv6 ipv6Peer;

  # Does a modelled (non-host) route on `iface` already cover `address`?
  #
  # A service address that sits inside a modelled prefix -- a tenant /24, an
  # overlay /24, and so on -- is already reached by that prefix's own route on
  # the lane. Synthesizing a more specific /32 or /128 for it adds no
  # reachability: the covering route already names the modelled next hop for the
  # lane. What the host route adds is specificity, so it wins over the modelled
  # route whenever the two disagree about the next hop, and the packet is sent
  # somewhere the modelled lane never authorised. Measured on the cobalt HAT: a
  # service /32 via the ingress peer beat the fabric /31 naming the real next hop
  # and reflected the query back out the interface it arrived on.
  #
  # FS-540-HDS-010 `Each requester-to-resolver relation` requires the service
  # route to ride the lane that owns its next hop and not to be expanded into
  # equal-prefix routes per attachment; FS-540-HDS-010-SDS-010-SMS-020 lists "one
  # requester table receives equal-prefix DNS routes through competing access-lane
  # next hops" as a failure condition. Deferring to the covering modelled prefix
  # keeps exactly one route meaning per destination.
  prefixContainsAddress =
    family: cidr: address:
    let
      fullLen = if family == 4 then 32 else 128;
      rawParts = builtins.filter builtins.isString (builtins.split "/" cidr);
      hasLen = builtins.length rawParts == 2;
      base = if hasLen then builtins.head rawParts else "";
      prefixLen = if hasLen then builtins.fromJSON (builtins.elemAt rawParts 1) else null;
      bareAddress =
        if !(builtins.isString address) then
          ""
        else
          builtins.head (builtins.filter builtins.isString (builtins.split "/" address));
      # A host route is not a covering prefix: it cannot justify suppressing
      # itself, nor another host route for the same address.
      isCoveringPrefix = prefixLen != null && prefixLen < fullLen;
      # FS-310-HDS-010-SDS-010-SMS-120: the address family of a CIDR is structural (a
      # colon-bearing base is IPv6, an dotted-quad base is IPv4), never a name.
      # Test it on the base and require the *whole* base to be an address: a
      # bare "does this string contain a colon" test would accept any string
      # that happens to carry one.
      sameFamily =
        if family == 4 then
          builtins.match "[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}" base != null
        else
          builtins.match "([0-9A-Fa-f]{0,4}:){2,7}[0-9A-Fa-f]{0,4}" base != null;
      octets = s: map builtins.fromJSON (builtins.filter builtins.isString (builtins.split "[.]" s));
      toInt = o: builtins.foldl' (acc: x: acc * 256 + x) 0 o;
      ipv4Contains =
        let
          blockSize = builtins.foldl' (acc: _: acc * 2) 1 (builtins.genList (i: i) (32 - prefixLen));
          baseOctets = octets base;
          addrOctets = octets bareAddress;
        in
        builtins.length baseOctets == 4
        && builtins.length addrOctets == 4
        && builtins.div (toInt baseOctets) blockSize == builtins.div (toInt addrOctets) blockSize;
    in
    if !(builtins.isString cidr && hasLen && isCoveringPrefix && sameFamily) then
      false
    else if family == 4 then
      ipv4Contains
    else
      # IPv6 routes are emitted zero-padded per hextet, so the base is a textual
      # prefix of the address whenever the address is written the same way. Only
      # compare on a hextet boundary, and accept the p2p /127 that names a link.
      prefixLen == 127
      || (lib.mod prefixLen 16 == 0 && lib.hasPrefix base bareAddress);


  coveredByModelledPrefix =
    family: iface: address:
    let
      viaField = if family == 4 then "via4" else "via6";
      routes = listOrEmpty (
        (attrsOrEmpty (iface.routes or null)).${if family == 4 then "ipv4" else "ipv6"} or null
      );
    in
    builtins.any
      (route:
        (routeIntent route).kind or null == "internal-reachability"
        && (route.${viaField} or null) != null
        # A /31 or /127 names a point-to-point link, not the service prefix. The
        # containment test already rejects host routes; reject the p2p lengths here
        # too, since those are the fabric routes this rule exists to stop shadowing.
        # The prefix length is parsed as a number (structural), not matched as a
        # string pattern.
        && !(hasP2PPrefixLength (route.dst or null))
        && prefixContainsAddress family (route.dst or null) address)
      routes;

  routeCandidates =
    family: iface:
    builtins.filter
      (route:
      builtins.isAttrs route
      && ((routeIntent route).kind or null) == "internal-reachability"
      && !hasP2PPrefixLength (route.dst or null)
      && (route.${if family == 4 then "via4" else "via6"} or null) != null)
      (listOrEmpty ((attrsOrEmpty (iface.routes or null)).${if family == 4 then "ipv4" else "ipv6"} or null));

  endpointRoutes =
    family: rule: service: ifaceArg:
    let
      fromIface =
        if builtins.isAttrs ifaceArg && (ifaceArg ? fromIface || ifaceArg ? toIface) then
          attrsOrEmpty (ifaceArg.fromIface or { })
        else
          ifaceArg;
      toIface =
        if builtins.isAttrs ifaceArg && ifaceArg ? toIface then
          attrsOrEmpty ifaceArg.toIface
        else
          ifaceArg;
      routeIface =
        if builtins.isAttrs ifaceArg && ifaceArg ? routeIface then
          attrsOrEmpty ifaceArg.routeIface
        else
          fromIface;
      bareAddress = a: builtins.head (lib.splitString "/" a);
      # A requester-lane route is a policy-table complement (`policyOnly`), not a
      # main-table route: it exists to put the endpoint in the requester's table,
      # where the covering modelled prefix is not present. Suppressing it because
      # main already has a covering prefix removes the only route that table can
      # use (FS-540-HDS-010-SDS-010-SMS-040 D3).
      skipCovered =
        builtins.isAttrs ifaceArg && (ifaceArg.skipCovered or false);
      viaField = if family == 4 then "via4" else "via6";
      candidates = routeCandidates family routeIface;
      peer = p2pPeerAddress family (routeIface.${if family == 4 then "addr4" else "addr6"} or null);
    in
    if peer == null && candidates == [ ] then
      [ ]
    else
      let
        via = if peer != null then peer else (builtins.head candidates).${viaField};
      in
      builtins.map
        (address: {
          # Emit an explicit host prefix so the service endpoint route shares
          # the same destination key as the fabric internal-reachability host
          # route (e.g. 10.1.1.9/32). A bare address would become a second,
          # distinct destination and let a wrong-direction fabric route win.
          dst =
            if lib.hasInfix "/" address then
              address
            else
              "${address}/${if family == 4 then "32" else "128"}";
          inherit family;
          proto = "internal";
          intent = {
            kind = "service-endpoint-reachability";
            service = service.name;
          };
          relationId = rule.relationId or null;
          trafficType = rule.trafficType or null;
          ${viaField} = via;
        })
        (builtins.filter
          (address: skipCovered || !(coveredByModelledPrefix family routeIface (bareAddress address)))
          (providerAddresses family service));
in
{
  inherit
    coveredByModelledPrefix
    endpointRoutes
    externalServiceRules
    prefixContainsAddress
    providerAddresses
    serviceRecords
    ;
}
