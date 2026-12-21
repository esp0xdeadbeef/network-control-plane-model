{ helpers, lib }:

let
  attrsOrEmpty = value: if builtins.isAttrs value then value else { };
  listOrEmpty = value: if builtins.isList value then value else [ ];
  ruleBuilders = import ./rules.nix { inherit lib; };
  inherit (ruleBuilders)
    buildAccessRules
    buildCoreRules
    buildDownstreamSelectorRules
    buildPolicyRules
    buildUpstreamSelectorRules
    ;
in
{
  overlayNames ? [ ],
  policyEndpointBindings,
  services,
  sharedServicePolicyAtoms ? [ ],
  siteRelations,
  trafficPaths ? [ ],
  trafficTypeMatches ? { },
  livenessRequired ? false,
  target,
  interfaceRecords,
  tenantPrefixOwners ? { },
  runtimeOriginSourcePrefixes ? [ ],
  runtimeTargets ? { },
}:
let
  role = target.role or null;
  egressIntent = attrsOrEmpty (target.egressIntent or null);
  hasExplicitEgressIntent =
    (egressIntent.explicit or false) == true
    && (egressIntent ? exit || egressIntent ? eligible || egressIntent ? upstreamSelection);
  egressExitEnabled = !hasExplicitEgressIntent || (egressIntent.exit or false) == true;
  egressSelectorEnabled =
    !hasExplicitEgressIntent
    || (egressIntent.eligible or false) == true
    || (egressIntent.upstreamSelection or false) == true;
  selectedUplinks =
    listOrEmpty (egressIntent.uplinks or null) ++ listOrEmpty (egressIntent.wanInterfaces or null);
  backingRefName = iface: ((attrsOrEmpty (iface.backingRef or null)).name or null);
  selectedUplinkFor =
    iface:
    (!hasExplicitEgressIntent && selectedUplinks == [ ])
    || builtins.elem (iface.upstream or "") selectedUplinks
    || builtins.elem iface.sourceInterfaceName selectedUplinks
    || builtins.elem (backingRefName iface) selectedUplinks;
  localInterfaces = builtins.filter (iface: iface.sourceKind == "tenant") interfaceRecords;
  transitInterfaces = builtins.filter (
    iface: iface.sourceKind == "p2p" || iface.sourceKind == "pppoe-session"
  ) interfaceRecords;
  pppoeSessionInterfaces = builtins.filter (
    iface: iface.sourceKind == "pppoe-session"
  ) interfaceRecords;
  wanInterfaces = builtins.filter (iface: iface.sourceKind == "wan") interfaceRecords;
  lanInterfaces = builtins.filter (iface: iface.sourceKind == "tenant") interfaceRecords;
  uplinkInterfaces = builtins.filter (
    iface:
    egressExitEnabled
    && (
      (iface.sourceKind == "wan" && selectedUplinkFor iface)
      || (iface.sourceKind == "overlay" && selectedUplinkFor iface)
    )
  ) interfaceRecords;
  # FS-460: a core that terminates an overlay but is not itself an exit may
  # still forward a delegated tenant's public egress over that overlay to a
  # remote exit.  Such an overlay interface carries modeled
  # `delegated-public-egress` routes but is not in `uplinkInterfaces` (which is
  # gated on the node being an egress exit).  Surface it separately so the core
  # can emit the source-scoped transit -> overlay allowance without granting a
  # generic WAN bypass.
  hasDelegatedPublicEgressRoute =
    iface:
    let
      routes = attrsOrEmpty (iface.routes or null);
      all = listOrEmpty (routes.ipv4 or null) ++ listOrEmpty (routes.ipv6 or null);
    in
    builtins.any (
      route:
      builtins.isAttrs route
      && ((attrsOrEmpty (route.intent or null)).kind or null) == "delegated-public-egress"
    ) all;
  delegatedOverlayEgressInterfaces = builtins.filter (
    iface:
    iface.sourceKind == "overlay"
    && !(builtins.elem iface uplinkInterfaces)
    && hasDelegatedPublicEgressRoute iface
  ) interfaceRecords;

  # A DNS resolver's modeled source identity is its `services.dns.outgoingInterfaces`
  # (which the CPM requires to equal its `listen` identity).  For an access
  # resolver that includes both the tenant-facing service address and the
  # fabric listener addresses added by `synthesizeRouterSelfDns`; the relation
  # firewall must authorize every one of them, or the resolver's outgoing query
  # can source from an authorized listener that the relation drops.  Provider
  # endpoints in `services` name the requester-facing service addresses only,
  # so augment those records here (model-derived, never an interface-name guess).
  servicesForRules =
    let
      targetDnsIdentity =
        target:
        let
          dns = attrsOrEmpty ((attrsOrEmpty (target.services or null)).dns or null);
          outgoing = listOrEmpty (dns.outgoingInterfaces or null);
          listen = listOrEmpty (dns.listen or null);
          sources = if outgoing != [ ] then outgoing else listen;
        in
        builtins.filter (value: builtins.isString value && value != "") sources;
      isV4 = value: builtins.isString value && lib.hasInfix "." value && !(lib.hasInfix ":" value);
      endpointAddresses =
        service:
        builtins.concatLists (
          map
            (endpoint:
              let
                ep = attrsOrEmpty endpoint;
              in
              listOrEmpty (ep.ipv4 or null) ++ listOrEmpty (ep.ipv6 or null))
            (listOrEmpty (service.providerEndpoints or null))
        );
      augmented =
        service:
        let
          svc = attrsOrEmpty service;
          addresses = lib.unique (endpointAddresses svc);
          resolvedTargets =
            if addresses == [ ] then
              [ ]
            else
              builtins.filter
                (
                  target:
                  let
                    identity = targetDnsIdentity target;
                  in
                  identity != [ ] && builtins.any (addr: builtins.elem addr identity) addresses
                )
                (builtins.attrValues runtimeTargets);
          extraAddresses = lib.unique (
            builtins.concatLists (map targetDnsIdentity resolvedTargets)
          );
          trulyExtra = builtins.filter (addr: !(builtins.elem addr addresses)) extraAddresses;
        in
        if (svc.trafficType or null) != "dns" || trulyExtra == [ ] then
          svc
        else
          svc
          // {
            providerEndpoints =
              listOrEmpty (svc.providerEndpoints or null)
              ++ [
                {
                  name = svc.name;
                  ipv4 = builtins.filter isV4 trulyExtra;
                  ipv6 = builtins.filter (addr: !(isV4 addr)) trulyExtra;
                }
              ];
          };
    in
    map augmented (listOrEmpty services);

  addressFamily =
    value: if builtins.isString value && builtins.match ".*:.*" value != null then 6 else 4;

  cleanAddress =
    value:
    if !(builtins.isString value) || value == "" || value == "127.0.0.1" || value == "::1" then
      null
    else
      value;

  publicDnsServiceSources = builtins.concatLists (
    map (
      targetName:
      let
        runtimeTarget = runtimeTargets.${targetName};
        dns = attrsOrEmpty ((attrsOrEmpty (runtimeTarget.services or null)).dns or null);
        forwarders =
          if builtins.isList (dns.forwarders or null) then
            dns.forwarders
          else
            listOrEmpty (dns.upstreams or null);
        publicForwarders = forwarders;
        runtimeOrigin = attrsOrEmpty (runtimeTarget.runtimeOriginEgress or null);
        modeledSourcePrefixes = listOrEmpty (runtimeOrigin.sourcePrefixes or null);
        recursionMode = dns.recursionMode or null;
        dnsEgress = attrsOrEmpty (dns.egress or null);
        dnsUplinks =
          if listOrEmpty (dnsEgress.uplinks or null) != [ ] then
            listOrEmpty dnsEgress.uplinks
          else
            listOrEmpty (runtimeOrigin.uplinks or null);
        outgoing = listOrEmpty (dns.outgoingInterfaces or null);
        listeners = listOrEmpty (dns.listen or null);
        candidates = if outgoing != [ ] then outgoing else listeners;
      in
      if dns == { } || (publicForwarders == [ ] && recursionMode != "iterative") then
        [ ]
      else if modeledSourcePrefixes != [ ] then
        map (source: source // { uplinks = dnsUplinks; }) modeledSourcePrefixes
      else
        map (address: {
          family = addressFamily address;
          prefix = address;
          uplinks = dnsUplinks;
        }) (builtins.filter (value: value != null) (map cleanAddress candidates))
    ) (builtins.attrNames runtimeTargets)
  );

  dnsSourceUsesUplink =
    source: iface:
    let
      allowed = listOrEmpty (source.uplinks or null);
      names = builtins.filter (value: value != null && value != "") [
        (iface.upstream or null)
        iface.sourceInterfaceName
        (backingRefName iface)
      ];
    in
    allowed == [ ] || builtins.any (name: builtins.elem name allowed) names;

  policyEndpointDiagnostics = attrsOrEmpty (
    (attrsOrEmpty policyEndpointBindings).diagnostics or null
  );
  unresolvedDenyDiagnostics = listOrEmpty (policyEndpointDiagnostics.unresolvedDenyEndpoints or null);
  policyDiagnosticAttrs =
    if unresolvedDenyDiagnostics == [ ] then
      { }
    else
      {
        diagnostics = {
          unresolvedDenyEndpoints = unresolvedDenyDiagnostics;
        };
      };

  dnsServicePublicEgressRules =
    let
      dnsMatches = trafficTypeMatches.dns or [ ];
    in
    builtins.concatLists (
      map (
        source:
        builtins.concatLists (
          map (
            transitIface:
            map (uplinkIface: {
              action = "accept";
              intent = {
                kind = "dns-service-public-egress";
                source = "dns-service";
              };
              trafficType = "dns";
              matches = dnsMatches;
              fromInterface = transitIface.runtimeIfName;
              toInterface = uplinkIface.runtimeIfName;
              sourcePrefixes = [ (builtins.removeAttrs source [ "uplinks" ]) ];
              family = source.family;
              comment = "allow-dns-service-egress";
              applyTcpMssClamp = false;
            }) (builtins.filter (dnsSourceUsesUplink source) uplinkInterfaces)
          ) transitInterfaces
        )
      ) publicDnsServiceSources
    );

  # FS-482: BGP control-plane traffic between the fabric router roles is
  # authorized only from the intent-declared `bgp` traffic type. Emit a
  # transit-to-transit accept on each fabric node for that traffic type so the
  # iBGP peering (loopback-to-loopback over the p2p fabric) is not dropped by
  # the deny-by-default forward chain.
  bgpControlPlaneRules =
    if (target.routingMode or "static") != "bgp" then
      [ ]
    else
      let
        bgpMatches = trafficTypeMatches.bgp or [ ];
        distinctTransitInterfaces = builtins.filter
          (iface: builtins.isString (iface.runtimeIfName or null) && iface.runtimeIfName != "")
          transitInterfaces;
      in
      builtins.concatLists (
        builtins.map
          (fromIface:
            builtins.concatLists (
              builtins.map
                (toIface:
                  if fromIface.runtimeIfName == toIface.runtimeIfName then
                    [ ]
                  else
                    builtins.map
                      (family: {
                        action = "accept";
                        intent = {
                          kind = "bgp-control-plane";
                          source = "routing";
                        };
                        trafficType = "bgp";
                        matches = bgpMatches;
                        fromInterface = fromIface.runtimeIfName;
                        toInterface = toIface.runtimeIfName;
                        sourcePrefixes = [ ];
                        inherit family;
                        comment = "allow-bgp-control-plane";
                        applyTcpMssClamp = false;
                      })
                      [ 4 6 ])
                distinctTransitInterfaces)
          )
          distinctTransitInterfaces
      );
  # FS-483: BFD liveness control-plane traffic is authorized from the
  # intent-declared liveness/bfd traffic type, not invented by the renderer.
  # Input and output are separate hooks: both chains are policy drop on the
  # fabric nodes, so missing either direction leaves BFD down and liveness
  # cannot withdraw a failed member.
  livenessTrafficType =
    if builtins.hasAttr "bfd" trafficTypeMatches then
      "bfd"
    else if builtins.hasAttr "liveness" trafficTypeMatches then
      "liveness"
    else
      null;

  bfdMatches =
    if livenessTrafficType == null then
      [ ]
    else
      listOrEmpty (trafficTypeMatches.${livenessTrafficType});

  bfdControlPlaneRules =
    if !livenessRequired || !(builtins.elem role [ "upstream-selector" "core" ]) then
      [ ]
    else if livenessTrafficType == null then
      throw "FS-483: liveness behavior requires an intent-declared 'liveness' or 'bfd' control-plane traffic type"
    else if bfdMatches == [ ] then
      throw "FS-483: declared '${livenessTrafficType}' control-plane traffic type must specify match tuples"
    else
      let
        bfdInterfaces = builtins.filter (
          iface:
          iface.sourceKind == "p2p"
          && builtins.isString (iface.runtimeIfName or null)
          && iface.runtimeIfName != ""
        ) interfaceRecords;
      in
      builtins.concatLists (
        builtins.map
          (iface:
            let
              inherit (iface) runtimeIfName;
            in
            [
              {
                action = "accept";
                hook = "input";
                intent = {
                  kind = "bfd-control-plane";
                  source = "routing";
                };
                trafficType = livenessTrafficType;
                matches = bfdMatches;
                fromInterface = runtimeIfName;
                sourcePrefixes = [ ];
                comment = "allow-bfd-control-plane";
                applyTcpMssClamp = false;
              }
              {
                action = "accept";
                hook = "output";
                intent = {
                  kind = "bfd-control-plane-output";
                  source = "routing";
                };
                trafficType = livenessTrafficType;
                matches = bfdMatches;
                fromInterface = runtimeIfName;
                toInterface = runtimeIfName;
                sourcePrefixes = [ ];
                comment = "allow-bfd-control-plane-output";
                applyTcpMssClamp = false;
              }
            ])
          bfdInterfaces
      );

  # The modelled hop chain for a relation, so a rule can say WHERE on the path it
  # was generated. Without it a consumer cannot tell the first transit hop from a
  # later one, and rules that are correct at one hop are wrong at another: a
  # service-endpoint route via the ingress peer is right on the downstream-selector
  # and reflects the packet on the policy node (measured on the cobalt HAT).
  nodePathFor =
    relationId:
    let
      matches = builtins.filter (
        path: builtins.isAttrs path && (path.relationId or null) == relationId
      ) trafficPaths;
    in
    if matches == [ ] then [ ] else (builtins.head matches).nodePath or [ ];

  annotateNodePath =
    rule:
    if builtins.isAttrs rule && builtins.isString (rule.relationId or null) then
      rule // { nodePath = nodePathFor rule.relationId; }
    else
      rule;

  annotateRules =
    result:
    if builtins.isAttrs result && builtins.isList (result.rules or null) then
      result // { rules = map annotateNodePath result.rules; }
    else
      result;

in
annotateRules (
if role == "access" then
  {
    mode = "explicit-access-forwarding";
    localInterfaces = map (iface: iface.runtimeIfName) (localInterfaces ++ pppoeSessionInterfaces);
    transitInterfaces = map (iface: iface.runtimeIfName) transitInterfaces;
    rules = buildAccessRules {
      targetLogicalNode = (attrsOrEmpty (target.logicalNode or null)).name or null;
      endpointBindings = attrsOrEmpty policyEndpointBindings;
      relations = siteRelations;
      services = servicesForRules;
      inherit
        localInterfaces
        trafficPaths
        trafficTypeMatches
        transitInterfaces
        runtimeOriginSourcePrefixes
        tenantPrefixOwners
        ;
    } ++ bgpControlPlaneRules;
  }
else if role == "downstream-selector" || role == "upstream-selector" then
  (
    {
      mode = "explicit-selector-forwarding";
      transitInterfaces = map (iface: iface.runtimeIfName) transitInterfaces;
      rules =
        (
          if role == "downstream-selector" then
            buildDownstreamSelectorRules {
              endpointBindings = attrsOrEmpty policyEndpointBindings;
              relations = siteRelations;
              services = servicesForRules;
              inherit
                trafficPaths
                trafficTypeMatches
                transitInterfaces
                runtimeOriginSourcePrefixes
                ;
            }
          else
            buildUpstreamSelectorRules {
              endpointBindings = attrsOrEmpty policyEndpointBindings;
              relations = siteRelations;
              egressEnabled = egressSelectorEnabled;
              services = servicesForRules;
              inherit
                overlayNames
                trafficTypeMatches
                transitInterfaces
                ;
              siteRuntimeOriginSourcePrefixes = runtimeOriginSourcePrefixes;
            }
        )
        ++ bgpControlPlaneRules
        ++ bfdControlPlaneRules;
    }
    // policyDiagnosticAttrs
  )
else if role == "policy" then
  (
    {
      mode = "explicit-policy-forwarding";
      transitInterfaces = map (iface: iface.runtimeIfName) transitInterfaces;
      rules = buildPolicyRules {
        endpointBindings = attrsOrEmpty policyEndpointBindings;
        relations = siteRelations;
        services = servicesForRules;
        inherit
          sharedServicePolicyAtoms
          trafficTypeMatches
          transitInterfaces
          runtimeOriginSourcePrefixes
          tenantPrefixOwners
          ;
      } ++ bgpControlPlaneRules;
    }
    // policyDiagnosticAttrs
  )
else if role == "core" then
  let
    # TENANT EGRESS ACCEPTED AT THE CORE.
    #
    # The core forward policy is drop and its only WAN-facing accepts were the DNS-service
    # ones. A tenant reaching the core on the upstream-selector transit was therefore
    # dropped one hop before the NAT that would have made it work: measured on the cobalt
    # HAT, ping 1.1.1.1 from the tenant client is 100% loss while tang resolves.
    #
    # The prefixes come from the model: tenantPrefixOwners entries carry
    # { netName = <the relation from service>; owner = <lane> }, so a relation whose `to`
    # is external authorizes exactly its own network prefixes here.
    #
    # THE RULE CARRIES ITS RELATION. FS-310 requires every
    # emitted rule to trace to a forwarding-model record, and an `intent.kind` label
    # is not that record. This rule used to say only `source =
    # communicationContract.relations`, so the origin scan had nothing to check it
    # against and (correctly) called it CPM-invented -- eight of them on
    # site-a-nixos-core-bgp-uplink-isp-b in the HAT fixture:
    #
    #   FAIL FS-310: CPM-invented forwarding rule missing
    #   forwarding-model origin: ens82->ens81
    #
    # So each rule names the relations that authorize it (`relationIds`) and echoes
    # their own `from`/`to` records. ONE RULE PER PREFIX, not one per relation: two
    # external relations from the same tenant authorize the same prefix, and a rule
    # per relation rendered the identical nft line twice (measured: 32 duplicated
    # accept lines for 14 prefixes on the HAT fixture). The rule carries the whole
    # authorizing set, which is the trace, without emitting the policy twice.
    tenantPublicEgressRules =
      let
        verdicts = import ../ControlModule/lib/verdicts.nix;
        egressRelations = builtins.filter
          (relation:
            (attrsOrEmpty (relation.to or null)).kind or null == "external"
            && verdicts.relationPermits relation)
          (listOrEmpty siteRelations);
        # One entry per (authorizing relation, owned prefix) pair. The prefix belongs
        # to the relation's `from` tenant; a relation that names no tenant owns none.
        egressTenantSources = builtins.concatMap (
          relation:
          let
            from = attrsOrEmpty (relation.from or null);
            tenantName = from.name or null;
            ownedSources = builtins.filter (
              value:
              builtins.isAttrs value
              && builtins.isString tenantName
              && (value.netName or null) == tenantName
              && builtins.isString (value.dst or null)
              && builtins.isInt (value.family or null)
            ) (builtins.attrValues tenantPrefixOwners);
          in
          map (source: { inherit relation source; }) ownedSources
        ) egressRelations;
        # Group by the modeled prefix so a prefix authorized by several relations is
        # still one rule, carrying all of them. Keyed by family AND prefix: the same
        # text in another family is a different route.
        egressByPrefix = builtins.foldl' (
          acc: entry:
          let
            key = "${toString entry.source.family}|${entry.source.dst}";
            previous = acc.${key} or null;
            relationRecord = {
              id = entry.relation.id or null;
              from = entry.relation.from or null;
              to = entry.relation.to or null;
            };
          in
          acc
          // {
            ${key} =
              if previous == null then
                {
                  inherit (entry) source;
                  tenant = (attrsOrEmpty (entry.relation.from or null)).name or null;
                  relations = [ relationRecord ];
                }
              else
                previous // { relations = previous.relations ++ [ relationRecord ]; };
          }
        ) { } egressTenantSources;
        egressPrefixes = builtins.attrValues egressByPrefix;
      in
      builtins.concatLists (
        map
          (transitIface:
            builtins.concatLists (
              map
                (uplinkIface:
                  map
                    (entry:
                      let
                        # Keyed by id: attrNames/attrValues sort, so the emitted order
                        # is deterministic and duplicates collapse.
                        relationById = builtins.foldl' (
                          relations: relation:
                          if builtins.isString (relation.id or null) then
                            relations // { ${relation.id} = relation; }
                          else
                            relations
                        ) { } entry.relations;
                      in
                      {
                        action = "accept";
                        intent = {
                          kind = "tenant-public-egress";
                          source = "communicationContract.relations";
                          inherit (entry) tenant;
                          relationIds = builtins.attrNames relationById;
                          relations = builtins.attrValues relationById;
                        };
                      trafficType = "any";
                      matches = [ ];
                      fromInterface = transitIface.runtimeIfName;
                      toInterface = uplinkIface.runtimeIfName;
                      sourcePrefixes = [
                        {
                          inherit (entry.source) family;
                          prefix = entry.source.dst;
                        }
                      ];
                      comment = "allow-tenant-public-egress";
                        applyTcpMssClamp = false;
                      })
                    egressPrefixes)
                uplinkInterfaces))
          transitInterfaces);

    coreRules = buildCoreRules {
      inherit
        tenantPrefixOwners
        transitInterfaces
        uplinkInterfaces
        delegatedOverlayEgressInterfaces
        dnsServicePublicEgressRules
        ;
    };
  in
  {
    mode = "explicit-core-forwarding";
    transitInterfaces = map (iface: iface.runtimeIfName) transitInterfaces;
    uplinkInterfaces = map (iface: iface.runtimeIfName) uplinkInterfaces;
    wanInterfaces = map (iface: iface.runtimeIfName) wanInterfaces;
    lanInterfaces = map (iface: iface.runtimeIfName) lanInterfaces;
    rules = coreRules.rules ++ tenantPublicEgressRules ++ bgpControlPlaneRules ++ bfdControlPlaneRules;
    # FS-270: fail-closed core-transit admission
    # record — denied surfaces are reported, never silently forwarded.
    transitAdmission = coreRules.transitAdmission;
  }
else
  null
)
