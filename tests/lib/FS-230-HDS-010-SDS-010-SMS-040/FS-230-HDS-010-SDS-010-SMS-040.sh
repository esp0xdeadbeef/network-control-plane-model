#!/usr/bin/env bash
set -euo pipefail
# GAMP-ID: FS-230-HDS-010-SDS-010-SMS-040
# GAMP-SCOPE: software-module-test

repo_root="${SMS_TEST_REPO_ROOT:-$(git -C "$(dirname "${BASH_SOURCE[0]}")" rev-parse --show-toplevel)}"
source "${repo_root}/tests/lib/direct-test-guard.sh"

REPO_ROOT="${repo_root}" nix eval --no-write-lock-file --impure --expr '
  let
    root = builtins.getEnv "REPO_ROOT";
    flake = builtins.getFlake ("path:" + root);
    lib = flake.inputs.nixpkgs.lib;
    ipam = import (root + "/src/cpm/ipam.nix") { inherit lib; };
    helpers = import (root + "/src/cpm/cpm-contract-support.nix") { inherit lib; };
    common = import (root + "/src/cpm/Site/build-data/common.nix") {
      inherit helpers ipam;
      enterpriseRoot = { };
    };
    build = import (root + "/src/cpm/firewall-intent/public-ingress.nix") {
      inherit helpers lib ipam;
    };
    buildForwarding = import (root + "/src/cpm/firewall-intent/forwarding.nix") {
      inherit helpers lib;
    };
    buildCanonicalFirewall = import (root + "/src/cpm/canonical-firewall-rules.nix") { inherit lib; };
    sourceFile = "/run/secrets/lab-dmz-ipv6-prefix";
    runtimePrefix = {
      allocation = "runtime";
      family = "ipv6";
      name = "dmz-public";
      source = "intent-routed-prefix";
      inherit sourceFile;
      delegatedPrefixLength = 48;
      perTenantPrefixLength = 64;
      slot = 7;
    };
    ipv6Authority = {
      sourceScope = "internet";
      publicSurface = "wan";
      targetService = "nebula";
      targetPort = 4242;
      returnBehavior = "stateful-return";
      sourcePreservation = "preserve-source";
      translationMode = "none";
      family = "ipv6";
      tuples = [ { protocol = "udp"; publicPort = 4242; } ];
    };
    ipv6DualTuple = ipv6Authority // {
      tuples = [
        { protocol = "tcp"; publicPort = 4242; }
        { protocol = "udp"; publicPort = 4242; }
      ];
    };
    dualRelation = relation // {
      publicIngressTupleAuthority = ipv6DualTuple;
    };
    dualRecords = build {
      siteAttrs.communicationContract.relations = [ dualRelation ];
      inherit services policyEndpointBindings;
      interfaceRecords = builtins.attrValues core.effectiveRuntimeRealization.interfaces;
      routedPrefixesByTenant.dmz = [ runtimePrefix ];
      target = core;
      targetName = "core";
    };
    ipv6TcpOnly = ipv6Authority // {
      tuples = [ { protocol = "tcp"; publicPort = 4242; } ];
    };
    tcpOnlyRelation = relation // {
      publicIngressTupleAuthority = ipv6TcpOnly;
    };
    singleProtocolRecords = build {
      siteAttrs.communicationContract.relations = [ tcpOnlyRelation ];
      inherit services policyEndpointBindings;
      interfaceRecords = builtins.attrValues core.effectiveRuntimeRealization.interfaces;
      routedPrefixesByTenant.dmz = [ runtimePrefix ];
      target = core;
      targetName = "core";
    };
    ipv6MixedPorts = ipv6Authority // {
      tuples = [
        { protocol = "tcp"; publicPort = 4242; }
        { protocol = "udp"; publicPort = 5353; }
      ];
    };
    mixedPortsRelation = relation // {
      publicIngressTupleAuthority = ipv6MixedPorts;
    };
    mixedPortsRecords = build {
      siteAttrs.communicationContract.relations = [ mixedPortsRelation ];
      inherit services policyEndpointBindings;
      interfaceRecords = builtins.attrValues core.effectiveRuntimeRealization.interfaces;
      routedPrefixesByTenant.dmz = [ runtimePrefix ];
      target = core;
      targetName = "core";
    };
    countRecords = rs: builtins.length rs;
    forwardingRuleCount = fw: builtins.length fw.rules;
    activeNode = "access";
    unrelatedNode = "unrelated-access";
    relation = {
      id = "allow-wan-to-nebula-ipv6";
      action = "allow";
      from = { kind = "external"; };
      to = { kind = "service"; name = "nebula"; };
      publicIngressTupleAuthority = ipv6Authority;
    };
    services = [ {
      name = "nebula";
      providerTenants = [ "dmz" ];
      providerEndpoints = [ {
        name = "nebula-endpoint";
        ipv4 = [ "192.0.2.42" ];
        ipv6 = [ "fd00:7::4242" ];
      } ];
    } ];
    policyEndpointBindings.tenants.dmz.runtimeBindings = [ { logicalNode = "access-dmz"; } ];
    core = {
      role = "core";
      effectiveRuntimeRealization = {
        loopback.addr4 = "10.19.0.3/32";
        interfaces = {
          ppp0 = {
            sourceKind = "pppoe-session";
            runtimeIfName = "ppp0";
            backingRef.name = "wan";
          };
          core-upstream = {
            sourceKind = "p2p";
            runtimeIfName = "ens3";
            addr4 = "10.10.0.6/31";
            addr6 = "fd00:1000::6/127";
            backingRef.lane = { kind = "uplink"; uplink = "wan"; };
            routes.ipv6 = [ runtimePrefix ];
          };
        };
      };
    };
    records = build {
      siteAttrs.communicationContract.relations = [ relation ];
      inherit services policyEndpointBindings;
      interfaceRecords = builtins.attrValues core.effectiveRuntimeRealization.interfaces;
      routedPrefixesByTenant.dmz = [ runtimePrefix ];
      target = core;
      targetName = "core";
    };
    record = builtins.head records;
    routeAugment = import (root + "/src/cpm/ControlModule/runtime-targets/public-ingress-routes.nix") {
      inherit lib common;
    };
    routeIface = runtimeIfName: lane: {
      sourceKind = "p2p";
      inherit runtimeIfName;
      backingRef.lane = lane;
      addr6 = "fd00:1000::2/127";
    };
    runtimeTargets = {
      core = core // { natIntent.publicIngress = [ record ]; };
      upstream = {
        role = "upstream-selector";
        effectiveRuntimeRealization.interfaces = {
          to-policy = routeIface "policy-dmz" { kind = "access-uplink"; access = "access-dmz"; uplink = "wan"; };
          to-core = routeIface "core" { kind = "uplink"; uplink = "wan"; };
        };
      };
      policy = {
        role = "policy";
        effectiveRuntimeRealization.interfaces = {
          to-downstream = routeIface "down-dmz" { kind = "access"; access = "access-dmz"; };
          to-upstream = routeIface "up-dmz" { kind = "access-uplink"; access = "access-dmz"; uplink = "wan"; };
        };
      };
      downstream = {
        role = "downstream-selector";
        effectiveRuntimeRealization.interfaces = {
          to-access = routeIface "access-dmz" { kind = "access-edge"; access = "access-dmz"; };
          to-policy = routeIface "policy-dmz" { kind = "access"; access = "access-dmz"; };
        };
      };
      access = {
        role = "access";
        logicalNode.name = "access-dmz";
        effectiveRuntimeRealization.interfaces = {
          tenant = (routeIface "tenant-dmz" { kind = "tenant"; }) // {
            sourceKind = "tenant";
            backingRef.name = "dmz";
          };
          to-downstream = routeIface "downstream" { kind = "access-edge"; access = "access-dmz"; };
        };
      };
      unrelated-access = {
        role = "access";
        logicalNode.name = "access-unrelated";
        effectiveRuntimeRealization.interfaces = {
          tenant = {
            sourceKind = "tenant";
            runtimeIfName = "tenant-unrelated";
            backingRef.name = "unrelated";
          };
          to-downstream = {
            sourceKind = "p2p";
            runtimeIfName = "downstream-unrelated";
            backingRef.lane = {
              kind = "access-edge";
              access = "access-unrelated";
            };
          };
        };
      };
    };
    augmented = routeAugment runtimeTargets;
    dualAugmented = routeAugment (runtimeTargets // {
      core = core // { natIntent.publicIngress = dualRecords; };
    });
    canonicalEntries = buildCanonicalFirewall {
      data.ent.site.runtimeTargets = augmented;
    };
    canonicalEntryFor =
      name:
      builtins.head (builtins.filter (entry: entry.target == name) canonicalEntries);
    canonicalPairFor =
      name:
      let entry = canonicalEntryFor name; in
      builtins.head (
        builtins.filter
          (pair: lib.hasPrefix relation.id (pair.comment or ""))
          (entry.forwardPairs ++ entry.inputPairs)
      );
    rulesFor = name: augmented.${name}.forwardingIntent.rules or [ ];
    exactRuleFor = name: builtins.head (builtins.filter
      (rule: (rule.relationId or null) == relation.id)
      (rulesFor name));
    protectedRoutesFor = name: builtins.concatMap
      (iface: builtins.filter
        (route: (route.sourceFile or null) == sourceFile)
        (iface.routes.ipv6 or [ ]))
      (builtins.attrValues augmented.${name}.effectiveRuntimeRealization.interfaces);
    dualAccessRules = builtins.filter
      (rule: (rule.relationId or null) == relation.id)
      (dualAugmented.access.forwardingIntent.rules or [ ]);
    dualAccessProtocols = builtins.sort (a: b: a < b) (
      builtins.concatMap (rule: map (m: m.proto or null) (rule.matches or [ ])) dualAccessRules
    );
    disabledEgress = {
      eligible = false;
      exit = false;
      explicit = true;
      uplinks = [ ];
      upstreamSelection = false;
      wanInterfaces = [ ];
    };
    enabledCoreEgress = disabledEgress // {
      eligible = true;
      exit = true;
      uplinks = [ "lab-wan" ];
      wanInterfaces = [ "lab-wan" ];
    };
    enabledSelectorEgress = disabledEgress // {
      eligible = true;
      upstreamSelection = true;
      uplinks = [ "lab-wan" ];
    };
    forwardingArgs = target: interfaceRecords: {
      policyEndpointBindings = { };
      services = [ ];
      siteRelations = [ ];
      inherit target interfaceRecords;
    };
    coreForwardingInterfaces = [
      {
        sourceKind = "p2p";
        sourceInterfaceName = "core-upstream";
        runtimeIfName = "upstream";
        backingRef = {
          kind = "link";
          id = "core-upstream";
        };
      }
      {
        sourceKind = "wan";
        sourceInterfaceName = "lab-wan";
        runtimeIfName = "wan0";
        upstream = "lab-wan";
        backingRef = {
          kind = "uplink";
          name = "lab-wan";
          external = true;
        };
      }
    ];
    ingressOnlyCoreForwarding = buildForwarding (forwardingArgs {
      role = "core";
      egressIntent = disabledEgress;
    } coreForwardingInterfaces);
    egressCoreForwarding = buildForwarding (forwardingArgs {
      role = "core";
      egressIntent = enabledCoreEgress;
    } coreForwardingInterfaces);
    selectorForwardingInterfaces = [
      (routeIface "policy" { kind = "access-uplink"; access = "access-dmz"; uplink = "lab-wan"; })
      (routeIface "core" { kind = "uplink"; uplink = "lab-wan"; })
    ];
    ingressOnlySelectorForwarding = buildForwarding (forwardingArgs {
      role = "upstream-selector";
      egressIntent = disabledEgress;
    } selectorForwardingInterfaces);
    egressSelectorForwarding = buildForwarding (forwardingArgs {
      role = "upstream-selector";
      egressIntent = enabledSelectorEgress;
    } selectorForwardingInterfaces);
    checks = {
      oneRecord = builtins.length records == 1;
      family = record.family == 6;
      inventoryOwnedBindings =
        record.publicSurface == "wan"
        && record.target.endpoint == "nebula-endpoint";
      noTranslation = record.destinationTranslation == false && record.sourceTranslation.mode == "none";
      exactTuple = record.tupleRecords == [ { protocol = "udp"; publicPort = 4242; targetPort = 4242; } ];
      protectedRuntimeDestination = record.runtimeDestination == {
        sourceClass = "protected";
        source = "intent-routed-prefix";
        sourceFile = sourceFile;
        prefixName = "dmz-public";
        interfaceIdentifier = "0:0:0:0:0:0:0:4242";
        delegatedPrefixLength = 48;
        perTenantPrefixLength = 64;
        slot = 7;
        targetPrefixLength = 128;
      };
      corePath = (exactRuleFor "core").fromInterface == "ppp0" && (exactRuleFor "core").toInterface == "ens3";
      allFiveNodes = builtins.all
        (name:
          let rule = exactRuleFor name;
          in
          rule.matches == [ { family = "ipv6"; proto = "udp"; dports = [ 4242 ]; } ]
          && rule.destinationPrefixes == [ ]
          && rule.destinationRuntimeAddresses == [ record.runtimeDestination ]
          && rule.returnBehavior == "stateful-return"
          && rule.translationMode == "none"
          && rule.sourcePreservation == "preserve-source"
          && rule.destinationTranslation == false)
        [ "core" "upstream" "policy" "downstream" "access" ];
      allFiveRoutes = builtins.all
        (name: builtins.length (protectedRoutesFor name) == 1)
        [ "core" "upstream" "policy" "downstream" "access" ];
      canonicalFirewallPreservesRuntimeDestination = builtins.all
        (name:
          let pair = canonicalPairFor name;
          in
          (pair.destinationRuntimeAddresses or [ ]) == [ record.runtimeDestination ]
          && !(pair ? destinationPrefixes))
        [ "core" "upstream" "policy" "downstream" "access" ];
      unrelatedAccessUntouched = rulesFor "unrelated-access" == [ ];
      unrelatedAccessHasNoProtectedRoute = protectedRoutesFor "unrelated-access" == [ ];
      ingressOnlyCoreHasNoGenericExit = ingressOnlyCoreForwarding.rules == [ ];
      explicitCoreEgressStillHasPair = builtins.length egressCoreForwarding.rules == 2;
      ingressOnlySelectorHasNoGenericExit = ingressOnlySelectorForwarding.rules == [ ];
      explicitSelectorEgressStillHasPair =
        builtins.any
          (rule: (rule.fromInterface or null) == "policy" && (rule.toInterface or null) == "core")
          egressSelectorForwarding.rules
        && builtins.any
          (rule:
            (rule.fromInterface or null) == "core"
            && (rule.toInterface or null) == "policy"
            && (rule.connectionState or null) == "established,related")
          egressSelectorForwarding.rules;
      dualTupleTwoRecords = countRecords dualRecords == 2;
      dualTupleTwoForwardRules = dualAccessProtocols == [ "tcp" "udp" ];
      noSiblingInferred = countRecords singleProtocolRecords == 1;
      independentScoping = countRecords mixedPortsRecords == 2;
      unrelatedNodeZeroRecords = rulesFor unrelatedNode == [ ];
      nominalActiveNodeHasRules = rulesFor activeNode != [ ];
      nominalForwardingGtZero = forwardingRuleCount egressCoreForwarding > 0;
      mutatedForwardingIsZero = forwardingRuleCount ingressOnlyCoreForwarding == 0;
    };
    missingSource = builtins.tryEval (builtins.deepSeq (build {
      siteAttrs.communicationContract.relations = [ relation ];
      inherit services policyEndpointBindings;
      interfaceRecords = builtins.attrValues core.effectiveRuntimeRealization.interfaces;
      routedPrefixesByTenant.dmz = [ ];
      target = core;
      targetName = "core";
    }) true);
    missingSurface = builtins.tryEval (builtins.deepSeq (build {
      siteAttrs.communicationContract.relations = [ (relation // {
        publicIngressTupleAuthority = builtins.removeAttrs ipv6Authority [ "publicSurface" ];
      }) ];
      inherit services policyEndpointBindings;
      interfaceRecords = builtins.attrValues core.effectiveRuntimeRealization.interfaces;
      routedPrefixesByTenant.dmz = [ runtimePrefix ];
      target = core;
      targetName = "core";
    }) true);
    ambiguousInventoryEndpoint = builtins.tryEval (builtins.deepSeq (build {
      siteAttrs.communicationContract.relations = [ relation ];
      services = [ ((builtins.head services) // {
        providerEndpoints = (builtins.head services).providerEndpoints ++ [ {
          name = "second-nebula-endpoint";
          ipv6 = [ "fd00:7::4343" ];
        } ];
      }) ];
      inherit policyEndpointBindings;
      interfaceRecords = builtins.attrValues core.effectiveRuntimeRealization.interfaces;
      routedPrefixesByTenant.dmz = [ runtimePrefix ];
      target = core;
      targetName = "core";
    }) true);
    familyNeutral = build {
      siteAttrs.communicationContract.relations = [ (relation // {
        publicIngressTupleAuthority = builtins.removeAttrs ipv6Authority [ "family" ];
      }) ];
      inherit services policyEndpointBindings;
      interfaceRecords = builtins.attrValues core.effectiveRuntimeRealization.interfaces;
      routedPrefixesByTenant.dmz = [ runtimePrefix ];
      target = core;
      targetName = "core";
    };
    failed = builtins.filter (name: !checks.${name}) (builtins.attrNames checks);
  in
  if failed != [ ] then
    throw ("failed checks: " + builtins.concatStringsSep ", " failed)
  else if missingSource.success then
    throw "missing protected runtime source was accepted"
  else if missingSurface.success then
    throw "public ingress relation without a declared publicSurface was accepted"
  else if ambiguousInventoryEndpoint.success then
    throw "ambiguous inventory-owned endpoint was accepted"
  else if familyNeutral != [ ] then
    throw "family-neutral no-translation tuple was expanded to IPv6"
  else if !checks.dualTupleTwoRecords then throw "dual TCP+UDP tuples did not produce exactly 2 independent records"
  else if !checks.dualTupleTwoForwardRules then throw "dual TCP+UDP tuples did not materialize two independent forwarding rules"
  else if !checks.noSiblingInferred then throw "TCP-only tuple wrongly inferred UDP sibling records"
  else if !checks.independentScoping then throw "mixed-port tuples lost independent scoping"
  else if !checks.unrelatedNodeZeroRecords then throw "unrelated access node wrongly received tuple records"
  else
    true
' >/dev/null

echo "PASS FS-230-HDS-010-SDS-010-SMS-040: protected Nebula IPv6 public ingress control-plane contract"
