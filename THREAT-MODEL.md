# Threat model: Tsukuyomi

<!-- threat-model-format: 1 -->

## System

Tsukuyomi (`tky`) is a self-hosted statically typed language toolchain: compiler, type and effect checker, contract prover, FSL integration, **pure clang-free LLVM 23 IR unified backend** (`hermetic-llvm 23.1.8`, `R2+C2` chunked `.bc` pipeline, `llvm-ar xN`, `opt`, `llc`, `lld`, `wasm-ld`, `--no-lto`) with unified Zig runtime (`tky-runtime`) for native and Wasm (`wasm-jspi` / `wasm-cm`) targets, standard library, runtime crates, and foreign ABI bridges. It runs as the `tky`, `tkyx`, `tky_wasm`, `docs_site`, and `fsl_testgen_target_tky` CLIs, and as embedded Wasm or native libraries under an application host. Operators are local developers, CI jobs, and application integrators who choose layers, capabilities, roots, and sandbox limits. Examples, tests, fixtures, docs, editors, and repository tooling support development and do not ship as the production runtime.

## Principals

- P1 Remote network peer: controls HTTP/1.1 and HTTP/2 requests, WebSocket frames, TLS handshake data, JWT/JWK inputs, MCP/LSP/JSON-RPC messages, Git remote data, and AI API responses. Trusted for: nothing.
- P2 Untrusted source author: controls `.tky`, `.tkyx`, `.fsl`, `.tla`, `.k`, `.dsl`, `tky.mod`, `tky.pkg`, `tky.cli.json`, templates, test plans, Markdown, Git repositories, and examples processed by the compiler or tools. Trusted for: nothing beyond being parsed and built.
- P3 Local host environment or sandbox guest: controls files, environment variables, CLI arguments, plugins, shared libraries, child processes, and guest code inside a sandbox. Trusted for: local operator rights, never for network-derived data or host escape.
- P4 Application or integrator host: embeds the runtime, standard library, Wasm output, or bridges and chooses layers, capabilities, CA roots, secrets, foreign libraries, and sandbox options. Trusted for: configuration and secrets, but must not receive more authority than the configured policy grants.
- P5 Operator: builds, proves, and releases the toolchain and chooses flags such as `--release`, `--target`, `--no-lto`, and cache locations. Trusted for: toolchain and trust configuration.

## Assets

- A1 Host process integrity: no memory corruption, undefined behavior, or arbitrary code execution from source, network, guest, or foreign-ABI input.
- A2 Proof and verdict integrity: `where`, `requires`, `ensures`, totality checks, FSL models, and release gates cannot be silently bypassed.
- A3 Secrets and key material: CA roots, TLS keys, JWT keys, environment secrets, API tokens, and Cloudflare bindings remain inaccessible to untrusted input.
- A4 Request and tenant isolation: HTTP requests, Cloudflare per-request environments, loopback servers, MCP/LSP sessions, and multi-cluster environments do not leak state across boundaries.
- A5 Availability: compiler, runtime, servers, parsers, Git/tree-sitter/image codecs, and sandboxes resist CPU, memory, stack, and descriptor exhaustion.
- A6 Artifact and ABI integrity: emitted LLVM IR/bitcode (`.bc`)/native/Wasm/JS/Swift/Kotlin/Go/FSL artifacts, `tky.wasm.zst` bootstrap seeds, MIR codecs, cache contents, and IBSL v1 slab layouts match the documented ABI and ownership rules.
- A7 Local user data and host resources: files, sockets, processes, clipboard, Git repositories, and native libraries are reached only through declared capabilities and configured sandbox policy.

## Wanted

