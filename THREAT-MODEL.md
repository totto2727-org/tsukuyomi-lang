# Threat model: Tsukuyomi

<!-- threat-model-format: 1 -->

## System

Tsukuyomi (`tky`) is a self-hosted statically typed language toolchain: compiler, type and effect checker, contract prover, FSL integration, native and Wasm backends, standard library, runtime crates, and foreign ABI bridges. It runs as the `tky`, `tkyx`, `tky_wasm`, and Wasm runner CLIs, and as embedded Wasm/native libraries under an application host. Operators are local developers, CI jobs (including pull-request jobs), and application integrators who choose layers, capabilities, roots, and sandbox limits. Examples, demos, tests, fixtures, docs, docs-site, editors, and repository tooling support development and do not ship as the production runtime.

## Principals

- P1 Remote network peer: controls HTTP/1.1 and HTTP/2 requests, WebSocket frames, TLS handshake data, JWT/JWK inputs, MCP/LSP/JSON-RPC messages, and AI API responses. Trusted for: nothing.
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
- A6 Artifact and ABI integrity: emitted C/Wasm/JS, cache contents, and IBSL v1 slab layouts match the documented ABI and ownership rules.
- A7 Local user data and host resources: files, sockets, processes, clipboard, and native libraries are reached only through declared capabilities and configured sandbox policy.

## Wanted

- W1 Memory-safety defects in the compiler, runtime, Wasm/C11 backends, or bridges reachable from source or network input. Where: S1, S2, S3, S4, S5, S7. Why: memory safety is the central language guarantee.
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
  Reason: test helpers bind loopback only and are not an internet-facing deployment. Source: `toolchain/crates/tky-tls-bridge/src/server.rs` `start_loopback_server`, `toolchain/std/http_native/loopback_bridge.tky`.
- N2 Findings in generated oracle tests, test fixtures, or example demos that do not change a shipped compiler, runtime, bridge, or stdlib path.
  Reason: generated tests and demos are not production runtime; tests are VM-free and separated from VM QA. Source: `docs/DECISIONS.md` Operational Test Separation, `AGENTS.md` Development workflow.
- N3 A finding that only appears after the operator explicitly supplies permissive configuration or disables a gate, such as custom `ca_cert_pem` roots, `--accept-symlinks`, or non-default HTTP client redirect or body limits.
  Reason: P4 and P5 are trusted for explicit configuration; a documented operator opt-in is accepted risk unless it violates a default path. Source: `toolchain/crates/tky-tls-bridge/src/tls_roots.rs` `build_root_store`, `toolchain/std/http_native/security.tky` `validateHttpClientConfig`.

## Validation

- V1 A finding names the principal, one listed surface, the exact file and symbol, and the input, request, or configuration that reaches the defect.
- V2 Memory-safety findings show the input bytes, lengths, or indices that reach the unchecked access and the bound or ownership check expected on that path.
- V3 Effect or fiber-safety findings show the declaration and the call chain that performs the effect or crosses the fiber boundary without the required capability.
- V4 Proof or optimization findings show the contract, call site, proof result, and the `--release` or `optimizeMirWithProofs` path that accepts unproven code; include the missing obligation and why the solver accepts it.
- V5 Resource-exhaustion findings show one untrusted input and measured or provable superlinear work, unbounded allocation, or a crossed default limit; local operator-chosen limits do not count.
- V6 Bridge and sandbox findings show the ABI bytes, IBSL v1 offsets, capability declaration, or import/fuel/memory limit that is violated, with the exact host or guest symbol.
- V7 Network and web findings include the request path, headers, authentication configuration, and verification flag; a default-path defect with a reproducer outranks a non-default configuration.
- V8 Reproduce with the repository's VM-free harness where possible (`nix run .#ci`, `tky test`, co-located `*_test.tky` or `*.fsl`); reserve `nix run .#test-e2e-vm` for isolated-VM QA.

## Surfaces

### S1 Compiler frontend, CLI, checker, and developer tools

