# AGENTS.md: network-control-plane-model

Read the executable functional contract before changing behavior:
`../network-codex-agent/GAMP/FS/README.md` (and `GAMP/FS/README.md` for the site
repo). The FS is the single requirements/design contract; cite stable `FS-NNN`
IDs and the owning-layer fact only. There is no legacy multi-layer spec bible, trace-chain filename/header, or generated status table; do not reintroduce one.

## How to work here

- Root cause first: find the first wrong owning layer, write a focused failing
  test in that layer, record RED, then make the smallest fix and record GREEN.
- This repository owns: Control-plane model over the staged forwarding model: canonical collections for interfaces, routes, policy rules, firewall rules/NAT, runtime targets, sites, overlays, DNS, secrets, reservations and state contracts.
- FS coverage for this repository: FS-010 FS-020 FS-025 FS-040 FS-050 FS-060 FS-080 FS-100 FS-110 FS-168 FS-170 FS-180 FS-181 FS-190 FS-200 FS-210 FS-220 FS-230 FS-240 FS-250 FS-255 FS-260 FS-265 FS-267 FS-270 FS-275 FS-280 FS-290 FS-300 FS-305 FS-315 FS-322 FS-323 FS-330 FS-340 FS-350 FS-360 FS-370 FS-380 FS-381 FS-390 FS-400 FS-410 FS-420 FS-430 FS-440 FS-450 FS-460 FS-465 FS-470 FS-480 FS-481 FS-482 FS-483 FS-490 FS-500 FS-510 FS-520 FS-525 FS-530 FS-540 FS-550 FS-560 FS-570 FS-580 FS-590 FS-600 FS-610 FS-620 FS-625 FS-810 FS-820 FS-830 FS-840 FS-860 FS-870 FS-880 FS-890 FS-900 FS-910 FS-920 FS-970
- Tests are lean, reusable scenario/property tests under `tests/` (run with
  `./run-all-tests.sh`; individual scripts also run directly). Tests cite FS IDs;
  no copied per-atom tests, no existence-only stubs, no skipped verdicts.
- Use the shared model fixture helper `../network-labs/tests/lib/model-fixture.sh`
  when a test needs a real canonical bundle; never commit generated outputs or
  local path flake inputs.
- Never edit or read protected production surfaces (`prod-network/prod/`,
  `prod-network/current/`, `*-prod` / `*-legacy-prod` configs/secrets/pins, or
  `secrets/` values). Never add SSH keys or grant agent-box access. SAT is
  operator-only: never run or schedule SAT and never SSH to s-nodus or `-new`
  hosts; work only in tests and the emulated FAT environment.
- No `lib.mkForce` in `-new` fixtures; no `TODO`/`BUG` markdown. Delete dead or
  legacy paths instead of layering compatibility shims.
- Commit on canonical `main` from the existing `~/github/network-control-plane-model` checkout, push
  normally (never force), and keep dependency flake locks on branch-based
  `network-*` inputs that follow root `nixpkgs`.
