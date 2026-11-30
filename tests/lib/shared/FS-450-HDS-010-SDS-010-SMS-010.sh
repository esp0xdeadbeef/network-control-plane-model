#!/usr/bin/env bash
# GAMP-ID: FS-450-HDS-010-SDS-010-SMS-010
# GAMP-ID: FS-450-HDS-010-SDS-010-SMS-020
# GAMP-ID: FS-450-HDS-010-SDS-010-SMS-030
# GAMP-SCOPE: software-module-test
set -euo pipefail

repo_root="${SMS_TEST_REPO_ROOT:-$(git -C "$(dirname "${BASH_SOURCE[0]}")" rev-parse --show-toplevel)}"
source "${repo_root}/tests/lib/direct-test-guard.sh"

run_case() {
  local row="$1"
  local script_path="$2"

  echo "FS450 ${row}: $(basename "${script_path}")"
  bash "${script_path}"
}

# The row is live; the reference was stale. The case is now the FS-230 trace file, which
# is what exit 127 was: "No such file or directory", reported as "exited 127 without a
# PASS/FAIL line".
run_case "SMS-010" "${repo_root}/tests/FS-230-HDS-010-SDS-010-SMS-060-public-overlay-service-binding.sh"
run_case "SMS-010/SMS-030" "${repo_root}/tests/FS-190-HDS-010-SDS-010-SMS-010.sh"
run_case "SMS-010/SMS-030" "${repo_root}/tests/lib/FS-060-HDS-010-SDS-010-SMS-010/test-service-provider-endpoints.sh"
run_case "SMS-020" "${repo_root}/tests/lib/FS-400-HDS-010-SDS-010-SMS-030/test-routed-public-ipv6-contract.sh"
run_case "SMS-020" "${repo_root}/tests/FS-400-HDS-010-SDS-010-SMS-040.sh"
run_case "SMS-030" "${repo_root}/tests/test-provider-bootstrap-dns-contract.sh"
run_case "SMS-030" "${repo_root}/tests/FS-250-HDS-010-SDS-010-SMS-010.sh"

echo "PASS fs450-provider-profile-authority-rows"