- paths: `toolchain/cmd/**`, `toolchain/compiler/app_cli/**`, `toolchain/compiler/bench/**`, `toolchain/compiler/check_lint/**`, `toolchain/compiler/coverage/**`, `toolchain/compiler/diag/**`, `toolchain/compiler/docgen/**`, `toolchain/compiler/explain/**`, `toolchain/compiler/fmt/**`, `toolchain/compiler/ide/**`, `toolchain/compiler/json/**`, `toolchain/compiler/lsp/**`, `toolchain/compiler/mutate/**`, `toolchain/compiler/pkg/**`, `toolchain/compiler/syntax/**`, `toolchain/compiler/tailwind/**`, `toolchain/compiler/tkyi/**`, `toolchain/compiler/tkyx/**`, `toolchain/compiler/types/**`, `toolchain/compiler/ui_plan/**`, `toolchain/compiler/work_tools/**`
- reached by: P2, P3, P4
- input: source and manifest text, `.tkyx` scripts, CLI arguments, environment, LSP/editor requests, and workspace layouts.
- invariants:
  - I1 Missing capabilities are rejected in any effect row with `TKY-EFF-002`. Enforced: `toolchain/compiler/types/checker.tky` `checkCapSubsetAt`.
  - I2 `@fiber_local` values cannot cross fork, race, zip, all, or parallel boundaries (`TKY-TYPE-007`). Enforced: `toolchain/compiler/types/fiber_safety.tky` `checkFiberSpawnArg`.
  - I3 A `no-unsafe-api` suppression needs a non-empty reason. Enforced: `toolchain/compiler/check_lint/check_lint.tky` `checkLint002Line`.
  - I4 `.tkyx` frontmatter accepts only declared directives and rejects `is_main false`. Enforced: `toolchain/compiler/tkyx/frontmatter.tky` `parseScriptSource`.
- sinks: process spawn, file reads/writes, stdio/LSP JSON, generated C/Wasm/HTML, dependency resolution, and linked libraries.

### S2 Build driver, proof engine, MIR optimizer, and build cache

- paths: `toolchain/compiler/cli_driver/**`, `toolchain/compiler/prove/**`, `toolchain/compiler/mir/**`, `toolchain/compiler/simd_opt/**`, `toolchain/compiler/cache/**`, `toolchain/compiler/cache_native/**`, `toolchain/compiler/fsl_target/**`, `toolchain/specs/**`
- reached by: P2, P4
- input: checked workspaces, contracts, refinement predicates, `.fsl`/`.tla` models, build flags, and cache files or manifests.
- invariants:
  - I1 Release builds reject every failed contract with `TKY-PROVE-001` before code emission. Enforced: `toolchain/compiler/cli_driver/build_exec.tky` `enforceReleaseContractsGate`, `toolchain/compiler/prove/contracts.tky` `verifyContracts`.
  - I2 PGO removes checks only for proved facts and preserves the safe check when a fact is unproven, unknown, aliased, or over budget. Enforced: `toolchain/compiler/mir/pgo.tky` `optimizeMirWithProofs`.
  - I3 A release build rejects any remaining `todo` with `TKY-TODO-001`, and cache writes are atomic. Enforced: `toolchain/compiler/cli_driver/build_exec.tky` `enforceTodoEntries`, `toolchain/compiler/cache/cache.tky` `atomicRename`.
- sinks: generated source and objects, Wasm output, cache writes and renames, `fslc` and `wasm-opt` execution, and synced `*.fsl` files.

### S3 Native code generation and runtime

- paths: `toolchain/compiler/codegen_c/**`, `toolchain/crates/tky-runtime/**`
- reached by: P1, P3, P5
- input: lowered MIR with proof metadata, program arguments, foreign call data, runtime counters, and bytes passed to compiled programs.
- invariants:
  - I1 Immutable `Array`, `Map`, and `Set` values reuse storage only when Perceus RC is exactly one. Enforced: `toolchain/crates/tky-runtime/zig/collections.zig` `tky_array_push`, `tky_imap_set`, `tky_set_add`.
  - I2 Out-of-bounds, overflow, zero-divisor, and SIMD byte-range failures trap instead of writing unsafe memory. Enforced: `toolchain/crates/tky-runtime/zig/rc.zig` `tky_bounds_trap`, `toolchain/crates/tky-runtime/csrc/tky_rt.h` `tky_simd_check_bounds`.
  - I3 Fiber stacks have a `PROT_NONE` guard page and a fuel budget. Enforced: `toolchain/crates/tky-runtime/zig/fiber.zig` `tky_fiber_stack_alloc`.
  - I4 C11 and Wasm backends agree on trap, COW, and SIMD semantics. Enforced: `toolchain/compiler/mir/backend_differential_e2e_test.tky`, `toolchain/crates/tky-runtime/zig/tests_runtime.zig`.