- W1 Memory-safety defects in the compiler, optimizer, LLVM IR lowering (`codegen_llvm`, `codegen_llvm_rt`, `wasm_glue`), unified Zig runtime (`madvise`/fiber pool, Wasm32 freestanding, `fast`/`iface`, 144B `TkyFiber` stackless coroutines), `tky_rt.h` C11 atomic/`RawBytes`, `std/concurrent`, or bridges reachable from P1, P2, or P3 (including OOB, null/addr-0 store, UAF, stack-frame omission, RC imbalance, and SIMD bounds/spill errors). Where: S1, S2, S3, S4, S5, S7. Why: memory safety is the central language guarantee.
- W2 Effect or capability escapes: pure code performing I/O, process, mutation, scheduling, or randomness, or an undeclared capability reaching a foreign boundary. Where: S1, S2, S3, S5, S6, S8. Why: capabilities are the isolation model.
- W3 Fiber-local isolation violations or unsound `TKY-TYPE-007` acceptance across fiber or parallel boundaries (including laundering through records, ADTs, or helper returns). Where: S1, S3, S7. Why: shared mutable state must not cross fibers without synchronization.
- W4 Proof, contract, and formal-methods optimization unsoundness: solver overflow or incompleteness returning false `Unsat`, unsound PGO/MIR/escape/SROA/`clos_elim`/flat-array (`TkyOptI64`, `TkyFlat_*`)/SIMD/loop check elimination, `mir_codec`/`mir_parity` mismatch, `mir_coro`/`llvm_emit_coro` (`NEED_STACK`, `child_stack_kb`, `tky_coro_drive_sync`) corruption, unverified closed-world assumptions on exports/indirect calls/aliased refs, or `--release` accepting `todo`. Where: S1, S2, S3, S4. Why: `--release` relies on fail-closed proof gates.
- W5 Foreign-boundary memory or ownership defects: IBSL v1 header/length violations, Perceus RC or COW violations, JNI/C/Swift/Kotlin/Go ownership or cancellation UAF errors, `@git` (`gix 0.91`), `tky-treesitter-bridge`, `tky-ui-layout-bridge`, `tky-ui-offscreen-bridge` defects, or unchecked FFI parameters. Where: S3, S5, S8. Why: FFI is where the zero-`unsafe` language boundary meets manual ABIs.
- W6 Network, TLS, cryptography, identity, and web defects: certificate or revocation bypass, HTTPS proxy plaintext fallback leaking credentials, hostname or redirect confusion, header injection, SSRF, request smuggling, HTTP/2 resource abuse, JWT algorithm/key confusion, custom crypto primitives, CSRF/host allowlist bypass, unapproved Cloudflare secret bindings, or XSS/SVG injection in markup or generated docs. Where: S6, S9, S11. Why: these surfaces face P1 directly.
- W7 Resource exhaustion or algorithmic complexity attacks: catastrophic regex work, decompression bombs (including `.zst` seed decompression), deep parse recursion (including inline tables, XML, JSON-RPC, graph, Markdown, pure `.tky` PNG+Lanczos3, tree-sitter, Git objects), unbounded allocations, parser panics, or missing request/body/fuel limits. Where: S2, S3, S4, S5, S6, S7, S8, S9, S10. Why: unauthenticated input must not starve the host.
- W8 Sandbox or plugin escape: Wasm import bypass, missing memory/table/fuel limits in plugins or runners, microVM guest escaping its allowed files/processes/network, or sandbox timeout bypass. Where: S4, S8. Why: guest code is untrusted.
- W9 Build and supply-chain integrity defects: `tkyx` frontmatter dependency/link injection, `dag_pipeline`/`arbiter`/`pkg_discover_cache`/`sem_cutoff` cache poisoning or non-atomic cache writes, `llvm-ar xN` archive extraction overwrite/traversal, `tky.wasm.zst` SHA-256 verification bypass in `toolchain/package.nix`, unpinned CI/Nix sources (`hermetic-llvm-sources.json`, `nix/bridges.nix`), or an editor/docs generator executing unintended commands. Where: S1, S2, S10, S11, S12. Why: build-time execution crosses into developer and CI hosts.
- W10 Type-system, refinement-type, and lowering soundness defects: `TNever` unification confusion, refinement identity erasure or `.decode` bypass, refined types crossing FFI returns or external-export parameters, deferred unbound SIMD metavars, unconstrained `@numrt.cast`, name-based record field fallback, unchecked `"std/..."` package-path trust, or `_fast`/helper symbol mangling collisions. Where: S1, S2, S3, S4, S5. Why: type and lowering soundness uphold safety proofs and ABI integrity.
- W11 Polyglot codegen/IR injection and untrusted workspace RCE: raw interpolation into emitted LLVM IR/Swift/Kotlin/Go/JS/shell/FSL/manifests/labels, LLVM symbol/chunk-split collisions, silent ABI type fallbacks, untrusted workspace `tky.cli.json` / VS Code `tkyPath` / `native_libs` / `c_sources` / `build_llvm` / `llvm_tools` tool/flag/env injection, symlink traversal, or unverified build-cache outputs. Where: S1, S2, S3, S4, S5, S9, S10. Why: untrusted repositories must not execute arbitrary host code during inspection or builds.

## Not wanted

- N1 Missing hardening headers, TLS termination, or authentication on loopback-only test servers (`127.0.0.1`).
  Reason: test helpers bind loopback only and are not an internet-facing deployment. Source: `toolchain/std/bridges/tky-tls-bridge/src/server.rs` `start_loopback_server`, `toolchain/std/http_native/loopback_bridge.tky` `startLoopbackServer`.
- N2 Findings in generated oracle tests, test fixtures, or example demos that do not change a shipped compiler, runtime, bridge, or stdlib path.
  Reason: generated tests and demos are not production runtime; tests are VM-free and separated from VM QA. Source: `docs/DECISIONS.md` Operational Test Separation, `AGENTS.md`.
- N3 Findings that appear only after the operator explicitly supplies permissive configuration or disables a gate, such as custom `ca_cert_pem` roots, `--accept-symlinks`, or non-default HTTP client redirect or body limits.
  Reason: P4 and P5 are trusted for explicit configuration; a documented operator opt-in is accepted risk unless it violates a default path. Source: `toolchain/std/bridges/tky-tls-bridge/src/tls_roots.rs` `build_root_store`, `toolchain/std/http_native/security.tky` `validateClientConfig`.
- N4 Findings targeting retired or deleted subsystems: legacy C11/Wasm backends and tools removed by Item 514 (`codegen_c`, `codegen_wasm`, `codegen_wasm_cm`, `codegen_wasm_core`, `codegen_wasm_coro`, `codegen_wasm_fast`, `codegen_wasm_js`, `codegen_wasm_rt`, `codegen_wasm_rt_ext`, `cli_driver_wasm`, `wasm_release`, `clang`, `wasm-opt`/Binaryen), plus Cranelift (`codegen_cranelift` / `tky-cranelift-bridge`), standalone `tky-wasmtime-run` / `core_runner.rs` / `component_runner.rs`, `wasm-core` / `--asyncify`, removed custom crypto primitives, `wrangler` / `workerd_runtime`, Python `*.py`, and retired `tky_rt.c` — unless an equivalent vulnerable path still exists in `14884465`.
  Reason: these subsystems have been removed and replaced by pure clang-free LLVM 23 IR with unified Zig runtime, WASI 0.2 `wasm-cm` / `wasm-jspi`, and delegated crypto. Source: `docs/DESIGN.md`, `toolchain/std/bridges/tky-crypto-bridge/src/lib.rs`.

