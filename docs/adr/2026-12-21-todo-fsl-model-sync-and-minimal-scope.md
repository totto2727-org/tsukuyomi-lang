---
confirmed: false
scope: general
---

# ADR: `todo` Placeholders, `.tky`-to-FSL Model Sync, and Minimal-Scope Co-location

- **Filed at:** 2026-12-21
- **Decision owner:** totto2727
- **Origin:** Tsukuyomi final polish, `todo`/FSL model-sync, and minimal-scope co-location wave
- **Storage path:** docs/adr/2026-12-21-todo-fsl-model-sync-and-minimal-scope.md

## Context

Earlier development waves mixed two overlapping formal modeling surfaces: standalone `examples/*_proof/` and `specs/<group>/` directories on one hand, and a custom language-level `flow` declaration (`DeclFlow` in `*_flow.tky` files) on the other. Because workspace discovery skips directories with their own `tky.mod`, routine root commands (`tky check .`, `tky test .`, `tky prove .`, and `tky doc --html`) did not automatically discover, verify, or render centralized specs. Meanwhile, `flow` syntax duplicated state-machine modeling concepts already covered by FSL 5 specifications without giving developers `fslc`'s explicit model checking, induction, or testplan generation.

Developers and AI agents also lacked a safe typed placeholder while designing signatures and formal specs first: dummy return values silently passed builds, hid unfinished branches, and risked shipping incomplete code in `--release` artifacts.

## Decision

Tsukuyomi adopts a single specification-driven workflow built on five coupled choices:

1. **`todo` and `todo "reason"` polymorphic pure placeholder expressions:**
   - `todo` and `todo "reason"` are pure expressions polymorphic in any expected type, allowing signatures, control flow, and types to be checked before implementation begins.
   - Development and check modes emit warning `TKY-TODO-001`.
   - At runtime in dev builds, evaluating `todo` traps with `<file>:<line>: <reason>` (via `unimplemented (todo) at ...`) and exits non-zero.
   - Production builds (`tky build --release`) enforce a hard fail-closed error (`TKY-TODO-001`) across both native and WebAssembly targets so unfinished placeholders cannot ship.

2. **Complete removal of `flow` syntax in favor of `.tky` -> co-located `*.fsl` model sync:**
   - Remove `DeclFlow`, `flow` keyword syntax, and `*_flow.tky` files completely.
   - Preserve inline `where` refinements, `requires`/`ensures` contracts, `compiler/prove/solver.tky`, and proof-guided MIR optimization (`compiler/mir/pgo.tky`).
   - By default, `tky prove` (and `tky fsl sync`, sharing the same sync engine) operates **only** on packages that already have a co-located `*.fsl` file (never auto-creating `*.fsl` on pure/stateless modules), updating managed `TKY-SYNC` blocks while preserving handwritten `action`, `invariant`, and `reachable` definitions, then running `fslc check`, `fslc verify --engine explicit --deadlock ignore --vacuity error`, and contract proofs.
   - Creating a brand-new `*.fsl` skeleton is explicit opt-in via **`tky fsl init <target>`** (`--init-fsl` kept as alias on `prove` / `fsl sync`).
   - `tky prove --no-sync` and `tky fsl sync --no-sync` (alias `--check-sync`) provide a strictly read-only CI mode that never rewrites files and fails closed with `TKY-FSL-001` whenever `.tky` types diverge from managed `TKY-SYNC` blocks or matching zero-payload `enum` definitions (`TKY-FSL-002` when `fslc` fails).
   - `tky check` and `tky build` never auto-rewrite `*.fsl` or generated test files.

3. **Minimal-scope co-location of documentation, tests, and FSL specifications:**
   - Place each artifact at the smallest unit matching its blast radius and consistency requirements (`feature` is one example, not a fixed granularity):
     1. **Inline:** Doc comments, `where` refinements, and `requires`/`ensures` contracts directly on declarations.
     2. **Sibling file:** `*_test.tky`, `*_wbtest.tky`, and co-located `*.fsl` (plus optional `.testplan.json`) beside the `.tky` module they verify.
     3. **Small submodule:** Shared specs or conformance suites for a tightly coupled pair of files or subpackage.
     4. **Package:** Package-level `*.fsl`, conformance suites, and concise `README.md` ingested by `tky doc --html`.
     5. **Feature / feature group:** Cross-package integration or conformance suites placed in the narrowest enclosing non-cyclic package (avoiding cycles with `std/oracle`, `std/pbt`, `std/expect` and avoiding pulling optional native bridges into unrelated packages).
     6. **Repository root:** Reserved strictly for whole-repository consistency (`specs/runtime_fiber_lifecycle.fsl`, `specs/runtime_perceus_rc.fsl`, `specs/mn_scheduler_wakeup.{tla,cfg}`, `specs/testplans/`, `specs/VERIFICATION_REPORT.md`, `docs/adr/`, and `.ael/system.k`).

