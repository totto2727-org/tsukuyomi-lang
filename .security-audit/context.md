# Security context: Tsukuyomi

## Formal-methods optimization passes and pure LLVM IR codegen

Signals: pgo, optimize, prove, solver, unsat, requires, ensures, refi, refinement, bounds, strip, simd, loop, frame, stack, codegen, elide, fold, unsafe, mir_opt, escape, sroa, clos_elim, tkyflat, tkyopti64, mir_codec, mir_parity, llvm, codegen_llvm, codegen_llvm_opt, codegen_llvm_rt, llvm_abi, llvm_simd, llvm_rc_state, llvm_opt_plan, llvm_chunk_split, llvm_lit_pool, c_abi_header, wasm_glue, llvm_cm_exports, mir_layout, mutate, mutant, schemata, spatial, stats

- `optimizeMirWithProofs` and `mir_opt` (escape analysis, SROA, `clos_elim`, flat `I64`/`F64` arrays, `TkyOptI64`, `TkyFlat_*`) must stay fail-closed: overflow or budget exhaustion in `solver.tky` returns unknown, never false `Unsat`. Never assume closed-world invariants across exports, indirect calls, or aliased refs.
- Audit pure clang-free LLVM 23 IR emission (`codegen_llvm`, `codegen_llvm_opt`, `codegen_llvm_rt`, `wasm_glue`, `llvm_cm_exports`): symbol/label/string escaping, `checkedCAbiSym` validation, `llvm_rc_state` RC balance, `llvm_chunk_split` cross-chunk linkage, `llvm_emit_coro` SIMD/local spill-reload, `llvm_abi`/`llvm_target_abi` alignment and calling conventions, and native/wasm32 parity. Do not dismiss P2-reachable optimizer or LLVM codegen memory/ABI bugs as `not-security`.
- Audit `codegen_llvm_opt` (ADT/flat-array/int/SIMD-Wasm emission), `mir_layout` AoS/small-ADT thresholds, and `std/math/spatial`/`std/math/stats` numeric lowering for alignment, size, overflow, and unboxed-SIMD bound errors. Mutant Schemata (`toolchain/compiler/mutate`) rewrites MIR in place: verify recursion-depth, step-fuel, timeout, and per-fiber `TkyEnv` caps cannot be bypassed.

## Unified Zig runtime, stackless coroutines, and RC safety

Signals: perceus, rc, cow, slab, ibsl, bounds, overflow, allocation, tky_rt, fiber, mprotect, madvise, guard, zig, coro, tkyfiber, need_stack, child_stack_kb, tky_coro_drive_sync, rawbytes, atomic, wasm32, concurrent

- The unified Zig runtime (`toolchain/crates/tky-runtime/zig/{fast,iface,fiber_wasm32,libc_wasm32,os_wasm32,wasi,collections,ctx_switch,fiber,rc,buffer}.zig`) backs both native and Wasm LLVM targets (legacy `tky_rt.c`, `codegen_c`, and `codegen_wasm*` are retired). Values use Perceus atomic RC; immutable `Array`, `Map`, and `Set` reuse storage only at RC == 1. `IBSL v1` `Slab` shares a 64-byte header static-asserted in `toolchain/crates/tky-runtime/csrc/tky_rt.h`.
- Audit `madvise`/fiber pool reuse, `PROT_NONE` guard pages, 144B `TkyFiber` stackless continuation frames (`mir_coro`, `llvm_emit_coro`, `NEED_STACK`, `child_stack_kb`, `tky_coro_drive_sync`), `csrc/tky_rt.h` C11 atomic/`RawBytes`, `wasm32` `__multi3`/stat/list_dir ABI parity, and `std/concurrent`.

## Type system, refinement types, and lowering soundness

Signals: unify, tnever, refined, trefined, decode, schema, metavar, numrt, cast, record, field, isstd, fast, mono, lower, checker, subtype

