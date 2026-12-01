{ lib, common, endpointContext, trafficTypeMatches ? { } }:

let
  verdicts = import ../../ControlModule/lib/verdicts.nix;
  inherit (endpointContext)
    attrsOrEmpty
    listOrEmpty
    transitInterfaces
    coreInterfaces
    policyInterfaces
    accessNodesForEndpoint
    serviceAccessNodes
    serviceNamesForEndpoint
    serviceRecords
    uniqueStrings
    ;

  familyRoutes = routes: listOrEmpty (routes.ipv4 or null) ++ listOrEmpty (routes.ipv6 or null);

  routeIntent = route: attrsOrEmpty (route.intent or null);

  relationMatches = relation:
    if builtins.isList (relation.matches or null) then
      relation.matches
    else if builtins.isList (relation.match or null) then
      relation.match
    else
      trafficTypeMatches.${relation.trafficType or "any"} or [ ];

  # FS-322: a permission relation names the exit scope, not an uplink. Resolve
  # a named exit scope to the uplinks the scope owns (the modeled lanes whose
  # `lane.scope` is that scope, or whose `lane.uplink`/`backingRef.uplinks` name
  # it), in addition to the legacy uplink/name forms.
  scopeUplinks =
    scopeName:
    let
      scopeStr = toString scopeName;
      uplinksOf =
        iface:
        (listOrEmpty ((attrsOrEmpty (iface.backingRef or null)).uplinks or null))
        ++ (let u = (attrsOrEmpty ((attrsOrEmpty (iface.backingRef or null)).lane or null)).uplink or null; in
            if u == null then [ ] else [ (toString u) ])
        ++ (listOrEmpty ((attrsOrEmpty ((attrsOrEmpty (iface.backingRef or null)).lane or null)).uplinks or null));
      matching = builtins.filter (
        iface:
        toString ((attrsOrEmpty ((attrsOrEmpty (iface.backingRef or null)).lane or null)).scope or "") == scopeStr
        || builtins.elem scopeStr (uplinksOf iface)
      ) transitInterfaces;
      # FS-322/FS-370: a relation names the exit scope (a modeled node). When
      # no lane carries the scope name, the scope is the core boundary that owns
      # the exit; its offered exits are that core's uplinks on this target.
      #
      # Resolving to "every uplink on every core interface" was wrong: a target
      # exposes one interface per attached core, so a relation naming
      # `c-router-core` also collected the uplinks of an unrelated core. Measured
      # on the overlay-dns-lane-policy fixture: `c-router-core` owns only `wan`,
      # yet the relation reached the gateway through an `east-west` lane owned by
      # `c-router-nebula-core`. One relation then fanned into sibling lanes with
      # the same destination and competing next hops -- the FS-540-HDS-010-SDS-010
      # failure condition "one requester table receives equal-prefix DNS routes
      # through competing access-lane next hops", and the FS-370 no-sibling-lane
      # rule.
      #
      # FS-310-HDS-010-SDS-010-SMS-120: the owning scope is a modeled node identity, not a
      # substring of a rendered link name. Resolve it through the external
      # bindings whose runtime binding lands on that node, then keep the
      # core-owned lanes that carry those uplinks.
      #
      # An earlier revision matched `p2p-<scope>-` against the link name. That
      # infers meaning from a name, and the identity it needs is not in the name
      # at all once a node or peer contains hyphens (`core-nebula`): splitting
      # on "-" or matching a prefix silently widens or narrows the set.
      ifaceServesScope =
        iface:
        let
          ref = attrsOrEmpty (iface.backingRef or null);
          scopeUplinksStructural = endpointContext.uplinksForLogicalNode scopeStr;
        in
        (ref.kind or null) == "link"
        && builtins.any (uplink: builtins.elem uplink (common.uplinks iface)) scopeUplinksStructural;
      # A target exposes one interface per attached core; keep only the uplinks
      # of the interfaces whose modeled bindings serve the requested scope.
      coreOwned = uniqueStrings (
        builtins.concatMap uplinksOf (
          builtins.filter (iface: common.uplinks iface != [ ]) (
            builtins.filter ifaceServesScope coreInterfaces
          )
        )
      );
    in
    if matching != [ ] then
      uniqueStrings (builtins.concatMap uplinksOf matching)
    else
      coreOwned;

  externalUplinks =
    endpoint:
    let
      value = attrsOrEmpty endpoint;
    in
    if (value.kind or null) != "external" then
      [ ]
    else
      let
        named =
          (listOrEmpty (value.uplinks or null))
          ++ (if value ? name then [ value.name ] else [ ])
          ++ (if (value.scope or null) != null then scopeUplinks value.scope else [ ]);
      in
      # A SCOPE THAT NAMES NO LANE MEANS "THE SITE EGRESS", NOT "NO EGRESS". The
      # cobalt intent grants allow-cobalt-clients-to-wan with
      # to = { kind = "external"; scope = "core"; } -- no name, no uplinks -- and
      # no lane is called "core" (they are wan/garnet/onyx/...), so the list was
      # empty and no rule reached this router. An external endpoint means the
      # internet by way of the modelled uplinks.
      if named != [ ] then
        named
      else
        uniqueStrings (
          builtins.concatMap (iface: common.uplinks iface) (coreInterfaces ++ transitInterfaces)
        );

  coreInterfacesFor =
    endpoint:
    let
      wanted = externalUplinks endpoint;
    in
    builtins.filter (
      iface: builtins.any (uplink: builtins.elem uplink (common.uplinks iface)) wanted
    ) coreInterfaces;

  externalIngressInterfacesFor =
    endpoint:
    let
      wanted = externalUplinks endpoint;
      endpointValue = attrsOrEmpty endpoint;
      namedExternalOverlayIngress = builtins.filter (
        iface:
        (endpointValue.kind or null) == "external"
        && endpointValue ? name
        && !(endpointValue ? uplinks)
        && common.laneKind iface != "access-uplink"
        && builtins.any (uplink: builtins.elem uplink (common.uplinks iface)) wanted
      ) transitInterfaces;
      matches = builtins.filter (
        iface: builtins.any (uplink: builtins.elem uplink (common.uplinks iface)) wanted
      ) coreInterfaces;
    in
    if namedExternalOverlayIngress != [ ] then
      namedExternalOverlayIngress
    else
    builtins.attrValues (
      builtins.listToAttrs (
        map (iface: {
          name = iface.runtimeIfName;
          value = iface;
        }) matches
      )
    );

  servicePolicyInterfacesFor =
    endpoint:
    let
      accessNodes = serviceAccessNodes endpoint;
    in
    builtins.filter (iface: builtins.elem (common.laneAccess iface) accessNodes) policyInterfaces;

  servicePolicyInterfacesForExternal =
    fromEndpoint: toEndpoint:
    let
      wantedUplinks = externalUplinks fromEndpoint;
      candidates = servicePolicyInterfacesFor toEndpoint;
    in
    builtins.filter (
      iface: builtins.any (uplink: builtins.elem uplink (common.uplinks iface)) wantedUplinks
    ) candidates;

  serviceResponseSourcePrefixes = import ./service-response-prefixes.nix {
    inherit
      listOrEmpty
      serviceNamesForEndpoint
      serviceRecords
      uniqueStrings
      ;
  };

  pairRules =
    relation: fromIfaces: toIfaces: extra:
    let
      trafficType = relation.trafficType or "any";
      action = "accept";
      direction = "relation-forward";
    in
    builtins.concatLists (
      map (
        fromIface:
        map (
          toIface:
          {
            inherit action;
            relationId = relation.id or null;
            comment =
              if builtins.isString (relation.id or null) then
                relation.id
              else if builtins.isString (relation.name or null) then
                relation.name
              else
                null;
            priority = relation.priority or null;
            inherit trafficType;
            inherit direction;
            matches = relationMatches relation;
            from = attrsOrEmpty (relation.from or null);
            to = attrsOrEmpty (relation.to or null);
            # FS-270-HDS-010-SDS-010-SMS-040: this accept is authorized by an
            # explicitly modeled intent relation, not by interface fanout or
            # provenance labels.
            transportAuthority = {
              basis = "modeled-relation";
              provenanceIsAuthority = false;
              admissible = true;
            };
            relationCardinality = {
              unit = "selector-forwarding-rule";
              decomposition = "decomposed-by-selector-interface-scope";
              decomposed = true;
            };
            fromInterface = fromIface.runtimeIfName;
            toInterface = toIface.runtimeIfName;
            applyTcpMssClamp = false;
          }
          // common.relationHandoff {
            relationId = relation.id or null;
            inherit action direction fromIface toIface;
            policyPoint = "upstream-selector";
          }
          // extra
        ) toIfaces
      ) fromIfaces
    );

