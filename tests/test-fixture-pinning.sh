#!/usr/bin/env bash
# GAMP-ID: SMT-CPM-FIXTURE-PINNING-001
# GAMP-SCOPE: software-module-test
#
# Predicates: this repository's tests resolve their fixtures from the pinned
# flake inputs, and those pins are recorded in a tracked `flake.lock`.
#
# The goal this row exists for: "network-* repositories should not reference the
# `nixos` repository, and tests should pin (with flake.lock, and flake.nix
# follows without pins, so `nix flake update` will update the locks) the required
# network-* repositories."
#
# Three separate ways that can rot, each asserted here:
#
#   1. the lock stops being tracked, so CI resolves `main` at run time and a red
#      run cannot be reproduced;
#   2. the lock stops naming the fixtures the tests read, so a checkout happens
#      to pass while CI fails;
#   3. a test reintroduces a path into the `nixos` consumer repository.
set -euo pipefail

repo_root="${SMS_TEST_REPO_ROOT:-$(git -C "$(dirname "${BASH_SOURCE[0]}")" rev-parse --show-toplevel)}"
source "${repo_root}/tests/lib/direct-test-guard.sh"

require_cmd() { command -v "$1" >/dev/null 2>&1 || { echo "missing required command: $1" >&2; exit 1; }; }
require_cmd git
require_cmd jq

fail() { echo "FAIL fixture-pinning: $*" >&2; exit 1; }

# P1: flake.lock is tracked. A gitignored lock means the pins live only on
# whichever machine ran `nix flake lock` last.
if ! git -C "${repo_root}" ls-files --error-unmatch flake.lock >/dev/null 2>&1; then
  fail "P1 flake.lock is not tracked, so the sibling input revisions are not pinned"
fi

# P1: flake.lock exists on disk and parses.
lock="${repo_root}/flake.lock"
[[ -f "${lock}" ]] || fail "P1 flake.lock is tracked but absent from the checkout"
jq -e . "${lock}" >/dev/null 2>&1 || fail "P1 flake.lock is not valid JSON"

# P2: the lock names the two inputs the fixtures come from, at a recorded
# revision. `network-labs` supplies every example the cases compile;
# `network-forwarding-model` and the compiler it follows supply the model.
for input in network-labs network-forwarding-model; do
  rev="$(jq -r --arg n "${input}" '.nodes[$n].locked.rev // ""' "${lock}")"
  if [[ -z "${rev}" ]]; then
    fail "P2 flake.lock records no revision for '${input}', so its checkout is unpinned"
  fi
  if [[ ! "${rev}" =~ ^[0-9a-f]{40}$ ]]; then
    fail "P2 flake.lock revision for '${input}' is not a full commit hash: ${rev}"
  fi
done

# P2: no case reads a path into the `nixos` consumer repository. That repository
# consumes these ones; a fixture read from it inverts the layering and cannot be
# satisfied on a runner that does not check it out.
# The checker itself names the pattern, so exclude it from its own scan. It ships
# under two names -- `test-fixture-pinning.sh` and the trace-bound
# `FS-380-HDS-020-SDS-010-SMS-090-SMT-CPM-FIXTURE-PINNING-001.sh` -- and the
# second copy was not exempt, so the guard failed on its own prose.
nixos_refs="$(grep -rl 'nixos/prod-network' "${repo_root}/tests" 2>/dev/null \
  | grep -v 'test-fixture-pinning\.sh$' \
  | grep -v 'FS-380-HDS-020-SDS-010-SMS-090-SMT-CPM-FIXTURE-PINNING-001\.sh$' || true)"
if [[ -n "${nixos_refs}" ]]; then
  echo "FAIL fixture-pinning: P2 tests read fixtures from the nixos consumer repository:" >&2
  printf '  %s\n' ${nixos_refs} >&2
  fail "P2 a test reads a fixture from the nixos consumer repository"
fi

# P2: and no test tells a reader to point at it via the retired NIXOS_SRC knob.
nixos_env="$(grep -rn 'NIXOS_SRC' "${repo_root}/tests" 2>/dev/null \
  | grep -v 'test-fixture-pinning\.sh:' \
  | grep -v 'FS-380-HDS-020-SDS-010-SMS-090-SMT-CPM-FIXTURE-PINNING-001\.sh:' || true)"
