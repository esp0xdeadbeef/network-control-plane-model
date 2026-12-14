# Canonical runtime-target facts, published by the producer.
#
# WHY
# ---
# `network-renderer-nebula`'s host module selects which runtime target a host
# runs (`placement.host`), which logical node it is (`logicalNode`), and which
# containers realize it (`containers`). It reads those from the producer's model
# tree, which RR_RAW_CPM_INPUT forbids; `canonicalSites` (overlay facts) does not
# carry them.
#
# This publishes them as one flat, sorted list:
#
#   { enterprise, site, target, role, placementHost, logicalNode, containers,
#     interfaces, roles, advertisedRoutes, natIntent, forwardingIntent }
#
# A projection of the producer's own values -- nothing is re-derived -- so it
# cannot disagree with the model it came from.
{ lib }:
cpm:
let
  enterpriseNames = builtins.attrNames (cpm.data or { });

  targetEntries = builtins.concatMap
    (enterprise:
      let sites = cpm.data.${enterprise} or { }; in
      builtins.concatMap
        (site:
          let targets = (cpm.data.${enterprise}.${site}.runtimeTargets or { }); in
          map
            (targetName:
              let target = targets.${targetName}; in
              {
                inherit enterprise site;
                target = targetName;
                # FS-267-HDS-010-SDS-010-SMS-010: the roles this target holds, as a
                # SET. A target can be a core and an overlay terminator at once, and
                # the scalar `role` could name only one of those -- so a consumer
                # that keyed on the losing name could not find the function at all,
                # and had to infer it back from the whole-node `facts` blob below.
                #
                # `holds` is sorted and unique and always contains `primary`. The
                # canonical target's own `role` is the primary unless the model
                # states otherwise; nothing here is derived from names or order.
                roles =
                  let
                    primary = target.role or "unclassified";
                    declared =
                      if builtins.isList (target.roles or null) && target.roles != [ ] then
                        target.roles
                      else
                        [ primary ];
                    # `primary` is always a member: a target that holds its primary
                    # role is not an interesting statement, it is the invariant.
                    withPrimary = if builtins.elem primary declared then declared else declared ++ [ primary ];
                    unique =
                      builtins.foldl' (acc: r: if builtins.elem r acc then acc else acc ++ [ r ]) [ ] withPrimary;
                  in
                  {
                    inherit primary;
                    holds = builtins.sort builtins.lessThan unique;
                  };
                role = target.role or null;
                placementHost = (target.placement or { }).host or null;
                logicalNode = target.logicalNode or { };
                containers = target.containers or [ ];
                # The target's realized interfaces (logical name, backingRef,
                # sourceKind, addresses and routes). An overlay renderer plans
                # from these -- which lane an overlay interface carries and
                # which prefixes it routes -- so they are published rather than
                # re-read from the model.
                interfaces =
                  (target.effectiveRuntimeRealization or { }).interfaces or { };
                # THE RESOLVER'S OWN EGRESS CONTRACT IS A NAMED FACT.
                #
                # `runtimeOriginEgress` is the model's statement that this
                # target's service identity originates traffic (an access
                # resolver forwarding to the unlock resolver or the core
                # resolver), which source prefixes it uses, and which interface
                # carries the modeled default. The renderer consumes it from the
                # canonical target; omitting it here made a booted access node
                # originate the DNS query from the kernel's ambient main table,
                # which has no route to the peer tenant, so every local name
                # answered SERVFAIL while forwarded public names still worked.
                #
                # Named projections only: this is the contract, not a model
                # dump. A target without the contract publishes null.
                runtimeOriginEgress = target.runtimeOriginEgress or null;
                # THE WHOLE-NODE BLOB IS GONE, ON PURPOSE.
                #
                # `facts = target` republished the entire modelled target --
                # advertisements, natIntent, forwardingIntent, placement, roles,
                # every interface -- as one opaque field. That is what let a
                # renderer read whatever it happened to need without the schema
                # ever naming it, and it is how a downstream layer "made progress"
                # by re-deriving or pattern-matching a fact the producer never
                # published as a contract.
                #
                # A fact a renderer needs must be a NAMED field in this record (or
                # in `interfaces` / `roles`), so the schema can validate it and a
                # missing one fails closed upstream instead of being inferred
                # downstream. Named projections, not a model dump.
                # THE SERVICE CONTRACTS THIS TARGET PROVIDES.
                #
                # The named-projection rule below is why `facts` is gone; it is
                # not a reason to drop a fact a renderer must map. A container's
                # DNS relationship is exactly that: the access resolver forwards
                # to the named core resolver, and the renderer builds unbound's
                # forward-zone from it. Measured on the cobalt HAT, 2026-12-02:
                # the CPM published
                #   upstreamResolvers = [ { kind = "named-core-resolver"; ... } ]
                # for the access target, the canonical projection dropped it, and
                # the rendered resolver had no forward-zone at all -- every public
                # name answered SERVFAIL from the tenant while local names worked.
                #
                # `services` is modelled content (the normalized service contracts
                # the target provides), not a dump of the target record.
                services = target.services or { };
                advertisedRoutes =
                  (target.effectiveRuntimeRealization or { }).advertisedRoutes or target.advertisedRoutes or [ ];
                natIntent = target.natIntent or { };
                forwardingIntent = target.forwardingIntent or { };
              })
            (builtins.attrNames targets))
        (builtins.attrNames sites))
    enterpriseNames;

  keyOf = entry: "${entry.enterprise}/${entry.site}/${entry.target}";
in
{
  targets = builtins.sort
    (a: b: (keyOf a) < (keyOf b))
    (builtins.attrValues (
      builtins.listToAttrs (map (entry: { name = keyOf entry; value = entry; }) targetEntries)
    ));
}