## Validation

- V1 A finding names the principal, one listed surface, the exact file and symbol, and the input, request, or configuration that reaches the defect.
- V2 Memory-safety findings show the input bytes, lengths, or indices that reach the unchecked access and the bound or ownership check expected on that path.
- V3 Effect or fiber-safety findings show the declaration and the call chain that performs the effect or crosses the fiber boundary without the required capability.
- V4 Proof, contract, or formal-methods optimization findings show the contract, call site, solver/proof result, and the `--release`, `optimizeMirWithProofs`, `mir_opt`, `mir_coro`, MIR/SIMD, or LLVM IR codegen path that accepts unproven code, drops export/indirect-call guards, or causes OOB, UB, or addr-0 writes.
- V5 Resource-exhaustion findings show one untrusted input and measured or provable superlinear work, unbounded allocation, or a crossed default limit; operator-chosen limits do not count.
- V6 Bridge and sandbox findings show the ABI bytes, IBSL v1 offsets, capability declaration, cancellation sequence, or import/fuel/memory limit violated, with the exact host or guest symbol.
- V7 Network, crypto, and web findings include the request path, headers, authentication configuration, and verification flag; default-path defects outrank non-default configurations.
- V8 Reproduce with the repository's VM-free harness where possible (`nix run .#ci`, `tky test`, `tky prove`, co-located `*_test.tky` or `*.fsl`); reserve isolated-VM QA for VM boundaries.
- V9 Do not dismiss P2-reachable compiler, typechecker, prover, optimizer, or codegen defects as `not-security` when they cause OOB, addr-0/null writes, UAF, type confusion, ABI mismatch, or build-time code/command injection during builds or in compiled artifacts.

## Surfaces

### S1 Compiler frontend, CLI, checker, and developer tools

- paths: `toolchain/cmd/**`, `toolchain/compiler/app_cli/**`, `toolchain/compiler/bench/**`, `toolchain/compiler/check_lint/**`, `toolchain/compiler/coverage/**`, `toolchain/compiler/diag/**`, `toolchain/compiler/docgen/**`, `toolchain/compiler/explain/**`, `toolchain/compiler/fmt/**`, `toolchain/compiler/ide/**`, `toolchain/compiler/ide_ir/**`, `toolchain/compiler/json/**`, `toolchain/compiler/lsp/**`, `toolchain/compiler/mutate/**`, `toolchain/compiler/pkg/**`, `toolchain/compiler/run_store/**`, `toolchain/compiler/syntax/**`, `toolchain/compiler/tailwind/**`, `toolchain/compiler/tkyi/**`, `toolchain/compiler/tkyx/**`, `toolchain/compiler/types/**`, `toolchain/compiler/types_ast/**`, `toolchain/compiler/types_builtins/**`, `toolchain/compiler/types_comptime/**`, `toolchain/compiler/types_fiber/**`, `toolchain/compiler/types_num/**`, `toolchain/compiler/types_validate/**`, `toolchain/compiler/types_wire/**`, `toolchain/compiler/ui_plan/**`, `toolchain/compiler/work_tools/**`, `projects/cli/**`
- reached by: P2, P3, P4
- input: source and manifest text, `.tkyx` scripts, CLI arguments, environment, LSP/editor requests, PNG icon inputs, package-discovery caches, RunStore manifests and records, and workspace layouts.
- invariants:
  - I1 Missing capabilities are rejected in any effect row with `TKY-EFF-002`. Enforced: `toolchain/compiler/types/check_app_effects.tky` `checkCapSubsetAt`.
  - I2 `@fiber_local` values cannot cross fork, race, zip, all, or parallel boundaries (`TKY-TYPE-007`). Enforced: `toolchain/compiler/types/hosts_bridge.tky` `checkFiberSpawnArg`, `toolchain/compiler/types_fiber/fiber_captures.tky` `checkFiberSpawnArgCore`.
  - I3 A `no-unsafe-api` suppression needs a non-empty reason. Enforced: `toolchain/compiler/check_lint/check_lint.tky` `checkLint002Line`.
  - I4 `.tkyx` frontmatter accepts only declared directives and rejects `is_main false`. Enforced: `toolchain/compiler/tkyx/frontmatter.tky` `parseScriptSource`.
  - I5 Mutant Schemata instrumentation evaluates mutants in-process with recursion-depth, step-fuel, and timeout caps and per-fiber `TkyEnv` isolation. Enforced: `toolchain/compiler/mutate/schemata_mir.tky` `mkMutStepFn`, `mkMutEnterFn`, `mkEvalOneFn`.
  - I6 RunStore records reject symlinked or unsafe paths, sanitize partition segments, and invoke Git through argv arrays. Enforced: `toolchain/compiler/run_store/store.tky` `rsWriteFileSafe`, `rsReadFileSafe`, `syncGitRunStore`, `toolchain/compiler/run_store/model.tky` `sanitizePartitionSeg`.
- sinks: process spawn, file reads/writes, `pkg_discover_cache` and RunStore writes, Git invocations, stdio/LSP JSON, generated LLVM IR/Wasm/HTML/completions, dependency resolution, and linked libraries.

### S2 Build driver, LLVM toolchain pipeline, proof engine, MIR optimizer, and build cache

