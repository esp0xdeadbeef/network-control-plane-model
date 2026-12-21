{ helpers, lib, ipam }:

{ sitePath
, siteAttrs
, runtimeTargets
, policyEndpointBindings ? { }
, services ? [ ]
, routedPrefixesByTenant ? { }
,
}:

let
  inherit (helpers) isNonEmptyString requireAttrs sortedNames;
  attrsOrEmpty = value: if builtins.isAttrs value then value else { };
  listOrEmpty = value: if builtins.isList value then value else [ ];
  uniqueStrings =
    values:
    sortedNames (
      builtins.listToAttrs (
        map
          (value: {
            name = value;
            value = true;
          })
          (builtins.filter isNonEmptyString values)
      )
    );

  communicationContract = attrsOrEmpty (siteAttrs.communicationContract or null);
  accessSpaceDiscovery = attrsOrEmpty (siteAttrs.accessSpaceDiscovery or null);
  sharedServicePolicyAtoms =
    listOrEmpty (accessSpaceDiscovery.sharedServicePolicyAtoms or null);
  siteRelations =
    if builtins.isList (communicationContract.relations or null) then
      communicationContract.relations
    else
      listOrEmpty (communicationContract.allowedRelations or null);
  trafficPaths = listOrEmpty (siteAttrs.trafficPaths or null);
  trafficTypeMatches =
    builtins.listToAttrs (
      map
        (trafficType:
          let
            name = trafficType.name or null;
          in
          {
            inherit name;
            value = listOrEmpty (trafficType.match or null);
          })
        (builtins.filter
          (trafficType: isNonEmptyString (trafficType.name or null))
          (listOrEmpty (communicationContract.trafficTypes or null)))
    );
  livenessRequired = builtins.any (
    nodeName:
    builtins.elem "liveness" (
      listOrEmpty ((attrsOrEmpty (attrsOrEmpty (siteAttrs.nodes or null)).${nodeName} or { }).behaviors or null)
    )
  ) (builtins.attrNames (attrsOrEmpty (siteAttrs.nodes or null)));
  overlayNames = uniqueStrings (
    sortedNames (attrsOrEmpty (siteAttrs.overlays or null))
    ++ sortedNames (attrsOrEmpty (siteAttrs.overlayReachability or null))
    ++ map (overlay: overlay.name or null) (listOrEmpty ((attrsOrEmpty (siteAttrs.transport or null)).overlays or null))
  );

  runtimeInterfaceRecords = import ./firewall-intent/runtime-interfaces.nix { inherit helpers; };
  runtimeOriginSourcePrefixesForSite =
    import ./firewall-intent/runtime-origin-source-prefixes.nix { inherit helpers; };
  buildNat = import ./firewall-intent/nat.nix { inherit helpers lib ipam; };
  buildForwarding = import ./firewall-intent/forwarding.nix { inherit helpers lib; };

  targetEntries = map
    (
      targetName:
      let
        targetPath = "${sitePath}.runtimeTargets.${targetName}";
        target = requireAttrs targetPath runtimeTargets.${targetName};
        interfaceRecords = runtimeInterfaceRecords targetPath target;
      in
      {
        inherit targetName target interfaceRecords;
      }
    )
    (sortedNames runtimeTargets);

  runtimeOriginSourcePrefixes = runtimeOriginSourcePrefixesForSite {
    inherit
      sitePath
      siteAttrs
      targetEntries
      ;
  };

  natEntries = builtins.filter (entry: entry != null) (
    map
      (
        entry:
        if (entry.target.role or null) == "core" then
          {
            name = entry.targetName;
            value = buildNat {
              inherit
                policyEndpointBindings
                services
                siteAttrs
                overlayNames
                routedPrefixesByTenant
                ;
              inherit (entry) interfaceRecords target targetName;
              inherit runtimeOriginSourcePrefixes;
            };
          }
        else
          null
      )
      targetEntries
  );

  forwardingEntries = builtins.filter (entry: entry != null) (
    map
      (
        entry:
        let
          value = buildForwarding {
            inherit
              overlayNames
              policyEndpointBindings
              services
              sharedServicePolicyAtoms
              siteRelations
              trafficPaths
              trafficTypeMatches
              runtimeOriginSourcePrefixes
              runtimeTargets
              livenessRequired
              ;
            tenantPrefixOwners = attrsOrEmpty (siteAttrs.tenantPrefixOwners or null);
            inherit (entry) target interfaceRecords;
          };
        in
        if value == null then
          null
        else
          {
            name = entry.targetName;
            inherit value;
          }
      )
      targetEntries
  );

  precedence = import ./firewall-intent/precedence.nix { };
  sortedForwardingEntries = precedence.sortEntries forwardingEntries;
  assertNoShadowedPolicyDenies = precedence.assertNoShadowedPolicyDenies sortedForwardingEntries;
in
{
  natByTarget = builtins.listToAttrs natEntries;
  forwardingByTarget = builtins.seq assertNoShadowedPolicyDenies (
    builtins.listToAttrs sortedForwardingEntries
  );
}
