# AGENTS.md: network-control-plane-model

Instructions for AI agents working in this repository.

## CI: check the last GitHub Actions run, then fix what it reports

GitHub Actions is the source of truth for whether this repository is healthy.
The workflows live in `.github/workflows/`.

`ci.yml` runs on every push to `main`, on every pull request, and on demand.
It has two jobs:

- `flake-check` evaluates the flake.
- `test suite` runs `./run-all-tests.sh` after installing `rg`, `jq`,
  `gron`, `sops` and `yq` (the runner image ships none of them).

`flake-lock-update.yml`, where present, bumps `flake.lock` nightly and pushes
only when the flake still checks.

### Before you start, and before you call a task done

```bash
gh run list --limit 5                # newest runs first
gh run view <run-id>                 # per-job pass/fail
gh run view <run-id> --log-failed    # only the failing step's output
gh run watch <run-id>                # follow a run you just pushed
```

Do not report work as complete while the newest run on `main` is red. Quote the
run id and its conclusion in your summary.

### Reproducing a failure

Run exactly what the job runs, from the repository root:

```bash
nix flake check --no-build -L --show-trace
NETWORK_REPO_DIRECT_TEST_OK=1 ./run-all-tests.sh
```

`NETWORK_REPO_DIRECT_TEST_OK=1` is what CI sets; it silences the
"direct repo tests are partial" guard, so leaving it off changes behaviour.

### Fixing rules

1. Fix the root cause in the layer that owns the behaviour. A red job is a
   defect in this repository — never "pre-existing", "environmental", "a
   flake", or "not mine".
2. Never make a test pass by deleting it, weakening an assertion, adding a
   skip/opt-in flag, or widening an error path with `|| true`. A test that
   passes because it stopped asserting is still a failure.
3. If the documentation a test asserts is stale, update the documentation *and*
   the test to the current contract. Do not bend the code to an obsolete spec.
4. If a tool is missing from the runner, add it to the `Install test
   dependencies` step. Do not guard the test on the tool's absence.
5. Tests that need live infrastructure (containers, live hosts, secrets) stay
   opt-in and must remain skipped in CI; they must not become silently passing
   because the environment lacks them.

## Fix It Upstream On `main` — Do Not Stop At "Blocked"

A missing, wrong, or ambiguous fact from a layer upstream of this one is
**never** a reason to stop. It is the work, and it is fixed on `main`.

- **Fix the owning layer, on `main`, in this lane.** If the root cause is
  upstream, make the upstream fix in the owning repository on the branch that
  lands on `main`, then land this repository's change against it. The trace chain
  is `URS -> FS -> HDS -> SDS -> SMS -> CMC -> SMT/SIT/HAT/SAT`; walk up to the
  lowest layer that is actually wrong and fix it there. Do not stop one layer
  short, note a `SPEC_DEFECT`/`UPSTREAM_TRACE_GAP`, and hand back.
- **A lane is not done while the upstream defect is open.** A clean `git status`
  with an unlanded upstream gap is `COMMIT_BLOCKED`, not success. The upstream
  fix and the downstream change are the same unit of work.
- **Do not route around a gap with derivation.** Do not invent a field,
  reclassify a value, slice or pattern-match a name, default a missing fact
  (`or "literal"`, `or true`), or move a decision up/down a layer to make it
  resolve. If the fact belongs upstream, it is carried upstream — in a spec,
  then in the producer, then in this stage. Every "make it work locally" repair
  of this class has had to be reverted.
- **Supplier-owned layers are yours to fix now.** `GAMP/HDS/**`, `GAMP/SDS/**`,
  and `GAMP/SMS/**` are corrected by a `SPEC_MAINTENANCE` lane on `main`. Only
  `GAMP/URS/**` and `GAMP/FS/**` are user-owned: raise those as
  `URS_FS_CHANGE_REQUIRED` with the smallest proposed diff. Everything
  supplier-owned is fixed now, not deferred.
- **Never evade the check to look done.** No split strings, character lists,
  base64/escaped payloads, dynamic code generation, broad ignores, skipped
  assertions, weakened asserts, `|| true`, or allowlists that hide the gap. A
  test that passes because it stopped asserting is still red.
