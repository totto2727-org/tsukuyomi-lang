# Tsukuyomi Architecture Decisions

Index of durable architecture decision records (ADRs) under `docs/adr/`. All records start with `confirmed: false` per the `write-adr` rule; only explicit decision-owner review flips a record to `confirmed: true`.

## Active Decision Records

| ID    | Date       | ADR                                                                                                                                      | Status                | Core Decisions                                                                                                                                                     |
| ----- | ---------- | ---------------------------------------------------------------------------------------------------------------------------------------- | --------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| ADR 1 | 2026-12-21 | [Memory Safety, Perceus RC/COW, @fiber_local Isolation, and Data Parallelism](adr/2026-12-21-memory-safety-perceus-and-fiber-local.md)   | `confirmed: false`    | Zero `unsafe` in `.tky`, `IBSL v1` `Slab` FFI isolation, Perceus RC + `rc == 1` COW + O(1) `freeze`/`thaw`, non-waivable `TKY-TYPE-007`, `std/array` parallel ops  |
| ADR 2 | 2026-12-21 | [One-Shot Continuations, Stackful M:N Fibers, and Release Counters](adr/2026-12-21-oneshot-continuations-mn-fiber-and-release-stats.md)  | `confirmed: false`    | One-shot/tail-resumptive handlers only (`TKY-EFF-004`), `mmap` + `PROT_NONE` stacks, `TkyFiberCtx*`, `pthread_key_t` TLS barrier, `-DTKY_RT_STATS=0` in `--release`  |
| ADR 3 | 2026-12-21 | [Closed Records, Expr Quoting, Comptime, and Typed SQL](adr/2026-12-21-closed-anonymous-records-expr-quoting-and-sql.md)                 | `confirmed: false`    | Closed exact-match anonymous records, expected-type pure `Expr t` auto-quoting + staged `comptime`, mandatory `TemplatePlan` views, typed SQL + `tky db`           |
| ADR 4 | 2026-12-21 | [Wasm Targets, Backends, Cross-Compilation, Cache, and Unified CLI](adr/2026-12-21-targets-backends-cross-compile-cache-and-cli.md)      | `confirmed: false`    | Explicit `wasm-core`/`wasm-jspi`/`wasm-cm` (`tky.wasm`), Cranelift dev + C11 `--release`, cross-only `zig cc`, atomic cross-worktree cache, `tky check` + `tkyx`   |
| ADR 5 | 2026-12-21 | [Selective rustls, Syscall std/, Neutral Naming, Docs, and VM E2E](adr/2026-12-21-selective-rustls-syscall-std-and-user-first-docs.md)   | `confirmed: false`    | Selective-link `tky-tls-bridge` (0 symbols when unused), no external bins in `std/`, neutral `std/sandbox*` APIs, Effect-native docs/matrix, VM E2E separation     |

## Operational Test Separation (ADR 5)

Tsukuyomi maintains a permanent boundary between routine tests and isolated-VM QA suites:

- **Normal tests (VM-free):** `tky test`, `vp run test`, and `vp run ci` run without a hypervisor and include in-process security tests (`std/*_security_test.tky`).
- **Isolated-VM defensive QA E2E:** `scripts/e2e_vm_qa.tkyx` / `vp run test:e2e:vm` runs separately against an isolated VM and exits safely with skip guidance when invoked on a host without VM capability.

## Related Documentation

- [Deferred Engineering Roadmap (`docs/ROADMAP.md`)](ROADMAP.md)
- [Ecosystem Compatibility Matrix (`docs/COMPATIBILITY.md`)](COMPATIBILITY.md)
- [External References & Exact Commit Hashes (`docs/REFERENCES.md`)](REFERENCES.md)
- [Runtime Formal Verification Report (`specs/VERIFICATION_REPORT.md`)](../specs/VERIFICATION_REPORT.md)