- sinks: raw pointer and SIMD memory operations, heap allocation, `mmap`/`mprotect`, pthreads/fiber context switches, `abort`/`exit`, and syscalls emitted by generated code.

### S4 WebAssembly code generation, plugins, and isolated runners

- paths: `toolchain/compiler/codegen_wasm/**`, `toolchain/compiler/wasm_cm/**`, `toolchain/compiler/wasm_release/**`, `toolchain/compiler/wasm_runner/**`, `toolchain/compiler/wasm_runner_host/**`, `toolchain/compiler/wasm_runner_native/**`, `toolchain/compiler/check_plugin/**`, `toolchain/crates/tky-wasmtime-bridge/**`, `toolchain/std/wasm/**`
- reached by: P1, P2, P5
- input: Wasm module bytes, JSPI and wasm-cm host frames, plugin source and imports, emitted JS/WIT, and runner arguments.
- invariants:
  - I1 Check plugins are zero-I/O: WASI and ambient `fs`/`proc`/`http` imports and non-allowlisted `tky_host` imports are rejected. Enforced: `toolchain/compiler/check_plugin/wasm_sandbox.tky` `validateWasmSandbox`, `toolchain/crates/tky-wasmtime-bridge/src/plugin_sandbox.rs` `validate_plugin_imports`.
  - I2 A plugin store caps memory, tables, instances, and memories, and consumes fuel. Enforced: `toolchain/crates/tky-wasmtime-bridge/src/plugin_sandbox.rs` `PluginHostState::new`, `toolchain/crates/tky-wasmtime-bridge/src/engine.rs` `build_engine`.
  - I3 Check plugins reporting live allocations fail with an allocation leak. Enforced by `run_plugin_instance` in `toolchain/crates/tky-wasmtime-bridge/src/plugin_sandbox.rs`.
- sinks: Wasmtime instance execution, host imports and JS callbacks, `wasm-opt` subprocess, and emitted JS wrapper code.

### S5 Foreign ABI bridges, database FFI, and UI/native libraries

- paths: `toolchain/bridges/**`, `toolchain/compiler/foreign_emit/**`, `toolchain/compiler/foreign_go/**`, `toolchain/compiler/db_cli/**`, `toolchain/crates/tky-compress-bridge/**`, `toolchain/crates/tky-sqlite-bridge/**`, `toolchain/crates/tky-clipboard-bridge/**`, `toolchain/crates/tky-ui-layout-bridge/**`, `toolchain/crates/tky-ibex-bridge/**`, `toolchain/std/go_bridge/**`, `toolchain/std/sql/**`, `toolchain/std/sql_sqlite/**`, `toolchain/std/clipboard/**`
- reached by: P1, P3, P5
- input: foreign call arguments, IBSL slab buffers, C structs and strings, SQL text and bound parameters, wrapper snapshots, and database migration files.
- invariants:
  - I1 Foreign declarations require at least one capability and reject `Test` and handler tables across the boundary. Enforced: `toolchain/compiler/types/checker.tky` `validateForeignRequiresCap`, `validateForeignNoTestCap`.
  - I2 IBSL v1 slabs keep the 64-byte header offsets and bounds-checked `get`/`getOr` accessors. Enforced: `toolchain/crates/tky-runtime/csrc/tky_rt.h` `TkySlab`, `tky_slab_get_or`.
  - I3 SQLite execution binds parameters through the driver instead of interpolating values into SQL. Enforced: `toolchain/crates/tky-sqlite-bridge/src/lib.rs` `exec_inner`, `query_inner`.
- sinks: C ABI, JNI, Swift/Kotlin/Go bridge calls, SQLite calls, clipboard access, layout engine calls, dynamic native libraries, and database files.

### S6 Network, TLS, identity, and web server stack

