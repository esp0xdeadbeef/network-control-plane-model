{ lib
, helpers
, dnsPolicy
, sitePath
, allowedRelations
, serviceDefinitions
, dnsRelations
, providersForService
, nodes ? { }
,
}:

let
  verdicts = import ../lib/verdicts.nix;
  inherit (helpers) requireStringList;
  inherit (dnsPolicy)
    effectiveTrafficTypeForRelation
    optionalProviderAddressesForDnsService
    providerTenantsForServiceProvider
    tenantNamesForRelationEndpoint
    tenantPrefixesForName
    ;

  endpointKeys = import ./endpoint-keys.nix { };
  inherit (endpointKeys) endpointKey;

  uniqueStrings =
    list:
    builtins.foldl'
      (
        acc: value:
        if builtins.isString value && value != "" && !(builtins.elem value acc) then acc ++ [ value ] else acc
      )
      [ ]
      list;

  # FS-322: reachability is the selecting scope's `selects`. For a bare external
  # destination, resolve the selected exit surfaces from the scope that attaches
  # the relation's from-tenant (shared resolver, FS-322/FS-370).
  egressSurfaces = import ../lib/egress-surfaces.nix { inherit lib; };
  selectedSurfacesForEndpoint = egressSurfaces.surfacesForEndpoint nodes;

  dnsExternalUplinksForEndpoint =
    endpoint: trafficType:
    let
      expectedEndpointKey = endpointKey endpoint;
    in
    uniqueStrings (
      lib.concatMap
        (relation:
        let
          relationAttrs = if builtins.isAttrs relation then relation else { };
          to = if builtins.isAttrs (relationAttrs.to or null) then relationAttrs.to else { };
          uplinks =
            if builtins.isList (to.uplinks or null) then
              requireStringList "${sitePath}.communicationContract.allowedRelations[*].to.uplinks" to.uplinks
            else if builtins.isString (to.scope or null) && to.scope != "" then
              [ to.scope ]
            else if builtins.isString (to.name or null) && to.name != "" then
              [ to.name ]
            else
              selectedSurfacesForEndpoint (relationAttrs.from or null);
        in
        if
          verdicts.relationPermits relationAttrs
          && (to.kind or null) == "external"
          && effectiveTrafficTypeForRelation relationAttrs { inherit trafficType; } == trafficType
          && endpointKey (relationAttrs.from or null) == expectedEndpointKey
        then
          uplinks
        else
          [ ])
        allowedRelations
    );

  externalIngressUplinksForEndpoint =
    endpoint:
    if builtins.isAttrs endpoint && (endpoint.kind or null) == "external" then
      if builtins.isList (endpoint.uplinks or null) then
        requireStringList "${sitePath}.communicationContract.allowedRelations[*].from.uplinks" endpoint.uplinks
      else if builtins.isString (endpoint.name or null) && endpoint.name != "" then
        [ endpoint.name ]
      else
        [ ]
    else
      [ ];

  anyTrafficExternalUplinksForEndpoint =
    endpoint:
    let
      expectedEndpointKey = endpointKey endpoint;
      uplinks =
        uniqueStrings (
          lib.concatMap
            (relation:
              let
                relationAttrs = if builtins.isAttrs relation then relation else { };
                to = if builtins.isAttrs (relationAttrs.to or null) then relationAttrs.to else { };
                toUplinks =
                  if builtins.isList (to.uplinks or null) then
                    requireStringList "${sitePath}.communicationContract.allowedRelations[*].to.uplinks" to.uplinks
                  else if builtins.isString (to.scope or null) && to.scope != "" then
                    [ to.scope ]
                  else if builtins.isString (to.name or null) && to.name != "" then
                    [ to.name ]
                  else
                    selectedSurfacesForEndpoint (relationAttrs.from or null);
              in
              if
                verdicts.relationPermits relationAttrs
                && (to.kind or null) == "external"
                && effectiveTrafficTypeForRelation relationAttrs { trafficType = "any"; } == "any"
                && endpointKey (relationAttrs.from or null) == expectedEndpointKey
              then
                toUplinks
              else
                [ ])
            allowedRelations
        );
      nonWan = lib.filter (uplink: uplink != "wan" && uplink != "external-wan") uplinks;
    in
    if nonWan != [ ] then nonWan else uplinks;

  familyPrefixes =
    family: prefixes:
    builtins.filter
      (prefix:
      if family == 4 then
        builtins.match ".*:.*" prefix == null
      else
        builtins.match ".*:.*" prefix != null)
      prefixes;
in
builtins.map
  (relation:
  let
    relationAttrs = if builtins.isAttrs relation then relation else { };
    serviceName = relationAttrs.to.name or null;
    providers = providersForService serviceName;
    providerTenants = uniqueStrings (lib.concatMap providerTenantsForServiceProvider providers);
    providerPrefixes = uniqueStrings (lib.concatMap tenantPrefixesForName providerTenants);
    providerAddresses = uniqueStrings (lib.concatMap (optionalProviderAddressesForDnsService serviceName) providers);
    consumerTenants = tenantNamesForRelationEndpoint (relationAttrs.from or null);
    consumerPrefixes = uniqueStrings (lib.concatMap tenantPrefixesForName consumerTenants);
    relationTrafficType = effectiveTrafficTypeForRelation relationAttrs { trafficType = "dns"; };
    explicitPreferredUplinks = dnsExternalUplinksForEndpoint (relationAttrs.from or null) relationTrafficType;
    ingressPreferredUplinks = externalIngressUplinksForEndpoint (relationAttrs.from or null);
    fallbackPreferredUplinks = anyTrafficExternalUplinksForEndpoint (relationAttrs.from or null);
    preferredUplinks =
      if ingressPreferredUplinks != [ ] then
        ingressPreferredUplinks
      else
        explicitPreferredUplinks;
    relationId =
      if builtins.isString (relationAttrs.id or null) then
        relationAttrs.id
      else if builtins.isString (relationAttrs.name or null) then
        relationAttrs.name
      else
        null;
  in
  {
    inherit relationId serviceName;
    consumerPrefixes4 = familyPrefixes 4 consumerPrefixes;
    consumerPrefixes6 = familyPrefixes 6 consumerPrefixes;
    providerPrefixes4 = familyPrefixes 4 providerPrefixes;
    providerPrefixes6 = familyPrefixes 6 providerPrefixes;
    providerAddresses4 = familyPrefixes 4 providerAddresses;
    providerAddresses6 = familyPrefixes 6 providerAddresses;
    inherit ingressPreferredUplinks;
    inherit preferredUplinks;
    derivedPreferredUplinks =
      if preferredUplinks != [ ] then preferredUplinks else fallbackPreferredUplinks;
  })
  dnsRelations
