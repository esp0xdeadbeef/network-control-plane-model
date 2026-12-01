{ helpers
, common
, inventory
, site
, sitePath
,
}:

let
  inherit (helpers)
    requireAttrs
    requireList
    requireString
    requireStringList
    ;
  inherit (common) attrsOrEmpty;

  siteAttrs = requireAttrs sitePath site;
  ownership = attrsOrEmpty (siteAttrs.ownership or null);

  siteId = requireString "${sitePath}.siteId" (siteAttrs.siteId or null);
  siteDisplayName = requireString "${sitePath}.siteName" (siteAttrs.siteName or null);
  policyNodeName = requireString "${sitePath}.policyNodeName" (siteAttrs.policyNodeName or null);
  upstreamSelectorNodeName = requireString "${sitePath}.upstreamSelectorNodeName" (siteAttrs.upstreamSelectorNodeName or null);
  coreNodeNames = requireStringList "${sitePath}.coreNodeNames" (siteAttrs.coreNodeNames or null);
  uplinkCoreNames = requireStringList "${sitePath}.uplinkCoreNames" (siteAttrs.uplinkCoreNames or null);
  uplinkNames = requireStringList "${sitePath}.uplinkNames" (siteAttrs.uplinkNames or null);

  attachments = requireList "${sitePath}.attachments" (siteAttrs.attachments or null);
  links = requireAttrs "${sitePath}.links" (siteAttrs.links or null);
  nodes = requireAttrs "${sitePath}.nodes" (siteAttrs.nodes or null);
  transitAttrs = requireAttrs "${sitePath}.transit" (siteAttrs.transit or null);
  trafficPaths =
    if builtins.isList (siteAttrs.trafficPaths or null) then
      requireList "${sitePath}.trafficPaths" siteAttrs.trafficPaths
    else
      [ ];

  accessSpaceDiscovery =
    if builtins.isAttrs (siteAttrs.accessSpaceDiscovery or null) then
      let
        discovery = requireAttrs "${sitePath}.accessSpaceDiscovery" siteAttrs.accessSpaceDiscovery;
      in
      (if builtins.isList (discovery.sharedServicePolicyAtoms or null) then
        {
          sharedServicePolicyAtoms =
            requireList "${sitePath}.accessSpaceDiscovery.sharedServicePolicyAtoms"
              discovery.sharedServicePolicyAtoms;
        }
      else
        { })
    else
      null;

  domainsValue = requireAttrs "${sitePath}.domains" (siteAttrs.domains or null);
  domains = {
    tenants = requireList "${sitePath}.domains.tenants" (domainsValue.tenants or null);
    externals = requireList "${sitePath}.domains.externals" (domainsValue.externals or null);
  };

  tenantPrefixOwners = requireAttrs "${sitePath}.tenantPrefixOwners" (siteAttrs.tenantPrefixOwners or null);
  dnsContract = attrsOrEmpty (siteAttrs.dns or null);

  communicationContract =
    if builtins.isAttrs (siteAttrs.communicationContract or null) then
      let
        contract = requireAttrs "${sitePath}.communicationContract" siteAttrs.communicationContract;
        canonicalRelations =
          if builtins.isList (contract.relations or null) then
            { relations = requireList "${sitePath}.communicationContract.relations" contract.relations; }
          else if builtins.isList (contract.allowedRelations or null) then
            { allowedRelations = requireList "${sitePath}.communicationContract.allowedRelations" contract.allowedRelations; }
          else
            { };
      in
      canonicalRelations
      // (if builtins.isList (contract.services or null) then { services = contract.services; } else { })
      // (if builtins.isList (contract.trafficTypes or null) then { trafficTypes = contract.trafficTypes; } else { })
    else
      null;

  policyAttrs =
    if builtins.isAttrs (siteAttrs.policy or null) then requireAttrs "${sitePath}.policy" siteAttrs.policy else { };

  inventoryAttrs = attrsOrEmpty inventory;
  inventoryEndpoints = attrsOrEmpty (inventoryAttrs.endpoints or null);

  serviceDefinitions =
    let
      commServices =
        if communicationContract != null && builtins.isList (communicationContract.services or null) then
          builtins.listToAttrs
            (
              builtins.genList
                (idx:
                  let
                    servicePath = "${sitePath}.communicationContract.services[${toString idx}]";
                    service = requireAttrs servicePath (builtins.elemAt communicationContract.services idx);
                    serviceName = requireString "${servicePath}.name" (service.name or null);
                  in
                  { name = serviceName; value = service; })
                (builtins.length communicationContract.services)
            )
        else
          { };
      # FS-540: the recursive-DNS services (for example the named core
      # resolver) are addressed by service name from a recursive binding; they
      # carry the resolver's recursion mode and upstream forwarders.
      recursiveServices =
        let
          recursiveRaw = if builtins.isAttrs (dnsContract.recursive or null) then dnsContract.recursive else { };
          svcs = if builtins.isList (recursiveRaw.services or null) then recursiveRaw.services else [ ];
        in
        builtins.listToAttrs (
          map (svc: { name = toString (svc.name or "<missing>"); value = svc; }) svcs
        );
    in
    # MERGE, DO NOT REPLACE: the contract entry is a SUMMARY, the dns declaration is
    # the RESOLVER.
    #
    # `recursiveServices // commServices` let a `communicationContract.services`
    # entry with the same name override the recursive DNS declaration. Those entries
    # carry only name/providers/trafficType, so `coreDnsService.forwarders`
    # (nixos/prod-network/testing/intent.nix: "forwarders = [ 10.0.2.3 ]", the one
    # source the emulated ISP can answer) was silently dropped:
    #   published core dns = forwarders [], upstreamResolvers absent,
    #                        recursionMode "forwarding"
    # and the renderer refuses a forwarding resolver with no source
    # (DNS_RENDERER_CONTRACT_DIVERGENCE), aborting the whole cobalt render.
    # The resolver declaration wins on a name collision; the summary still provides
    # the provider binding it knows about.
    let
      names = builtins.attrNames (
        builtins.listToAttrs (
          map (name: { inherit name; value = true; })
            (builtins.attrNames recursiveServices ++ builtins.attrNames commServices)
        )
      );
    in
    builtins.listToAttrs (
      map
        (name: {
          inherit name;
          value = (commServices.${name} or { }) // (recursiveServices.${name} or { });
        })
        names
    );

  allowedRelations =
    if communicationContract != null && builtins.isList (communicationContract.relations or null) then
      communicationContract.relations
    else if communicationContract != null && builtins.isList (communicationContract.allowedRelations or null) then
      communicationContract.allowedRelations
    else
      [ ];

in
{
  inherit
    accessSpaceDiscovery
    allowedRelations
    attachments
    communicationContract
    coreNodeNames
    domains
    domainsValue
    dnsContract
    inventoryAttrs
    inventoryEndpoints
    links
    nodes
    ownership
    policyAttrs
    policyNodeName
    serviceDefinitions
    siteAttrs
    siteDisplayName
    siteId
    tenantPrefixOwners
    trafficPaths
    transitAttrs
    uplinkCoreNames
    uplinkNames
    upstreamSelectorNodeName
    ;
}
