#!/usr/bin/env bash
# GAMP-ID: SMT-CPM-COBALT-SAT-DNS-FIXES-001
# GAMP-SCOPE: software-module-test
#
# Focused regressions found while bringing up the emulated cobalt-new SAT:
#   * access resolvers advertise their tenant resolver identity, not the fabric
#     p2p /31, so replies have a modeled return path and the relation firewall
#     authorizes the actual recursive source;
#   * a provider-overlay resolver selects the overlay DNS file from the binding's
#     selected egress surface, not a relation scope name;
#   * upstream-selector policy tables take their sources from the opposite lane
#     (cross-lane), so replies from the core follow destination return rules;
#   * a selector does not synthesize a host route to a local access service over
#     the policy-facing lane when the ingress lane already owns the covering
#     prefix (would loop resolver replies);
#   * the policy relation firewall includes every modeled DNS resolver source
#     identity when augmenting a DNS service's provider endpoints.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "${repo_root}/tests/lib/direct-test-guard.sh"

archive_json="$(mktemp)"
out_json="$(mktemp)"

flake-archive-offline --json "path:${repo_root}" >"${archive_json}"
labs_path="$(
  ARCHIVE_JSON="${archive_json}" nix eval --no-write-lock-file --impure --raw --expr '
    let
      archived = builtins.fromJSON (builtins.readFile (builtins.getEnv "ARCHIVE_JSON"));
      labs = archived.inputs."network-labs" or null;
    in
      if labs == null || (labs.path or null) == null then
        throw "tests: missing archived network-labs input path"
      else labs.path
  '
)"

intent_file="$(mktemp)"
trap 'rm -f "${archive_json}" "${out_json}" "${intent_file}"' EXIT
cat >"${intent_file}" <<EOF
let
  base = import ${labs_path}/examples/s-router-overlay-dns-lane-policy/intent.nix;
  site = base.esp0xdeadbeef.site-a;
  siteAttrs = site.communicationContract;
in
base
// {
  esp0xdeadbeef = base.esp0xdeadbeef // {
    site-a = site // {
      communicationContract = siteAttrs // {
        relations = siteAttrs.relations ++ [
          {
            action = "allow";
            from = { kind = "tenant"; name = "mgmt"; };
            id = "allow-mgmt-to-own-dns";
            priority = 17;
            returnBehavior = "stateful-return";
            to = { kind = "service"; name = "site-dns-mgmt"; };
            trafficType = "dns";
          }
        ];
      };
    };
  };
}
EOF

REPO_ROOT="${repo_root}" \
LABS_PATH="${labs_path}" \
INTENT_PATH="${intent_file}" \
  nix eval --no-write-lock-file --impure --json --expr '
