{ lib, common, ipam }:

let
  inherit (common) attrsOrEmpty listOrEmpty mergeRoutes;

  # FS-315-HDS-010-SDS-010-SMS-010: COLLAPSE EXACT DUPLICATES, KEEP THE UNION.
  #
  # The spec says it twice, in both directions:
  #
  #   "Collapse exact duplicates to one route while retaining the stable union of
  #    provenance and modeled relation identities."
  #   failure conditions: "Exact duplicates remain as multiple route records" and
  #   "Two allow tuples that differ only in traffic class, protocol, port or
  #    service, or selected exit are collapsed into one selection key" (they must
  #    NOT be collapsed when they differ in those).
  #
  # `site-dns-mgmt` is selected as a destination by three relations
  # (`allow-sitea-tenants-to-mgmt-dns`, `allow-sitea-streaming-to-mgmt-dns`,
  # `allow-east-west-to-sitea-mgmt-dns`). Each rule produced its own copy of the
  # same endpoint record, and because the emission is per rule the result was
  # three identical routes -- same dst, same next hop, same lane, same kind,
  # same policy flag, same service -- differing only in `relationId`. The
  # inventory sweep reported that as eight route-duplicate violations, and the
  # renderers then dropped two of them themselves, keying on (family, table, dst).
  #
  # The selection key is FS-315's: everything that makes the route a different
  # route. Relation identity is provenance, not part of the key, so it is UNIONED
  # into the surviving record as `relationIds` (the shape
  # `implementation/lib/routing/downstream-selector-defaults.nix` already uses in
  # the forwarding model). Records that differ in destination, next hop, lane,
  # policy flag, kind or service are distinct selection keys and both survive.
  routeSelectionKey =
    family: route:
    let
      viaField = if family == 4 then "via4" else "via6";
      lane = attrsOrEmpty (route.lane or null);
      intent = attrsOrEmpty (route.intent or null);
    in
    builtins.toJSON [
      (route.dst or "")
      (route.${viaField} or "")
      (lane.access or "")
      (lane.uplink or "")
      (if (route.policyOnly or false) then "1" else "0")
      (intent.kind or "")
      (intent.source or "")
      (intent.service or "")
    ];
  relationIdOf =
    route:
    let
      id = route.relationId or null;
    in
    if builtins.isString id && id != "" then [ id ] else [ ];
  collapseExactDuplicates =
    family: routes:
    let
      step =
        state: route:
        let
          key = routeSelectionKey family route;
          ids = relationIdOf route;
        in
        if builtins.hasAttr key state.byKey then
          state
          // {
            byKey = state.byKey // {
              ${key} = (state.byKey.${key}).ids;
            };
            idsOf = state.idsOf // {
              ${key} = lib.unique ((state.idsOf.${key} or [ ]) ++ ids);
            };
          }
        else
          {
            byKey = state.byKey // {
              ${key} = true;
            };
            order = state.order ++ [ key ];
            firstOf = state.firstOf // {
              ${key} = route;
            };
            idsOf = state.idsOf // {
              ${key} = ids;
            };
          };
      final = builtins.foldl' step {
        byKey = { };
        order = [ ];
        firstOf = { };
        idsOf = { };
      } routes;
    in
    builtins.map
      (key:
      let
        route = final.firstOf.${key};
        ids = lib.unique (final.idsOf.${key} or [ ]);
      in
      if builtins.length ids == 0 then
        route
      else
        route
        // {
          relationIds = ids;
        }
        // (
          if builtins.isString (route.relationId or null) then
            { }
          else
            { relationId = builtins.head ids; }
        ))
      final.order;
  collapseRouteSet =
    merged: {
      ipv4 = collapseExactDuplicates 4 (listOrEmpty (merged.ipv4 or [ ]));
      ipv6 = collapseExactDuplicates 6 (listOrEmpty (merged.ipv6 or [ ]));
    };

  routeIntent = route: attrsOrEmpty (route.intent or null);
  viaFieldFor = family: if family == 4 then "via4" else "via6";
  addrFieldFor = family: if family == 4 then "addr4" else "addr6";

  cidrContainsIPv6 =
    cidr: address:
    let
      parsedCidr = if builtins.isString cidr then ipam.splitCIDR cidr else null;
      cidrAddr =
        if parsedCidr == null then null else ipam.parseIPv6 parsedCidr.addr;
      addr = if builtins.isString address then ipam.parseIPv6 address else null;
      take = count: values: builtins.genList (idx: builtins.elemAt values idx) count;
      fullHextets = if parsedCidr == null then 0 else builtins.div parsedCidr.prefixLen 16;
      partialBits = if parsedCidr == null then 0 else lib.mod parsedCidr.prefixLen 16;
      p2p127Match =
        parsedCidr != null
        && parsedCidr.prefixLen == 127
        && take 7 cidrAddr == take 7 addr
        && builtins.div (builtins.elemAt cidrAddr 7) 2 == builtins.div (builtins.elemAt addr 7) 2;
    in
    parsedCidr != null
    && cidrAddr != null
    && addr != null
    && (
      if parsedCidr.prefixLen == 127 then
        p2p127Match
      else if partialBits == 0 then
        take fullHextets cidrAddr == take fullHextets addr
      else
        false
    );

  gatewayReachableFromInterface =
    family: iface: route:
    let
      viaField = viaFieldFor family;
      addrField = addrFieldFor family;
      via = route.${viaField} or null;
      cidr = iface.${addrField} or null;
    in
    if !(builtins.isString via) || via == "" then
      false
    else if family == 4 then
      common.cidrContainsAddress cidr via
    else
      cidrContainsIPv6 cidr via;

  hasP2PPrefixLength = dst:
    builtins.isString dst
    && (
      # Only the point-to-point /31 (IPv4) and /127 (IPv6) subnets are p2p
      # links. A /32 or /128 is a distinct host route (a router loopback or a
      # service address), not a p2p subnet, and must not be filtered out.
      builtins.match ".*/31" dst != null
      || builtins.match ".*/127" dst != null
    );

  dnsServiceRoute = route:
    builtins.isAttrs route
    && ((routeIntent route).kind or null) == "internal-reachability"
    && !hasP2PPrefixLength (route.dst or null);

  routesFromInterface = iface: {
    ipv4 = builtins.map
      (route: route // { intent = { kind = "service-dns-reachability"; }; })
      (builtins.filter dnsServiceRoute (listOrEmpty ((attrsOrEmpty (iface.routes or null)).ipv4 or null)));
    ipv6 = builtins.map
      (route: route // { intent = { kind = "service-dns-reachability"; }; })
      (builtins.filter dnsServiceRoute (listOrEmpty ((attrsOrEmpty (iface.routes or null)).ipv6 or null)));
  };

  sameKernelRoute = family: left: right:
    let
      viaField = if family == 4 then "via4" else "via6";
    in
    (left.dst or null) == (right.dst or null)
    && (left.${viaField} or null) == (right.${viaField} or null);

  # Every host prefix this target already carries on ANY interface, so an
  # endpoint route cannot shadow a fabric route that lives elsewhere.
  #
  # They were compared per-interface only, so the service-endpoint /32 emitted
  # against the ingress lane and the fabric /31 on the policy-facing lane were
  # never seen together. Both reached the kernel; the /32 is more specific, so it
  # won and sent the query back the way it came.
  #
  # Measured on the cobalt HAT, downstream-selector table 1001:
  #   10.1.0.16/32 via 10.1.0.0  dev pacds     <- chosen
  #   10.1.0.16/31 via 10.1.0.25 dev pdspaac   <- correct, never used
  # and `ip route get 10.1.0.16 from 10.1.0.0 iif pacds` returned
  # `via 10.1.0.0 dev pacds`, reflecting the query to the access node.
  targetHostPrefixes =
    target: family:
    let
      ifaces = attrsOrEmpty (target.effectiveRuntimeRealization or null);
      all = attrsOrEmpty (ifaces.interfaces or null);
      routesOf =
        name:
        listOrEmpty (
          (attrsOrEmpty (all.${name}.routes or null)).${if family == 4 then "ipv4" else "ipv6"} or null
        );
      key = route:
        let
          dst = route.dst or "";
          parts = lib.splitString "/" dst;
        in
        if builtins.length parts == 2 && builtins.elem (builtins.elemAt parts 1) [ "31" "127" ] then
          builtins.head parts
        else
          null;
    in
    builtins.filter (v: v != null) (map key (builtins.concatMap routesOf (builtins.attrNames all)));

  dropRoutesAlreadyOnInterface =
    target: iface: extraRoutes:
    let
      existingRoutes = attrsOrEmpty (iface.routes or null);
      missing = family: routes:
        builtins.filter
          (route:
            !builtins.any
              (existing: sameKernelRoute family route existing)
              (listOrEmpty (existingRoutes.${if family == 4 then "ipv4" else "ipv6"} or null))
            # A host prefix here would be more specific than a fabric /31 the
            # target already carries for the same address, and would win.
            &&
            !builtins.any
              (fabricAddr: lib.hasPrefix "${fabricAddr}/" (route.dst or ""))
              (targetHostPrefixes target family))
          (builtins.filter (gatewayReachableFromInterface family iface) (listOrEmpty routes));
    in
    {
      ipv4 = missing 4 (extraRoutes.ipv4 or [ ]);
      ipv6 = missing 6 (extraRoutes.ipv6 or [ ]);
    };

  interfaceByRuntimeName =
    interfaces:
    builtins.listToAttrs (
      builtins.concatLists (builtins.map
        (ifName:
        let
          iface = interfaces.${ifName};
          runtimeIfName = iface.runtimeIfName or null;
        in
        if builtins.isString runtimeIfName && runtimeIfName != "" then
          [{ name = runtimeIfName; value = { inherit ifName iface; }; }]
        else
          [ ])
        (builtins.attrNames interfaces))
    );

  dnsRules =
    rules:
    builtins.filter
      (rule:
      (rule.action or null) == "accept"
      && (rule.trafficType or null) == "dns"
      && ((attrsOrEmpty (rule.from or null)).kind or null) != "service"
      && ((attrsOrEmpty (rule.to or null)).kind or null) == "service")
      (listOrEmpty rules);

  ingressLaneFor =
    iface:
    attrsOrEmpty ((attrsOrEmpty (iface.backingRef or null)).lane or null);

  laneKindFor =
    iface:
      (ingressLaneFor iface).kind or null;

  # Is the service's own address on this interface, i.e. is this node the endpoint
  # rather than a transit hop? Only then is the ingress interface the right place
  # for the endpoint route.
  ownsServiceAddress =
    service: iface:
    let
      addr4 = iface.addr4 or null;
      svc = (attrsOrEmpty (service.intent or null)).addresses or (service.addresses or [ ]);
      bare = a: builtins.head (lib.splitString "/" a);
      wanted = listOrEmpty svc;
    in
    addr4 != null && builtins.any (a: bare a == bare addr4) wanted;

  withIngressPolicyLane =
    fromIface: route:
    let
      lane = ingressLaneFor fromIface;
      intent = attrsOrEmpty (route.intent or null);
    in
    if lane == { } then
      route
    else
      route // {
        inherit lane;
        policyOnly = true;
        reason = route.reason or "policy-table-service-reachability";
        intent = intent // {
          policyTableComplement = true;
          source = "service-ingress-lane";
        };
      };

  # The service-ingress-lane tag marks a route whose next hop is the ingress peer.
  # That is the way onward only at a relation's FIRST transit hop; on the policy
  # node the same /32 is more specific than the fabric /31 that names the real next
  # hop and reflects the packet back (measured on the cobalt HAT: right on the
  # downstream-selector via 10.1.0.25, wrong on policy where it beat
  # `10.1.0.16/31 via 10.1.0.41 dev up-clients`).
  #
  # `targetIsPolicy` lets the callers suppress the tag there, so the route is still
  # offered but without the policy-table complement marking that makes the renderer
  # keep it ahead of the fabric route.
  tagIngressRoutes =
    targetIsPolicy: fromIface: routes: {
      # On the policy node these routes must not be emitted at all, not merely
      # untagged: a plain `/32` for the resolver address still outranks the fabric
      # `/31` that names the real next hop, so the packet is reflected whether or
      # not it carries the complement marking. An earlier version of this gate only
      # dropped the tag and the rendered routes were unchanged (5 per node).
      ipv4 = if targetIsPolicy then
        [ ]
      else
        builtins.map (withIngressPolicyLane fromIface) (listOrEmpty (routes.ipv4 or null));
      ipv6 = if targetIsPolicy then
        [ ]
      else
        builtins.map (withIngressPolicyLane fromIface) (listOrEmpty (routes.ipv6 or null));
    };

  # Which interface an endpoint route must name as its outgoing interface.
  #
  # The route's next hop is `routeIface`'s /31 (or /127) peer, so this choice
  # decides the gateway. Both ends of a resolver relation are `service` kind, so
  # `laneKindFor` does not tell ingress from egress, and a transit hop fell
  # through to the ingress interface -- taking the ingress peer as the gateway
  # and pointing the resolver route back at the node it came from.
  #
  # Measured on the cobalt HAT: the downstream-selector rendered
  # `10.1.0.16 via 10.1.0.0 dev pacds` (pacds is 10.1.0.1, the access side)
  # while the resolver is only reachable across pdspaac (10.1.0.24, peer
  # 10.1.0.25). On the policy node the requester route must follow the same
  # service-facing next hop (`via 10.1.0.41 dev up-clients`) or it beats the
  # fabric /31 that names the real hop and the query is reflected.
  # The destination service may itself live behind the ingress lane: a tenant's
  # local resolver address sits inside the tenant subnet that `fromIface`
  # already reaches through a modelled internal-reachability route.  Sending a
  # host route for it across the policy-facing selector lane shadows that
  # covering route and reflects resolver replies back to policy (measured on the
  # cobalt HAT: downstream table 1010 had `10.2.31.1/32 via policy` beating
  # `10.2.31.0/24 via access`, so a DNS reply for 10.2.31.1 looped until TTL 0).
  # In that case the service-facing hop IS the ingress lane; do not synthesize a
  # remote route through `toIface`.
  serviceEndpointCoveredByIngress =
    fromIface: service:
    let
      bare = a: builtins.head (lib.splitString "/" a);
    in
    builtins.any
      (family:
        builtins.any
          (addr: coveredByModelledPrefix family fromIface (bare addr))
          (providerAddresses family service))
      [ 4 6 ];

  servicesViaToInterface =
    { targetIsPolicy, fromIface, toIface, fromIfName, toIfName, service }:
    if serviceEndpointCoveredByIngress fromIface service then
      false
    else
      targetIsPolicy
      || (laneKindFor fromIface == "uplink" && laneKindFor toIface == "access-uplink")
      || (fromIfName != toIfName && !ownsServiceAddress service fromIface);

  # The requester leg always carries the requester lane tag, on every node
  # including policy: that tag is what places the endpoint prefix in the
  # requester's policy table (FS-540-HDS-010-SDS-010-SMS-040 D3). Suppressing it
  # on policy leaves the requester with permission and a forwarder but no route
  # in the table its local-origin rule selects.
  tagRequesterLaneRoutes =
    fromIface: routes: {
      ipv4 = builtins.map (withIngressPolicyLane fromIface) (listOrEmpty (routes.ipv4 or null));
      ipv6 = builtins.map (withIngressPolicyLane fromIface) (listOrEmpty (routes.ipv6 or null));
    };

  serviceEndpointRoutes = import ./service-endpoint-routes.nix {
    inherit
      lib
      common
      ipam
      hasP2PPrefixLength
      routeIntent
      ;
  };
  inherit (serviceEndpointRoutes)
    coveredByModelledPrefix
    endpointRoutes
    externalServiceRules
    providerAddresses
    serviceRecords
    ;

  addRoutesForTarget =
    services: target: forwarding:
    let
      servicesByName = serviceRecords services;
      targetIsPolicy = (target.role or null) == "policy";
      effective = attrsOrEmpty (target.effectiveRuntimeRealization or null);
      interfaces = attrsOrEmpty (effective.interfaces or null);
      byRuntime = interfaceByRuntimeName interfaces;
      # Two interfaces on the same logical node are the requester talking to itself; two on
      # different nodes are a forward path and need the endpoint route.
      sameLogicalNode =
        fromName: toName:
        let
          a = (byRuntime.${fromName}.iface).logicalNode or { };
          b = (byRuntime.${toName}.iface).logicalNode or { };
        in
        (a.enterprise or "") == (b.enterprise or "") && (a.site or "") == (b.site or "");
      extraByIf =
        builtins.foldl'
          (acc: rule:
            let
              fromName = rule.fromInterface or null;
              toName = rule.toInterface or null;
            in
            if !(builtins.hasAttr fromName byRuntime) || !(builtins.hasAttr toName byRuntime) then
              acc
            else
              let
                fromIface = byRuntime.${fromName}.iface;
                toIfName = byRuntime.${toName}.ifName;
                toIface = byRuntime.${toName}.iface;
                extraRoutes = tagIngressRoutes targetIsPolicy fromIface (routesFromInterface toIface);
                previous = attrsOrEmpty (acc.${toIfName} or null);
              in
              acc // { ${toIfName} = collapseRouteSet (mergeRoutes previous extraRoutes); })
          { }
          (dnsRules (forwarding.rules or [ ]));
      endpointExtraByIf =
        builtins.foldl'
          (acc: rule:
            let
              serviceName = (attrsOrEmpty (rule.to or null)).name or null;
              fromName = rule.fromInterface or null;
              toName = rule.toInterface or null;
            in
            if
              !(builtins.hasAttr fromName byRuntime)
              || !(builtins.hasAttr toName byRuntime)
              || !(builtins.hasAttr serviceName servicesByName)
              # A RETURN rule's `to` is the requester's own access node, so installing
              # the SERVICE endpoint there points it back at the node the query came
              # from. Measured on the neon downstream-selector, cross-tenant
              # `clients-dns -> unlock-dns`:
              #
              #   rule  policy-clients -> access-clients   (returnRule = true)
              #   route 10.3.90.1/32 via 10.10.0.0 dev access-clients   (table 1001)
              #
              # while the resolver lives on access-unlock (10.10.0.12). Endpoint
              # prefixes belong to the forward path; the reverse rules carry the
              # requester's return traffic and need no route to the service.
              # ...but only when the rule really does point back at the requester. A return
              # rule whose target is a DIFFERENT logical node is carrying the service's own
              # address, and skipping it leaves the service unreachable: measured on the
              # cobalt HAT, the tenant's resolver query died because this predicate skipped
              # the clients -> core-DNS relation and `access-clients` ended up with no route
              # to the core's resolver (`ip route get 10.19.0.11` -> nothing, while
              # `dig @10.19.0.11 example.com` from the tenant timed out).
              || ((rule.returnRule or false) && sameLogicalNode fromName toName)
            then
              acc
            else
              let
                fromIface = byRuntime.${fromName}.iface;
                fromIfName = byRuntime.${fromName}.ifName;
                toIfName = byRuntime.${toName}.ifName;
                toIface = byRuntime.${toName}.iface;
                service = servicesByName.${serviceName};
                serviceFacingRoute = servicesViaToInterface {
                  inherit targetIsPolicy fromIface toIface fromIfName toIfName service;
                };
                routeIfName =
                  if serviceFacingRoute then toIfName else fromIfName;
                routeIface =
                  if serviceFacingRoute then toIface else fromIface;
                extraRoutes = tagIngressRoutes targetIsPolicy fromIface (dropRoutesAlreadyOnInterface target routeIface {
                  ipv4 = endpointRoutes 4 rule service { inherit fromIface toIface routeIface; };
                  ipv6 = endpointRoutes 6 rule service { inherit fromIface toIface routeIface; };
                });
                previous = attrsOrEmpty (acc.${routeIfName} or null);
              in
              acc // { ${routeIfName} = mergeRoutes previous extraRoutes; })
          extraByIf
          (
            # WHY THE TWO PASSES LEAVE A HOLE, AND WHAT FALLS INTO IT.
            #
            # This pass only sees `externalServiceRules` (a rule whose `from.kind` is
            # `external`); the requester pass below skips `returnRule` and `fromName ==
            # toName`. A relation that is neither external nor a back-pointer is therefore
            # emitted by NEITHER pass. Measured on the cobalt HAT: the tenant's resolver
            # route to the core (`10.19.0.11`) never appeared on `access-clients`, so the
            # ingress-policy lane table (1001) had neither the endpoint nor a default and
            # every tenant lookup was dropped there, while the core itself resolved and the
            # tang lane -- a different relation, different pass -- worked.
            externalServiceRules (forwarding.rules or [ ])
            ++ builtins.filter
              (rule:
                (rule.action or null) == "accept"
                && ((attrsOrEmpty (rule.to or null)).kind or null) == "service"
                && ((attrsOrEmpty (rule.from or null)).kind or null) != "external"
                && (builtins.hasAttr (rule.fromInterface or null) byRuntime)
                && (builtins.hasAttr (rule.toInterface or null) byRuntime)
                # A rule that points back at the requester is still the requester pass's
                # business (it carries the reply, not the endpoint); the predicate above
                # decides that by logical node.
                && !((rule.returnRule or false) && sameLogicalNode rule.fromInterface rule.toInterface))
              (listOrEmpty (forwarding.rules or [ ]))
          );
      # FS-540-HDS-010-SDS-010-SMS-020 requester-lane authority is independent
      # of the provider-facing rule class: a tenant-set/service relation is the
      # requester leg the resolver relation admitted, and it must carry the
      # emitted endpoint prefix on that requester lane with the lane's modelled
      # next hop.
      requesterServiceRules = builtins.filter
        (rule:
          (rule.action or null) == "accept"
          && ((attrsOrEmpty (rule.to or null)).kind or null) == "service"
          # Rules already handled by the provider-facing pass must not be
          # emitted a second time on the same interface (FS-315: no duplicate
          # route meaning).
          && ((attrsOrEmpty (rule.from or null)).kind or null) != "external")
        (listOrEmpty (forwarding.rules or [ ]));
      requesterExtraByIf = builtins.foldl'
        (acc: rule:
          let
            serviceName = (attrsOrEmpty (rule.to or null)).name or null;
            fromName = rule.fromInterface or null;
            toName = rule.toInterface or null;
          in
          if
            !(builtins.hasAttr fromName byRuntime)
            || !(builtins.hasAttr toName byRuntime)
            || !(builtins.hasAttr serviceName servicesByName)
            || fromName == toName
            # Same reason as the endpoint pass: a return rule ends at the requester,
            # so a requester-lane endpoint route there is a route back to the sender
            # (measured: 10.3.90.1/32 via 10.10.0.0 dev access-clients).
            || (rule.returnRule or false)
            # Only a downstream access lane may carry requester-lane authority.
            # An uplink lane is an exit surface, and putting an internal
            # resolver endpoint on it would create a return route for a
            # runtime-origin source prefix (FS-550 leak prevention, SMS-040).
            || builtins.elem (laneKindFor byRuntime.${fromName}.iface) [
              "uplink"
              "access-uplink"
            ]
          then
            acc
          else
            let
              fromIface = byRuntime.${fromName}.iface;
              fromIfName = byRuntime.${fromName}.ifName;
              toIface = byRuntime.${toName}.iface;
              toIfName = byRuntime.${toName}.ifName;
              service = servicesByName.${serviceName};
              serviceFacingRoute = servicesViaToInterface {
                inherit targetIsPolicy fromIface toIface fromIfName toIfName service;
              };
              routeIfName = if serviceFacingRoute then toIfName else fromIfName;
              routeIface = if serviceFacingRoute then toIface else fromIface;
              # The route rides the interface whose peer is the modeled next hop,
              # but keeps the requester's lane: the normalizer copies it into the
              # requester's policy table by `lane.access` (SMS-040 D3).
              requesterRoutes = tagRequesterLaneRoutes fromIface (dropRoutesAlreadyOnInterface target routeIface {
                ipv4 = endpointRoutes 4 rule service { inherit fromIface toIface routeIface; skipCovered = true; };
                ipv6 = endpointRoutes 6 rule service { inherit fromIface toIface routeIface; skipCovered = true; };
              });
              # The destination-facing pass may already have put the same
              # endpoint prefix on this interface; never emit a second atom for
              # the same destination in the same lane (FS-315: no duplicate
              # route meaning). The lane identity is part of the comparison:
              # one route per admitted requester lane is required, and they all
              # converge on the same service-facing next hop.
              alreadyThere =
                family: routes:
                builtins.filter
                  (route:
                    !(builtins.any
                      (existing:
                      (existing.dst or null) == (route.dst or null)
                      && (existing.via4 or existing.via6 or null) == (route.via4 or route.via6 or null)
                      && ((attrsOrEmpty (existing.lane or null)).access or null)
                        == ((attrsOrEmpty (route.lane or null)).access or null))
                      (listOrEmpty ((attrsOrEmpty (acc.${routeIfName} or null)).${family} or null))))
                  routes;
              deduped = {
                ipv4 = alreadyThere "ipv4" (requesterRoutes.ipv4 or [ ]);
                ipv6 = alreadyThere "ipv6" (requesterRoutes.ipv6 or [ ]);
              };
            in
            if requesterRoutes == { } || (deduped.ipv4 == [ ] && deduped.ipv6 == [ ]) then
              acc
            else
              acc // {
                ${routeIfName} = mergeRoutes (attrsOrEmpty (acc.${routeIfName} or null)) deduped;
              })
        endpointExtraByIf
        requesterServiceRules;
      mergeByIf =
        left: right:
        builtins.foldl'
          (acc: name:
          acc // {
            ${name} = mergeRoutes (attrsOrEmpty (acc.${name} or null)) (attrsOrEmpty (right.${name} or null));
          })
          left
          (builtins.attrNames right);
      allExtraByIf = mergeByIf endpointExtraByIf requesterExtraByIf;
      updatedInterfaces =
        builtins.mapAttrs
          (ifName: iface:
            if !(builtins.hasAttr ifName allExtraByIf) then
              iface
            else
              iface // { routes = collapseRouteSet (mergeRoutes (attrsOrEmpty (iface.routes or null)) allExtraByIf.${ifName}); })
          interfaces;
    in
    if interfaces == { } || allExtraByIf == { } then
      target
    else
      target // { effectiveRuntimeRealization = effective // { interfaces = updatedInterfaces; }; };
in
{ firewallIntent
, normalizedRuntimeTargets
, services ? [ ]
,
}:
builtins.mapAttrs
  (targetName: target:
  if builtins.hasAttr targetName (firewallIntent.forwardingByTarget or { }) then
    addRoutesForTarget services target firewallIntent.forwardingByTarget.${targetName}
  else
    target)
  normalizedRuntimeTargets
