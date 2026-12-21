---
confirmed: false
scope: general
---

# ADR: Closed Anonymous Records, Expected-Type Expr Quoting, Staged Comptime, and Typed SQL

- **Filed at:** 2026-12-21
- **Decision owner:** totto2727
- **Origin:** Tsukuyomi architecture design & dogfooding waves
- **Storage path:** docs/adr/2026-12-21-closed-anonymous-records-expr-quoting-and-sql.md

## Context

Tsukuyomi programs frequently construct small projection values (such as database rows and UI props), compile declarative UI views into reactive Signal graphs, and build parameterized SQL queries. Introducing open row-polymorphic records or structural subtyping complicates Hindley-Milner type inference, degrades error locality, and obscures runtime memory layouts.

For metaprogramming, Rust-style procedural macros (`proc_macro`) execute arbitrary host code during compilation. Arbitrary build-time execution breaks sandboxing, undermines reproducible Wasm self-hosting, and invalidates path-independent content-addressed caching. Similarly, maintaining a bespoke UI `view` syntax with a silent runtime virtual-DOM fallback creates two diverging execution paths and hides performance regressions.

## Decision

Anonymous records are closed, exact-match labeled tuples (such as `{ id = u.id, name = u.name }`). Structural subtyping and open row polymorphism are rejected for record values so unification stays predictable and field layouts remain fixed and deterministic at compile time.

Metaprogramming uses expected-type pure `Expr t` auto-quoting (`std/quote`) paired with staged `comptime` evaluation. When an expression appears where `@quote.Expr t` is expected, the compiler captures it as a typed static skeleton with explicit capture slots and folds eligible fragments during staged `comptime`. Arbitrary build-time `proc_macro` code execution is rejected.

Dedicated UI `view` syntax consolidates onto mandatory `comptime` `TemplatePlan` lowering (`compiler/ui_plan`, `std/ui*`, diagnostics `TKY-UI-001` through `TKY-UI-003`). UI views compile to VDOM-free fine-grained Signal plans with zero silent runtime fallback; non-pure or invalid view definitions fail compilation instead of degrading at runtime.

SQL and database tooling follow an Acadia-style typed functional query model in `std/sql`, built over quoted `Expr` predicates, algebraic data types (ADTs), N+1-free query combinators, and table-level row-level authorization policies. Schema lifecycle management uses Atlas-style declarative inspection and versioned, checksum-chained migrations under `tky db schema` and `tky db migrate` (`compiler/db_cli`).

<!-- prettier-ignore-start -->

| Option | Summary | Result | Rationale |
| --- | --- | --- | --- |
| Closed anonymous records + expected-type `Expr t` quoting + mandatory `comptime` `TemplatePlan` + typed functional SQL/`tky db` | Labeled tuples, deterministic staged quoting, compile-time Signal views with no fallback, and relational query/migration tooling. | Chosen | Keeps type inference simple and deterministic, guarantees reproducible caching and Wasm self-hosting, prevents silent UI fallbacks, and enforces type-safe SQL authorization. |
| Open row-polymorphic records and structural subtyping | Width subtyping and extensible record rows in Hindley-Milner inference. | Rejected | Adds constraint-solver complexity, dynamic field offset indirection, and less readable type errors. |
| Arbitrary build-time `proc_macro` execution | Host-executed compiler plugins transforming raw token streams. | Rejected | Breaks sandboxed builds, content-addressed cache purity, and self-hosted `tky.wasm` execution without an external native host. |
| Separate JSX-like `view` syntax with silent runtime VDOM fallback | Accept arbitrary dynamic trees and fall back to runtime diffing silently. | Rejected | Splits mental models and hides performance regressions that compile-time `TemplatePlan` checks are meant to catch. |
| String-interpolated SQL or runtime-reflection ORM | Assemble SQL strings manually or map objects via runtime reflection. | Rejected | Weakens compile-time schema checks, invites injection bugs, and obscures N+1 query behavior and row-level policies. |

<!-- prettier-ignore-end -->

## Consequences

- **Added:** Closed anonymous record types, expected-type pure `@quote.Expr t` auto-quoting with static-skeleton and capture-slot separation, staged `comptime` folding, mandatory `comptime` `TemplatePlan` UI lowering (`TKY-UI-001`..`003`), Acadia-style `std/sql` queries with row-level policies, and Atlas-style `tky db schema` / `migrate` commands.
- **Existing impact:** UI views must remain pure single-model functions returning static-rooted `@ui.UiNode` values (`TKY-UI-001`..`003`). Database queries express predicates through typed quoted expressions rather than raw SQL concatenation. Callers projecting subsets of records construct explicit closed anonymous records.
- **Future constraints:** New DSLs (queries, views, CPS combinators) must build on pure `Expr t` quoting and staged `comptime` rather than introducing host-executed build plugins. Record types must not introduce implicit width coercion.
- **Costs and limitations:** Developers projecting extra fields must enumerate the target fields explicitly instead of relying on implicit structural subtyping. Some highly dynamic UI trees require explicit combinators rather than arbitrary runtime tree swaps so `TemplatePlan` stays statically patchable.

## Related records

- [One-Shot Continuations, Stackful M:N Fibers, and Release Diagnostic Counter Elimination](2026-12-21-oneshot-continuations-mn-fiber-and-release-stats.md)
- [Wasm Three-Target Split, Native Backends, Zero-Mandatory-Dep Cross-Compilation, Content-Addressed Cache, and Unified CLI](2026-12-21-targets-backends-cross-compile-cache-and-cli.md)
- [Selective-Link rustls/HTTP2 Bridge, Syscall-First Standard Library, Neutral Naming, User-First Docs, and VM E2E Separation](2026-12-21-selective-rustls-syscall-std-and-user-first-docs.md)
- [Architecture Decision Index](../DECISIONS.md)
- [Deferred Engineering Roadmap](../ROADMAP.md)
- [External References & Exact Commit Hashes](../REFERENCES.md)

_This ADR was generated from the [write-adr skill](https://github.com/totto2727-org/agent/blob/main/plugins/totto2727-documentation/skills/write-adr/SKILL.md) and [ADR template](https://github.com/totto2727-org/agent/blob/main/plugins/totto2727-documentation/skills/write-adr/assets/template.md.jinja)._
