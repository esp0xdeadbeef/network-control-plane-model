{ lib
, helpers
, common
, uniqueStrings
, policyEndpointBindings
, providerEndpointForServiceProvider
, providerTenantsForServiceProvider
, preferredDnsUplinksByRelationForService
, preferredDnsUplinksForService
, runtimeTargets
, sitePath
,
}:

let
  verdicts = import ../../ControlModule/lib/verdicts.nix;
  inherit (helpers) isNonEmptyString requireString requireStringList sortedNames;
  inherit (common) failForwarding failInventory;

  listOrEmpty = value: if builtins.isList value then value else [ ];
  attrsOrEmpty = value: if builtins.isAttrs value then value else { };

  runtimeDnsBindingsFor =
    serviceName: providerName:
    lib.concatMap
      (
        target:
        let
          dns = attrsOrEmpty ((attrsOrEmpty (target.services or null)).dns or null);
        in
        builtins.filter
          (
            binding:
            (binding.service or null) == serviceName
            && (binding.providerNode or null) == providerName
          )
          (listOrEmpty (dns.serviceEndpointBindings or null))
      )
      (builtins.attrValues runtimeTargets);

  runtimeDnsEndpointFor =
    serviceName: providerName:
    let
      bindings = runtimeDnsBindingsFor serviceName providerName;
      addresses = uniqueStrings (
        lib.concatMap (binding: listOrEmpty (binding.addresses or null)) bindings
      );
    in
    if bindings == [ ] || addresses == [ ] then
      null
    else
      {
        name = providerName;
        ipv4 = builtins.filter (address: builtins.match ".*:.*" address == null) addresses;
        ipv6 = builtins.filter (address: builtins.match ".*:.*" address != null) addresses;
      };

  runtimeDnsWarningsFor =
    serviceName:
    lib.concatMap
      (
        target:
        let
          dns = attrsOrEmpty ((attrsOrEmpty (target.services or null)).dns or null);
        in
        builtins.filter
          (warning: (warning.resolverService or null) == serviceName)
          (listOrEmpty (dns.reproducibilityWarnings or null))
      )
      (builtins.attrValues runtimeTargets);

  failExposureScope = relation: field: message:
    let
      relationId =
        if isNonEmptyString (relation.id or null) then
          relation.id
        else
          "<unidentified>";
    in
    failForwarding
      "${sitePath}.communicationContract.relations.${relationId}.${field}"
      "service exposure scope binding requires ${message}";

  normalizeRequesterScope =
    relation:
    let
      source = attrsOrEmpty (relation.from or null);
      sourceKind = source.kind or null;
    in
    if !isNonEmptyString sourceKind then
      failExposureScope relation "from.kind" "an explicit requester scope kind"
    else if sourceKind == "tenant" then
      {
        kind = "tenant";
        names = [ (requireString "${sitePath}.communicationContract.relations[*].from.name" (source.name or null)) ];
        selector = "name";
        public = false;
      }
    else if sourceKind == "tenant-set" then
      let
        names = requireStringList "${sitePath}.communicationContract.relations[*].from.members" (source.members or null);
      in
      if names == [ ] then
        failExposureScope relation "from.members" "a non-empty requester tenant-set scope"
      else
        {
          kind = "tenant-set";
          inherit names;
          selector = "members";
          public = false;
        }
    else if sourceKind == "external" then
      let
        hasName = isNonEmptyString (source.name or null);
        hasUplinks = (listOrEmpty (source.uplinks or null)) != [ ];
        hasScope = isNonEmptyString (source.scope or null);
      in
      if builtins.length (builtins.filter (x: x) [
        hasName
        hasUplinks
        hasScope
      ]) > 1 then
        failExposureScope relation "from" "external requester scope to use exactly one of name, uplinks, or scope"
      else if hasScope then
        # FS-322: an ingress source may name the exit scope it arrives from.
        {
          kind = "external";
          names = [ source.scope ];
          selector = "scope";
          public = endpointIsPublicExternal source;
        }
      else if hasName then
        {
          kind = "external";
          names = [ source.name ];
          selector = "name";
          public = endpointIsPublicExternal source;
        }
      else if builtins.isList (source.uplinks or null) then
        let
          names = requireStringList "${sitePath}.communicationContract.relations[*].from.uplinks" source.uplinks;
        in
        if names == [ ] then
          failExposureScope relation "from.uplinks" "a non-empty external requester scope"
        else
          {
            kind = "external";
            inherit names;
            selector = "uplinks";
            public = endpointIsPublicExternal source;
          }
      else
        failExposureScope relation "from" "requester scope to name an external or uplink"
    else if sourceKind == "service" then
      {
        kind = "service";
        names = [ (requireString "${sitePath}.communicationContract.relations[*].from.name" (source.name or null)) ];
        selector = "name";
        public = false;
      }
    else
      failExposureScope relation "from.kind" "a supported requester scope kind";

  endpointIsPublicExternal =
    endpoint:
    let
      attrs = attrsOrEmpty endpoint;
      name = attrs.name or null;
      binding = if builtins.isString name then attrsOrEmpty (policyEndpointBindings.externals.${name} or null) else { };
    in
    (attrs.kind or null) == "external"
    && ((listOrEmpty (attrs.uplinks or null)) != [ ] || (listOrEmpty (binding.uplinks or null)) != [ ]);

  # FS-210: a relation that carries an explicit publicIngressTupleAuthority is a
  # modeled public-ingress authorization. With FS-322 an ingress source may name
  # the exit scope it arrives from (selector = "scope"), which is not itself an
  # uplink-bearing external endpoint, so public ingress must be recognized from
  # the authority record, not only from the requester selector form.
  relationHasPublicIngressAuthority =
    relation:
    let
      authority = attrsOrEmpty (relation.publicIngressTupleAuthority or null);
    in
    (relation.action or null) == "allow" && authority != { };

  exposureClassForRelation =
    providerTenants: relation: requesterScope:
    let
      sourceKind = requesterScope.kind;
      sourceTenants = requesterScope.names;
      allSourcesOwnProvider =
        sourceTenants != [ ]
        && providerTenants != [ ]
        && builtins.all (tenant: builtins.elem tenant providerTenants) sourceTenants;
    in
    if sourceKind == "external" && (requesterScope.public || relationHasPublicIngressAuthority relation) then
      "public-ingress"
    else if sourceKind == "external" then
      "cross-site"
    else if sourceKind == "tenant" && allSourcesOwnProvider then
      "tenant-private"
    else if sourceKind == "tenant-set" && allSourcesOwnProvider then
      "shared-local"
    else if sourceKind == "tenant" || sourceKind == "tenant-set" then
      "cross-scope"
    else
      "controlled";

  priorityForExposureClass =
    class:
    if class == "public-ingress" then 60
    else if class == "cross-site" then 50
    else if class == "cross-scope" then 40
    else if class == "shared-local" then 30
    else if class == "tenant-private" then 20
    else if class == "controlled" then 10
    else 0;

  maxExposureClass =
    classes:
    builtins.foldl'
      (selected: class: if priorityForExposureClass class > priorityForExposureClass selected then class else selected)
      "unexposed"
      classes;

  # SMS-020: Validate that an exposure record has a valid non-null ownerScope.
  # Emits diagnostic.missing-owner-scope when kind or name is missing/null/empty.
  validateOwnerScope =
    record: serviceName:
    let
      owner = record.ownerScope or null;
      ownerOk =
        owner != null
        && isNonEmptyString (owner.kind or null)
        && isNonEmptyString (owner.name or null);
    in
    if !ownerOk then
      failForwarding
        "${sitePath}.exposure.records"
        "diagnostic.missing-owner-scope: service ${serviceName} exposure record ownerScope is missing, null, or incomplete (kind=${builtins.toJSON (if owner != null then owner.kind or null else null)} name=${
          builtins.toJSON (if owner != null then owner.name or null else null)
        })"
    else
      true;

  exposureForService =
    serviceName: providerTenants:
    let
      # SMS-020 SN1: Allow test injection of null ownerScope via service-scoped flag.
      # When _testNullOwnerScope is true, ownerScope is set to null to verify
      # the diagnostic.missing-owner-scope path.
      _nullOwnerFlag = (
        policyEndpointBindings.services.${serviceName}._testNullOwnerScope or false
      );
      owningScope =
        if _nullOwnerFlag then
          null
        else
          {
            kind = "service";
            name = serviceName;
          };
      serviceRelations =
        builtins.filter
          (relation:
            let
              to = attrsOrEmpty (relation.to or null);
            in
            verdicts.relationPermits relation
            && (to.kind or null) == "service"
            && (to.name or null) == serviceName)
          (listOrEmpty (policyEndpointBindings.relations or null));

      records =
        builtins.map
          (relation:
            let
              requesterScope = normalizeRequesterScope relation;
              exposureClass = exposureClassForRelation providerTenants relation requesterScope;
              record = {
                inherit exposureClass;
                relationId = relation.id or null;
                ownerScope = owningScope;
                inherit requesterScope;
                sourceKind = requesterScope.kind;
                sourceNames = requesterScope.names;
                trafficType = relation.trafficType or null;
              };
            in
            builtins.seq (validateOwnerScope record serviceName) record
          )
          serviceRelations;
    in
    {
      class = maxExposureClass (builtins.map (record: record.exposureClass) records);
      inherit owningScope;
      classificationSource = "communicationContract.relations";
      notInferredFrom = [
        "address-ownership"
        "service-existence"
        "route-availability"
        "host-placement"
      ];
      inherit records;
    };
