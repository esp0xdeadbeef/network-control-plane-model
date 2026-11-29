{ lib
, helpers
, common
, ipam
, policyDerivedDnsAllowedClassesForListeners
, policyDerivedDnsForwardersForListeners
, policyDerivedDnsUpstreamRecordsForListeners
,
}:

let
  inherit (helpers) hasAttr sortedNames;
  addDnsContracts = import ./dns-contracts.nix {
    inherit
      lib
      helpers
      common
      policyDerivedDnsAllowedClassesForListeners
      policyDerivedDnsForwardersForListeners
      policyDerivedDnsUpstreamRecordsForListeners
      ;
  };
  addStateContracts = import ./state-contracts.nix {
    inherit common;
  };
  # FS-310-HDS-020-SDS-010-SMS-060: the facts that decide a route's lane
  # occurrence -- `policyRoutingSources` and `networkBehavior` -- must come from
  # the model, not from a renderer's reading of interface topology. Published on
  # every target here, so no target can render without them.
  addPolicyRoutingFacts = import ./policy-routing-facts.nix { inherit lib; };
  # A CORE RESOLVER WITH A PLAIN FORWARDER IS NOT SOURCE-PINNED.
  #
  # The pin (`outgoingInterfaces`) is the node's modelled resolver identity -- right when the upstream
  # is a named-core resolver on that fabric, wrong when it is a plain address reached over another exit.
  # Measured on the cobalt HAT: core sent DNS from 10.1.0.16 while 10.0.2.3 routes via wan as
  # 192.0.2.102, so the query never left the box and every tenant lookup timed out.
  #
  # Applied HERE, on the finished target, because `outgoingInterfaces` has several writers and the
  # role is only reliable at this level (the same rule inside dns-contracts did not reach the record
  # the canonical projection publishes).
  stripCoreSourcePin =
    role: target:
    let
      services = common.attrsOrEmpty (target.services or null);
      targetDns = common.attrsOrEmpty (services.dns or null);
      roles = common.attrsOrEmpty (targetDns.roles or null);
      recursionRole = common.attrsOrEmpty (roles.recursion or null);
      plain =
        role == "core"
        && common.listOrEmpty (targetDns.forwarders or null) != [ ]
        && common.listOrEmpty (targetDns.upstreamResolvers or null) == [ ];
    in
    if !plain then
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
in
{ accessAdvertisements
, firewallIntent
, normalizedRuntimeTargets
,
}:
builtins.listToAttrs (
  builtins.map
    (targetName:
    let
      hasAccessAdvertisements = hasAttr targetName accessAdvertisements;
      advertisementAttrs =
        if hasAccessAdvertisements then
          { advertisements = accessAdvertisements.${targetName}; }
        else
          { };
      # FS-410/FS-540: an interface whose modeled MTU is below the Ethernet
      # default cannot carry full-size segments. Publish the clamp set on the
      # target (the renderer reads `clampMssInterfaces`) so tunnels and
      # provider sessions clamp TCP MSS on the forwarding path. WAN clamp
      # authority continues to come from the NAT intent.
      clampMssInterfaces =
        let
          interfaces = common.attrsOrEmpty (
            (common.attrsOrEmpty normalizedRuntimeTargets.${targetName}.effectiveRuntimeRealization or null).interfaces or null
          );
          reduced =
            builtins.filter
              (iface: builtins.isInt (iface.mtu or null) && iface.mtu < 1500)
              (builtins.attrValues interfaces);
        in
        builtins.sort builtins.lessThan (
          common.uniqueStrings (map (iface: iface.runtimeIfName or null) reduced)
        );
      intentAttrs =
        (if hasAttr targetName firewallIntent.natByTarget then { natIntent = firewallIntent.natByTarget.${targetName}; } else { })
        // lib.optionalAttrs (clampMssInterfaces != [ ]) { inherit clampMssInterfaces; }
        // (if hasAttr targetName firewallIntent.forwardingByTarget then { forwardingIntent = firewallIntent.forwardingByTarget.${targetName}; } else { });
    in
    {
      name = targetName;
      # OUTERMOST on purpose: `addStateContracts` re-merges `services.dns` after the DNS contracts
      # run, so a rule applied inside the chain is overwritten (measured -- the probe still showed the
      # pin after moving it one level in).
      value = stripCoreSourcePin (normalizedRuntimeTargets.${targetName}.role or null) (
        addPolicyRoutingFacts (
          addStateContracts targetName (addDnsContracts (normalizedRuntimeTargets.${targetName} // intentAttrs // advertisementAttrs))
        )
      );
    })
    (sortedNames normalizedRuntimeTargets)
)
