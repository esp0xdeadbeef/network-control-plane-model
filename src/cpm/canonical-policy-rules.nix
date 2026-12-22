# Canonical policy rules, published by the producer alongside canonical routes.
#
# WHY
# ---
# FS-310: "CanonicalRoutes carried destinations and
# tables; nothing carried the ordered rule set that selects a table." Every
# renderer therefore built the rule set itself, and those lines decided *which
# policy exists*: a tenant scope before its lanes, a suppress-main before its
# lookup, which ingress carries a scope. That is model meaning owned by the
# compiler / NFM / CPM, not target mechanics.
#
# The renderer now refuses to construct it: a target that carries policy scope
# (any interface publishes an allocation table or a lane table) and whose bundle
# publishes no plan fails closed with
#
#   FS-310: the bundle publishes no 'canonicalPolicyRules'
#   for target '<t>', which carries policy scope
#
# This file is the producer half: the plan is a projection of facts the CPM
# already publishes, spelled once.
#
# SHAPE
# -----
# One entry per (target, ingress interface, priority, table, source scope,
# family):
#
#   { target, enterprise, site, interface, iif,
#     priority, table, from?, to?, family?, suppressPrefixLength? }
#
#   target    the runtime-target identity canonicalRoutes/canonicalRuntimeTargets
#             already publish, so a renderer slices by the same key
#   interface the modelled interface whose policyRoutingAllocation the rule
#             serves (provenance; not a kernel concept)
#   iif       the model's name for the ingress interface -- the modelled key or
#             the name this file publishes for it (`renderedIfName`), which is
#             exactly the name `policyRoutingSources` /
#             `policyRoutingSourcePrefixes` are keyed by. It is a DESIRED runtime
#             name, not the kernel name: FS-320 lets a renderer derive a
#             deterministic valid runtime name when the target cannot carry the
#             desired one (`clients` -> `clie` on a radvd-driven container), so
#             the renderer resolves this to the modelled interface and spells
#             `[RoutingPolicyRule] IncomingInterface=` with the name it realized
#   from      the source scope the rule selects on: a prefix, or the path of a
#             runtime-published delegation (the address does not exist yet)
#   to        the lane destination a return-path rule selects on (FS-370-
#             SDS-010-SMS-101): the lane's own modelled source prefix. Absent on
#             a forward-path rule, exactly as `from` is absent on a return rule
#   family    4/6 when the model stated one; absent means both
#
# NOTHING HERE IS DERIVED FROM TOPOLOGY, NAMES OR ORDER
# -----------------------------------------------------
# Every input is a fact this producer already publishes and owns:
#
#   policyRoutingAllocation      the table and the three priorities the model
#                                assigned to the interface
#   policyRoutingSources         which interfaces feed that table
#                                (runtime-targets/policy-routing-facts.nix)
#   policyRoutingSourcePrefixes  the source prefixes each ingress selects
#                                (FS-380)
#   renderedIfName               the name the target realizes
#
# The emitted rule families are the ones the renderer used to build, in the
# same order and with the same priorities:
#
#   1. select the lane table on the ingress            (tableRulePriority)
#   2. suppress main on the ingress                    (mainSuppressPriority,
#      table 254, SuppressPrefixLength 0 -- without it a main-table route is a
#      bypass around policy, the whole reason the rule exists)
#   3. the same pair scoped by `from` when the model published a source scope
#   4. the same pair scoped by `to`, one per lane destination, so return traffic
#      for the lane prefix selects the same lane table
#
# A runtime-published delegation (sourceFile) is emitted under
# `dynamicRulePriority`, the priority the model reserves for it, so a static
# prefix rule and a file-backed one never collide.
{ lib }:
cpm:
let
  attrsOrEmpty = value: if builtins.isAttrs value then value else { };
  listOrEmpty = value: if builtins.isList value then value else [ ];

  isInt = value: builtins.isInt value;

  interfacesOf = target: attrsOrEmpty (attrsOrEmpty (target.effectiveRuntimeRealization or null).interfaces or null);

  # The name the target realizes this interface as. The two published scope maps
  # are keyed by it, so the plan is spelled in the same vocabulary.
  renderedNameFor =
    interfaces: name:
    let
      iface = attrsOrEmpty interfaces.${name};
      rendered = iface.renderedIfName or null;
    in
    if builtins.isString rendered && rendered != "" then
      rendered
    else if builtins.isString (iface.runtimeIfName or null) && iface.runtimeIfName != "" then
      iface.runtimeIfName
    else
      name;

  allocationFor =
    iface:
    let
      alloc = attrsOrEmpty (iface.policyRoutingAllocation or null);
      lane = attrsOrEmpty (attrsOrEmpty (iface.backingRef or null).lane or null);
    in
    {
      tableId = if isInt (alloc.tableId or null) then alloc.tableId else null;
      tableRulePriority = alloc.tableRulePriority or null;
      dynamicRulePriority = alloc.dynamicRulePriority or null;
      mainSuppressPriority = alloc.mainSuppressPriority or null;
      # A lane may publish the table without an interface allocation; the table
      # is still a policy scope the renderer must be handed a plan for.
      laneTableId = if isInt (lane.tableId or null) then lane.tableId else null;
    };

  positiveIntOr =
    fallback: value:
    if isInt value && value > 0 then value else fallback;

  stripPrefixLength =
    value:
    if !(builtins.isString value) then null else builtins.head (lib.splitString "/" value);

  # ABSENT IS OMITTED, NOT NULL.
  #
  # The realized contract states an optional rule field by absence
  # (`scope = "optional"`), and its shape check reports an explicit `null` as a
  # mismatch: measured, a producer that wrote `from = null` and `family = null`
  # failed F7 with "shape mismatch (null,string)" on both. "Not published" and
  # "published as nothing" are different statements, and only the first is what
  # the model means here, so a field the model did not state is not in the record.
  ruleFor =
    fields:
    let
      present = builtins.filter (name: fields.${name} or null != null) (builtins.attrNames fields);
    in
    builtins.listToAttrs (
      map (name: {
        inherit name;
        value = fields.${name};
      }) present
    );

  # AN UNSCOPED TABLE RULE IS A FALLBACK, NOT A LANE SELECTOR.
  #
  # `policyRoutingAllocation.tableRulePriority` is the lane's table id (1001,
  # 1006, ...), so the unscoped pair used to be emitted at exactly that
  # priority. On a target whose several lanes share one ingress -- the core
  # interface of every selector -- the numerically lowest table then matched
  # ALL traffic on that ingress, before the destination-scoped return rules.
  #
  # Measured 2026-12-13 on the cobalt HAT, upstream-selector:
  #
  #   1001: from all iif p2p-cor-ups-sel lookup 1001
  #   1006: from all to 10.2.30.0/24 iif p2p-cor-ups-sel lookup 1006
  #   ip route get 10.2.30.100 from 1.1.1.1 iif p2p-cor-ups-sel
  #     -> via 10.1.0.16 dev p2p-cor-ups-sel table 1001   (back to the core)
  #
  # The return packet was handed back to the core and the tenant got no reply,
  # even though the forward path, NAT and the core were all correct. Removing
  # the 1001 catch-all at runtime made the same probe pass (3/3), and the
  # 1006 destination rule then selected the policy face.
  #
  # The fallback therefore has to sort AFTER every destination-scoped rule
  # (and after the 11000-range main suppress and the renderer's 21000-range
  # lane fallback), but still BEFORE the kernel's 32766 main rule. 30000 + the
  # table id gives a unique slot in that window and leaves the scoped pairs at
  # their modelled priorities.
  unscopedRulePriorityBase = 30000;
  unscopedRulePriority = table: unscopedRulePriorityBase + table;

  # THE MAIN-TABLE SUPPRESS. Named once so the two spellings cannot drift.
  mainTable = 254;
  suppressMain = { priority, table, from ? null, family ? null }: {
    inherit priority;
    # `table` is the lane table this suppress is the fallback for; the emitted
    # rule itself never selects it. Carried so a consumer can re-key the rule to
    # the lane it belongs to without re-deriving the pairing.
    laneTable = table;
    inherit from;
    family = family;
    table = mainTable;
    suppressPrefixLength = 0;
  };

  scopedEntriesFor =
    scope:
    {
      static = builtins.filter (entry: builtins.isString (entry.prefix or null)) (listOrEmpty scope);
      dynamic = builtins.filter (entry: builtins.isString (entry.sourceFile or null)) (listOrEmpty scope);
    };

  rulesForIngress =
    entries:
    {
      priority,
      table,
      dynamicPriority,
      suppressPriority,
      iif,
    }:
    let
      pair =
        fields:
        let
          rule = ruleFor (
            { priority = fields.priority; table = fields.table; }
            // (if fields.from or null != null then { from = fields.from; } else { })
            // (if fields.family or null != null then { family = fields.family; } else { })
          );
          suppress = ruleFor (
            {
              priority = fields.suppressPriority or fields.priority;
              laneTable = fields.table;
              table = mainTable;
              suppressPrefixLength = 0;
            }
            // (if fields.from or null != null then { from = fields.from; } else { })
            // (if fields.family or null != null then { family = fields.family; } else { })
          );
        in
        [ rule suppress ];
      scopedList = entries.static;
      dynamicList = entries.dynamic;
    in
    if scopedList == [ ] && dynamicList == [ ] then
      map (rule: rule // { iif = iif; }) (pair {
        priority = unscopedRulePriority table;
        inherit table suppressPriority;
      })
    else
      builtins.concatMap (
        source:
        map (rule: rule // { iif = iif; }) (pair {
          inherit priority table suppressPriority;
          from = source.prefix;
          family = source.family or null;
        })
      ) scopedList
      ++ builtins.concatMap (
        source:
        map (rule: rule // { iif = iif; }) (pair {
          priority = dynamicPriority;
          table = table;
          suppressPriority = suppressPriority;
          from = source.sourceFile;
          family = source.family or null;
        })
      ) dynamicList;

  # THE DESTINATION-SCOPED RETURN-PATH RULES.
  #
  # FS-370 requires the policy node to install
  # `to <lane-prefix> iif <upstream-face>` and the downstream-selector to
  # install `to <access-subnet> iif <policy-face>`. The source-scoped rules
  # above select a lane for traffic *from* a scope; they do not select one for
  # the reply, whose source is outside the model and whose destination is the
  # lane prefix. The destination is the lane's own modelled source prefix, so
  # it comes from the same `policyRoutingSourcePrefixes` fact, never from an
  # interface name or an address-text test. Both the table-select rule and its
  # main-table suppress are emitted, matching the source-scoped pair.
  destinationRulesForIngress =
    entries:
    { priority, table, iif, dynamicPriority ? priority, dynamicSuppressPriority ? priority }:
    let
      pair =
        { to, rulePriority, suppressPriority, family }:
        [
          (ruleFor {
            priority = rulePriority;
            table = table;
            iif = iif;
            inherit to;
            inherit family;
          })
          (ruleFor {
            priority = suppressPriority;
            laneTable = table;
            table = mainTable;
            suppressPrefixLength = 0;
            iif = iif;
            inherit to;
            inherit family;
          })
        ];
      staticRules = builtins.concatMap
        (source: pair {
          to = source.prefix;
          rulePriority = priority;
          suppressPriority = priority;
          family = source.family or null;
        })
        entries.static;
      dynamicRules = builtins.concatMap
        (source: pair {
          to = source.sourceFile;
          rulePriority = dynamicPriority;
          suppressPriority = dynamicSuppressPriority;
          family = source.family or null;
        })
        entries.dynamic;
    in
    staticRules ++ dynamicRules;

  # WHICH INGRESSES FEED THIS INTERFACE'S TABLE.
  #
  # `policyRoutingSources` is keyed by rendered interface name and names MODEL
  # interface names. A target that publishes no such fact falls back to the
  # interface itself, which is the only ingress the model stated: the interface
  # that owns the allocation. That fallback is not an inference about topology --
  # it is the absence of any modelled source set, and it is what the renderer's
  # own `[name]` default did, moved one layer down so the renderer no longer
  # decides it.
  sourcesFor =
    target: interfaces: renderedName:
    let
      published = attrsOrEmpty (target.policyRoutingSources or null);
      modelNames = listOrEmpty (published.${renderedName} or null);
      rendered = builtins.filter builtins.isString (map (name: renderedNameFor interfaces name) modelNames);
    in
    if rendered == [ ] then [ renderedName ] else lib.unique rendered;

  # A DELEGATED PUBLIC-EGRESS DEFAULT IS SCOPED TO ITS DELEGATED ACCESS.
  #
  # FS-460: the delegated default's lane binds the
  # delegated access scope (its access identity) to the selected overlay (its
  # uplink identity). The policy plan therefore has to select the delegated
  # access's prefixes into the table that carries that default. The prefixes are
  # the model's `tenantPrefixOwners` records already published for the exit node
  # named on the route's intent; a runtime-published prefix stays a `sourceFile`
  # entry, exactly as the producer publishes it. This is a read of two model
  # facts (the route intent and the owner record), not a renderer-derived scope.
  tenantPrefixOwnersFor =
    entry:
    attrsOrEmpty (
      attrsOrEmpty (
        attrsOrEmpty (attrsOrEmpty (cpm.data or { }).${entry.enterprise} or null).${entry.site} or null
      ).tenantPrefixOwners or null
    );

  ownerScopeEntries =
    owners: exitNode:
    builtins.concatMap
      (
        record:
        if
          !(builtins.isAttrs record)
          || (record.owner or null) != exitNode
          || !(builtins.isString (record.netName or null))
          || record.netName == ""
        then
          [ ]
        else if builtins.isString (record.sourceFile or null) && record.sourceFile != "" then
          [ { inherit (record) family; sourceFile = record.sourceFile; } ]
        else if builtins.isString (record.dst or null) && record.dst != "" then
          [ { inherit (record) family; prefix = record.dst; } ]
        else
          [ ]
      )
      (builtins.attrValues owners);

  delegatedSourceEntriesForTarget =
    entry:
    let
      interfaces = interfacesOf entry.target;
      interfaceNames = lib.sort builtins.lessThan (builtins.attrNames interfaces);
      owners = tenantPrefixOwnersFor entry;
      routesForInterface = name:
        let
          routes = attrsOrEmpty (attrsOrEmpty interfaces.${name}).routes or null;
        in
        lib.concatMap
          (
            family:
            map
              (route: { inherit family route; })
              (listOrEmpty (routes.${if family == 4 then "ipv4" else "ipv6"} or null))
          )
          [
            4
            6
          ];
      laneUplinksFor =
        name:
        let
          iface = attrsOrEmpty interfaces.${name};
          backingRef = attrsOrEmpty (iface.backingRef or null);
          lane = attrsOrEmpty (backingRef.lane or null);
        in
        lib.unique (
          (if builtins.isString (lane.uplink or null) then [ lane.uplink ] else [ ])
          ++ (if builtins.isList (lane.uplinks or null) then lane.uplinks else [ ])
          ++ (if builtins.isList (backingRef.uplinks or null) then backingRef.uplinks else [ ])
        );
      delegatedRoutes = builtins.concatMap (
        name:
        map (candidate: candidate // { _ifName = name; }) (routesForInterface name)
      ) interfaceNames;
      entriesForInterface =
        name:
        let
          uplinks = laneUplinksFor name;
        in
        builtins.concatMap
          (
            { family, route, _ifName }:
            let
              intent = attrsOrEmpty (route.intent or null);
              exitNode = intent.exitNode or null;
              overlay = route.overlay or null;
              onOverlayExitLane =
                builtins.isString overlay
                && overlay != ""
                && builtins.elem overlay uplinks;
            in
            if
              (intent.kind or null) == "delegated-public-egress"
              && builtins.isString exitNode
              && exitNode != ""
              && (_ifName == name || onOverlayExitLane)
            then
              ownerScopeEntries owners exitNode
            else
              [ ]
          )
          delegatedRoutes;
    in
    builtins.listToAttrs (
      map
        (name: {
          name = renderedNameFor interfaces name;
          value = entriesForInterface name;
        })
        interfaceNames
    );

  rulesForTarget =
    targetName: entry:
    let
      target = entry.target;
      interfaces = interfacesOf target;
      interfaceNames = lib.sort builtins.lessThan (builtins.attrNames interfaces);
      publishedPrefixes = attrsOrEmpty (target.policyRoutingSourcePrefixes or null);
      delegatedEntries = delegatedSourceEntriesForTarget entry;
      provenance = {
        target = targetName;
        enterprise = entry.enterprise;
        site = entry.site;
      };
      hasInterfaceClass =
        flag:
        builtins.any (
          name: ((attrsOrEmpty (interfaces.${name}.interfaceClass or null)).${flag} or false) == true
        ) interfaceNames;
      isPolicyTarget = hasInterfaceClass "fabricFacing" && hasInterfaceClass "exitFacing";
      fabricIngressRenderedNames = lib.unique (
        builtins.filter builtins.isString (
          map (
            name:
            if ((attrsOrEmpty (interfaces.${name}.interfaceClass or null)).fabricFacing or false) == true then
              renderedNameFor interfaces name
            else
              null
          ) interfaceNames
        )
      );
      targetTableIds = lib.unique (
        builtins.filter (value: isInt value) (
          map (
            name:
            let
              alloc = allocationFor (attrsOrEmpty interfaces.${name});
            in
            if alloc.tableId != null then alloc.tableId else alloc.laneTableId
          ) interfaceNames
        )
      );
      sortedTargetTableIds = lib.sort builtins.lessThan targetTableIds;
      destinationPriorityByTable = builtins.listToAttrs (
        lib.imap0 (
          index: tableId: {
            name = builtins.toString tableId;
            value = index + 1;
          }
        ) sortedTargetTableIds
      );
      destinationPriorityFor = tableId:
        destinationPriorityByTable.${builtins.toString tableId} or 1;
      rulesForInterface =
        ifName:
        let
          iface = attrsOrEmpty interfaces.${ifName};
          alloc = allocationFor iface;
          table = if alloc.tableId != null then alloc.tableId else alloc.laneTableId;
          renderedName = renderedNameFor interfaces ifName;
          tablePriority = positiveIntOr alloc.dynamicRulePriority alloc.tableRulePriority;
          dynamicPriority = positiveIntOr tablePriority alloc.dynamicRulePriority;
          suppressPriority = positiveIntOr tablePriority alloc.mainSuppressPriority;
          ingressNames = sourcesFor target interfaces renderedName;
          destinationPrefixes = scopedEntriesFor (publishedPrefixes.${renderedName} or [ ]);
          isFabricInterface = ((attrsOrEmpty (interfaces.${ifName}.interfaceClass or null)).fabricFacing or false) == true;
          crossDestinationIngressNames =
            if isPolicyTarget && isFabricInterface then
              lib.filter (name: name != renderedName) fabricIngressRenderedNames
            else
              [ ];
          destinationRulesFor =
            ingress:
            map (rule: provenance // { interface = ifName; } // rule) (
              destinationRulesForIngress destinationPrefixes {
                inherit table;
                priority = tablePriority;
                dynamicPriority = dynamicPriority;
                dynamicSuppressPriority = suppressPriority;
                iif = ingress;
              }
            );
          crossDestinationRulesFor =
            ingress:
            map (rule: provenance // { interface = ifName; } // rule) (
              destinationRulesForIngress destinationPrefixes {
                inherit table;
                priority = destinationPriorityFor table;
                dynamicPriority = destinationPriorityFor table;
                dynamicSuppressPriority = destinationPriorityFor table;
                iif = ingress;
              }
            );
          sourceRulesFor =
            ingress:
            map (rule: provenance // { interface = ifName; } // rule) (
              rulesForIngress (
                scopedEntriesFor (
                  (publishedPrefixes.${ingress} or [ ]) ++ (delegatedEntries.${ingress} or [ ])
                )
              ) {
                inherit table;
                priority = tablePriority;
                dynamicPriority = dynamicPriority;
                suppressPriority = suppressPriority;
                iif = ingress;
              }
            );
        in
        if table == null then
          [ ]
        else
          builtins.concatMap sourceRulesFor ingressNames
          ++ builtins.concatMap destinationRulesFor ingressNames
          ++ builtins.concatMap crossDestinationRulesFor crossDestinationIngressNames;

      # FS-315: a locally originated packet (an ICMP
      # time-exceeded/unreachable or a path-MTU error) carries no ingress
      # selector, so the ingress-scoped return rules cannot select its lane.
      # Emit the same modeled destination-to-lane relation without `iif`, at a
      # priority ahead of the generic target-originated fallback, only for a
      # (table, prefix) pair where that table actually carries a modeled route
      # to the prefix. No route is copied between lanes.
      selectionForTarget = attrsOrEmpty (
        (attrsOrEmpty (target.effectiveRuntimeRealization or null)).targetOriginatedSelection or null
      );
      selectionMainPriority = selectionForTarget.mainSelectionPriority or null;
      originReturnPriority =
        if isInt selectionMainPriority && selectionMainPriority > 1 then
          selectionMainPriority - 1
        else
          null;
      interfaceTableOf =
        ifName:
        let
          iface = attrsOrEmpty interfaces.${ifName};
          alloc = allocationFor iface;
        in
        if alloc.tableId != null then alloc.tableId else alloc.laneTableId;
      routeFamily =
        route:
        let
          family = route.family or null;
          dst = route.dst or null;
        in
        if isInt family then
          family
        else if builtins.isString dst && lib.hasInfix ":" dst then
          6
        else
          4;
      routePrefixesOf =
        ifName:
        let
          iface = attrsOrEmpty interfaces.${ifName};
          routes = attrsOrEmpty (iface.routes or null);
        in
        builtins.filter (value: value != null) (
          map (
            route:
            let
              dst = if builtins.isAttrs route then route.dst or null else null;
            in
            if builtins.isString dst then { inherit dst; family = routeFamily route; } else null
          ) (listOrEmpty (routes.ipv4 or null) ++ listOrEmpty (routes.ipv6 or null))
        );
      allModeledRoutePrefixes =
        builtins.filter (value: value != null) (
          builtins.concatMap (
            ifName:
            map (entry: entry // { table = interfaceTableOf ifName; }) (routePrefixesOf ifName)
          ) interfaceNames
        );
      tableCarriesPrefix =
        table: prefix: family:
        builtins.any (
          entry:
          entry.table == table && entry.dst == prefix && entry.family == family
        ) allModeledRoutePrefixes;
      originReturnRules =
        if originReturnPriority == null then
          [ ]
        else
          builtins.concatMap (
            ifName:
            let
              table = interfaceTableOf ifName;
              renderedName = renderedNameFor interfaces ifName;
              destinations = (scopedEntriesFor (publishedPrefixes.${renderedName} or [ ])).static;
            in
            if table == null then
              [ ]
            else
              builtins.filter (value: value != null) (
                map (
                  source:
                  let
                    family =
                      if isInt (source.family or null) then
                        source.family
                      else if lib.hasInfix ":" source.prefix then
                        6
                      else
                        4;
                  in
                  if tableCarriesPrefix table source.prefix family then
                    ruleFor {
                      inherit (provenance) target enterprise site;
                      interface = ifName;
                      priority = originReturnPriority;
                      table = table;
                      to = source.prefix;
                      family = family;
                    }
                  else
                    null
                ) destinations
              )
          ) interfaceNames;
    in
    builtins.concatMap rulesForInterface interfaceNames ++ originReturnRules;

  enterpriseNames = lib.sort builtins.lessThan (builtins.attrNames (cpm.data or { }));

  targetPairs = builtins.concatMap (
    enterprise:
    let
      sites = attrsOrEmpty (cpm.data.${enterprise} or null);
    in
    builtins.concatMap (
      site:
      let
        targets = attrsOrEmpty (attrsOrEmpty (sites.${site} or null).runtimeTargets or null);
      in
      map (targetName: {
        inherit enterprise site;
        target = targets.${targetName};
        name = targetName;
      }) (lib.sort builtins.lessThan (builtins.attrNames targets))
    ) (lib.sort builtins.lessThan (builtins.attrNames sites))
  ) enterpriseNames;

  # THE ROUTER'S OWN DNS SOURCE IS A POLICY RULE, NOT AN INGRESS RULE.
  #
  # A resolver that originates a query from its modelled service identity has no
  # incoming interface, so the rule that selects its egress table must not state
  # `iif`. The source prefix and the selected table are model facts already on
  # the target: `runtimeOriginEgress.sourcePrefixes` names the source, and the
  # interface whose default carries that source names the table (FS-540
  # requester-lane local origin; FS-380's resolver source is not an unscoped
  # router self-source). Emit the rule here so neither the renderer nor a host
  # script has to reconstruct it.
  runtimeOriginRulesFor =
    targetName: entry:
    let
      target = entry.target;
      interfaces = interfacesOf target;
      interfaceNames = lib.sort builtins.lessThan (builtins.attrNames interfaces);
      runtimeOrigin = attrsOrEmpty (target.runtimeOriginEgress or null);
      enabled =
        (runtimeOrigin.enabled or false)
        && (runtimeOrigin.source or null) == "dns-service";
      sources = listOrEmpty (runtimeOrigin.sourcePrefixes or [ ]);
      tableFor =
        ifName:
        let
          allocation = allocationFor interfaces.${ifName};
        in
        if allocation.tableId != null then allocation.tableId else allocation.laneTableId;
      priorityFor =
        ifName:
        let
          allocation = allocationFor interfaces.${ifName};
        in
        positiveIntOr allocation.dynamicRulePriority allocation.tableRulePriority;
      candidatesFor =
        family:
        let
          field = if family == 4 then "ipv4" else "ipv6";
        in
        builtins.concatMap
          (
            ifName:
            map
              (route: { inherit ifName route; })
              (listOrEmpty ((attrsOrEmpty (interfaces.${ifName}.routes or null)).${field} or [ ]))
          )
          interfaceNames;
      ruleForSource =
        source:
        let
          family = source.family or null;
          prefix = source.prefix or null;
          address = stripPrefixLength prefix;
        in
        if !(isInt family) || !(family == 4 || family == 6) || !(builtins.isString prefix) || prefix == "" then
          null
        else
          let
            matches = builtins.filter (candidate: (candidate.route.preferredSource or null) == address) (
              candidatesFor family
            );
            match = if matches == [ ] then null else builtins.head matches;
            table = if match == null then null else tableFor match.ifName;
            priority = if match == null then null else priorityFor match.ifName;
          in
          if match == null || table == null then
            null
          else
            {
              target = targetName;
              enterprise = entry.enterprise;
              site = entry.site;
              interface = match.ifName;
              inherit priority table family;
              from = prefix;
            };
    in
    if enabled then builtins.filter (rule: rule != null) (map ruleForSource sources) else [ ];

  # RELATION-SCOPED SELECTORS ARE PART OF THE PLAN.
  #
  # FS-270 requires a relation's forward and return
  # selector to select the same policy-state owner before a directly connected
  # or less-specific route can shortcut it. The control plane already publishes
  # that selector on the target as `routeSelectionRules`; this is where it joins
  # the canonical plan, so the renderer maps it instead of reconstructing it.
  relationSelectorRulesFor =
    targetName: entry:
    let
      target = entry.target;
      selectors = listOrEmpty (
        (attrsOrEmpty (target.effectiveRuntimeRealization or null)).routeSelectionRules or [ ]
      );
      ruleForSelector =
        selector:
        let
          priority = selector.priority or null;
          table = selector.tableId or null;
          iif = selector.incomingInterface or null;
          from = selector.sourcePrefix or null;
          family = selector.family or null;
        in
        if
          !(isInt priority)
          || !(isInt table)
          || !(builtins.isString iif)
          || iif == ""
          || !(isInt family)
        then
          null
        else
          ruleFor {
            inherit priority table iif from family;
          }
          // {
            target = targetName;
            enterprise = entry.enterprise;
            site = entry.site;
            interface = selector.policyInterface or iif;
          };
    in
    builtins.filter (rule: rule != null) (map ruleForSelector selectors);

  allRules =
    builtins.concatMap (pair: rulesForTarget pair.name pair) targetPairs
    ++ builtins.concatMap (pair: relationSelectorRulesFor pair.name pair) targetPairs
    ++ builtins.concatMap (pair: runtimeOriginRulesFor pair.name pair) targetPairs;

  # ONE COMMAND, ONE ENTRY.
  #
  # The identity is what the rule does: which ingress, which priority, which
  # table, which source scope, which family. `interface` is provenance and is
  # deliberately NOT in the key -- two interfaces of one target that publish the
  # same ingress, priority and table state the same command, and publishing it
  # twice makes a renderer emit two primitives for one authority.
  keyOf =
    rule:
    builtins.toJSON [
      rule.target
      (rule.iif or null)
      rule.priority
      rule.table
      (rule.from or null)
      (rule.to or null)
      (rule.family or null)
      (rule.suppressPrefixLength or null)
    ];

  grouped = builtins.groupBy keyOf allRules;

  # Deterministic: the carrier of a merged group is the interface that sorts
  # first, so the record is a function of the content and not of evaluation
  # order.
  onePerCommand = map (
    key:
    let
      entries = grouped.${key};
      first = builtins.head (builtins.sort (a: b: a.interface < b.interface) entries);
    in
    first
  ) (builtins.attrNames grouped);

  sorted = builtins.sort (
    a: b:
    builtins.toJSON [ a.target (a.priority or 0) (a.table or 0) (a.iif or "") (a.from or "") (a.to or "") ] <
    builtins.toJSON [ b.target (b.priority or 0) (b.table or 0) (b.iif or "") (b.from or "") (b.to or "") ]
  ) onePerCommand;
in
sorted
