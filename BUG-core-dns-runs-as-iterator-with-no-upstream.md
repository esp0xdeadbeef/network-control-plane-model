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