- paths: `toolchain/compiler/cli_driver/**`, `toolchain/compiler/cli_driver_check/**`, `toolchain/compiler/cli_driver_foreign/**`, `toolchain/compiler/cli_driver_frontend/**`, `toolchain/compiler/cli_driver_tools/**`, `toolchain/compiler/cli_driver_util/**`, `toolchain/compiler/prove/**`, `toolchain/compiler/mir/**`, `toolchain/compiler/mir_codec/**`, `toolchain/compiler/mir_coro/**`, `toolchain/compiler/mir_facts/**`, `toolchain/compiler/mir_layout/**`, `toolchain/compiler/mir_lower_ext/**`, `toolchain/compiler/mir_opt/**`, `toolchain/compiler/mir_parity/**`, `toolchain/compiler/mir_schema/**`, `toolchain/compiler/mir_type/**`, `toolchain/compiler/mir_ui/**`, `toolchain/compiler/mir_wire/**`, `toolchain/compiler/simd_opt/**`, `toolchain/compiler/cache/**`, `toolchain/compiler/cache_native/**`, `toolchain/compiler/fsl_target/**`, `toolchain/specs/**`
- reached by: P2, P4
- input: checked workspaces, contracts, refinement predicates, `.fsl`/`.tla` models, build flags (`--no-lto`, `--target`), MIR codec blobs, `R2+C2` `.bc` chunk archives, `dag_pipeline`/`sem_cutoff`/`arbiter` state, and cache files or manifests.
- invariants:
  - I1 Release builds reject every failed contract with `TKY-PROVE-001` before code emission. Enforced: `toolchain/compiler/cli_driver_frontend/frontend_gates.tky` `enforceReleaseContractsGate`, `toolchain/compiler/prove/contracts.tky` `verifyContracts`.
  - I2 PGO, escape analysis, SROA, and `clos_elim` remove checks/allocations only for proved fail-closed facts and preserve safe fallbacks when unproven, unknown, aliased, exported, or over budget. Enforced: `toolchain/compiler/mir/pgo.tky` `optimizeMirWithProofs`, `toolchain/compiler/mir_opt/escape.tky`.
  - I3 Release builds reject any remaining `todo` with `TKY-TODO-001`, and cache writes are atomic; LLVM tool lookup enforces explicit tool binaries. Enforced: `toolchain/compiler/cli_driver_frontend/frontend_gates.tky` `enforceTodoEntries`, `toolchain/compiler/cache/cache.tky` `atomicRename`, `toolchain/compiler/cli_driver/llvm_tools.tky` `resolveLlvmDirectToolchain`.
- sinks: generated `.ll`/`.bc`/objects, Wasm output, `llvm-ar xN` archive extraction, `opt`/`llc`/`lld`/`wasm-ld` execution, `fslc` execution, cache writes/renames (`arbiter`, `cache_native`), and synced `*.fsl` files.

### S3 Pure LLVM IR code generation and unified Zig runtime

- paths: `toolchain/compiler/codegen_llvm/**`, `toolchain/compiler/codegen_llvm_opt/**`, `toolchain/compiler/codegen_llvm_rt/**`, `toolchain/crates/tky-runtime/**`
- reached by: P1, P2, P3, P5
- input: lowered MIR with proof/fast/coro metadata (`TkyOptI64`, `TkyFlat_*`, `NEED_STACK`), target ABI specs, program arguments, foreign call data, runtime counters, and bytes passed to compiled programs.
- invariants:
  - I1 Immutable `Array`, `Map`, and `Set` values reuse storage only when Perceus RC is exactly one. Enforced: `toolchain/crates/tky-runtime/zig/collections.zig` `tky_array_push`, `tky_imap_set`, `tky_set_add`.
  - I2 Out-of-bounds, overflow, zero-divisor, and SIMD byte-range failures trap instead of writing unsafe memory. Enforced: `toolchain/crates/tky-runtime/zig/rc.zig` `tky_bounds_trap`, `toolchain/crates/tky-runtime/zig/buffer.zig` `tky_simd_check_bounds`.
  - I3 Fiber stacks have a `PROT_NONE` guard page, `madvise` pool hygiene, bounded `child_stack_kb`, and stackless 144B `TkyFiber` continuation frames driven by `tky_coro_drive_sync`. Enforced: `toolchain/crates/tky-runtime/zig/fiber.zig` `fiberStackAlloc`, `tky_coro_drive_sync`.
  - I4 Native and Wasm LLVM targets agree on trap, COW, flat-array, coroutine, and SIMD semantics; emitted C ABI headers validate symbols. Enforced: `toolchain/compiler/codegen_llvm_rt/c_abi_header.tky` `checkedCAbiSym`, `toolchain/crates/tky-runtime/zig/tests_tsan.zig`.
- sinks: LLVM IR emission (`llvm_emit_*`, `llvm_simd`, `llvm_lit_pool`, `llvm_chunk_split`), raw pointer and SIMD memory ops, C11 atomic/`RawBytes` (`csrc/tky_rt.h`), heap allocation, `mmap`/`mprotect`/`madvise`, pthreads/fiber context switches (`ctx_switch.zig`), Wasm32 freestanding runtime (`fiber_wasm32.zig`, `libc_wasm32.zig`, `os_wasm32.zig`, `wasi.zig`), `fast.zig`, `iface.zig`, `abort`/`exit`, and syscalls.

### S4 WebAssembly glue, plugins, and isolated runners

