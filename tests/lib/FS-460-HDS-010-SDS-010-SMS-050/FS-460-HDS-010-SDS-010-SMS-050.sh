#!/usr/bin/env bash
# GAMP-ID: FS-460-HDS-010-SDS-010-SMS-050
# GAMP-SCOPE: software-module-test
#
# A delegated public-egress default over an overlay is bound to the delegated
# access scope's lane. The canonical policy plan must therefore scope the
# delegated tenant prefixes (static and runtime-published) to the table that
# carries the delegated default, with the main-table fallback that keeps the
# policy table from being bypassed. FS-460-HDS-010-SDS-010-SMS-050 owns the
# delegated default; FS-460-HDS-010-SDS-010 owns the lane binding.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
source "${repo_root}/tests/lib/direct-test-guard.sh"

tmp_dir="$(mktemp -d)"
trap 'rm -rf "${tmp_dir}"' EXIT

archive_json="${tmp_dir}/archive.json"
output_json="${tmp_dir}/output.json"

flake-archive-offline --json "path:${repo_root}" >"${archive_json}"

labs_path="$(
  ARCHIVE_JSON="${archive_json}" nix eval --no-write-lock-file --impure --raw --expr '
    let
      archived = builtins.fromJSON (builtins.readFile (builtins.getEnv "ARCHIVE_JSON"));
      labsPath = archived.inputs."network-labs".path or null;
    in
      if labsPath == null then throw "delegated-egress-canonical-policy-source-scope: missing network-labs input" else labsPath
  '
)"

(
  cd "${repo_root}"
  nix run --no-write-lock-file "path:${repo_root}#compile-and-build-control-plane-model" -- \
    "${labs_path}/examples/s-router-overlay-dns-lane-policy/intent.nix" \
    "${labs_path}/examples/s-router-overlay-dns-lane-policy/inventory-nixos.nix" \
    "${output_json}" >/dev/null
)

jq -e '
  .control_plane_model.canonicalPolicyRules as $rules
  | [ $rules[]
      | select((.target // "") == "espbranch-site-b-b-router-core-nebula")
    ] as $core
  | "10.70.10.0/24" as $hostile4
  | "fd42:dead:feed:0070:0000:0000:0000:0000/64" as $hostile6
  | "/run/secrets/access-node-ipv6-prefix-espbranch-site-b-b-router-access-hostile" as $hostileRuntime
  | def laneRule($prefix):
      any($core[];
        (.from // "") == $prefix
        and (.table | type) == "number"
        and .table != 254
        and ((.suppressPrefixLength // null) == null));
    def mainFallback($prefix):
      any($core[];
        (.from // "") == $prefix
        and .table == 254
        and (.suppressPrefixLength // null) == 0);
    (laneRule($hostile4)
      and laneRule($hostile6)
      and laneRule($hostileRuntime)
      and mainFallback($hostile4)
      and mainFallback($hostile6)
      and mainFallback($hostileRuntime))
' "${output_json}" >/dev/null || {
  echo "FAIL delegated-egress-canonical-policy-source-scope: the core-nebula canonical policy plan does not scope the delegated access prefixes to the table that carries the delegated public-egress default" >&2
  jq '.control_plane_model.canonicalPolicyRules
      | map(select((.target // "") == "espbranch-site-b-b-router-core-nebula"))' "${output_json}" >&2
  exit 1
}

echo "PASS delegated-egress-canonical-policy-source-scope"
