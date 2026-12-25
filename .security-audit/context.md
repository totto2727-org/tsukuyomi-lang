# Security context: Tsukuyomi

## Effects, capabilities, and local mutation

Signals: pure, mut, withlocalmut, proc, async, random, platformrandom, capability, effect, tky_eff

- A pure declaration (`! Never with {}`) cannot observe the process, scheduler, random source, or runtime counters. `Proc` gates process operations, `Async` gates fibers and queues, `Mut` gates externally observable mutation, and `Random` gates deterministic random byte requests with `IoError`. `PlatformRandom` is required to read OS entropy, and `SeededLayer` cannot discharge it (`toolchain/std/crypto/csprng.tky` `osRandomBytes`).
- `@mut.withLocalMut` may discharge `Mut` only for scratch state whose captures and result contain no mutable or fiber-local state. Missing capabilities are reported as `TKY-EFF-002`; defining a layer for a built-in capability is `TKY-EFF-003`. `@fiber_local` state cannot cross fiber or parallel boundaries (`TKY-TYPE-007`). Check the declaration and the call chain before calling an effect undeclared.

## Perceus RC, copy-on-write, and memory safety

Signals: perceus, rc, cow, slab, ibsl, freez, thaw, bounds, overflow, allocation, live_allocation, tky_rt

- Runtime values use Perceus atomic reference counting. Immutable `Array`, `Map`, and `Set` updates reuse storage only when the RC is exactly one and copy otherwise. `IBSL v1` zero-copy `Slab` values share a 64-byte header with foreign wrappers (`magic` "IBSL", version 1, `len` at offset 32, `data` at offset 64); `toolchain/crates/tky-runtime/csrc/tky_rt.h` static asserts these offsets. A layout or ownership change that breaks this header is an ABI defect.
- Checked runtime operations trap on out-of-bounds, overflow, zero divisor, and SIMD byte-range violations instead of writing out of bounds. `--release` native builds compile the runtime with `TKY_RT_STATS=0`, so runtime counter observations and leak checks are dev/test behavior, not release behavior. Report a missing bound with the exact input size and index on the path.

## Contracts, proofs, and proof-guided optimization

Signals: requires, ensures, where, prove, fsl, pgo, withproofs, contractpanic, todo, tky_prove_001, tky_todo_001

- `tky build --release` verifies `requires`, `ensures`, `where`, and totality contracts; unproven internal calls fail closed with `TKY-PROVE-001`, while external boundary exports keep their runtime entry guard. Dev builds emit `rt.contractPanic` entry guards. Proof-guided MIR rewrites (`toolchain/compiler/mir/pgo.tky` `optimizeMirWithProofs`) elide checks only for explicitly proved facts and preserve the safe check for unproven, unknown, aliased, or over-budget sites. A removed check is not a defect if the release proof obligations pass; report unsound proof assumptions or missing guards at exports.
- `todo` is allowed in dev/check, traps in dev runtime, and fails `tky build --release` with `TKY-TODO-001` on native and Wasm. FSL specifications in `toolchain/specs/` and co-located `*.fsl` are synced from `.tky` metadata by `tky prove`; `tky check` and `tky build` do not rewrite `*.fsl`.

## Totality, unsafe APIs, and fallible access

Signals: unsafe, totality, option, result, getor, withcapacity, parseint, at, tky_lint_009, tky_check_010

- Partial operations are exposed through `Option`, `Result`, or typed errors. `getOr`, `byteAtOr`, and `parseIntOr` are explicit fallbacks; `at` requires a proved bound. `unsafe*` names mark discarded checks, and `no-unsafe-api` (`TKY-LINT-009` / `TKY-CHECK-010`) requires a non-empty reason after `--` on any suppression.
- `withCapacity` is only a reservation hint for an empty mutable collection or buffer; negative values and values above 16,777,216 mean zero and do not change logical length. Report silent truncation, clamping, out-of-bounds access, or a trap on untrusted input as a totality defect; an explicit `Option.getOr` default is intentional behavior.

## Foreign bridges, selective linking, and sandbox

Signals: foreign, bridge, slab, ibsl, wasm, wasmtime, fuel, sandbox, guestenv, unkernel, snapshot, import, link

- Foreign declarations must declare at least one capability and cannot pass capability handler tables or the `Test` capability across the boundary. Optional native bridges (`tky-compress-bridge`, `tky-tls-bridge`, `tky-sqlite-bridge`, `tky-clipboard-bridge`, `tky-ui-layout-bridge`, `tky-unkernel-bridge`, `tky-wasmtime-bridge`, `tky-cranelift-bridge`, `tky-ibex-bridge`) are linked selectively only when imported and are not in `libtky_rt.a` or pure `tky.wasm`; report a bridge defect only when the bridge is imported and reachable.
- Wasm check plugins are zero-I/O: the sandbox validators reject WASI and ambient `fs`/`proc`/`http` imports and allow only an explicit `tky_host` allowlist. Wasmtime stores cap memory, tables, instances, and fuel. MicroVM guest execution uses the `GuestEnv` capability, `SandboxVmLayer` or `LocalSandboxLayer`, registered VM handles, and bounded timeouts in the unkernel bridge. Report escapes or missing limits, not an operator-chosen timeout or documented custom root CA.

## Network, TLS, and web security defaults

Signals: tls, https, redirect, header, jwt, jwks, http2, csrf, csp, cors, ssrf, root, body_limit

- HTTPS clients allow only permitted schemes, reject CR/LF/NUL header bytes, strip sensitive headers on cross-origin redirects, and bound redirect count and response body size (`toolchain/crates/tky-tls-bridge/src/security.rs`, `toolchain/std/http_native/security.tky`). TLS roots come from explicit CA PEM, configured cert files/dirs, platform anchors, or bundled roots, and an empty root set is an error (`toolchain/crates/tky-tls-bridge/src/tls_roots.rs`).
- JWT verification checks the algorithm-key match, signature, and clock claims (`toolchain/std/cred/jwt.tky` `verifyJwtWithClock`). HTTP/2 servers apply the hardening limits in `toolchain/std/http/http2_guard.tky` (streams, resets, continuations, header size/count, dynamic table, decoded header bytes), and body limits reject oversized requests with 413. Loopback test servers bind `127.0.0.1` only.