- paths: `toolchain/compiler/wasm_glue/**`, `toolchain/compiler/wasm_cm/**`, `toolchain/compiler/wasm_runner/**`, `toolchain/compiler/wasm_runner_host/**`, `toolchain/compiler/wasm_runner_native/**`, `toolchain/compiler/check_plugin/**`, `toolchain/crates/tky-wasmtime-bridge/**`, `toolchain/std/check_plugin/**`, `toolchain/std/wasm/**`, `toolchain/std/event_loop/**`, `toolchain/std/wasm-components/**`, `toolchain/wit/**`
- reached by: P1, P2, P5
- input: Wasm module bytes, JSPI and `wasm-cm` host frames, Component Model export specs, 144B `TkyFiber` coroutine frames, plugin source and imports, emitted JS/WIT, and runner arguments.
- invariants:
  - I1 Check plugins are zero-I/O: WASI and ambient `fs`/`proc`/`http` imports and non-allowlisted `tky_host` imports are rejected. Enforced: `toolchain/compiler/check_plugin/check_plugin.tky` `validateWasmSandbox`, `toolchain/crates/tky-wasmtime-bridge/src/plugin_sandbox.rs` `validate_component_imports`.
  - I2 Plugin stores cap memory, tables, instances, and memories, and consume fuel. Enforced: `toolchain/crates/tky-wasmtime-bridge/src/plugin_sandbox.rs` `PluginHostState::new`, `toolchain/crates/tky-wasmtime-bridge/src/engine.rs` `build_engine`.
  - I3 LLVM-emitted Component Model library wrappers enforce canonical ABI alignment and bounds. Enforced: `toolchain/compiler/wasm_glue/llvm_cm_exports.tky` `wrapCmLibraryComponent`.
- sinks: Wasmtime instance execution, canonical ABI lifting/lowering, host imports and JS callbacks, and emitted JS/WIT wrapper code.

### S5 Foreign ABI bridges, database FFI, Git, tree-sitter, and UI/native libraries

- paths: `toolchain/bridges/**`, `toolchain/compiler/foreign_emit/**`, `toolchain/compiler/foreign_go/**`, `toolchain/compiler/db_cli/**`, `toolchain/std/bridges/tky-compress-bridge/**`, `toolchain/std/bridges/tky-git-bridge/**`, `toolchain/crates/tky-ibex-bridge/**`, `toolchain/std/bridges/tky-offscreen-core/**`, `toolchain/std/bridges/tky-sqlite-bridge/**`, `toolchain/std/bridges/tky-clipboard-bridge/**`, `toolchain/std/bridges/tky-treesitter-bridge/**`, `toolchain/std/bridges/tky-ui-layout-bridge/**`, `toolchain/std/bridges/tky-ui-offscreen-bridge/**`, `toolchain/std/git/**`, `toolchain/std/go_bridge/**`, `toolchain/std/sql/**`, `toolchain/std/sql_sqlite/**`, `toolchain/std/clipboard/**`
- reached by: P1, P2, P3, P5
- input: foreign call arguments, IBSL slab buffers, C structs and strings, SQL text and bound parameters, Git repos/objects (`gix 0.91`), syntax source (`tree-sitter`), UI layout/offscreen envelopes, wrapper snapshots, and database migration files.
- invariants:
  - I1 Foreign declarations enforce capability rules and reject `Test` and handler tables across the boundary. Enforced: `toolchain/compiler/types_validate/foreign_boundary.tky` `validateForeignNoTestCapCore`, `validateForeignCapOpsCore`.
  - I2 IBSL v1 slabs keep the 64-byte header offsets and bounds-checked `get`/`getOr` accessors. Enforced: `toolchain/crates/tky-runtime/csrc/tky_rt.h` `TkySlab`, `toolchain/crates/tky-runtime/zig/buffer.zig` `tky_slab_get_or`.
  - I3 SQLite execution binds parameters through the driver instead of interpolating values into SQL. Enforced: `toolchain/std/bridges/tky-sqlite-bridge/src/lib.rs` `exec_inner`, `query_inner`.
- sinks: C ABI, JNI, Swift/Kotlin/Go bridge calls, SQLite calls, Git object/worktree access (`gix 0.91`), tree-sitter parsing, clipboard access, layout/offscreen rendering calls, dynamic native libraries, and database files.

### S6 Network, TLS, cryptography, identity, and web server stack

