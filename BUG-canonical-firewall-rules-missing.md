# BUG: `canonicalFirewallRules` has no producer, and the renderer fails closed on it

`FS-310-HDS-010-SDS-010-SMS-110` names the firewall rule set as a canonical collection and
the renderer refuses to build firewall policy without it:

```
error: FS-310-HDS-010-SDS-010-SMS-110: the bundle publishes no 'canonicalFirewallRules'
for this target; the renderer will not build firewall policy (use the canonical collection
from network-control-plane-model; network-realization-schema b041584)
```

This is the next chokepoint on the same path as `FS-310-HDS-040-SDS-010-SMS-101`
(`canonicalPolicyRules`, fixed in `d9cd6b2`). It is reachable from a host with no router in
it: `s-tau`'s `upgrade-firmware` specialisation forces its nixos-shell VM images, which are
router configs, and the throw is raised while evaluating
`containers.access-vlan2.config`.

## Measured

Render path: `nixos/prod-network/testing/intent-neon.nix` + `inventory-neon.nix`
(`hostName = s-router-neon-new`), through CPM → `network-realization-model` →
`network-renderer-nixos`.

```
grep -rn canonicalFirewallRules src/ flake.nix        ->  zero matches
```

So the producer half does not exist at all. The two seams that would have to carry it do:
`network-realization-model/lib/boundary/cpm-input.nix` already projects
`control_plane_model.canonicalFirewallRules`, and `boundary/consumed-paths.nix` already
declares the pointer — both are waiting on the producer, not on the projection.

## Why the obvious next step is worse than the current failure

Publishing `canonicalFirewallRules` as a projection of what this repository already
publishes — `forwardingIntent.rules` plus `firewallIntent.natByTarget`, which are model
vocabulary: `{ action, fromInterface, toInterface, matches, sourcePrefixes, comment }` —
renders an EMPTY firewall instead of throwing.

The renderer's emitter keeps only nft expression **text**:

```nix
rawRuleEntries = scopePrefix: rules:
  map (rule: …) (lib.filter (rule: builtins.isString rule && rule != "") rules);
```

Measured, passing one real CPM rule (`allow-vlan2-to-vlan2-dns`, `access-vlan2 -> lan2`,
udp/53, `192.168.1.0/24`) as `forwardRules` to
`s88/ControlModule/firewall/emission/render-ruleset.nix` emits this and nothing else:

```
table inet router {
  chain input  { type filter hook input  priority filter; policy drop; … }
  chain forward { type filter hook forward priority filter; policy drop;
                  ct state invalid drop; ct state established,related accept }
  chain output { type filter hook output priority filter; policy drop; … }
}
```

Every model rule is silently dropped by the `isString` filter, and the chain policy is
`drop`. The result is not a smaller firewall — it is a device that forwards nothing, with no
error at all. An explicit throw is the correct current behaviour; the collection may not be
published before the vocabulary is settled.

## What a fix has to settle first

The collection's entry vocabulary is the open question, not the plumbing. Two candidate
shapes exist and they are not interchangeable:

1. **nft expression text** (`iifname "access-vlan2" oifname "lan2" udp dport 53 accept
   comment "…"`) — what the emitter consumes today. The producer then spells nft syntax,
   including match expansion, address-family splitting, set references for runtime-learned
   addresses (`runtimeAddressSet`), and MSS clamping. That is the 1 992 LOC
   `network-renderer-nixos/s88/ControlModule/firewall/policy/**` moved into this repository;
   the module is deleted there and every file is a `throw` stub naming this row.
2. **model rules** (`forwardingIntent.rules` unchanged) — the renderer spells them. That is
   the division `canonicalPolicyRules` uses, but it puts match rendering, rule ORDER and
   chain placement back in the renderer, which is the decision this row exists to remove.

`FS-310-HDS-040-SDS-010-SMS-101` settled the equivalent question for policy by making the
producer state `{ priority; table; from; iif; family; suppressPrefixLength }` — a record, not
a syntax fragment — and having the renderer map it one-to-one. The firewall row has not been
settled that way, and choosing here would be inventing the contract.

## Why it is not a lock bump

`s-router-neon-prod` and `s-router-legacy-prod` render today only because they pin renderer
revisions that predate the deletion (`c8556986`, `d78c529e`). Nothing in this repository can
be repinned to make the main chain render: the renderer's fail-closed throw is deliberate,
and the collection it wants has to be built.

## Status

BLOCKED on the vocabulary decision in the row that owns it
(`FS-310-HDS-010-SDS-010-SMS-110`) plus the producer that spells it. The policy half of the
same path is fixed and pushed (`d9cd6b2` here, `a727936`/`bad278a`/`6fffc4c` in
`network-realization-schema`, `154a23f`/`fbfe55a` in `network-realization-model`,
`84e37ed8`/`ad76db8e` in `network-renderer-nixos`).