- Check `TNever` unification, preservation of refinement identity across type substitution, `.decode`/`Schema`-only construction (upcast `TRefined -> Base` is allowed), and prohibition of refined types in FFI returns and external-export parameters.
- Verify deferred unbound SIMD metavars, `@numrt.cast` bounds/type checks, exact structural record field resolution (no name-only fallback), package-ID checks instead of `"std/..."` string checks, and `_fast`/helper symbol collision freedom.

## Polyglot codegen and emission injection

Signals: codegen, emit, escape, foreign_emit, foreign_go, js_wrapper, wit, swift, kotlin, jni, cgo, label, completion, manifest, fsl_svg, template

- Every identifier, string, comment, or label emitted into LLVM IR, C ABI headers, Wasm/JS, WIT, Swift, Kotlin/JNI, Go/cgo, Cloudflare DO, manifests, shell completions, or `.fsl`/SVG must be escaped or allowlisted for its target grammar.
- Verify generated IR/header label uniqueness, absence of raw newline/quote breaks in emitted code or comments, and absence of silent ABI type fallbacks (such as collapsing unsupported Go types to `Int64`).

## Untrusted workspace, LLVM driver, Nix packaging, and cache

Signals: cli_driver, build_exec, build_llvm, llvm_tools, llvm_ar, llc, opt, lld, wasm_ld, no_lto, bitcode, hermetic_llvm, package_nix, bridges_nix, zst, sha256, tkyx, frontmatter, cache, atomicrename, symlink, native_libs, c_sources, vscode, tkypath, triple, worktree, pkg, dag_pipeline, arbiter, pkg_discover_cache, sem_cutoff, run_store, store_git, ide_ir

- Treat repositories and workspaces as P2 untrusted input: inspect whether `tky.cli.json` (`triple`, `directory`, `target_dir`), VS Code `tkyPath`/`_build/bin/tky`, `native_libs`, `c_sources`, `build_llvm`/`llvm_tools` (`findToolInDirOrPath`, `R2+C2`, `llvm-ar xN`, `opt`, `llc`, `lld`, `wasm-ld`, `--no-lto`), or `.tkyx` frontmatter can inject commands, tool overrides, linker flags, or archive path traversal.
- Cache writes (`cache`, `arbiter`, `pkg_discover_cache`, `sem_cutoff`, `dag_pipeline`) must be atomic and reject symlink traversal; cached `.bc`/artifacts must not be trusted without integrity checks. Audit `toolchain/package.nix` (`tky.wasm.zst` decompression + fail-closed `rawWasmSha256`) and `nix/bridges.nix` (`hermetic-llvm 23.1.8` bitcode builds).
- RunStore (`toolchain/compiler/run_store`) reads and writes records from untrusted workspaces: reject symlinked or traversal paths, sanitize partition segments, validate repo URLs and branches, and invoke Git with argv arrays.

## Effects, capabilities, and fiber-local isolation

Signals: pure, mut, withlocalmut, proc, async, random, platformrandom, capability, effect, tky_eff, fiber_local, tky_type_007, queue, httpclient, layer

- Pure declarations (`! Never with {}`) cannot observe process, scheduler, random, or runtime counters. `PlatformRandom` gates OS entropy and `SeededLayer` cannot discharge it. `@mut.withLocalMut` must prevent mutable or `@fiber_local` capture and return escape.
- Trace `@fiber_local` values wrapped in records, ADTs, or helper returns across fork/race/parallel boundaries (`TKY-TYPE-007`), and check for forgeable internal queues or symbols that bypass `HttpClient` or `Layer` boundaries.

## Contracts, proofs, and release gate enforcement

Signals: requires, ensures, where, prove, fsl, withproofs, contractpanic, todo, tky_prove_001, tky_todo_001, callee, export

- `tky build --release` verifies `requires`, `ensures`, `where`, and totality contracts; unproven internal calls fail closed with `TKY-PROVE-001`, while external boundary exports keep runtime entry guards. Verify transitive callees inside `requires`/`ensures` are checked as pure (bounded depth).
- `todo` traps in dev and fails `--release` with `TKY-TODO-001` on native and Wasm LLVM targets. `tky check` and `tky build` must not rewrite `*.fsl`.

