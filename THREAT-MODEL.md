# Threat model: Tsukuyomi

<!-- threat-model-format: 1 -->

## System

Tsukuyomi (`tky`) is a self-hosted statically typed language toolchain: compiler, type and effect checker, contract prover, FSL integration, native and Wasm backends, standard library, runtime crates, and foreign ABI bridges. It runs as the `tky`, `tkyx`, `tky_wasm`, `tky-cranelift-emit`, and Wasm runner CLIs, and as embedded Wasm/native libraries under an application host. Operators are local developers, CI jobs (including pull-request jobs), and application integrators who choose layers, capabilities, roots, and sandbox limits. Examples, demos, tests, fixtures, docs, docs-site, editors, and repository tooling support development and do not ship as the production runtime.

## Principals

- P1 Remote network peer: controls HTTP/1.1 and HTTP/2 requests, WebSocket frames, TLS handshake data, DNS packets, JWT/JWK inputs, MCP/LSP/JSON-RPC messages, and AI API responses. Trusted for: nothing.
- P2 Untrusted source author: controls `.tky`, `.tkyx`, `.fsl`, `.tla`, `.k`, `.dsl`, `tky.mod`, `tky.pkg`, templates, test plans, Markdown, and examples processed by the compiler. Trusted for: nothing beyond being parsed and built.
- P3 Local host environment or sandbox guest: controls files, environment variables, CLI arguments, plugins, shared libraries, child processes, and guest code inside a sandbox. Trusted for: local operator rights, never for network-derived data or host escape.
- P4 Application or integrator host: embeds the runtime, standard library, Wasm output, or bridges and chooses layers, capabilities, CA roots, secrets, foreign libraries, and sandbox options. Trusted for: configuration and secrets, but must not receive more authority than the configured policy grants.
- P5 Operator: builds, proves, and releases the toolchain and chooses flags such as `--release`, `--target`, and cache locations. Trusted for: toolchain and trust configuration.

## Assets

- A1 Host process integrity: no memory corruption, undefined behavior, or arbitrary code execution from source, network, guest, or foreign-ABI input.
- A2 Proof and verdict integrity: `where`, `requires`, `ensures`, totality checks, FSL models, and release gates cannot be silently bypassed.
- A3 Secrets and key material: CA roots, TLS keys, JWT keys, environment secrets, API tokens, and Cloudflare bindings remain inaccessible to untrusted input.
- A4 Request and tenant isolation: HTTP requests, Cloudflare per-request environments, loopback servers, MCP/LSP sessions, and multi-cluster workerd instances do not leak state across boundaries.
- A5 Availability: compiler, runtime, servers, parsers, and sandboxes resist CPU, memory, stack, and descriptor exhaustion.
- A6 Artifact and ABI integrity: emitted C/Cranelift/Wasm/JS, cache contents, and IBSL v1 slab layouts match the documented ABI and ownership rules.
- A7 Local user data and host resources: files, sockets, processes, clipboard, and native libraries are reached only through declared capabilities and configured sandbox policy.

## Wanted

