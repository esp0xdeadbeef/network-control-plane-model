#!/usr/bin/env bash
# GAMP-ID: SMT-CPM-NO-DEFAULT-NAME-INFERENCE-001
# GAMP-SCOPE: software-module-test
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "${repo_root}/tests/lib/direct-test-guard.sh"

# WHAT IS SCANNED IS THE CODE, NOT THE PROSE.
#
# The expression below is matched against executable Nix only. A diagnostic a
# comment quotes -- `publishes tableId 1002 ... p2p-policy-upstream-selector--
# access-client-edge--uplink-isp` -- used to fail this row, and three such
# comments were reported as "name inference" although no expression read a name.
# A comment cannot infer anything, so it is not evidence of the failure condition
# this row exists for; the code it documents still is.
matches="$(
  rg \
    --no-heading \
    --line-number \
    --with-filename \
    'interfaceNameHasUplinkWanPreference|interfaceNameTargetsDestination|overlayNameFromInterfaceName|accessNodeNameFromAdjacencyId|uplinkNameFromAdjacencyId|--access-|--uplink-|builtins\.match ".*--|builtins\.split "--' \
    "${repo_root}/src/cpm" \
    2>/dev/null \
  | awk '{
      text = $0;
      sub(/^[^:]+:[0-9]+:/, "", text);
      if (text !~ /^[[:space:]]*#/) print;
    }' \
  || true
)"

if [[ -n "${matches}" ]]; then
  echo "FAIL no-default-reachability-name-inference: default reachability must use structured lane/backingRef data, not generated interface or adjacency names" >&2
  printf '%s\n' "${matches}" >&2
  exit 1
fi

echo "PASS no-default-reachability-name-inference"
