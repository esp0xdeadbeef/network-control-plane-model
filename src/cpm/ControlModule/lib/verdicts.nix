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
in
{
  inherit
    permissive
    verdict
    permits
    denies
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