- W1 Memory-safety defects in the compiler, runtime, Wasm/Cranelift/C11 backends, or bridges reachable from source or network input. Where: S1, S2, S3, S4, S5, S7. Why: memory safety is the central language guarantee.
- W2 Effect or capability escapes: pure code performing I/O, process, mutation, scheduling, or randomness, or an undeclared capability reaching a foreign boundary. Where: S1, S2, S3, S5, S6, S8. Why: capabilities are the isolation model.
- W3 Fiber-local isolation violations or unsound `TKY-TYPE-007` acceptance across fiber or parallel boundaries. Where: S1, S3, S7. Why: shared mutable state must not cross fibers without synchronization.
- W4 Proof, contract, or optimization unsoundness: unproven release contracts accepted, unsound PGO check elimination, or release builds accepting `todo`. Where: S1, S2, S3, S4. Why: `--release` relies on fail-closed proof gates.
- W5 Foreign-boundary memory or ownership defects: IBSL v1 header/length violations, Perceus RC or COW violations, JNI/C/Swift/Kotlin/Go ownership errors, or unchecked FFI parameters. Where: S3, S5, S8. Why: FFI is where the zero-`unsafe` language boundary meets manual ABIs.
- W6 Network, TLS, identity, and web defects: certificate validation bypass, hostname or redirect confusion, header injection, SSRF, request smuggling, HTTP/2 resource abuse, JWT algorithm/key confusion, CSRF/host allowlist bypass, or XSS in generated docs. Where: S6, S9, S11. Why: these surfaces face P1 directly.
- W7 Resource exhaustion or algorithmic complexity attacks: catastrophic regex work, decompression bombs, deep parse recursion, unbounded allocations, parser panics, or missing request/body/fuel limits. Where: S2, S3, S4, S6, S7, S8. Why: unauthenticated input must not starve the host.
- W8 Sandbox or plugin escape: Wasm import bypass, missing memory/table/fuel limits in plugins or runners, microVM guest escaping its allowed files/processes/network, or sandbox timeout bypass. Where: S4, S8. Why: guest code is untrusted.
- W9 Build and supply-chain integrity defects: `tkyx` frontmatter dependency/link injection, cache poisoning or non-atomic cache writes, unpinned CI actions or tool revisions, or an editor/docs generator executing unintended commands. Where: S1, S2, S10, S11, S12. Why: build-time execution crosses into developer and CI hosts.

## Not wanted

- N1 Missing hardening headers, TLS termination, or authentication on the loopback-only test servers (`127.0.0.1`).
  Reason: test helpers bind loopback only and are not an internet-facing deployment. Source: `crates/tky-tls-bridge/src/server.rs` `start_loopback_server`, `std/http_tls/loopback_bridge.tky`.
- N2 Findings in generated oracle tests, test fixtures, or example demos that do not change a shipped compiler, runtime, bridge, or stdlib path.
  Reason: generated tests and demos are not production runtime; tests are VM-free and separated from VM QA. Source: `docs/DECISIONS.md` Operational Test Separation, `AGENTS.md` Development workflow.
- N3 A finding that only appears after the operator explicitly supplies permissive configuration or disables a gate, such as custom `ca_cert_pem` roots, `--accept-symlinks`, or non-default HTTP client redirect or body limits.
  Reason: P4 and P5 are trusted for explicit configuration; a documented operator opt-in is accepted risk unless it violates a default path. Source: `crates/tky-tls-bridge/src/tls_roots.rs` `build_root_store`, `std/http_tls/security.tky` `validateHttpClientConfig`.

## Validation

- V1 A finding names the principal, one listed surface, the exact file and symbol, and the input, request, or configuration that reaches the defect.
- V2 Memory-safety findings show the input bytes, lengths, or indices that reach the unchecked access and the bound or ownership check expected on that path.
- V3 Effect or fiber-safety findings show the declaration and the call chain that performs the effect or crosses the fiber boundary without the required capability.
- V4 Proof or optimization findings show the contract, call site, proof result, and the `--release` or `optimizeMirWithProofs` path that accepts unproven code; include the missing obligation and why the solver accepts it.
- V5 Resource-exhaustion findings show one untrusted input and measured or provable superlinear work, unbounded allocation, or a crossed default limit; local operator-chosen limits do not count.
- V6 Bridge and sandbox findings show the ABI bytes, IBSL v1 offsets, capability declaration, or import/fuel/memory limit that is violated, with the exact host or guest symbol.
- V7 Network and web findings include the request path, headers, authentication configuration, and verification flag; a default-path defect with a reproducer outranks a non-default configuration.
- V8 Reproduce with the repository's VM-free harness where possible (`vp run ci`, `tky test`, co-located `*_test.tky` or `*.fsl`); reserve `vp run test:e2e:vm` for isolated-VM QA.

## Surfaces

### S1 Compiler frontend, CLI, checker, and developer tools

