#!/usr/bin/env bash
# GAMP-SCOPE: runner-only; not SMT acceptance evidence
#
# A row entrypoint is invoked directly -- the transaction manager's local gate
# runs `bash tests/<row>.sh` from a merge worktree with the runner environment
# absent, and an operator does the same. Every row entrypoint is a symlink to
# `tests/lib/run-sms-cases.sh`, which runs the row's internal cases. Those cases
# call this repository's own test tooling (`flake-archive-offline`, ...) by bare
# name. `tests/test.sh` and `tests/run-one.sh` prepend `tests/lib/bin` to PATH
# for exactly that reason; the row dispatcher did not, so a direct invocation
# died with
#
#   FS-540-HDS-010-SDS-010-SMS-020-resolver-reachability.sh: line 65:
#     flake-archive-offline: command not found
#   FAIL FS-540-HDS-010-SDS-010-SMS-020: internal case ... exited 4 without a
#     PASS/FAIL line
#
# instead of asserting anything. The three entrypoints must agree on what the
# suite is.
#
# The case runs in a synthetic repository layout -- a copy of this dispatcher, a
# probe in its `tests/lib/bin`, and one case -- so it executes no repository case
# and needs no nix, store, or network.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
trace_id="FS-540-HDS-010-SDS-010-SMS-020"

tmp_dir="$(mktemp -d)"
trap 'rm -rf "${tmp_dir}"' EXIT

mkdir -p "${tmp_dir}/tests/lib/bin" "${tmp_dir}/tests/lib/${trace_id}"
cp "${repo_root}/tests/lib/run-sms-cases.sh" "${tmp_dir}/tests/lib/run-sms-cases.sh"

# The probe name is unique to this case so nothing else on PATH can answer for
# it; only the dispatcher's own `tests/lib/bin` export can make it callable.
cat >"${tmp_dir}/tests/lib/bin/case-helper-probe" <<'SH'
#!/usr/bin/env bash
printf 'case-helper-visible\n'
SH
chmod +x "${tmp_dir}/tests/lib/bin/case-helper-probe"

cat >"${tmp_dir}/tests/lib/${trace_id}/${trace_id}.sh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
probe="$(case-helper-probe)"
[[ "${probe}" == case-helper-visible ]]
printf 'PASS %s: case helper was callable by bare name\n' "${SMS_TEST_TRACE_ID}"
SH

out="$(bash "${tmp_dir}/tests/lib/run-sms-cases.sh" "${trace_id}" 2>&1)" || {
  printf '%s\n' "${out}" >&2
  echo "FAIL run-sms-cases.sh did not expose tests/lib/bin to the case it launched" >&2
  exit 1
}
grep -q 'case helper was callable by bare name' <<<"${out}" || {
  printf '%s\n' "${out}" >&2
  echo "FAIL run-sms-cases.sh did not run the case" >&2
  exit 1
}

echo "PASS run-sms-cases.sh exposes tests/lib/bin to the cases it launches"