- paths: `toolchain/crates/tky-tls-bridge/**`, `toolchain/std/http_native/**`, `toolchain/std/http/**`, `toolchain/std/cred/**`, `toolchain/std/crypto/**`, `toolchain/std/random/**`, `toolchain/std/ip/**`, `toolchain/std/resilience/**`, `toolchain/std/mcp/**`, `toolchain/std/lsp/**`, `toolchain/std/jsonrpc/**`, `toolchain/std/rpc/**`, `toolchain/std/cloudflare/**`, `toolchain/std/ai/**`, `toolchain/std/ai_openai/**`, `toolchain/compiler/cf_deploy/**`
- reached by: P1, P3, P4, P5
- input: HTTP requests and responses, WebSocket frames, TLS handshakes and certificates, JWTs/JWKs, headers, URLs, RPC/MCP/LSP messages, Cloudflare env/bindings, and AI JSON.
- invariants:
  - I1 HTTPS requests allow only valid schemes, reject CR/LF/NUL headers, strip sensitive headers on cross-origin redirects, and bound redirects and response bodies. Enforced: `toolchain/crates/tky-tls-bridge/src/security.rs` `ValidatedUrl::parse`, `strip_sensitive_headers_on_cross_origin`, `validate_header_map`, `toolchain/std/http_native/security.tky` `validateHttpClientConfig`.
  - I2 TLS roots come only from explicit CA PEM, configured cert files/dirs, platform anchors, or bundled roots, and an empty root set is an error. Enforced: `toolchain/crates/tky-tls-bridge/src/tls_roots.rs` `build_root_store`.
  - I3 JWT verification checks the algorithm-key match, signature, and clock claims through an explicit clock capability. Enforced: `toolchain/std/cred/jwt.tky` `verifyJwtWithClock`, `toolchain/std/http/jwt.tky` `jwtVerify`.
  - I4 HTTP/2 hardening bounds streams, resets, continuations, header size/count, dynamic table, and decoded bytes; body limits reject oversized payloads with 413. Enforced: `toolchain/std/http/http2_guard.tky` `defaultHttp2HardeningConfig`, `toolchain/std/http/middleware_security.tky` `bodyLimitMiddleware`.
  - I5 Per-request Cloudflare environments are scoped and secrets require the secret capability. Enforced: `toolchain/std/cloudflare/env.tky` `withPerRequestEnv`.
- sinks: TCP and TLS sockets, HTTP client/server IO, OS/platform root loading, JWT verification, keychain and secret reads, Cloudflare bindings, and loopback proxy/server sockets.

### S7 Standard library parsers, codecs, data structures, and utilities

- paths: `toolchain/std/array/**`, `toolchain/std/archive/**`, `toolchain/std/binary/**`, `toolchain/std/bytes/**`, `toolchain/std/cache/**`, `toolchain/std/cli/**`, `toolchain/std/compress/**`, `toolchain/std/config/**`, `toolchain/std/core/**`, `toolchain/std/csv/**`, `toolchain/std/datetime/**`, `toolchain/std/deque/**`, `toolchain/std/duration/**`, `toolchain/std/encoding/**`, `toolchain/std/expect/**`, `toolchain/std/float/**`, `toolchain/std/glob/**`, `toolchain/std/graph/**`, `toolchain/std/heap/**`, `toolchain/std/i18n/**`, `toolchain/std/json/**`, `toolchain/std/log/**`, `toolchain/std/markdown/**`, `toolchain/std/math/**`, `toolchain/std/metrics/**`, `toolchain/std/mime/**`, `toolchain/std/mut/**`, `toolchain/std/nullable/**`, `toolchain/std/nullish/**`, `toolchain/std/num/**`, `toolchain/std/num_core/**`, `toolchain/std/option/**`, `toolchain/std/oracle/**`, `toolchain/std/otel/**`, `toolchain/std/parallelism/**`, `toolchain/std/parser/**`, `toolchain/std/pbt/**`, `toolchain/std/pool/**`, `toolchain/std/proto/**`, `toolchain/std/pubsub/**`, `toolchain/std/quote/**`, `toolchain/std/regex/**`, `toolchain/std/result/**`, `toolchain/std/schema/**`, `toolchain/std/semver/**`, `toolchain/std/simd/**`, `toolchain/std/stream/**`, `toolchain/std/term/**`, `toolchain/std/toml/**`, `toolchain/std/unicode/**`, `toolchain/std/url/**`, `toolchain/std/uuid/**`, `toolchain/std/varint/**`, `toolchain/std/xml/**`, `toolchain/std/yaml/**`
- reached by: P1, P2, P5
- input: encoded bytes, source text, patterns, schemas, numeric strings, compressed streams, structured documents, and incremental stream records.
- invariants:
  - I1 Regex compile and search stay within explicit instruction, work, cell, and depth limits and clamp caller values to default ceilings. Enforced: `toolchain/std/regex/regex.tky` `compileWithLimits`, `defaultCompileLimits`.
  - I2 Decompression enforces an explicit output byte limit during streaming reads and returns a typed error instead of growing without bound. Enforced: `toolchain/std/compress/compress.tky` `decompressWithLimit`, `defaultMaxDecompressBytes`, `toolchain/crates/tky-compress-bridge/src/lib.rs` `read_bounded`, `toolchain/std/compress/compress_host.mjs` `webDispatch`.
  - I3 JSON parsing returns `Result` and rejects malformed input instead of trapping or silently truncating. Enforced: `toolchain/std/json/json.tky` `parse`.