- paths: `cmd/**`, `compiler/app_cli/**`, `compiler/bench/**`, `compiler/check_lint/**`, `compiler/coverage/**`, `compiler/diag/**`, `compiler/docgen/**`, `compiler/explain/**`, `compiler/fmt/**`, `compiler/ide/**`, `compiler/json/**`, `compiler/lsp/**`, `compiler/mutate/**`, `compiler/pkg/**`, `compiler/syntax/**`, `compiler/tailwind/**`, `compiler/tkyi/**`, `compiler/tkyx/**`, `compiler/types/**`, `compiler/ui_plan/**`, `compiler/work_tools/**`
- reached by: P2, P3, P4
- input: source and manifest text, `.tkyx` scripts, CLI arguments, environment, LSP/editor requests, and workspace layouts.
- invariants:
  - I1 Missing capabilities are rejected in any effect row with `TKY-EFF-002`. Enforced: `compiler/types/checker.tky` `checkCapSubsetAt`.
  - I2 `@fiber_local` values cannot cross fork, race, zip, all, or parallel boundaries (`TKY-TYPE-007`). Enforced: `compiler/types/fiber_safety.tky` `checkFiberSpawnArg`.
  - I3 A `no-unsafe-api` suppression needs a non-empty reason. Enforced: `compiler/check_lint/check_lint.tky` `checkLint002Line`.
  - I4 `.tkyx` frontmatter accepts only declared directives and rejects `is_main false`. Enforced: `compiler/tkyx/frontmatter.tky` `parseScriptSource`.
- sinks: process spawn, file reads/writes, stdio/LSP JSON, generated C/Wasm/HTML, dependency resolution, and linked libraries.

### S2 Build driver, proof engine, MIR optimizer, and build cache

- paths: `compiler/cli_driver/**`, `compiler/prove/**`, `compiler/mir/**`, `compiler/simd_opt/**`, `compiler/cache/**`, `compiler/cache_native/**`, `compiler/fsl_target/**`, `specs/**`
- reached by: P2, P4
- input: checked workspaces, contracts, refinement predicates, `.fsl`/`.tla` models, build flags, and cache files or manifests.
- invariants:
  - I1 Release builds reject every failed contract with `TKY-PROVE-001` before code emission. Enforced: `compiler/cli_driver/build_exec.tky` `enforceReleaseContractsGate`, `compiler/prove/contracts.tky` `verifyContracts`.
  - I2 PGO removes checks only for proved facts and preserves the safe check when a fact is unproven, unknown, aliased, or over budget. Enforced: `compiler/mir/pgo.tky` `optimizeMirWithProofs`.
  - I3 A release build rejects any remaining `todo` with `TKY-TODO-001`, and cache writes are atomic. Enforced: `compiler/cli_driver/build_exec.tky` `enforceTodoEntries`, `compiler/cache/cache.tky` `atomicRename`.
- sinks: generated source and objects, Wasm output, cache writes and renames, `fslc` and `wasm-opt` execution, and synced `*.fsl` files.

### S3 Native code generation and runtime

- paths: `compiler/codegen_c/**`, `compiler/codegen_cranelift/**`, `crates/tky-runtime/**`, `crates/tky-cranelift-bridge/**`
- reached by: P1, P3, P5
- input: lowered MIR with proof metadata, program arguments, foreign call data, runtime counters, and bytes passed to compiled programs.
- invariants:
  - I1 Immutable `Array`, `Map`, and `Set` values reuse storage only when Perceus RC is exactly one. Enforced: `crates/tky-runtime/csrc/tky_rt.c` `tky_array_push`, `tky_imap_set`, `tky_set_add`.
  - I2 Out-of-bounds, overflow, zero-divisor, and SIMD byte-range failures trap instead of writing unsafe memory. Enforced: `crates/tky-runtime/csrc/tky_rt.c` `tky_bounds_trap`, `crates/tky-runtime/csrc/tky_rt.h` `tky_simd_check_bounds`.
  - I3 Fiber stacks have a `PROT_NONE` guard page and a fuel budget. Enforced: `crates/tky-runtime/csrc/tky_rt.c` `tky_fiber_stack_alloc`.
  - I4 C11, Cranelift, and Wasm backends agree on trap, COW, and SIMD semantics. Enforced: `compiler/mir/backend_differential_test.tky`, `crates/tky-runtime/tests/collections_cow.rs`.
