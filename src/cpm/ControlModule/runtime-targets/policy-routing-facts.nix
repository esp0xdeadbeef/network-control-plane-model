{ lib }:

# FS-310-HDS-020-SDS-010-SMS-060 -- rendered policy route placement / lane
# occurrence.
#
# THE GAP THIS CLOSES
# -------------------
# The row says, verbatim:
#
#   "Install each canonical route into exactly the context table and lane the
#    canonical record names. The renderer shall not choose, infer, or withhold a
#    route's table or lane occurrence: it shall not gate a route's materialization
#    on the presence of a forwarding rule, derive occurrence from interface
#    topology, or rely on an environment-supplied fallback table."
#
# Two facts decide a route's lane occurrence, and until now the CPM published
# neither:
#
#   policyRoutingSources  which source interfaces feed a target's policy table
#   networkBehavior       the role flags that make a target a selector, a policy
#                         target, an upstream selector or an access gateway
#
# network-renderer-nixos had to derive both from interface topology
# (s88/Unit/mapping/runtime-targets/interfaces/policy-routing-sources.nix and
# network-behavior.nix) because the strings did not appear anywhere in
# network-control-plane-model/src. Deriving them there is exactly the derivation
# the row forbids, so the renderer now *fails closed* when a target carries
# neither: measured, rendering `s-router-access-admin` throws
#
#   FS-310-HDS-020-SDS-010-SMS-060: the model supplies no 'policyRoutingSources'
#   for runtime target 'esp0xdeadbeef::site-a::esp0xdeadbeef-site-a-s-router-access-adm'
#
# and the same for `networkBehavior`. A fail-closed throw is the correct renderer
# behaviour; the missing fact is a producer defect, and this file is the producer
# change that fixes it.
#
# WHY IT IS NOT A RENDERER TABLE MOVED ONE LAYER DOWN
# ---------------------------------------------------
# Nothing here is topology inference bolted onto the CPM. Every input is a fact
# the CPM already publishes and owns:
#
#   * the interface class flags (`interfaceClass.edgeFacing`, `.fabricFacing`,
#     `.exitFacing`, `.coreFacing`, ...) are assigned by
#     Unit/runtime-targets/interfaces/taxonomy.nix from the interface's
#     sourceKind and its lane -- model facts, validated there;
#   * the lane each interface belongs to (`backingRef.lane.kind/access/uplink`)
#     is the lane the model assigned;
#   * the target's role and traversal participation are model facts.
#
# The predicates below are the same ones the renderer used, kept identical so the
# values do not change for the sites that rendered before -- what changes is WHO
# decides. A renderer may now only install what these records name.