- sinks: allocations, UTF-8 and byte slicing, recursive descent, decompression output, stream adapters, and generated text.

### S8 Sandbox, platform, filesystem, and process capabilities

- paths: `toolchain/std/sandbox/**`, `toolchain/std/sandbox_vm/**`, `toolchain/std/sandbox_local/**`, `toolchain/std/sandbox_guest_driver/**`, `toolchain/std/platform/**`, `toolchain/std/platform_native/**`, `toolchain/std/platform_wasm/**`, `toolchain/std/posix/**`, `toolchain/std/fs_walk/**`, `toolchain/crates/tky-unkernel-bridge/**`
- reached by: P1, P3, P4, P5
- input: guest commands, argv, env, stdin, terminal input, snapshot paths, filesystem paths, and platform syscall requests.
- invariants:
  - I1 Guest command, file, snapshot, and terminal operations require the `GuestEnv` capability and are provided by scoped layers. Enforced: `toolchain/std/sandbox/sandbox.tky` `GuestEnv`, `toolchain/std/sandbox_local/sandbox_local.tky` `LocalSandboxLayer`, `toolchain/std/sandbox_vm/sandbox_vm.tky` `SandboxVmLayer`.
  - I2 MicroVM execution uses registered VM handles and a bounded timeout. Enforced: `toolchain/crates/tky-unkernel-bridge/src/lib.rs` `vm_exec_impl`, `get_vm`.
  - I3 The guest driver caps JSON depth at 32 and a protocol line at 64 MiB. Enforced: `toolchain/std/sandbox_guest_driver/guest_sys.zig` / `guest_sys.h` `GUEST_MAX_JSON_DEPTH`, `GUEST_MAX_LINE_BYTES`.
- sinks: process spawn, VM boot and snapshot, filesystem read/write, symlink resolution, PTY/socket IO, and host syscalls.

### S9 UI, rendering, and editor host integration

- paths: `toolchain/std/ui/**`, `toolchain/std/ui_base/**`, `toolchain/std/ui_desktop/**`, `toolchain/std/ui_media/**`, `toolchain/std/ui_mobile/**`, `toolchain/std/ui_test/**`, `toolchain/std/ui_tui/**`, `toolchain/std/ui_web/**`, `toolchain/std/vscode/**`, `projects/vscode/**`
- reached by: P1, P2, P3
- input: Markdown and HTML text, URLs, image and font data, UI events, editor documents, and command payloads.
- invariants:
  - I1 Markdown rendering escapes raw HTML and sanitizes link URLs with a strict scheme and path allowlist. Enforced: `toolchain/std/ui/markdown.tky` `escapeMarkdownHtml`, `sanitizeMarkdownUrl`, `markdownHtml`.
  - I2 Editor commands spawn only fixed build targets through an argv array and route work through explicit Effect layers. Enforced: `projects/vscode/extension.mjs` `createProcessRunnerLayer`, `toolchain/std/vscode/host_bridge.mjs` `composeVscodeHostLayer`.
- sinks: HTML and DOM output, asset URL loading, child process spawn, editor workspace/file access, and LSP transport.

### S10 Build tooling, CI, packaging, and repository configuration

- paths: `.github/**`, `.ael/**`, `.agents/**`, `scripts/**`, `toolchain/scripts/**`, `projects/cli/**`, `*.nix`, `*.json`, `*.toml`, `*.yaml`, `*.ts`, `*.lock`, `toolchain/tky.mod`, `.gitignore`, `**/.gitignore`
- reached by: P2, P3, P4, P5
- input: pull-request patches, workflow definitions, lockfiles, build manifests, `.tkyx` scripts, repository tools, and toolchain configuration.
- invariants:
  - I1 CI workflows declare read-only contents permission and pin action/tool revisions. Enforced: `.github/workflows/ci.yml` `permissions`, `.github/workflows/actions.lock`.
  - I2 AEL freshness and compatibility docs are checked by the repository task graph. Enforced: [Nix checks](nix/tasks.nix) `check-ael` and `check-compat`.