4. **Static 3-column HTML API docs (`tky doc --html`) backed by `README.md` and `*.fsl`:**
   - `tky doc --html` ingests co-located `README.md` prose and `*.fsl` specifications (`compiler/docgen/fsl_svg.tky`) to emit inline `<svg>` state-transition diagrams with collapsible Mermaid/raw FSL `<details>` sections in a zero-CDN 3-column HTML layout.

5. **Two-file FSL test sync (`tky fsl test sync` / hash-cached `tky test`), `tky test --gen`, and 5-step workflow:**
   - Split generated FSL conformance tests into two files: `<stem>_fsl_oracle_test.tky` (overwritten on sync when inputs change, recording `-- tky-fsl-input-sha256: <hex>` over generator version, canonical `.tky` type declarations, and `*.fsl` content) and `<stem>_fsl_adapter_test.tky` (created **once** with `todo` placeholders and **never** overwritten, preserving handwritten SUT wiring).
   - Default `tky test` auto-syncs existing `*_fsl_oracle_test.tky` suites using the SHA-256 hash-cached no-op fast path (skipping `fslc` spawns and writes when unchanged, never creating unsolicited bridges). `tky test --no-sync` (alias `--check-sync`, used by `vp run ci`) fails closed with `TKY-FSL-003` on drift without modifying files.
   - For `.tky` `where`/`requires`/`ensures` contracts, **Option A** synthesizes deterministic boundary-first tests (`min`, `max`, `boundary ± 1`, `0`, `1`, `-1`, empty string, `solver.tky` `Sat` witnesses) followed by a deterministic function-name-seeded PRNG loop (default `--pbt-runs 32`, `0` = boundaries only) inside `_build/cache/synth_constraints/` during `tky test` / `tky coverage` — never writing extra `.tky` files into the source tree, excluded from the coverage denominator while crediting executed lines/branches in real `.tky` files.
   - `tky test --gen` (`compiler/prove/testgen.tky`) remains available when explicitly emitting a standalone scaffold file.
   - Standardize the 5-step workflow: (1) write `.tky` types/signatures with `todo`, (2) run `tky fsl init` only when stateful, then `tky prove` / `tky fsl sync` to refresh existing `TKY-SYNC` blocks, (3) author `action`/`invariant`/`reachable` and verify with `fslc check`/`verify`, (4) run `tky fsl test sync` for split `@oracle` suites and write-once `todo` adapter bridges (pure contracts synthesize automatically in build cache during `tky test`), and (5) implement bodies and adapter wiring, confirm `tky check --fix`, `tky prove --no-sync` (or `tky prove`), `tky test --no-sync` (or `tky test`), and 100% coverage. Pure functions without state machines follow the shortcut `1 -> 4 -> 5`.

<!-- prettier-ignore-start -->

| Option | Summary | Result | Rationale |
| --- | --- | --- | --- |
| `todo` + `.tky`-to-`*.fsl` sync (`TKY-SYNC` / `TKY-FSL-001`) + minimal-scope co-location | Replace `flow` syntax with managed `*.fsl` skeletons beside `.tky` code, add polymorphic `todo` with `--release` error gate, emit `<svg>` from `*.fsl`, and generate `@oracle` tests with `tky test --gen`. | Chosen | Unifies modeling in FSL 5, eliminates drift with `TKY-FSL-001`, enables safe spec-first development with `todo`, keeps production binaries free of spec overhead, and keeps docs/diagrams/tests co-located at minimal scope. |
| Keep `flow` syntax (`DeclFlow` / `*_flow.tky`) alongside `*.fsl` | Maintain both language-level `flow` declarations and FSL 5 state-machine models. | Rejected | Duplicates modeling semantics across two syntaxes, risks divergence between `*_flow.tky` and `*.fsl`, and cannot replace `fslc` explicit/induction checking. |
| Allow `todo` in `--release` builds as a runtime panic | Treat `todo` strictly as a runtime abort across dev and release builds. | Rejected | Lets unfinished code pass production compilation silently instead of failing closed at build time. |
| Keep centralized `examples/*_proof/` and `specs/<group>/` directories | Retain separate proof wrapper modules and grouped `specs/` folders. | Rejected | Hides proofs from root `tky check`/`prove`/`test`/`doc` discovery, increases drift, and adds wrapper `tky.mod` boilerplate. |
| Fixed feature-directory granularity for all specs and tests | Mandate a feature folder even for single-file invariants or package-local contracts. | Rejected | Adds unnecessary boilerplate for simple modules while blurring the boundary between package-local invariants and repository-wide runtime proofs. |

