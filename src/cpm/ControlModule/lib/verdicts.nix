# The one verdict mapping for modeled actions.
#
# A relation that omits `action` used to be read as `allow` in five places in this
# module tree -- `dns-policy/default.nix`, `dns-policy/allowed-classes.nix`,
# `dns-policy/derived-services/context.nix` and twice in
# `cross-site-dns/overlay-service-allow-from.nix`. Those sites decide whether a
# relation grants DNS service access, so a relation written without an action
# granted access: the control plane published permission that the model never
# stated, and every renderer downstream then treated it as authoritative.
#
# The renderers had the mirror-image bug: some accepted only `allow`, some only
# `accept`, so the same contract rendered differently depending on the target.
# Both problems have one fix -- one mapping, and it fails closed:
#
#   * `allow` and `accept` permit;
#   * anything else, including an absent, unknown or misspelled action, denies.
#
# A model that means to permit traffic has to say so.
let
  permissive = [
    "allow"
    "accept"
  ];

  # Normalise a modeled action to "accept" or "drop". Anything that is not an
  # explicit permissive spelling is a drop, so a typo fails closed.
  verdict =
    action:
    if builtins.isString action && builtins.elem action permissive then "accept" else "drop";

  permits = action: verdict action == "accept";
  denies = action: verdict action == "drop";

  # --- projection ---------------------------------------------------------
  #
  # THIS MODULE IS NOT THE AUTHORITY.
  #
  # The reachability graph and the path-backed verdict live in
  # network-forwarding-model (implementation/lib/model/relation-verdicts.nix,
  # exported as `relationVerdicts`). CPM computes no reachability, so it may not
  # decide whether a relation is permitted -- it may only project the verdict the
  # forwarding model published.
  #
  # `permits`/`denies` above survive as the canonicaliser the compiler uses to
  # check the shape of an explicit verdict. They must not be used to grant: use
  # `projectedPermits`, which requires the published permission fact and denies
  # without it. It projects permission ONLY: reachability is never consulted,
  # because FS-323 forbids deriving, implying or repairing one from the other.
  projectedPermits =
    publishedVerdicts: relation:
    let
      id =
        if builtins.isAttrs relation then
          (if builtins.isString (relation.id or null) then relation.id else relation.relationId or null)
        else
          null;
      entry =
        if builtins.isAttrs publishedVerdicts && builtins.isString id then
          publishedVerdicts.byRelationId.${id} or null
        else
          null;
    in
    # FS-323: project the PERMISSION fact only. Reachability is a separate fact
    # and a permitted-but-unroutable flow is a reachability defect for the owning
    # layer to report -- it must not be resolved into a deny here, and a missing
    # permission is a deny by default because that is the modeled rule.
    builtins.isAttrs entry && (entry.permission or false) == true;

  projectedVerdict =
    publishedVerdicts: relation:
    if projectedPermits publishedVerdicts relation then "accept" else "drop";

in
{
  inherit
    permissive
    verdict
    permits
    denies
    projectedPermits
    projectedVerdict
    ;

  # Relation-shaped helpers, so a call site reads as the question it asks.
  relationPermits =
    relation:
    permits (
      if builtins.isAttrs relation then relation.action or null else null
    );

  relationDenies =
    relation:
    denies (
      if builtins.isAttrs relation then relation.action or null else null
    );

}
