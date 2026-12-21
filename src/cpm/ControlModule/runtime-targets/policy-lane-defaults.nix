# FS-540 / FS-315: the policy point realizes the
# scope's selected exit in its own policy table.
#
# The forwarding model emits the access-selected default on the upstream
# selector side of each access-uplink lane. The policy point, where the
# selection becomes a routing table (FS-315: "Every route shall belong to an
# explicit context table selected by modeled scope or lane"), must carry that
# same default on its own end of the same modeled lane, or an accepted forward
# flow steered into the policy table has no exit.
#
# The default prefix and the on-link next hop are both modeled facts: the
# prefix is the peer lane's default and the next hop is the peer address of the
# same modeled p2p link (`link::...` identity shared by both ends). Nothing is
# inferred from names or ordering, and no default is created for a lane whose
# peer does not carry one.
{ lib
, common
, ipam
, accessBehaviors ? { }
,
}:
runtimeTargets:
let
  inherit (common) attrsOrEmpty listOrEmpty;

  defaultDst = family: if family == 4 then "0.0.0.0/0" else "::/0";

  laneKind = iface: (attrsOrEmpty ((attrsOrEmpty (iface.backingRef or null)).lane or null)).kind or "";

  laneOf = iface: attrsOrEmpty ((attrsOrEmpty (iface.backingRef or null)).lane or null);

  linkId =
    iface:
    let
      id = (attrsOrEmpty (iface.backingRef or null)).id or null;
    in
    if builtins.isString id && id != "" then id else null;

  routesOf = family: iface: listOrEmpty ((attrsOrEmpty (iface.routes or null))."ipv${builtins.toString family}" or null);

  hasDefault = family: iface: builtins.any (route: builtins.isAttrs route && (route.dst or null) == defaultDst family) (routesOf family iface);

  # Peer address of a modeled p2p link (/31 IPv4, /127 IPv6).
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

  # All interfaces of all targets keyed by their modeled link identity.
  interfacesByLink = builtins.foldl'
    (acc: targetName:
      builtins.foldl'
        (inner: ifName:
          let
            iface = runtimeTargets.${targetName}.effectiveRuntimeRealization.interfaces.${ifName};
            id = linkId iface;
          in
          if id == null || targetName == null then
            inner
          else if builtins.hasAttr id inner then
            inner // { ${id} = inner.${id} ++ [{ inherit targetName iface; }]; }
          else
            inner // { ${id} = [{ inherit targetName iface; }]; })
        acc
        (builtins.attrNames runtimeTargets.${targetName}.effectiveRuntimeRealization.interfaces))
    { }
    (builtins.attrNames runtimeTargets);

  peerDefaultsFor =
    family: targetName: iface:
    let
      id = linkId iface;
    in
    if id == null then
      [ ]
    else
      builtins.filter
        (entry: entry.targetName != targetName && hasDefault family entry.iface)
        (interfacesByLink.${id} or [ ]);

  defaultRouteFor =
    family: targetName: iface:
    let
      peerField = if family == 4 then "addr4" else "addr6";
      viaField = if family == 4 then "via4" else "via6";
      via = peerAddress family (iface.${peerField} or null);
    in
    if hasDefault family iface || via == null then
      null
    else if peerDefaultsFor family targetName iface == [ ] then
      null
    else
      {
        dst = defaultDst family;
        inherit family;
        proto = "internal";
        intent = {
          kind = "default-reachability";
          policyTableComplement = true;
          source = "policy-lane-default";
        };
        lane = laneOf iface;
        policyOnly = true;
        reason = "policy-table-default-reachability";
        ${viaField} = via;
      };

  # A policy lane may only carry the exit default when the modeled
  # runtime-origin source-routing contract for that lane exists: the lane then
  # routes loopback-sourced overlay bootstrap traffic by source instead of by
  # a broad default (FS-550 / FS-540 SMS-040). A lane with a peer default but
  # no source relation is not complemented, so the control plane neither
  # invents an exit nor creates an unsourced broad default.
  hasRuntimeSourceRule =
    target: iface:
    let
      runtimeIfName = iface.runtimeIfName or null;
      rules = listOrEmpty ((attrsOrEmpty (target.forwardingIntent or null)).rules or null);
    in
    runtimeIfName != null
    && builtins.any
      (
        rule:
        builtins.isAttrs rule
        && (rule.action or null) == "accept"
        && (rule.toInterface or null) == runtimeIfName
        && lib.hasPrefix "runtime-origin" (toString (rule.relationId or ""))
      )
      rules;

  # FS-315 / FS-540-045: THE COMPLEMENT POINTS UPSTREAM, SO IT IS SKIPPED ON THE NODE
  # WHERE THAT LANE FACES DOWNSTREAM.
  #
  # `defaultRouteFor` uses the peer address of the lane it is attached to. On a POLICY
  # node that peer is upstream (the selector) and the route is right. On an
  # UPSTREAM-SELECTOR the same `access-uplink` lane faces the policy node, so the peer is
  # the way back: the selector returned the tenant's packets to the policy node that had
  # just forwarded them, and they never reached the core. Measured on the neon HAT:
  #
  #   policy            # ip route get 1.1.1.1 from 10.3.30.100 iif down-clients
  #   1.1.1.1 ... via 10.10.0.49 dev up-clients table 1012          -> selector
  #   upstream-selector # ip route get 1.1.1.1 from 10.3.30.100 iif policy-clients
  #   1.1.1.1 ... via 10.10.0.48 dev policy-clients table 1004      -> policy  (loop)
  #
  # tenant traceroute died at that hop and `tcpdump -i ppp0 icmp` on the core counted 0.
  #
  # The selector's lane table is instead populated by the egress-side complement that
  # `normalize-runtime-routes.nix` now attaches to the interface that owns its gateway
  # (network-control-plane-model 282e4a2). Whether a target is an upstream selector is a
  # published model fact (`networkBehavior`), not an inference from names.
  targetBehavior =
    targetName: attrsOrEmpty (runtimeTargets.${targetName}.networkBehavior or null);

  complementInterface =
    targetName: iface:
    if
      laneKind iface != "access-uplink"
      || !hasRuntimeSourceRule runtimeTargets.${targetName} iface
      || (targetBehavior targetName).isUpstreamSelector or false
    then
      iface
    else
      let
        extra = builtins.filter (route: route != null) [
          (defaultRouteFor 4 targetName iface)
          (defaultRouteFor 6 targetName iface)
        ];
      in
      if extra == [ ] then
        iface
      else
        let
          routes = attrsOrEmpty (iface.routes or null);
        in
        iface
        // {
          routes = routes // {
            ipv4 = listOrEmpty (routes.ipv4 or null) ++ builtins.filter (route: route.family == 4) extra;
            ipv6 = listOrEmpty (routes.ipv6 or null) ++ builtins.filter (route: route.family == 6) extra;
          };
        };

  complementTarget =
    targetName: target:
    let
      effective = attrsOrEmpty (target.effectiveRuntimeRealization or null);
      interfaces = attrsOrEmpty (effective.interfaces or null);
    in
    target
    // {
      effectiveRuntimeRealization = effective // {
        interfaces = builtins.mapAttrs (_ifName: iface: complementInterface targetName iface) interfaces;
      };
    };

  # FS-550: the modeled runtime-origin source prefixes are resolver/loopback
  # identities. They are collected across the site so a policy exit lane can
  # never carry an ambient (lane-less) main-table route to one of them, even
  # when the lane has no source-routed default of its own.
  runtimeOriginPrefixes = lib.unique (
    builtins.concatLists (
      builtins.map
        (
          targetName:
          builtins.concatLists (
            builtins.map
              (
                rule:
                builtins.map (source: source.prefix or null) (
                  listOrEmpty (rule.sourcePrefixes or null)
                )
              )
              (
                builtins.filter
                  (
                    rule:
                    builtins.isAttrs rule
                    && lib.hasPrefix "runtime-origin" (toString (rule.relationId or ""))
                  )
                  (listOrEmpty ((attrsOrEmpty (runtimeTargets.${targetName}.forwardingIntent or null)).rules or null))
              )
          )
        )
        (builtins.attrNames runtimeTargets)
    )
  );

  isLaneLessOriginHostRoute =
    targetName: iface: route:
    (runtimeTargets.${targetName}.role or "") == "policy"
    && laneKind iface == "access-uplink"
    && ((attrsOrEmpty (route.lane or null)).access or "") == ""
    && ((attrsOrEmpty (route.intent or null)).kind or null) == "internal-reachability"
    && builtins.elem (route.dst or null) runtimeOriginPrefixes;

  dropOriginMainRoutes =
    targetName: iface:
    let
      routes = attrsOrEmpty (iface.routes or null);
      keep = family: builtins.filter (route: !isLaneLessOriginHostRoute targetName iface route) (listOrEmpty (routes.${family} or null));
    in
    iface
    // {
      routes = routes // {
        ipv4 = keep "ipv4";
        ipv6 = keep "ipv6";
      };
    };

  # FS-315: an accepted forward flow is steered by the ingress lane's policy
  # table, so that table must resolve the exit it selects. For every modeled
  # accept rule (fromInterface -> toInterface), copy the egress lane's
  # policy-only default into the ingress interface's routes, tagged with the
  # ingress lane, so the renderer installs it in that interface's table. The
  # rule and the default are both modeled; only their pairing is materialized.
  interfaceByRuntime =
    interfaces:
    builtins.listToAttrs (
      builtins.map
        (ifName: {
          name = interfaces.${ifName}.runtimeIfName or ifName;
          value = ifName;
        })
        (builtins.attrNames interfaces)
    );

  ingressDefaultsFor =
    targets: targetName:
    let
      target = targets.${targetName};
      effective = attrsOrEmpty (target.effectiveRuntimeRealization or null);
      interfaces = attrsOrEmpty (effective.interfaces or null);
      byRuntime = interfaceByRuntime interfaces;
      rules = listOrEmpty ((attrsOrEmpty (target.forwardingIntent or null)).rules or null);
      defaultRouteOn =
        family: iface:
        let
          viaField = if family == 4 then "via4" else "via6";
          candidates = builtins.filter
            (route: builtins.isAttrs route && (route.dst or null) == defaultDst family && (route.${viaField} or null) != null)
            (routesOf family iface);
        in
        if candidates == [ ] then null else builtins.head candidates;
      ingressDefault =
        family: rule:
        let
          fromName = rule.fromInterface or null;
          toName = rule.toInterface or null;
        in
        if
          !(builtins.isString fromName)
          || !(builtins.isString toName)
          || !(builtins.hasAttr fromName byRuntime)
          || !(builtins.hasAttr toName byRuntime)
          || (rule.action or null) != "accept"
          || (rule.hook or "forward") != "forward"
        then
          null
        else
          let
            fromIface = interfaces.${byRuntime.${fromName}};
            toIface = interfaces.${byRuntime.${toName}};
            base = defaultRouteOn family toIface;
            existing = defaultRouteOn family fromIface;
          in
          if base == null || existing != null then
            null
          else
            base
            // {
              inherit family;
              lane = laneOf fromIface;
              policyOnly = true;
              reason = "policy-table-default-reachability";
              intent = (attrsOrEmpty (base.intent or null)) // {
                policyTableComplement = true;
                source = "policy-ingress-default";
              };
            };
      extraFor =
        ifName:
        let
          iface = interfaces.${ifName};
          # Ingress copies belong to the downstream access lane only; an
          # access-uplink lane is an exit surface and its default is the
          # egress-lane complement (FS-315/FS-550), never an ingress copy.
          isAccessLane = laneKind iface == "access";
          accessName = (laneOf iface).access or "";
          accessNodeBehaviors =
            if builtins.isString accessName && builtins.hasAttr accessName accessBehaviors then
              accessBehaviors.${accessName}
            else
              [ ];
          ecmpAuthority =
            if builtins.elem "equal-cost-multipath" accessNodeBehaviors && accessName != "" then
              "${accessName}-default"
            else
              null;
          # AN INGRESS COPY BELONGS TO THE INTERFACE THE FLOW ENTERS ON.
          #
          # `rules` is the target's whole accept set. Iterating it for every
          # interface gave each access lane a copy of every other lane's ingress
          # default, each carrying the sibling lane's own access/table:
          #
          #   measured 2026-12-04 with compileAndBuild on the cobalt model,
          #   policy's access-clients interface, defaults on 0.0.0.0/0:
          #     via 10.1.0.45 lane access-clients-vpn table 1001
          #     via 10.1.0.47 lane access-clients-vpn table 1001
          #     via 10.1.0.49 lane access-iot         table 1002
          #     ... (8 defaults in total)
          #   and only the two carrying `access-clients` (via 10.1.0.43 and
          #   10.1.0.41) can be installed in the lane's own table 1004. The
          #   renderer installs a default on the device its gateway names, so
          #   the six sibling copies landed in the uplink tables and table 1004
          #   stayed without an exit default:
          #     `ip route get 1.1.1.1 from 10.2.30.100` -> Network is unreachable
          #     tenant https -> 000
          #
          # Only the rules whose `fromInterface` is this interface can install
          # a default here; the sibling lanes get their own copies on their own
          # ingress interfaces.
          ownRuntimeName = iface.runtimeIfName or ifName;
          ownRules = builtins.filter (rule: (rule.fromInterface or null) == ownRuntimeName) rules;
          entries = builtins.filter (route: route != null) (
            builtins.concatMap
              (rule: [
                (ingressDefault 4 rule)
                (ingressDefault 6 rule)
              ])
              ownRules
          );
        in
        if entries == [ ] || !isAccessLane then
          iface
        else
          let
            routes = attrsOrEmpty (iface.routes or null);
            routeKeyOf =
              route:
              "${builtins.toString (route.family or 0)}|${route.dst or ""}|${
                route.via4 or route.via6 or ""
              }|${(attrsOrEmpty (route.lane or null)).access or ""}";
            dedupe =
              routes:
              let
                folded = builtins.foldl'
                  (acc: route:
                    let
                      key = routeKeyOf route;
                    in
                    if builtins.hasAttr key acc.seen then acc else {
                      seen = acc.seen // { ${key} = true; };
                      values = acc.values ++ [ route ];
                    })
                  { seen = { }; values = [ ]; }
                  routes;
              in
              folded.values;
            markMultipath =
              routeList:
              if ecmpAuthority == null || builtins.length routeList < 2 then
                routeList
              else
                builtins.map (route: route // {
                  multipath = { authority = ecmpAuthority; };
                  reason = "policy-multipath-default-reachability";
                }) routeList;
            entries4 = markMultipath (dedupe (builtins.filter (route: (route.family or null) == 4) entries));
            entries6 = markMultipath (dedupe (builtins.filter (route: (route.family or null) == 6) entries));
          in
          iface
          // {
            routes = routes // {
              ipv4 = listOrEmpty (routes.ipv4 or null) ++ entries4;
              ipv6 = listOrEmpty (routes.ipv6 or null) ++ entries6;
            };
          };
    in
    builtins.mapAttrs (_ifName: iface: extraFor _ifName) interfaces;

  complementOrClean =
    targetName: iface:
    complementInterface targetName (dropOriginMainRoutes targetName iface);

  addIngressDefaults =
    targets: targetName: target:
    let
      effective = attrsOrEmpty (target.effectiveRuntimeRealization or null);
      interfaces = attrsOrEmpty (effective.interfaces or null);
      extras = ingressDefaultsFor targets targetName;
    in
    target
    // {
      effectiveRuntimeRealization = effective // {
        interfaces = builtins.mapAttrs (_ifName: iface: extras.${_ifName} or iface) interfaces;
      };
    };



  addFinalHygiene =
    targetName: target:
    let
      effective = attrsOrEmpty (target.effectiveRuntimeRealization or null);
      interfaces = attrsOrEmpty (effective.interfaces or null);
    in
    target
    // {
      effectiveRuntimeRealization = effective // {
        interfaces = builtins.mapAttrs (_ifName: iface: complementOrClean targetName iface) interfaces;
      };
    };

  # A LANE'S TABLE IS THE TABLE ITS OWN DEFAULT LANDS IN -- BUT ONLY WHEN THE
  # PUBLISHED ONE IS INCONSISTENT.
  #
  # `normalize-runtime-routes.nix` stamps `lane.tableId` before the complemented and
  # ingress defaults exist, so it can only guess. With two lanes that share an access
  # name -- an access lane and its uplink -- the guess folded them together and the
  # access lane announced the uplink's table while its own default landed in its own:
  #
  #   measured on network-labs' current-lab fixture (FS-380):
  #   p2p-downstream-selector-policy--access-client-edge, own allocation 1001, its
  #   own 0.0.0.0/0 in 1001, lane published tableId 1002 ->
  #   "publishes tableId 1002, but the modeled canonical routes for that lane install
  #   tables 1001" (FS-310), which stopped s-sigma's build.
  #
  # The rewrite is deliberately narrow: a lane is restamped only when the table it
  # publishes is not one its own interface installs anything into. Restamping every
  # lane changed tables the renderer was already happy with (a lane may legitimately
  # publish a table its own interface has no routes for, when the lane's defaults
  # live on a sibling interface).
  laneOwnTables =
    iface:
    let
      alloc = attrsOrEmpty (iface.policyRoutingAllocation or null);
      ownTable = if builtins.isInt (alloc.tableId or null) then alloc.tableId else null;
      ofRoute = route: if builtins.isInt (route.tableId or null) then route.tableId else ownTable;
    in
    lib.unique (builtins.filter (value: builtins.isInt value) (map ofRoute (routesOf 4 iface ++ routesOf 6 iface)));

  stampLaneTable =
    roleForTarget: targetInterfaces: iface:
    let
      lane = laneOf iface;
      alloc = attrsOrEmpty (iface.policyRoutingAllocation or null);
      ownTable = if builtins.isInt (alloc.tableId or null) then alloc.tableId else null;
      ownTables = laneOwnTables iface;
      publishedTableId = if builtins.isInt (lane.tableId or null) then lane.tableId else null;
      consistent =
        publishedTableId == null
        || ownTables == [ ]
        || builtins.elem publishedTableId ownTables;
      familyTable =
        family:
        if ownTable != null && hasDefault family iface then ownTable else null;
      hasAny = hasDefault 4 iface || hasDefault 6 iface;
      # A ROUTE'S TABLE IS ITS OWN `tableId`, OR THE LANE TABLE IT NAMES.
      #
      # `normalize-runtime-routes.nix` and the complement passes leave some
      # defaults with a null route-level tableId and the table on the route's
      # lane instead; the canonical projection uses the interface allocation
      # when the route does not state one. Reading only `route.tableId` would
      # declare a lane table empty when it is not.
      routeTableOf =
        route:
        if builtins.isInt (route.tableId or null) then
          route.tableId
        else if builtins.isInt ((attrsOrEmpty (route.lane or null)).tableId or null) then
          (attrsOrEmpty (route.lane or null)).tableId
        else
          null;
      # A ROUTE WITHOUT ITS OWN TABLE LANDS IN ITS INTERFACE'S ALLOCATION.
      #
      # `normalize-runtime-routes.nix` publishes the internet default of the
      # downstream selector as `0.0.0.0/0 via 10.1.255.3` with no route-level
      # `tableId` and no lane table on the route; the canonical projection
      # installs it into the interface allocation (1002 on p1). Reading only the
      # route's own table therefore declared the table empty, the guard below
      # stripped the lane table from BOTH interfaces of the access, and the
      # tenant's `from <prefix> iif p0 lookup 1001` rule pointed at a table with
      # no default:
      #
      #   FS-380: downstream-selector traffic entering
      #   from client-edge on p0 must select the same table that contains the p1
      #   internet default route
      #
      # Measured 2026-12-04 on 100.64.0.16 with the FS-380-...-050 lab selected:
      # p0 lane.tableId=null (alloc 1001), p1 lane.tableId=null (alloc 1002) and
      # p1 carrying `0.0.0.0/0 via 10.1.255.3` with tableId null.
      allTargetDefaults = builtins.concatMap (
        other:
        let
          alloc = (attrsOrEmpty (other.policyRoutingAllocation or null)).tableId or null;
          defaultsOf =
            family: defaultDst:
            builtins.filter (route: (route.dst or null) == defaultDst)
              (listOrEmpty ((attrsOrEmpty (other.routes or null))."ipv${toString family}" or null));
        in
        map (route: { inherit route alloc; }) (defaultsOf 4 "0.0.0.0/0" ++ defaultsOf 6 "::/0")
      ) (builtins.attrValues targetInterfaces);
      tableHasDefaultOnTarget =
        tableId:
        builtins.any (
          entry:
          let
            own = routeTableOf entry.route;
          in
          (if own == null then entry.alloc else own) == tableId
        ) allTargetDefaults;
      policyAccessLane = roleForTarget == "policy" && ((lane.kind or null) == "access");
      withLane = updated:
        iface
        // {
          backingRef = (attrsOrEmpty (iface.backingRef or null)) // { lane = lane // updated; };
        };
      # A LANE THAT LOSES ITS TABLE MUST ACTUALLY LOSE IT.
      #
      # `withLane` merges over the existing lane, so passing it a set built with
      # `removeAttrs` re-adds nothing: the left operand still carries `tableId`
      # and `policyRoutingFamilyTable`, and `a // b` cannot remove them from
      # `a`. Every "no-exit-default" branch below was therefore publishing a
      # table next to `policyRouting = "none"` -- measured 2026-12-04 on the
      # FS-380-...-050 lab: the policy uplink had both `policyRouting = "none"`
      # and `tableId = 1002`.
      withLaneReplacing = updated:
        iface
        // {
          backingRef = (attrsOrEmpty (iface.backingRef or null)) // { lane = updated; };
        };
      # AN ALLOCATION MAY NOT KEEP A TABLE THE LANE NO LONGER PUBLISHES.
      #
      # `normalize-runtime-routes.nix` copies the lane table onto the interface
      # allocation (a tenant surface selects the lane's exit table). When this
      # module then decides the lane has no exit at all, the allocation kept the
      # removed table while the lane said `policyRouting = "none"`:
      #
      #   FS-380, prod-like fixture, 2026-12-04:
      #   tenant allocation { tableId = 1002; tableRulePriority = 1001; } and
      #   lane 'access-vlan2' { policyRouting = "none"; } -- the tenant return
      #   table was 1002 (the p2p interface's slot) instead of its own 1001.
      #
      # The allocation's own slot is the table it was given before any lane
      # table was adopted; `tableRulePriority` is that slot by construction
      # (`policyRoutingAllocationFor` sets both to 1000 + slot). Removing the
      # lane table therefore restores it, so a rule built from the allocation and
      # the table the renderer installs into stay the same modelled fact.
      withOwnSlotTable =
        iface:
        let
          a = attrsOrEmpty (iface.policyRoutingAllocation or null);
          own = a.tableRulePriority or null;
        in
        if builtins.isInt own && (a.tableId or null) != own then
          iface // { policyRoutingAllocation = a // { tableId = own; }; }
        else
          iface;
    in
    # THE POLICY'S ACCESS LANE STATES ITS FAMILY TABLES WHERE ITS DEFAULTS EXIST.
    #
    # The ingress complement that installs the access lane's default is added earlier in
    # THIS module, while `normalize-runtime-routes.nix` stamps the lane's family tables
    # before any complement exists -- so that lane ended with
    # `policyRoutingFamilyTable = { 4 = null; 6 = null; }` and the renderer emitted no
    # tenant rule for it:
    #
    #   measured 2026-12-04 on the cobalt HAT, policy:
    #     `ip -4 rule | grep 10.2.30.0/24` -> only `iif ups-cli-vpn-ony`; the
    #     `iif down-clie` rule was gone and `ip route get 1.1.1.1 from 10.2.30.100`
    #     stayed unreachable.
    #   Filling them earlier (2c1f78c) failed the renderer gate instead ("publishes
    #   tableId ... but no modeled canonical route installs a default"), because at that
    #   point no default existed yet.
    #
    # Here the complement exists, so the family table can be stated with the same guard
    # the renderer applies.
    if lane == { } || ownTable == null then
      iface
    else if policyAccessLane then
      withLane {
        tableId = ownTable;
        policyRoutingFamilyTable = {
          "4" = familyTable 4;
          "6" = familyTable 6;
        };
      }
    # A LANE TABLE THE TARGET INSTALLS NO DEFAULT INTO IS NOT A POLICY SCOPE.
    #
    # This check runs before the `consistent` one because `laneOwnTables`
    # defaults a route without its own tableId to the interface allocation, so
    # "consistent" is trivially true for an interface whose lane table nothing
    # installs into. Measured on the lab fixture FS-380-...-050:
    #
    #   interface p2p-policy-upstream-selector--access-client-edge--uplink-isp
    #   lane tableId 1002; the target's only default routes carry 1001 (the
    #   access side) or no table at all -> the canonical bundle has nothing in
    #   1002, and FS-310 refused the render:
    #   "publishes tableId 1002, but the modeled canonical routes for that lane
    #   install tables 1001".
    #
    # The interface states `policyRouting = "none"` instead: it carries no
    # modelled policy-table exit, which is a fact, not a missing table to guess.
    else if !(tableHasDefaultOnTarget (lane.tableId or 0)) then
      withOwnSlotTable (
        withLaneReplacing (
          (builtins.removeAttrs lane [ "tableId" "policyRoutingFamilyTable" ])
          // { policyRouting = "none"; policyRoutingReason = "no-exit-default"; }
        )
      )
    else if consistent then
      iface
    else if hasAny then
      withLane {
        tableId = ownTable;
        policyRoutingFamilyTable = {
          "4" = familyTable 4;
          "6" = familyTable 6;
        };
      }
    # A LANE TABLE FROM THE LANE'S OWN DEFAULT IS NOT "NO EXIT".
    #
    # `normalize-runtime-routes.nix` publishes the exit table on every interface of the
    # lane -- including the access-edge one, whose default lives on the policy-facing
    # interface of the same access. This module then saw "no default on THIS interface"
    # and declared `policyRouting = "none"`, discarding the table the lane had:
    #
    #   measured 2026-12-04 on the cobalt HAT, downstream-selector:
    #     p2p-access-clients-downstream-selector: lane.tableId 1009,
    #     policyRouting="none", no defaults; its rule then selected the allocation 1001,
    #     a table with no default, and the tenant SYN was answered with
    #     `ICMP net 1.1.1.1 unreachable`.
    #
    # An interface that carries no default of its own but sits on a lane whose table is
    # published keeps that table.
    # ... BUT ONLY WHEN THE LANE'S TABLE REALLY HAS A DEFAULT.
    #
    # The guard used to keep any interface's lane.tableId, reading "the lane's
    # defaults may live on a sibling interface". That is true for a selector's
    # access-edge lane, whose exit is on the policy-facing end of the same
    # access. It is not true for an access-uplink interface whose lane table has
    # no default anywhere on the target; keeping it there made the interface
    # publish a table the canonical bundle does not model:
    #
    #   FS-310: lane 'client-edge' on interface
    #   'p2p-policy-upstream-selector--access-client-edge--uplink-isp'
    #   publishes tableId 1002, but the modeled canonical routes for that lane
    #   install tables 1001
    #
    # measured 2026-12-04 evaluating nixosConfigurations.s-router-nixos (the
    # lane's routes install 1001, the access-side table; nothing installs 1002).
    # An interface the target installs no default for must declare no policy
    # scope rather than a table the model does not back.
    else if builtins.isInt (lane.tableId or null) then
      iface
    else if (lane.policyRouting or null) == "none" then
      # The lane is not a policy scope; a table it does not install into must not
      # still be published next to that declaration.
      withOwnSlotTable (
        withLaneReplacing (
          (builtins.removeAttrs lane [ "tableId" "policyRoutingFamilyTable" ])
          // { policyRouting = "none"; policyRoutingReason = "no-exit-default"; }
        )
      )
    else
      withOwnSlotTable (
        withLaneReplacing (
          (builtins.removeAttrs lane [ "tableId" "policyRoutingFamilyTable" ])
          // { policyRouting = "none"; policyRoutingReason = "no-exit-default"; }
        )
      );

  stampTargetLaneTables =
    target:
    let
      effective = attrsOrEmpty (target.effectiveRuntimeRealization or null);
      interfaces = attrsOrEmpty (effective.interfaces or null);
      stamped = builtins.mapAttrs (_ifName: iface: stampLaneTable (target.role or null) interfaces iface) interfaces;
      # THE RULE READS THE ALLOCATION; THE RENDERER INSTALLS INTO THE LANE TABLE.
      #
      # Those two named facts must be the same table. On the FS-380-...-050
      # downstream selector they were not: the access-edge interface published
      # `lane.tableId = 1002` (the table its sibling's internet default is
      # installed into) while its allocation still said 1001, so the rendered
      # `from 10.1.124.0/24 iif p0 lookup 1001` rule selected a table with no
      # default:
      #
      #   FS-380: downstream-selector traffic entering
      #   from client-edge on p0 must select the same table that contains the p1
      #   internet default route
      #
      # Measured 2026-12-04 on 100.64.0.16: p0 { alloc 1001, lane 1002 }, p1
      # { alloc 1002, lane 1002 }. The lane election happens in
      # `normalize-runtime-routes.nix`, after the allocation was computed, so the
      # allocation is synced here -- at the last stage, where the published lane
      # table is final.
      syncAllocation =
        iface:
        let
          lane = attrsOrEmpty ((attrsOrEmpty (iface.backingRef or null)).lane or null);
          alloc = attrsOrEmpty (iface.policyRoutingAllocation or null);
        in
        if builtins.isInt (lane.tableId or null) && (alloc.tableId or null) != lane.tableId then
          iface // { policyRoutingAllocation = alloc // { tableId = lane.tableId; }; }
        else
          iface;
      finalInterfaces = builtins.mapAttrs (_ifName: iface: syncAllocation iface) stamped;
      previousSelection = attrsOrEmpty (effective.targetOriginatedSelection or null);
      ownerInterfaceName = previousSelection.ownerInterface or null;
      finalOwnerTable =
        if builtins.isString ownerInterfaceName && builtins.hasAttr ownerInterfaceName finalInterfaces then
          let
            ownerAlloc = attrsOrEmpty (finalInterfaces.${ownerInterfaceName}.policyRoutingAllocation or null);
          in
          ownerAlloc.tableId or null
        else
          null;
      finalSelection =
        if previousSelection == { } then
          null
        else if builtins.isInt finalOwnerTable then
          previousSelection // { tableId = finalOwnerTable; }
        else
          previousSelection;
    in
    target
    // {
      effectiveRuntimeRealization = effective // {
        interfaces = finalInterfaces;
      } // lib.optionalAttrs (finalSelection != null) {
        targetOriginatedSelection = finalSelection;
      };
    };

  complementedTargets = builtins.mapAttrs addFinalHygiene runtimeTargets;

  withIngressDefaults = builtins.mapAttrs (addIngressDefaults complementedTargets) complementedTargets;

in
builtins.mapAttrs (_targetName: target: stampTargetLaneTables target) withIngressDefaults