- sinks: raw pointer and SIMD memory operations, heap allocation, `mmap`/`mprotect`, pthreads/fiber context switches, `abort`/`exit`, and syscalls emitted by generated code.

### S4 WebAssembly code generation, plugins, and isolated runners

- paths: `compiler/codegen_wasm/**`, `compiler/wasm_cm/**`, `compiler/wasm_release/**`, `compiler/wasm_runner/**`, `compiler/wasm_runner_host/**`, `compiler/wasm_runner_native/**`, `compiler/check_plugin/**`, `crates/tky-wasmtime-bridge/**`, `std/wasm/**`
- reached by: P1, P2, P5
- input: Wasm module bytes, JSPI and wasm-cm host frames, plugin source and imports, emitted JS/WIT, and runner arguments.
- invariants:
  - I1 Check plugins are zero-I/O: WASI and ambient `fs`/`proc`/`http` imports and non-allowlisted `tky_host` imports are rejected. Enforced: `compiler/check_plugin/wasm_sandbox.tky` `validateWasmSandbox`, `crates/tky-wasmtime-bridge/src/plugin_sandbox.rs` `validate_plugin_imports`.
  - I2 A plugin store caps memory, tables, instances, and memories, and consumes fuel. Enforced: `crates/tky-wasmtime-bridge/src/plugin_sandbox.rs` `PluginHostState::new`, `crates/tky-wasmtime-bridge/src/engine.rs` `build_engine`.
  - I3 Core runner async execution enforces a memory limit and fuel-yield interval. Enforced: `crates/tky-wasmtime-bridge/src/core_runner.rs` `CoreHostState::with_max_memory_bytes`, `run_core_module_async_with_memory_limit`.
- sinks: Wasmtime instance execution, host imports and JS callbacks, `wasm-opt` subprocess, and emitted JS wrapper code.

### S5 Foreign ABI bridges, database FFI, and UI/native libraries

- paths: `bridges/**`, `compiler/foreign_emit/**`, `compiler/foreign_go/**`, `compiler/db_cli/**`, `crates/tky-sqlite-bridge/**`, `crates/tky-clipboard-bridge/**`, `crates/tky-ui-layout-bridge/**`, `crates/tky-ibex-bridge/**`, `std/go_bridge/**`, `std/sql/**`, `std/sql_sqlite/**`, `std/clipboard/**`
- reached by: P1, P3, P5
- input: foreign call arguments, IBSL slab buffers, C structs and strings, SQL text and bound parameters, wrapper snapshots, and database migration files.
- invariants:
  - I1 Foreign declarations require at least one capability and reject `Test` and handler tables across the boundary. Enforced: `compiler/types/checker.tky` `validateForeignRequiresCap`, `validateForeignNoTestCap`.
  - I2 IBSL v1 slabs keep the 64-byte header offsets and bounds-checked `get`/`getOr` accessors. Enforced: `crates/tky-runtime/csrc/tky_rt.h` `TkySlab`, `tky_slab_get_or`.
  - I3 SQLite execution binds parameters through the driver instead of interpolating values into SQL. Enforced: `crates/tky-sqlite-bridge/src/lib.rs` `exec_inner`, `query_inner`.
- sinks: C ABI, JNI, Swift/Kotlin/Go bridge calls, SQLite calls, clipboard access, layout engine calls, dynamic native libraries, and database files.

### S6 Network, TLS, identity, and web server stack