in
builtins.map
  (
    serviceName:
    let
      resolvedService = policyEndpointBindings.services.${serviceName};
      providerNames =
        if builtins.isList (resolvedService.providers or null) then
          requireStringList "${sitePath}.services.${serviceName}.providers" resolvedService.providers
        else
          [ ];
      providerTenants = uniqueStrings (
        lib.concatMap providerTenantsForServiceProvider providerNames
      );
      exposure = exposureForService serviceName providerTenants;
      providerEndpoints = builtins.filter (endpoint: endpoint != null) (
        builtins.map
          (
            providerName:
            let
              runtimeEndpoint = runtimeDnsEndpointFor serviceName providerName;
            in
            if
              (resolvedService.trafficType or null) == "dns"
              && (resolvedService.addressAuthority or null) == "model-allocated-service-prefix"
            then
              runtimeEndpoint
            else if runtimeEndpoint != null then
              runtimeEndpoint
            else
              providerEndpointForServiceProvider serviceName providerName
          )
          providerNames
      );
      _missingProviderEndpoint =
        if
          (resolvedService.trafficType or null) == "dns"
          && exposure.class != "tenant-private"
          && providerEndpoints == [ ]
          && runtimeDnsWarningsFor serviceName == [ ]
        then
          let providerName = if providerNames == [ ] then "<missing>" else builtins.head providerNames;
          in
          failInventory
            "inventory.endpoints.${providerName}"
            "DNS service provider '${providerName}' requires explicit inventory.endpoints.${providerName}.ipv4 and/or ipv6 for policy-derived DNS upstreams"
        else
          true;

      # SMS-040 N1: Missing exposure class for any service
      _missingExposure =
        if exposure.class == "unexposed" then
          failForwarding
            "${sitePath}.services.${serviceName}"
            "diagnostic.missing-exposure-class: service ${serviceName} has no exposure class (no communicationContract relations with action=allow targeting this service)"
        else
          true;

      # SMS-020 N2: Host-inferred scope rejection
      hostPlacementExposure = resolvedService.hostPlacementExposure or null;
      _hostInferred =
        if hostPlacementExposure != null then
          failForwarding
            "${sitePath}.services.${serviceName}.hostPlacementExposure"
            "exposure-scope-inherited-from-host: service exposure scope must be bound from communicationContract, not inherited from host placement"
        else
          true;
    in
    builtins.seq _missingExposure (
      builtins.seq _missingProviderEndpoint (
        builtins.seq _hostInferred (
        resolvedService
          // {
      name = serviceName;
      exposureClass = exposure.class;
      inherit exposure;
      inherit providerEndpoints;
      inherit providerTenants;
      preferredUplinks = preferredDnsUplinksForService serviceName;
      preferredUplinksByRelation = preferredDnsUplinksByRelationForService serviceName;
    }
        )
      )
      )
  )
  (sortedNames policyEndpointBindings.services)
