#!/usr/bin/env bash
# GAMP-ID: FS-180-HDS-010-SDS-010-SMS-040
# GAMP-SCOPE: construction-test
#
# The canonical firewall collection preserves the producer's rule order.
#
# `resolve-firewall-intent.nix` sorts model rules by their declared priority
# before they reach a runtime target. `canonical-firewall-rules.nix` publishes
# those rules as pair records, and a renderer may only spell that list in order:
# nft evaluates a chain top-down, so a modeled deny that moves after a broader
# accept no longer denies anything (FS-180: values outside the tuple remain
# denied; FS-170: modeled deny preservation).
#
# Seeded negative: de-duplicate by sorting the pair JSON (the defect this case
# was added with) and the deny pair lands after the accept pair, so this case
# fails without any renderer in the loop.
#
# Evidence boundary: construction. Evaluation of the producer module only.
set -euo pipefail

repo_root="${SMS_TEST_REPO_ROOT:-$(git -C "$(dirname "${BASH_SOURCE[0]}")" rev-parse --show-toplevel)}"
source "${repo_root}/tests/lib/direct-test-guard.sh"

out="$(mktemp)"
trap 'rm -f "${out}"' EXIT

cd "${repo_root}"
nix eval --no-write-lock-file --impure --json --expr "
  let
    flake = builtins.getFlake (\"path:\" + toString ./.);
    pkgs = import flake.inputs.nixpkgs { system = builtins.currentSystem; };
    lib = pkgs.lib;
    build = import ./src/cpm/canonical-firewall-rules.nix { inherit lib; };

    cpm = {
      data.ent.site.runtimeTargets.policy = {
        role = \"policy\";
        forwardingIntent = {
          rules = [
            {
              fromInterface = \"down-client\";
              toInterface = \"up-client-wan\";
              action = \"deny\";
              relationId = \"deny-sitec-client-dns-to-wan\";
              priority = 99;
              matches = [ { proto = \"udp\"; dports = [ 53 ]; family = \"ipv4\"; } ];
              sourcePrefixes = [ { family = 4; prefix = \"10.90.10.0/24\"; } ];
            }
            {
              fromInterface = \"down-client\";
              toInterface = \"up-client-wan\";
              action = \"accept\";
              relationId = \"allow-sitec-client-to-wan\";
              priority = 101;
              sourcePrefixes = [ { family = 4; prefix = \"10.90.10.0/24\"; } ];
            }
          ];
        };
      };
    };

    entry = builtins.head (build cpm);
    ids = map (pair: pair.comment or null) entry.forwardPairs;
  in
  {
    inherit ids;
    ok = ids == [ \"deny-sitec-client-dns-to-wan\" \"allow-sitec-client-to-wan\" ];
  }
" >"${out}" || {
  echo "FAIL FS-180-HDS-010-SDS-010-SMS-040-canonical-firewall-order: could not evaluate the canonical firewall rule set producer" >&2
  exit 1
}

if ! jq -e '.ok == true' "${out}" >/dev/null; then
  echo "FAIL FS-180-HDS-010-SDS-010-SMS-040-canonical-firewall-order: canonical forwardPairs lost the model priority order" >&2
  jq . "${out}" >&2
  exit 1
fi

echo "PASS canonical-firewall-order: the modeled deny stays before the broad accept"
