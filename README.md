# network-control-plane-model

Control-plane model over the staged forwarding model: canonical collections for interfaces, routes, policy rules, firewall rules/NAT, runtime targets, sites, overlays, DNS, secrets, reservations and state contracts.

## Contract

The authoritative requirements and ownership matrix are in the canonical FS:
`network-codex-agent/GAMP/FS/README.md`. This repository's FS coverage:
FS-010 FS-020 FS-025 FS-040 FS-050 FS-060 FS-080 FS-100 FS-110 FS-168 FS-170 FS-180 FS-181 FS-190 FS-200 FS-210 FS-220 FS-230 FS-240 FS-250 FS-255 FS-260 FS-265 FS-267 FS-270 FS-275 FS-280 FS-290 FS-300 FS-305 FS-315 FS-322 FS-323 FS-330 FS-340 FS-350 FS-360 FS-370 FS-380 FS-381 FS-390 FS-400 FS-410 FS-420 FS-430 FS-440 FS-450 FS-460 FS-465 FS-470 FS-480 FS-481 FS-482 FS-483 FS-490 FS-500 FS-510 FS-520 FS-525 FS-530 FS-540 FS-550 FS-560 FS-570 FS-580 FS-590 FS-600 FS-610 FS-620 FS-625 FS-810 FS-820 FS-830 FS-840 FS-860 FS-870 FS-880 FS-890 FS-900 FS-910 FS-920 FS-970

Every renderer/model layer consumes only its declared upstream contract (one
validated canonical realization bundle plus optional validated platform binding
for renderers); raw intent/inventory/CPM authority is never a renderer input.
Invalid, partial or ambiguous input fails visibly at the owning layer. Outputs
are deterministic and fail closed.

## API / usage

`libBySystem.<system>.compileAndBuildFromPaths`, `.compileAndBuild`, `.build`, `.writeCompileAndBuildJSON`

```bash
nix eval path:. --override-input network-labs path:../network-labs --override-input network-forwarding-model path:../network-forwarding-model --override-input network-compiler path:../network-compiler "path:.#libBySystem.x86_64-linux" --apply 'lib: lib.compileAndBuildFromPaths { inputPath = "../network-labs/examples/single-wan-uplink-static-egress/intent.nix"; inventoryPath = "../network-labs/examples/single-wan-uplink-static-egress/inventory-nixos.nix"; }'
```

## Tests

```bash
./run-all-tests.sh
```

The suite is FS-driven and lives in `tests/`:
`tests/test_cpm_contract.sh`.