- sinks: shell command execution, CI runner environment, toolchain downloads, cache writes, and generated compatibility files.

### S11 Documentation, policy, and static docs site

- paths: `docs/**`, `toolchain/cmd/docs_site/**`, `*.md`, `.security-audit/**`
- reached by: P2, P4
- input: Markdown, FSL SVGs, package README and API documentation, search metadata, threat-model and audit-context text.
- invariants:
  - I1 Generated docs render Markdown through the XSS-safe renderer and verify CSP and header evidence. Enforced: `toolchain/std/ui/markdown.tky` `markdownHtml`, `docs/site/verify_docs_site.mjs` `check`.
  - I2 Search island builds copy only built search assets and enforce the gzip size budget. Enforced: `docs/site/search/verify.mjs` `assert.ok`.
- sinks: static HTML/SVG output, search Wasm/JS assets, headers and redirects files, and published site content.

### S12 Runnable examples and demos

- paths: `examples/**`, `toolchain/tests/**`
- reached by: P2, P3, P4
- input: example sources, manifests, demo data, foreign bridge samples, and target-specific project layouts.
- invariants:
  - I1 Example programs are checked through the same type/effect system and capability rules as other source. Enforced: `toolchain/compiler/types/checker.tky` `checkCapSubsetAt`.
- sinks: the same runtime, network, and foreign-bridge sinks as shipped code when an example is built and run locally.

## Global invariants

- G1 Every capability-bearing operation is declared in the function effect row; missing capabilities fail with `TKY-EFF-002`, and built-in capabilities cannot be redefined as layers. Enforced: `toolchain/compiler/types/checker.tky` `checkCapSubsetAt`.
- G2 `@fiber_local` state cannot cross a fiber or parallel boundary; violations fail with `TKY-TYPE-007`. Enforced: `toolchain/compiler/types/fiber_safety.tky` `checkFiberSpawnArg`.
- G3 `--release` fails closed on unproven `requires`/`ensures`/`where` (`TKY-PROVE-001`), on `todo` (`TKY-TODO-001`), and PGO elides checks only for proved facts. Enforced: `toolchain/compiler/cli_driver/build_exec.tky` `enforceReleaseContractsGate`, `toolchain/compiler/prove/contracts.tky` `verifyContracts`, `toolchain/compiler/mir/pgo.tky` `optimizeMirWithProofs`.
- G4 IBSL v1 slabs keep the 64-byte header and magic/version layout, and foreign declarations require capabilities with no handler tables. Enforced: `toolchain/crates/tky-runtime/csrc/tky_rt.h` `TkySlab`, `toolchain/compiler/types/checker.tky` `validateForeignRequiresCap`.
- G5 TLS clients validate roots and schemes, strip sensitive headers on cross-origin redirects, and OS entropy requires `PlatformRandom`. Enforced: `toolchain/crates/tky-tls-bridge/src/tls_roots.rs` `build_root_store`, `toolchain/std/http_native/security.tky` `validateHttpClientConfig`, `toolchain/std/crypto/csprng.tky` `osRandomBytes`.
- G6 Wasm check plugins enforce import allowlists, memory/table limits, and fuel; microVM guests require `GuestEnv` and bounded timeouts. Enforced: `toolchain/crates/tky-wasmtime-bridge/src/plugin_sandbox.rs` `validate_plugin_imports`, `run_plugin_instance`, `toolchain/crates/tky-unkernel-bridge/src/lib.rs` `vm_exec_impl`.
- G7 Untrusted input is bounded: regex has compile/search budgets, HTTP/2 has hardening limits, decompression has output limits, and runtime arithmetic/length checks trap before overflow. Enforced: `toolchain/std/regex/regex.tky` `compileWithLimits`, `toolchain/std/http/http2_guard.tky` `defaultHttp2HardeningConfig`, `toolchain/std/compress/compress.tky` `decompressWithLimit`, `toolchain/crates/tky-compress-bridge/src/lib.rs` `read_bounded`.
- G8 Immutable collections use Perceus `rc == 1` copy-on-write and unchecked APIs require a reasoned suppression. Enforced: `toolchain/crates/tky-runtime/zig/collections.zig` `tky_array_push`, `toolchain/compiler/check_lint/check_lint.tky` `checkLint002Line`.
