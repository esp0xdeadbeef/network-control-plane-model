{ lib
, common
, overlayNames ? [ ]
, attachments ? [ ]
, routedPrefixesByTenant ? { }
, tenantPrefixOwners ? { }
,
}:

let
  inherit (common) attrsOrEmpty listOrEmpty;

  defaultDst = family: if family == 4 then "0.0.0.0/0" else "::/0";
  # FS-520: the explanation must identify whether the runtime route is used for
  # internet, an owned public service prefix, a remote site, an exit prefix, or
  # rejected/unknown reachability. This is the closed vocabulary; a producer that
  # supplies `routePurpose` must use one of these values, and the derivation below
  # only fills in the two the route itself determines (default -> internet,
  # runtime-learned non-default -> exit prefix).
  routePurposeVocabulary = [
    "internet"
    "owned-public-service-prefix"
    "remote-site"
    "exit-prefix"
    "rejected"
    "unknown"
  ];
  classifyRoutePurpose =
    family: route: intent:
    let
      dst = route.dst or null;
      declared = intent.routePurpose or null;
    in
    if declared != null then
      if builtins.elem declared routePurposeVocabulary then
        declared
      else
        throw "forwarding-model update required: runtime route purpose '${toString declared}' is not one of ${builtins.concatStringsSep ", " routePurposeVocabulary} (FS-520 Runtime Route Import Explanation)"
    else if dst == defaultDst family then
      "internet"
    else
      "exit-prefix";
  routeIdentity = import ./runtime-route-identity.nix { inherit attrsOrEmpty defaultDst; };
  inherit (routeIdentity) routeKey uniqueRoutes isPolicyDefault;
  routePolicy = import ./runtime-route-policy.nix {
    inherit
      lib
      attrsOrEmpty
      listOrEmpty
      defaultDst
      ;
  };
  inherit (routePolicy)
    rolesWithPolicyDefaults
    runtimePrefixExitNodes
    classifyRoute
    policyDefaultRoutes
    policyTableComplements
    ;
  inherit (import ./route-kernel-defaults.nix { inherit defaultDst; }) uniqueKernelDefaults;
  inherit (import ./route-defaults.nix { inherit attrsOrEmpty defaultDst; })
    dropDuplicateUnlanedDefaults
    ;
  runtimeOriginRoutes = import ./runtime-origin-route-helpers.nix {
    inherit
      lib
      attrsOrEmpty
      listOrEmpty
      defaultDst
      ;
  };
  inherit (runtimeOriginRoutes)
    laneKind
    runtimeOriginPrefixesFromTarget
    isRuntimeOriginSourceRouteOnPolicyUplink
    isRuntimeOriginSourcePolicyComplementOnPolicyUplink
    runtimeOriginReturnRoutes
    canGeneratePolicyTableComplement
    ;
  runtimeExitNodes = runtimePrefixExitNodes { inherit attachments routedPrefixesByTenant; };

  isPostInitialRoute =
    route:
    let
      kind = (attrsOrEmpty (route.intent or null)).kind or null;
    in
    builtins.elem kind [
      "dns-forwarder-reachability"
      "service-dns-reachability"
      "service-endpoint-reachability"
    ];

  complementSourceRoutes =
    postInitialOnly: routes:
    builtins.filter
      (route:
      canGeneratePolicyTableComplement route
      && (!postInitialOnly || isPostInitialRoute route))
      routes;

  reverseList =
    values:
    builtins.foldl' (acc: value: [ value ] ++ acc) [ ] values;

  interfaceLane =
    iface: attrsOrEmpty ((attrsOrEmpty (iface.backingRef or null)).lane or null);

  interfaceUplinks =
    iface:
    let
      backingRef = attrsOrEmpty (iface.backingRef or null);
      lane = interfaceLane iface;
    in
    lib.unique (
      listOrEmpty (backingRef.uplinks or null)
      ++ listOrEmpty (lane.uplinks or null)
      ++ (if builtins.isString (lane.uplink or null) && lane.uplink != "" then [ lane.uplink ] else [ ])
    );

  ownerForPrefix =
    family: dst:
    let
      record = attrsOrEmpty (tenantPrefixOwners."${builtins.toString family}|${dst}" or null);
    in
      record.owner or null;

  isUpstreamSelectorCoreDefaultInterface =
    targetRole: iface:
    targetRole == "upstream-selector"
    && interfaceUplinks iface != [ ]
    && ((interfaceLane iface).access or null) == null;

  isUpstreamSelectorAccessUplinkInterface =
    targetRole: iface:
    let lane = interfaceLane iface;
    in
    targetRole == "upstream-selector"
    && (lane.kind or null) == "access-uplink"
    && (lane.access or null) != null
    && builtins.isString (lane.uplink or null)
    && lane.uplink != "";

  # FS-310: the COMPLEMENT BELONGS ON THE INTERFACE THAT
  # OWNS ITS GATEWAY.
  #
  # This used to run per *policy* interface and copy the core lane's default route
  # into the policy lane's route list. The record then named the policy lane while
  # carrying the core lane's `via`, which no kernel will install on that link:
  #
  #   interface = <the policy lane for the access-clients access, wan uplink>
  #   gateway   = 10.10.0.22          (the core lane's peer, two hops away)
  #   GatewayOnLink = false
  #
  # Measured on neon: networkd logged "Nexthop has invalid gateway or device
  # mismatch", table 1004 stayed empty while `21004 from all iif policy-clients
  # lookup 1004` was installed, and the tenant's every packet was answered
  # "Destination Net Unreachable" at the selector. See
  # BUG-policy-table-default-interface.md.
  #
  # The route is now built on the CORE interface it came from -- where its gateway
  # is the on-link peer -- and relabelled with the policy lane so the renderer
  # still puts it in that lane's table. This mirrors
  # `upstreamSelectorCorePolicyComplements` below, which already does exactly that
  # for non-default routes.
  upstreamSelectorPolicyDefaultComplements =
    family: targetRole: coreIface: interfaces:
    if !(isUpstreamSelectorCoreDefaultInterface targetRole coreIface) then
      [ ]
    else
      let
        coreUplinks = interfaceUplinks coreIface;
        routesFor = iface: listOrEmpty ((attrsOrEmpty (iface.routes or null))."ipv${builtins.toString family}" or null);
        policyIfaces = builtins.filter
          (
            iface:
            let
              lane = interfaceLane iface;
              uplink = lane.uplink or null;
            in
            (lane.kind or null) == "access-uplink"
            && (lane.access or null) != null
            && builtins.isString uplink
            && builtins.elem uplink coreUplinks
          )
          (builtins.attrValues interfaces);
        defaultRouteFor =
          policyIface: route:
          if
            !builtins.isAttrs route
            || (route.dst or null) != defaultDst family
            || ((route.via4 or null) == null && (route.via6 or null) == null)
            # THE COMPLEMENT BELONGS TO THE ACCESS THAT OWNS THE CORE DEFAULT.
            #
            # This cross-multiplied every default on the core interface with
            # every policy lane sharing its uplink, without asking whether the
            # core default was that access's. A lane exists because the access
            # selected that exit, so a lane whose access has no default there is
            # a lane the access did not select. Measured on the
            # s-router-overlay-dns-lane-policy example: `dmz` selects nothing
            # (`selections dmz = []`) yet a dmz policy lane exists on isp-a, so
            # `s-router-access-dmz` appeared among the complemented lanes on
            # core-isp-a, and
            #
            #   FS-540 example-overlay-upstream-policy-
            #   defaults-preserved
            #
            # failed its first assertion, which requires the complemented lane
            # set to equal the modelled selection. The core default names its
            # access in `lane.access`; the complement is only made for that one.
            || ((attrsOrEmpty (route.lane or null)).access or null)
              != (interfaceLane policyIface).access or null
          then
            null
          else
            route
            // {
              lane = interfaceLane policyIface;
              policyOnly = true;
              reason = "policy-table-default-reachability";
              intent = (attrsOrEmpty (route.intent or null)) // {
                policyTableDefaultComplement = true;
                source = "policy-default-lane";
              };
            };
      in
      builtins.concatLists (
        builtins.map
          (policyIface: builtins.filter (route: route != null) (
            builtins.map (defaultRouteFor policyIface) (routesFor coreIface)
          ))
          policyIfaces
      );

  upstreamSelectorCorePolicyComplements =
    family: targetRole: coreIface: interfaces:
    if !(isUpstreamSelectorCoreDefaultInterface targetRole coreIface) then
      [ ]
    else
      let
        coreUplinks = interfaceUplinks coreIface;
        routesFor = iface: listOrEmpty ((attrsOrEmpty (iface.routes or null))."ipv${builtins.toString family}" or null);
        coreHasDefault =
          builtins.any
            (route: builtins.isAttrs route && (route.dst or null) == defaultDst family)
            (routesFor coreIface);
        policyIfaces = builtins.filter
          (
            iface:
            let
              lane = interfaceLane iface;
              uplink = lane.uplink or null;
            in
            (lane.kind or null) == "access-uplink"
            && (lane.access or null) != null
            && builtins.isString uplink
            && builtins.elem uplink coreUplinks
          )
          (builtins.attrValues interfaces);
        complementRouteFor =
          iface: route:
          let
            lane = interfaceLane iface;
            access = lane.access or null;
          in
          # ONLY THE LANE DEFAULT IS COMPLEMENTED ONTO THE CORE-FACING INTERFACE.
          #
          # This pass relabels the exit lane's default with the lane it serves and
          # installs it on the core interface. It used to do the same for every
          # route of the lane, so tenant prefixes were copied there while keeping
          # the policy-facing gateway:
          #
          #   measured 2026-12-04 on the cobalt HAT, upstream-selector:
          #     10-p2p-cor-ups-sel.network: Destination=10.2.30.0/24
          #                                 Gateway=10.1.0.42 Table=1001
          #   (10.1.0.42 is ppusaacuw's peer, not on the core-facing link)
          #   -> systemd-networkd drops it, table 1001 keeps only the default toward
          #      the core, and the resolver's reply loops back to the core instead of
          #      reaching the policy.
          #
          # A tenant destination belongs on the policy-facing lane (which the
          # per-interface complement pass already covers); only a default route is
          # meaningful on the core-facing one.
          if
            !builtins.isAttrs route
            || (route.policyOnly or false) == true
            || (route.dst or null) == null
            || (route.dst or null) != defaultDst family
            || ownerForPrefix family route.dst != access
          then
            null
          else
            route
            // {
              lane = lane;
              policyOnly = true;
              reason = "policy-table-internal-reachability";
              intent = (attrsOrEmpty (route.intent or null)) // {
                policyTableComplement = true;
                source = "policy-default-lane";
              };
            };
      in
      if !coreHasDefault then
        [ ]
      else
        builtins.filter (route: route != null) (
          builtins.concatLists (
            builtins.map (iface: builtins.map (complementRouteFor iface) (routesFor iface)) policyIfaces
          )
        );

  routeKeySet =
    family: routes:
    builtins.foldl'
      (seen: route:
      let key = routeKey family route;
      in
      if key == null then seen else seen // { ${key} = true; })
      { }
      routes;

  # FS-315: keep every destination prefix, route kind, and lane assignment
  # unique. Exact duplicate route meaning collapses to one route while its
  # provenance stays inspectable. Always dedupe base and extra, not only when
  # there is a return route set.
  appendUniqueRoutes =
    family: baseRoutes: extraRoutes:
    let
      uniqueBase = uniqueRoutes family baseRoutes;
    in
    if extraRoutes == [ ] then
      uniqueBase
    else
      let
        result =
          builtins.foldl'
            (acc: route:
              let key = routeKey family route;
              in
              if key == null || builtins.hasAttr key acc.seen then
                acc
              else
                {
                  seen = acc.seen // { ${key} = true; };
                  values = [ route ] ++ acc.values;
                })
            {
              seen = routeKeySet family uniqueBase;
              values = [ ];
            }
            extraRoutes;
      in
      uniqueBase ++ reverseList result.values;

  appendPostInitialComplements =
    target: interfaces:
    let
      targetRole = target.role or "";
      runtimeOriginPrefixes = runtimeOriginPrefixesFromTarget target;
      policyDefaults4 =
        if builtins.hasAttr targetRole rolesWithPolicyDefaults then
          policyDefaultRoutes { inherit isPolicyDefault; } 4 interfaces
        else
          [ ];
      policyDefaults6 =
        if builtins.hasAttr targetRole rolesWithPolicyDefaults then
          policyDefaultRoutes { inherit isPolicyDefault; } 6 interfaces
        else
          [ ];
    in
    builtins.mapAttrs
      (
        _ifName: iface:
        let
          routes = attrsOrEmpty (iface.routes or null);
          ipv4 = listOrEmpty (routes.ipv4 or null);
          ipv6 = listOrEmpty (routes.ipv6 or null);
          dropWrongRuntimeOriginComplement =
            isRuntimeOriginSourcePolicyComplementOnPolicyUplink targetRole runtimeOriginPrefixes iface;
          return4 = runtimeOriginReturnRoutes 4 target iface ipv4;
          return6 = runtimeOriginReturnRoutes 6 target iface ipv6;
          baseRaw4 =
            builtins.filter
              (route: !dropWrongRuntimeOriginComplement route)
              (ipv4 ++ return4);
          baseRaw6 =
            builtins.filter
              (route: !dropWrongRuntimeOriginComplement route)
              (ipv6 ++ return6);
          base4 = uniqueRoutes 4 baseRaw4;
          base6 = uniqueRoutes 6 baseRaw6;
          postInitial4 =
            builtins.filter
              (route: !dropWrongRuntimeOriginComplement route)
              (complementSourceRoutes true base4);
          postInitial6 =
            builtins.filter
              (route: !dropWrongRuntimeOriginComplement route)
              (complementSourceRoutes true base6);
          ifaceLane = (attrsOrEmpty (iface.backingRef or null)).lane or null;
          # FS-540: A CROSS-LANE COMPLEMENT KEEPS ITS OWN LANE.
          #
          # This stamps the host interface's lane onto every route on the
          # interface, which is right for routes that belong to this interface.
          # It is wrong for a complement that was built FOR another lane: on an
          # upstream selector the exit lane's default is produced on the CORE
          # interface and relabelled with the lane it serves
          # (`upstreamSelectorPolicyDefaultComplements` sets
          # `lane = interfaceLane policyIface`). Overwriting that with the core
          # lane dropped `lane.access`, so the lane never matched a default in
          # `policyTableComplements` and its table came out empty.
          #
          # A route that already names an access belongs to that access's lane,
          # so it is left alone. A route with no access (the core lane's own
          # records) is still stamped, which is what this did before.
          retag = route:
            if ifaceLane == null then
              route
            else if ((attrsOrEmpty (route.lane or null)).access or "") != "" then
              route
            else
              route // { lane = ifaceLane; };
          taggedPostInitial4 = builtins.map retag postInitial4;
          taggedPostInitial6 = builtins.map retag postInitial6;
          extra4 =
            builtins.filter
              (route: !dropWrongRuntimeOriginComplement route)
              (policyTableComplements 4 policyDefaults4 taggedPostInitial4);
          extra6 =
            builtins.filter
              (route: !dropWrongRuntimeOriginComplement route)
              (policyTableComplements 6 policyDefaults6 taggedPostInitial6);
          final4 = appendUniqueRoutes 4 base4 extra4;
          final6 = appendUniqueRoutes 6 base6 extra6;
        in
        if return4 == [ ] && return6 == [ ] && extra4 == [ ] && extra6 == [ ] then
          iface
        else
          iface
          // {
            routes = routes // {
              ipv4 = final4;
              ipv6 = final6;
            };
          }
      )
      interfaces;

  policyRoutingAllocationFor =
    allocation: slot:
    let
      tableId = 1000 + slot;
      dynamicRulePriority = 10000 + slot;
    in
    {
      source = "control-plane-model";
      inherit allocation;
      inherit tableId dynamicRulePriority;
      priority = dynamicRulePriority;
      tableRulePriority = tableId;
      mainSuppressPriority = 11000 + slot;
    };

  interfaceRuntimeName =
    interfaces: ifName:
    let
      iface = attrsOrEmpty interfaces.${ifName};
      runtimeIfName = iface.runtimeIfName or null;
    in
    if builtins.isString runtimeIfName && runtimeIfName != "" then runtimeIfName else ifName;

  interfacePolicyRoutingRank =
    target: iface:
    let
      targetRole = target.role or "";
      sourceKind = iface.sourceKind or null;
      lane = attrsOrEmpty ((attrsOrEmpty (iface.backingRef or null)).lane or null);
      laneKind = lane.kind or null;
    in
    if targetRole == "access" && sourceKind == "tenant" then
      10
    else if targetRole == "access" && sourceKind == "p2p" && laneKind == "access-edge" then
      20
    else
      100;

  allocationMethodFor =
    target: interfaces:
    let
      ranks = builtins.map (ifName: interfacePolicyRoutingRank target interfaces.${ifName}) (builtins.attrNames interfaces);
    in
    if builtins.any (rank: rank != 100) ranks then
      "semantic-interface-class-slot"
    else
      "runtime-ifname-sorted-slot";

  indexedInterfaceAllocations =
    target: interfaces:
    let
      allocationMethod = allocationMethodFor target interfaces;
      targetRole = target.role or "";
      ifNames = builtins.attrNames interfaces;
      sortedIfNames =
        builtins.sort
          (
            left: right:
              let
                leftRank = interfacePolicyRoutingRank target interfaces.${left};
                rightRank = interfacePolicyRoutingRank target interfaces.${right};
              in
              if leftRank == rightRank then
                (interfaceRuntimeName interfaces left) < (interfaceRuntimeName interfaces right)
              else
                leftRank < rightRank
          )
          ifNames;
      count = builtins.length sortedIfNames;
      # The core's fabric p2p and WAN uplink must share one policy table so the
      # tenant traffic forwarded in from the fabric can reach the WAN default
      # route (which is DHCP-provided and therefore only present in the WAN's
      # table). Giving them distinct slots strands the fabric ingress in a table
      # with return routes but no default.
      #
      # An egress-only provider overlay belongs in that same shared table for the
      # same reason: its generic default is what tenant payload must follow out.
      # Two interfaces installing a default into one (table, destination,
      # metric) triple is NOT solved here -- `ip route replace` keys on that
      # triple, so the fix belongs where the competing route is created. See
      # `overlay-route-augmentation/core-routes.nix`
      # (`stripCompetingFabricDefaults`): the core's p2p handoff carries no
      # default of its own; the exit does.
      coreSharedSlot =
        if targetRole == "core" then count else null;
      # THE SELECTOR'S CORE AND EXIT LANES ARE ONE POLICY TABLE.
      #
      # An upstream selector forwards packets in both directions through the same
      # policy decision: client traffic enters the core-facing interface and must
      # leave through the exit lane's table, and the tenant's return traffic
      # arrives there and must find the way back. Giving the two interfaces
      # different tables stranded one direction in a table the other never
      # installs into:
      #
      #   FS-380: upstream-selector core-lane policy table
      #   must return client tenant traffic via the access uplink -- measured
      #   2026-12-04 on 100.64.0.16, p0's rule selected 1001 while the tenant
      #   return route sat in 1002 (the exit lane's table).
      #
      # The model already states the fact that identifies the pair: the interface
      # classes (`coreFacing`, `exitFacing`). A target that has both is an
      # upstream selector; it is not inferred from a name.
      sharedCoreExitSlot =
        let
          classCount =
            flag:
            builtins.length (
              builtins.filter (
                name: (attrsOrEmpty ((attrsOrEmpty interfaces.${name}).interfaceClass or null)).${flag} or false
              ) (builtins.attrNames interfaces)
            );
          coreFacing = classCount "coreFacing";
          exitFacing = classCount "exitFacing";
        in
        # ONE core-facing lane and ONE exit-facing lane are the pair that shares
        # one policy decision. Several exit lanes are several decisions: sharing
        # one slot put every tenant's default into one table with different next
        # hops, which is ECMP/one-wins, not a dedupe
        # (FS-540 route key;
        # FS-315 one occurrence per lane).
        if coreFacing == 1 && exitFacing == 1 then count else null;
      sharedSlotOf =
        name:
        let
          iface = interfaces.${name};
          cls = attrsOrEmpty (iface.interfaceClass or null);
        in
        if coreSharedSlot != null then
          coreSharedSlot
        else if sharedCoreExitSlot != null && ((cls.coreFacing or false) || (cls.exitFacing or false)) then
          sharedCoreExitSlot
        else
          null;
      entries =
        builtins.genList
          (index:
            let
              ifName = builtins.elemAt sortedIfNames index;
            in
            {
              name = ifName;
              value = policyRoutingAllocationFor allocationMethod (
                let shared = sharedSlotOf ifName; in if shared != null then shared else index + 1
              );
            })
          count;
    in
    builtins.listToAttrs entries;

  addPolicyRoutingAllocations =
    target: interfaces:
    let
      allocations = indexedInterfaceAllocations target interfaces;
      # FS-310: the lane's policy table is a MODEL fact and
      # belongs on the lane, beside the access scope it already names.
      #
      # It was only ever stamped on route records, so an interface's
      # `backingRef.lane` said which access a lane carried and nothing about the
      # table that access selects. The renderer then had to elect one from route
      # facts; when it stopped doing that (correctly) the fixture failed closed
      # with "lane '...' carries no lane.tableId". The allocation is computed here
      # already -- publish it where the lane is.
      #
      # The table stays PER INTERFACE here, because FS-315
      # makes the table an occurrence owner: "Assign every route to an explicit
      # context table selected by modeled scope or lane", and "Destination
      # equality is used as table or lane authority" is a failure condition. One
      # lane image shared by several interfaces has several explicit occurrences,
      # one per table it owns, and electing a single table for the lane from
      # another interface's default is the sibling-table move FS-315 forbids.
      # THE LANE TABLE IS ONE MODEL FACT, NOT ONE PER INTERFACE.
      #
      # FS-310 publishes the table the LANE selects
      # (`backingRef.lane.tableId`); a renderer installs the lane routes in it and
      # builds the ip rule from it. Stamping each interface own positional slot
      # published several tables for ONE lane on one target (tenant bridge 1001,
      # access-edge p2p 1002) while the lane exit default lived in only one of
      # them, so the interface whose slot did not hold the default selected a
      # table with no path off the scope -- the 2026-11-21 cobalt shape.
      #
      # The lane table is the table an interface carrying THIS lane on this target
      # installs its default into. FS-315 is not violated:
      # nothing is copied between tables, the lane is given the table its own
      # default already names. A multi-exit lane whose defaults disagree keeps the
      # per-interface slot, which is the previous behaviour.
      # A LANE HAS TWO MODELLED NAMES FOR THE SAME IDENTITY.
      #
      # The interface lane record names the ACCESS NODE (`access-clients`) and
      # carries the access SCOPE beside it (`scope = "cobalt-clients"`). A route
      # the forwarding model emits carries the SCOPE in `lane.access` (and its
      # uplink list). Comparing one spelling to the other attributes a lane
      # default to the wrong lane or to none at all -- measured on the cobalt HAT
      # bundle, 2026-12-02: the upstream selector had two access-clients IPv4
      # defaults and the IPv6 ones carried `lane.access = "cobalt-clients"`, so a
      # lane whose exit was IPv6-only looked like it had no exit.
      #
      # The comparison therefore uses every modelled name a lane states, never a
      # name parsed out of another one.
      laneKeysOfRecord =
        lane:
        lib.unique (
          builtins.filter (value: builtins.isString value && value != "") [
            (lane.access or null)
            (lane.scope or null)
          ]
        );
      laneKeysOf = iface: laneKeysOfRecord (attrsOrEmpty ((attrsOrEmpty (iface.backingRef or null)).lane or null));
      laneAccessOf = iface: (attrsOrEmpty ((attrsOrEmpty (iface.backingRef or null)).lane or null)).access or null;
      laneMatchesRouteLane =
        iface: route:
        let
          routeLane = attrsOrEmpty (route.lane or null);
          routeKeys = laneKeysOfRecord routeLane;
        in
        builtins.any (key: builtins.elem key routeKeys) (laneKeysOf iface);
      routesOfFamily = family: iface: listOrEmpty ((attrsOrEmpty (iface.routes or null))."ipv${toString family}" or null);
      hasLaneDefault =
        iface:
        builtins.any
          (family: builtins.any (route: builtins.isAttrs route && (route.dst or null) == defaultDst family) (routesOfFamily family iface))
          [ 4 6 ];
      laneUplinkOf = iface: (attrsOrEmpty ((attrsOrEmpty (iface.backingRef or null)).lane or null)).uplink or null;
      # A MULTI-EXIT LANE HAS ONE TABLE PER EXIT, AND THE INTERFACE NAMES ITS EXIT.
      #
      # `access-clients` is carried by two interfaces on the policy point, one per
      # uplink (the garnet overlay and the wan). Electing a single table for the
      # whole lane is wrong there: each of those interfaces selects the table ITS
      # exit default is installed into, and the lane record already carries the
      # uplink that says which. The match is (access, uplink) when the interface
      # declares an uplink, (access) otherwise.
      hasLaneDefaultFamily =
        family: iface:
        builtins.any
          (route: builtins.isAttrs route && (route.dst or null) == defaultDst family)
          (routesOfFamily family iface);
      laneDefaultTables =
        access: uplink:
        lib.unique (
          map (ifName: (attrsOrEmpty (allocations.${ifName} or null)).tableId)
            (builtins.filter (
              ifName:
              laneMatchesRouteLane interfaces.${ifName} { lane = { access = access; }; }
              && hasLaneDefault interfaces.${ifName}
              && (uplink == null || laneUplinkOf interfaces.${ifName} == uplink)
            ) (builtins.attrNames interfaces))
        );
      # ONE EXIT CAN EXIST FOR ONE ADDRESS FAMILY AND NOT THE OTHER.
      #
      # The lane default complement is derived per family, and a lane that has no
      # peer default for a family gets none (policy-lane-defaults.nix returns null,
      # correctly). Measured on the cobalt HAT bundle, 2026-12-02: the
      # access-clients uplink tables on the upstream selector carry an IPv6
      # default and no IPv4 default, so a single family-agnostic lane table is
      # wrong for one of the two rules:
      #
      #   lane 'access-clients' on the garnet egress interface publishes
      #   tableId 1005, but the modeled canonical routes for that lane install
      #   1001,1002
      #
      # FS-540-045 keeps family cardinality independent, so the lane publishes the
      # table it selects PER FAMILY, and null means "no exit for this family, no
      # rule".
      laneDefaultTablesFor =
        family: access: uplink:
        lib.unique (
          map (ifName: (attrsOrEmpty (allocations.${ifName} or null)).tableId)
            (builtins.filter (
              ifName:
              laneMatchesRouteLane interfaces.${ifName} { lane = { access = access; }; }
              && hasLaneDefaultFamily family interfaces.${ifName}
              && (uplink == null || laneUplinkOf interfaces.${ifName} == uplink)
            ) (builtins.attrNames interfaces))
        );
      familyTable = family: access: uplink:
        let
          tables = laneDefaultTablesFor family access uplink;
        in
        if builtins.length tables == 1 then builtins.head tables else null;
      laneWithTableId =
        ifName: iface:
        let
          lane = attrsOrEmpty ((attrsOrEmpty (iface.backingRef or null)).lane or null);
          alloc = attrsOrEmpty (allocations.${ifName} or null);
          ownTable = if builtins.isInt (alloc.tableId or null) then alloc.tableId else null;
          laneUplink = if builtins.isString (lane.uplink or null) then lane.uplink else null;
          defaultTables = laneDefaultTables (lane.access or null) laneUplink;
          # FS-381: "THE ALLOCATION IS THE MODELLED RULE".
          #
          # On a policy the tenant enters through an `access` lane whose ingress default
          # is published in a different lane table (1004) than the interface's allocation
          # (1001). The rule the renderer emits reads the allocation, so a lane that
          # announced 1004 left the tenant's traffic without a route:
          #
          #   measured 2026-12-04 on the cobalt HAT, policy:
          #     rule `from 10.2.30.0/24 iif down-clie lookup 1001`
          #     lane.tableId 1004, ingress default installed in 1004
          #     `ip route get 1.1.1.1 from 10.2.30.100` -> Network is unreachable
          #   adding the default to 1001 made 1.1.1.1 answer [S.].
          #
          # The row's selectability clause names the allocation as the table a rule is
          # built from, so a policy's access lane publishes its own allocation.
          policyAccessLane =
            (target.role or null) == "policy" && (lane.kind or null) == "access";
          policyAccessTable =
            if policyAccessLane && builtins.isInt ownTable then ownTable else null;
          tableId =
            if policyAccessTable != null then
              policyAccessTable
            else if builtins.length defaultTables == 1 then
              builtins.head defaultTables
            else
              ownTable;
          familyTableIds =
            if policyAccessTable != null then
              {
                "4" = if hasLaneDefaultFamily 4 iface then policyAccessTable else null;
                "6" = if hasLaneDefaultFamily 6 iface then policyAccessTable else null;
              }
            else
              {
                "4" = familyTable 4 (lane.access or null) laneUplink;
                "6" = familyTable 6 (lane.access or null) laneUplink;
              };
          laneHasNoExitDefault =
            builtins.isString (lane.access or null)
            && defaultTables == [ ]
            && familyTableIds."4" == null
            && familyTableIds."6" == null;
        in
        if lane == { } then
          iface
        else if laneHasNoExitDefault then
          # A LANE WITH NO EXIT DEFAULT IS NOT A POLICY-Routing SCOPE.
          #
          # FS-315: "Emit one occurrence for every
          # authorized relation and NO occurrence for an unassigned or sibling
          # lane." A tenant bridge on a VPN core carries the tenant but selects no
          # exit -- there is no default in its lane on that target -- so publishing
          # a table for it announces a scope with nothing off-scope to reach. The
          # renderer refuses that (correctly), and the declaration says so instead
          # of leaving it to be re-derived:
          #
          #   lane 'core-vpn-garnet-cobalt' on interface 'tenant-cobalt-iot-srv'
          #   publishes tableId 1003, but no modeled canonical route installs a
          #   default in a lane on 'core-vpn-garnet-cobalt'
          #
          # Measured on the cobalt HAT render, 2026-12-02.
          #
          # THE TABLE GOES WITH THE SCOPE. `lane // { policyRouting = "none"; }`
          # kept `tableId` and `policyRoutingFamilyTable` beside the statement that
          # there is no scope, so a consumer could still read a table out of a lane
          # that declares none -- and the tenant post-pass below did exactly that
          # (FS-380: the tenant allocation adopted the
          # lane table 1002 while the lane said no-exit-default). Removing the
          # table here leaves the allocation's own semantic slot (1001) in place,
          # which is the table the tenant surface actually selects.
          iface
          // {
            backingRef = (attrsOrEmpty (iface.backingRef or null)) // {
              lane =
                (builtins.removeAttrs lane [ "tableId" "policyRoutingFamilyTable" ])
                // { policyRouting = "none"; policyRoutingReason = "no-exit-default"; };
            };
          }
        else if !(builtins.isInt tableId) || lane ? tableId then
          iface
        else
          iface
          // {
            # A TENANT SURFACE SELECTS THE LANE'S TABLE, NOT ITS OWN SLOT.
            #
            # The tenant attachment's own allocation is a local slot (1001), while
            # its lane's exit table is the fabric lane's (1002) and that is where the
            # egress default is installed. The rendered `from <tenant prefix> iif
            # <tenant iface> lookup <allocation>` rule therefore sent tenant traffic
            # into a table with no default:
            #
            #   measured 2026-12-04 on the cobalt HAT, access-clients:
            #     ip route get 1.1.1.1 from 10.2.30.100 iif clie -> Network is unreachable
            #     (table 1001 has no default; table 1002 has `default via 10.1.0.1`)
            #   adding `ip rule add from 10.2.30.0/24 iif clie lookup 1002 priority
            #   1000` made the tenant's SYN leave the access and reach the downstream
            #   selector.
            #
            # Publishing the lane's table on the allocation keeps the two named facts
            # equal, so a consumer that reads either one installs the same rule.
            policyRoutingAllocation =
              (attrsOrEmpty (iface.policyRoutingAllocation or null)) // { tableId = tableId; };
            backingRef = (attrsOrEmpty (iface.backingRef or null)) // {
              lane = lane // { inherit tableId; } // {
                # null = no exit for that family: the renderer must not build a
                # rule for it (FS-540-045 family cardinality).
                policyRoutingFamilyTable = familyTableIds;
              };
            };
          };
    in
    builtins.mapAttrs
      (ifName: iface:
        let
          bound = laneWithTableId ifName (iface // { policyRoutingAllocation = allocations.${ifName}; });
          lane = attrsOrEmpty ((attrsOrEmpty (bound.backingRef or null)).lane or null);
        in
        if
          (iface.sourceKind or null) != "tenant"
          || !(builtins.isInt (lane.tableId or null))
        then
          bound
        else
          bound
          // {
            policyRoutingAllocation =
              (attrsOrEmpty (bound.policyRoutingAllocation or null)) // { tableId = lane.tableId; };
          })
      interfaces;

  addPolicyRoutingAllocationsToTarget =
    target:
    let
      effective = attrsOrEmpty (target.effectiveRuntimeRealization or null);
      interfaces = attrsOrEmpty (effective.interfaces or null);
      allocations = indexedInterfaceAllocations target interfaces;
      # FS-315: the target-originated selection. A
      # lookup the runtime target originates itself -- a hop-generated ICMP
      # error, which carries no ingress selector -- must select a context table
      # from modeled selection instead of an ambient fallback table. The owner
      # context table is the table of the target's highest-ranked context
      # interface (the same ordering that assigns the policy-routing slots);
      # the selection priority is the lowest of the target's rule space so it
      # never shadows an ingress-scoped selector.
      ownerInterfaceNames = builtins.attrNames interfaces;
      ownerInterface =
        if ownerInterfaceNames == [ ] then
          null
        else
          builtins.head (
            builtins.sort
              (
                left: right:
                  let
                    leftRank = interfacePolicyRoutingRank target interfaces.${left};
                    rightRank = interfacePolicyRoutingRank target interfaces.${right};
                  in
                  if leftRank == rightRank then
                    (interfaceRuntimeName interfaces left) < (interfaceRuntimeName interfaces right)
                  else
                    leftRank < rightRank
              )
              ownerInterfaceNames
          );
      targetOriginatedSelection =
        if ownerInterface == null then
          null
        else
          {
            source = "control-plane-model";
            ownerInterface = ownerInterface;
            tableId = (allocations.${ownerInterface}).tableId;
            # FS-315: a target-originated lookup must
            # first consult the connected/local routes (the target's own on-link
            # peer addresses), and only fall through to the owner context table
            # for prefixes main has no route for. Emitting a bare `lookup
            # <context>` would shadow a connected /31 peer route and the target
            # could not reach its own neighbour. Two ordered selections are
            # modeled: a `main` fallthrough selection, then the context table.
            mainSelectionPriority = 20000;
            selectionPriority = 20001;
          };
    in
    if interfaces == { } then
      target
    else
      target
      // {
        effectiveRuntimeRealization =
          effective
          // {
            interfaces = addPolicyRoutingAllocations target interfaces;
          }
          // lib.optionalAttrs (targetOriginatedSelection != null) {
            inherit targetOriginatedSelection;
          };
      };

  interfaceRouteSource =
    ifName: iface:
    if (iface.upstream or null) != null then
      toString iface.upstream
    else if (iface.uplink or null) != null then
      toString iface.uplink
    else if (iface.name or null) != null then
      toString iface.name
    else if (iface.interface or null) != null then
      toString iface.interface
    else
      toString ifName;

  normalizeRuntimeLearnedIntent =
    family: ifName: iface: route:
    if !builtins.isAttrs route then
      route
    else
      let
        intent = attrsOrEmpty (route.intent or null);
        sourcePeerOrProvider = interfaceRouteSource ifName iface;
      in
      if (intent.kind or null) != "uplink-learned-reachability" then
        route
      else
        route
        // {
          intent = intent // {
            kind = "uplink-learned-reachability";
            source = intent.source or "explicit-uplink";
            routeSource = intent.routeSource or (intent.source or "explicit-uplink");
            sourcePeerOrProvider = intent.sourcePeerOrProvider or sourcePeerOrProvider;
            routePurpose = classifyRoutePurpose family route intent;
            maximumScope = intent.maximumScope or "provider";
            rejectionBehavior = intent.rejectionBehavior or "reject";
            routeAvailabilityOnly =
              if intent ? routeAvailabilityOnly then intent.routeAvailabilityOnly else true;
            policyAuthority =
              if intent ? policyAuthority then intent.policyAuthority else false;
          };
        };

  normalizeRuntimeTargetRoutesWith =
    { postInitialComplementsOnly ? false, globalAddr4Access ? { } }:
    target:
    let
      effective = attrsOrEmpty (target.effectiveRuntimeRealization or null);
      interfaces = attrsOrEmpty (effective.interfaces or null);
      targetRole = target.role or "";
      runtimeOriginPrefixes = runtimeOriginPrefixesFromTarget target;
      classifyTargetRoute = classifyRoute { inherit overlayNames runtimeExitNodes targetRole; };
      classifiedInterfaces =
        if postInitialComplementsOnly then
          interfaces
        else
          builtins.mapAttrs
            (
              ifName: iface:
                let
                  routes = attrsOrEmpty (iface.routes or null);
                  dropWrongRuntimeOriginRoute = isRuntimeOriginSourceRouteOnPolicyUplink targetRole runtimeOriginPrefixes iface;
                  ipv4 = uniqueRoutes 4 (uniqueKernelDefaults 4 (
                    dropDuplicateUnlanedDefaults 4 (
                      builtins.filter (route: route != null) (
                        builtins.map (route: normalizeRuntimeLearnedIntent 4 ifName iface (classifyTargetRoute 4 route)) (
                          builtins.filter (route: !dropWrongRuntimeOriginRoute route) (listOrEmpty (routes.ipv4 or null))
                        )
                      )
                    )
                  ));
                  ipv6 = uniqueRoutes 6 (uniqueKernelDefaults 6 (
                    dropDuplicateUnlanedDefaults 6 (
                      builtins.filter (route: route != null) (
                        builtins.map (route: normalizeRuntimeLearnedIntent 6 ifName iface (classifyTargetRoute 6 route)) (
                          builtins.filter (route: !dropWrongRuntimeOriginRoute route) (listOrEmpty (routes.ipv6 or null))
                        )
                      )
                    )
                  ));
                in
                if ipv4 == [ ] && ipv6 == [ ] then
                  iface
                else
                  iface
                  // {
                    routes = routes // {
                      ipv4 = uniqueRoutes 4 ipv4;
                      ipv6 = uniqueRoutes 6 ipv6;
                    };
                  }
            )
            interfaces;
      # FS-540: ON AN UPSTREAM SELECTOR THE LANE'S
      # DEFAULT ARRIVES VIA THE CORE-SIDE COMPLEMENT, SO IT MUST COUNT AS ONE.
      #
      # `policyTableComplements` copies an internal-reachability route into the
      # default that shares its lane (`matching` filters on `lane.access`). The
      # defaults it looks at came from `classifiedInterfaces`, which is this
      # target's own interface list -- and on an upstream selector an exit lane
      # carries no default of its own by design (4d8ac48: pointing it at its own
      # peer would route back to the policy node). Its default lives on the core
      # interface it came from, attached further down by
      # `upstreamSelectorPolicyDefaultComplements`.
      #
      # Measured on the lab-sigma example (s-router-overlay-dns-lane-policy),
      # site-a: the lane for the streaming access and its isp-a uplink had 0
  # defaults on
      # the selector while its policy counterpart 10.10.0.50/31 had 1, so the
      # lane's table never received the streaming default and
      # `FS-540` reported "site-a policy uplink lanes
      # must carry IPv4 and IPv6 defaults". Every other lane either already had
      # a default of its own or a sibling that supplied one, which is why only
      # the streaming lane was red.
      #
      # Nothing is invented: the complements are the same records
      # `upstreamSelectorPolicyDefaultComplements` produces, carrying their own
      # modeled lane, and they are only consulted to recognise a lane default.
      policyDefaultsFor =
        family:
        let
          own = policyDefaultRoutes { inherit isPolicyDefault; } family classifiedInterfaces;
          coreComplements = builtins.concatLists (
            builtins.map
              (iface: upstreamSelectorPolicyDefaultComplements family targetRole iface classifiedInterfaces)
              (builtins.attrValues classifiedInterfaces)
          );
        in
        if builtins.hasAttr targetRole rolesWithPolicyDefaults then
          if targetRole == "upstream-selector" then
            own ++ builtins.filter (route: isPolicyDefault family route) coreComplements
          else
            own
        else
          [ ];
      policyDefaults4 = policyDefaultsFor 4;
      policyDefaults6 = policyDefaultsFor 6;
      normalizedInterfaces = builtins.mapAttrs
        (
          _ifName: iface:
            let
              routes = attrsOrEmpty (iface.routes or null);
              ipv4 = listOrEmpty (routes.ipv4 or null);
              ipv6 = listOrEmpty (routes.ipv6 or null);
              base4 =
                ipv4
                ++ runtimeOriginReturnRoutes 4 target iface ipv4
                ++ upstreamSelectorPolicyDefaultComplements 4 targetRole iface classifiedInterfaces
                ++ upstreamSelectorCorePolicyComplements 4 targetRole iface classifiedInterfaces;
              base6 =
                ipv6
                ++ runtimeOriginReturnRoutes 6 target iface ipv6
                ++ upstreamSelectorPolicyDefaultComplements 6 targetRole iface classifiedInterfaces
                ++ upstreamSelectorCorePolicyComplements 6 targetRole iface classifiedInterfaces;
              dropWrongRuntimeOriginComplement =
                isRuntimeOriginSourcePolicyComplementOnPolicyUplink targetRole runtimeOriginPrefixes iface;
              complementBase4 = complementSourceRoutes postInitialComplementsOnly base4;
              complementBase6 = complementSourceRoutes postInitialComplementsOnly base6;
              ifaceLane = (attrsOrEmpty (iface.backingRef or null)).lane or null;
              ifaceAccess = (attrsOrEmpty ifaceLane).access or null;
              # Filter: remove source routes whose dst belongs to a different access.
              # Uses global addr4->access map to determine which access owns each dst.
              ownLaneComplementBase4 = builtins.filter
                (route:
                  let
                    dst = route.dst or "";
                    dstAccess = globalAddr4Access.${dst} or null;
                  in
                  dstAccess == null || dstAccess == ifaceAccess)
                complementBase4;
              ownLaneComplementBase6 = complementBase6;
              taggedComplementBase4 =
                if ifaceLane != null then
                  builtins.map (route: route // { lane = ifaceLane; }) ownLaneComplementBase4
                else
                  ownLaneComplementBase4;
              taggedComplementBase6 =
                if ifaceLane != null then
                  builtins.map (route: route // { lane = ifaceLane; }) complementBase6
                else
                  complementBase6;
              augmented4 = builtins.filter (route: !dropWrongRuntimeOriginComplement route) (
                base4 ++ policyTableComplements 4 policyDefaults4 taggedComplementBase4
              );
              augmented6 = builtins.filter (route: !dropWrongRuntimeOriginComplement route) (
                base6 ++ policyTableComplements 6 policyDefaults6 taggedComplementBase6
              );
            in
            iface
            // {
              routes = routes // {
                ipv4 = uniqueRoutes 4 augmented4;
                ipv6 = uniqueRoutes 6 augmented6;
              };
            }
        )
        classifiedInterfaces;
    in
    if interfaces == { } then
      target
    else if postInitialComplementsOnly then
      target
      // {
        effectiveRuntimeRealization = effective // {
          interfaces = addPolicyRoutingAllocations target (
            projectLaneDefaults target (appendPostInitialComplements target interfaces)
          );
        };
      }
    else
      target
      // {
        effectiveRuntimeRealization = effective // {
          interfaces = addPolicyRoutingAllocations target normalizedInterfaces;
        };
      };

  # FS-315 / FS-540-045: THE SELECTOR LANE TABLE CARRIES THE LANE'S DEFAULT, BOTH
  # FAMILIES.
  #
  # The egress complement is attached to the interface that owns its gateway (the
  # core interface) and the lane table is filled from it. That projection only
  # copied internal-reachability records, so a single-exit access whose default
  # sat on the core interface had a lane table with no default at all, while a
  # multi-exit access got one. Measured on the lab-sigma example: the
  # `s-router-access-streaming` lane had 0 defaults on the upstream selector
  # (policy 1, peer 0) while admin/client/client2/mgmt each had 2-3.
  #
  # This runs in the POST-complement pass, where the core-side records exist. The
  # copy carries the lane's own access/uplink and next hop; only reason and source
  # are relabelled, which is what marks it a policy-table entry. A family is only
  # added when that family has no default on the lane, so no lane gains a second
  # record for one authority (FS-315). IPv4 and IPv6 are handled separately
  # because a lane can have one without the other.
  projectLaneDefaults =
    target: interfaces:
    let
      ifaces = attrsOrEmpty interfaces;
      routesOf = family: iface: listOrEmpty ((attrsOrEmpty (iface.routes or null))."ipv${toString family}" or null);
      laneOfIface = iface: attrsOrEmpty ((attrsOrEmpty (iface.backingRef or null)).lane or null);
      accessOf = iface: (laneOfIface iface).access or null;
      # "already present" means already marked as a policy-table entry: a lane may
      # legitimately carry the compiler's default as well, and this pass exists to
      # add the policy-table view of it, not to replace it.
      hasMarkedDefault = family: iface:
        builtins.any
          (r:
            builtins.isAttrs r
            && (r.dst or null) == defaultDst family
            && ((attrsOrEmpty (r.intent or null)).source or null) == "policy-default-lane")
          (routesOf family iface);
      uplinkOf = iface: (laneOfIface iface).uplink or null;
      # A donor is a modelled default that belongs to this lane: either it already
      # names the lane's access, or it is unlaned and sits on an interface that
      # carries the lane's uplink (the same attribution the complement pass uses).
      donorBelongs =
        family: iface: r:
        builtins.isAttrs r
        && (r.dst or null) == defaultDst family
        && (r.policyOnly or false) == true
        && (
          ((attrsOrEmpty (r.lane or null)).access or null) == accessOf iface
          || (
            ((attrsOrEmpty (r.lane or null)).access or null) == null
            && uplinkOf iface != null
          )
        );
      donorsFor =
        family: iface:
        builtins.filter (r: donorBelongs family iface r)
          (builtins.concatMap (routesOf family) (builtins.attrValues ifaces));
      addFamily =
        family: iface:
        let
          donors = donorsFor family iface;
        in
        if hasMarkedDefault family iface || donors == [ ] then
          iface
        else
          let
            donor = builtins.head donors;
            routes = attrsOrEmpty (iface.routes or null);
            extra = donor
              // {
                lane = laneOfIface iface;
                policyOnly = true;
                reason = "policy-table-default-reachability";
                intent = (attrsOrEmpty (donor.intent or null)) // {
                  policyTableDefaultComplement = true;
                  source = "policy-default-lane";
                };
              };
          in
          iface // { routes = routes // { "ipv${toString family}" = listOrEmpty (routes."ipv${toString family}" or null) ++ [ extra ]; }; };
    in
    if (target.role or "") != "upstream-selector" then
      ifaces
    else
      builtins.mapAttrs
        (ifName: iface:
          let
            lane = laneOfIface iface;
          in
          if (lane.kind or null) != "access-uplink" || (lane.access or null) == null then
            iface
          else
            addFamily 6 (addFamily 4 iface))
        ifaces;

  # A LANE DEFAULT MUST EXIST IN EVERY TABLE THE LANE OWNS, ON THE DEVICE THAT OWNS
  # THE GATEWAY.
  #
  # The access-clients lane holds the access-edge p2p (table 1002) and the tenant
  # bridge (table 1001); the rendered ip rules select per interface
  # (`from 10.2.30.0/24 iif access-clients lookup 1001`), so the tenant table must
  # carry the default or the client gets "Network is unreachable" (measured: 100%
  # loss, dns NO-RESOLUTION, https 000, no IPv6 default -- while tang works).
  #
  # The copy cannot sit on the tenant bridge: its gateway is not that interface
  # peer, and the renderer correctly refuses it. It belongs on the gateway device
  # with the tenant table stamped on the record -- the canonical projection reads
  # that `tableId`.
  projectLaneDefaultsAcrossTables =
    target: interfaces:
    let
      ifaces = attrsOrEmpty interfaces;
      laneOf = iface: attrsOrEmpty ((attrsOrEmpty (iface.backingRef or null)).lane or null);
      allocOf =
        iface:
        let
          alloc = attrsOrEmpty (iface.policyRoutingAllocation or null);
        in
        if builtins.isInt (alloc.tableId or null) then alloc.tableId else null;
      routesOf =
        family: iface:
        listOrEmpty ((attrsOrEmpty (iface.routes or null))."ipv${toString family}" or null);
      isDefault = r: builtins.isAttrs r && builtins.elem (r.dst or null) [ (defaultDst 4) (defaultDst 6) ];
      alreadyStamped =
        family: tableId: iface:
        builtins.any
          (r: isDefault r && (r.tableId or null) == tableId)
          (routesOf family iface);
      addFor =
        family: ifName: iface:
        let
          lane = laneOf iface;
          myAccess = lane.access or null;
          myAlloc = allocOf iface;
          donors = builtins.filter isDefault (routesOf family iface);
          peers = builtins.filter
            (n:
              n != ifName
              && builtins.isAttrs (ifaces.${n} or null)
              && ((laneOf ifaces.${n}).access or null) == myAccess
              && allocOf ifaces.${n} != null
              && allocOf ifaces.${n} != myAlloc
              # EVERY TABLE THE LANE OWNS AND A RULE SELECTS NEEDS THE
              # OCCURRENCE: the tenant bridge, and the access-edge p2p that
              # carries the same lane into the selector.
              # FS-315 requires "one occurrence for
              # every authorized relation
              # and no occurrence for an unassigned or sibling lane" and permits
              # "the same destination in different tables only when each
              # occurrence has an explicit owner, relation, and lane" -- which is
              # exactly what the copy carries below.
              #
              # Measured on the FS-540 row before this covered access-edge:
              # lane 'access-dns' had its only default on the access-edge table
              # (1002) while the access-edge interface on the downstream selector
              # publishes table 1001 and the tenant bridge publishes 1001 on the
              # access node; both rules selected a table with no default, which
              # is the "client gets Network is unreachable" failure this
              # projection exists for.
              #
              # access-uplink tables stay excluded: FS-540-045 rejects a second
              # default there ("access-mgmt transit default routes must be
              # deduplicated").
              && builtins.elem ((laneOf ifaces.${n}).kind or null) [ "tenant" "access-edge" ])
            (builtins.attrNames ifaces);
          copies = builtins.concatMap
            (n:
              let
                tableId = allocOf ifaces.${n};
              in
              if alreadyStamped family tableId iface then
                [ ]
              else
                builtins.map
                  (donor:
                    donor
                    // {
                      tableId = tableId;
                      lane = attrsOrEmpty ((laneOf ifaces.${n}) // { });
                      policyOnly = true;
                      reason = "policy-table-default-reachability";
                      intent = (attrsOrEmpty (donor.intent or null)) // {
                        policyTableDefaultComplement = true;
                        source = "policy-default-lane";
                      };
                    })
                  donors)
            peers;
          routes = attrsOrEmpty (iface.routes or null);
        in
        if myAccess == null || myAlloc == null || copies == [ ] then
          iface
        else
          iface
          // {
            routes = routes // {
              "ipv${toString family}" = listOrEmpty (routes."ipv${toString family}" or null) ++ copies;
            };
          };
    in
    builtins.mapAttrs (ifName: iface: addFor 6 ifName (addFor 4 ifName iface)) ifaces;

  normalizeRuntimeTargetRoutes =
    normalizeRuntimeTargetRoutesWith { };

  normalizeRuntimeTargetRoutesAfterPolicyComplements =
    normalizeRuntimeTargetRoutesWith { postInitialComplementsOnly = true; };

  # FS-315 / FS-310: A route's carrier is the interface that owns its next hop.
  #
  # The policy ingress default complement and the selector combined-ECMP member
  # defaults are modeled against the *logical* lane, but their gateway addresses
  # are the peers of the egress p2p interfaces. Emitting them on the ingress /
  # policy-facing interface made systemd-networkd reject them (gateway not in
  # that link's subnet), so the ingress table and the ECMP tables stayed empty.
  # Move each route to the modeled p2p interface whose peer address equals its
  # gateway, preserving the route's own table occurrence (its original interface
  # allocation) so policy tables and combined ECMP tables still receive it.
  relocateRoutesToGatewayOwner =
    target:
    let
      ipam = import ../../ipam.nix { inherit lib; };
      effective = attrsOrEmpty (target.effectiveRuntimeRealization or null);
      interfaces = attrsOrEmpty (effective.interfaces or null);
      ifaceNames = builtins.attrNames interfaces;

      peerAddress =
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

      peerGroups = builtins.foldl'
        (
          acc: ifName:
          let
            iface = attrsOrEmpty interfaces.${ifName};
            addrs =
              (if builtins.isList (iface.addresses or null) then iface.addresses else [ ])
              ++ lib.optional
                (builtins.isString (iface.addr4 or null) && iface.addr4 != "")
                iface.addr4
              ++ lib.optional
                (builtins.isString (iface.addr6 or null) && iface.addr6 != "")
                iface.addr6
              ++ lib.optional
                (
                  builtins.isAttrs (iface.ipv4 or null)
                  && builtins.isString (iface.ipv4.address or null)
                  && iface.ipv4.address != ""
                )
                iface.ipv4.address
              ++ lib.optional
                (
                  builtins.isAttrs (iface.ipv6 or null)
                  && builtins.isString (iface.ipv6.address or null)
                  && iface.ipv6.address != ""
                )
                iface.ipv6.address;
            peersFor = inner: family: cidr:
              let
                peer = peerAddress family cidr;
              in
              if peer == null then
                inner
              else
                inner // { ${peer} = (inner.${peer} or [ ]) ++ [ ifName ]; };
          in
          builtins.foldl'
            (
              inner: addr:
              if !(builtins.isString addr) then
                inner
              else if lib.hasInfix ":" addr then
                peersFor inner 6 addr
              else
                peersFor inner 4 addr
            )
            acc
            addrs
        )
        { }
        ifaceNames;

      peerOwner = builtins.listToAttrs (
        map
          (peer:
            let owners = lib.unique peerGroups.${peer}; in
            {
              name = peer;
              value = if builtins.length owners == 1 then builtins.head owners else null;
            })
          (builtins.attrNames peerGroups)
      );

      gatewayOf =
        route:
        if builtins.isString (route.via4 or null) && route.via4 != "" then
          route.via4
        else if builtins.isString (route.via6 or null) && route.via6 != "" then
          route.via6
        else if builtins.isString (route.Gateway or null) && route.Gateway != "" then
          route.Gateway
        else
          null;

      entries = builtins.concatMap (
        ifName:
        let
          iface = attrsOrEmpty interfaces.${ifName};
          routes = attrsOrEmpty (iface.routes or null);
          allocTable = (attrsOrEmpty (iface.policyRoutingAllocation or null)).tableId or null;
          familyEntries = family:
            let
              field = "ipv${toString family}";
              routeList = listOrEmpty (routes.${field} or null);
            in
            map (
              route:
              let
                gateway = gatewayOf route;
                owner =
                  if builtins.isString gateway && builtins.hasAttr gateway peerOwner then
                    peerOwner.${gateway}
                  else
                    null;
                destIf = if owner != null && owner != ifName then owner else ifName;
                moved =
                  route
                  // lib.optionalAttrs
                    (
                      destIf != ifName
                      && !(builtins.isInt (route.tableId or null))
                      && builtins.isInt allocTable
                    )
                    { tableId = allocTable; };
              in
              {
                inherit ifName destIf family;
                route = moved;
              }
            ) routeList;
        in
        familyEntries 4 ++ familyEntries 6
      ) ifaceNames;

      updatedInterfaces = builtins.mapAttrs (
        ifName: iface:
        let
          routes = attrsOrEmpty (iface.routes or null);
          rewriteFamily = family:
            let
              field = "ipv${toString family}";
              routed = map (entry: entry.route) (
                builtins.filter (entry: entry.family == family && entry.destIf == ifName) entries
              );
            in
            uniqueRoutes family routed;
        in
        iface
        // {
          routes = routes // {
            ipv4 = rewriteFamily 4;
            ipv6 = rewriteFamily 6;
          };
        }
      ) interfaces;
    in
    if interfaces == { } then
      target
    else
      target
      // {
        effectiveRuntimeRealization = effective // {
          interfaces = updatedInterfaces;
        };
      };
in
{
  inherit
    addPolicyRoutingAllocationsToTarget
    classifyRoutePurpose
    normalizeRuntimeTargetRoutes
    normalizeRuntimeTargetRoutesAfterPolicyComplements
    normalizeRuntimeTargetRoutesWith
    relocateRoutesToGatewayOwner
    routePurposeVocabulary
    uniqueRoutes
    ;
}
