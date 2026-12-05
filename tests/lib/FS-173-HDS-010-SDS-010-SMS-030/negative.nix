# FS-173-HDS-010-SDS-010-SMS-030 seeded negative.
#
# Each class is an input outside the control-plane model's allowed class. The
# expected diagnostic is the forwarding-model contract failure.
{
  repoRoot,
  system,
  class,
}:

let
  f = builtins.getFlake ("path:" + repoRoot);
  api = f.libBySystem.${system};
  labs = f.inputs.network-labs;
  intent = import (labs + "/examples/single-wan/intent.nix");
  foreign = {
    intent = intent;
    renderer = {
      renderedHost.netdevs = { };
      renderedNetworks = { };
    };
  }.${class};
  built = api.build { input = foreign; };
in
builtins.deepSeq (builtins.attrNames built.control_plane_model) true
