{ resolveRuntimeServices }:

{
  nodePath,
  nodeName,
  nodeAttrs,
  realizedTarget,
  targetDef,
  loopback,
  runtimeOriginEgressContract ? null,
}:
let
  logicalServices = if builtins.isAttrs (nodeAttrs.services or null) then nodeAttrs.services else { };
  inventoryServices =
    if realizedTarget && builtins.isAttrs (targetDef.node.services or null) then
      targetDef.node.services
    else
      { };
  # A SHALLOW `//` LOSES ONE SIDE OF A SERVICE THAT BOTH LAYERS DESCRIBE.
  #
  # The model states the service's INTENT (a core resolver: `recursionMode`,
  # `trafficType`, ...) and the inventory states its REALIZATION facts for this
  # target (the provider DNS file, its allowed requesters). Both are `services.dns`,
  # and `logicalServices // inventoryServices` kept whichever came second --
  # measured 2026-12-02 on the cobalt HAT: the published target carried
  # `recursionMode = "forwarding"` from the model and NO `dnsFile`, because the
  # inventory's `dns` was replaced wholesale. The renderer then failed closed with
  # DNS_RENDERER_CONTRACT_DIVERGENCE ("forwarding mode lacks ... a provider DNS
  # file") on a bundle whose inventory declared it, and the fact only appeared in
  # `endpointInventory`.
  #
  # Service-level fields merge per name, and `dns` merges per field: the two
  # layers own different facts about the same service, which is exactly what the
  # URS split says.
  mergeDns =
    logical:
    inventory:
    if builtins.isAttrs (logical.dns or null) && builtins.isAttrs (inventory.dns or null) then
      logical // inventory // { dns = logical.dns // inventory.dns; }
    else
      logical // inventory;
  mergedServices = mergeDns logicalServices inventoryServices;
  targetDefWithServices =
    if realizedTarget then
      targetDef
      // {
    node = targetDef.node // {
      services = mergedServices;
    };
      }
    else
      targetDef;
  present = realizedTarget && mergedServices != { };
  runtimeServices =
    if present then
      resolveRuntimeServices {
        inherit nodePath nodeName nodeAttrs;
        inherit loopback;
        runtimeOriginEgress = runtimeOriginEgressContract;
        targetDef = targetDefWithServices;
      }
    else
      null;
in
{
  inherit present;
  value = runtimeServices;
}