let
  repo = builtins.getEnv "REPO_ROOT";
  labs = builtins.getEnv "LABS_PATH";
  flake = builtins.getFlake ("path:" + repo);
  lib = flake.inputs.nixpkgs.lib;

  # --- policy-routing-facts: upstream-selector table sources are cross-lane ---
  policyFacts = import (repo + "/src/cpm/ControlModule/runtime-targets/policy-routing-facts.nix") { inherit lib; };
  upstreamTarget = {
    role = "upstream-selector";
    effectiveRuntimeRealization.interfaces = {
      core-facing = {
        sourceKind = "p2p";
        runtimeIfName = "pcvous";
        renderedIfName = "pcvous";
        interfaceClass = { coreFacing = true; uplinkLane = true; };
        backingRef.lane = { kind = "uplink"; uplink = "onyx"; uplinks = [ "onyx" ]; };
      };
      exit-facing = {
        sourceKind = "p2p";
        runtimeIfName = "ppusaacvuo";
        renderedIfName = "ppusaacvuo";
        interfaceClass = { exitFacing = true; };
        backingRef.lane = { kind = "access-uplink"; access = "clients-vpn"; uplink = "onyx"; uplinks = [ "onyx" ]; };
      };
    };
  };
  upstreamOut = policyFacts upstreamTarget;
  policyFactsOk =
    upstreamOut.policyRoutingSources.pcvous == [ "exit-facing" ]
    && upstreamOut.policyRoutingSources.ppusaacvuo == [ "core-facing" ];

  # --- named-dns-binding: overlay DNS file selected by binding egress surface ---
  common = {
    attrsOrEmpty = value: if builtins.isAttrs value then value else { };
    failForwarding = path: message: throw "${path}: ${message}";
    uniqueStrings = values: lib.sort builtins.lessThan (lib.unique (builtins.filter (value: builtins.isString value && value != "") values));
  };
  bind = import (repo + "/src/cpm/ControlModule/runtime-targets/named-dns-binding.nix") {
    inherit lib common;
    enterpriseName = "ent";
    siteName = "site";
    sitePath = "ent.site";
    inventoryEndpoints = {
      access-dns = { ipv4 = [ "10.2.31.1" ]; ipv6 = [ "fd42:231::1" ]; };
      core-dns = { ipv4 = [ "10.1.1.10" ]; ipv6 = [ "fd42:dead:beef:2900::a" ]; };
    };
    serviceDefinitions = {
      access-dns = { providers = [ "access" ]; trafficType = "dns"; };
      core-dns = { providers = [ "core" ]; providerNode = "core"; trafficType = "dns"; recursionMode = "iterative"; };
    };
    allowedRelations = [
      { id = "access-to-core"; from = { kind = "service"; name = "access-dns"; }; to = { kind = "service"; name = "core-dns"; }; trafficType = "dns"; action = "allow"; }
      { id = "core-to-external"; from = { kind = "service"; name = "core-dns"; }; to = { kind = "external"; scope = "core-vpn-onyx"; }; trafficType = "dns"; action = "allow"; }
    ];
    siteDns = {
      warnings = [ ];
      recursive.bindings = [ {
        advertisedResolver = { kind = "service"; name = "access-dns"; };
        upstreamResolver = { kind = "service"; name = "core-dns"; node = "core"; };
        allowedAddressFamilies = [ "ipv4" "ipv6" ];
        egressSurface = { kind = "external"; uplinks = [ "onyx" ]; };
        returnBehavior = "symmetric";
      } ];
    };
    overlayProvisioning.onyx.providerContract = {
      interfaces = { wan = "iot-srv"; lan = "up-sel"; vpn = "overlay-onyx"; };
      profile.generatedPeer.dnsFile = "/run/secrets/onyx-dns";
    };
  };
  bindTargets = {
    access = {
      logicalNode.name = "access";
      effectiveRuntimeRealization.interfaces = {
        tenant = {
          sourceKind = "tenant";
          addr4 = "10.2.31.1/24";
          addr6 = "fd42:231::1/64";
          backingRef = { kind = "attachment"; name = "client"; };
        };
        uplink = {
          sourceKind = "p2p";
          runtimeIfName = "acce-clie-vpn";
          addr4 = "10.1.0.2/31";
          addr6 = "fd42:2000::2/127";
          backingRef.lane = { kind = "access-edge"; access = "access-ap"; };
        };
      };
      services.dns = { };
    };
    core = {
      logicalNode.name = "core";
      effectiveRuntimeRealization = {
        loopback = { addr4 = "10.1.1.10/32"; addr6 = "fd42:dead:beef:2900::a/128"; };
        interfaces = {
          fabric = {
            sourceKind = "p2p";
            runtimeIfName = "upst-sele";
            addr4 = "10.1.0.20/31";
            addr6 = "fd42:dead:beef:2000::14/127";
            backingRef = {
              id = "p2p-core-onyx";
              uplinks = [ "onyx" ];
              lane = { kind = "uplink"; uplink = "onyx"; uplinks = [ "onyx" ]; };
            };
            interfaceClass = { coreFacing = true; uplinkLane = true; };
          };
          overlay = {
            sourceKind = "overlay";
            runtimeIfName = "overlay-onyx";
            renderedIfName = "overlay-onyx";
            backingRef = { uplinks = [ "onyx" ]; };
            policyRoutingAllocation = { source = "control-plane-model"; tableId = 1003; tableRulePriority = 1003; };
          };
        };
      };
      services.dns = { };
    };
  };
  bound = bind bindTargets;
  namedDnsOk =
    (bound.core.services.dns.dnsFile or null) == "/run/secrets/onyx-dns"
    && (bound.core.services.dns.recursionMode or null) == "forwarding"
    && !((bound.core.services.dns.reproducibilityWarnings or [ ]) != [ ]);

  # --- forwarding.nix: augment DNS service endpoints with modeled resolver identity ---
  helpers = import (repo + "/src/cpm/cpm-contract-support.nix") { inherit lib; };
  forwarding = import (repo + "/src/cpm/firewall-intent/forwarding.nix") { inherit helpers lib; };
  forwardingOut = forwarding {
    policyEndpointBindings = {
      tenants.t = {
        runtimeBindings = [ { logicalNode = "access-t"; runtimeInterface = "tenant-t"; domains = [ { ipv4 = "10.2.31.0/24"; } ]; } ];
      };
      services = {
        access-dns = { providers = [ "access-t" ]; runtimeBindings = [ { logicalNode = "access-t"; runtimeInterface = "tenant-t"; } ]; };
        core-dns = { providers = [ "core" ]; runtimeBindings = [ { logicalNode = "core"; runtimeInterface = "up-t"; } ]; };
      };
      externals.wan = { uplinks = [ "onyx" ]; runtimeBindings = [ { logicalNode = "core"; } ]; };
    };
    services = [
      { name = "access-dns"; trafficType = "dns"; providers = [ "access-t" ]; providerTenants = [ "t" ]; providerEndpoints = [ { ipv4 = [ "10.2.31.1" ]; ipv6 = [ "fd42:231::1" ]; } ]; }
      { name = "core-dns"; trafficType = "dns"; providers = [ "core" ]; providerEndpoints = [ { ipv4 = [ "10.1.1.10" ]; } ]; }
    ];
    siteRelations = [
      { id = "rel"; action = "allow"; from = { kind = "service"; name = "access-dns"; }; to = { kind = "service"; name = "core-dns"; }; trafficType = "dns"; returnBehavior = "symmetric"; }
    ];
    trafficPaths = [
      { relationId = "rel"; requiresPolicy = true; nodePath = [ "access-t" "downstream-selector" "policy" "upstream-selector" "core" ]; stagePath = [ "access" "downstream-selector" "policy" "upstream-selector" "core" ]; }
    ];
    trafficTypeMatches = { dns = [ { family = "any"; proto = "udp"; dports = [ 53 ]; } ]; };
    target = {
      role = "policy";
      egressIntent = { eligible = true; exit = true; explicit = true; uplinks = [ "onyx" ]; wanInterfaces = [ "onyx" ]; };
      effectiveRuntimeRealization.interfaces = { };
    };
    interfaceRecords = [
      { sourceKind = "p2p"; sourceInterfaceName = "down-t"; runtimeIfName = "down-t"; backingRef.lane = { kind = "access"; access = "access-t"; }; }
      { sourceKind = "p2p"; sourceInterfaceName = "up-t"; runtimeIfName = "up-t"; backingRef.lane = { kind = "access-uplink"; access = "access-t"; uplink = "onyx"; uplinks = [ "onyx" ]; }; }
    ];
    runtimeTargets = {
      "access-t" = { role = "access"; services.dns = { listen = [ "10.2.31.1" "10.1.0.2" ]; outgoingInterfaces = [ "10.2.31.1" "10.1.0.2" ]; }; };
      core = { role = "core"; services.dns = { listen = [ "10.1.1.10" ]; outgoingInterfaces = [ "10.1.1.10" ]; }; };
    };
  };
  relRules = builtins.filter (rule: (rule.relationId or null) == "rel") forwardingOut.rules;
  sourcesOf = rule: builtins.map (prefix: prefix.prefix) (rule.sourcePrefixes or [ ]);
  allSources = builtins.concatMap sourcesOf relRules;
  forwardingOk = builtins.elem "10.1.0.2" allSources && relRules != [ ];

  # --- compiled example: advertised resolver identity and covered local endpoint route ---
  built = flake.lib.${builtins.currentSystem}.compileAndBuildFromPaths {
    inputPath = builtins.getEnv "INTENT_PATH";
    inventoryPath = labs + "/examples/s-router-overlay-dns-lane-policy/inventory-nixos.nix";
  };
  data = built.control_plane_model.data;
  targets = builtins.foldl'\'' (acc: enterprise:
    builtins.foldl'\'' (inner: site: inner // (site.runtimeTargets or { })) acc (builtins.attrValues data.${enterprise})
  ) { } (builtins.attrNames data);
  strip = value: builtins.head (lib.splitString "/" value);
  accessIdentityOk =
    builtins.all
      (target:
        let
          interfaces = target.effectiveRuntimeRealization.interfaces or { };
          tenantAddresses = lib.unique (
            builtins.concatMap
              (iface:
                lib.optionals ((iface.sourceKind or null) == "tenant") [
                  (strip (iface.addr4 or ""))
                  (strip (iface.addr6 or ""))
                ])
              (builtins.attrValues interfaces)
          );
          dns = target.services.dns or { };
          traffic = (dns.listen or [ ]) ++ (dns.outgoingInterfaces or [ ]);
        in
        builtins.all (address: builtins.elem (strip address) tenantAddresses) (lib.filter builtins.isString traffic))
      (builtins.filter (target: (target.role or null) == "access" && (((target.services.dns or { }).listen or [ ]) != [ ])) (builtins.attrValues targets));

  downstreamTargets = builtins.filter (target: (target.role or null) == "downstream-selector") (builtins.attrValues targets);
  endpointRoutes =
    builtins.concatMap
      (target:
        builtins.concatMap
          (ifName:
            let
              routes = (target.effectiveRuntimeRealization.interfaces.${ifName}.routes or { });
              allRoutes = (routes.ipv4 or [ ]) ++ (routes.ipv6 or [ ]);
            in
            map (route: route // { _if = ifName; }) allRoutes)
          (builtins.attrNames (target.effectiveRuntimeRealization.interfaces or { })))
      downstreamTargets;
  mgmtRoutes = builtins.filter
    (route:
      ((route.intent or { }).kind or null) == "service-endpoint-reachability"
      && builtins.elem (route.dst or "") [ "10.20.10.1/32" "fd42:dead:beef:10::1/128" ]
      && ((route.lane or { }).access or null) == "s-router-access-mgmt")
    endpointRoutes;
  localEndpointRouteOk =
    builtins.any (route: route._if == "p2p-s-router-access-mgmt-s-router-downstream-selector") mgmtRoutes
    && !(builtins.any (route: lib.hasPrefix "p2p-s-router-downstream-selector-s-router-policy" route._if) mgmtRoutes);
in {
  policyFacts = policyFactsOk;
  namedDns = namedDnsOk;
  forwarding = forwardingOk;
  accessIdentity = accessIdentityOk;
  localEndpointRoute = localEndpointRouteOk;
  sources = upstreamOut.policyRoutingSources;
  forwardingSources = allSources;
  accessIdentityTraffic = builtins.concatMap (target: (target.services.dns or {}).listen or []) (builtins.filter (target: (target.role or null) == "access") (builtins.attrValues targets));
  mgmtRouteSummaries = map (route: { ifName = route._if; dst = route.dst; access = (route.lane or {}).access or null; }) mgmtRoutes;
}
' >"${out_json}"

python3 - "${out_json}" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
checks = {
    "policyFacts": d["policyFacts"],
    "namedDns": d["namedDns"],
    "forwarding": d["forwarding"],
    "accessIdentity": d["accessIdentity"],
    "localEndpointRoute": d["localEndpointRoute"],
}
failed = [name for name, ok in checks.items() if not ok]
if failed:
    print("FAIL cobalt-sat-dns-model-fixes: " + ", ".join(failed), file=sys.stderr)
    print(json.dumps({
        "checks": checks,
        "sources": d.get("sources"),
        "forwardingSources": d.get("forwardingSources"),
        "mgmtRouteSummaries": d.get("mgmtRouteSummaries"),
    }, indent=2), file=sys.stderr)
    raise SystemExit(1)
print("PASS cobalt-sat-dns-model-fixes: resolver identity, provider DNS file, upstream return policy, local endpoint route, and DNS source ACL fixes")
PY
