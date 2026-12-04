# BLOCKED: the policy access lane's exit default is not installed in the table its rule selects

Measured 2026-12-04 on the cobalt HAT (the private site-acceptance harness at
`520e175`, nixos `6e10694e`, CPM `0de7ca1`, network-renderer-nixos `e135ffc2`), guest
`isp-cobalt`, guest-up and containers healthy:

```
$ nixos-container run policy -- ip -4 rule show | grep 10.2.30
1004:   from all to 10.2.30.0/24 iif upstream-dmz lookup 1004 ...
1009:   from all to 10.2.30.0/24 iif down-clie   lookup 1009 ...
1010:   from all to 10.2.30.0/24 iif down-clie   lookup 1010 ...
10004:  from 10.2.30.0/24 iif down-clie lookup 1004
11004:  from 10.2.30.0/24 iif down-clie lookup main suppress_prefixlength 0

$ nixos-container run policy -- ip -4 route show table 1004
10.1.0.24/31 dev down-clie scope link
10.1.1.0/32 via 10.1.0.24 dev down-clie
...
10.2.30.0/24 via 10.1.0.24 dev down-clie      <-- the tenant return route
(no 0.0.0.0/0)

$ nixos-container run policy -- ip route get 1.1.1.1 from 10.2.30.100
RTNETLINK answers: Network is unreachable

$ [tenant-client] ping -c3 1.1.1.1        -> 100% loss
$ [tenant-client] dig / curl              -> NO-RESOLUTION, https 000
```

The tenant's own rule (`10004`, table 1004) is correct and no sibling lane's
`From` scope shadows it any more (that was fixed in network-renderer-nixos
`b45c6fd0`/`e135ffc2`). What is missing is the exit default in table 1004.

## What the model publishes

`policy-lane-defaults.nix` copies an exit default into the lane of every
accepted flow (`ingressDefaultsFor`). For the policy's access-clients lane that
copy names the right lane (`access-clients`, table 1004) but is attached to the
ingress interface `down-clie`, where its gateway is off-link:

```
/etc/systemd/network/10-down-clie.network
  [Route] Destination=0.0.0.0/0  Gateway=10.1.0.41  Table=1004
  [Route] Destination=0.0.0.0/0  Gateway=10.1.0.43  Table=1004
```

`systemd-networkd` refuses both (gateway not on the interface's /31 link), so
`ip route show table 1004` never gets a default. `/etc/systemd/network` on the
same box does install the *uplink* lane defaults (tables 1009..1016), because
there the gateway is on-link.

## The fix shape that was tried and where it stops

Attaching the copy to the flow's EGRESS interface (whose peer is the gateway)
and stating the access lane's family table from the lane's defaults made the
model self-consistent:

```
p2p-...-uplink-wan : 0.0.0.0/0 via 10.1.0.43 lane { access = access-clients; tableId = 1004 }
p2p-...-down-clie  : lane.policyRoutingFamilyTable = { 4 = 1004; 6 = 1004; }
```

but the canonical projection does not carry that occurrence to the renderer:
`canonical-routes.nix` sets `tableId` from the *interface allocation* (1009),
and the route that reaches `canonicalRoutes` for `10.1.0.43` is the base
policy-derived default (`facts.intent` has no `policyTableComplement`), so

```
{ gateway = "10.1.0.43"; interface = "...--uplink-wan"; tableId = 1009;
  facts.lane = { access = "access-clients"; tableId = 1004; } }
```

The renderer's contract (`FS-310-HDS-020-SDS-010-SMS-060`, `FS-310-130`) is to
install the canonical occurrence exactly as published; it must not move that
route from 1009 to 1004 by re-deriving the lane from `backingRef`. Doing so in
the renderer is the repair that AGENTS.md records as reverted. Making the
canonical record state `tableId = 1004` is the producer change; it needs the
complement marker to survive to the canonical record (today it is dropped when
the base route wins the per-lane dedupe) and the renderer's device selection to
keep the egress interface.

## Next step (precise)

1. In `policy-lane-defaults.nix`, make the ingress copy carry a marker the
   canonical projection can read *after* `policyTableComplements` dedupes it
   against the base default (e.g. keep the copy as its own record keyed by
   lane/table, or mark the surviving record with the ingress lane).
2. In `canonical-routes.nix`, publish that route's `tableId` as its lane table
   (1004) and its `facts.lane`, so the renderer installs
   `default via 10.1.0.43 <uplink> table 1004` and the tenant's rule finds it.
3. Re-run the CPM gates (`FS-381-020`, `FS-315-020`, `FS-540-045`,
   `FS-800-013-020`, all green at `0de7ca1`), then the HAT:
   `hat-isp.py start cobalt && hat-isp.py client cobalt`.

Until then the tenant has DNS/tang discovery (green) but no internet egress,
so the HAT rows for ping/dns/https/ipv6-default/tang6 stay **NOT OK**.