## Totality, unsafe APIs, and parser resource bounds

Signals: unsafe, totality, option, result, getor, withcapacity, parseint, at, tky_lint_009, tky_check_010, regex, deflate, toml, json, xml, jsonrpc, graph, markdown, depth, limit, pubsub, queue

- Partial operations use `Option`, `Result`, or typed errors; `unsafe*` suppressions (`TKY-LINT-009`/`TKY-CHECK-010`) require a non-empty reason after `--`. `withCapacity` clamps negative or >16,777,216 hints to zero without changing logical length.
- Check global nesting, depth, instruction, and output-byte limits across TOML (including inline tables), JSON, XML, YAML, JSON-RPC, graph, Markdown, glob, encoding, regex, deflate/gzip, `.zst`, and binary codecs; report silent truncation, panics, or bypassed depth counters.
- Bounded PubSub (`std/pubsub`) must clamp capacity to [1, 65536], never expose an unbounded queue, and keep blocking/sliding/dropping backpressure under concurrent drain.

## Foreign bridges, Git, tree-sitter, offscreen UI, and sandbox

Signals: foreign, bridge, wasm, wasmtime, fuel, sandbox, guestenv, unkernel, snapshot, import, link, awaiter, cancel, plugin_sandbox, git, gix, treesitter, offscreen, lanczos, png, webext, markup, svg, hot_reload, dlopen, dev_server

- Foreign declarations enforce capability rules and cannot pass handler tables or `Test`. Active optional bridges include `tky-compress-bridge`, `tky-crypto-bridge`, `tky-tls-bridge`, `tky-sqlite-bridge`, `tky-clipboard-bridge`, `tky-ui-layout-bridge`, `tky-ui-offscreen-bridge`, `tky-offscreen-core`, `tky-git-bridge` (`gix 0.91`), `tky-treesitter-bridge`, `tky-unkernel-bridge`, `tky-wasmtime-bridge`, and `tky-ibex-bridge`. Retired (`N4`): legacy `codegen_c`, `codegen_wasm*`, `cli_driver_wasm`, `wasm_release`, `clang`, `wasm-opt`/Binaryen, Cranelift, `tky-wasmtime-run`/`core_runner.rs`/`component_runner.rs`, `wasm-core`, `--asyncify`, `wrangler`/`workerd_runtime`, Python `*.py`, and `tky_rt.c`.
- Check Swift/Kotlin awaiter and cancel-token lifetime on fiber cancel (UAF), `@git`/`gix` traversal/hook/resource bounds, `tree-sitter` parse limits, pure `.tky` PNG+Lanczos3 integer overflow/allocation bounds, `ui_markup` XSS/SVG sanitization, Wasmtime limits/fuel/import allowlists, and microVM `GuestEnv` timeouts.
- Hot reload (`std/hot_reload`) `dlopen`s native `.dylib`/`.so` guest modules: check required-export and schema/layout hash handoff validation, unsafe-path rejection in the dev server, and safe handling of peer-supplied HTTP/WebSocket frames.

## Network, TLS, cryptography, identity, and web security defaults

Signals: tls, https, proxy, redirect, header, jwt, jwks, http2, csrf, csp, cors, ssrf, root, cert, body_limit, crypto, aws_lc_rs, webcrypto, cloudflare, secret

- Crypto primitives delegate to audited backends (`toolchain/std/bridges/tky-crypto-bridge` `aws-lc-rs`, WebCrypto, or host import); report any reintroduced custom crypto. Check TLS root validation, certificate revocation assumptions, cross-origin redirect header stripping, and HTTPS proxies never falling back to plaintext leaking `Proxy-Authorization`.
- Verify JWT algorithm-key/signature/clock checks, HTTP/2 hardening and 413 body limits, Cloudflare per-request `env` isolation and explicit secret-binding opt-in, and XSS-safe Markdown/docs output.
