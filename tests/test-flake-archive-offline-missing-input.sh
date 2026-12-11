#!/usr/bin/env bash
# GAMP-SCOPE: runner-only; not SMT acceptance evidence
#
# `flake-archive-offline` resolves a locked flake input from a sibling checkout.
# `nixpkgs` never has a sibling, so the helper answers it from this repository's
# nixpkgs store path -- correct, because no fleet checkout provides it.
#
# Every other input does have a checkout in CI, so the helper's fallback was
# only exercised for `nixpkgs` and it substituted the repository nixpkgs path
# for ANY missing input. A linked worktree (the transaction manager's merge
# worktree) or a bare clone has no siblings, so the helper answered
# `network-labs` with the nixpkgs path and the case then looked for its row
# fixture under nixpkgs:
#
#   FAIL FS-540-HDS-010-SDS-010-SMS-020: missing controlled row source
#     /nix/store/<nixpkgs>-source/GAMP/SMT/FS-540-HDS-010-SDS-010-SMS-020/intent.nix
#
# A missing non-nixpkgs input must be resolved as the locked input, never
# substituted. The fake `nix` below records both answers, so this is a pure
# structural test with no store, lock update, or network access.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
helper="${repo_root}/tests/lib/bin/flake-archive-offline"

tmp_dir="$(mktemp -d)"
trap 'rm -rf "${tmp_dir}"' EXIT

main="${tmp_dir}/network-checkout"
mkdir -p "${main}"
touch "${main}/flake.nix"
cat >"${main}/flake.lock" <<'JSON'
{
  "nodes": {
    "root": {
      "inputs": {
        "network-labs": "network-labs",
        "nixpkgs": "nixpkgs"
      }
    },
    "network-labs": {
      "locked": {
        "type": "github",
        "owner": "esp0xdeadbeef",
        "repo": "network-labs",
        "rev": "0000000000000000000000000000000000000000"
      }
    },
    "nixpkgs": {
      "locked": {
        "type": "github",
        "owner": "NixOS",
        "repo": "nixpkgs",
        "rev": "1111111111111111111111111111111111111111"
      }
    }
  },
  "root": "root",
  "version": 7
}
JSON

# There is deliberately no sibling checkout: the parent holds only `main`.
repo_nixpkgs="${tmp_dir}/nixpkgs-store-path"
locked_labs="${tmp_dir}/network-labs-store-path"

fake_bin="${tmp_dir}/bin"
mkdir -p "${fake_bin}"
cat >"${fake_bin}/nix" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  eval)
    printf '%s\n' "${FAKE_REPO_NIXPKGS:?}"
    ;;
  flake)
    shift
    [[ "${1:-}" == archive ]] || { echo "unexpected nix command: $*" >&2; exit 2; }
    printf '%s\n' "${FAKE_ARCHIVE_JSON:?}"
    ;;
  *)
    echo "unexpected nix command: $*" >&2
    exit 2
    ;;
esac
SH
chmod +x "${fake_bin}/nix"

archive_json="$(jq -nc \
  --arg root "${main}" \
  --arg labs "${locked_labs}" \
  --arg nixpkgs "${repo_nixpkgs}" \
  '{inputs: {"network-labs": {path: $labs}, "nixpkgs": {path: $nixpkgs}}, path: $root}')"

out="$(PATH="${fake_bin}:${PATH}" \
  FAKE_REPO_NIXPKGS="${repo_nixpkgs}" \
  FAKE_ARCHIVE_JSON="${archive_json}" \
  "${helper}" --json "path:${main}")"

jq -e --arg labs "${locked_labs}" --arg nixpkgs "${repo_nixpkgs}" \
  '.inputs["network-labs"].path == $labs and .inputs.nixpkgs.path == $nixpkgs' \
  <<<"${out}" >/dev/null || {
  printf '%s\n' "${out}" >&2
  echo "FAIL flake-archive-offline answered a missing non-nixpkgs input with the repository nixpkgs path" >&2
  exit 1
}

echo "PASS flake-archive-offline resolves a missing non-nixpkgs input as the locked input"
