#!/usr/bin/env bash
# GAMP-ID: FS-260-HDS-010-SDS-010-SMS-010
# GAMP-SCOPE: software-module-test
set -euo pipefail

repo_root="${SMS_TEST_REPO_ROOT:-$(git -C "$(dirname "${BASH_SOURCE[0]}")" rev-parse --show-toplevel)}"
source "${repo_root}/tests/lib/direct-test-guard.sh"

work_dir="$(mktemp -d)"
trap 'rm -rf "${work_dir}"' EXIT

archive_json="${work_dir}/archive.json"
output_json="${work_dir}/cpm.json"

flake-archive-offline --json "path:${repo_root}" >"${archive_json}"
labs_path="$(
  ARCHIVE_JSON="${archive_json}" nix eval --no-write-lock-file --impure --raw --expr '
    let
      archived = builtins.fromJSON (builtins.readFile (builtins.getEnv "ARCHIVE_JSON"));
      labsPath = archived.inputs."network-labs".path or null;
    in
      if labsPath == null then throw "tests: missing archived network-labs input path" else labsPath
  '
)"

example_dir="${labs_path}/examples/s-router-overlay-dns-lane-policy"
nix run --no-write-lock-file "${repo_root}#compile-and-build-control-plane-model" -- \
  "${example_dir}/intent.nix" \
  "${example_dir}/inventory-nixos.nix" \
  "${output_json}" >/dev/null

jq -e '
  .control_plane_model as $model
  | $model.data.espbranch["site-b"].runtimeTargets."espbranch-site-b-b-router-core-nebula" as $core
  | "p2p-b-router-core-nebula-b-router-upstream-selector" as $ingressInterface
  | "upstream" as $ingress
  | ($core.effectiveRuntimeRealization.interfaces[$ingressInterface].policyRoutingAllocation.tableId) as $table
  | [
      $core.forwardingIntent.rules[]
      | select((.action // "") == "accept" and (.fromInterface // "") == $ingress)
      | .sourcePrefixes[]?
    ] as $forwardedSources
  | ($core.policyRoutingSourcePrefixes[$ingress] // []) as $publishedSources
  | [
      $model.canonicalPolicyRules[]
      | select((.target // "") == "espbranch-site-b-b-router-core-nebula" and (.iif // "") == $ingress)
    ] as $rules
  | ($forwardedSources | length) == 2
    and all(
      $forwardedSources[];
      . as $source
      | ([ $publishedSources[] | select((.prefix // "") == $source.prefix and (.family // 0) == $source.family) ] | length) == 1
      and ([ $rules[] | select((.from // "") == $source.prefix and (.table // 0) == $table and ((.suppressPrefixLength // null) == null)) ] | length) == 1
      and ([ $rules[] | select((.from // "") == $source.prefix and (.table // 0) == 254 and (.suppressPrefixLength // null) == 0) ] | length) == 1
    )
' "${output_json}" >/dev/null

echo "PASS FS-260-HDS-010-SDS-010-SMS-010 forwarding source prefixes"