- paths: `crates/tky-tls-bridge/**`, `std/http_tls/**`, `std/http_server/**`, `std/cred/**`, `std/crypto/**`, `std/random/**`, `std/dns/**`, `std/ip/**`, `std/resilience/**`, `std/mcp/**`, `std/lsp/**`, `std/jsonrpc/**`, `std/rpc/**`, `std/cloudflare/**`, `std/ai/**`, `std/ai_openai/**`, `compiler/cf_deploy/**`
- reached by: P1, P3, P4, P5
- input: HTTP requests and responses, WebSocket frames, TLS handshakes and certificates, DNS packets, JWTs/JWKs, headers, URLs, RPC/MCP/LSP messages, Cloudflare env/bindings, and AI JSON.
- invariants:
  - I1 HTTPS requests allow only valid schemes, reject CR/LF/NUL headers, strip sensitive headers on cross-origin redirects, and bound redirects and response bodies. Enforced: `crates/tky-tls-bridge/src/security.rs` `ValidatedUrl::parse`, `strip_sensitive_headers_on_cross_origin`, `validate_header_map`, `std/http_tls/security.tky` `validateHttpClientConfig`.
  - I2 TLS roots come only from explicit CA PEM, configured cert files/dirs, platform anchors, or bundled roots, and an empty root set is an error. Enforced: `crates/tky-tls-bridge/src/tls_roots.rs` `build_root_store`.
  - I3 JWT verification checks the algorithm-key match, signature, and clock claims through an explicit clock capability. Enforced: `std/cred/jwt.tky` `verifyJwtWithClock`, `std/http_server/jwt.tky` `jwtVerify`.
  - I4 HTTP/2 hardening bounds streams, resets, continuations, header size/count, dynamic table, and decoded bytes; body limits reject oversized payloads with 413. Enforced: `std/http_server/http2_guard.tky` `defaultHttp2HardeningConfig`, `std/http_server/middleware_security.tky` `bodyLimitMiddleware`.
  - I5 Per-request Cloudflare environments are scoped and secrets require the secret capability. Enforced: `std/cloudflare/env.tky` `withPerRequestEnv`.
- sinks: TCP and TLS sockets, HTTP client/server IO, DNS queries, OS/platform root loading, JWT verification, keychain and secret reads, Cloudflare bindings, and loopback proxy/server sockets.

### S7 Standard library parsers, codecs, data structures, and utilities

- paths: `std/array/**`, `std/archive/**`, `std/binary/**`, `std/bytes/**`, `std/cache/**`, `std/cli/**`, `std/compress/**`, `std/config/**`, `std/core/**`, `std/csv/**`, `std/datetime/**`, `std/deque/**`, `std/duration/**`, `std/encoding/**`, `std/expect/**`, `std/float/**`, `std/glob/**`, `std/graph/**`, `std/heap/**`, `std/i18n/**`, `std/json/**`, `std/log/**`, `std/markdown/**`, `std/math/**`, `std/metrics/**`, `std/mime/**`, `std/mut/**`, `std/nullable/**`, `std/nullish/**`, `std/num/**`, `std/num_core/**`, `std/option/**`, `std/oracle/**`, `std/otel/**`, `std/parallelism/**`, `std/parser/**`, `std/pbt/**`, `std/pool/**`, `std/proto/**`, `std/pubsub/**`, `std/quote/**`, `std/regex/**`, `std/result/**`, `std/schema/**`, `std/semver/**`, `std/simd/**`, `std/stream/**`, `std/term/**`, `std/toml/**`, `std/unicode/**`, `std/url/**`, `std/uuid/**`, `std/varint/**`, `std/xml/**`, `std/yaml/**`
- reached by: P1, P2, P5
- input: encoded bytes, source text, patterns, schemas, numeric strings, compressed streams, structured documents, and incremental stream records.
- invariants:
  - I1 Regex compile and search stay within explicit instruction, work, cell, and depth limits and clamp caller values to default ceilings. Enforced: `std/regex/regex.tky` `compileWithLimits`, `defaultCompileLimits`.
  - I2 Decompression enforces an explicit output byte limit and returns a typed error instead of growing without bound. Enforced: `std/compress/deflate.tky` `deflateDecompressWithLimit`, `defaultMaxDecompressBytes`.
  - I3 JSON parsing returns `Result` and rejects malformed input instead of trapping or silently truncating. Enforced: `std/json/json.tky` `parse`.
