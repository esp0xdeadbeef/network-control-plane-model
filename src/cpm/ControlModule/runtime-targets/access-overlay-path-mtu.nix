# FS-465 Layer Boundary Contract: the overlay transport contract applies to
# every selected overlay technology, including Nebula and WireGuard.
#
# FS-470-HDS-010-SDS-010-SMS-090 owns the WireGuard provider-contract instance.
# This module resolves the MTU of ANY modeled overlay -- a provider contract's
# `profile.generatedPeer.mtu` or a Nebula overlay's modeled tun MTU -- and binds
# one resolved contract onto the source access advertisements, naming the
# technology that supplied it. Two technologies on one advertisement, or two
# values from one technology, fail closed instead of choosing a source.
{ lib, ipam, siteOverlays }:

let
  overlayNames = lib.sort lib.lessThan (builtins.attrNames siteOverlays);

  canonicalPrefix = prefix: ipam.canonicalNetworkPrefix prefix;

  providerMtu =
    ov:
    let
      wg = ((ov.providerContract or { }).profile or { }).generatedPeer.mtu or null;
      nebula = ((ov.nebula or { }).tun or { }).mtu or null;
    in
    if builtins.isInt wg && wg > 0 then
      wg
    else if builtins.isInt nebula && nebula > 0 then
      nebula
    else
      null;

  overlayMtuSources = lib.concatMap
    (overlayName:
      let
        ov = siteOverlays.${overlayName} or { };
        pc = ov.providerContract or { };
        nat = pc.nat or { };
        nat4 = nat.ipv4 or { };
        nat6 = nat.ipv6 or { };
        sourceCidrs4 =
          if builtins.isList (nat4.sourceCidrs or null) then nat4.sourceCidrs else [ ];
        sourceCidrs6 =
          if builtins.isList (nat6.sourceCidrs or null) then nat6.sourceCidrs else [ ];
        prefixes4 = builtins.filter (prefix: prefix != null) (map canonicalPrefix sourceCidrs4);
        prefixes6 = builtins.filter (prefix: prefix != null) (map canonicalPrefix sourceCidrs6);
        mtu = providerMtu ov;
        provider = ov.provider or null;
      in
      if mtu != null && (prefixes4 != [ ] || prefixes6 != [ ]) then
        [
          {
            inherit overlayName mtu provider prefixes4 prefixes6;
          }
        ]
      else
        [ ])
    overlayNames;

  sourcesByPrefix =
    family:
    lib.foldl'
      (acc: src:
        lib.foldl'
          (inner: prefix:
            inner
            // {
              ${prefix} = (inner.${prefix} or [ ]) ++ [
                {
                  inherit (src) mtu overlayName provider;
                }
              ];
            })
          acc
          src.${family})
      { }
      overlayMtuSources;

  sources4 = sourcesByPrefix "prefixes4";
  sources6 = sourcesByPrefix "prefixes6";

  describeSource =
    source:
    "${source.provider or "unnamed"}/${source.overlayName}=${toString source.mtu}";

  resolveMtu =
    context: sources:
    let
      distinctMtus = lib.unique (map (source: source.mtu) sources);
      overlays = lib.unique (map (source: source.overlayName) sources);
      providers = lib.unique (
        builtins.filter (provider: builtins.isString provider && provider != "") (
          map (source: source.provider) sources
        )
      );
    in
    if distinctMtus == [ ] then
      null
    else if builtins.length distinctMtus == 1 && builtins.length providers == 1 then
      {
        value = builtins.head distinctMtus;
        source = "inventory-overlay";
        sourceService = builtins.head providers;
        sourceOverlays = overlays;
      }
    else
      {
        diagnostic = {
          traceId = "FS-465-HDS-010-SDS-010-SMS-010";
          code = "ACCESS_OVERLAY_PATH_MTU_AMBIGUOUS";
          sourceLayer = "inventory";
          message =
            context
            + ": "
            + lib.concatStringsSep ", " (map describeSource sources);
        };
      };

  bindDhcp4 = advertisement:
    if !builtins.isAttrs advertisement || (advertisement.enabled or true) == false then
      advertisement
    else if advertisement ? interfaceMtu || advertisement ? pathMtu then
      advertisement
    else
      let
        subnet = canonicalPrefix (advertisement.subnet or "");
        resolved = if subnet == null then null else resolveMtu
          "Access subnet maps to overlay MTU sources that do not resolve to one technology"
          (sources4.${subnet} or [ ]);
      in
      if resolved == null then
        advertisement
      else if resolved ? diagnostic then
        advertisement // {
          interfaceMtuDiagnostic = resolved.diagnostic;
        }
      else
        advertisement // {
          interfaceMtu = resolved;
        };

  bindIpv6Ra = advertisement:
    if !builtins.isAttrs advertisement || (advertisement.enabled or true) == false then
      advertisement
    else if advertisement ? pathMtu || advertisement ? pathMtuDiagnostic then
      advertisement
    else
      let
        prefixes = if builtins.isList (advertisement.prefixes or null) then advertisement.prefixes else [ ];
        canonicalPrefixes = builtins.filter (prefix: prefix != null) (map canonicalPrefix prefixes);
        sources = lib.concatMap (prefix: sources6.${prefix} or [ ]) canonicalPrefixes;
        resolved = resolveMtu
          "Router advertisement prefixes map to overlay MTU sources that do not resolve to one technology"
          sources;
      in
      if resolved == null then
        advertisement
      else if resolved ? diagnostic then
        advertisement // {
          pathMtuDiagnostic = resolved.diagnostic;
        }
      else
        advertisement // {
          pathMtu = resolved;
        };

  bindAdvertisements = advertisements:
    builtins.mapAttrs
      (_targetName: advertisementSet:
        let
          dhcp4 = advertisementSet.dhcp4 or [ ];
          ipv6Ra = advertisementSet.ipv6Ra or [ ];
        in
        advertisementSet
        // {
          dhcp4 = if builtins.isList dhcp4 then map bindDhcp4 dhcp4 else dhcp4;
          ipv6Ra = if builtins.isList ipv6Ra then map bindIpv6Ra ipv6Ra else ipv6Ra;
        })
      advertisements;
in
{
  inherit bindAdvertisements overlayMtuSources providerMtu resolveMtu;
}
