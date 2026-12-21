# Canonical firewall rules, published by the producer.
#
# WHY
# ---
# FS-310: a renderer must fail the render rather than emit
# a rule whose policy authority is missing. `firewall/policy/**` decided WHICH
# rules exist and was deleted; it now throws, naming this collection. Nothing
# published it, so every target that needs a firewall was unrenderable.
#
# WHICH TARGETS GET AN ENTRY
# -------------------------
# One entry per target the CPM resolved firewall intent for: a `forwardingIntent`
# or a `natIntent` record, EVEN WHEN the record's rule set is empty.
#
# An empty entry is the model saying "no modelled allow". A renderer materializes
# it as a closed ruleset -- the emission layer's base rules plus `policy drop` --
# which is the explicit no-forward endpoint a core with no realized uplink is
# allowed to be (`tests/SMT-CPM-FIREWALL-ROLE-POLICY-001`). Omitting the entry
# instead leaves the renderer to decide whether the target has a firewall at all,
# which is a policy decision the renderer may not make (FS-310), and its only two
# options are wrong: invent transit policy, or drop the firewall entirely.
#
# A target with neither intent record publishes no entry: the model never
# resolved firewall intent for it, so it gets none. A renderer must not invent a
# collection entry -- or a firewall -- for it.
#
# SHAPE: THE MODEL'S OWN WORDS, NOT NFT SYNTAX
# --------------------------------------------
# A rule says what the model already states about it. Nothing here is an nft
# expression: the renderer spells these into nft text, exactly as it spells
# `canonicalPolicyRules` into `[RoutingPolicyRule]`. Which traffic is admitted is
# the model's; spelling it is the target's.
#
#   { target; enterprise; site;
#     forwardPairs; inputPairs;                     # admitted traffic
#     natInterfaces4; nat4SourcePrefixes;           # masquerade out of these
#     nat6Interfaces; nat6SourcePrefixes;
#     runtimeAddressSets; }                         # runtime-deferred addresses
#
# A pair is:
#
#   { iifname; oifname?; action; matches?; sourcePrefixes?;
#     destinationPrefixes?; destinationRuntimeAddresses?;
#     connectionState?; comment; }
#
#   iifname/oifname   the interfaces the pair crosses, in the model's name space
#                     (`runtimeIfName` / `renderedIfName`). Not the kernel name:
#                     FS-320 lets a renderer derive a valid runtime name when the
#                     target cannot carry the desired one, so the renderer resolves
#                     these to the interfaces it realized before spelling nft's
#                     `iifname`/`oifname`
#   action            accept | drop, from the model's relation verdict
#   matches           the relation's traffic matches ({ proto; dports; family })
#   sourcePrefixes    the modelled source scope ({ prefix; family })
#   destinationPrefixes / destinationRuntimeAddresses
#                     the modelled destination scope. A public-ingress tuple
#                     with a protected runtime /128 keeps that derivation here;
#                     dropping it would publish a port-wide accept the model
#                     never authorized (FS-230).
#   connectionState   established,related for a bounded return
#
# Those are the fields the renderer's emitter already understands
# (`renderRawMatch`, `sourcePrefixMatch`, `connectionState`), so the mapping is a
# split, not a decision.
#
# FORWARD VS INPUT
# ----------------
# A rule whose egress interface is this target's own tenant/edge surface admits
# traffic TO THE BOX (a client reaching its resolver), so it is an input pair and
# carries no `oifname`. Everything else is forwarded.
#
# ABSENT IS OMITTED, NOT NULL -- the same rule `canonical-policy-rules.nix`
# follows: the realized contract states an optional field by absence and reports
# an explicit `null` as a shape mismatch.
{ lib }:
cpm:
let
  attrsOrEmpty = value: if builtins.isAttrs value then value else { };
  listOrEmpty = value: if builtins.isList value then value else [ ];

  interfacesOf =
    target: attrsOrEmpty (attrsOrEmpty (target.effectiveRuntimeRealization or null).interfaces or null);

  renderedNameFor =
    interfaces: name:
    let
      iface = attrsOrEmpty interfaces.${name};
      rendered = iface.renderedIfName or null;
    in
    if builtins.isString rendered && rendered != "" then
      rendered
    else if builtins.isString (iface.runtimeIfName or null) && iface.runtimeIfName != "" then
      iface.runtimeIfName
    else
      name;

  # A rendered name is a local (host-facing) surface when the modelled interface
  # behind it is a tenant attachment: the box terminates that traffic, it does not
  # forward it. Derived from the model's own `sourceKind`, never from the name.
  localRenderedNames =
    interfaces:
    let
      names = builtins.attrNames interfaces;
      local =
        name:
        let
          iface = attrsOrEmpty interfaces.${name};
        in
        (iface.sourceKind or null) == "tenant"
        || (attrsOrEmpty (iface.interfaceClass or null)).serviceFacing or false;
    in
    map (name: renderedNameFor interfaces name) (builtins.filter local names);

  attrOr =
    name: value:
    if builtins.isAttrs value && value ? ${name} && value.${name} != null then
      { ${name} = value.${name}; }
    else
      { };

  matchesOf =
    rule:
    let
      matches = builtins.filter builtins.isAttrs (listOrEmpty (rule.matches or null));
    in
    if matches == [ ] then { } else { matches = matches; };

  sourcePrefixesOf =
    rule:
    let
      prefixes = builtins.filter (
        entry: builtins.isAttrs entry && builtins.isString (entry.prefix or null)
      ) (listOrEmpty (rule.sourcePrefixes or null));
    in
    if prefixes == [ ] then { } else { sourcePrefixes = prefixes; };

  destinationPrefixesOf =
    rule:
    let
      prefixes = builtins.filter (
        entry: builtins.isAttrs entry && builtins.isString (entry.prefix or null)
      ) (listOrEmpty (rule.destinationPrefixes or null));
    in
    if prefixes == [ ] then { } else { destinationPrefixes = prefixes; };

  destinationRuntimeAddressesOf =
    rule:
    let
      addresses = builtins.filter builtins.isAttrs (
        listOrEmpty (rule.destinationRuntimeAddresses or null)
      );
    in
    if addresses == [ ] then { } else { destinationRuntimeAddresses = addresses; };

  commentOf =
    rule:
    let
      comment = rule.comment or rule.relationId or null;
    in
    if builtins.isString comment && comment != "" then { comment = comment; } else { };

  pairOf =
    rule:
    {
      iifname = rule.fromInterface;
      action = if (rule.action or null) == "accept" then "accept" else "drop";
    }
    // (if builtins.isString (rule.toInterface or null) then { oifname = rule.toInterface; } else { })
    // matchesOf rule
    // sourcePrefixesOf rule
    // destinationPrefixesOf rule
    // destinationRuntimeAddressesOf rule
    // attrOr "connectionState" rule
    // commentOf rule;

  usableRule =
    rule:
    builtins.isAttrs rule && builtins.isString (rule.fromInterface or null) && rule.fromInterface != "";

  forwardingRulesOf =
    target:
    builtins.filter usableRule (listOrEmpty ((attrsOrEmpty (target.forwardingIntent or null)).rules or null));

  pairsForTarget =
    target:
    let
      interfaces = interfacesOf target;
      local = localRenderedNames interfaces;
      # A TENANT DESTINATION IS FORWARDED, NOT TERMINATED.
      #
      # `localRenderedNames` lists the target's tenant/edge surfaces, which is
      # the right signal for a service the box itself hosts: a tenant querying
      # its access resolver reaches the resolver process, so the pair belongs in
      # `input`. It is the wrong signal for a service or endpoint in that
      # tenant: the access node is a router there, and the packet must cross its
      # forward chain to the tenant bridge. The model already states which one a
      # rule is -- `to.kind = "tenant"` names a tenant endpoint/space, while
      # `to.kind = "service"` names a hosted service -- so classify from that
      # fact instead of the interface's sourceKind.
      #
      # Measured on the cobalt HAT: `allow-clients-to-tang` was published on
      # access-unlock as an input pair (`iif access-unlock`, no `oifname`) even
      # though its `toInterface` is `unlock` and the Tang box is a separate
      # tenant workload. The rendered input chain accepted a packet the kernel
      # only ever presents to the forward hook, so the request never reached
      # Tang while DNS (a service genuinely hosted on the access node) still
      # worked.
      isInput =
        rule:
        builtins.elem (rule.toInterface or null) local
        && ((attrsOrEmpty (rule.to or null)).kind or null) != "tenant";
      rules = forwardingRulesOf target;
      hookOf =
        rule:
        let
          explicit =
            if (rule.hook or null) == "input" || (rule.hook or null) == "output" || (rule.hook or null) == "forward" then
              rule.hook
            else
              null;
        in
        if explicit != null then explicit else if isInput rule then "input" else "forward";
    in
    {
      inputPairs = builtins.filter (rule: hookOf rule == "input") rules;
      outputPairs = builtins.filter (rule: hookOf rule == "output") rules;
      forwardPairs = builtins.filter (rule: hookOf rule == "forward") rules;
    };

  natOf =
    target:
    let
      nat = attrsOrEmpty (target.natIntent or null);
      strings = value: builtins.filter (entry: builtins.isString entry && entry != "") (listOrEmpty value);
    in
    {
      natInterfaces4 = strings (nat.masqueradeInterfaces4 or null);
      nat4SourcePrefixes = strings (nat.masqueradeSourcePrefixes4 or null);
      nat6Interfaces = strings (nat.masqueradeInterfaces6 or null);
      nat6SourcePrefixes = strings (nat.masqueradeSourcePrefixes6 or null);
    };

  # ONE RULE, ONE ENTRY: two relations authorizing the same traffic state the same
  # command, and publishing it twice makes a renderer emit two identical nft lines.
  #
  # ORDER IS MODEL MEANING. The rules reach a runtime target already sorted by
  # their declared priority (`resolve-firewall-intent.nix`), and nft evaluates a
  # chain top-down. Re-sorting the pair JSON here put an `accept` pair before a
  # `drop` pair with a lower priority, so the modeled deny became unreachable
  # (FS-180/FS-170). Dedupe therefore keeps the first occurrence, which is the
  # highest-priority statement of that exact command.
  dedupe =
    pairs:
    let
      step =
        state: pair:
        let
          key = builtins.toJSON pair;
        in
        if state.seen.${key} or false then
          state
        else
          {
            seen = state.seen // { ${key} = true; };
            result = state.result ++ [ pair ];
          };
    in
    (builtins.foldl' step { seen = { }; result = [ ]; } pairs).result;

  # A TARGET IS A FIREWALL TARGET WHEN THE MODEL RESOLVED FIREWALL INTENT FOR IT,
  # not when its rule set happens to be non-empty. The resolved record is the
  # authority; the pairs are its content.
  hasFirewallIntentRecord =
    target:
    builtins.isAttrs (target.forwardingIntent or null)
    || builtins.isAttrs (target.natIntent or null);

  entryFor =
    entryName: entry:
    let
      target = entry.target;
      pairs = pairsForTarget target;
      nat = natOf target;
    in
    if !(hasFirewallIntentRecord target) then
      null
    else
      {
        target = entryName;
        inherit (entry) enterprise site;
        forwardPairs = dedupe (map pairOf pairs.forwardPairs);
        # AN INPUT PAIR HAS NO EGRESS INTERFACE. The target terminates this
        # traffic, so the ingress is the whole address; leaving `oifname` on it
        # would make the emitter check a chain it is not in.
        inputPairs = dedupe (map (rule: builtins.removeAttrs (pairOf rule) [ "oifname" ]) pairs.inputPairs);
        # FS-483: output-hook control-plane admits carry only oifname; the
        # output chain has no iifname match and must not be rendered in forward.
        outputPairs = dedupe (map (rule: builtins.removeAttrs (pairOf rule) [ "iifname" ]) pairs.outputPairs);
        inherit (nat) natInterfaces4 nat4SourcePrefixes nat6Interfaces nat6SourcePrefixes;
        # EXPLICITLY EMPTY: a rule whose address is learned at runtime names an nft
        # set here instead of carrying an address. No modelled rule needs one
        # today, and an empty set says that instead of leaving a consumer to guess.
        runtimeAddressSets = { };
      };

  enterpriseNames = lib.sort builtins.lessThan (builtins.attrNames (cpm.data or { }));

  allEntries = builtins.concatMap (
    enterprise:
    let
      sites = attrsOrEmpty (cpm.data.${enterprise} or null);
    in
    builtins.concatMap (
      site:
      let
        targets = attrsOrEmpty (attrsOrEmpty (sites.${site} or null).runtimeTargets or null);
      in
      builtins.concatMap (
        targetName:
        let
          entry = entryFor targetName {
            inherit enterprise site;
            target = targets.${targetName};
          };
        in
        if entry == null then [ ] else [ entry ]
      ) (lib.sort builtins.lessThan (builtins.attrNames targets))
    ) (lib.sort builtins.lessThan (builtins.attrNames sites))
  ) enterpriseNames;
in
lib.sort (a: b: a.target < b.target) allEntries
