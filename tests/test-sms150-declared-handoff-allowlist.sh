#!/usr/bin/env bash
set -euo pipefail
# GAMP-SCOPE: runner-only; not SMT acceptance evidence
#
# FS-310-HDS-040-SDS-010-SMS-150's interface-name scan had to learn the
# difference between a platform name and the model's own declared interface
# identity. Run 47993498701 (commit 60e349d81c8c) failed with 84 NEW violations
# for "nebula1" because the canonical projections that publish the model's name
# space -- canonicalFirewallRules iifname/oifname, canonicalPolicyRules iif and
# canonicalForwarding egressRuntimeInterface -- were scanned as if they were
# kernel grammar. The owning layer is the scan, not the model: the producer
# documents those fields as the model's interface name, and the model may
# declare that name as an `interfaces` map key rather than as a
# runtimeIfName/renderedIfName value (FS-310-HDS-040-SDS-010-SMS-101).
#
# The scan lives in an embedded Python block in the combined HAT case, so the
# only thing that exercised the allowlist was a full model compile. This test
# extracts the SAME block and drives it with representative JSON slices. No nix
# process, no store and no network are needed: the assertion is on the scan's
# classification, which is the layer that owns the rule.

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
case_file="${repo_root}/tests/lib/fs310-platform-abstention-and-provenance-cases.sh"

tmp_dir="$(mktemp -d)"
trap 'rm -rf "${tmp_dir}"' EXIT

scanner="${tmp_dir}/sms150-scan.py"
python3 - "${case_file}" "${scanner}" <<'PY'
import pathlib
import sys
import textwrap

case_file, out = map(pathlib.Path, sys.argv[1:3])
text = case_file.read_text()
marker = 'python3 - "${cpm_output}" >"${interface_scan_report}" <<\'PY\'\n'
start = text.find(marker)
if start < 0:
    raise SystemExit(
        "cannot find the FS-310-HDS-040-SDS-010-SMS-150 interface-name scan in "
        "tests/lib/fs310-platform-abstention-and-provenance-cases.sh"
    )
start += len(marker)
end = text.find("\nPY\n", start)
if end < 0:
    raise SystemExit(
        "cannot find the end of the FS-310-HDS-040-SDS-010-SMS-150 interface-name scan"
    )
out.write_text(textwrap.dedent(text[start:end]) + "\n")
PY

run_scan() {
  local label="$1" fixture="$2" expected_violations="$3"
  local output="${tmp_dir}/${label}.out"
  python3 "${scanner}" "${fixture}" >"${output}"
  grep -qE "NEW violations: ${expected_violations}\$" "${output}" || {
    echo "FAIL sms150-declared-handoff ${label}: expected ${expected_violations} NEW violation(s)" >&2
    sed 's/^/  /' "${output}" >&2
    exit 1
  }
}

# The exact field spellings the failed run reported, with the name declared only
# as an `interfaces` map key. Zero violations is the fix; a positive allowed
# count proves the classifier actually walked the values rather than skipping
# the file.
declared="${tmp_dir}/declared.json"
cat >"${declared}" <<'JSON'
{
  "control_plane_model": {
    "canonicalFirewallRules": {
      "39": { "forwardPairs": [ { "oifname": "nebula1" } ] }
    },
    "canonicalPolicyRules": {
      "930": { "iif": "nebula1" }
    },
    "canonicalForwarding": {
      "relations": { "516": { "egressRuntimeInterface": "nebula1" } }
    },
    "runtimeTargets": {
      "core": { "interfaces": { "nebula1": { "role": "overlay" } } }
    }
  }
}
JSON
run_scan declared "${declared}" 0
grep -qE 'allowed typed occurrences: 3, NEW violations: 0$' "${tmp_dir}/declared.out" || {
  echo "FAIL sms150-declared-handoff declared: the three canonical fields were not admitted" >&2
  sed 's/^/  /' "${tmp_dir}/declared.out" >&2
  exit 1
}

# The allowlist is not a general interface-name bypass: the same fields with a
# name the model never declares are still violations.
undeclared="${tmp_dir}/undeclared.json"
cat >"${undeclared}" <<'JSON'
{
  "control_plane_model": {
    "canonicalFirewallRules": {
      "39": { "forwardPairs": [ { "oifname": "wg999" } ] }
    },
    "canonicalPolicyRules": {
      "930": { "iif": "wg999" }
    },
    "canonicalForwarding": {
      "relations": { "516": { "egressRuntimeInterface": "wg999" } }
    },
    "runtimeTargets": {
      "core": { "interfaces": { "nebula1": { "role": "overlay" } } }
    }
  }
}
JSON
run_scan undeclared "${undeclared}" 3
grep -qF 'platform interface token "wg999"' "${tmp_dir}/undeclared.out" || {
  echo "FAIL sms150-declared-handoff undeclared: wg999 was not named in the report" >&2
  sed 's/^/  /' "${tmp_dir}/undeclared.out" >&2
  exit 1
}

# Collection ownership is load-bearing too: a declared name is admitted only in
# the canonical collection that publishes it, never in a field outside that
# collection.
outside="${tmp_dir}/outside.json"
cat >"${outside}" <<'JSON'
{
  "control_plane_model": {
    "unrelatedCollection": {
      "0": { "iif": "nebula1" }
    },
    "runtimeTargets": {
      "core": { "interfaces": { "nebula1": { "role": "overlay" } } }
    }
  }
}
JSON
run_scan outside "${outside}" 1

echo "PASS sms150 declared handoff allowlist admits model names only in their owning collection"