let
  attrsOrEmpty =
    value:
    if builtins.isAttrs value then
      value
    else
      { };

  namesOf = attrs: lib.sort builtins.lessThan (builtins.attrNames (attrsOrEmpty attrs));

  interfacesOf = target: attrsOrEmpty (attrsOrEmpty (target.effectiveRuntimeRealization or null).interfaces or null);

  classFor =
    interfaces: name:
    let
      ifaceClass = (attrsOrEmpty interfaces.${name}).interfaceClass or { };
    in
    attrsOrEmpty ifaceClass;

  hasClass = interfaces: flag: name: (classFor interfaces name).${flag} or false;

  laneOf = interfaces: name: attrsOrEmpty ((attrsOrEmpty ((attrsOrEmpty interfaces.${name}).backingRef or null)).lane or null);

  laneAccessFor =
    interfaces: name:
    let
      access = (laneOf interfaces name).access or null;
    in
    if builtins.isString access then access else null;

  uplinksFor =
    interfaces: name:
    let
      backingRef = attrsOrEmpty ((attrsOrEmpty interfaces.${name}).backingRef or null);
      lane = laneOf interfaces name;
      explicit = if builtins.isList (backingRef.uplinks or null) then builtins.filter builtins.isString backingRef.uplinks else [ ];
      laneUplinks = if builtins.isList (lane.uplinks or null) then builtins.filter builtins.isString lane.uplinks else [ ];
    in
    lib.unique (explicit ++ laneUplinks);

  sameAccess =
    interfaces: left: right:
    let
      access = laneAccessFor interfaces left;
    in
    access != null && laneAccessFor interfaces right == access;

  sameUplink =
    interfaces: left: right:
    lib.any (uplink: builtins.elem uplink (uplinksFor interfaces right)) (uplinksFor interfaces left);

  # The four role flags. `isSelector`/`isUpstreamSelector`/`isPolicy` are target
  # shape; `isAccessGateway` additionally needs a tenant-source interface, which
  # is what makes a box the DHCP/DNS gateway for an access rather than a transit
  # hop on it.
  behaviorForInterfaces =
    target: interfaces:
    let
      names = namesOf interfaces;
      any_ = flag: lib.any (hasClass interfaces flag) names;
      sourceKindIs =
        kind: name:
        ((attrsOrEmpty interfaces.${name}).sourceKind or null) == kind;
      # `or { }` is not decoration: `behaviorForInterfaces { } interfaces` is a real
      # call (sourcesForInterface asks for the behaviour of a target it does not
      # have), and `attrsOrEmpty target.traversalParticipation` FORCES the
      # selection before the helper can forgive it -- so a target without the
      # attribute crashed evaluation with
      #   error: attribute 'traversalParticipation' missing
      # instead of falling back to "participates in nothing". The sibling
      # `interfacesOf` above already spells the same access as `or null`; this was
      # the one site that did not.
      roles = attrsOrEmpty (target.traversalParticipation or null);
      isSelector = any_ "edgeFacing" && any_ "fabricFacing";
      isUpstreamSelector = any_ "coreFacing" && any_ "exitFacing";
      isPolicy = any_ "fabricFacing" && any_ "exitFacing";
      isAccessGateway = any_ "edgeFacing" && lib.any (sourceKindIs "tenant") names;
    in
    {
      inherit
        isSelector
        isUpstreamSelector
        isPolicy
        isAccessGateway
        ;
      # A policy box keeps its interface routes out of the main table: a route
      # installed in main on a policy target is reachable without traversing
      # policy, which is the bypass this whole row exists to prevent.
      keepInterfaceRoutesInMain = !(isSelector || isUpstreamSelector || isPolicy || isAccessGateway);
      # The model's own statement of what the target does, published beside the
      # derived flags so a consumer can check them against each other instead of
      # trusting a boolean.
      role = target.role or null;
      participates = roles.participates or false;
      exit = roles.exit or false;
      enforcement = roles.enforcement or false;
      upstreamSelection = roles.upstreamSelection or false;
    };

  behaviorFor = target: behaviorForInterfaces target (interfacesOf target);

  renderedNameFor =
    interfaces: name:
    let
      rendered = (attrsOrEmpty interfaces.${name}).renderedIfName or null;
    in
    if builtins.isString rendered then rendered else name;

  # Which source interfaces feed a given interface's policy table.
  #
  # This is the renderer's `sourcesFor` predicate, applied to a MODEL interface
  # instead of to a renderer-invented class table. Every input is a fact the CPM
  # already publishes (interfaceClass flags from taxonomy.nix, the assigned
  # lane's access/uplink, sourceKind), so the answer is a model fact and not an
  # inference over link topology.
  #
  # Keyed by the RENDERED interface name because that is what the renderer
  # installs the table against; the values name model interface names, which is
  # what the canonical route records reference.
  sourcesForInterface =
    interfaces: name:
    let
      names = namesOf interfaces;
      behavior = behaviorForInterfaces { } interfaces;
      has = hasClass interfaces;
    in
    if behavior.isSelector && has "edgeFacing" name then
      lib.filter (other: has "fabricFacing" other && sameAccess interfaces name other) names
    else if behavior.isSelector && has "fabricFacing" name then
      lib.filter (other: has "edgeFacing" other && sameAccess interfaces name other) names
    else if behavior.isUpstreamSelector && has "coreFacing" name then
      # An uplink egress table is fed by the policy-facing lanes, not by its
      # own core-facing ingress: a reply arriving from the core is return
      # traffic and must follow the destination-scoped rules into the
      # policy-facing lane's table.  Including `name` made every source prefix
      # also select the core-facing table on ingress from the core, which sent
      # resolver replies (source = core service identity) back to the core
      # instead of toward the tenant (measured on the cobalt HAT: upstream
      # selector table 1003 had `from 10.1.1.10/32 iif core-vpn-facing lookup
      # 1003` ahead of the destination rule for 10.2.31.0/24).
      lib.filter (other: has "exitFacing" other && sameUplink interfaces name other) names
    else if behavior.isUpstreamSelector && has "exitFacing" name then
      # Symmetric: the policy-facing lane's table carries the return path,
      # selected by ingress from the core-facing peer, not by its own ingress.
      lib.filter (other: has "coreFacing" other && sameUplink interfaces name other) names
    else if behavior.isPolicy && has "fabricFacing" name then
      lib.filter (
        other: has "fabricFacing" other || (has "exitFacing" other && sameAccess interfaces name other)
      ) names
    else if behavior.isPolicy && has "exitFacing" name then
      lib.filter (
        other: (has "fabricFacing" other || has "exitFacing" other) && sameAccess interfaces name other
      ) names
    else if has "overlay" name then
      lib.unique ([ name ] ++ lib.filter (other: has "coreTransit" other) names)
    else if has "coreTransit" name then
      lib.unique ([ name ] ++ lib.filter (other: has "overlay" other) names)
    else
      [ name ];

  policyRoutingSourcesFor =
    target:
    let
      interfaces = interfacesOf target;
    in
    builtins.listToAttrs (
      map (name: {
        name = renderedNameFor interfaces name;
        value = sourcesForInterface interfaces name;
      }) (namesOf interfaces)
    );

  # THE SOURCE PREFIXES A POLICY INGRESS SELECTS, AS A NAMED FACT.
  #
  # `policyRoutingSources` names the source *interfaces* that feed a table. On a
  # downstream selector that is not enough: the interface facing the client edge
  # has a /31 towards the selector, and the tenant prefix behind it belongs to the
  # access, not to any interface of this target. A consumer that needs the source
  # scope for an ingress rule therefore had to derive it -- which the renderer may
  # not do -- so the model publishes the prefixes itself.
  #
  # Every input is a fact this file already owns: the interface class flags, the
  # lane the model assigned, and the access node the model names on the routes it
  # already installs for that access (`intent.accessNode`). The match is by the
  # modelled access name on both sides, never by an interface name.
  #
  #   FS-380-HDS-020-SDS-010-SMS-050: downstream-selector traffic entering from
  #   client-edge on p0 must select the same table that contains the p1 internet
  #   default route -- and the rule it is checked against carries
  #   `From = 10.1.124.0/24`, the access prefix the model already routes.
  policyRoutingSourcePrefixesFor =
    target:
    let
      interfaces = interfacesOf target;
      # THE FAMILY IS THE LIST THE MODEL PUT THE ROUTE IN.
      #
      # A route record does not restate its family; the collection does
      # (`routes.ipv4` / `routes.ipv6`), and that is a model fact, not a property
      # of the address text. Consumers get it beside the prefix so no one has to
      # look for a colon.
      routesOf =
        name:
        let
          iface = attrsOrEmpty interfaces.${name};
          routes = attrsOrEmpty (iface.routes or null);
          familyEntries =
            family: dstField:
            map
              (route: {
                inherit family;
                prefix = route.dst or null;
                sourceFile = route.sourceFile or null;
                access = (attrsOrEmpty (route.intent or null)).accessNode or null;
              })
              (if builtins.isList (routes.${dstField} or null) then routes.${dstField} else [ ]);
        in
        familyEntries 4 "ipv4" ++ familyEntries 6 "ipv6";
      accessRoutes =
        builtins.concatMap (name: routesOf name) (namesOf interfaces);
      prefixesForAccess =
        access:
        lib.unique (
          map
            (entry:
              { inherit (entry) family; }
              // (if builtins.isString entry.prefix then
                    { inherit (entry) prefix; }
                  else
                    { inherit (entry) sourceFile; })
            )
            (builtins.filter (
              entry:
              entry != null
              && (builtins.isString entry.prefix || builtins.isString entry.sourceFile)
            ) (
              map
                (entry: if entry.access == access then entry else null)
                accessRoutes
            ))
        );
      # A runtime-routed prefix is published as a sourceFile route on the
      # interface that owns it. Include it on that interface's own scope too so
      # the ingress rule can select the lane table before the address exists.
      ownRuntimePrefixesFor =
        name:
        let
          iface = attrsOrEmpty interfaces.${name};
          routes = attrsOrEmpty (iface.routes or null);
          ipv6Routes = routes.ipv6 or null;
        in
        lib.unique (
          map
            (route: { family = 6; inherit (route) sourceFile; })
            (builtins.filter
              (route:
                builtins.isAttrs route
                && builtins.isString (route.sourceFile or null)
                && ((attrsOrEmpty (route.intent or null)).kind or null) == "runtime-routed-prefix-return")
              (if builtins.isList ipv6Routes then ipv6Routes else [ ]))
        );
      prefixesForInterface =
        name:
        let
          access = laneAccessFor interfaces name;
        in
        if access == null then [ ] else prefixesForAccess access;

      # THE FORWARDING RULE'S OWN SOURCE SCOPE IS A MODEL FACT.
      #
      # A forwarding rule already publishes the source prefixes it admits
      # (`sourcePrefixes`, FS-380-HDS-020-SDS-010-SMS-050) and the interfaces it
      # admits them between. When that ingress carries a policy table, the plan
      # must select that table for those sources; otherwise the permitted path
      # has a table and a route but no rule that reaches either. The renderer
      # cannot add the rule (FS-310-HDS-040-SDS-010-SMS-101), so publish it here
      # from the rule the model owns.
      forwardingRules =
        if builtins.isList (target.forwardingIntent.rules or null) then target.forwardingIntent.rules else [ ];

      forwardingSourcePrefixesFor =
        name:
        let
          names = [ name (renderedNameFor interfaces name) ];
          entriesForRule =
            rule:
            map
              (source: {
                family = if builtins.isInt (source.family or null) then source.family else (rule.family or null);
                prefix = source.prefix or null;
              })
              (if builtins.isList (rule.sourcePrefixes or null) then rule.sourcePrefixes else [ ]);
          entries = builtins.concatMap entriesForRule (
            builtins.filter (
              rule:
              builtins.isAttrs rule
              && (rule.action or null) == "accept"
              && builtins.elem (rule.fromInterface or null) names
            ) forwardingRules
          );
        in
        lib.unique (
          builtins.filter (
            entry: builtins.isInt entry.family && builtins.isString entry.prefix && entry.prefix != ""
          ) entries
        );
      # THE ACCESS NODE OWNS ITS SERVED TENANT PREFIX.
      #
      # `prefixesForAccess` finds a tenant prefix through a route whose intent
      # names the access node; that is the selector-facing view. On the access
      # node itself the tenant prefix is a connected network it owns, so its
      # ingress selects the tenant lane table with `From = <tenant prefix>`
      # (FS-380-HDS-020-SDS-010-SMS-050). Read the modelled tenant network, not
      # the address text.
      tenantNetworkPrefixesFor =
        name:
        let
          iface = attrsOrEmpty interfaces.${name};
          tenant = iface.tenant or null;
          networks = attrsOrEmpty (target.networks or null);
          network = if builtins.isString tenant then attrsOrEmpty (networks.${tenant} or null) else { };
          prefixOf =
            family: value:
            if builtins.isString value && value != "" then [ { inherit family; prefix = value; } ] else [ ];
        in
        if (iface.sourceKind or null) == "tenant" then
          prefixOf 4 (network.ipv4 or null) ++ prefixOf 6 (network.ipv6 or null)
        else
          [ ];
    in
    builtins.listToAttrs (
      map (name: {
        name = renderedNameFor interfaces name;
        value = lib.unique (
          prefixesForInterface name ++ ownRuntimePrefixesFor name ++ tenantNetworkPrefixesFor name ++ forwardingSourcePrefixesFor name
        );
      }) (namesOf interfaces)
    );
in
# Applied to a single runtime target, so the caller composes it with the other
# per-target stages.
target:
(target // {
  networkBehavior = behaviorFor target;
  policyRoutingSources = policyRoutingSourcesFor target;
  policyRoutingSourcePrefixes = policyRoutingSourcePrefixesFor target;
})