if [[ -n "${nixos_env}" ]]; then
  echo "FAIL fixture-pinning: P2 NIXOS_SRC still appears under tests/:" >&2
  printf '  %s\n' ${nixos_env} >&2
  fail "P2 NIXOS_SRC still appears under tests/, so a reader is sent to the consumer repo"
fi

# Scratch for the seeded negatives below. Created BEFORE them because P3's own
# negative (SN3) needs a throwaway repository.
tmp_dir="$(mktemp -d)"
trap 'rm -rf "${tmp_dir}"' EXIT

# P3: no fixture a case reads is SILENTLY IGNORED.
#
# This is not hypothetical. `.gitignore` carried a bare `*.json`, so
# `tests/lib/FS-390-HDS-010-SDS-010-SMS-010.known-finding.json` -- a pin file
# the case reads to report a pinned finding instead of a red suite -- was
# staged, shown by `git status`, and then never committed by `git add -A`,
# because the ignore rule silently won. CI checked out main, the pin file was
# absent, the case fell through to its strict path, and shard 11 failed with
#
#   FAIL FS-390-HDS-010-SDS-010-SMS-010: CPM compileAndBuildFromPaths did not
#     expose forwardingOut
#
# while the same case passed on every developer machine. A fixture that exists
# in a working tree but cannot be committed is a test that cannot be
# reproduced, which is the same defect P1 guards against for flake.lock.
#
# The check is the ignore rule, evaluated the only way git defines it: ask
# `check-ignore` for every fixture-shaped file under tests/ and fixtures/, and
# fail on any answer that is not a tracked file. Tracked beats ignored (`git
# add -f`, or a rule added later), so a file git already knows is accepted.
for fixture_dir in tests fixtures; do
  [[ -d "${repo_root}/${fixture_dir}" ]] || continue
  while IFS= read -r fixture; do
    [[ -n "${fixture}" ]] || continue
    rel="${fixture#"${repo_root}/"}"
    # Tracked files are fine however the ignore rules read: the content is in
    # the commit, which is what this predicate is about.
    if git -C "${repo_root}" ls-files --error-unmatch "${rel}" >/dev/null 2>&1; then
      continue
    fi
    ignored_by="$(git -C "${repo_root}" check-ignore -v "${rel}" 2>/dev/null || true)"
    [[ -z "${ignored_by}" ]] && continue
    echo "FAIL fixture-pinning: P3 fixture is ignored and cannot be committed:" >&2
    echo "  ${ignored_by}" >&2
    fail "P3 ${rel} is gitignored, so CI cannot see the fixture this suite reads"
  done < <(find "${repo_root}/${fixture_dir}" -maxdepth 3 \
             \( -name '*.json' -o -name '*.nix' -o -name '*.yaml' -o -name '*.yml' \) \
             -type f -print 2>/dev/null | LC_ALL=C sort)
done

# SN3: the P3 predicate must actually fire. Prove it against a temporary
# repository with the same `*.json` rule that hid the FS-390 pin, rather than
# trusting that `check-ignore` was wired up correctly.
fixture_probe="${tmp_dir}/p3probe"
mkdir -p "${fixture_probe}/tests/lib"
git -C "${fixture_probe}" init -q
printf '*.json\n' >"${fixture_probe}/.gitignore"
: >"${fixture_probe}/tests/lib/some.known-finding.json"
if ! ( cd "${fixture_probe}" && git check-ignore -q tests/lib/some.known-finding.json ); then
  fail "SN3 the P3 predicate did not detect a fixture hidden by a '*.json' rule"
fi

# SN1: the tracked-lock check must reject an untracked lock. Evaluate the same
# predicate against a file that is not under git.
git -C "${tmp_dir}" init -q
: >"${tmp_dir}/flake.lock"
if git -C "${tmp_dir}" ls-files --error-unmatch flake.lock >/dev/null 2>&1; then
  fail "SN1 the tracked-lock predicate accepted an untracked flake.lock"
fi

# SN2: the revision predicate must reject a missing input rather than pass on an
# empty string.
if jq -e --arg n "not-an-input" '.nodes[$n].locked.rev // "" | length > 0' "${lock}" >/dev/null 2>&1; then
  fail "SN2 the revision predicate accepted an input the lock does not record"
fi

echo "PASS fixture-pinning"
