{ lib
, helpers
, failInventory
,
}:

let
  inherit (helpers)
    isNonEmptyString
    requireAttrs
    requireList
    requireString
    ;

  normalizeStringList = dnsPath: dns: fieldName:
    let
      path = "${dnsPath}.${fieldName}";
      value = dns.${fieldName} or [ ];
    in
    builtins.map
      (entry:
        let rendered = requireString "${path}[*]" entry;
        in if isNonEmptyString rendered then rendered else failInventory path "must not contain empty strings")
      (requireList path value);

  ipv4Octet = "(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])";

  isIpv4Address =
    value:
    builtins.match "${ipv4Octet}\\.${ipv4Octet}\\.${ipv4Octet}\\.${ipv4Octet}" value != null;

  isIpv6Address =
    value:
    builtins.match "([0-9A-Fa-f]{0,4}:){2,7}[0-9A-Fa-f]{0,4}" value != null;
  defaults = import ./dns-defaults.nix;
  namespaceContracts = import ./dns-namespace-contracts.nix { inherit lib helpers failInventory; };
  normalizeNamespaceFallback = import ./dns-namespace-fallback.nix { inherit lib helpers failInventory; };
  localRecords = import ./dns-local-records.nix { inherit lib helpers failInventory; };
  validationAuthorityContract = import ./dns-validation-authority.nix {
    inherit
      lib
      helpers
      failInventory
      isIpv4Address
      isIpv6Address
      ;
  };
  inherit (localRecords)
    normalizeLocalRecords
    normalizeLocalZones
    ;
  inherit (namespaceContracts)
    normalizeLeaseNameScopes
    normalizeNamespaceAuthority
    normalizeNamespaceDiagnostics
    normalizeProtectedReservationPublications
    normalizeRecordPublications
    ;

  normalizeForwarderList = dnsPath: dns: fieldName:
    let
      path = "${dnsPath}.${fieldName}";
    in
    builtins.map
      (entry:
        let
          rendered = requireString "${path}[*]" entry;
        in
        if !(isNonEmptyString rendered) then
          failInventory path "must not contain empty strings"
        else if isIpv4Address rendered || isIpv6Address rendered then
          rendered
        else
          failInventory path "must contain IPv4 or IPv6 address literals; resolve runtime placeholders before CPM")
      (requireList path (dns.${fieldName} or [ ]));

  boolOrDefault =
    path: value: default:
    if value == null then
      default
    else if builtins.isBool value then
      value
    else
      failInventory path "must be a boolean";

  attrsList =
    path: value:
    builtins.map
      (entry: requireAttrs "${path}[*]" entry)
      (requireList path value);