- paths: `toolchain/std/bridges/tky-tls-bridge/**`, `toolchain/std/bridges/tky-crypto-bridge/**`, `toolchain/std/http/**`, `toolchain/std/http_native/**`, `toolchain/std/cred/**`, `toolchain/std/crypto/**`, `toolchain/std/crypto_backend/**`, `toolchain/std/random/**`, `toolchain/std/ip/**`, `toolchain/std/resilience/**`, `toolchain/std/mcp/**`, `toolchain/std/lsp/**`, `toolchain/std/jsonrpc/**`, `toolchain/std/rpc/**`, `toolchain/std/cloudflare/**`, `toolchain/std/ai/**`, `toolchain/std/ai_openai/**`, `toolchain/compiler/cf_deploy/**`
- reached by: P1, P3, P4, P5
- input: HTTP requests and responses, proxy configs, WebSocket frames, TLS handshakes and certificates, JWTs/JWKs, headers, URLs, RPC/MCP/LSP messages, Cloudflare env/bindings, and AI JSON.
- invariants:
  - I1 HTTPS requests allow only valid schemes, reject CR/LF/NUL headers, strip sensitive headers on cross-origin redirects, and bound redirects and response bodies. Enforced: `toolchain/std/bridges/tky-tls-bridge/src/security.rs` `ValidatedUrl::parse`, `toolchain/std/http_native/security.tky` `validateClientConfig`.
  - I2 TLS roots come only from explicit CA PEM, configured cert files/dirs, platform anchors, or bundled roots, and an empty root set is an error. Enforced: `toolchain/std/bridges/tky-tls-bridge/src/tls_roots.rs` `build_root_store`.
  - I3 JWT verification checks algorithm-key match, signature, and clock claims through an explicit clock capability. Enforced: `toolchain/std/cred/jwt.tky` `verifyJwtWithClock`.
  - I4 HTTP/2 hardening bounds streams, resets, continuations, header size/count, dynamic table, and decoded bytes; body limits reject oversized payloads with 413. Enforced: `toolchain/std/http/http2_guard.tky` `defaultHttp2HardeningConfig`, `toolchain/std/http/middleware_security.tky` `bodyLimitMiddleware`.
  - I5 Cryptographic primitives delegate to audited backends (`aws-lc-rs` / WebCrypto / host import), and per-request Cloudflare environments are scoped. Enforced: `toolchain/std/bridges/tky-crypto-bridge/src/lib.rs`, `toolchain/std/cloudflare/env.tky` `withPerRequestEnv`.
- sinks: TCP/TLS sockets, HTTP/proxy IO, root loading, crypto/key operations, JWT verification, Cloudflare bindings, and loopback sockets.

### S7 Standard library parsers, codecs, data structures, and utilities

- paths: `toolchain/std/array/**`, `toolchain/std/archive/**`, `toolchain/std/bench/**`, `toolchain/std/binary/**`, `toolchain/std/bytes/**`, `toolchain/std/cache/**`, `toolchain/std/cli/**`, `toolchain/std/compress/**`, `toolchain/std/concurrent/**`, `toolchain/std/config/**`, `toolchain/std/content/**`, `toolchain/std/content_nav/**`, `toolchain/std/core/**`, `toolchain/std/csv/**`, `toolchain/std/datetime/**`, `toolchain/std/deque/**`, `toolchain/std/duration/**`, `toolchain/std/encoding/**`, `toolchain/std/expect/**`, `toolchain/std/float/**`, `toolchain/std/glob/**`, `toolchain/std/graph/**`, `toolchain/std/heap/**`, `toolchain/std/highlight/**`, `toolchain/std/i18n/**`, `toolchain/std/id/**`, `toolchain/std/integration/**`, `toolchain/std/internal/num_core/**`, `toolchain/std/json/**`, `toolchain/std/log/**`, `toolchain/std/map/**`, `toolchain/std/markdown/**`, `toolchain/std/math/**`, `toolchain/std/metrics/**`, `toolchain/std/mime/**`, `toolchain/std/mut/**`, `toolchain/std/mutable_buffer/**`, `toolchain/std/mutable_map/**`, `toolchain/std/mutable_set/**`, `toolchain/std/nullable/**`, `toolchain/std/nullish/**`, `toolchain/std/num/**`, `toolchain/std/option/**`, `toolchain/std/oracle/**`, `toolchain/std/otel/**`, `toolchain/std/parallelism/**`, `toolchain/std/parser/**`, `toolchain/std/pbt/**`, `toolchain/std/pool/**`, `toolchain/std/prelude/**`, `toolchain/std/proto/**`, `toolchain/std/pubsub/**`, `toolchain/std/quote/**`, `toolchain/std/regex/**`, `toolchain/std/result/**`, `toolchain/std/schema/**`, `toolchain/std/semver/**`, `toolchain/std/set/**`, `toolchain/std/simd/**`, `toolchain/std/slab/**`, `toolchain/std/stream/**`, `toolchain/std/str/**`, `toolchain/std/term/**`, `toolchain/std/toml/**`, `toolchain/std/unicode/**`, `toolchain/std/url/**`, `toolchain/std/uuid/**`, `toolchain/std/validation/**`, `toolchain/std/varint/**`, `toolchain/std/xml/**`, `toolchain/std/yaml/**`
- reached by: P1, P2, P5
- input: encoded bytes, source text, patterns, schemas, numeric strings, compressed streams, glob patterns, concurrent collections, bounded pub/sub queues, structured documents, and incremental stream records.
- invariants:
  - I1 Regex compile and search stay within explicit instruction, work, cell, and depth limits and clamp caller values to default ceilings. Enforced: `toolchain/std/regex/regex.tky` `compileWithLimits`.
  - I2 Decompression enforces an explicit output byte limit and returns a typed error instead of growing without bound. Enforced: `toolchain/std/compress/compress.tky` `deflateDecompressWithLimit`.
  - I3 JSON parsing returns `Result` and rejects malformed input instead of trapping or silently truncating. Enforced: `toolchain/std/json/json.tky` `parse`.
- sinks: allocations, atomic/concurrent slots, UTF-8 and byte slicing, recursive descent, decompression output, stream adapters, and generated text.

### S8 Sandbox, platform, filesystem, and process capabilities

