---
confirmed: false
scope: general
---

# ADR: Selective-Link rustls/HTTP2 Bridge, Syscall-First Standard Library, Neutral Naming, User-First Docs, and VM E2E Separation

- **Filed at:** 2026-12-21
- **Decision owner:** totto2727
- **Origin:** Tsukuyomi architecture design & dogfooding waves
- **Storage path:** docs/adr/2026-12-21-selective-rustls-syscall-std-and-user-first-docs.md

## Context

TLS, X.509 certificate validation, and HTTP/2 framing carry severe security risk when implemented from scratch. At the same time, linking a full TLS and HTTP/2 stack into every compiled binary bloats small CLI tools and breaks minimal WebAssembly builds.

Shelling out from `std/` to external OS binaries (such as `curl`, `openssl`, `pbcopy`, or `xclip`) introduces fragile runtime dependencies, inconsistent flags across platforms, and command-injection surfaces. Embedding external project brand names in public standard-library namespaces couples Tsukuyomi's API surface to downstream repository names. Finally, mixing isolated-VM defensive QA suites into normal CI slows routine tests and fails on hosts without hypervisor access.

## Decision

Custom TLS, X.509, and HTTP/2 cryptography implementations are rejected. Networking security consolidates into the selective-link crate `crates/tky-tls-bridge` built on `rustls` `0.23` (`aws_lc_rs`, `prefer-post-quantum`, `tls12`), `hyper` `1`, and `h2` `0.4`. Programs that do not import `std/http_tls` link zero symbols from `tky-tls-bridge`, keeping it out of `libtky_rt.a` and pure `tky.wasm` builds along with all other optional native bridges.

External binary dependencies are banned in runtime `std/` packages. OS capabilities use direct syscalls in `crates/tky-runtime/csrc/tky_rt.c` or selective-link Rust crates (such as `crates/tky-clipboard-bridge`). Formal verification tools (`fslc`, `fsl-testgen`, `ael`, `tlc`) remain explicitly exempted because they run only as developer and CI verification tooling outside `std/`.

Public APIs, package names, filenames, token prefixes, source comments, CLI help, and user-facing documentation generalize all non-dependency design-reference product names to generic technical terms. Direct dependencies (such as `unkernel`, `fsl`/`fslc`, `cloudflare`/`workerd`, `rustls`, `wasmtime`, `sqlite`, and `postgres`) remain explicit where required. Sandbox and microVM testing APIs standardize on neutral domain names (`std/sandbox`, `std/sandbox_local`, `std/sandbox_vm`, `std/sandbox_guest_driver`), and schedule replay tokens use `tky-oracle-sched:v1:...`. All upstream repository attributions, versions, and exact 40-character Git commit SHAs live centrally in `docs/REFERENCES.md` and structured metadata in `docs/compatibility/data/namespaces.csv`.

Documentation and standard-library design enforce three user-first pillars:

- Code-first beginner and intermediate guides live in `docs/site/`.
- Every `std/` package follows Effect-native signatures (`! [DomainError]`, `with { ... }` capabilities, `Layer.provideMerge`, strict LIFO `Scope`, and pull-based `Stream`).
- Ecosystem tracking uses an automated 2-tier compatibility matrix (`docs/COMPATIBILITY.md` and `docs/compatibility/`) generated and freshness-checked by `docs/compatibility/gen_compatibility_docs.tkyx --check`.

Testing permanently separates fast VM-free normal tests from isolated-VM defensive QA end-to-end runs:

- Normal tests (`tky test`, `vp run test`, `vp run ci`) execute without a VM and include in-process security suites (`std/*_security_test.tky`).
- Isolated-VM defensive QA E2E (`scripts/e2e_vm_qa.tkyx` / `vp run test:e2e:vm`) runs separately and exits safely with skip guidance when invoked on a host lacking VM capability.

<!-- prettier-ignore-start -->

