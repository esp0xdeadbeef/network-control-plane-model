# BUG: core-dns is rendered as a recursive iterator with no forward zone, so every name is SERVFAIL

Status: open. Found on the cobalt HAT at cpm 415a126.

## Symptom

Every DNS query the site makes through the modelled core resolver fails:

    upstream-selector$ dig @10.1.1.8 example.com
    ;; ->>HEADER<<- opcode: QUERY, status: SERVFAIL

and, one level down, the resolver says why:

    core$ unbound-control verbosity 3 ; dig @10.1.1.8 example.com   (from an allowed source)
    unbound[428]: info: iterator operate: query example.com. A IN
    unbound[428]: debug: Failed to get a delegation, giving up
    unbound[428]: debug: return error response SERVFAIL

## Cause

The core's `unbound` has no forward zone at all:

    core$ grep -rhE "forward-zone|forward-addr|name:" /etc/unbound/unbound.conf /etc/unbound/conf.d/*.conf
      username: ""

It is a pure iterator, on a site whose only route to the internet is an emulated ISP, so it can
never obtain a delegation. The access nodes, by contrast, DO get forward zones:

    access-clients$ grep forward /etc/unbound/...
      forward-zone: name: "."  forward-addr: 10.1.1.8
      forward-zone: name: "90.2.10.in-addr.arpa."  forward-addr: 10.2.90.1
      ...

So the chain is: tenant -> access unbound (forward zone -> 10.1.1.8) -> core unbound (no zone ->
SERVFAIL). The reply path itself is fine and was measured:

    tcpdump -ni ens3 "udp port 53" while the selector queried
    19:20:00.863312 IP 10.1.0.17.54548 > 10.1.1.8.53: A? example.com.
    19:20:00.868465 IP 10.1.1.8.53 > 10.1.0.17.54548: ServFail

## What must hold

`core-dns` is bound to the core's `wan` interface in the intent
(`recursiveDnsBinding "clients-dns" "core-dns" "core" "wan"` and the same for every resolver), so the
model knows which terminal attachment carries its recursion. The resolver must be rendered with a
forward zone to the upstream that attachment names -- the same `dnsService.upstreamResolvers`
machinery the renderer already implements for the access nodes
(`s88/ControlModule/render/containers/dns-services/authority.nix`), not a resolver invented by the
renderer and not an empty iterator.

## Verification

    nixos-container run core -- sh -c 'grep forward /etc/unbound/*.conf /etc/unbound/conf.d/*.conf'
    nixos-container run upstream-selector -- dig +short @10.1.1.8 example.com    # answers
    hat-isp.py client cobalt                                                     # dns RESOLVED

## Update: the forwarder is gated by a mode the contract will not let a fixture set

Three attempts on the HAT, all measured, all negative:

1. inventory `services.dns.upstreamResolvers` on the core node  -> core unbound.conf unchanged.
2. intent `coreDnsService.forwarders = [ "10.0.2.3" ]`          -> core unbound.conf unchanged.
3. same, plus `recursionMode = null`                            -> the render refuses to run:

     error: input contract failure: runtimeTargets.esp0xdeadbeef-cobalt-core.s...

Read of the gate (`network-renderer-nixos/s88/.../dns-services/authority.nix`):

    rootForwarders =
      if recursionMode == "forwarding" then namedCoreAddresses
      else if recursionMode == null then legacyForwarders
      else [ ];

    legacyForwarders = if dnsService ? forwarders then stringList dnsService.forwarders else ...

and the compiler defaults `recursionMode` to `"iterative"`
(`network-compiler/lib/stages/dns-contract/services.nix`), which falls into `else` -> `[ ]`. So a
declared forwarder is inert unless the mode is `"forwarding"` (which resolves forwarders from
modelled named-core-resolvers, not from a plain address) or `null` -- and `null` is rejected by an
input contract on the runtime target.

## Conclusion

There is no modelled way today to give the provider-node resolver a plain upstream. A site whose
internet is an emulated ISP (the HAT, and any SAT fixture) therefore cannot have working DNS:
`core-dns` is forced into iterative mode with no delegation path. This needs one of

  * a contract-legal "static upstream for a provider-node resolver" (an intent field the model
    publishes and the renderer forwards), which is a GAMP row and a producer change; or
  * a modelled source for the resolver's upstream -- the wan terminal's DHCP option 6, which the
    inventory already requests -- likewise a GAMP row; or
  * relaxing the renderer gate so `forwarders` is honoured in `iterative` mode when the resolver
    owns a modeled egress, which contradicts the current FS-540 wording and needs that wording
    changed first.

Guessing between those is a design decision, not a bug fix.