- paths: `toolchain/std/sandbox/**`, `toolchain/std/sandbox_vm/**`, `toolchain/std/sandbox_local/**`, `toolchain/std/sandbox_guest_driver/**`, `toolchain/std/platform/**`, `toolchain/std/platform_native/**`, `toolchain/std/platform_wasm/**`, `toolchain/std/posix/**`, `toolchain/std/fs_walk/**`, `toolchain/std/hot_reload/**`, `toolchain/std/bridges/tky-unkernel-bridge/**`
- reached by: P1, P3, P4, P5
- input: guest commands, argv, env, stdin, terminal input, snapshot paths, hot-reload native module paths and dev-server requests, filesystem paths, and platform syscall requests.
- invariants:
  - I1 Guest command, file, snapshot, and terminal operations require `GuestEnv` and scoped layers. Enforced: `toolchain/std/sandbox/sandbox.tky` `GuestEnv`, `toolchain/std/sandbox_local/sandbox_local.tky` `LocalSandboxLayer`, `toolchain/std/sandbox_vm/sandbox_vm.tky` `SandboxVmLayer`.
  - I2 MicroVM execution uses registered VM handles and a bounded timeout. Enforced: `toolchain/std/bridges/tky-unkernel-bridge/src/lib.rs` `vm_exec_impl`.
  - I3 The guest driver caps JSON depth at 32 and a protocol line at 64 MiB. Enforced: `toolchain/std/sandbox_guest_driver/guest_sys.zig` `GUEST_MAX_JSON_DEPTH`, `GUEST_MAX_LINE_BYTES`.
  - I4 Hot-reload guest modules load only explicit shared-library paths with required exports, validate schema/layout hashes on state handoff, and the dev server rejects traversal and non-regular files. Enforced: `toolchain/std/hot_reload/host_native.tky` `openGuestModule`, `swapToModule`, `toolchain/std/hot_reload/protocol.tky` `handoffStateWithValidator`, `toolchain/std/hot_reload/hot_reload_native.zig` `isSafeRelUrlPath`.
- sinks: process spawn, VM boot and snapshot, filesystem read/write, `dlopen`/`dlsym` dynamic module loading, loopback dev-server sockets, symlink resolution, PTY/socket IO, and host syscalls.

### S9 UI, rendering, pure-tky PNG/markup, webext, and editor host integration

- paths: `toolchain/std/ui/**`, `toolchain/std/ui_base/**`, `toolchain/std/ui_base_core/**`, `toolchain/std/ui_canvas/**`, `toolchain/std/ui_desktop/**`, `toolchain/std/ui_editor/**`, `toolchain/std/ui_markup/**`, `toolchain/std/ui_media/**`, `toolchain/std/ui_mobile/**`, `toolchain/std/ui_plot/**`, `toolchain/std/ui_term/**`, `toolchain/std/ui_test/**`, `toolchain/std/ui_tui/**`, `toolchain/std/ui_web/**`, `toolchain/std/vscode/**`, `toolchain/std/webext/**`, `projects/vscode/**`
- reached by: P1, P2, P3
- input: Markdown, HTML, SVG, URLs, pure `.tky` PNG/Lanczos3 image bytes, font data, UI events, editor documents, webext manifests/messages, and command payloads.
- invariants:
  - I1 Markdown rendering escapes raw HTML and sanitizes link URLs with a strict scheme and path allowlist. Enforced: `toolchain/std/ui/markdown.tky` `escapeMarkdownHtml`, `sanitizeMarkdownUrl`, `markdownHtml`.
  - I2 Editor commands spawn fixed targets via argv arrays and explicit Effect layers. Enforced: `projects/vscode/extension.mjs` `createProcessRunnerLayer`, `toolchain/std/vscode/host_bridge.mjs` `composeVscodeHostLayer`.
- sinks: HTML/SVG/DOM output, image rasterization (`png_raster.tky`), asset URL loading, child process spawn, editor workspace/file access, and LSP transport.

### S10 Build tooling, CI, Nix hermetic-llvm packaging, and repository configuration

- paths: `.github/**`, `.ael/**`, `.agents/**`, `nix/**`, `scripts/**`, `toolchain/scripts/**`, `*.nix`, `*.lock`, `*.json`, `dev.tkyx`, `.gitignore`, `**/.gitignore`, `toolchain/package.nix`, `toolchain/tky.mod`
- reached by: P2, P3, P4, P5
- input: pull-request patches, workflow definitions, lockfiles, build manifests, Nix expressions (`toolchain/package.nix` `tky.wasm.zst` seed, `nix/bridges.nix`, `nix/packages/hermetic-llvm-noclang.nix`, `nix/packages/hermetic-llvm-sources.json`), and toolchain configuration.
- invariants:
  - I1 CI workflows declare read-only contents permission and pin action/tool revisions. Enforced: `.github/workflows/ci.yml`, `.github/workflows/actions.lock`.
  - I2 Decompressed `.wasm.zst` bootstrap seeds fail closed unless `rawWasmSha256` matches SHA-256 of the decompressed bytes. Enforced: `toolchain/package.nix`.
  - I3 AEL freshness and compatibility docs are checked by the repository task graph. Enforced: `nix/tasks.nix`.
- sinks: shell command execution, CI runner environment, `zstd` seed decompression, `hermetic-llvm` bitcode compilation (`opt --thinlto-bc`), toolchain downloads, cache writes, and generated compatibility files.

### S11 Documentation, policy, and static docs site