- sinks: allocations, UTF-8 and byte slicing, recursive descent, decompression output, stream adapters, and generated text.

### S8 Sandbox, platform, filesystem, and process capabilities

- paths: `std/sandbox/**`, `std/sandbox_vm/**`, `std/sandbox_local/**`, `std/sandbox_guest_driver/**`, `std/platform/**`, `std/platform_native/**`, `std/platform_wasm/**`, `std/posix/**`, `std/fs_walk/**`, `crates/tky-unkernel-bridge/**`
- reached by: P1, P3, P4, P5
- input: guest commands, argv, env, stdin, terminal input, snapshot paths, filesystem paths, and platform syscall requests.
- invariants:
  - I1 Guest command, file, snapshot, and terminal operations require the `GuestEnv` capability and are provided by scoped layers. Enforced: `std/sandbox/sandbox.tky` `GuestEnv`, `std/sandbox_local/sandbox_local.tky` `LocalSandboxLayer`, `std/sandbox_vm/sandbox_vm.tky` `SandboxVmLayer`.
  - I2 MicroVM execution uses registered VM handles and a bounded timeout. Enforced: `crates/tky-unkernel-bridge/src/lib.rs` `vm_exec_impl`, `get_vm`.
  - I3 The guest driver caps JSON depth at 32 and a protocol line at 64 MiB. Enforced: `std/sandbox_guest_driver/guest_sys.c` `GUEST_MAX_JSON_DEPTH`, `GUEST_MAX_LINE_BYTES`.
- sinks: process spawn, VM boot and snapshot, filesystem read/write, symlink resolution, PTY/socket IO, and host syscalls.

### S9 UI, rendering, and editor host integration

- paths: `std/ui/**`, `std/ui_base/**`, `std/ui_desktop/**`, `std/ui_media/**`, `std/ui_mobile/**`, `std/ui_test/**`, `std/ui_tui/**`, `std/ui_web/**`, `std/vscode/**`
- reached by: P1, P2, P3
- input: Markdown and HTML text, URLs, image and font data, UI events, editor documents, and command payloads.
- invariants:
  - I1 Markdown rendering escapes raw HTML and sanitizes link URLs with a strict scheme and path allowlist. Enforced: `std/ui/markdown.tky` `escapeMarkdownHtml`, `sanitizeMarkdownUrl`, `markdownHtml`.
  - I2 Editor commands spawn only fixed build targets through an argv array and route work through explicit Effect layers. Enforced: `editors/vscode/extension.mjs` `createProcessRunnerLayer`, `std/vscode/host_bridge.mjs` `composeVscodeHostLayer`.
- sinks: HTML and DOM output, asset URL loading, child process spawn, editor workspace/file access, and LSP transport.

### S10 Build tooling, CI, packaging, and repository configuration

- paths: `.github/**`, `.ael/**`, `.agents/**`, `scripts/**`, `tools/**`, `*.nix`, `*.json`, `*.toml`, `*.yaml`, `*.ts`, `*.lock`, `tky.mod`, `.gitignore`, `**/.gitignore`
- reached by: P2, P3, P4, P5
- input: pull-request patches, workflow definitions, lockfiles, build manifests, `.tkyx` scripts, repository tools, and toolchain configuration.
- invariants:
  - I1 CI workflows declare read-only contents permission and pin action/tool revisions. Enforced: `.github/workflows/ci.yml` `permissions`, `.github/workflows/actions.lock`.
  - I2 AEL freshness and compatibility docs are checked by the repository task graph. Enforced: `vite.config.ts` `aelCheckScript`, `check:ael`.
