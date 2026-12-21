{ lib
, helpers
, common
, ipam
, resolveAccessAdvertisements
, resolvePolicyEndpointBindings
, resolveFirewallIntent
, sitePath
, siteAttrs
, siteOverlays
, attachments
, domains
, realizationIndex
, endpointInventoryIndex
, routedPrefixesByTenant
, dnsServiceRouteSpecs
, providerEndpointForServiceProvider
, providerTenantsForServiceProvider
, policyDerivedDnsAllowedClassesForListeners
, policyDerivedDnsForwardersForListeners
, policyDerivedDnsUpstreamRecordsForListeners
, normalizeRuntimeTargetRoutes
, normalizeRuntimeTargetRoutesAfterPolicyComplements
, normalizedRuntimeTargets
, emulationSubnets ? [ ]
,
}:

let
  inherit (common) uniqueStrings;

  resolvedAccessAdvertisements =
    resolveAccessAdvertisements {
      inherit sitePath siteAttrs realizationIndex endpointInventoryIndex routedPrefixesByTenant;
      runtimeTargets = normalizedRuntimeTargets;
    };

  bindAccessRaPathMtu = import ../../ControlModule/runtime-targets/access-ra-path-mtu.nix {
    inherit lib;
  };

  bindAccessOverlayPathMtu = import ../../ControlModule/runtime-targets/access-overlay-path-mtu.nix {
    inherit lib ipam siteOverlays;
  };

  accessAdvertisements =
    (bindAccessRaPathMtu normalizedRuntimeTargets).bindAdvertisements (
      bindAccessOverlayPathMtu.bindAdvertisements resolvedAccessAdvertisements
    );

  policyEndpointBindings =
    resolvePolicyEndpointBindings {
      inherit sitePath siteAttrs attachments domains;
      runtimeTargets = normalizedRuntimeTargets;
    };

  dnsServiceUplinks = import ../../ControlModule/dns-policy/service-uplinks.nix {
    inherit lib uniqueStrings dnsServiceRouteSpecs;
    allowedRelations = (siteAttrs.communicationContract or { }).allowedRelations or [ ];
  };

  resolvedServices = import ./services.nix {
    inherit
      lib
      helpers
      common
      uniqueStrings
      policyEndpointBindings
      providerEndpointForServiceProvider
      providerTenantsForServiceProvider
      sitePath
      ;
    runtimeTargets = normalizedRuntimeTargets;
    inherit (dnsServiceUplinks)
      preferredDnsUplinksByRelationForService
      preferredDnsUplinksForService
      ;
  };

  finalizeRuntimeTargets = import ../../ControlModule/runtime-targets/finalize.nix {
    inherit
      lib
      helpers
      common
      ipam
      policyDerivedDnsAllowedClassesForListeners
      policyDerivedDnsForwardersForListeners
      policyDerivedDnsUpstreamRecordsForListeners
      ;
  };

  runtimeTargetsForFirewall =
    finalizeRuntimeTargets {
      inherit accessAdvertisements;
      firewallIntent = {
        natByTarget = { };
        forwardingByTarget = { };
      };
      inherit normalizedRuntimeTargets;
    };

  firewallIntent =
    resolveFirewallIntent {
      services = resolvedServices;
      inherit sitePath siteAttrs policyEndpointBindings routedPrefixesByTenant;
      runtimeTargets = runtimeTargetsForFirewall;
    };

  routeDnsServiceReachability = import ../../ControlModule/runtime-targets/dns-service-routes.nix {
    inherit lib common ipam;
  };

  routeAugmentedRuntimeTargets =
    routeDnsServiceReachability {
      inherit firewallIntent normalizedRuntimeTargets;
      services = resolvedServices;
    };

  runtimeTargetsWithIntent =
    finalizeRuntimeTargets {
      inherit accessAdvertisements firewallIntent;
      normalizedRuntimeTargets = routeAugmentedRuntimeTargets;
    };

  addPublicIngressRoutes = import ../../ControlModule/runtime-targets/public-ingress-routes.nix {
    inherit lib common;
  };

  runtimeTargetsWithPublicIngressRoutes = addPublicIngressRoutes runtimeTargetsWithIntent;

  addCoreTenantReturnRoutes = import ./core-tenant-return-routes.nix { inherit lib; };

  # ── Emulation subnet route injection ──
  # Per SMS-012: "CPM shall generate selector routes, nftables allow rules, and
  # policy-routing lane entries for emulation subnets using the same fabric-chain
  # path as tenant/transit subnets."
  #
  # Emulation subnets come from HAT inventory emulation declarations and are
  # explicitly marked as non-production. URS L231 authorizes "explicit lab
  # realization" for ISP-emulation address ranges.
  addEmulationSubnetFabricRoutes =
    rtAttrs:
    if emulationSubnets == [ ] then
      rtAttrs
    else
      let
        fabricRoles = [ "downstream-selector" "policy" "upstream-selector" ];
        # Compute peer IPv4 address from a /31 interface address.
        peer4For = addr4:
          let
            octets = lib.splitString "." (builtins.head (lib.splitString "/" addr4));
            addr = builtins.map (builtins.fromJSON) octets;
          in
          if builtins.length addr != 4 then null
          else
            let
              lastOctet = builtins.elemAt addr 3;
              peerLast = if lib.mod lastOctet 2 == 0 then lastOctet + 1 else lastOctet - 1;
            in
            "${builtins.elemAt addr 0}.${builtins.elemAt addr 1}.${builtins.elemAt addr 2}.${builtins.toString peerLast}";
        isFabricP2p = iface:
          (iface.sourceKind or "") == "p2p"
          && ((iface.backingRef or { }).lane or { }).uplink or "" != "wan";
        emulationRoutesFor = peer4:
          builtins.map
            (subnet: {
              dst = subnet;
              proto = "emulation";
              via4 = peer4;
              intent = {
                kind = "emulation-reachability";
                source = "hat-emulation-subnet";
              };
              emulationSubnet = true;
            })
            emulationSubnets;
        augmentTarget = targetName: target:
          let
            role = target.role or "";
            interfaces = (target.effectiveRuntimeRealization or { }).interfaces or { };
          in
          if !(builtins.elem role fabricRoles) then
            target
          else
            let
              updatedInterfaces =
                builtins.mapAttrs
                  (ifName: iface:
                    if !(isFabricP2p iface) then
                      iface
                    else
                      let
                        peer4 = peer4For (iface.addr4 or "");
                        routes = iface.routes or { };
                        newRoutes = if peer4 == null then [ ] else emulationRoutesFor peer4;
                        ipv4 = (routes.ipv4 or [ ]) ++ newRoutes;
                        ipv6 = routes.ipv6 or [ ];
                      in
                      iface // { routes = routes // { inherit ipv4 ipv6; }; }
                  )
                  interfaces;
            in
            target // {
              effectiveRuntimeRealization =
                (target.effectiveRuntimeRealization or { }) // {
                  interfaces = updatedInterfaces;
                };
            };
      in
      builtins.mapAttrs augmentTarget rtAttrs;

  # ── Provider-network route injection ──
  # Scan ALL runtime-target services for provider handoff addressing
  # (providerAddress / customerAddress fields at the server or service level).
  # PPPoE is one input source; any future provider handoff type that supplies
  # these fields gets fabric routes automatically.
  #
  # Derive /24 provider-network prefixes and collect /32 host routes, then
  # inject them onto fabric chain P2P interfaces so selectors can reach the
  # provider handoff network through the provider-handoff access nodes.
  #
  # Per URS L229: "the reference SAT lab shall realize upstream-emulation cases
  # with VLAN 11 through VLAN 20 as ISP-emulation handoff networks using the
  # TEST-NET-3 documentation IPv4 range, 203.0.113.0/24."
  addProviderSubnetFabricRoutes =
    rtAttrs:
    let
      # Collect provider network prefixes from all services that have
      # providerAddress / customerAddress handoff fields.
      providerSubnetSet =
        builtins.foldl'
          (acc: targetName:
            let
              target = rtAttrs.${targetName} or { };
              services = target.services or { };
              # Scan every service on this target for handoff addresses.
              # A service may expose providerAddress directly or via a
              # server/client sub-record (e.g. pppoe.server.providerAddress).
              scanService = svcAcc: svcName:
                let
                  svc = services.${svcName} or { };
                  server = svc.server or { };
                  client = svc.client or { };
                  providerAddr =
                    svc.providerAddress or server.providerAddress or "";
                  customerAddr =
                    svc.customerAddress or server.customerAddress or client.customerAddress or "";
                  deriveProviderSubnet = addr:
                    let
                      octets = lib.splitString "." addr;
                    in
                    if builtins.length octets >= 3 then
                      let
                        network = "${builtins.elemAt octets 0}.${builtins.elemAt octets 1}.${builtins.elemAt octets 2}.0/24";
                      in
                      svcAcc // { ${network} = true; }
                    else
                      svcAcc;
                  accWithProvider =
                    if providerAddr != "" then deriveProviderSubnet providerAddr else svcAcc;
                in
                if customerAddr != "" then deriveProviderSubnet customerAddr else accWithProvider;
            in
            builtins.foldl' scanService acc (builtins.attrNames services))
          { }
          (builtins.attrNames rtAttrs);
      providerSubnets = builtins.attrNames providerSubnetSet;
      # Also collect /32 host routes for provider and customer addresses
      providerHostSet =
        builtins.foldl'
          (acc: targetName:
            let
              target = rtAttrs.${targetName} or { };
              services = target.services or { };
              scanService = svcAcc: svcName:
                let
                  svc = services.${svcName} or { };
                  server = svc.server or { };
                  client = svc.client or { };
                  providerAddr =
                    svc.providerAddress or server.providerAddress or "";
                  customerAddr =
                    svc.customerAddress or server.customerAddress or client.customerAddress or "";
                  accWithProvider =
                    if providerAddr != "" then svcAcc // { "${providerAddr}/32" = true; } else svcAcc;
                in
                if customerAddr != "" then accWithProvider // { "${customerAddr}/32" = true; } else accWithProvider;
            in
            builtins.foldl' scanService acc (builtins.attrNames services))
          { }
          (builtins.attrNames rtAttrs);
      providerHosts = builtins.attrNames providerHostSet;
      allProviderPrefixes = providerSubnets ++ providerHosts;
      # IPv6: collect provider IPv6 prefixes from providerAddress6 / customerAddress6
      providerSubnetSet6 =
        builtins.foldl'
          (acc: targetName:
            let
              target = rtAttrs.${targetName} or { };
              services = target.services or { };
              scanService = svcAcc: svcName:
                let
                  svc = services.${svcName} or { };
                  server = svc.server or { };
                  client = svc.client or { };
                  providerAddr6 =
                    svc.providerAddress6 or server.providerAddress6 or "";
                  customerAddr6 =
                    svc.customerAddress6 or server.customerAddress6 or client.customerAddress6 or "";
                  deriveProviderSubnet6 = addr:
                    let
                      parsed = ipam.splitCIDR addr;
                      addr6Parsed = if parsed != null then ipam.parseIPv6 parsed.addr else null;
                    in
                    if addr6Parsed == null then svcAcc
                    else
                      let
                        networkHextets = builtins.genList
                          (i: if i < 4 then builtins.elemAt addr6Parsed i else 0)
                          8;
                        network = "${ipam.renderIPv6 networkHextets}/64";
                      in
                      svcAcc // { ${network} = true; };
                  accWithProvider6 =
                    if providerAddr6 != "" then deriveProviderSubnet6 providerAddr6 else svcAcc;
                in
                if customerAddr6 != "" then deriveProviderSubnet6 customerAddr6 else accWithProvider6;
            in
            builtins.foldl' scanService acc (builtins.attrNames services))
          { }
          (builtins.attrNames rtAttrs);
      providerSubnets6 = builtins.attrNames providerSubnetSet6;
      providerHostSet6 =
        builtins.foldl'
          (acc: targetName:
            let
              target = rtAttrs.${targetName} or { };
              services = target.services or { };
              scanService = svcAcc: svcName:
                let
                  svc = services.${svcName} or { };
                  server = svc.server or { };
                  client = svc.client or { };
                  providerAddr6 =
                    svc.providerAddress6 or server.providerAddress6 or "";
                  customerAddr6 =
                    svc.customerAddress6 or server.customerAddress6 or client.customerAddress6 or "";
                  # Normalize to /128 host route
                  normalize6 = addr:
                    if addr == "" then ""
                    else
                      let
                        parsed = ipam.splitCIDR addr;
                      in
                      if parsed == null then "${addr}/128"
                      else "${parsed.addr}/128";
                  accWithProvider6 =
                    if providerAddr6 != "" then svcAcc // { "${normalize6 providerAddr6}" = true; } else svcAcc;
                in
                if customerAddr6 != "" then accWithProvider6 // { "${normalize6 customerAddr6}" = true; } else accWithProvider6;
            in
            builtins.foldl' scanService acc (builtins.attrNames services))
          { }
          (builtins.attrNames rtAttrs);
      providerHosts6 = builtins.attrNames providerHostSet6;
      allProviderPrefixes6 = providerSubnets6 ++ providerHosts6;
    in
    if allProviderPrefixes == [ ] && allProviderPrefixes6 == [ ] then
      rtAttrs
    else
      let
        fabricRoles = [ "downstream-selector" "policy" "upstream-selector" ];
        peer4For = addr:
          let
            parts = lib.splitString "/" addr;
            addrStr = if builtins.length parts >= 1 then builtins.elemAt parts 0 else "";
            octets = lib.splitString "." addrStr;
          in
          if builtins.length octets != 4 then null
          else
            let
              lastOctet = builtins.elemAt octets 3;
              lastInt = lib.toInt (if lastOctet == "" then "0" else lastOctet);
              peerInt = if lib.mod lastInt 2 == 0 then lastInt + 1 else lastInt - 1;
              peerOctets = builtins.genList
                (i: if i == 3 then builtins.toString peerInt else builtins.elemAt octets i)
                4;
            in
            builtins.concatStringsSep "." peerOctets;
        peer6For = addr:
          let
            parsed = ipam.splitCIDR addr;
            addrParsed = if parsed != null then ipam.parseIPv6 parsed.addr else null;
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
            in
            ipam.renderIPv6 peerHextets;
        isFabricP2p = iface:
          (iface.sourceKind or "") == "p2p"
          && ((iface.backingRef or { }).lane or { }).uplink or "" != "wan";
        providerRoutesFor = peer4:
          builtins.map
            (prefix: {
              dst = prefix;
              proto = "provider";
              via4 = peer4;
              intent = {
                kind = "provider-reachability";
                source = "provider-network";
              };
            })
            allProviderPrefixes;
        providerRoutesFor6 = peer6:
          builtins.map
            (prefix: {
              dst = prefix;
              proto = "provider";
              via6 = peer6;
              intent = {
                kind = "provider-reachability";
                source = "provider-network";
              };
            })
            allProviderPrefixes6;
        augmentTarget = targetName: target:
          let
            role = target.role or "";
            interfaces = (target.effectiveRuntimeRealization or { }).interfaces or { };
          in
          if !(builtins.elem role fabricRoles) then
            target
          else
            let
              updatedInterfaces =
                builtins.mapAttrs
                  (ifName: iface:
                    if !(isFabricP2p iface) then
                      iface
                    else
                      let
                        peer4 = peer4For (iface.addr4 or "");
                        peer6 = peer6For (iface.addr6 or "");
                        routes = iface.routes or { };
                        newRoutes4 = if peer4 == null then [ ] else providerRoutesFor peer4;
                        newRoutes6 = if peer6 == null then [ ] else providerRoutesFor6 peer6;
                        ipv4 = (routes.ipv4 or [ ]) ++ newRoutes4;
                        ipv6 = (routes.ipv6 or [ ]) ++ newRoutes6;
                      in
                      iface // { routes = routes // { inherit ipv4 ipv6; }; }
                  )
                  interfaces;
            in
            target // {
              effectiveRuntimeRealization =
                (target.effectiveRuntimeRealization or { }) // {
                  interfaces = updatedInterfaces;
                };
            };
      in
      builtins.mapAttrs augmentTarget rtAttrs;

  # Apply emulation subnet routes AND provider subnet routes BEFORE core tenant
  # return routes so all augmentations compose correctly.
  runtimeTargetsWithEmulation = addEmulationSubnetFabricRoutes runtimeTargetsWithPublicIngressRoutes;
  runtimeTargetsWithProvider = addProviderSubnetFabricRoutes runtimeTargetsWithEmulation;

  normalizedFinalRuntimeTargets =
    # Final pass: normalize (which dedupes route identity, FS-315) after every
    # augmentation so no two identical routes survive on one interface/lane.
    builtins.mapAttrs
      (_targetName:
        target:
        normalizeRuntimeTargetRoutes (
          normalizeRuntimeTargetRoutesAfterPolicyComplements target
        ))
      (addCoreTenantReturnRoutes runtimeTargetsWithProvider);

  # FS-540 / FS-315: the policy point carries the
  # selected exit default in its own policy lane, complemented from the peer
  # end of the same modeled link (never inferred from names or order).
  accessBehaviors =
    builtins.mapAttrs
      (_name: node:
        if builtins.isList (node.behaviors or null) then node.behaviors else [ ])
      (common.attrsOrEmpty (siteAttrs.nodes or null));

  addPolicyLaneDefaults = import ../../ControlModule/runtime-targets/policy-lane-defaults.nix {
    inherit lib common ipam accessBehaviors;
  };

  relocateRoutesToGatewayOwner =
    (import ./normalize-runtime-routes.nix {
      inherit lib common attachments;
    }).relocateRoutesToGatewayOwner;

  runtimeTargetsWithPolicyDefaultsRaw = addPolicyLaneDefaults normalizedFinalRuntimeTargets;

  # Move each default route to the p2p interface that owns its modeled next hop
  # (FS-315): networkd rejects a gateway that is not on the interface subnet,
  # and FRR static routes must be installed on the carrier interface.
  runtimeTargetsWithPolicyDefaults =
    builtins.mapAttrs (_targetName: target: relocateRoutesToGatewayOwner target)
      runtimeTargetsWithPolicyDefaultsRaw;

  # FS-460 / FS-540 SMS-020: overlay DNS ingress transit on the termination node.
  addOverlayIngressRoutes = import ../../ControlModule/runtime-targets/overlay-ingress-routes.nix {
    inherit lib common ipam;
  };

  # A CORE RESOLVER WITH A PLAIN FORWARDER IS NOT SOURCE-PINNED -- applied LAST.
  #
  # `outgoingInterfaces` has several writers (named-dns-binding, dns-contracts' two copies,
  # local-dns-sharing, addOverlayIngressRoutes), and each stage that touches `services.dns` can
  # reintroduce the pin. Measured: the rule applied inside `finalize.nix` never appeared in the
  # published record, because this function runs afterwards. It is therefore applied to the finished
  # tree, once, here.
  #
  # The pin is the node's modelled resolver identity: right for a named-core resolver (its upstream
  # lives on that fabric) and for an access resolver (its forwarder does too), wrong for a core
  # resolver whose plain upstream is reached over another exit -- measured on the cobalt HAT, core sent
  # from 10.1.0.16 while 10.0.2.3 routes via wan as 192.0.2.102, so the query never left the box.
  stripCoreSourcePin =
    name: target:
    let
      services = common.attrsOrEmpty (target.services or null);
      targetDns = common.attrsOrEmpty (services.dns or null);
      roles = common.attrsOrEmpty (targetDns.roles or null);
      recursionRole = common.attrsOrEmpty (roles.recursion or null);
      # FS-540: THE EXEMPTION IS FOR A CORE THAT OWNS AN
      # EXIT, NOT FOR EVERY CORE WITH A FORWARDER.
      #
      # The requirement is scoped to a resolver that owns a MODELLED EGRESS
      # SURFACE, and says that one binds through that exit. A resolver that owns
      # none must bind its own modelled service identity instead, because leaving
      # the source unbound lets the query leave from whichever fabric address the
      # default route selects. The cobalt case this rule came from had an exit
      # (`wan`); a core with forwarders and no exit at all is the other case.
      hasModelledExit =
        common.listOrEmpty (target.egressIntent.uplinks or null) != [ ]
        || common.listOrEmpty (target.egressIntent.wanInterfaces or null) != [ ]
        || (target.egressIntent.exit or false) == true;
      plain =
        (target.role or null) == "core"
        && common.listOrEmpty (targetDns.forwarders or null) != [ ]
        && common.listOrEmpty (targetDns.upstreamResolvers or null) == [ ]
        && hasModelledExit;
      # A core with a plain forwarder and NO modelled exit binds its own service
      # identity: every interface that is not an exit/uplink surface, which is the
      # address its upstream was authorized for. Leaving it empty is the leak the
      # requirement names.
      unpinned =
        (target.role or null) == "core"
        && common.listOrEmpty (targetDns.forwarders or null) != [ ]
        && common.listOrEmpty (targetDns.upstreamResolvers or null) == [ ]
        && !hasModelledExit;
      identitySources =
        let
          effective = common.attrsOrEmpty (target.effectiveRuntimeRealization or null);
          ifaces = common.attrsOrEmpty (effective.interfaces or null);
          faceable =
            iface:
            let
              cls = common.attrsOrEmpty (iface.interfaceClass or null);
            in
            !(cls.exitFacing or false) && !(cls.uplinkLane or false);
          # A source address is a bare address: the modelled interface carries a
          # prefix, the resolver binds the address.
          bare =
            addr:
            let
              parts = builtins.filter builtins.isString (builtins.split "/" addr);
            in
            if parts == [ ] then addr else builtins.head parts;
          addressesOf =
            iface:
            builtins.filter
              (addr: addr != "127.0.0.1" && addr != "::1")
              (map bare (builtins.filter builtins.isString [ (iface.addr4 or null) (iface.addr6 or null) ]));
        in
        lib.unique (builtins.concatMap addressesOf (builtins.filter faceable (builtins.attrValues ifaces)));
    in
    if unpinned then
      target
      // {
        services = services // {
          dns = targetDns
            // {
              outgoingInterfaces = identitySources;
              roles = roles // { recursion = recursionRole // { outgoingInterfaces = identitySources; }; };
            };
        };
      }
    else if !plain then
      target
    else
      target
      // {
        services = services // {
          dns = targetDns
            // {
              outgoingInterfaces = [ ];
              roles = roles // { recursion = recursionRole // { outgoingInterfaces = [ ]; }; };
            };
        };
      };
  runtimeTargetsAddressed = addOverlayIngressRoutes {
    runtimeTargets = runtimeTargetsWithPolicyDefaults;
    services = resolvedServices;
    allowedRelations = (siteAttrs.communicationContract or { }).allowedRelations or [ ];
  };
  # FS-540 D4: the modeled internal return path for the
  # fabric's p2p pool. Applied here, on the final tree, so the routes are in the
  # record the renderer consumes (the same reason stripCoreSourcePin lives here).
  addFabricHostRoutes = (import ../../ControlModule/runtime-targets/fabric-host-routes.nix {
    inherit lib ipam;
  }) {
    runtimeTargets = runtimeTargetsAddressed;
  };
  runtimeTargetsWithFabricRoutes = builtins.mapAttrs
    (_name: target: addFabricHostRoutes.addRoutes target)
    runtimeTargetsAddressed;
  runtimeTargets = builtins.mapAttrs stripCoreSourcePin runtimeTargetsWithFabricRoutes;

in
{
  inherit
    accessAdvertisements
    firewallIntent
    policyEndpointBindings
    resolvedServices
    runtimeTargets
    ;
}