in
{
  externalTransitRule =
    relationRaw:
    let
      relation = attrsOrEmpty relationRaw;
      fromExternal = attrsOrEmpty (relation.from or null);
      toExternal = attrsOrEmpty (relation.to or null);
      fromIsNamedOverlay =
        (fromExternal.kind or null) == "external" && fromExternal ? name && !(fromExternal ? uplinks);
      # FS-322: see upstream-selector-overlay-underlay.nix -- an external `to`
      # names the WAN exit either by uplink list or by exit scope/name.
      toIsWanUplink =
        (toExternal.kind or null) == "external"
        && (
          builtins.isList (toExternal.uplinks or null)
          || builtins.isString (toExternal.scope or null)
        );
      # THE SOURCE SIDE OF AN EGRESS GRANT IS NOT A CORE INTERFACE.
      #
      # `coreInterfacesFor from` is empty whenever the source is a service or a
      # tenant -- only an `external` endpoint resolves there -- so an egress
      # relation produced no rule at all on this router. Measured live:
      #   grep -c allow-cobalt-clients-to-wan = 6 (policy), 1 (downstream-selector),
      #   0 (upstream-selector), and the tenant packet died one hop before the NAT.
      # The interfaces carrying the source lane are the policy interfaces whose
      # lane access is one of the source endpoint access nodes.
      fromIfaces =
        let
          core = coreInterfacesFor (relation.from or null);
          # `serviceAccessNodes` only resolves SERVICE endpoints; a tenant source
          # (cobalt-clients) resolved to [] and the rule was never built. The
          # endpoint-aware helper knows tenants, tenant sets and services.
          accessNodes = accessNodesForEndpoint (relation.from or null);
          byAccess = builtins.filter
            (iface: builtins.elem (common.laneAccess iface) accessNodes)
            policyInterfaces;
        in
        if core != [ ] then core else byAccess;
    in
    if
      !(verdicts.relationPermits relation)
      # AN `any`-TRAFFIC EGRESS GRANT IS STILL AN EGRESS GRANT.
      #
      # Skipping every "any" relation here is why allow-cobalt-clients-to-wan
      # (trafficType "any", to = external/core) produced no rule on this router
      # while policy had 6 and the downstream selector 1: the tenant packet was
      # dropped one hop before the NAT that would have made it work.
      || (fromIsNamedOverlay && toIsWanUplink)
    then
      [ ]
    else
      pairRules relation fromIfaces (coreInterfacesFor (relation.to or null)) { };

  overlayUnderlayTransitRule = import ./upstream-selector-overlay-underlay.nix {
    inherit
      common
      endpointContext
      familyRoutes
      routeIntent
      coreInterfacesFor
      pairRules
      ;
  };

  externalServiceTransitRule =
    relationRaw:
    let
      relation = attrsOrEmpty relationRaw;
      fromEndpoint = attrsOrEmpty (relation.from or null);
      toEndpoint = attrsOrEmpty (relation.to or null);
    in
    if
      !(verdicts.relationPermits relation)
      || (fromEndpoint.kind or null) != "external"
      || (toEndpoint.kind or null) != "service"
    then
      [ ]
    else
      let
        ingressIfaces = externalIngressInterfacesFor fromEndpoint;
        serviceIfaces = servicePolicyInterfacesForExternal fromEndpoint toEndpoint;
        responseSourcePrefixes = serviceResponseSourcePrefixes toEndpoint;
        responseRules =
          if (relation.trafficType or null) != "dns" || responseSourcePrefixes == [ ] then
            [ ]
          else
            pairRules relation serviceIfaces ingressIfaces {
              sourcePrefixes = responseSourcePrefixes;
            };
      in
      (pairRules relation ingressIfaces serviceIfaces { }) ++ responseRules;

  # A service-to-service relation whose destination is hosted on a core. None of
  # the arms above match it: externalTransitRule and externalServiceTransitRule
  # both require an `external` endpoint, and this relation is
  # clients-dns (service) -> core-dns (service, provider node "core").
  #
  # Measured on the cobalt HAT: the upstream-selector contributed 0 rules for
  # this relation while the policy node contributed 2, so a query surviving the
  # policy hop died here. Same shape-gap as the downstream-selector's
  # nonAccessEgressRules (7fbc407), one router later.
  #
  # Scoped to ONE lane pair. An unscoped version emitted every policy x core
  # combination (28 rules) for a relation scoped to a single access scope, which
  # would grant DNS authority on lanes that do not carry this traffic.
  serviceToServiceEgressRule =
    relationRaw:
    let
      relation = attrsOrEmpty relationRaw;
      fromEndpoint = attrsOrEmpty (relation.from or null);
      toEndpoint = attrsOrEmpty (relation.to or null);
      id =
        if builtins.isString (relation.id or null) && relation.id != "" then
          relation.id
        else if builtins.isString (relation.name or null) && relation.name != "" then
          relation.name
        else
          null;
      toAccessNodes = serviceAccessNodes toEndpoint;
      # The lane this service-to-service leg runs on is the one carrying the
      # REQUESTER's access node, not whichever policy interface happens to come
      # first. Taking `head policyInterfaces` put every such relation on the
      # clients lane: on the cobalt HAT the upstream-selector emitted
      # allow-svc-dns-to-core-dns, allow-mgmt-dns-to-core-dns,
      # allow-iot-dns-to-core-dns and allow-iot-srv-dns-to-core-dns all named
      # the clients lane as fromInterface, so the DNS rules for those lanes were
      # never written and their queries were dropped at the selector.
      fromAccessNodes = serviceAccessNodes fromEndpoint;
      requesterPolicy =
        builtins.filter (i: builtins.elem (common.laneAccess i) fromAccessNodes) policyInterfaces;
      firstPolicy =
        if requesterPolicy != [ ] then
          builtins.head requesterPolicy
        else if policyInterfaces == [ ] then
          null
        else
          builtins.head policyInterfaces;
      policyScope = if firstPolicy == null then null else common.laneScope firstPolicy;
      scopedPolicy =
        if policyScope == null then
          (if firstPolicy == null then [ ] else [ firstPolicy ])
        else
          builtins.filter (i: common.laneScope i == policyScope) policyInterfaces;
      policyUplinks =
        if firstPolicy == null then [ ] else common.laneUplinks firstPolicy;
      reachableCores = builtins.filter (
        c: builtins.any (u: builtins.elem u (common.uplinks c)) policyUplinks
      ) coreInterfaces;
      chosenCores = if reachableCores == [ ] then [ ] else [ (builtins.head reachableCores) ];
    in
    if
      id == null
      || !(verdicts.relationPermits relation)
      || (fromEndpoint.kind or null) != "service"
      || (toEndpoint.kind or null) != "service"
      || toAccessNodes != [ ]
      || scopedPolicy == [ ]
      || chosenCores == [ ]
    then
      [ ]
    else
      pairRules relation scopedPolicy chosenCores { };

  runtimeRoutedPrefixPublicEgressRules = import ./upstream-selector-runtime-prefix-egress.nix {
    inherit
      common
      endpointContext
      familyRoutes
      routeIntent
      ;
  };
}
