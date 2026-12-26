---
name: tsukuyomi-dev
description: Guide Tsukuyomi (.tky) spec-first development using todo placeholders, co-located *.fsl model sync, fslc verification, @oracle test generation, minimal-scope co-location, and HTML API docs.
---

# Tsukuyomi Development Workflow

Use this workflow when designing, verifying, testing, or documenting Tsukuyomi (`.tky`) packages.

## Compiler development and integration

For large batches, develop in parallel on task branches using the existing CLI, cached builds and focused tests. Continue with dependent work as soon as those checks pass. In the background, the integrator merges reviewed groups into `main` in dependency order and queues each resulting commit SHA. Bootstrap and run full verification on one pinned SHA at a time in isolated worktrees. Record results by SHA. Avoid per-task regeneration and keep development moving while the queue runs.

While dependencies build, do independent work. While a stage runs, assume success for planning and prepare the next stage in a separate worktree. Keep all inputs to the active checks fixed. Prefer a dedicated environment. Use shared environments only with explicit permission. Do not change the host operating system.

If a stage fails, preserve the original SHA and isolate the fix on a separate hotfix branch. Rebase only your own unpublished downstream branches onto the fix. Never rewrite shared or published history. Retest affected code and consumers. Reuse successful results only for identical inputs. Repeat the full measurement only after you rebuild the complete stack.

Before publication or replacement, verify the candidate and destination against their recorded SHAs and back up both versions separately. Publish only after the required checks pass.

1. Fetch `origin/main`. Record the base SHA, owner, files, prerequisite commits and acceptance tests for each task. Assign one integrator. Give each task a separate branch and linked worktree at its agreed base. Keep outputs and writable caches private. Budget CPU, memory and disk across all jobs on each host. Reduce `TKY_JOBS` or serialize large builds under pressure.
2. Make each commit buildable and limit it to one purpose. Include a regression test for each fix. Separate moves and necessary path updates from behavior changes. Check links and command paths before and after a move.
3. Run the local build below and test the changed packages and their direct consumers. For OS-specific code, linking, bridges or Nix changes, run the affected checks on macOS and Linux. Hand off the base and ordered commit SHAs, dependencies, commands, host, results and outstanding checks.
4. In a clean integration worktree, apply reviewed commits to current `origin/main` in dependency order. Resolve conflicts against the intended interfaces. Check reverse dependencies, including indirect callers and generated bindings. Run the unit suite once on the combined macOS tree. Keep live cases in `*_e2e_test.tky` or `*_e2e_wbtest.tky`. Select them with `tky test --e2e`, or use `tky test --all` for both sets. Use the combined `ci workspace-test` command in [AGENTS.md](../../../AGENTS.md). Before a formal release, run `bash scripts/dev.sh ci test-e2e` on macOS and Linux and follow the separate bootstrap procedure.
5. On failure, repeat the failing command on the base and successive commits. Fix the first failing change and repeat affected checks and integration tests. Fetch again and inspect `git log origin/main..HEAD` and `git diff --check origin/main HEAD`. If main advanced, integrate again and retest. Publish only approved commits with `git push origin HEAD:main`. Verify the SHA with `git ls-remote origin refs/heads/main`. Never force a push.

### Local builds