<!-- prettier-ignore-end -->

## Consequences

- **Added:** Polymorphic pure `todo` / `todo "reason"` expression (`TKY-TODO-001` dev warning, runtime trap with `<file>:<line>: <reason>`, `--release` hard error across native and Wasm); explicit opt-in `tky fsl init` (`--init-fsl` alias) and existing-only auto-syncing `tky prove` / `tky fsl sync` (read-only `--no-sync` / `--check-sync` `TKY-FSL-001`, `fslc verify` `TKY-FSL-002`); target-package `tky fsl test sync` and SHA-256 hash-cached default `tky test` two-file separation (`*_fsl_oracle_test.tky` overwritten vs `*_fsl_adapter_test.tky` write-once `todo`, read-only CI `tky test --no-sync` `TKY-FSL-003`); Option A in-cache `.tky` constraint synthesis (`compiler/prove/synth_constraints.tky`, `_build/cache/synth_constraints/`, boundary-first + seeded PRNG `--pbt-runs 32`, excluded from coverage denominator); `compiler/docgen/fsl_svg.tky` for inline `<svg>` diagrams from `*.fsl`; `tky test --gen` (`compiler/prove/testgen.tky`); co-located `std/ui/std_ui_markdown.fsl` and `examples/advanced_demo/order_lifecycle.fsl`; and the thin `.agents/skills/tsukuyomi-dev/SKILL.md` workflow guide.
- **Existing impact:** `DeclFlow`, `flow` syntax, `*_flow.tky` files, and `compiler/docgen/flow_svg.tky` are removed. Inline `where`, `requires`, `ensures`, `compiler/prove/solver.tky`, and `compiler/mir/pgo.tky` remain intact. `specs/` holds only whole-repository runtime models, `specs/testplans/`, and `specs/VERIFICATION_REPORT.md`. `docs/site/` content, `verify_docs_site.mjs`, package `README.md` files, and `.ael/system.k` point exclusively to co-located `*.fsl` specs. `vp run ci` uses `tky prove --no-sync` and `tky test --no-sync`; `tky check` and `tky build` never rewrite `*.fsl` or test files.
- **Future constraints:** Production releases must resolve every `todo` before `tky build --release` succeeds. Packages modeling state machines maintain co-located `*.fsl` specs auto-synced by `tky prove` (verified read-only via `tky prove --no-sync` in CI) rather than introducing custom DSL syntax. Low-level packages that would form import cycles with `std/oracle`, `std/pbt`, or `std/expect` keep conformance suites in their narrowest enclosing non-cyclic package.
- **Costs and limitations:** Developers and agents must keep handwritten `action`/`invariant`/`reachable` clauses outside `TKY-SYNC` blocks and re-run `tky prove` (and `fslc`) when changing modeled `.tky` types; CI uses `--no-sync` so divergence is caught without mutating sources. Full MIR-path-condition-to-Z3 branch inversion and coverage-guided fuzzing are deferred to `docs/ROADMAP.md` (#9).

## Related records

- [Selective-Link rustls/HTTP2 Bridge, Syscall-First Standard Library, Neutral Naming, User-First Docs, and VM E2E Separation](2026-12-21-selective-rustls-syscall-std-and-user-first-docs.md)
- [Wasm Two-Target Split, Native Backends, Zero-Mandatory-Dep Cross-Compilation, Content-Addressed Cache, and Unified CLI](2026-12-21-targets-backends-cross-compile-cache-and-cli.md)
- [Architecture Decision Index](../DECISIONS.md)
- [Deferred Engineering Roadmap](../ROADMAP.md)
- [Runtime Formal Verification Report](../../toolchain/specs/VERIFICATION_REPORT.md)

_This ADR was generated from the [write-adr skill](https://github.com/totto2727-org/agent/blob/main/plugins/totto2727-documentation/skills/write-adr/SKILL.md) and [ADR template](https://github.com/totto2727-org/agent/blob/main/plugins/totto2727-documentation/skills/write-adr/assets/template.md.jinja)._
