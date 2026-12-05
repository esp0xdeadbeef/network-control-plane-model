# THE CONSUMED-PATH DECLARATION FOR network-control-plane-model.
#
# FS-172-HDS-020-SDS-010-SMS-010: "every canonical JSON pointer a repository reads
# is declared, and every declared pointer is actually read". The audit is
# `tests/FS-172-HDS-020-SDS-010-SMS-010-boundary-manifest.sh`; it fails while this
# list is empty.
#
# AUTHOR IT FROM THE FS ROWS THIS REPOSITORY IMPLEMENTS, NOT FROM WHAT THE CODE
# READS. A declaration copied out of the source is a description of the current
# implementation, which is exactly what the audit is supposed to constrain; adding
# a path to silence the audit is a lie about the boundary
# (FS-172-HDS-020-SDS-010-SMS-010 §Module Responsibilities).
#
# Entries are EXACT dotted pointers with the FS row that grants each one, e.g.
#
#   { pointer = "canonicalInterfaces.identity.name"; fs = "FS-310-HDS-040-SDS-010-SMS-100"; }
#
# A wildcard, a bracket, a prefix or a bare section name is not a declaration and
# fails as BOUNDARY_NOT_EXACT.
#
# CPM is the composition stage. It consumes the compiler's forwarding intent and
# the public realization inventory, emits the scoped control-plane model
# (`control_plane_model`), and validates that emitted artifact before release. The
# pointers below are that input boundary plus the emitted artifact the runtime-model
# validator reads back; nothing outside it is consumed.
[
  # FS-181 Closed-World Policy Authority Set: the compiler's rule records (the
  # accepted allow/deny tuples with their source scopes and source prefixes) are
  # the policy authority CPM projects into firewall and forwarding intent.
  {
    pointer = "forwardingIntent.rules";
    fs = "FS-181";
    why = "the compiler-normalized authority rules: relation, from/to interface, source prefixes and return behaviour. CPM projects them and never derives a rule from a permission.";
  }

  # FS-030 Intent Authority Boundary: intent owns topology. The site's nodes and
  # links are read as modeled scope, not reconstructed from inventory or names.
  {
    pointer = "site.nodes";
    fs = "FS-030";
    why = "the modeled nodes of the site; the only source of node and scope existence.";
  }
  {
    pointer = "site.links";
    fs = "FS-030";
    why = "the modeled links between nodes; wiring is intent-owned topology, not realization.";
  }

  # FS-181 Closed-World Policy Authority Set: the site's interface tags and the
  # tenant/service attachments place a modeled relation on a node.
  {
    pointer = "site.policy";
    fs = "FS-181";
    why = "the modeled interface-tag and policy facts the closed authority set is evaluated against.";
  }
  {
    pointer = "site.attachments";
    fs = "FS-181";
    why = "the modeled tenant and service attachments that place an authority relation on a node.";
  }

  # FS-260 Default Site Fabric Chain: transit adjacencies and their ordering are
  # modeled facts. CPM never derives transit from reachability.
  {
    pointer = "site.transit";
    fs = "FS-260";
    why = "the modeled transit adjacencies and ordering the chain is realized as.";
  }
  {
    pointer = "site.uplinkNames";
    fs = "FS-260";
    why = "the compiler-emitted uplink identities the chain and its exits are named by.";
  }

  # FS-350 Prefix Subdivision and Reservation Authority: prefixes, domains and
  # endpoint ownership are modeled prefix authority.
  {
    pointer = "site.domains";
    fs = "FS-350";
    why = "the modeled tenant and external prefix domains an address is classified from.";
  }
  {
    pointer = "site.ownership";
    fs = "FS-350";
    why = "the modeled endpoint and prefix ownership CPM binds addresses and prefixes to.";
  }

  # FS-460 Remote Egress over Nebula and FS-470 Remote Egress over WireGuard:
  # both providers are records in the one modeled transport set; neither is
  # inferred from a provider name in inventory.
  {
    pointer = "site.transport";
    fs = "FS-460";
    why = "the modeled overlay transport set; the Nebula provider's records ride it.";
  }
  {
    pointer = "site.transport";
    fs = "FS-470";
    why = "the same modeled overlay transport set; the WireGuard provider's records ride it, under its own provider key.";
  }

  # FS-315-HDS-010-SDS-010-SMS-020 Policy-Table Lane Cardinality: the runtime
  # target record carries the per-target context table, lane occurrence and the
  # modeled target-originated selection. The runtime-model validator reads the
  # emitted record back to check that shape; the selection is never re-derived
  # from an environment default.
  {
    pointer = "site.runtimeTargets";
    fs = "FS-315-HDS-010-SDS-010-SMS-020";
    why = "the emitted per-target record with its interfaces, context tables and target-originated selection; read back by the runtime-model validator, not used as input meaning.";
  }

  # FS-040 Public Inventory Boundary: the public inventory may bind modeled
  # behaviour to hosts, interfaces, bridges, VLANs, endpoints, addresses and
  # deployment platforms. It never creates policy, reachability or trust.
  {
    pointer = "inventory.realization";
    fs = "FS-040";
    why = "the realization facts (nodes, interfaces, bridges, VLANs, addresses) an authority record is bound to.";
  }
  {
    pointer = "inventory.endpoints";
    fs = "FS-040";
    why = "the public endpoint addresses an advertised or routed target is resolved against.";
  }
  {
    pointer = "inventory.controlPlane";
    fs = "FS-040";
    why = "the inventory's platform binding of uplink egress mode, IPv6 prefix delegation and provider access; realization facts, not policy.";
  }
  {
    pointer = "inventory.deployment";
    fs = "FS-040";
    why = "the deployment platform records (hosts, substrate) that bind a target to a deployment, without adding meaning.";
  }
  {
    pointer = "inventory.dns";
    fs = "FS-040";
    why = "the inventory-side DNS realization records bound to the modeled DNS authority.";
  }
  {
    pointer = "inventory.sourceBindings";
    fs = "FS-040";
    why = "the explicit source-address binding facts used by the egress contracts.";
  }
  {
    pointer = "inventory.failureHandlingContracts";
    fs = "FS-040";
    why = "the inventory's explicit failure-handling realization contracts; preserved, not invented when absent.";
  }
  {
    pointer = "inventory.failureDiagnosticContracts";
    fs = "FS-040";
    why = "the inventory's explicit failure-diagnostic realization contracts; preserved, not invented when absent.";
  }
  {
    pointer = "inventory.operationalPrivacyContracts";
    fs = "FS-040";
    why = "the explicit operational-privacy contracts that bound what a diagnostic may name.";
  }

  # FS-050 Protected Inventory Boundary: protected values and the references to
  # them are their own source class; CPM carries the reference, never the secret.
  {
    pointer = "inventory.secretSources";
    fs = "FS-050";
    why = "the protected-value source references a modeled behavior resolves its secret through.";
  }
  {
    pointer = "inventory.secretDeclarations";
    fs = "FS-050";
    why = "the protected-value declarations (identity, owner, material form) without plaintext.";
  }
  {
    pointer = "inventory.secretBasePath";
    fs = "FS-050";
    why = "the protected material's realization base path; a reference, never plaintext.";
  }

  # FS-040 Public Inventory Boundary: the realization collection is read through
  # its own root by the runtime and route modules (fabric links, loopbacks,
  # selectors and the explicit route entries).
  {
    pointer = "realization.nodes";
    fs = "FS-040";
    why = "the inventory's node realization records a target is bound to.";
  }
  {
    pointer = "realization.interfaces";
    fs = "FS-040";
    why = "the inventory's interface realization records (addresses, adapters, carriers).";
  }
  {
    pointer = "realization.fabricLinks";
    fs = "FS-040";
    why = "the inventory's fabric-link realization records the modeled links are bound to.";
  }
  {
    pointer = "realization.loopback";
    fs = "FS-040";
    why = "the inventory's loopback realization records the router identity is bound to.";
  }
  {
    pointer = "realization.selectors";
    fs = "FS-040";
    why = "the inventory's selector realization records; the selector is not inferred from a hostname.";
  }
  {
    pointer = "realization.routeEntries";
    fs = "FS-040";
    why = "the inventory's explicit route entries; reachability is bound, never synthesized.";
  }

  # FS-161 Canonical Realization Authority Boundary: the scoped CPM output is the
  # canonical artifact. The runtime-model validator and the cross-site DNS join
  # read it back to validate the release; it is not re-read as input meaning.
  {
    pointer = "control_plane_model.data";
    fs = "FS-161";
    why = "the emitted scoped control-plane artifact, validated before release and joined across sites by DNS; the shape is checked, not repaired.";
  }
]
