---
name: tsukuyomi-dev
description: Guide Tsukuyomi (.tky) spec-first development using todo placeholders, co-located *.fsl model sync, fslc verification, @oracle test generation, minimal-scope co-location, and HTML API docs.
---

# Tsukuyomi Development Workflow

Use this workflow when designing, verifying, testing, or documenting Tsukuyomi (`.tky`) packages.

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
   - Run `tky check --fix <path>`, `tky prove <path>`, `tky test --enable-coverage <path>` (targeting 100% coverage), and `tky doc --html -o <dir> <path>` when package docs or `*.fsl` diagrams change.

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
tky doc --html -o <dir> <path>  # Emit 3-column HTML API docs + *.fsl inline SVG diagrams
```

## Minimal-scope co-location ladder

Place docs, tests, and `*.fsl` specs at the smallest unit matching blast radius and consistency needs (`feature` is one example, not a fixed granularity):

1. **Inline:** Doc comments, `where`, `requires`, and `ensures` directly on declarations.
2. **Sibling file:** `*_test.tky`, `*_wbtest.tky`, and `*.fsl` (plus optional `.testplan.json`) next to the `.tky` file.
3. **Small submodule:** Shared spec or conformance suite for a tightly coupled pair of files or subpackage.
4. **Package:** Package-level `*.fsl`, conformance suite, and concise `README.md` rendered by `tky doc --html`.
5. **Feature / group:** Cross-package conformance suites in the narrowest enclosing non-cyclic package (avoid import cycles with `std/oracle`, `std/pbt`, `std/expect`, and optional native bridges).
6. **Repository root:** Reserved strictly for whole-repository consistency (`specs/runtime_*.fsl`, `specs/mn_scheduler_wakeup.{tla,cfg}`, `specs/testplans/`, `specs/VERIFICATION_REPORT.md`, `docs/adr/`, `.ael/system.k`).

## `todo` placeholder rules

- `todo` and `todo "reason"` emit warning **`TKY-TODO-001`** in dev and `tky check`.
- Running code that reaches `todo` in dev traps with `unimplemented (todo) at <file>:<line>: <reason>` and exits non-zero.
- **`tky build --release`** treats any remaining `todo` as a hard fail-closed error (**`TKY-TODO-001`**) across both native and WebAssembly targets.
