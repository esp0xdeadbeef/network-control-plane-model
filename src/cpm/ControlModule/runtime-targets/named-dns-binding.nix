{
  lib,
  common,
  enterpriseName,
  siteName,
  sitePath,
  siteDns,
  serviceDefinitions,
  allowedRelations,
  inventoryEndpoints,
  overlayProvisioning ? { },
  nodes ? { },
}:

runtimeTargets:

let
  verdicts = import ../lib/verdicts.nix;
  inherit (common) attrsOrEmpty failForwarding uniqueStrings;
  egressSurfaces = import ../lib/egress-surfaces.nix { inherit lib; };
  listOrEmpty = value: if builtins.isList value then value else [ ];
  isNonEmptyString = value: builtins.isString value && value != "";
  recursive = attrsOrEmpty (siteDns.recursive or null);
  bindings = listOrEmpty (recursive.bindings or null);
  reproducibilityWarnings = listOrEmpty (siteDns.warnings or null);
  fatalWarnings = builtins.filter (
    warning: (warning.code or null) != "DNS_CORE_UPSTREAM_HARDCODED"
  ) reproducibilityWarnings;

  stripPrefixLength =
    value:
    if !(builtins.isString value) || value == "" then "" else builtins.head (lib.splitString "/" value);

  hostPrefix =
    value:
    let
      address = stripPrefixLength value;
    in
    if address == "" then
      null
    else
      "${address}/${if builtins.match ".*:.*" address == null then "32" else "128"}";

  warning =
    {
      code,
      requester,
      resolverService,
      resolverNode ? null,
      candidateIds ? [ ],
      family ? null,
      context ? null,
    }:
    {
      traceId = "FS-525-HDS-010-SDS-010-SMS-010";
      inherit code requester resolverService;
      enterprise = enterpriseName;
      site = siteName;
      candidateIds = lib.sort builtins.lessThan (lib.unique candidateIds);
      disposition = "fail-closed";
    }
    // lib.optionalAttrs (resolverNode != null) { inherit resolverNode; }
    // lib.optionalAttrs (family != null) { inherit family; }
    // lib.optionalAttrs (context != null) { inherit context; };

  targetNamesForNode =
    nodeName:
    builtins.filter (
      targetName: ((runtimeTargets.${targetName}.logicalNode or { }).name or null) == nodeName
    ) (builtins.attrNames runtimeTargets);

  targetNameForNode =
    nodeName:
    let
      matches = targetNamesForNode nodeName;
    in
    if builtins.length matches == 1 then
      builtins.head matches
    else
      failForwarding sitePath "named DNS provider '${nodeName}' must resolve to exactly one runtime target";

  endpointAddressesForProvider =
    providerName:
    let
      endpoint = attrsOrEmpty (inventoryEndpoints.${providerName} or null);
    in
    uniqueStrings (listOrEmpty (endpoint.ipv4 or null) ++ listOrEmpty (endpoint.ipv6 or null));

  service =
    serviceName:
    if builtins.hasAttr serviceName serviceDefinitions then
      serviceDefinitions.${serviceName}
    else
      failForwarding "${sitePath}.dns" "named DNS service '${serviceName}' is absent from communicationContract.services";

  providerNodeForService =
    serviceName:
    let
      definition = service serviceName;
      providers = listOrEmpty (definition.providers or null);
    in
    if builtins.isString (definition.providerNode or null) then
      definition.providerNode
    else if builtins.length providers == 1 then
      builtins.head providers
    else
      failForwarding "${sitePath}.dns" "named DNS service '${serviceName}' must have exactly one provider node";

  interfaceUplinks =
    iface:
    let
      backingRef = attrsOrEmpty (iface.backingRef or null);
      lane = attrsOrEmpty (backingRef.lane or null);
    in
    uniqueStrings (
      listOrEmpty (backingRef.uplinks or null)
      ++ listOrEmpty (lane.uplinks or null)
      ++ lib.optional (builtins.isString (lane.uplink or null)) lane.uplink
    );

  dnsEgressInterfaceCandidates =
    target: selectedUplinks:
    let
      realization = attrsOrEmpty (target.effectiveRuntimeRealization or null);
      interfaces = attrsOrEmpty (realization.interfaces or null);
      matchesSelectedUplink =
        ifName: iface:
        let
          backingRef = attrsOrEmpty (iface.backingRef or null);
          identities = uniqueStrings (
            [
              ifName
              (backingRef.name or "")
              (iface.sourceInterface or "")
              (iface.upstream or "")
            ]
            ++ interfaceUplinks iface
          );
        in
        (
          (iface.sourceKind or null) == "wan"
          || (iface.sourceKind or null) == "overlay"
        )
        && lib.any (uplink: builtins.elem uplink selectedUplinks) identities;
    in
    lib.filterAttrs matchesSelectedUplink interfaces;

  dnsEgressPolicyFor =
    {
      target,
      selectedUplinks,
      requester,
      resolverService,
      resolverNode,
      context,
    }:
    let
      candidates = dnsEgressInterfaceCandidates target selectedUplinks;
      candidateNames = builtins.attrNames candidates;
      selectedInterfaceName =
        if builtins.length candidateNames == 1 then builtins.head candidateNames else null;
      selectedInterface =
        if selectedInterfaceName == null then { } else candidates.${selectedInterfaceName};
      allocation = attrsOrEmpty (selectedInterface.policyRoutingAllocation or null);
      runtimeIfName = selectedInterface.runtimeIfName or selectedInterface.renderedIfName or "";
      allocationIsComplete =
        (allocation.source or null) == "control-plane-model"
        && builtins.isInt (allocation.tableId or null)
        && allocation.tableId > 0
        && builtins.isInt (allocation.tableRulePriority or null)
        && allocation.tableRulePriority > 0
        && isNonEmptyString runtimeIfName;
      warningArgs = {
        inherit
          requester
          resolverService
          resolverNode
          context
          ;
        candidateIds = uniqueStrings (selectedUplinks ++ candidateNames);
      };
      diagnostic =
        if selectedUplinks == [ ] then
          warning (warningArgs // { code = "DNS_EGRESS_SELECTION_MISSING"; })
        else if builtins.length selectedUplinks != 1 || builtins.length candidateNames > 1 then
          warning (warningArgs // { code = "DNS_EGRESS_SELECTION_AMBIGUOUS"; })
        else if builtins.length candidateNames != 1 || !allocationIsComplete then
          warning (warningArgs // { code = "DNS_EGRESS_SELECTION_MISSING"; })
        else
          null;
    in
    {
      inherit diagnostic;
      policy =
        if diagnostic != null then
          null
        else
          let
            selectedAddresses = interfaceAddresses selectedInterface;
            ifaceRoutes = attrsOrEmpty (selectedInterface.routes or null);
            # FS-481: static routing is a precomputed next-hop member set. The
            # selected egress interface's default routes are precomputed here
            # (device plus optional gateway) so the renderer installs them into
            # the DNS policy table directly instead of recomputing them at
            # runtime. A device-only default (overlay/point-to-point) carries no
            # gateway; a DHCP provider default is realised by the platform's
            # own default route and is handled by next-hop up detection.
            defaultRouteFor =
              family: route:
              if
                !(builtins.isAttrs route)
                || !(builtins.isString (route.dst or null))
                || !(builtins.elem route.dst [
                  "0.0.0.0/0"
                  "::/0"
                ])
              then
                null
              else
                {
                  inherit family;
                  destination = route.dst;
                  via = if builtins.isString (route.via or null) then route.via else null;
                  dev = runtimeIfName;
                };
            defaultRoutes = lib.filter (route: route != null) (
              (map (defaultRouteFor "ipv4") (listOrEmpty (ifaceRoutes.ipv4 or null)))
              ++ (map (defaultRouteFor "ipv6") (listOrEmpty (ifaceRoutes.ipv6 or null)))
            );
          in
          {
            source = "control-plane-model";
            selectedUplink = builtins.head selectedUplinks;
            selectedInterface = selectedInterfaceName;
            inherit runtimeIfName;
            inherit selectedAddresses;
            inherit defaultRoutes;
            tableId = allocation.tableId;
            rulePriority = allocation.tableRulePriority;
            # The mark is model-owned and intentionally equals the selected
            # policy table. Renderers consume it; they do not allocate it.
            firewallMark = allocation.tableId;
          };
    };

  relationEndpointFor =
    {
      targetName,
      families,
      selectedUplinks,
      requesterService,
      resolverService,
      resolverNode,
      relationId,
    }:
    let
      realization = attrsOrEmpty (runtimeTargets.${targetName}.effectiveRuntimeRealization or null);
      resolverDefinition = service resolverService;
      useNodeStableIdentity =
        (resolverDefinition.addressAuthority or null) == "model-allocated-service-prefix";
      interfaces = attrsOrEmpty (realization.interfaces or null);
      candidates = builtins.filter (
        iface:
        (iface.sourceKind or null) == "p2p"
        && lib.any (uplink: builtins.elem uplink selectedUplinks) (interfaceUplinks iface)
      ) (builtins.attrValues interfaces);
      attachmentIds = uniqueStrings (
        map (iface: (attrsOrEmpty (iface.backingRef or null)).id or "") candidates
      );
      # FS-525/FS-540 D1 applies to the core recursive resolver: its listener
      # and forwarder identity is the core node's node-stable service identity,
      # invariant across access relations. An access-provided DNS service
      # (for example a tenant-gateway resolver) keeps its explicit listener:
      # its address is part of the service definition, not a core binding.
      identity = attrsOrEmpty (realization.loopback or null);
      nodeStableAddresses = uniqueStrings (
        builtins.filter (
          address:
          address != ""
          && (
            (builtins.elem "ipv4" families && builtins.match ".*:.*" address == null)
            || (builtins.elem "ipv6" families && builtins.match ".*:.*" address != null)
          )
        ) [
          (stripPrefixLength (identity.addr4 or ""))
          (stripPrefixLength (identity.addr6 or ""))
        ]
      );
      # The terminal attachment stays available as path provenance.
      endpointAddresses = uniqueStrings (
        builtins.filter (
          address:
          (builtins.elem "ipv4" families && builtins.match ".*:.*" address == null)
          || (builtins.elem "ipv6" families && builtins.match ".*:.*" address != null)
        ) (lib.concatMap interfaceAddresses candidates)
      );
      attachmentAddresses = endpointAddresses;
      addresses =
        if useNodeStableIdentity then nodeStableAddresses else endpointAddresses;
      missingFamilies =
        lib.optional (
          builtins.elem "ipv4" families
          && !lib.any (address: builtins.match ".*:.*" address == null) addresses
        ) "ipv4"
        ++ lib.optional (
          builtins.elem "ipv6" families
          && !lib.any (address: builtins.match ".*:.*" address != null) addresses
        ) "ipv6";
      commonWarningArgs = {
        requester = "service:${requesterService}";
        inherit resolverService resolverNode;
        candidateIds = attachmentIds;
        context = relationId;
      };
      endpointWarning =
        if builtins.length attachmentIds != 1 then
          warning (commonWarningArgs // { code = "DNS_CORE_ENDPOINT_PATH_MISMATCH"; })
        else if missingFamilies != [ ] then
          warning (
            commonWarningArgs
            // {
              code = "DNS_CORE_FAMILY_INCOMPLETE";
              family = builtins.concatStringsSep "," missingFamilies;
            }
          )
        else
          null;
    in
    {
      inherit addresses attachmentIds attachmentAddresses endpointWarning;
      attachmentId = if builtins.length attachmentIds == 1 then builtins.head attachmentIds else null;
      ipv4 = builtins.filter (address: builtins.match ".*:.*" address == null) addresses;
      ipv6 = builtins.filter (address: builtins.match ".*:.*" address != null) addresses;
    };

  tenantAddresses =
    targetName:
    let
      interfaces = attrsOrEmpty (
        (attrsOrEmpty (runtimeTargets.${targetName}.effectiveRuntimeRealization or null)).interfaces or null
      );
      tenantInterfaces = builtins.filter (iface: (iface.sourceKind or null) == "tenant") (
        builtins.attrValues interfaces
      );
    in
    uniqueStrings (
      lib.concatMap (iface: [
        (stripPrefixLength (iface.addr4 or ""))
        (stripPrefixLength (iface.addr6 or ""))
      ]) tenantInterfaces
    );

  # The requester resolver's forwarded queries egress from its tenant-facing
  # address (its advertised resolver source), so the core's allowFrom must be
  # the tenant address — not the fabric p2p address, which the resolver no
  # longer uses as its recursion source.
  #
  # NOTE (measured 2026-11-11, cobalt HAT): that premise is false in the rendered
  # output. The access node's resolver reaches the core resolver with its FABRIC
  # source address (`ip -4 route get <core> -> src 10.1.0.0`), so a tenant-only
  # allowFrom refuses it. `resolverFabricPeerPrefixesFor` below adds those peers.
  interfaceAddresses =
    iface:
    uniqueStrings (
      (builtins.filter (value: builtins.isString value && value != "") [
        (stripPrefixLength (iface.addr4 or ""))
        (stripPrefixLength (iface.addr6 or ""))
      ])
      ++ builtins.filter builtins.isString (listOrEmpty (iface.addresses or null))
    );

  tenantPrefixesFor =
    tenantName:
    uniqueStrings (
      lib.concatMap (
        target:
        let
          interfaces = attrsOrEmpty (
            (attrsOrEmpty (target.effectiveRuntimeRealization or null)).interfaces or null
          );
        in
        lib.concatMap (
          iface:
          let
            backingRef = attrsOrEmpty (iface.backingRef or null);
          in
          if
            (iface.sourceKind or null) == "tenant"
            && (backingRef.kind or null) == "attachment"
            && (backingRef.name or null) == tenantName
          then
            builtins.filter (prefix: prefix != null) (
              map common.ipam.canonicalNetworkPrefix [
                (iface.addr4 or "")
                (iface.addr6 or "")
              ]
            )
          else
            [ ]
        ) (builtins.attrValues interfaces)
      ) (builtins.attrValues runtimeTargets)
    );

  targetAddresses =
    targetName:
    let
      realization = attrsOrEmpty (runtimeTargets.${targetName}.effectiveRuntimeRealization or null);
      interfaces = attrsOrEmpty (realization.interfaces or null);
      loopback = attrsOrEmpty (realization.loopback or null);
    in
    uniqueStrings (
      [
        (stripPrefixLength (loopback.addr4 or loopback.ipv4 or ""))
        (stripPrefixLength (loopback.addr6 or loopback.ipv6 or ""))
      ]
      ++ lib.concatMap (iface: [
        (stripPrefixLength (iface.addr4 or ""))
        (stripPrefixLength (iface.addr6 or ""))
      ]) (builtins.attrValues interfaces)
    );

  requesterTargetNameForService =
    serviceName:
    let
      definition = service serviceName;
      providers = listOrEmpty (definition.providers or null);
      providerName =
        if builtins.length providers == 1 then
          builtins.head providers
        else
          failForwarding "${sitePath}.dns" "named DNS requester service '${serviceName}' must have exactly one provider identity";
      nodeMatches = targetNamesForNode providerName;
      endpointAddresses = endpointAddressesForProvider providerName;
      endpointMatches = builtins.filter (
        targetName: lib.any (address: builtins.elem address (targetAddresses targetName)) endpointAddresses
      ) (builtins.attrNames runtimeTargets);
      matches = if builtins.length nodeMatches == 1 then nodeMatches else endpointMatches;
    in
    if builtins.length matches == 1 then
      builtins.head matches
    else
      failForwarding sitePath "named DNS requester service '${serviceName}' provider '${providerName}' must resolve through one modeled node or endpoint";

  egressUplinksFor =
    serviceName:
    uniqueStrings (
      lib.concatMap (
        relation:
        let
          from = attrsOrEmpty (relation.from or null);
          to = attrsOrEmpty (relation.to or null);
        in
        if
          verdicts.relationPermits relation
          && (relation.trafficType or null) == "dns"
          && (from.kind or null) == "service"
          && (from.name or null) == serviceName
          && (to.kind or null) == "external"
        then
          # FS-322/FS-370: the egress surface is the selected exit the from-scope
          # declares in `selects`; a relation never names an uplink.
          egressSurfaces.relationEgressSurfaces nodes relation
        else
          [ ]
      ) allowedRelations
    );

  directTenantRequesterPrefixesFor =
    coreServiceName:
    uniqueStrings (
      lib.concatMap (
        relation:
        let
          from = attrsOrEmpty (relation.from or null);
          to = attrsOrEmpty (relation.to or null);
        in
        if
          verdicts.relationPermits relation
          && (relation.trafficType or null) == "dns"
          && (from.kind or null) == "tenant"
          && (to.kind or null) == "service"
          && (to.name or null) == coreServiceName
        then
          tenantPrefixesFor (from.name or "")
        else
          [ ]
      ) allowedRelations
    );

  bindingRequesterHostPrefixesFor =
    coreServiceName:
    uniqueStrings (
      lib.concatMap (
        binding:
        let
          upstream = attrsOrEmpty (binding.upstreamResolver or null);
          advertised = attrsOrEmpty (binding.advertisedResolver or null);
        in
        if (upstream.name or null) == coreServiceName then
          let
            requesterTargetName = requesterTargetNameForService (advertised.name or null);
            requesterSources = tenantAddresses requesterTargetName;
          in
          builtins.filter (value: value != null) (map stripPrefixLength requesterSources)
        else
          [ ]
      ) bindings
    );

  # Resolvers on other nodes forward their queries across the fabric, and they
  # do so from their FABRIC address, not a tenant address:
  #
  #   access-clients$ ip -4 route get <core resolver>
  #     ... src 10.1.0.0
  #
  # The core's allowFrom was built from tenant prefixes only, so it refused its
  # own fabric peers and every cross-node DNS query died -- while the resolver
  # was healthy, listening, and answering on 127.0.0.1. Measured on the cobalt
  # HAT: `dig @10.1.0.16` from the core itself returned "missing question
  # section" (a refused reply), and from the access node it timed out.
  #
  # FS-540-HDS-010-SDS-010-SMS-020 requires the requester ACLs to classify every
  # source that can laterally reach a resolver rather than relying on a one-sided
  # ACL. A fabric p2p peer of a resolver node is exactly such a source.
  #
  # Scoped to nodes that actually run a DNS service: peers of a plain router
  # have no business querying its resolver.
  resolverFabricPeerPrefixesFor =
    coreServiceName:
    let
      resolverTargets = builtins.filter (
        targetName:
        let
          services = attrsOrEmpty (runtimeTargets.${targetName}.services or null);
          dns = attrsOrEmpty (services.dns or null);
          roles = attrsOrEmpty (dns.roles or null);
        in
        roles != { }
      ) (builtins.attrNames runtimeTargets);
    in
    uniqueStrings (
      lib.concatMap (
        targetName:
        let
          realization = attrsOrEmpty (runtimeTargets.${targetName}.effectiveRuntimeRealization or null);
          interfaces = attrsOrEmpty (realization.interfaces or null);
        in
        lib.concatMap (
          iface:
          # Fabric/p2p links only: a tenant-facing or uplink address is already
          # covered (or is not a resolver requester).
          if (iface.sourceKind or null) == "tenant" then
            [ ]
          else
            builtins.filter (value: builtins.isString value && value != "") [
              (stripPrefixLength (iface.addr4 or ""))
              (stripPrefixLength (iface.addr6 or ""))
            ]
        ) (builtins.attrValues interfaces)
      ) resolverTargets
    );

  requesterAllowFromFor =
    coreServiceName:
    uniqueStrings (
      bindingRequesterHostPrefixesFor coreServiceName
      ++ directTenantRequesterPrefixesFor coreServiceName
      ++ resolverFabricPeerPrefixesFor coreServiceName
    );

  requesterRelationsFor =
    requesterServiceName:
    builtins.filter (
      relation:
      let
        from = attrsOrEmpty (relation.from or null);
        to = attrsOrEmpty (relation.to or null);
      in
      verdicts.relationPermits relation
      && (relation.trafficType or null) == "dns"
      && (from.kind or null) == "tenant"
      && (to.kind or null) == "service"
      && (to.name or null) == requesterServiceName
    ) allowedRelations;

  bindRequesterInterfaces =
    {
      target,
      binding,
      requesterServiceName,
      coreServiceName,
      relationId,
      families,
    }:
    let
      realization = attrsOrEmpty (target.effectiveRuntimeRealization or null);
      interfaces = attrsOrEmpty (realization.interfaces or null);
      requesterRelations = requesterRelationsFor requesterServiceName;
      requesterTenantNames = uniqueStrings (
        map (relation: (attrsOrEmpty (relation.from or null)).name or "") requesterRelations
      );
      requesterRelationIds = uniqueStrings (map (relation: relation.id or "") requesterRelations);
      resolverAuthority = {
        resolver4 = if builtins.elem "ipv4" families then "127.0.0.1" else null;
        resolver6 = if builtins.elem "ipv6" families then "::1" else null;
        resolverSource = binding.resolverSource or "local-recursive";
        authoritySource = "named-dns-binding";
        inherit
          requesterServiceName
          coreServiceName
          relationId
          requesterRelationIds
          ;
      };
      bindInterface =
        _ifName: iface:
        let
          backingRef = attrsOrEmpty (iface.backingRef or null);
          isRequesterTenant =
            (iface.sourceKind or null) == "tenant"
            && (backingRef.kind or null) == "attachment"
            && builtins.elem (backingRef.name or "") requesterTenantNames;
        in
        if isRequesterTenant then iface // { dnsResolver = resolverAuthority; } else iface;
    in
    target
    // {
      effectiveRuntimeRealization = realization // {
        interfaces = builtins.mapAttrs bindInterface interfaces;
      };
    };

  mergeDns =
    target: patch:
    let
      services = attrsOrEmpty (target.services or null);
      dns = attrsOrEmpty (services.dns or null);
    in
    target
    // {
      services = services // {
        dns = dns // patch;
      };
    };

  attachWarnings =
    targets: warnings:
    builtins.mapAttrs (
      _targetName: target:
      let
        services = attrsOrEmpty (target.services or null);
      in
      if builtins.isAttrs (services.dns or null) then
        target
        // {
          services = services // {
            dns = services.dns // {
              reproducibilityWarnings = lib.unique (
                listOrEmpty (services.dns.reproducibilityWarnings or null) ++ warnings
              );
            };
          };
        }
      else
        target
    ) targets;

  # FS-525-HDS-010-SDS-010-SMS-010: the core requester ACL must come from the
  # modeled access-to-core requester relations, never from an inventory
  # literal. When the binding cannot resolve its relation endpoint (or the exit
  # policy is inconsistent) the module fails closed, so any pre-existing
  # `services.dns.allowFrom` literal on the core target must not survive: it was
  # not derived from modeled authority. Clearing it makes the resolver
  # deny-by-default instead of silently trusting unmodeled inventory.
  clearUnmodeledCoreAcl =
    targets: coreTargetName:
    if !(builtins.hasAttr coreTargetName targets) then
      targets
    else
      let
        target = attrsOrEmpty targets.${coreTargetName};
        services = attrsOrEmpty (target.services or null);
        dns = attrsOrEmpty (services.dns or null);
      in
      if !(builtins.isAttrs (services.dns or null)) then
        targets
      else
        targets
        // {
          ${coreTargetName} = target // {
            services = services // {
              dns = dns // {
                allowFrom = [ ];
              };
            };
          };
        };

  applyBinding =
    targets: binding:
    let
      upstream = attrsOrEmpty (binding.upstreamResolver or null);
      advertised = attrsOrEmpty (binding.advertisedResolver or null);
      coreServiceName = upstream.name or null;
      requesterServiceName = advertised.name or null;
      coreNodeName = upstream.node or (providerNodeForService coreServiceName);
      coreTargetName = targetNameForNode coreNodeName;
      requesterTargetName = requesterTargetNameForService requesterServiceName;
      families = listOrEmpty (binding.allowedAddressFamilies or null);
      # FS-540 SMS-010 / URS 113: the compiler owns and emits the binding's
      # resolved `egressSurface` ({ kind; uplinks }); the control-plane model
      # consumes it (it does not re-derive the exit from the intent).
      selectedUplinks = egressSurfaces.pinnedSurfaces (attrsOrEmpty (binding.egressSurface or null));
      matchingRelations = builtins.filter (
        relation:
        let
          from = attrsOrEmpty (relation.from or null);
          to = attrsOrEmpty (relation.to or null);
        in
        verdicts.relationPermits relation
        && (relation.trafficType or null) == "dns"
        && (from.kind or null) == "service"
        && (from.name or null) == requesterServiceName
        && (to.kind or null) == "service"
        && (to.name or null) == coreServiceName
      ) allowedRelations;
      relationIds = uniqueStrings (map (relation: relation.id or "") matchingRelations);
      relationId =
        if builtins.length relationIds == 1 then
          builtins.head relationIds
        else
          "unresolved-named-dns-relation";
      relationEndpoint = relationEndpointFor {
        targetName = coreTargetName;
        inherit families selectedUplinks relationId;
        requesterService = requesterServiceName;
        resolverService = coreServiceName;
        resolverNode = coreNodeName;
      };
      endpoints = relationEndpoint.addresses;
      uplinks = egressUplinksFor coreServiceName;
      # FS-525: a core that hosts an overlay/VPN service obtains its upstream
      # resolvers from the overlay provider profile (the WireGuard DNS= file),
      # not from a hardcoded address. The provider's generatedPeer.dnsFile is
      # a runtime secret path; the renderer reads it at runtime to populate the
      # resolver's forwarders.
      overlayDnsFile =
        let
          overlayNames = listOrEmpty uplinks;
          firstOverlay = if overlayNames == [ ] then null else builtins.head overlayNames;
          overlay = if firstOverlay == null then { } else attrsOrEmpty (overlayProvisioning.${firstOverlay} or null);
          providerContract = attrsOrEmpty (overlay.providerContract or null);
          profile = attrsOrEmpty (providerContract.profile or null);
          generatedPeer = attrsOrEmpty (profile.generatedPeer or null);
        in
        generatedPeer.dnsFile or null;
      accessTarget = targets.${requesterTargetName};
      accessDns = attrsOrEmpty ((attrsOrEmpty (accessTarget.services or null)).dns or null);
      coreTarget = targets.${coreTargetName};
      coreDns = attrsOrEmpty ((attrsOrEmpty (coreTarget.services or null)).dns or null);
      # An upstream the model actually publishes for this resolver (as opposed to a relation-derived
      # named-core resolver) -- see the outgoingInterfaces note below.
      declaredForwarders = listOrEmpty (service coreServiceName).forwarders or [ ];
      coreRoles = attrsOrEmpty (coreDns.roles or null);
      coreRecursion = attrsOrEmpty (coreRoles.recursion or null);
      egressPolicy = dnsEgressPolicyFor {
        target = coreTarget;
        # FS-540 SMS-010/045: the resolver source binds to the exit selected for
        # the recursive relationship, declared by the binding's `egressSurface`.
        # The relation names the exit scope, not the surface; the binding
        # selects the surface deterministically (route order is not authority).
        selectedUplinks = if selectedUplinks != [ ] then selectedUplinks else uplinks;
        requester = "service:${coreServiceName}";
        resolverService = coreServiceName;
        resolverNode = coreNodeName;
        context = relationId;
      };
      sourcePrefixes = builtins.filter (value: value != null) (
        map (
          address:
          let
            prefix = hostPrefix address;
          in
          if prefix == null then
            null
          else
            {
              family = if builtins.match ".*:.*" address == null then 4 else 6;
              inherit prefix;
            }
        ) endpoints
      );
      preferredSources =
        lib.optionalAttrs (builtins.any (address: builtins.match ".*:.*" address == null) endpoints) {
          ipv4 = builtins.head (builtins.filter (address: builtins.match ".*:.*" address == null) endpoints);
        }
        // lib.optionalAttrs (builtins.any (address: builtins.match ".*:.*" address != null) endpoints) {
          ipv6 = builtins.head (builtins.filter (address: builtins.match ".*:.*" address != null) endpoints);
        };
      # THE REQUESTER'S UPSTREAM QUERIES COME FROM ITS NODE-STABLE IDENTITY.
      #
      # FS-540-HDS-010-SDS-010-SMS-045 D1: the resolver's runtime identity is its
      # node-stable service identity, and that identity keeps the modelled
      # internal return path for the replies. The requester is given its own
      # loopback service address by the model (measured: access-clients carries
      # 10.1.1.0/32 on lo) and every hop routes those /32s, but the emitted
      # `outgoingInterfaces` used to be either empty or the egress interface --
      # so the query left from the tenant bridge and the core's answer was routed
      # to an address the fabric does not carry:
      #
      #   measured 2026-12-02, cobalt HAT (host-side capture):
      #     10.1.0.40 -> 10.1.1.8:53   reaches the core; the core answers
      #     10.1.1.8  -> 10.1.0.40:53  reply leaves by cor-wan-eca (the WAN)
      #   and the tenant got SERVFAIL for public names while local ones resolved.
      requesterIdentity =
        let
          # The unit publishes its loopback on the target record; the projection
          # that names it `effectiveRuntimeRealization` only wraps `interfaces`.
          # Reading one path only made this fact silently absent (measured: the
          # access target carries 10.1.1.0/32 on lo, yet `requesterIdentity` came
          # out empty and the resolver kept the tenant-bridge source).
          realization = attrsOrEmpty (
            accessTarget.effectiveRuntimeRealization
            or accessTarget.runtimeRealization
            or null
          );
          loopback = attrsOrEmpty (accessTarget.loopback or realization.loopback or null);
        in
        lib.unique (
          builtins.filter (a: a != "" && a != "127.0.0.1" && a != "::1") [
            (stripPrefixLength (loopback.addr4 or loopback.ipv4 or ""))
            (stripPrefixLength (loopback.addr6 or loopback.ipv6 or ""))
          ]
        );
      boundAccess = bindRequesterInterfaces {
        target = mergeDns accessTarget {
          forwarders = uniqueStrings (
            listOrEmpty (accessDns.forwarders or null) ++ endpoints
          );
          recursionMode = "forwarding";
          # Only when the model actually gave the requester an identity: an empty
          # list falls through to the previous behaviour instead of unbinding the
          # source.
          outgoingInterfaces = requesterIdentity;
          roles.recursion.outgoingInterfaces = requesterIdentity;
          upstreamResolvers =
            listOrEmpty (accessDns.upstreamResolvers or null)
            ++ [
              {
                kind = "named-core-resolver";
                service = coreServiceName;
                node = coreNodeName;
                addresses = endpoints;
                addressAuthority = "model-allocated-service-prefix";
                endpointAuthority = {
                  inherit relationId;
                  terminalAttachmentId = relationEndpoint.attachmentId;
                };
                returnBehavior = binding.returnBehavior or "symmetric";
              }
            ];
          coreResolverBinding = binding;
        };
        inherit
          binding
          requesterServiceName
          coreServiceName
          relationId
          families
          ;
      };
      boundCoreBase = mergeDns coreTarget {
        listen = endpoints;
        allowFrom = requesterAllowFromFor coreServiceName;
        # FS-540/FS-440: a forwarding-gateway exit's core resolver uses the
        # modeled upstream forwarders for public recursion. An iterative
        # controlled resolver declares none.
        forwarders = uniqueStrings (
          listOrEmpty (service coreServiceName).forwarders or null
          ++ listOrEmpty (service coreServiceName).upstreamResolvers or null
        );
        # FS-540-HDS-010-SDS-010-SMS-020: a resolver that owns a modeled exit
        # binds its source through that exit surface (the runtime-origin
        # preferred-source default on the egress), so it carries no resolver
        # identity source-prefix list. Only a resolver that owns no modeled exit
        # binds through its modeled resolver path (its non-loopback service
        # identity).
        # A RESOLVER WITH A DECLARED UPSTREAM MUST BE ABLE TO REACH IT.
        #
        # Pinning the source to the resolved egress interface is right when the upstream is reached
        # through that egress, but a resolver given a plain forwarder sends that query wherever the
        # ROUTE goes -- and a source pin can make the route unusable. Measured on the cobalt HAT
        # after the forward zone finally rendered:
        #
        #   core$ cat /run/unbound/outgoing-interfaces.conf   -> outgoing-interface: 10.1.0.16
        #   core$ ip route get 10.0.2.3   -> via 192.0.2.1 dev wan src 192.0.2.102
        #   tcpdump on wan / any: the forwarded query never leaves the core; the client times out
        #
        # No packets on the wire, no firewall drop: unbound cannot emit from a source that has no
        # route to the destination. With a declared forwarder the kernel picks the source by route.
        outgoingInterfaces =
          if declaredForwarders != [ ] then
            [ ]
          else if uplinks != [ ] then
            [ ]
          else if builtins.isAttrs (egressPolicy.policy or null) then
            lib.optional
              (builtins.isString (egressPolicy.policy.runtimeIfName or "") && egressPolicy.policy.runtimeIfName != "")
              egressPolicy.policy.runtimeIfName
          else
            [ ];
        recursionMode =
          if overlayDnsFile != null then
            "forwarding"
          else
            (service coreServiceName).recursionMode or "iterative";
        # A PROVIDER DNS FILE IS THE TARGET'S FACT; AN OVERLAY FILE IS THE
        # BINDING'S. `dnsFile = overlayDnsFile` replaced whatever the inventory
        # declared with null for every core that is not an overlay exit, so a
        # forwarding resolver whose provider publishes its DNS as a runtime file
        # lost it here:
        #
        #   measured 2026-12-02, cobalt HAT: inventory declares
        #   services.dns.dnsFile = "/run/secrets/isp-dns", the built target's
        #   services.dns carried no dnsFile at all, and the renderer failed closed
        #   with DNS_RENDERER_CONTRACT_DIVERGENCE ("forwarding mode lacks ...
        #   a provider DNS file").
        #
        # The binding owns the OVERLAY case (the peer's dnsFile); otherwise the
        # declared file stands.
        dnsFile =
          if overlayDnsFile != null then
            overlayDnsFile
          else
            (coreDns.dnsFile or null);
        egress = {
          # FS-540-SMS-010/045: the selected exit is declared by the binding's
          # `egressSurface`; the relation names only the resolved scope. Use the
          # binding-derived selected exits for the emitted egress surface.
          uplinks = if selectedUplinks != [ ] then selectedUplinks else uplinks;
        };
        roles = coreRoles // {
          recursion = coreRecursion // {
            outgoingInterfaces =
              if declaredForwarders != [ ] then
                [ ]
              else if uplinks != [ ] then
                [ ]
              else if builtins.isAttrs (egressPolicy.policy or null) then
                lib.optional
                  (builtins.isString (egressPolicy.policy.runtimeIfName or "") && egressPolicy.policy.runtimeIfName != "")
                  egressPolicy.policy.runtimeIfName
              else
                [ ];
          };
        };
        serviceEndpointBindings = listOrEmpty (coreDns.serviceEndpointBindings or null) ++ [
          {
            service = coreServiceName;
            requesterService = requesterServiceName;
            providerNode = coreNodeName;
            inherit relationId;
            terminalAttachmentId = relationEndpoint.attachmentId;
            inherit (relationEndpoint) addresses ipv4 ipv6;
          }
        ];
      };
      boundCore = boundCoreBase // {
        runtimeOriginEgress = {
          enabled = true;
          source = "dns-service";
          policyRoutingRequired = true;
          # FS-540 SMS-010/045: the resolver egress is bound to the selected exit
          # surface. The emitted `uplinks` is that selection, and it must equal
          # the policy-routing `selectedUplink` so the renderer sees one complete
          # model-owned selection.
          inherit preferredSources sourcePrefixes;
          uplinks = if selectedUplinks != [ ] then selectedUplinks else uplinks;
          policyRouting = egressPolicy.policy;
        };
      };
    in
    if relationEndpoint.endpointWarning != null then
      attachWarnings (clearUnmodeledCoreAcl targets coreTargetName) [ relationEndpoint.endpointWarning ]
    else if egressPolicy.diagnostic != null then
      attachWarnings (clearUnmodeledCoreAcl targets coreTargetName) [ egressPolicy.diagnostic ]
    else
      targets
      // {
        ${requesterTargetName} = boundAccess;
        ${coreTargetName} = boundCore;
      };
  boundRuntimeTargets = builtins.foldl' applyBinding runtimeTargets bindings;
in
attachWarnings (
  if fatalWarnings == [ ] then boundRuntimeTargets else runtimeTargets
) reproducibilityWarnings