| Option | Summary | Result | Rationale |
| --- | --- | --- | --- |
| Selective-link `tky-tls-bridge` + syscall/crate `std/` + neutral `std/sandbox*` naming + code-first docs + separated VM E2E | Audited `rustls`/`h2` linked only on import, no external CLI binaries in `std/`, centralized `docs/REFERENCES.md`, Effect-native automated matrix, and VM-free default CI. | Chosen | Eliminates custom-crypto risk, keeps unused binaries lean, removes brittle OS binary deps, stabilizes public API naming, and keeps routine tests fast and portable. |
| Custom pure-`.tky` or C TLS/X.509/HTTP/2 implementation | Implement cryptographic protocols directly inside Tsukuyomi or `tky_rt.c`. | Rejected | Creates prohibitive maintenance burden and unacceptable security exposure for X.509, TLS 1.3, and HTTP/2 edge cases. |
| Always link TLS and optional bridges into `libtky_rt.a` | Bundle all native bridges unconditionally into the core runtime archive. | Rejected | Inflates minimal binaries and conflicts with selective-link and zero-LLVM `tky.wasm` invariants. |
| Shell out to external OS binaries and expose upstream brand names in `std/` | Call system CLIs from `std/` and name packages after external tools. | Rejected | Breaks cross-platform portability, adds command-injection risk, and couples public APIs to external project branding. |
| Run isolated-VM E2E in `vp run ci` or hand-edit compatibility tables | Require hypervisors in normal CI and maintain ecosystem matrices manually. | Rejected | Slows and breaks CI on non-VM hosts and causes compatibility docs to drift from `std/`. |

<!-- prettier-ignore-end -->

## Consequences

- **Added:** Selective-link `crates/tky-tls-bridge` (`rustls` + HTTP/2), syscall/crate-backed `std/` invariant (FSL verification tools exempted), neutral `std/sandbox*` naming convention, centralized SHA tracking in `docs/REFERENCES.md`, code-first `docs/site/`, mandatory Effect-ization of `std/`, automated 2-tier compatibility matrix generation, and permanent normal-test vs isolated-VM E2E separation.
- **Existing impact:** Callers needing TLS or HTTP/2 import `std/http_tls`; unrelated programs incur zero binary bloat. Package rename migration aligns existing sandbox packages with `std/sandbox*`. Normal `tky test` / `vp run ci` runs cover `std/*_security_test.tky` without requiring a VM.
- **Future constraints:** No new `std/` package may invoke external OS binaries at runtime. Non-dependency design-reference product names are prohibited in filenames, public identifiers, token prefixes, source comments, CLI help, and user-facing documentation; only direct dependencies remain explicit, and every upstream reference must be recorded with a 40-character commit SHA in `docs/REFERENCES.md`. Compatibility tables must be regenerated via `docs/compatibility/gen_compatibility_docs.tkyx`, never hand-edited.
- **Costs and limitations:** Enabling `std/http_tls` pulls in Rust TLS/HTTP/2 dependencies (`aws_lc_rs`, `hyper`, `h2`) for that binary. HTTP/2 multi-core connection lock contention under extreme concurrency requires follow-up scaling work (tracked in `docs/ROADMAP.md`). Isolated-VM QA coverage runs only on VM-capable runners or explicitly invoked `vp run test:e2e:vm` runs.

## Related records

- [Memory Safety, Perceus RC/COW, @fiber_local Isolation, and Data Parallelism](2026-12-21-memory-safety-perceus-and-fiber-local.md)
- [Closed Anonymous Records, Expected-Type Expr Quoting, Staged Comptime, and Typed SQL](2026-12-21-closed-anonymous-records-expr-quoting-and-sql.md)
- [Wasm Two-Target Split, Native Backends, Zero-Mandatory-Dep Cross-Compilation, Content-Addressed Cache, and Unified CLI](2026-12-21-targets-backends-cross-compile-cache-and-cli.md)
- [Architecture Decision Index](../DECISIONS.md)
- [Deferred Engineering Roadmap](../ROADMAP.md)
- [Ecosystem Compatibility Matrix](../COMPATIBILITY.md)
- [External References & Exact Commit Hashes](../REFERENCES.md)

_This ADR was generated from the [write-adr skill](https://github.com/totto2727-org/agent/blob/main/plugins/totto2727-documentation/skills/write-adr/SKILL.md) and [ADR template](https://github.com/totto2727-org/agent/blob/main/plugins/totto2727-documentation/skills/write-adr/assets/template.md.jinja)._