Use Nix only for development dependencies. The only development exception for a full Nix release build is an explicit compiler benchmark. Run Nix and [scripts/dev.sh](../../../scripts/dev.sh) (which delegates to [scripts/dev.tkyx](../../../scripts/dev.tkyx)) from the repository root. Run direct compiler commands from [toolchain/](../../../toolchain/), which contains `cmd/tky` and `std/`. Use the local standard library, runtime headers and archive specified in [AGENTS.md](../../../AGENTS.md#standard-commands).

Share an immutable native CLI as a starting compiler only when its host architecture, OS, runtime ABI and accepted source language match. Record its source SHA. Rebuild after changes to the compiler, CLI, standard library, runtime or build inputs. Refresh native dependencies first if they changed. Test with the new executable. Keep caching enabled across edits.

```sh
bash scripts/dev.sh packages toolchain/compiler/json toolchain/compiler/diag
```

Pass repository-relative directories that contain `tky.pkg`. From `toolchain/`, this task runs a cached `tky build --backend c cmd/tky`, then uses `_build/bin/tky` for `check` and `test --timings --no-sync` on each distinct package. Name each changed dependency and each affected consumer explicitly. A package target excludes imported and nested packages in every test mode. Use a directory without `tky.pkg` for its subtree or `.` from `toolchain/` for the full toolchain suite. The packages task stops at the first failure. It replaces only `toolchain/_build/bin/tky` so tests that start the CLI use the current compiler. Run `bash scripts/dev.sh dev` from the repository root when you need all workspace tools.

To identify direct consumers of `toolchain/compiler/json`, run `git grep -l '"tsukuyomi/compiler/json"' -- '*/tky.pkg'` from the repository root. Repeat the search for each consumer to find indirect callers. Include generated bindings and host-specific tests separately. Pass the selected directories explicitly.

Use `bash scripts/dev.sh plan --mode affected --base origin/main` to preview host gates for tracked changes. Use `--mode integration` for the combined tree and `--mode release` for both full suites. The planner prints a matrix without executing it. A missing or empty diff selects both full suites. Run the selected gates together with `bash scripts/dev.sh verify` followed by the target names for that host. Keep distribution and seed checks separate from local builds.

### Fixed points and seeds

Follow the strict bridge and promotion instructions in [toolchain/BOOTSTRAP.md](../../../toolchain/BOOTSTRAP.md#strict-two-commit-bridge). For each bridge commit, build B with A and C with B using identical paths and release flags with caching disabled. Compare both executables and their emitted C byte for byte. Use the verified Stage C for tests with fresh caches and for Wasm generation.

First support both forms while retaining old sources. Verify and publish the immutable bridge seed, check both download digests, update pins and provenance together, then repeat cold and self-host checks. Only then migrate all uses and remove old support. Build with the bridge seed, test rejection of the old form and repeat verification and promotion for the final seed.

## 5-step development workflow

For pure functions without state machines, use the shortcut **`1 -> 4 -> 5`**.

1. **Declare types, contracts, and `todo` placeholders**
   - Write public types, `where` refinements, function signatures, `requires`/`ensures` contracts, and `todo` or `todo "reason"` placeholders in the owning `.tky` file.
   - `todo` is polymorphic and pure so type checking finishes before implementation.

2. **Create (opt-in) and auto-sync co-located `*.fsl` skeletons**
   - For a new stateful package with no `*.fsl`, run `tky fsl init <path>` (explicit opt-in; `--init-fsl` alias on `prove` / `fsl sync`).
   - Run `tky prove <path>` or `tky fsl sync <path>` (existing-only: never creates `*.fsl` on pure/stateless modules) to refresh `TKY-SYNC` managed blocks in existing co-located `*.fsl` files.
   - Do not hand-edit inside `TKY-SYNC` markers; keep handwritten `action`, `invariant`, and `reachable` rules outside managed blocks.
   - Use `tky prove --no-sync <path>` or `tky fsl sync --no-sync <path>` (alias `--check-sync`) in CI: read-only, never rewrites files, fails closed with `TKY-FSL-001` on drift. `tky check` and `tky build` never auto-rewrite `*.fsl` or test files.

3. **Author rules and verify with `fslc`**
   - Write state transitions, invariants, and reachability checks in the `*.fsl` file.
   - `tky prove` runs `fslc check` and `fslc verify --engine explicit --deadlock ignore --vacuity error` automatically (`TKY-FSL-002` on failure); invoke `fslc verify --engine explicit --deadlock error --vacuity error` directly when checking strict deadlock freedom.

4. **Sync split `@oracle` suites & rely on in-cache constraint synthesis**
   - Run `tky fsl test sync <path>` on stateful packages to emit `<stem>_fsl_oracle_test.tky` (overwritten on hash change) and `<stem>_fsl_adapter_test.tky` (created **once** with `todo` placeholders; **never** overwritten).
   - Default `tky test <path>` runs hash-cached sync on existing oracle suites in target package(s) (skipping `fslc` and disk writes on cache hit; never creating unsolicited bridges). CI uses `tky test --no-sync <path>` (`--check-sync`, failing closed with `TKY-FSL-003` on drift).
   - Functions with `where` / `requires` / `ensures` automatically run synthesized boundary-first + fixed-seed PRNG tests (default `--pbt-runs 32`, `0` = boundaries only) inside `_build/cache/synth_constraints/` during `tky test` / `tky coverage` — zero extra source files, excluded from coverage denominator while crediting real `.tky` lines/branches.

5. **Implement, check, prove, test, and document**
   - Replace every `todo` placeholder with the real implementation.
   - Run `tky check --fix <path>`, `tky prove <path>`, `tky test --enable-coverage <path>` (targeting 100% coverage), and `tky doc build --html -o <dir> <path>` when package docs or `*.fsl` diagrams change.

## Essential CLI commands

```sh
tky fsl init <path>            # Opt-in creation of a new co-located *.fsl skeleton
tky fsl sync <path>            # Existing-only *.fsl TKY-SYNC block sync (--no-sync for CI)
tky fsl test sync <path>       # Sync *_fsl_oracle_test.tky (overwrite) & *_fsl_adapter_test.tky (once)
tky prove <path>               # Existing-only *.fsl TKY-SYNC sync, fslc check/verify, contract proofs
tky prove --no-sync <path>     # Read-only CI drift check (--check-sync alias); fails with TKY-FSL-001
tky test <path>                # Hash-cached FSL sync + in-cache synth tests (--pbt-runs 32) + leak check
tky test --no-sync <path>      # Read-only CI test run (--check-sync alias); fails with TKY-FSL-003
fslc check <spec.fsl>           # Check FSL 5 syntax and types
fslc verify <spec.fsl>          # Verify state-machine invariants and reachability
tky test --gen <path>           # Generate @oracle and constraint-based test skeletons
tky check --fix <path>          # Format, lint, and type-check in one pass
tky test <path>                 # Run tests with automatic leak_allocations == 0 check
tky doc build --html -o <dir> <path>  # Emit 3-column HTML API docs + *.fsl inline SVG diagrams
```

## Assign tests by the behavior they verify

Trace each assertion through helpers, public APIs, types, constants, operators, generated code and CLI invocations. A dependency used for setup, decoding or observation does not own the test. If an assertion independently checks another package, move it with its fixtures, FSL specification, plan, adapter and generator inputs to that package. Split independent scenarios even when they share a file or test body. Regenerate outputs from their source and update verification and compatibility references.

Place a contract that depends on interactions between packages in their closest non-cyclic integration package. Keep pure integration and substitute layers in the ordinary suite. Use explicit `*_e2e_test.tky` or `*_e2e_wbtest.tky` files for live effects such as processes, host services, external databases and network access. Keep E2E helpers independently compilable.

Record the original and new checks and verify all affected packages. For each exception, name the file and specification and explain why splitting or moving up would lose coverage or introduce a cycle. State explicitly when there are no exceptions. Preserve uncertain cases for review. Never add a dummy reference.

## Minimal-scope co-location ladder

Place docs, tests, and `*.fsl` specs at the smallest unit matching blast radius and consistency needs (`feature` is one example, not a fixed granularity):

1. **Inline:** Doc comments, `where`, `requires`, and `ensures` directly on declarations.
2. **Sibling file:** `*_test.tky`, `*_wbtest.tky`, and `*.fsl` (plus optional `.testplan.json`) next to the `.tky` file.
3. **Small submodule:** Shared spec or conformance suite for a tightly coupled pair of files or subpackage.
4. **Package:** Package-level `*.fsl`, conformance suite, and concise `README.md` rendered by `tky doc build --html`.
5. **Feature / group:** Cross-package conformance suites in the narrowest enclosing non-cyclic package (avoid import cycles with `std/oracle`, `std/pbt`, `std/expect`, and optional native bridges).
6. **Repository root:** Reserved strictly for whole-repository consistency (`toolchain/specs/runtime_*.fsl`, `toolchain/specs/mn_scheduler_wakeup.{tla,cfg}`, `toolchain/specs/testplans/`, `toolchain/specs/VERIFICATION_REPORT.md`, `docs/adr/`, `.ael/system.k`).

## `todo` placeholder rules

- `todo` and `todo "reason"` emit warning **`TKY-TODO-001`** in dev and `tky check`.
- Running code that reaches `todo` in dev traps with `unimplemented (todo) at <file>:<line>: <reason>` and exits non-zero.
- **`tky build --release`** treats any remaining `todo` as a hard fail-closed error (**`TKY-TODO-001`**) across both native and WebAssembly targets.