- sinks: shell command execution, CI runner environment, toolchain downloads, cache writes, and generated compatibility files.

### S11 Documentation, policy, and static docs site

- paths: `docs/**`, `docs-site/**`, `*.md`, `.security-audit/**`
- reached by: P2, P4
- input: Markdown, FSL SVGs, package README and API documentation, search metadata, threat-model and audit-context text.
- invariants:
  - I1 Generated docs render Markdown through the XSS-safe renderer and verify CSP and header evidence. Enforced: `std/ui/markdown.tky` `markdownHtml`, `docs-site/verify_docs_site.mjs` `check`.
  - I2 Search island builds copy only built search assets and enforce the gzip size budget. Enforced: `docs-site/build_islands.mjs` `assert.ok`.
- sinks: static HTML/SVG output, search Wasm/JS assets, headers and redirects files, and published site content.

### S12 Runnable examples and demos

- paths: `examples/**`
- reached by: P2, P3, P4
- input: example sources, manifests, demo data, foreign bridge samples, and target-specific project layouts.
- invariants:
  - I1 Example programs are checked through the same type/effect system and capability rules as other source. Enforced: `compiler/types/checker.tky` `checkCapSubsetAt`.
- sinks: the same runtime, network, and foreign-bridge sinks as shipped code when an example is built and run locally.

## Global invariants

- G1 Every capability-bearing operation is declared in the function effect row; missing capabilities fail with `TKY-EFF-002`, and built-in capabilities cannot be redefined as layers. Enforced: `compiler/types/checker.tky` `checkCapSubsetAt`.
- G2 `@fiber_local` state cannot cross a fiber or parallel boundary; violations fail with `TKY-TYPE-007`. Enforced: `compiler/types/fiber_safety.tky` `checkFiberSpawnArg`.
- G3 `--release` fails closed on unproven `requires`/`ensures`/`where` (`TKY-PROVE-001`), on `todo` (`TKY-TODO-001`), and PGO elides checks only for proved facts. Enforced: `compiler/cli_driver/build_exec.tky` `enforceReleaseContractsGate`, `compiler/prove/contracts.tky` `verifyContracts`, `compiler/mir/pgo.tky` `optimizeMirWithProofs`.
- G4 IBSL v1 slabs keep the 64-byte header and magic/version layout, and foreign declarations require capabilities with no handler tables. Enforced: `crates/tky-runtime/csrc/tky_rt.h` `TkySlab`, `compiler/types/checker.tky` `validateForeignRequiresCap`.
- G5 TLS clients validate roots and schemes, strip sensitive headers on cross-origin redirects, and OS entropy requires `PlatformRandom`. Enforced: `crates/tky-tls-bridge/src/tls_roots.rs` `build_root_store`, `std/http_tls/security.tky` `validateHttpClientConfig`, `std/crypto/csprng.tky` `osRandomBytes`.
- G6 Wasm plugins and runners enforce import allowlists, memory/table limits, and fuel; microVM guests require `GuestEnv` and bounded timeouts. Enforced: `crates/tky-wasmtime-bridge/src/plugin_sandbox.rs` `validate_plugin_imports`, `crates/tky-wasmtime-bridge/src/core_runner.rs` `run_core_module_async_with_memory_limit`, `crates/tky-unkernel-bridge/src/lib.rs` `vm_exec_impl`.
- G7 Untrusted input is bounded: regex has compile/search budgets, HTTP/2 has hardening limits, decompression has output limits, and runtime arithmetic/length checks trap before overflow. Enforced: `std/regex/regex.tky` `compileWithLimits`, `std/http_server/http2_guard.tky` `defaultHttp2HardeningConfig`, `std/compress/deflate.tky` `deflateDecompressWithLimit`.
- G8 Immutable collections use Perceus `rc == 1` copy-on-write and unchecked APIs require a reasoned suppression. Enforced: `crates/tky-runtime/csrc/tky_rt.c` `tky_array_push`, `compiler/check_lint/check_lint.tky` `checkLint002Line`.
