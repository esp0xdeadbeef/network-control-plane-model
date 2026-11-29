# BUG: the two ends of one fabric p2p link get different /31s

Status: open. Found on the cobalt HAT at model revision 415a126 (render-input printed by the
harness). Blocks the primary goal: a tenant cannot reach the core resolver.

## Symptom

From the tenant's access node, the core's service address is unreachable even though the core
listens on it:

    access-clients$ ip route get 10.1.1.8
    10.1.1.8 via 10.1.0.1 dev access-clients src 10.1.0.0

    access-clients$ ping -c1 10.1.1.8
    1 packets transmitted, 0 received, 100% packet loss

    core$ ss -lnu | grep ':53 '
    UNCONN 0 0   10.1.1.8:53   0.0.0.0:*

so the resolver exists, the address exists (on the core's `lo`), the route exists -- and the packet
is dropped at ARP because `10.1.0.1` is not a neighbour.

## Cause

The two ends of the same fabric link are allocated from *different* /31s:

    core            ens3              10.1.0.16/31   (its routes to access nodes use 10.1.0.17)
    access-clients  access-clients    10.1.0.0/31    (its route to the core uses 10.1.0.1)

`service-endpoint-routes.nix` computes the next hop correctly for the /31 it is given --
`p2pPeerAddress routeIface.addr4` -> the other address of the access node's own /31, i.e.
`10.1.0.1` -- but the core does not hold `10.1.0.1`, and it cannot: it holds `10.1.0.16`. One link
therefore has three addresses (`10.1.0.0`, `10.1.0.1`, `10.1.0.16`) and the gateway the access node
is told to use belongs to no interface on the site.

The intent is not the problem. `prod-network/testing/intent.nix` declares one p2p pool:

    p2p      = { ipv4 = "10.1.0.0/24"; ipv6 = "fd42:dead:beef:2000::/118"; };
    loopback = { ipv4 = "10.1.1.0/24"; ipv6 = "fd42:dead:beef:2900::/118"; };

and `lib/allocators/pool-capacity.nix` sizes it as `2 * (builtins.length transitLinks)` hosts --
i.e. the allocator itself believes both ends of a link come from the same pool and one /31 per
link suffices.

## What must hold

Each p2p link consumes exactly ONE /31 and both endpoints take an address from it: the core takes
`.1` and the access node `.0` (or the reverse), consistently for every link. A per-endpoint
allocation from the same pool is the defect; the renderer is faithful.

## How to verify the fix

On the HAT, after restart (`hat-isp.py start cobalt`) and `render-input network-control-plane-model`
showing the fixed revision:

    nixos-container run core -- ip -4 -o addr show          # must show the .1 of each access /31
    nixos-container run access-clients -- ip route get 10.1.1.8   # via <core's side of ITS /31>
    nixos-container run access-clients -- ping -c1 10.1.1.8       # 0% loss
    hat-isp.py client cobalt                                       # dns RESOLVED, https 301
