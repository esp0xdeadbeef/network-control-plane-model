# FS-173-HDS-010-SDS-010-SMS-030 positive control.
#
# The control-plane model must build from a forwarding model plus an explicit
# inventory, carry the consumed forwarding artifact, and publish canonical
# collection entries that name their canonical path.
{
  repoRoot,
  system,
  class ? null,
}:

let
  f = builtins.getFlake ("path:" + repoRoot);
  api = f.libBySystem.${system};
  nfmFlake = f.inputs.network-forwarding-model;
  nfm = nfmFlake.libBySystem.${system};
  compiler = nfmFlake.inputs.network-compiler.lib.compile system;
  labs = f.inputs.network-labs;
  forwardingModel = nfm.model (compiler (import (labs + "/examples/single-wan/intent.nix")));
  inventory = import (labs + "/examples/single-wan/inventory-nixos.nix");
  built = api.build { input = forwardingModel; inherit inventory; };
  cpm = built.control_plane_model;
in
{
  carriesForwardingArtifact = built.forwardingOut == forwardingModel;
  interfaceCount = builtins.length cpm.canonicalInterfaces;
  interfacePathsPresent = builtins.all (i: (i.canonicalPath or "") != "") cpm.canonicalInterfaces;
  routeCount = builtins.length cpm.canonicalRoutes;
  routeInterfacesResolve = builtins.all (
    route:
    builtins.elem
      ((route.target or "") + "/" + (route.interface or ""))
      (map (i: i.identity.name) cpm.canonicalInterfaces)
  ) cpm.canonicalRoutes;
}