in
{
  normalizeDnsService = servicesPath: dnsValue:
    let
      dnsPath = "${servicesPath}.dns";
      dns = requireAttrs dnsPath dnsValue;
      listen = normalizeStringList dnsPath dns "listen";
      allowFrom = normalizeStringList dnsPath dns "allowFrom";
      forwarders =
        if dns ? forwarders then
          normalizeForwarderList dnsPath dns "forwarders"
        else if dns ? upstreams then
          normalizeForwarderList dnsPath dns "upstreams"
        else
          [ ];
      implementation =
        if dns ? implementation then requireString "${dnsPath}.implementation" dns.implementation else null;
      outgoingInterfaces =
        if dns ? outgoingInterfaces then normalizeStringList dnsPath dns "outgoingInterfaces" else [ ];
      # FS-540: the selected exit surface the resolver source binds to on the
      # exit-owning node. Preserved platform-neutrally for canonical realization.
      egress = if builtins.isAttrs (dns.egress or null) then dns.egress else null;
      serviceEndpointBindings = if dns ? serviceEndpointBindings then dns.serviceEndpointBindings else null;
      rolesInput = if dns ? roles then requireAttrs "${dnsPath}.roles" dns.roles else { };
      localRoleInput = if rolesInput ? local then requireAttrs "${dnsPath}.roles.local" rolesInput.local else { };
      recursionRoleInput = if rolesInput ? recursion then requireAttrs "${dnsPath}.roles.recursion" rolesInput.recursion else { };
      localRole =
        { }
        // lib.optionalAttrs (localRoleInput ? listen) { listen = normalizeStringList "${dnsPath}.roles.local" localRoleInput "listen"; }
        // lib.optionalAttrs (localRoleInput ? allowFrom) { allowFrom = normalizeStringList "${dnsPath}.roles.local" localRoleInput "allowFrom"; };
      recursionRole =
        { }
        // lib.optionalAttrs (recursionRoleInput ? outgoingInterfaces) { outgoingInterfaces = normalizeStringList "${dnsPath}.roles.recursion" recursionRoleInput "outgoingInterfaces"; }
        // lib.optionalAttrs (recursionRoleInput ? allowedUpstreamClasses) { allowedUpstreamClasses = normalizeStringList "${dnsPath}.roles.recursion" recursionRoleInput "allowedUpstreamClasses"; };
      roles =
        { }
        // lib.optionalAttrs (localRole != { }) { local = localRole; }
        // lib.optionalAttrs (recursionRole != { }) { recursion = recursionRole; };
      _forwarderConflict =
        if dns ? forwarders && dns ? upstreams then
          failInventory dnsPath "must define only one of 'forwarders' or 'upstreams'"
        else
          true;
      registeredUpstreams = builtins.map
        (entry:
          let
            source = entry;
            sourceFile = requireString "${dnsPath}.registeredUpstreams[*].sourceFile" (source.sourceFile or null);
            family =
              if source ? family then
                let value = requireString "${dnsPath}.registeredUpstreams[*].family" source.family;
                in
                if builtins.elem value [ "ipv4" "ipv6" "any" ] then
                  value
                else
                  failInventory "${dnsPath}.registeredUpstreams[*].family" "must be ipv4, ipv6, or any"
              else
                "any";
          in
          if !(isNonEmptyString sourceFile) then
            failInventory "${dnsPath}.registeredUpstreams[*].sourceFile" "must be a non-empty absolute runtime source file path"
          else if builtins.substring 0 1 sourceFile != "/" then
            failInventory "${dnsPath}.registeredUpstreams[*].sourceFile" "must be an absolute runtime source file path"
          else
            { inherit sourceFile family; })
        (attrsList "${dnsPath}.registeredUpstreams" (dns.registeredUpstreams or [ ]));
      _registeredUpstreamForwarderConflict =
        if registeredUpstreams != [ ] && forwarders != [ ] then
          failInventory dnsPath "must define only one of 'forwarders' or 'registeredUpstreams'"
        else
          true;
      routePreference =
        if dns ? routePreference then normalizeStringList dnsPath dns "routePreference" else defaults.defaultRoutePreference;
      allowedUpstreamClasses =
        if dns ? allowedUpstreamClasses then normalizeStringList dnsPath dns "allowedUpstreamClasses" else [ "local-access" ];
      directEgressBlockedTenants =
        if dns ? directEgressBlockedTenants then normalizeStringList dnsPath dns "directEgressBlockedTenants" else null;
      routeContracts = requireList "${dnsPath}.routeContracts" (dns.routeContracts or [ ]);
      policyMatrix = requireList "${dnsPath}.policyMatrix" (dns.policyMatrix or [ ]);
      upstreamResolvers = requireList "${dnsPath}.upstreamResolvers" (dns.upstreamResolvers or [ ]);
      recursionMode =
        if dns ? recursionMode then
          let
            value = requireString "${dnsPath}.recursionMode" dns.recursionMode;
          in
          if builtins.elem value [
            "iterative"
            "forwarding"
            "local-only"
          ] then
            value
          else
            failInventory "${dnsPath}.recursionMode" "must be iterative, forwarding, or local-only"
        else
          null;
      # FS-550: a modeled recursive resolver shall not fall back to system
      # default resolvers, default routes, unselected uplinks, or host resolver
      # state. Strict egress is the model posture whenever the resolver has an
      # upstream to recurse through (a forwarder, a registered upstream, or a
      # provider DNS file). A resolver with no upstream answers only from its
      # own local authority and has no fallback path, so strict egress is not
      # applicable there. An explicit strictEgress = false is a modeled
      # relaxation.
      hasUpstream =
        forwarders != [ ] || registeredUpstreams != [ ] || dns.dnsFile or null != null;
      strictEgress =
        if dns ? strictEgress then
          boolOrDefault "${dnsPath}.strictEgress" dns.strictEgress hasUpstream
        else
          hasUpstream;
      localForwardZones =
        (builtins.map
          (zone:
            let
              name = requireString "${dnsPath}.localForwardZones[*].name" (zone.name or null);
              relationId = requireString "${dnsPath}.localForwardZones[*].relationId" (zone.relationId or null);
              forwardTo = normalizeForwarderList "${dnsPath}.localForwardZones[*]" zone "forwardTo";
              forwardFirst = boolOrDefault "${dnsPath}.localForwardZones[*].forwardFirst" (zone.forwardFirst or null) false;
            in
            if name == "" || relationId == "" || forwardTo == [ ] then
              failInventory "${dnsPath}.localForwardZones[*]" "requires non-empty name, relationId, and forwardTo"
            else
              { inherit name relationId forwardTo forwardFirst; })
          (attrsList "${dnsPath}.localForwardZones" (dns.localForwardZones or [ ])))
        # FS-440/FS-540: when the exit forwards public names, the controlled
        # validation namespace must still be served by the controlled
        # authority, so the core forwards that namespace to the authority
        # rather than to the public resolver.
        ++ (
          let
            va = dns.validationAuthority or null;
            fg = if builtins.isAttrs va then (va.forwardingGateway or { }) else { };
            delegation = if builtins.isAttrs va then (va.delegation or { }) else { };
          in
          if
            builtins.isAttrs va
            && (fg.enable or false)
            && builtins.isString (delegation.zone or null)
            && builtins.isList (delegation.ipv4 or null)
            && (delegation.ipv4) != [ ]
          then
            [
              {
                name = delegation.zone;
                relationId = "controlled-authority";
                forwardTo = delegation.ipv4 ++ (delegation.ipv6 or [ ]);
                forwardFirst = false;
              }
            ]
          else
            [ ]
        );
      requesterPolicies = builtins.map
        (policy:
          let
            requesterService = requireString "${dnsPath}.requesterPolicies[*].requesterService" (policy.requesterService or null);
            relationId = requireString "${dnsPath}.requesterPolicies[*].relationId" (policy.relationId or null);
            action = requireString "${dnsPath}.requesterPolicies[*].action" (policy.action or null);
            sourcePrefixes = normalizeStringList "${dnsPath}.requesterPolicies[*]" policy "sourcePrefixes";
            namespaces = normalizeStringList "${dnsPath}.requesterPolicies[*]" policy "namespaces";
          in
          if requesterService == "" || relationId == "" || sourcePrefixes == [ ] || namespaces == [ ] then
            failInventory "${dnsPath}.requesterPolicies[*]" "requires requesterService, relationId, sourcePrefixes, and namespaces"
          else if action != "refuse_non_local" && action != "allow" then
            failInventory "${dnsPath}.requesterPolicies[*].action" "must be allow for a forwarding-capable requester or refuse_non_local for a local-data-only requester (FS-560-HDS-010-SDS-020-SMS-020)"
          else
            { inherit requesterService relationId action sourcePrefixes namespaces; })
        (attrsList "${dnsPath}.requesterPolicies" (dns.requesterPolicies or [ ]));
      localOnlyPolicy =
        if dns ? localOnlyPolicy then
          let
            policy = requireAttrs "${dnsPath}.localOnlyPolicy" dns.localOnlyPolicy;
            providerService = requireString "${dnsPath}.localOnlyPolicy.providerService" (policy.providerService or null);
            relationId = requireString "${dnsPath}.localOnlyPolicy.relationId" (policy.relationId or null);
            namespaces = normalizeStringList "${dnsPath}.localOnlyPolicy" policy "namespaces";
            recursion = boolOrDefault "${dnsPath}.localOnlyPolicy.recursion" (policy.recursion or null) false;
            publicFallback = boolOrDefault "${dnsPath}.localOnlyPolicy.publicFallback" (policy.publicFallback or null) false;
            transitiveEgress = boolOrDefault "${dnsPath}.localOnlyPolicy.transitiveEgress" (policy.transitiveEgress or null) false;
            missAction = requireString "${dnsPath}.localOnlyPolicy.missAction" (policy.missAction or null);
          in
          if providerService == "" || relationId == "" || namespaces == [ ] || missAction != "refuse" then
            failInventory "${dnsPath}.localOnlyPolicy" "requires providerService, relationId, namespaces, and missAction=refuse"
          else if recursion || publicFallback || transitiveEgress then
            failInventory "${dnsPath}.localOnlyPolicy" "must not grant recursion, public fallback, or transitive egress"
          else
            {
              inherit
                providerService
                relationId
                namespaces
                recursion
                publicFallback
                transitiveEgress
                missAction
                ;
            }
        else
          null;
      reproducibilityWarnings = attrsList
        "${dnsPath}.reproducibilityWarnings"
        (dns.reproducibilityWarnings or [ ]);
      validationAuthority =
        if dns ? validationAuthority then
          validationAuthorityContract.normalize
            "${dnsPath}.validationAuthority"
            dns.validationAuthority
        else
          null;
      infraHostTtl =
        if dns ? infraHostTtl && builtins.isInt dns.infraHostTtl && dns.infraHostTtl > 0 then
          dns.infraHostTtl
        else
          null;
      infraLameTtl =
        if dns ? infraLameTtl && builtins.isInt dns.infraLameTtl && dns.infraLameTtl > 0 then
          dns.infraLameTtl
        else
          null;
      localZones = normalizeLocalZones dnsPath dns;
      localRecords = normalizeLocalRecords dnsPath dns;
      namespaceFallback = normalizeNamespaceFallback dnsPath dns;
      namespaceAuthority = normalizeNamespaceAuthority dnsPath dns;
      namespaceDiagnostics = normalizeNamespaceDiagnostics dnsPath dns;
      leaseNameScopes = normalizeLeaseNameScopes dnsPath dns namespaceAuthority namespaceFallback namespaceDiagnostics;
      recordPublications = normalizeRecordPublications dnsPath dns;
      protectedReservationPublications = normalizeProtectedReservationPublications dnsPath dns;
    in
    builtins.seq _forwarderConflict (
      builtins.seq _registeredUpstreamForwarderConflict ({ }
          // lib.optionalAttrs (implementation != null) { inherit implementation; }
          // lib.optionalAttrs (listen != [ ]) { inherit listen; }
          // lib.optionalAttrs (allowFrom != [ ]) { inherit allowFrom; }
          // { inherit forwarders outgoingInterfaces; }
          // lib.optionalAttrs (egress != null) { inherit egress; }
          // lib.optionalAttrs (serviceEndpointBindings != null) { inherit serviceEndpointBindings; }
          // lib.optionalAttrs (roles != { }) { inherit roles; }
          // lib.optionalAttrs (directEgressBlockedTenants != null) { inherit directEgressBlockedTenants; }
          // lib.optionalAttrs (upstreamResolvers != [ ]) { inherit upstreamResolvers; }
          // lib.optionalAttrs (recursionMode != null) { inherit recursionMode; }
          // lib.optionalAttrs strictEgress { inherit strictEgress; }
          # THE PROVIDER DNS FILE IS PUBLISHED, NOT ONLY CONSULTED.
          #
          # `hasUpstream` above already counts `dns.dnsFile` when it decides
          # `strictEgress`, but the field never reached the published record, so
          # a renderer could not see the upstream its own strict-egress posture
          # was justified by. The NixOS DNS renderer then failed closed on a
          # cobalt bundle that DID declare a provider DNS file:
          #
          #   DNS_RENDERER_CONTRACT_DIVERGENCE: forwarding mode lacks one
          #   dual-stack named-core resolver, one registered upstream, or a
          #   provider DNS file
          #
          # A fact that decides a gate has to be in the artifact the gate's
          # consumer reads. FS-540-045 accepts the provider DNS file as one of
          # the three forwarding upstream forms.
          // lib.optionalAttrs (registeredUpstreams != [ ]) { inherit registeredUpstreams; }
          // lib.optionalAttrs (builtins.isString (dns.dnsFile or null) && dns.dnsFile != "") {
            inherit (dns) dnsFile;
          }
          // lib.optionalAttrs (localForwardZones != [ ]) { inherit localForwardZones; }
          // lib.optionalAttrs (requesterPolicies != [ ]) { inherit requesterPolicies; }
          // lib.optionalAttrs (localOnlyPolicy != null) { inherit localOnlyPolicy; }
          // lib.optionalAttrs (dns ? reproducibilityWarnings) { inherit reproducibilityWarnings; }
          // lib.optionalAttrs (validationAuthority != null) { inherit validationAuthority; }
          // lib.optionalAttrs (infraHostTtl != null) { inherit infraHostTtl; }
          // lib.optionalAttrs (infraLameTtl != null) { inherit infraLameTtl; }
          // {
          inherit
            allowedUpstreamClasses
            policyMatrix
            routeContracts
            routePreference
            ;
        }
          // lib.optionalAttrs (localZones != [ ]) { inherit localZones; }
          // lib.optionalAttrs (localRecords != [ ]) { inherit localRecords; }
          // lib.optionalAttrs (namespaceFallback != null) { inherit namespaceFallback; }
          // lib.optionalAttrs (namespaceAuthority != [ ]) { inherit namespaceAuthority; }
          // lib.optionalAttrs (leaseNameScopes != [ ]) { inherit leaseNameScopes; }
          // lib.optionalAttrs (recordPublications != [ ]) { inherit recordPublications; }
          // lib.optionalAttrs (protectedReservationPublications != [ ]) { inherit protectedReservationPublications; }
          // lib.optionalAttrs (namespaceDiagnostics != [ ]) { inherit namespaceDiagnostics; }
      )
    );
}
