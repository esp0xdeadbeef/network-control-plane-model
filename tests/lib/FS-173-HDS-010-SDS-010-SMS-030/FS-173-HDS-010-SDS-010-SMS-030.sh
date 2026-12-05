#!/usr/bin/env bash
# GAMP-ID: FS-173-HDS-010-SDS-010-SMS-030
# GAMP-SCOPE: software-module-test
#
# SPEC:   GAMP/SMS/FS-173-HDS-010-SDS-010-SMS-030.md
# OWNER:  network-control-plane-model
# MODULE: the control-plane-model row of the FS-173 layer boundary contract
#
# positive   forwarding model + inventory builds, carries the consumed
#            forwarding artifact, and publishes canonical paths
# negative 1 a raw intent is rejected, naming the forwarding-model contract
# negative 2 a renderer artifact is rejected the same way
# negative 3 an unrealized inventory is rejected with its named diagnostic
set -euo pipefail

repo_root="${SMS_TEST_REPO_ROOT:-$(git -C "$(dirname "${BASH_SOURCE[0]}")" rev-parse --show-toplevel)}"
case_dir="${repo_root}/tests/lib/FS-173-HDS-010-SDS-010-SMS-030"
tmp_dir="$(mktemp -d)"
trap 'rm -rf "${tmp_dir}"' EXIT

fail() {
  printf 'FAIL control-plane-model-boundary: %s\n' "$*" >&2
  exit 1
}

system="$(nix eval --no-write-lock-file --impure --raw --expr 'builtins.currentSystem')"

eval_case() {
  nix eval --no-write-lock-file --impure --json --expr '
    import "'"$1"'" {
      repoRoot = builtins.getEnv "CPM_BOUNDARY_REPO";
      system = builtins.getEnv "CPM_BOUNDARY_SYSTEM";
      class = builtins.getEnv "CPM_BOUNDARY_CLASS";
    }
  '
}

report="${tmp_dir}/report.json"
if ! CPM_BOUNDARY_REPO="${repo_root}" CPM_BOUNDARY_SYSTEM="${system}" \
  eval_case "${case_dir}/positive.nix" >"${report}" 2>"${tmp_dir}/positive.err"; then
  fail "the forwarding model plus inventory did not build:
$(cat "${tmp_dir}/positive.err")"
fi

jq -e '.carriesForwardingArtifact' "${report}" >/dev/null \
  || fail "the build result does not carry the forwarding artifact it consumed"
jq -e '.interfaceCount > 0 and .interfacePathsPresent' "${report}" >/dev/null \
  || fail "canonical interface entries do not carry a canonical path"
jq -e '.routeCount > 0 and .routeInterfacesResolve' "${report}" >/dev/null \
  || fail "a canonical route names an interface the model did not publish"

run_negative() {
  local fixture="$1"
  local expected="$2"
  local name="$3"
  local out="${tmp_dir}/${name}.out"
  local err="${tmp_dir}/${name}.err"

  set +e
  CPM_BOUNDARY_REPO="${repo_root}" CPM_BOUNDARY_SYSTEM="${system}" CPM_BOUNDARY_CLASS="${name}" \
    eval_case "${case_dir}/${fixture}" >"${out}" 2>"${err}"
  local rc=$?
  set -e

  ((rc != 0)) || fail "${name}: the foreign input built a control-plane model instead of failing"
  grep -Fq "${expected}" "${err}" || fail "${name}: the rejection did not carry ${expected}
$(cat "${err}")"
  [[ ! -s "${out}" ]] || fail "${name}: the rejected input still produced an artifact"
}

run_negative negative.nix 'meta.networkForwardingModel' intent
run_negative negative.nix 'meta.networkForwardingModel' renderer
run_negative unrealized-inventory.nix 'E_INVENTORY_RUNTIME_TARGET_UNREALIZED' unrealized-inventory

echo "PASS control-plane-model-boundary"
