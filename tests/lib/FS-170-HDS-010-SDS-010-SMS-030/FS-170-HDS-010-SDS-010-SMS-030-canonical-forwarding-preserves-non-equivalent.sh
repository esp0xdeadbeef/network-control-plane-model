#!/usr/bin/env bash
# GAMP-ID: FS-170-HDS-010-SDS-010-SMS-030
# GAMP-SCOPE: software-module-test
# Focused construction test: the canonical forwarding projection preserves every
# non-equivalent modeled deny rule.
#
# FS-170-HDS-010-SDS-010-SMS-030 module failure condition:
#   "Non-equivalent records are collapsed into one decision."
#
# FS-170-HDS-010-SDS-010-SMS-020 module failure condition:
#   "A modeled deny with resolved source and destination surfaces is omitted."
#
# The s-router policy fixture decomposes one modeled deny relation into one rule
# per policy ingress/egress pair. They share a relation id and priority, and they
# are NOT equivalent: each carries its own concrete fromInterface/toInterface and
# endpoint surfaces. The canonical projection must publish all of them.
set -euo pipefail

repo_root="${SMS_TEST_REPO_ROOT:-$(git -C "$(dirname "${BASH_SOURCE[0]}")" rev-parse --show-toplevel)}"
source "${repo_root}/tests/lib/direct-test-guard.sh"

tmp_dir="$(mktemp -d)"
trap 'rm -rf "${tmp_dir}"' EXIT

archive_json="${tmp_dir}/archive.json"
observed_json="${tmp_dir}/observed.json"

flake-archive-offline --json "path:${repo_root}" >"${archive_json}"

labs_path="$(
  ARCHIVE_JSON="${archive_json}" nix eval --no-write-lock-file --impure --raw --expr '
    let
      archived = builtins.fromJSON (builtins.readFile (builtins.getEnv "ARCHIVE_JSON"));
      labs = archived.inputs."network-labs" or null;
      labsPath = if labs == null then null else labs.path or null;
    in
      if labsPath == null then throw "tests: missing archived network-labs input path" else labsPath
  '
)"

LABS_PATH="${labs_path}" REPO_ROOT="${repo_root}" nix eval \
  --no-write-lock-file \
  --extra-experimental-features 'nix-command flakes' \
  --impure --json --expr '
    let
      repoRoot = builtins.getEnv "REPO_ROOT";
      labsPath = builtins.getEnv "LABS_PATH";
      flake = builtins.getFlake ("path:" + repoRoot);
      system = builtins.currentSystem;
      example = labsPath + "/examples/s-router-overlay-dns-lane-policy";

      built = flake.lib.${system}.compileAndBuildFromPaths {
        inputPath = example + "/intent.nix";
        inventoryPath = example + "/inventory-nixos.nix";
        validateForwardingModel = false;
        validateRuntimeModel = false;
      };
      cpm = built.control_plane_model;

      targetEntries = builtins.concatMap (
        enterprise:
        builtins.concatMap (
          site:
          map (targetName: {
            inherit enterprise site targetName;
            target = cpm.data.${enterprise}.${site}.runtimeTargets.${targetName};
          }) (builtins.attrNames (cpm.data.${enterprise}.${site}.runtimeTargets or { }))
        ) (builtins.attrNames (cpm.data.${enterprise} or { }))
      ) (builtins.attrNames (cpm.data or { }));

      modeledDenies = builtins.concatMap (
        entry:
        let
          rules =
            if builtins.isList ((entry.target.forwardingIntent or { }).rules or null) then
              entry.target.forwardingIntent.rules
            else
              [ ];
        in
        map (rule: {
          inherit (entry) enterprise site targetName;
          rule = rule;
        }) (
          builtins.filter (
            rule:
            (rule.action or null) == "deny"
            && (rule.trafficType or "any") != "any"
            && builtins.isString (rule.relationId or null)
          ) rules
        )
      ) targetEntries;

      canonicalDenies = builtins.filter (
        relation:
        (relation.action or null) == "deny"
        && (relation.trafficType or "any") != "any"
        && builtins.isString (relation.relationId or null)
      ) (cpm.canonicalForwarding.relations or [ ]);

      # The identity FS-170 asks the producer to preserve: target, relation id,
      # priority, traffic type, action and the concrete endpoint interfaces.
      ruleKey =
        relation:
        builtins.toJSON [
          relation.target
          relation.relationId
          relation.priority
          relation.trafficType
          relation.action
          relation.fromInterface
          relation.toInterface
        ];
      modeledKey = entry: ruleKey (entry.rule // { target = entry.targetName; });

      distinctModeledKeys = builtins.attrNames (
        builtins.listToAttrs (map (entry: { name = modeledKey entry; value = true; }) modeledDenies)
      );
      canonicalKeys = map ruleKey canonicalDenies;

      missingKeys = builtins.filter (key: !(builtins.elem key canonicalKeys)) distinctModeledKeys;

      # The record must carry the whole modeled rule, not just the identity.
      factsMatch =
        relation:
        let
          hits = builtins.filter (
            entry:
            (entry.targetName == (relation.target or null))
            && ((entry.rule.relationId or null) == (relation.relationId or null))
            && ((entry.rule.fromInterface or null) == (relation.fromInterface or null))
            && ((entry.rule.toInterface or null) == (relation.toInterface or null))
          ) modeledDenies;
        in
        builtins.length hits == 1 && (builtins.head hits).rule == (relation.facts or null);
      mismatchedFacts = builtins.filter (relation: !(factsMatch relation)) canonicalDenies;

      checks = {
        modeledDenyCount = builtins.length modeledDenies;
        distinctModeledCount = builtins.length distinctModeledKeys;
        canonicalDenyCount = builtins.length canonicalDenies;
        missingKeys = missingKeys;
        mismatchedFacts = builtins.length mismatchedFacts;
      };
      ok =
        builtins.length distinctModeledKeys > 0
        && builtins.length missingKeys == 0
        && builtins.length mismatchedFacts == 0
        && builtins.length canonicalDenies == builtins.length distinctModeledKeys;
    in
      { inherit ok; } // checks
  ' >"${observed_json}"

if ! jq -e '.ok == true' "${observed_json}" >/dev/null; then
  echo "FAIL canonical-forwarding-preserves-non-equivalent: the canonical projection collapsed or dropped modeled deny rules" >&2
  jq -S . "${observed_json}" >&2
  exit 1
fi

echo "PASS canonical-forwarding-preserves-non-equivalent: modeledDenies=$(jq -r '.modeledDenyCount' "${observed_json}") canonicalDenies=$(jq -r '.canonicalDenyCount' "${observed_json}")"