- paths: `docs/**`, `*.md`, `LICENSE`, `THIRD_PARTY_NOTICES`, `toolchain/BOOTSTRAP.md`, `.security-audit/**`
- reached by: P2, P4
- input: Markdown, FSL SVGs, package README and API documentation, search metadata, threat-model and audit-context text.
- invariants:
  - I1 Generated docs render Markdown through the XSS-safe renderer and verify CSP/header evidence. Enforced: `toolchain/std/ui/markdown.tky` `markdownHtml`, `docs/site/verify_docs_site.mjs` `check`.
  - I2 Docs search builds target the configured site assets cleanly. Enforced: `docs/site/site_target.mjs`, `docs/site/search/verify.mjs`.
- sinks: static HTML/SVG output, search Wasm/JS assets, headers and redirects files, and published site content.

### S12 Runnable examples, QA suites, and integration tests

- paths: `examples/**`, `toolchain/tests/**`, `toolchain/qa/**`
- reached by: P2, P3, P4
- input: example sources, manifests, demo data, foreign bridge samples, QA suites, and target-specific project layouts.
- invariants:
  - I1 Example programs are checked through the same type/effect system and capability rules as other source. Enforced: `toolchain/compiler/types/check_app_effects.tky` `checkCapSubsetAt`.
- sinks: the same runtime, network, and foreign-bridge sinks as shipped code when an example is built and run locally.

## Global invariants

- G1 Every capability-bearing operation is declared in the function effect row; missing capabilities fail with `TKY-EFF-002`, and built-in capabilities cannot be redefined as layers. Enforced: `toolchain/compiler/types/check_app_effects.tky` `checkCapSubsetAt`.
- G2 `@fiber_local` state cannot cross a fiber or parallel boundary; violations fail with `TKY-TYPE-007`. Enforced: `toolchain/compiler/types/hosts_bridge.tky` `checkFiberSpawnArg`, `toolchain/compiler/types_fiber/fiber_captures.tky` `checkFiberSpawnArgCore`.
- G3 `--release` fails closed on unproven `requires`/`ensures`/`where` (`TKY-PROVE-001`), on `todo` (`TKY-TODO-001`), and PGO/`mir_opt` elides checks only for proved facts. Enforced: `toolchain/compiler/cli_driver_frontend/frontend_gates.tky` `enforceReleaseContractsGate`, `toolchain/compiler/prove/contracts.tky` `verifyContracts`, `toolchain/compiler/mir/pgo.tky` `optimizeMirWithProofs`.
- G4 IBSL v1 slabs keep the 64-byte header and magic/version layout, and foreign declarations enforce capability restrictions without handler tables or `Test`. Enforced: `toolchain/crates/tky-runtime/csrc/tky_rt.h` `TkySlab`, `toolchain/compiler/types_validate/foreign_boundary.tky` `validateForeignNoTestCapCore`.
- G5 TLS clients validate roots and schemes, strip sensitive headers on cross-origin redirects, crypto delegates to audited backends (`aws-lc-rs` / WebCrypto / host import), and OS entropy requires `PlatformRandom`. Enforced: `toolchain/std/bridges/tky-tls-bridge/src/tls_roots.rs` `build_root_store`, `toolchain/std/http_native/security.tky` `validateClientConfig`, `toolchain/std/bridges/tky-crypto-bridge/src/lib.rs`, `toolchain/std/crypto/csprng.tky` `osRandomBytes`.
- G6 Wasm plugins and runners enforce import allowlists, memory/table limits, and fuel; microVM guests require `GuestEnv` and bounded timeouts. Enforced: `toolchain/crates/tky-wasmtime-bridge/src/plugin_sandbox.rs` `validate_component_imports`, `toolchain/crates/tky-wasmtime-bridge/src/engine.rs` `build_engine`, `toolchain/std/bridges/tky-unkernel-bridge/src/lib.rs` `vm_exec_impl`.
- G7 Untrusted input is bounded: regex has compile/search budgets, HTTP/2 has hardening limits, decompression (including `.zst` seeds) has output limits, and runtime arithmetic/length checks trap before overflow. Enforced: `toolchain/std/regex/regex.tky` `compileWithLimits`, `toolchain/std/http/http2_guard.tky` `defaultHttp2HardeningConfig`, `toolchain/std/compress/compress.tky` `deflateDecompressWithLimit`.
- G8 Immutable collections use Perceus `rc == 1` copy-on-write and unchecked APIs require a reasoned suppression. Enforced: `toolchain/crates/tky-runtime/zig/collections.zig` `tky_array_push`, `toolchain/compiler/check_lint/check_lint.tky` `checkLint002Line`.
- G9 Refinement types are constructed only via `.decode`/`Schema`, forbidden on FFI returns and external-export parameters, and MIR/PGO/escape/SROA/`clos_elim`/flat-array/coro/SIMD/LLVM codegen stay fail-closed on unverified, exported, aliased, or indirect calls. Enforced: `toolchain/compiler/types/check_pass_decls.tky` `checkRefinementsPass2`, `toolchain/compiler/mir/pgo.tky` `optimizeMirWithProofs`, `toolchain/compiler/mir_opt/escape.tky`.
- G10 Generated LLVM IR/Wasm/JS/Swift/Kotlin/Go/FSL/shell artifacts and C ABI headers escape or allowlist untrusted identifiers and strings without label/symbol collisions, `tky.wasm.zst` seeds verify SHA-256 after decompression, and untrusted workspaces cannot override LLVM tool binaries, linker flags, or symlink targets. Enforced: `toolchain/compiler/codegen_llvm/codegen_llvm.tky`, `toolchain/compiler/codegen_llvm_rt/c_abi_header.tky` `checkedCAbiSym`, `toolchain/compiler/cli_driver/build_llvm.tky`, `toolchain/package.nix`.
