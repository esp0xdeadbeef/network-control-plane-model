{ lib, helpers, common, realizationIndex, enterpriseName, siteName, sitePath, nodes, routingMode, bgpSiteAsn, uplinkRouting, overlayProvisioning, siteOverlays, attachments, routedPrefixesByTenant, buildExplicitInterfaceEntry, buildSyntheticUplinkInterfaceEntry, buildInventoryOverlayRuntimeAdapterEntry, resolveRuntimeContainers, resolveRuntimeServices, bgpNetworksForNode, bgpNeighborsForNode, filterRoutesForBgp, routerRoleSet, ... }:

let
  inherit (helpers)
    hasAttr
    isNonEmptyString
    logicalKey
    requireAttrs
    requireString
    sortedNames
    ;
  inherit (common) attrsOrEmpty failInventory listOrEmpty;
  buildContext = import ./build-context.nix {
    inherit
      lib
      helpers
      common
      sitePath
      uplinkRouting
      overlayProvisioning
      attachments
      routedPrefixesByTenant
      ;
  };
  inherit (buildContext)
    defaultPortBindings
    hasExplicitWANForUplink
    ebgpNeighborsForTarget
    addOverlayUnderlayEndpointRoutes
    overlayNames
    runtimeOriginEgress
    ;

  # FS-460 / SDS-HDS-SMS-030: every `proto = overlay` reachability route must
  # carry the peer-site overlay next hop (`via4`/`via6`).  The forwarding model
  # is the authoritative writer of the overlay peer route set and emits each
  # route with the concrete peer-site identity, but the peer site is not always
  # compiled in this site's pass; the peer's overlay participant address is a
  # modeled provider fact on this overlay (`nebula.lighthouse`).  Attach it as
  # the route next hop so a single-site compile still yields an installable
  # route.  A reachability route whose family has no modeled peer address fails
  # closed rather than being emitted without a next hop.
  overlayPeerNextHopFor =
    overlayName: family:
    let
      overlay = attrsOrEmpty (overlayProvisioning.${overlayName} or null);
      lh = attrsOrEmpty ((overlay.nebula or { }).lighthouse or null);
      raw = if family == 4 then lh.addr4 or null else lh.addr6 or null;
    in
    if isNonEmptyString raw then (builtins.head (lib.splitString "/" raw)) else null;

  addOverlayReachabilityVia =
    interfaces:
    let
      augmentRoute =
        family: route:
        let
          isOverlayReach =
            (route.proto or null) == "overlay"
            && ((route.intent or { }).kind or null) == "overlay-reachability";
          viaField = if family == 4 then "via4" else "via6";
          overlayName = route.overlay or null;
        in
        if !isOverlayReach || (route.${viaField} or null) != null then
          route
        else
          let
            via =
              if isNonEmptyString overlayName then
                overlayPeerNextHopFor overlayName family
              else
                null;
          in
          if via == null then
            throw "overlay-peer-next-hop-unbound: overlay '${toString overlayName}' ${if family == 4 then "ipv4" else "ipv6"} reachability route for ${builtins.toJSON (route.dst or null)} has no modeled peer overlay address (nebula.lighthouse.addr4/addr6) to use as its next hop"
          else
            route // { ${viaField} = via; };
      augmentIface =
        iface:
        let
          routes = attrsOrEmpty (iface.routes or null);
        in
        iface
        // {
          routes = routes
          // lib.optionalAttrs (routes ? ipv4) {
            ipv4 = map (augmentRoute 4) (listOrEmpty (routes.ipv4 or null));
          }
          // lib.optionalAttrs (routes ? ipv6) {
            ipv6 = map (augmentRoute 6) (listOrEmpty (routes.ipv6 or null));
          };
        };
    in
    builtins.mapAttrs (_: augmentIface) interfaces;

  buildServices = import ./build-services.nix {
    inherit resolveRuntimeServices;
  };

  buildValue = import ./build-value.nix {
    inherit
      requireString
      bgpSiteAsn
      bgpNeighborsForNode
      ebgpNeighborsForTarget
      bgpNetworksForNode
      ;
  };
  binderSourceAudit = import ../../binder-source-audit.nix { inherit helpers; };
  interfaceTaxonomy = import ./interfaces/taxonomy.nix { inherit helpers common; };
  builtins_ipam = import ../../ipam.nix { inherit lib; };
  pppoeDefaultRouteFilter = import ./pppoe-default-route-filter.nix { inherit sortedNames; };
  firstOrNull = values: if values == [ ] then null else builtins.head values;
  stripPrefixLength = value:
    if !(isNonEmptyString value) then "" else builtins.head (lib.splitString "/" value);
  pppoeServiceForTarget = targetName:
    attrsOrEmpty ((attrsOrEmpty (realizationIndex.targetDefs.${targetName}.node.services or null)).pppoe or null);
  pppoePeerTargetsFor = role: interface:
    builtins.filter
      (
        targetName:
        let
          service = pppoeServiceForTarget targetName;
          peer = attrsOrEmpty (service.${role} or null);
        in
        peer != { } && (peer.interface or null) == interface
      )
      (sortedNames realizationIndex.targetDefs);
  buildRuntimeTarget =
    nodeName:
    let
      nodePath = "${sitePath}.nodes.${nodeName}";
      nodeAttrs = requireAttrs nodePath nodes.${nodeName};
      nodeRoleRaw = nodeAttrs.role or null;
      nodeRole = if builtins.isString nodeRoleRaw then nodeRoleRaw else "";
      isBgpRouter = routingMode == "bgp" && isNonEmptyString nodeRole && hasAttr nodeRole routerRoleSet;
      logical = {
        enterprise = enterpriseName;
        site = siteName;
        name = nodeName;
      };
      logicalId = logicalKey logical;
      realizedTarget = hasAttr logicalId realizationIndex.byLogical;
      targetId = if realizedTarget then realizationIndex.byLogical.${logicalId} else nodeName;
      targetDef = if realizedTarget then realizationIndex.targetDefs.${targetId} else null;
      targetHostName =
        if realizedTarget then
          requireString "${targetDef.nodePath}.host" (targetDef.node.host or null)
        else
          null;
      targetPlatform =
        if realizedTarget then
          requireString "${targetDef.nodePath}.platform" (targetDef.node.platform or null)
        else
          null;
      portBindings = if realizedTarget then targetDef.portBindings else defaultPortBindings;
      nodeInterfaces = requireAttrs "${nodePath}.interfaces" (nodeAttrs.interfaces or null);
      explicitEntries = builtins.map (
        ifName:
        buildExplicitInterfaceEntry {
          inherit
            nodeName
            nodeRole
            ifName
            portBindings
            targetDef
            targetHostName
            targetId
            realizedTarget
            ;
          iface = nodeInterfaces.${ifName};
        }
      ) (sortedNames nodeInterfaces);
      explicitOverlayNames =
        builtins.filter
          (overlayName: overlayName != null)
          (builtins.map
            (ifName:
              let
                iface = attrsOrEmpty nodeInterfaces.${ifName};
              in
              if (iface.kind or null) == "overlay" then iface.overlay or null else null)
            (sortedNames nodeInterfaces));
      uplinkAttrs = if builtins.isAttrs (nodeAttrs.uplinks or null) then nodeAttrs.uplinks else { };
      syntheticEntries =
        builtins.map
          (
            uplinkName:
            buildSyntheticUplinkInterfaceEntry {
              inherit
                nodeName
                uplinkName
                portBindings
                targetHostName
                targetId
                realizedTarget
                nodeRole
                targetDef
                ;
              uplinkValue = uplinkAttrs.${uplinkName};
            }
          )
          (
            builtins.filter (
              uplinkName:
              !(builtins.elem uplinkName overlayNames) && !hasExplicitWANForUplink nodeInterfaces uplinkName
            ) (sortedNames uplinkAttrs)
          );
      inventoryOverlayEntries =
        builtins.map
          (overlayName:
            let
              entryName = "overlay-${overlayName}";
              _noCollision =
                if builtins.hasAttr entryName nodeInterfaces || builtins.hasAttr entryName uplinkAttrs then
                  failInventory
                    "inventory.controlPlane.sites.${enterpriseName}.${siteName}.overlays.${overlayName}.runtimeNodes.${nodeName}"
                    "FS-267-HDS-010-SDS-010-SMS-010: inventory overlay runtime adapter '${entryName}' collides with an existing forwarding-model interface or uplink"
                else
                  true;
            in
            builtins.seq _noCollision (
              buildInventoryOverlayRuntimeAdapterEntry {
                inherit nodeName nodeRole targetId overlayName;
                overlayCfg = siteOverlays.${overlayName};
              }
            ))
          (
            builtins.filter
              (overlayName:
                let
                  runtimeNodes = attrsOrEmpty ((attrsOrEmpty siteOverlays.${overlayName}).runtimeNodes or null);
                in
                !(builtins.elem overlayName explicitOverlayNames)
                && builtins.isAttrs (runtimeNodes.${nodeName} or null))
              (sortedNames siteOverlays)
          );
      loopback = requireAttrs "${nodePath}.loopback" (nodeAttrs.loopback or null);
      runtimeInterfacesBase0 = addOverlayReachabilityVia (addOverlayUnderlayEndpointRoutes nodeRole (
        builtins.listToAttrs (explicitEntries ++ syntheticEntries ++ inventoryOverlayEntries)
      ));
      overlayMtuFor =
        overlayName:
        let
          # An overlay interface may exist on a runtime target without any
          # overlay provider configuration (for example a canonical/forwarding
          # fixture that carries overlay interfaces but no overlays config).
          # Such an overlay has no provider contract and therefore no tunnel
          # MTU; the lookup must not throw on the missing attribute.
          overlayCfg = attrsOrEmpty (siteOverlays.${overlayName} or null);
          providerContract = attrsOrEmpty (overlayCfg.providerContract or null);
          generatedPeer = attrsOrEmpty ((attrsOrEmpty (providerContract.profile or null)).generatedPeer or null);
          mtu = generatedPeer.mtu or null;
        in
        if builtins.isInt mtu && mtu > 0 then mtu else null;
      # THE PROVIDER-CREATED DEVICE NAME IS AN INVENTORY FACT, EVEN WHEN THE
      # OVERLAY INTERFACE ITSELF COMES FROM THE MODEL.
      #
      # An overlay interface can arrive from two places: the inventory
      # (`runtimeNodes.<node>.service.interface`, the device the provider daemon
      # actually creates) or the forwarding model's explicit overlay entries. The
      # inventory adapter above is only used for the second case, so a model
      # overlay interface carried the model's entry name (`overlay-east-west`) as
      # `runtimeIfName` while the inventory declared `nebula1`. The renderer then
      # waited for a device no daemon creates, every overlay route silently never
      # installed, and the name was not even the provider's
      # (`providerDevice` was absent).
      #
      # The inventory owns this name. Stamp it here for every overlay entry whose
      # node has an inventory runtime record, without touching the model's
      # classification (sourceKind, adapterClass, hostFacing, ...).
      inventoryOverlayService =
        overlayName:
        let
          runtimeNodes = attrsOrEmpty ((attrsOrEmpty (siteOverlays.${overlayName} or null)).runtimeNodes or null);
          runtimeNode = attrsOrEmpty (runtimeNodes.${nodeName} or null);
          service = attrsOrEmpty (runtimeNode.service or null);
          ifName = service.interface or null;
        in
        if isNonEmptyString ifName then
          {
            inherit ifName;
            serviceName = service.name or null;
            provider = (attrsOrEmpty (siteOverlays.${overlayName} or null)).provider or null;
          }
        else
          null;
      runtimeInterfacesBase = builtins.mapAttrs (
        _ifName: iface:
        let
          overlayName = iface.overlay or null;
          mtu = if builtins.isString overlayName && !(iface ? mtu) then overlayMtuFor overlayName else null;
          inventoryService =
            if builtins.isString overlayName then inventoryOverlayService overlayName else null;
        in
        (
          if mtu != null then iface // { inherit mtu; } else iface
        )
        // lib.optionalAttrs (inventoryService != null) (
          {
            runtimeIfName = inventoryService.ifName;
            renderedIfName = inventoryService.ifName;
            providerDevice = inventoryService.ifName;
          }
          // lib.optionalAttrs (isNonEmptyString (inventoryService.serviceName or null)) {
            runtimeService = inventoryService.serviceName;
          }
          // lib.optionalAttrs (isNonEmptyString (inventoryService.provider or null)) {
            inherit (inventoryService) provider;
          }
        )
      ) runtimeInterfacesBase0;
      # FS-255: an uplink that only carries a modeled provider tunnel is that
      # tunnel's adapter, not the core's egress-facing host attachment -- the
      # physical carriage for the tunnel is the `underlayAccess` tenant port.
      # The tunnel identity is the overlay runtime adapter present on this
      # target (`overlay-<name>`), whether the overlay came from the model or
      # from the inventory; the uplink that shares that name carries it.
      overlayRuntimeNames = builtins.map
        (n: builtins.substring 8 (builtins.stringLength n - 8) n)
        (builtins.filter (n: lib.hasPrefix "overlay-" n && builtins.stringLength n > 8) (builtins.attrNames runtimeInterfacesBase));
      hasBoundTenantCarriage = builtins.any
        (i:
          (i.sourceKind or null) == "tenant"
          && (i.binderSourceAudit.sourceClass or null) == "public-inventory")
        (builtins.attrValues runtimeInterfacesBase);
      runtimeInterfacesMarked = builtins.mapAttrs (
        _name: iface:
        let
          uplinkName = iface.sourceInterface or iface.upstream or null;
        in
        if
          (iface.sourceKind or null) == "wan"
          && uplinkName != null
          && builtins.elem uplinkName overlayRuntimeNames
          && hasBoundTenantCarriage
        then
          iface // { providerOverlay = uplinkName; }
        else
          iface
      ) runtimeInterfacesBase;
      # FS-255: a core's host surfaces are the modeled ones. Nothing here
      # synthesizes a second surface from the ingress p2p -- a core that models
      # neither a local exit nor an `underlayAccess` carriage attachment has one
      # leg, and that is a cardinality error to report, not something to paper
      # over with a host adapter record that no host has.
      runtimeOriginEgressContract = runtimeOriginEgress.contractFor {
        inherit nodeRole uplinkAttrs loopback;
        interfaces = runtimeInterfacesMarked;
        egressIntent = nodeAttrs.egressIntent or null;
      };
      runtimeInterfaces = runtimeOriginEgress.applyToInterfaces runtimeOriginEgressContract runtimeInterfacesMarked;
      routeFilteredRuntimeInterfaces =
        if isBgpRouter then
          lib.mapAttrs (
            _: iface: iface // { routes = filterRoutesForBgp (iface.routes or { }); }
          ) runtimeInterfaces
        else
          runtimeInterfaces;
      pppoeService = if realizedTarget then pppoeServiceForTarget targetId else { };
      pppoeServer = attrsOrEmpty (pppoeService.server or null);
      pppoeClient = attrsOrEmpty (pppoeService.client or null);
      pppoeServiceRole =
        if pppoeServer != { } then
          "server"
        else if pppoeClient != { } then
          "client"
        else
          null;
      pppoeServiceConfig =
        if pppoeServiceRole == "server" then
          pppoeServer
        else if pppoeServiceRole == "client" then
          pppoeClient
        else
          { };
      pppoeServiceInterface = pppoeServiceConfig.interface or null;
      pppoeServicePortBinding =
        if isNonEmptyString pppoeServiceInterface && hasAttr pppoeServiceInterface portBindings.byServiceInterface then
          portBindings.byServiceInterface.${pppoeServiceInterface}
        else
          null;
      pppoeTaxonomy =
        { ifacePath
        , ifName
        , sourceKind
        , backingRef
        , portBinding ? null
        ,
        }:
        interfaceTaxonomy.taxonomyFor {
          inherit
            ifacePath
            ifName
            sourceKind
            backingRef
            nodeRole
            targetDef
            portBinding
            overlayProvisioning
            ;
          fabricLinkBinding = null;
        };
      pppoeHandoffInterfaceEntry =
        if pppoeServiceRole == null || pppoeServicePortBinding == null then
          null
        else if hasAttr pppoeServiceInterface routeFilteredRuntimeInterfaces then
          failInventory
            "${targetDef.nodePath}.ports.${pppoeServicePortBinding.sourcePortName or pppoeServiceInterface}.serviceInterface"
            "PPPoE service interface port must not collide with a forwarding-model interface"
        else
          let
            sourcePortName = pppoeServicePortBinding.sourcePortName or pppoeServiceInterface;
            backingRef = {
              kind = "service-interface";
              id = "service-interface::${targetId}::${pppoeServiceInterface}";
              name = pppoeServiceInterface;
              service = "pppoe";
              serviceRole = pppoeServiceRole;
            };
            taxonomyFields = pppoeTaxonomy {
              ifacePath = "${targetDef.nodePath}.ports.${sourcePortName}";
              ifName = pppoeServiceInterface;
              sourceKind = "pppoe-handoff";
              inherit backingRef;
              portBinding = pppoeServicePortBinding;
            };
          in
          {
            name = pppoeServiceInterface;
            value = {
              runtimeTarget = targetId;
              logicalNode = nodeName;
              sourceInterface = pppoeServiceInterface;
              sourceKind = "pppoe-handoff";
              runtimeIfName = pppoeServicePortBinding.runtimeIfName;
              renderedIfName = pppoeServicePortBinding.runtimeIfName;
              addr4 = null;
              addr6 = null;
              routes = {
                ipv4 = [ ];
                ipv6 = [ ];
              };
              inherit backingRef;
              pppoe = {
                role = pppoeServiceRole;
                serviceInterface = pppoeServiceInterface;
              };
              attach = pppoeServicePortBinding.attach;
            }
            // taxonomyFields
            // (if isNonEmptyString (pppoeServicePortBinding.adapterName or null) then { adapterName = pppoeServicePortBinding.adapterName; } else { })
            // binderSourceAudit.make {
              path = "${targetDef.nodePath}.ports.${sourcePortName}";
              field = "effectiveRuntimeRealization.interfaces.${pppoeServiceInterface}";
              binderSourceClass = "public-inventory";
              binderSourcePath = "${targetDef.nodePath}.ports.${sourcePortName}";
              upstreamBehaviorRef = "${targetDef.nodePath}.services.pppoe.${pppoeServiceRole}";
            };
          };
      pppoeSessionInterfaceEntry =
        if pppoeServer != { } then
          let
            peerTargetName = firstOrNull (pppoePeerTargetsFor "client" pppoeServer.interface);
            peerClient =
              if peerTargetName == null then { } else attrsOrEmpty ((pppoeServiceForTarget peerTargetName).client or null);
            runtimeInterface = peerClient.runtimeInterface or null;
            providerAddress = stripPrefixLength (pppoeServer.providerAddress or "");
            customerAddress = stripPrefixLength (pppoeServer.customerAddress or "");
          in
          if !(isNonEmptyString runtimeInterface) then
            null
          else
            let
              backingRef = {
                kind = "pppoe-session";
                id = "pppoe-session::${targetId}::${runtimeInterface}";
                name = pppoeServer.interface;
                peerRuntimeTarget = peerTargetName;
              };
              taxonomyFields = pppoeTaxonomy {
                ifacePath = "${targetDef.nodePath}.services.pppoe.server";
                ifName = runtimeInterface;
                sourceKind = "pppoe-session";
                inherit backingRef;
              };
            in
            {
              name = runtimeInterface;
              value = {
                runtimeTarget = targetId;
                logicalNode = nodeName;
                sourceInterface = runtimeInterface;
                sourceKind = "pppoe-session";
                runtimeIfName = runtimeInterface;
                renderedIfName = runtimeInterface;
                addr4 = "${providerAddress}/32";
                routes = {
                  ipv4 = [
                    {
                      dst = "${customerAddress}/32";
                      proto = "pppoe-session";
                      intent = {
                        kind = "connected-reachability";
                        source = "pppoe-server-session";
                      };
                    }
                  ];
                  ipv6 = [ ];
                };
                inherit backingRef;
                ipv4 = {
                  address = "${providerAddress}/32";
                  peer = "${customerAddress}/32";
                };
                pppoe = {
                  role = "server";
                  serviceInterface = pppoeServer.interface;
                  peerRuntimeTarget = peerTargetName;
                };
              } // taxonomyFields // binderSourceAudit.make {
                path = "${targetDef.nodePath}.services.pppoe.server";
                field = "effectiveRuntimeRealization.interfaces.${runtimeInterface}";
                binderSourceClass = "public-inventory";
                binderSourcePath = "${targetDef.nodePath}.services.pppoe.server";
                upstreamBehaviorRef = "${targetDef.nodePath}.services.pppoe.server";
              };
            }
        else if pppoeClient != { } then
          let
            peerTargetName = firstOrNull (pppoePeerTargetsFor "server" pppoeClient.interface);
            peerServer =
              if peerTargetName == null then { } else attrsOrEmpty ((pppoeServiceForTarget peerTargetName).server or null);
            runtimeInterface = pppoeClient.runtimeInterface or null;
            providerAddress = stripPrefixLength (peerServer.providerAddress or "");
            customerAddress = stripPrefixLength (peerServer.customerAddress or "");
          in
          if !(isNonEmptyString runtimeInterface) || peerServer == { } then
            null
          else
            let
              backingRef = {
                kind = "pppoe-session";
                id = "pppoe-session::${targetId}::${runtimeInterface}";
                name = pppoeClient.interface;
                peerRuntimeTarget = peerTargetName;
              };
              taxonomyFields = pppoeTaxonomy {
                ifacePath = "${targetDef.nodePath}.services.pppoe.client";
                ifName = runtimeInterface;
                sourceKind = "pppoe-session";
                inherit backingRef;
              };
            in
            {
              name = runtimeInterface;
              value = {
                runtimeTarget = targetId;
                logicalNode = nodeName;
                sourceInterface = runtimeInterface;
                sourceKind = "pppoe-session";
                runtimeIfName = runtimeInterface;
                renderedIfName = runtimeInterface;
                addr4 = "${customerAddress}/32";
                routes = {
                  ipv4 =
                    [
                      {
                        dst = "${providerAddress}/32";
                        proto = "pppoe-session";
                        intent = {
                          kind = "connected-reachability";
                          source = "pppoe-client-session";
                        };
                      }
                    ]
                    ++ lib.optional ((pppoeClient.defaultRoute or false) == true) {
                      dst = "0.0.0.0/0";
                      proto = "pppoe-session";
                      intent = {
                        kind = "default-reachability";
                        source = "pppoe-client-session";
                      };
                    };
                  ipv6 = [ ];
                };
                inherit backingRef;
                ipv4 = {
                  address = "${customerAddress}/32";
                  peer = "${providerAddress}/32";
                };
                pppoe = {
                  role = "client";
                  serviceInterface = pppoeClient.interface;
                  peerRuntimeTarget = peerTargetName;
                };
              } // taxonomyFields // binderSourceAudit.make {
                path = "${targetDef.nodePath}.services.pppoe.client";
                field = "effectiveRuntimeRealization.interfaces.${runtimeInterface}";
                binderSourceClass = "public-inventory";
                binderSourcePath = "${targetDef.nodePath}.services.pppoe.client";
                upstreamBehaviorRef = "${targetDef.nodePath}.services.pppoe.client";
              };
            }
        else
          null;
      effectiveRuntimeInterfacesWithPppoeHandoff =
        if pppoeHandoffInterfaceEntry == null then
          routeFilteredRuntimeInterfaces
        else
          routeFilteredRuntimeInterfaces // { ${pppoeHandoffInterfaceEntry.name} = pppoeHandoffInterfaceEntry.value; };
      effectiveRuntimeInterfacesUnfiltered =
        if pppoeSessionInterfaceEntry == null then
          effectiveRuntimeInterfacesWithPppoeHandoff
        else
          effectiveRuntimeInterfacesWithPppoeHandoff // { ${pppoeSessionInterfaceEntry.name} = pppoeSessionInterfaceEntry.value; };
      removeDefaultRoutesOnPppoeCoreP2ps =
        ifaces:
        let
          pppoeLinkNames = builtins.listToAttrs (
            builtins.filter (e: e != null) (
              builtins.map (targetName:
                let
                  svc = pppoeServiceForTarget targetName;
                  linkName = (svc.client or {}).interface or (svc.server or {}).interface or null;
                in
                if isNonEmptyString linkName then { name = linkName; value = true; } else null
              ) (sortedNames realizationIndex.targetDefs)
            )
          );
        in
        pppoeDefaultRouteFilter.filter {
          inherit
            targetId
            nodeName
            nodePath
            pppoeLinkNames
            ifaces
            ;
        };
      addDefaultViaDownstreamSelector =
        ifaces:
        let
          hasPppoeService =
            (pppoeServiceForTarget targetId) != {};
          downstreamSelectorNodeName = sitePath + ".nodes." + "downstream-selector";
          isDownstreamSelectorP2p = iface:
            (iface.sourceKind or "") == "p2p"
            && (let
                  lane = iface.backingRef.lane or {};
                  kind = lane.kind or null;
                in kind == "access-edge" || kind == "access")
            && nodeRole != "downstream-selector";
          peerAddr = iface:
            let
              addr = iface.addr4 or "";
              parts = lib.splitString "/" addr;
              addrStr = if builtins.length parts >= 1 then builtins.elemAt parts 0 else "";
              addrOctets = lib.splitString "." addrStr;
            in
            if builtins.length addrOctets != 4 then null
            else
              let
                lastOctet = builtins.elemAt addrOctets 3;
                lastInt = lib.toInt (if lastOctet == "" then "0" else lastOctet);
                peerInt = if lib.mod lastInt 2 == 0 then lastInt + 1 else lastInt - 1;
                peerOctets = builtins.genList (i:
                  if i == 3 then toString peerInt
                  else builtins.elemAt addrOctets i
                ) 4;
              in builtins.concatStringsSep "." peerOctets;
          peerAddr6 = iface:
            let
              addr = iface.addr6 or "";
              parsed = builtins_ipam.splitCIDR addr;
              addrParsed = if parsed != null then builtins_ipam.parseIPv6 parsed.addr else null;
            in
            if addrParsed == null then null
            else
              let
                peerHextets = builtins.genList
                  (idx:
                    if idx == 7 then
                      if lib.mod (builtins.elemAt addrParsed 7) 2 == 0 then
                        (builtins.elemAt addrParsed 7) + 1
                      else
                        (builtins.elemAt addrParsed 7) - 1
                    else
                      builtins.elemAt addrParsed idx
                  )
                  8;
              in builtins_ipam.renderIPv6 peerHextets;
          addDefaultRoute = iface:
            let
              routes = iface.routes or {};
              ipv4 = (routes.ipv4 or []) ++
                lib.optional (peerAddr iface != null) {
                  dst = "0.0.0.0/0";
                  proto = "default";
                  intent.kind = "default-reachability";
                  via4 = peerAddr iface;
                };
              ipv6 = (routes.ipv6 or []) ++
                lib.optional (peerAddr6 iface != null) {
                  dst = "::/0";
                  proto = "default";
                  intent.kind = "default-reachability";
                  via6 = peerAddr6 iface;
                };
            in
            iface // { routes = routes // { inherit ipv4 ipv6; }; };
        in
        if !hasPppoeService then ifaces
        else
          builtins.mapAttrs (_: iface:
            if isDownstreamSelectorP2p iface then addDefaultRoute iface else iface
          ) ifaces;
      pppoeDefaultRouteFilterResult =
        removeDefaultRoutesOnPppoeCoreP2ps effectiveRuntimeInterfacesUnfiltered;
      effectiveRuntimeInterfaces =
        addDefaultViaDownstreamSelector pppoeDefaultRouteFilterResult.interfaces;
      runtimeDiagnostics =
        if pppoeDefaultRouteFilterResult.diagnostics == [ ] then
          { }
        else
          {
            providerHandoffFabricEgress = pppoeDefaultRouteFilterResult.diagnostics;
          };
      placement =
        if realizedTarget then
          {
            kind = "inventory-realization";
            target = targetId;
            host = targetHostName;
            platform = targetPlatform;
          } // binderSourceAudit.make {
            path = "${nodePath}.placement";
            field = "placement";
            binderSourceClass = "public-inventory";
            binderSourcePath = targetDef.nodePath;
            upstreamBehaviorRef = nodePath;
          }
        else
          {
            kind = "logical-node";
            target = nodeName;
          };
      runtimeContainers = resolveRuntimeContainers {
        inherit
          nodePath
          nodeName
          realizedTarget
          targetId
          targetDef
          nodeAttrs
          ;
      };
      runtimeServicesResult = buildServices {
        inherit
          nodePath
          nodeName
          nodeAttrs
          realizedTarget
          targetDef
          loopback
          runtimeOriginEgressContract
          ;
      };
      runtimeStatePolicy =
        if realizedTarget && builtins.isAttrs (targetDef.node.statePolicy or null) then
          targetDef.node.statePolicy
        else if realizedTarget && builtins.isAttrs (targetDef.node.state or null) then
          targetDef.node.state
        else
          { };
      value = buildValue {
        inherit
          nodePath
          nodeName
          nodeAttrs
          logical
          isBgpRouter
          placement
          loopback
          nodeRole
          runtimeContainers
          runtimeOriginEgressContract
          runtimeStatePolicy
          runtimeDiagnostics
          ;
        # FS-322: resolving a selection to the selected scope's offered
        # prefixes needs the sibling nodes, not only this target's attrs.
        peerNodeAttrs = nodes;
        effectiveRuntimeInterfaces =
          # The core egress surface is synthesized earlier from the modeled
          # egress intent; runtimeInterfaces already carries it and the
          # runtime-origin preferred source.
          effectiveRuntimeInterfaces;
        hasRuntimeServices = runtimeServicesResult.present;
        runtimeServices = runtimeServicesResult.value;
      };
    in
    {
      name = targetId;
      value = value;
    };
in
buildRuntimeTarget
