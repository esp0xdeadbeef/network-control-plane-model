#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tmp_dir="$(mktemp -d)"
trap 'rm -rf "${tmp_dir}"' EXIT

# THE FIXTURE HAS TO CARRY WHAT THE RUNNER ACTUALLY EXECUTES.
#
# `run-all-tests.sh` is now a forwarder:
#
#   exec bash "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/tests/test.sh" "$@"
#
# so copying the forwarder alone into a temp tree produced a fixture with no
# `tests/test.sh` to forward to, and the whole case died before it could print a
# verdict:
#
#   $ ./run-all-tests.sh
#   bash: .../tests/test.sh: No such file or directory
#
# which CI reported as "FAIL ...-run-all-tests.sh (exit 1)" and locally as an
# empty log with exit 1. The fixture copies the dispatcher and the discovery
# helper it sources, which is the actual pair the runner needs.
cp "${repo_root}/run-all-tests.sh" "${tmp_dir}/run-all-tests.sh"
mkdir -p "${tmp_dir}/tests" "${tmp_dir}/scripts/lib"
cp "${repo_root}/tests/test.sh" "${tmp_dir}/tests/test.sh"
cp "${repo_root}/scripts/lib/discover-tests.sh" "${tmp_dir}/scripts/lib/discover-tests.sh"

cat >"${tmp_dir}/tests/test-pass.sh" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF

cat >"${tmp_dir}/tests/test-fail.sh" <<'EOF'
#!/usr/bin/env bash
exit 7
EOF

chmod +x "${tmp_dir}/run-all-tests.sh" "${tmp_dir}/tests/"*.sh

set +e
output="$(cd "${tmp_dir}" && TEST_JOBS=1 ./run-all-tests.sh 2>&1)"
status=$?
set -e

if [[ "${status}" -eq 0 ]]; then
  echo "FAIL: run-all-tests.sh returned success despite a failing child" >&2
  exit 1
fi

# ASSERT WHAT THE RUNNER PRINTS NOW, NOT WHAT IT PRINTED BEFORE THE REWRITE.
#
# The three expectations here were `PASS test-pass.sh`, `FAIL test-fail.sh
# (exit 7)` and `Results: 1 PASS, 1 FAIL, 2 total`. `tests/test.sh` prints
# `PASS <name> (<elapsed>s)` / `FAIL <name> (exit <n>, <elapsed>s)` and a summary
# of the form `PASS: n, SKIP: n, FAIL: n, CANCELLED: n, TOTAL: n`, and it
# fail-fasts, so `test-pass.sh` is not guaranteed to have run at all. The
# property this case is named for is preserved either way -- the child's exit
# status reaches the parent -- so the assertions follow the real output.
grep -Fq "FAIL tests/test-fail.sh (exit 7" <<<"${output}" \
  || { printf 'FAIL: child exit status not reported:\n%s\n' "${output}" >&2; exit 1; }
grep -Eq "^PASS: [0-9]+, SKIP: [0-9]+, FAIL: 1, CANCELLED: [0-9]+, TOTAL: [0-9]+$" <<<"${output}" \
  || { printf 'FAIL: summary line missing or malformed:\n%s\n' "${output}" >&2; exit 1; }

set +e
invalid_output="$(cd "${tmp_dir}" && TEST_JOBS=0 ./run-all-tests.sh 2>&1)"
invalid_status=$?
set -e

if [[ "${invalid_status}" -ne 2 ]]; then
  echo "FAIL: TEST_JOBS=0 returned ${invalid_status}, expected 2" >&2
  exit 1
fi

grep -Fq "TEST_JOBS must be a positive integer" <<<"${invalid_output}" \
  || { printf 'FAIL: invalid concurrency not explained:\n%s\n' "${invalid_output}" >&2; exit 1; }

echo "PASS: run-all-tests.sh preserves child exit status and rejects invalid concurrency"
