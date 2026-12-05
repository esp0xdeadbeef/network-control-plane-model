# FS-173-HDS-010-SDS-010-SMS-030 seeded negative: an inventory that realizes
# none of the runtime targets the forwarding model requires.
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
  built = api.build { input = forwardingModel; inventory = { }; };
in
builtins.deepSeq (builtins.attrNames built.control_plane_model) true
