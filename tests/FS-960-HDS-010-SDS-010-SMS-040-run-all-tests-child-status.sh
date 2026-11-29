#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tmp_dir="$(mktemp -d)"
trap 'rm -rf "${tmp_dir}"' EXIT

cp "${repo_root}/run-all-tests.sh" "${tmp_dir}/run-all-tests.sh"
# run-all-tests.sh routes discovery through scripts/lib/discover-tests.sh, so the
# fixture copy must carry that helper too or the runner cannot discover anything.
mkdir -p "${tmp_dir}/scripts/lib"
cp "${repo_root}/scripts/lib/discover-tests.sh" "${tmp_dir}/scripts/lib/discover-tests.sh"
mkdir -p "${tmp_dir}/tests"
# `run-all-tests.sh` is a forwarder: it execs `tests/test.sh`, which owns discovery, the
# summary line and the exit status. The fixture therefore has to carry the dispatcher too,
# or the forwarder fails with `tests/test.sh: No such file or directory` (exit 127) and the
# assertions below measure that instead of a failing child.
cp "${repo_root}/tests/test.sh" "${tmp_dir}/tests/test.sh"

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
# Fail-fast would stop the sweep at the first failure, so the passing child would never
# run and its PASS line could not be asserted. The property under test is that a child's
# exit status survives and that the sweep itself fails, not how many children ran.
output="$(cd "${tmp_dir}" && TEST_JOBS=1 TEST_FAIL_FAST=0 ./run-all-tests.sh 2>&1)"
status=$?
set -e

if [[ "${status}" -eq 0 ]]; then
  echo "FAIL: run-all-tests.sh returned success despite a failing child" >&2
  exit 1
fi

grep -Fq "START tests/test-pass.sh" <<<"${output}"
grep -Fq "FAIL tests/test-fail.sh (exit 7" <<<"${output}"
grep -Fq "PASS: 1, SKIP: 0, FAIL: 1" <<<"${output}"
grep -Fq "TOTAL: 2" <<<"${output}"

set +e
invalid_output="$(cd "${tmp_dir}" && TEST_JOBS=0 ./run-all-tests.sh 2>&1)"
invalid_status=$?
set -e

if [[ "${invalid_status}" -ne 2 ]]; then
  echo "FAIL: TEST_JOBS=0 returned ${invalid_status}, expected 2" >&2
  exit 1
fi

grep -Fq "TEST_JOBS must be a positive integer" <<<"${invalid_output}"

echo "PASS: run-all-tests.sh preserves child exit status and rejects invalid concurrency"
