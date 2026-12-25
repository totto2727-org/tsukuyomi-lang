# Tsukuyomi Panic, Trap, Undefined Behavior, and Totality Audit

Exhaustive census of every runtime `abort()`, `exit()`, hardware/VM trap, undefined-behavior (UB) hazard, unchecked
allocation, compiler totality gap, and silent out-of-bounds (OOB) / sentinel / clamping fallback across the Tsukuyomi
native runtime, all three code generation backends (`C11`, `Cranelift`, `Wasm`), `crates/tky-wasmtime-bridge` and
optional Rust FFI bridges, self-hosted `compiler/`, and `std/` (audited at baseline commit `e9b4422`).

## Integration verification

The numbered census and its source locations describe the baseline above. This section records the changes verified after the effect and totality branches were combined. Counts in the baseline matrix are historical. They do not imply that every item in the remediation plan has passed verification.

- The checked array, list, slab, mutable array and byte-buffer entry points and integer parsing return an option. Checked updates distinguish a failed write from a successful one. The partial entry points are separate from accesses with a proved bound. The native runtime exports the corresponding Cranelift wrappers, including `tky_cl_array_get_or` and `tky_cl_mut_array_get_or`. Link the updated runtime archive together with the compiler. An older archive lacks these symbols.
- `withCapacity` takes a reservation hint for an empty mutable array, map, set or buffer. The compiler evaluates the expression once. MIR and the native ABI treat negative values and values above 16,777,216 as zero. A valid hint still requires available memory. The native hash table checks the rounded slot count before allocating. The cap on hints does not limit later growth.
- The checked integer operations guard zero and signed minimum divided or reduced modulo negative one before executing the target instruction. Invalid shift counts return `None`. The wrapping shift operations reduce the count by the operand width. The regression cases in `std/integration/totality_test.tky` exercise Int, I8/I16/I32/I64 and U8/U16/U32/U64, including success cases. The isolated 11-test fixture passed on C11, Cranelift and Wasm core. A native ABI probe covering negative and maximum capacity hints, subsequent writes, releases and integer widths ended with `LIVE=0`.
- The numeric core uses zero extension of missing magnitude limbs, bounds checks on sort cursors and an explicit positive divisor precondition. The partial operator entry points are `unsafeBigIntDiv`, `unsafeBigIntMod` and `unsafeDecimalDiv`. Use the corresponding result-returning APIs when input validation can fail. The numeric core dependency check proved all 35 obligations in the focused run.
- The integrated proof pass exposed additional obligations at existing callers. The migration uses direct bounds guards on recursive traversal, explicit byte end markers in scanners, clamped slicing for tolerant substring operations and typed errors for invalid decodes. This focused evidence does not cover every workspace caller or external host boundary.

### Standard library boundaries

- `@simd.slabByteAt` returns `Result Int SimdError`. `@simd.copySlabBytes` validates the entire byte range before the first append and reports `SimdBoundsError` on failure. It checks length against the remaining space to avoid adding a huge count to an offset. A zero-byte copy at the end is valid. Short SIMD input lists retain the requested lane width with zero padding. A focused run of 16 tests passed on each of C11, Cranelift and Wasm core, including the last byte, negative indices and very large lengths.
- `@pbt.oneOf` and `@pbt.frequency` require a nonempty list. The first generator supplies the fallback for a nonempty list without positive weights. Schema generation checks the generated list before calling `oneOf`.
- `@parser.intLiteral` maps an out-of-range numeric string to a parser failure. The quote evaluator reports a typed evaluation error on signed division overflow. Tuple decoding uses `DecodeError` with the field path for an absent element. UI test matchers declare `Test` in addition to `UiTestDriver`.
- On the integrated workspace, `prove --no-sync` passed 5,105 contract obligations and 30 FSL checks. Test-only bodies have separate obligations during `test`. Fixture reads that require a value use `@option.expectSome` or its `@oracle` re-export with `Test`. Conformance replay loops reject an invalid step index with a failed result.

### Behavioral questions outside the effect and trap fixes

The following two cases are reproducible without an undeclared capability or an implicit trap. Their current behavior is preserved.

- `std/pbt/pbt_test.tky` passes an always-false predicate to `filterGen`. After 128 failed draws the generator returns an unfiltered value. A guaranteed filter would need a failure result or an explicit fallback, including for the schema generator that uses it.
- The shutdown test in `std/pool/pool_test.tky` holds one permit, queues a second borrower, shuts down the pool and then releases the holder. The queued borrower can still create a resource. Its cleanup destroys that resource instead of caching it. The callbacks and wrapper already declare their capabilities. Rejecting such acquisition would require a lifecycle error or another result type.

---

## 1. Executive Summary & Critical Cross-Backend Divergences

### 1.1 Repository-Wide Census Totals

| Subsystem                                         | Hard Aborts / Traps                                                                                                                                            | Process Exits                                                                        | UB / Unchecked Memory Hazards                                                                                                                                                                                                                                                                                                                               | Silent Fallbacks / Totality Gaps                                                                                                                                                                                                                                                                                                                 |
| ------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------ | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| `crates/tky-runtime/csrc/tky_rt.{h,c}`            | **25** `abort()` sites (`tky_rt.c`) + **18** inline `tky_rt.h` trap callers                                                                                    | **3** `exit(1)` sites (`tky_rt.c:3713, 3924, 3931`)                                  | **1** signed multiply UB (`tky_rt.c:3207`), **46** unchecked `malloc`/`calloc`/`realloc` (of **71** total) + **1** unchecked `strdup` (`tky_rt.c:1008`)                                                                                                                                                                                                     | **28** silent OOB / sentinel / clamping / dead-fallback functions (`tky_rt.h` + `tky_rt.c`)                                                                                                                                                                                                                                                      |
| `crates/tky-cranelift-bridge`                     | **4** `.trap(...)` IR sites, **8** `sdiv`/`udiv`/`srem`/`urem` sites, **8** `unreachable!()` sites                                                             | **8** CLI `process::exit(1)` sites (`tky-cranelift-emit.rs`); **0** `panic!()`       | **3** unmasked SIMD shift sites (`simd_lower.rs:810-812`), **47** non-test `.unwrap()`, **7** non-test `.expect()`                                                                                                                                                                                                                                          | **6**-builtin boxed-trap (`lower.rs`) vs scalar-fast (`fast_lower.rs`) OOB divergence; **3** `MMatch` zero-trap fallthrough sites                                                                                                                                                                                                                |
| `compiler/codegen_c/`                             | **18** checked div/mod helper targets (`tky_div_*` / `tky_mod_*`)                                                                                              | Delegates `rt.todoPanic` / `rt.contractPanic` to `exit(1)` (`codegen_c.tky:993-998`) | **2** raw unchecked `memcpy` SIMD load/store sites (`codegen_c.tky:624-628`); signed `int64_t` cast on `VU64x2` `SBinDiv` (`codegen_c.tky:616`)                                                                                                                                                                                                             | **2** `MMatch` zero-trap fallthrough emitters (`codegen_c.tky:824-845, 1804-1826`)                                                                                                                                                                                                                                                               |
| `compiler/codegen_wasm/` + `compiler/wasm_cm/`    | **5** Wasm `unreachable` (`0x00`) sites, **10** `div_s`/`div_u`/`rem_s`/`rem_u` sites                                                                          | **5** JS CLI `process.exit` sites across 3 JS wrapper emitters                       | **6** core/runtime shift sites + **2** SIMD shift emitters (`wasm_simd.tky:277, 290`), **159** `i32.wrap_i64` (`167`) sites (**13** truncating user 64-bit lengths/indices/capacities/offsets), **1** `MSimdBinary SBinDiv` integer `f32x4.div` corruption (`codegen_wasm.tky:951-956`), **2** unchecked SIMD load/store sites (`codegen_wasm.tky:958-965`) | Fixed-width `I8`/`I16`/`I32` `MIN / -1` silent wraparound (`codegen_wasm_numeric.tky:224`), `emitStrParseInt` $2^{64}$ wraparound (`runtime_stdlib.tky:185-339`), **2** `MMatch` fallthrough sites, **38** JS `throw` / `Effect.die` / `abort` sites                                                                                             |
| `crates/tky-wasmtime-bridge` + 6 optional bridges | **0** production `panic!()`, `unreachable!()`, `.unwrap()`, or `.expect()`                                                                                     | **10** `ExitCode` return paths in `tky_wasmtime_run.rs` (`0`, `1`, `2`, guest byte)  | **0** unchecked FFI pointers (explicit `.is_null()` guards on all C-ABI entrypoints)                                                                                                                                                                                                                                                                        | **7** sequential single-fiber host stubs in `core_runner.rs` (`fiber_fork`, `fiber_join`, `fiber_zip`, `fiber_all`, `fiber_race`, `clock_timeout`, `call_js_closure`)                                                                                                                                                                            |
| `compiler/` (frontend, prove, MIR, cache, driver) | `TKY-TYPE-003` pattern-matrix `match` exhaustiveness; `TKY-TODO-001` `--release` gate                                                                          | Compiler CLI exits non-zero via handled `IoError` diagnostics                        | **1** duplicate MIR codec tag `40` (`compiler/mir/mir_codec.tky:338, 576, 983, 1167`) corrupting cached `MStripMinedLoop` units                                                                                                                                                                                                                             | **4** soundness gaps: `StmtLet` refutable pattern (`checker.tky:1704`, `lower.tky:1379`), `collectWorkspaceTodos` skipping `impls`/`reqExprs`/`ensExprs` (`checker.tky:5212, 5236`), incremental `--release` `verifyContracts` bypass (`build_exec.tky:2398, 2673`), `lowerOneMonoFn` missing `emitRequiresGuards` (`lower_numeric.tky:541-571`) |
| `std/` (26 audited packages)                      | **8** trapping APIs (`@num_core.*DivTrap`/`ModTrap`, `@binary.sourceByteAt`, `@simd.slabByteAt`, `@pbt.oneOf`/`frequency` empty, `@quote.evalPure` `MIN / -1`) | **5** `@ui_test` matchers calling `@test.assert*` (`exit(1)` / JS `throw`)           | **2** type-unsound OOB APIs (`@array.get`, `@mutableArray.get` returning `Unit` as type `a` on C11/Cranelift-fast/Wasm)                                                                                                                                                                                                                                     | **54+** silent sentinel (`-1`, `0`, `""`, `NaN`, empty collection) or silent input-clamping APIs across 26 packages                                                                                                                                                                                                                              |

---

### 1.2 Six Critical Cross-Backend Behavioral Divergences

#### Divergence 1: 6-Builtin Cranelift Boxed-Trap vs Cranelift-Fast / C11 / Wasm Silent Fallback

In `crates/tky-cranelift-bridge/src/lower.rs:2274-2420` (`lower_builtin_maybe_unchecked`), boxed Cranelift lowering
emits `emit_bounds_check(..., tky_bounds_trap, ...)` for **all seven** indexed collection/buffer builtins when
`!unchecked`. By contrast, Cranelift scalar fast lowering (`fast_lower.rs:1915-2235`), C11 (`tky_rt.h:853-1075` and
`tky_rt.c`), and Wasm (`codegen_wasm.tky:1201-1345` and `codegen_wasm_fast.tky:736-1022`) trap **only** on `slab.get`
and use silent sentinel/no-op fallbacks for the other **six** builtins. Consequently, adding an effect capability,
`catch` handler, or closure capture to a function flips it from `fast_lower.rs` to `lower.rs` and changes OOB behavior
from returning a value to aborting the process with `SIGABRT`:

| Builtin                 | Cranelift Boxed (`lower.rs`)                   | Cranelift Fast (`fast_lower.rs`)                           | C11 (`tky_rt.h` / `tky_rt.c`)                                       | Wasm (`codegen_wasm.tky` / `codegen_wasm_fast.tky`)                                       | Soundness Impact                                                |
| ----------------------- | ---------------------------------------------- | ---------------------------------------------------------- | ------------------------------------------------------------------- | ----------------------------------------------------------------------------------------- | --------------------------------------------------------------- |
| `mutableBuffer.byteAt`  | **TRAPS** (`tky_bounds_trap`, `lower.rs:2315`) | Returns `0` (`fast_lower.rs:2076-2077`)                    | Returns `0` (`tky_rt.h:884`, `tky_rt.c:5867`)                       | Returns `0` (`codegen_wasm.tky:1308`, `runtime_collections.tky:3739, 3749`)               | Cross-tier & cross-backend crash vs silent `0`                  |
| `str.byteAt`            | **TRAPS** (`tky_bounds_trap`, `lower.rs:2337`) | Returns `-1` (`fast_lower.rs:1968-1969`)                   | Returns `-1` (`tky_rt.h:859`, `tky_rt.c:398`)                       | Returns `-1` (`runtime_stdlib.tky:58`, `codegen_wasm_fast.tky:866`)                       | Breaks code checking `byteAt s i < 0` in boxed Cranelift        |
| `mutableBuffer.setByte` | **TRAPS** (`tky_bounds_trap`, `lower.rs:2359`) | Silent no-op (`fast_lower.rs:1997-2002`)                   | Silent no-op (`tky_rt.h:897`, `tky_rt.c:5872`)                      | Silent no-op (`codegen_wasm.tky:1329-1342`, `codegen_wasm_fast.tky:825-834`)              | Cross-tier & cross-backend crash vs silent drop                 |
| `array.get`             | **TRAPS** (`tky_bounds_trap`, `lower.rs:2393`) | Returns `0` / `false` / `Unit` (`fast_lower.rs:2128-2139`) | Returns `tky_unit()` / `0` (`tky_rt.h:963, 976`, `tky_rt.c:4578`)   | Returns `Unit` (`tag=0, val=0`, `codegen_wasm.tky:1276`, `codegen_wasm_fast.tky:955-964`) | **Type-unsound** on C11/fast/Wasm when element type `a != Unit` |
| `mutableArray.get`      | **TRAPS** (`tky_bounds_trap`, `lower.rs:2393`) | Returns `0` / `false` / `Unit` (`fast_lower.rs:2128-2139`) | Returns `tky_unit()` / `0` (`tky_rt.h:1004, 1017`, `tky_rt.c:5600`) | Returns `Unit` (`tag=0, val=0`, `codegen_wasm.tky:1276`, `codegen_wasm_fast.tky:955-964`) | **Type-unsound** on C11/fast/Wasm when element type `a != Unit` |
| `mutableArray.set`      | **TRAPS** (`tky_bounds_trap`, `lower.rs:2412`) | Silent no-op (`tky_cl_mut_array_set`, `tky_rt.c:5607`)     | Silent no-op (`tky_rt.h:1035, 1052`, `tky_rt.c:5607`)               | Silent no-op (`runtime_collections.tky:724-738`, `codegen_wasm_fast.tky:1010-1018`)       | Cross-tier & cross-backend crash vs silent drop                 |

#### Divergence 2: Wasm Fixed-Width `I8` / `I16` / `I32` `MIN / -1` (and `MIN % -1`) Silent Wraparound

- **C11** (`crates/tky-runtime/csrc/tky_rt.h:420-467`): `tky_div_i32_checked`, `tky_div_i16_checked`, and
  `tky_div_i8_checked` check `b == 0 || (a == INT{32,16,8}_MIN && b == -1)` and call `tky_div_zero_trap()` (`abort()`).
  `tky_mod_i{64,32,16,8}_checked` (`tky_rt.h:396-402, 427-467`) **also traps** on `MIN % -1`.
- **Cranelift** (`crates/tky-cranelift-bridge/src/lower.rs:4753-4781` and `fast_lower.rs:103-123`): `lower.rs:4766`
  traps via `emit_num_div_trap()` on `MIN / -1` for all signed widths `I8`, `I16`, `I32`, `I64`, whereas for `MIN % -1`
  `lower.rs:4767-4769` yields `0` while `fast_lower.rs:111-123` traps on `I64::MIN % -1` when `!nonzero_only` and yields
  `0` when `nonzero_only` (`MBinarySafe`).
- **Wasm** (`compiler/codegen_wasm/codegen_wasm_numeric.tky:223-229`): Fixed-width signed integers are stored
  sign-extended in 64-bit `i64` Wasm locals. `OpDiv` emits `i64.div_s` (`127`, `L224`) followed by
  `wasmNormalizeIntOnStack` (`L32-45`). Because `-128i64 / -1i64 = +128i64`, `-32768i64 / -1i64 = +32768i64`, and
  `-2147483648i64 / -1i64 = +2147483648i64` do not overflow 64-bit signed division, Wasm **never traps** on
  `I8::MIN / -1`, `I16::MIN / -1`, or `I32::MIN / -1`, silently wrapping the normalized result back to `MIN` (`-128`,
  `-32768`, `-2147483648`), and `i64.rem_s` (`129`, `L228`) evaluates `MIN % -1` (including `I64::MIN % -1` per the
  WebAssembly specification!) to `0` without trapping.

#### Divergence 3: `MSimdBinary SBinDiv` 3-Way Divergence & `MSimdLoad` / `MSimdStore` C11/Wasm Bounds Gaps

- **`MSimdBinary SBinDiv` 3-way divergence** (plus 4th pure-`.tky` interpretation):
  1. **Pure `.tky` reference** (`std/simd/int_ops.tky:94-103` and `std/simd/bits.tky:283`): Totalized per lane (`b == 0`
     returns `0`; signed `MIN / -1` returns `MIN`; unsigned `u64Div` uses unsigned 64-bit division).
  2. **Cranelift** (`crates/tky-cranelift-bridge/src/simd_lower.rs:307-334`): Matches pure `.tky` (`b == 0 -> 0`, signed
     `MIN / -1 -> MIN`, unsigned `udiv`), never trapping.
  3. **C11** (`compiler/codegen_c/codegen_c.tky:610-616`): Scalarizes all integer SIMD types via
     `(sty)tky_div_i64_checked((int64_t)_da_[_k], (int64_t)_db_[_k])`. **Hard-aborts** the process if any lane divisor is
     `0`, traps on `VI64x2` `INT64_MIN / -1` while wrapping narrow `VI8x16`/`VI16x8`/`VI32x4` `MIN / -1`, and casts
     unsigned `VU64x2` lanes to signed `int64_t` (corrupting any unsigned lane `>= 2^63` as negative signed division).
  4. **Wasm** (`compiler/codegen_wasm/codegen_wasm.tky:951-956`): Maps `VF64x2 -> 243` (`f64x2.div`) and **every other
     `SimdTy` (`_ -> 231`) to `0xFD 231` (`f32x4.div`)**. Because WebAssembly SIMD128 has no integer vector division
     opcodes, `VI8x16`, `VU8x16`, `VI16x8`, `VU16x8`, `VI32x4`, `VU32x4`, `VI64x2`, and `VU64x2` reinterpret raw integer
     bytes as four IEEE 754 `f32` floats and divide them, silently producing garbage bit patterns.
- **`MSimdLoad` / `MSimdStore` C11 & Wasm bounds gaps**:
  1. **Cranelift** (`crates/tky-cranelift-bridge/src/simd_lower.rs:158-218, 688-747`): Calls `emit_bounds_checked_addr`
     verifying `base_ptr != 0 && byte_len >= access_bytes && off >= 0 && off <= byte_len - access_bytes`; on violation,
     calls `tky_cl_simd_bounds_error` (`tky_rt.c:6187-6201, 6245-6247`) returning `TKY_DONE_ERR` (`SimdBoundsError`, tag
     `900007U`).
  2. **C11** (`compiler/codegen_c/codegen_c.tky:624-628`): `emitSimdLoadC` and `emitSimdStoreC` emit raw unchecked
     `memcpy(&sv[dst], simdBufPtrC(bk, buf) + v[off].i64, 16)` and
     `memcpy(simdBufPtrC(bk, buf) + v[off].i64, &sv[src], 16)` — **zero bounds check, zero negative-offset check, and
     zero `NULL` base-pointer check** (direct C heap buffer over-read / heap memory corruption UB).
  3. **Wasm** (`compiler/codegen_wasm/codegen_wasm.tky:958-965`): `emitSimdAddrWasm` (`L1027-1043`) truncates `off` with
     `i32.wrap_i64` (`167`) and adds it to the buffer payload address before emitting `v128.load` / `v128.store` with
     **zero container bounds check**, reading or corrupting adjacent Wasm heap allocations whenever the target address
     remains inside allocated linear-memory pages.

#### Divergence 4: `@str.parseInt` C11/Cranelift `strtoll` Clamp vs Wasm $2^{64}$ Modular Wrap

- **C11 & Cranelift** (`crates/tky-runtime/csrc/tky_rt.c:422-426`): `tky_str_parse_int` delegates to
  `(int64_t)strtoll(data, NULL, 10)`. Values exceeding signed 64-bit bounds **clamp** to `LLONG_MAX`
  (`9223372036854775807`) or `LLONG_MIN` (`-9223372036854775808`) with `ERANGE` ignored; leading C locale whitespace
  (`' '`, `\t`, `\n`, `\r`, `\v`, `\f`) is skipped; trailing non-digits are ignored; empty or non-numeric strings
  silently return `0`.
- **Wasm** (`compiler/codegen_wasm/runtime_stdlib.tky:185-339`): `emitStrParseInt` skips only `' '` (`32`), `\t` (`9`),
  `\n` (`10`), and `\r` (`13`) (`L232-248`), then accumulates digits with wrapping `i64.mul` (`126`, `L316`) and
  `i64.add` (`124`, `L321`) and negates with `0 - acc` (`i64.sub`, `125`, `L335`). Overflow **wraps modulo $2^{64}$**
  instead of clamping, producing completely different 64-bit integers on inputs outside `[-2^63, 2^63 - 1]`.

#### Divergence 5: `rt.todoPanic` / `rt.contractPanic` Native `exit(1)` vs Wasm `unreachable`

- **C11 & Cranelift** (`crates/tky-runtime/csrc/tky_rt.c:3703-3718`, `compiler/codegen_c/codegen_c.tky:993-998`,
  `crates/tky-cranelift-bridge/src/lower.rs:2665-2676`): Writes message + newline to `stderr`, flushes `stderr`, and
  calls `exit(1)` (`tky_rt.c:3713`), terminating cleanly with exit code `1` (no `SIGABRT`, no stack trace, skips Perceus
  leak summary in `tky_main`).
- **Wasm** (`compiler/codegen_wasm/codegen_wasm.tky:1626-1635`): Emits `callFn e.fb e.rt.hostIoEprintln` followed by
  Wasm `unreachable` (`op e.fb 0` at `L1629` and `L1634`), raising an uncatchable `WebAssembly.RuntimeError: unreachable`
  VM trap (mapped to `BridgeError::runtime_trap` -> exit code `1` in `tky-wasmtime-run`, or thrown / converted to
  `Effect.die` in JS wrappers).

#### Divergence 6: `MMatch` Zero-Trap Fallthrough Across All Backends

Across all 6 lowering paths — C11 boxed (`compiler/codegen_c/codegen_c.tky:515, 824-845`), C11 fast
(`codegen_c.tky:1804-1826, 2252`), Cranelift boxed tail & non-tail (`crates/tky-cranelift-bridge/src/lower.rs:1011-1133, 2104-2231`),
Cranelift fast (`fast_lower.rs:1235-1362, 1800-1804`), Wasm boxed (`compiler/codegen_wasm/codegen_wasm.tky:887-890`),
and Wasm fast (`compiler/codegen_wasm/codegen_wasm_fast.tky:1597-1616`) — `MMatch` emits an `if` / `else if` chain with
**no terminal `else` trap**. If static exhaustiveness is bypassed (e.g., via an unsound `tky_unit()` value from an OOB
`array.get` reaching an ADT `match` whose variant tags are all non-zero, or via deserialized MIR), execution silently
falls through with `dst` left at its default zero-initialized `Unit` (`tag = 0, val = 0`).

---

## 2. Native C Runtime (`crates/tky-runtime/csrc/tky_rt.{h,c}`)

### 2.1 All 25 `abort()` Sites in `tky_rt.c`

`tky_rt.h` contains **0** direct `abort()` calls (its 18 checked arithmetic and slab helpers at `tky_rt.h:389-525, 803-822`
call `tky_div_zero_trap()` or `tky_bounds_trap()`). `tky_rt.c` contains **all 25** `abort()` sites:

| #   | `file:line`                             | Function                  | Trigger Condition                                                           | Diagnostic Message (`stderr`)                                | Classification                                                |
| --- | --------------------------------------- | ------------------------- | --------------------------------------------------------------------------- | ------------------------------------------------------------ | ------------------------------------------------------------- |
| 1   | `crates/tky-runtime/csrc/tky_rt.c:152`  | `tky_tls_get` (`L143`)    | `calloc(1, sizeof(TkyTlsState)) == NULL`                                    | `tky_rt: out of memory allocating TLS state`                 | Unavoidable OS OOM boundary                                   |
| 2   | `crates/tky-runtime/csrc/tky_rt.c:231`  | `tky_alloc_obj_inner`     | `size > SIZE_MAX - sizeof(TkyObjMeta)`                                      | `tky_rt: object allocation size overflow`                    | Unavoidable `SIZE_MAX` overflow boundary                      |
| 3   | `crates/tky-runtime/csrc/tky_rt.c:250`  | `tky_alloc_obj_inner`     | `calloc` / `malloc` returns `NULL`                                          | `tky_rt: out of memory allocating %zu bytes`                 | Unavoidable OS OOM boundary                                   |
| 4   | `crates/tky-runtime/csrc/tky_rt.c:323`  | `tky_bounds_trap`         | Out-of-bounds index routed to trap helper                                   | `tky_rt: %s index out of bounds (idx=..., len=...)`          | Language bounds fault (unify policy across backends)          |
| 5   | `crates/tky-runtime/csrc/tky_rt.c:328`  | `tky_div_zero_trap`       | Integer `/ 0`, `% 0`, or signed `MIN / -1` (and C11 `MIN % -1`)             | `tky_rt: integer division or modulo overflow/by zero`        | Operator arithmetic fault (unify `MIN % -1` & Wasm `I8..I32`) |
| 6   | `crates/tky-runtime/csrc/tky_rt.c:546`  | `tky_alloc_aligned64`     | `posix_memalign(&mem, 64, size) != 0 \|\| !mem`                             | `tky_rt: out of memory allocating %zu 64-byte aligned bytes` | Unavoidable OS OOM boundary                                   |
| 7   | `crates/tky-runtime/csrc/tky_rt.c:554`  | `tky_buf_reserve`         | `extra > SIZE_MAX - b->len`                                                 | `tky_rt: buffer capacity overflow`                           | Unavoidable `SIZE_MAX` overflow boundary                      |
| 8   | `crates/tky-runtime/csrc/tky_rt.c:1776` | `tky_closure_call`        | `closure.tag != TKY_TAG_OBJ \|\| !closure.obj \|\| kind != TKY_OBJ_CLOSURE` | `tky_rt: attempted to call non-closure value`                | VM ABI invariant (reachable today via `@pbt.oneOf []`!)       |
| 9   | `crates/tky-runtime/csrc/tky_rt.c:2009` | `tky_env_get_cap_op`      | `cap_slot >= TKY_MAX_CAPS` (`256`)                                          | `tky_rt: invalid capability slot %u`                         | VM ABI invariant (compiler also check-caps `<= 255`)          |
| 10  | `crates/tky-runtime/csrc/tky_rt.c:2018` | `tky_slab_alloc_raw`      | `payload_bytes > SIZE_MAX - 64U - sizeof(TkySlab)`                          | `tky_rt: IBSL Slab allocation size overflow`                 | Unavoidable `SIZE_MAX` overflow boundary                      |
| 11  | `crates/tky-runtime/csrc/tky_rt.c:2024` | `tky_slab_alloc_raw`      | `posix_memalign(&raw, 64, total) != 0 \|\| !raw`                            | `tky_rt: failed to allocate 64-byte aligned IBSL Slab`       | Unavoidable OS OOM boundary                                   |
| 12  | `crates/tky-runtime/csrc/tky_rt.c:2061` | `tky_slab_from_i64_slice` | `len > (SIZE_MAX - 64U - sizeof(TkySlab)) / sizeof(int64_t)`                | `tky_rt: IBSL Slab i64 slice length overflow`                | Unavoidable `SIZE_MAX` overflow boundary                      |
| 13  | `crates/tky-runtime/csrc/tky_rt.c:2451` | `tky_fiber_create`        | `mmap(..., total_size, ...) == MAP_FAILED`                                  | `tky_rt: mmap failed for fiber stack`                        | Unavoidable OS VM/OOM boundary                                |
| 14  | `crates/tky-runtime/csrc/tky_rt.c:2456` | `tky_fiber_create`        | `mprotect(mem, page_size, PROT_NONE) != 0`                                  | `tky_rt: mprotect guard page failed`                         | Unavoidable OS VM guard-page boundary                         |
| 15  | `crates/tky-runtime/csrc/tky_rt.c:2460` | `tky_fiber_create`        | `calloc(1, sizeof(TkyFiber)) == NULL`                                       | _(none — silent `abort()` without `stderr` message)_         | Unavoidable OS OOM boundary (missing diagnostic message)      |
| 16  | `crates/tky-runtime/csrc/tky_rt.c:2578` | `tky_fiber_entry`         | Control returns after `fiber_yield_to_sched(f, PARK_DONE)`                  | _(none — unreachable post-context-switch sentinel)_          | Unreachable VM context-switch invariant                       |
| 17  | `crates/tky-runtime/csrc/tky_rt.c:4548` | `tky_arr_alloc`           | `cap > SIZE_MAX / sizeof(TkyVal)`                                           | `tky_rt: array capacity overflow`                            | Unavoidable `SIZE_MAX` overflow boundary                      |
| 18  | `crates/tky-runtime/csrc/tky_rt.c:4557` | `tky_arr_alloc`           | `calloc(cap, sizeof(TkyVal)) == NULL`                                       | `tky_rt: out of memory allocating array (%zu elements)`      | Unavoidable OS OOM boundary                                   |
| 19  | `crates/tky-runtime/csrc/tky_rt.c:4631` | `tky_array_push`          | `v->cap > (SIZE_MAX / sizeof(TkyVal)) / 2`                                  | `tky_rt: array capacity overflow`                            | Unavoidable `SIZE_MAX` overflow boundary                      |
| 20  | `crates/tky-runtime/csrc/tky_rt.c:4637` | `tky_array_push`          | `realloc(v->data, ncap * sizeof(TkyVal)) == NULL`                           | `tky_rt: out of memory growing array`                        | Unavoidable OS OOM boundary                                   |
| 21  | `crates/tky-runtime/csrc/tky_rt.c:4703` | `tky_array_concat`        | `lb > SIZE_MAX - la \|\| (la + lb) > SIZE_MAX / sizeof(TkyVal)`             | `tky_rt: array concat capacity overflow`                     | Unavoidable `SIZE_MAX` overflow boundary                      |
| 22  | `crates/tky-runtime/csrc/tky_rt.c:4718` | `tky_array_concat`        | `realloc(va->data, ncap * sizeof(TkyVal)) == NULL`                          | `tky_rt: out of memory concatenating array`                  | Unavoidable OS OOM boundary                                   |
| 23  | `crates/tky-runtime/csrc/tky_rt.c:5623` | `tky_mut_array_push_slow` | `v->cap > (SIZE_MAX / sizeof(TkyVal)) / 2`                                  | `tky_rt: mutable array capacity overflow`                    | Unavoidable `SIZE_MAX` overflow boundary                      |
| 24  | `crates/tky-runtime/csrc/tky_rt.c:5629` | `tky_mut_array_push_slow` | `realloc(v->data, ncap * sizeof(TkyVal)) == NULL`                           | `tky_rt: out of memory growing mutable array`                | Unavoidable OS OOM boundary                                   |
| 25  | `crates/tky-runtime/csrc/tky_rt.c:6154` | `tky_slab_alloc_i64`      | `n > (SIZE_MAX - 64U - sizeof(TkySlab)) / sizeof(int64_t)`                  | `tky_rt: IBSL Slab i64 length overflow`                      | Unavoidable `SIZE_MAX` overflow boundary                      |

### 2.2 All 3 `exit(1)` Sites in `tky_rt.c`

1. `crates/tky-runtime/csrc/tky_rt.c:3713` — `tky_todo_panic(TkyVal msg)` (`L3703-3714`), also called directly by
   `tky_contract_panic(TkyVal msg)` (`L3716-3718`) and Cranelift wrappers `tky_cl_todo_panic` / `tky_cl_contract_panic`:
   writes `msg` to `stderr`, flushes `stderr`, and terminates via `exit(1)`.
2. `crates/tky-runtime/csrc/tky_rt.c:3924` — `tky_test_assert_eq(TkyVal a, TkyVal b)` (`L3895-3926`): prints formatted
   inequality failure to `stderr` and calls `exit(1)`.
3. `crates/tky-runtime/csrc/tky_rt.c:3931` — `tky_test_assert_true(bool cond)` (`L3928-3933`): prints
   `TEST ASSERTION FAILED: expected true, got false` to `stderr` and calls `exit(1)`.

_(Note: `tky_sys_exit` / `tky_proc_set_exit_code` at `tky_rt.c:3865-3867` does **not** call C `exit()`; it stores
`code & 0xFF` into `g_tky_exit_code` and returns `TKY_DONE_EXIT` so active fibers unwind cleanly before `main` returns.)_

### 2.3 `tky_schedule_retry` Signed Multiplication UB (`tky_rt.c:3207`)

At `crates/tky-runtime/csrc/tky_rt.c:3206-3207` (inside `tky_schedule_retry`, `L3177-3220`):

```c
int64_t shift = attempt < 30 ? attempt : 30;
delay_ms = s->base_ms * ((int64_t)1 << shift);
```

Although `shift` is clamped to `[0, 30]` (so `(int64_t)1 << shift <= 1073741824` never overflows the shift itself),
`s->base_ms` is an arbitrary user-supplied `int64_t` (`@schedule.exponential baseMs`). Whenever
`s->base_ms > (INT64_MAX >> shift)` (for example, `s->base_ms >= 8589934592` at `attempt >= 30`, or any negative
`s->base_ms < (INT64_MIN >> shift)`), the signed 64-bit multiplication `s->base_ms * ((int64_t)1 << shift)` invokes **C11
signed integer overflow undefined behavior**. By contrast, Wasm `scheduleRetry` (`compiler/codegen_wasm/runtime.tky:4666-4671`)
executes wrapping `i64.mul`, which silently wraps large positive delays into negative numbers and skips sleeping. Both
must saturate cleanly to `INT64_MAX` (and clamp `base_ms < 0` to `0`).

### 2.4 All 71 `malloc` / `calloc` / `realloc` Sites (46 Unchecked + `strdup` + `tky_buf_reserve`)

Of **71** `malloc`/`calloc`/`realloc` calls in `crates/tky-runtime/csrc/tky_rt.c`, **25** check for `NULL` (`L149, L247, L660, L725, L886, L1096, L1138, L1185, L1237, L1298, L1379, L2459, L3727, L3752, L3818, L4554, L4634, L4715, L5626, L6449, L6531, L6647, L6690, L6731, L6801`), while **46** sites lack an immediate `NULL` check (dereferencing `NULL` on OOM or leaking the prior pointer on `ptr = realloc(ptr, ...)`), plus **1** unchecked `strdup` (`L1008`):

| Group                                                                         | Exact Unchecked `tky_rt.c` Line Numbers & Functions                                                                                                                                                                                                                                                                                                                                                                                | Failure Mode on OOM / Overflow                                                                                                                                                                                                                                    |
| ----------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| String splitting (4)                                                          | `L494` (`calloc`), `L505` (`calloc`), `L512` (`realloc`), `L523` (`realloc`) in `tky_str_split`                                                                                                                                                                                                                                                                                                                                    | `NULL` write `elems[...]` segfault; `cap * sizeof(TkyVal)` overflow; `realloc` leaks old `elems`                                                                                                                                                                  |
| Filesystem & env/proc (9 + `strdup`)                                          | `L1000` (`calloc`), `L1006` (`realloc`, plus `L1008` `strdup`), `L1014` (`calloc`) in `tky_fs_list_dir`; `L1044` (`malloc`) in `tky_fs_mkdir_all`; `L1210` (`calloc`) in `tky_env_args`; `L1344, L1345` (`calloc`) in `tky_proc_run`; `L1407, L1408` (`calloc`) in `tky_proc_capture`                                                                                                                                              | `NULL` write segfault (`memcpy(tmp, ...)` at `L1045`, `argv[0]` at `L1346, L1409`, `names[count++]` at `L1008`) instead of returning `IoError`                                                                                                                    |
| Lists & layers (5)                                                            | `L1685` (`calloc`) in `tky_list_map`; `L1910, L1911, L1912, L1913` (`calloc`) in `tky_layer_provide`                                                                                                                                                                                                                                                                                                                               | `NULL` dereference writing `prev_caps[i]` / `results[i]`                                                                                                                                                                                                          |
| Fiber scheduler, timers, zip/all/race/timeout, queues (16)                    | `L2298` (`realloc`) in `timer_heap_push_locked`; `L2805, L2809` (`calloc`) in `tky_fiber_zip`; `L2869, L2873, L2875, L2892` (`calloc`) in `tky_fiber_all`; `L3018, L3022` (`calloc`) in `tky_fiber_race`; `L3090, L3094` (`calloc`) in `tky_clock_timeout`; `L3255` (`realloc`) in `waitlist_push`; `L3427` (`calloc`) in `tky_queue_new`; `L3498` (`calloc`) in `tky_queue_offer`; `L3974, L3975` (`calloc`) in `tky_runtime_run` | `NULL` dereference in multi-worker M:N scheduler (`pthread_mutex_init(&group->mu)` on `NULL` `group`, `wl->data[wl->len++]`, `q->items[...]`)                                                                                                                     |
| Parallel arrays & hash tables (12)                                            | `L5046, L5050, L5052, L5053, L5082` (`calloc`) in `tky_array_parallel_exec`; `L5185` (`calloc`) in `tky_ht_rehash`; `L5275` (`calloc`) in `tky_ht_clone`; `L5309` (`calloc`) in `tky_ht_keys_list`; `L5322, L5332` (`calloc`) in `tky_ht_values_list`; `L5342, L5352` (`calloc`) in `tky_ht_entries_list`                                                                                                                          | `NULL` dereference in parallel chunk dispatch and `Map`/`Set`/`MutableMap`/`MutableSet` rehash/iteration                                                                                                                                                          |
| `tky_buf_reserve` (`L551-573`) & callers (`L925, L3847, L5877, L5891, L6181`) | `tky_buf_reserve` checks `extra > SIZE_MAX - b->len` (`L552`) and delegates allocation to `tky_alloc_aligned64(ncap)` (`L566`), which aborts on OOM (`L546`), without checking `b != NULL` or `ndata != NULL` (`tky_alloc_aligned64(0)` returns `NULL`)                                                                                                                                                                            | Fallible I/O readers `tky_fs_read_bytes` (`L925`) and `tky_io_read_stdin_bytes` (`L3847`) call `tky_buf_reserve` and **hard-`abort()`** on OOM instead of returning `IoError` (inconsistent with `tky_fs_read_file` at `L660` and `tky_io_read_bytes` at `L3818`) |

### 2.5 `tky_slab_get` / `tky_cl_slab_get` Dead Fallback Divergence

- **Inline C11 fast path** (`crates/tky-runtime/csrc/tky_rt.h:803-809, 828-830`), **Cranelift** (`lower.rs:2285`,
  `fast_lower.rs:1929`), and **Wasm** (`codegen_wasm.tky:1214`, `codegen_wasm_fast.tky:747`): `tky_slab_get_obj_inline`
  checks `(uint64_t)idx >= s->len` and **traps** via `tky_bounds_trap("Slab", idx, (int64_t)s->len)` (or Wasm
  `unreachable`).
- **Out-of-line C symbols** (`crates/tky-runtime/csrc/tky_rt.c:2077-2085` `tky_slab_get` and `tky_rt.c:4144-4146`
  `tky_cl_slab_get`): If `idx < 0`, `(uint64_t)idx >= s->len`, `s->elem_size != sizeof(int64_t)`, or `slab_val` is not a
  `TKY_OBJ_SLAB`, **silently returns `0`** instead of calling `tky_bounds_trap`! Any external C/FFI caller linking against
  `tky_slab_get` or `tky_cl_slab_get` observes silent `0` on OOB while compiled `.tky` callers trap.

### 2.6 All Silent OOB / Sentinel / Clamping Fallbacks in `tky_rt.{h,c}`

| Function(s)                                                                             | `file:line`                                           | OOB / Invalid Input Condition                                      | Silent Fallback Behavior                                                                      |
| --------------------------------------------------------------------------------------- | ----------------------------------------------------- | ------------------------------------------------------------------ | --------------------------------------------------------------------------------------------- |
| `tky_str_byte_at`, `tky_str_byte_at_obj_inline`, `tky_str_byte_at_inline`               | `tky_rt.c:396-401`, `tky_rt.h:853-870`                | `obj == NULL`, `idx < 0`, or `idx >= len`                          | Returns `-1`                                                                                  |
| `tky_str_slice`                                                                         | `tky_rt.c:403-415`                                    | `start < 0`, `end < 0`, `start > len`, `end > len`, `start >= end` | Clamps indices to `[0, len]`; returns `""` when `start >= end`                                |
| `tky_str_from_byte`                                                                     | `tky_rt.c:417-420`                                    | `b < 0` or `b > 255`                                               | Silently masks `(char)(b & 0xFF)`                                                             |
| `tky_str_parse_int`                                                                     | `tky_rt.c:422-426`                                    | Empty, non-numeric, trailing garbage, or `int64_t` overflow        | Returns `0` on invalid; clamps to `LLONG_MIN`/`LLONG_MAX` on overflow                         |
| `tky_f64_parse`, `tky_f32_parse`                                                        | `tky_rt.c:6945-6952, 6973-6980`                       | `NULL`, empty, or trailing characters                              | Returns IEEE 754 `NAN`                                                                        |
| `tky_f64_to_{i64,u64,i32,u32}_sat`, `tky_f32_to_{i64,u64,i32,u32}_sat`                  | `tky_rt.h:529-536`, `tky_rt.c:6855-6925`              | `NaN` or out-of-range float                                        | Saturates `NaN -> 0`, out-of-range -> target `[MIN, MAX]` (by design for saturating cast)     |
| `tky_box_tag`, `tky_box_len`, `tky_box_tag_obj_inline`, `tky_box_tag_inline`            | `tky_rt.c:1575-1587`, `tky_rt.h:1098-1100, 1124-1126` | Non-object tag or `obj == NULL`                                    | Returns `0U`                                                                                  |
| `tky_box_get`, `tky_box_get_obj_inline`, `tky_box_get_hdr_obj_inline`                   | `tky_rt.c:1589-1597`, `tky_rt.h:1102-1130`            | Non-object, `obj == NULL`, or `idx >= b->len`                      | Returns `tky_unit()` (`NULL` for `hdr`)                                                       |
| `tky_list_get`                                                                          | `tky_rt.c:1674-1677`                                  | `idx < 0` or `idx >= len`                                          | Returns `tky_unit()` (**type-unsound** when element type `a != Unit`)                         |
| `tky_slab_len`, `tky_slab_get`, `tky_slab_byte_len`                                     | `tky_rt.c:2070-2085, 6165-6169`                       | Non-slab or OOB `idx`                                              | Returns `0` (diverges from `tky_slab_get_obj_inline` trap)                                    |
| `tky_slab_alloc_bytes`, `tky_slab_alloc_i64`                                            | `tky_rt.c:6144-6158`                                  | `byte_len < 0` or `len < 0`                                        | Clamps negative length to `0`                                                                 |
| `tky_array_len`, `tky_array_to_list`                                                    | `tky_rt.c:4566-4574`                                  | Non-array value                                                    | Returns `0` / empty list                                                                      |
| `tky_array_get`, `tky_array_get_obj_inline`, `tky_array_get_i64_obj_inline`             | `tky_rt.c:4576-4580`, `tky_rt.h:960-979`              | `idx < 0` or `idx >= v->len`                                       | Returns `tky_unit()` / `0` (**type-unsound** when `a != Unit`; diverges from Cranelift boxed) |
| `tky_array_set`                                                                         | `tky_rt.c:4652-4671`                                  | `idx < 0` or `idx >= v->len`                                       | Returns retained unchanged `arr` silently                                                     |
| `tky_array_slice`                                                                       | `tky_rt.c:4673-4687`                                  | `start < 0`, `end > n`, `start >= end`                             | Clamps bounds; returns empty array when `start >= end`                                        |
| `tky_mut_array_with_capacity`                                                           | `tky_rt.c:5587-5590`                                  | `cap < 0`                                                          | Clamps negative capacity to `0`                                                               |
| `tky_mut_array_get`, `tky_mut_array_get_obj_inline`, `tky_mut_array_get_i64_obj_inline` | `tky_rt.c:5597-5602`, `tky_rt.h:1001-1020`            | `idx < 0` or `idx >= v->len`                                       | Returns `tky_unit()` / `0` (**type-unsound** when `a != Unit`; diverges from Cranelift boxed) |
| `tky_mut_array_set`, `tky_mut_array_set_obj_inline`, `tky_mut_array_set_i64_obj_inline` | `tky_rt.c:5604-5614`, `tky_rt.h:1032-1056`            | `idx < 0` or `idx >= v->len`                                       | Silent no-op (diverges from Cranelift boxed)                                                  |
| `tky_mut_buf_with_capacity`, `tky_mut_buf_resize_zero`                                  | `tky_rt.c:5851-5857, 6176-6185`                       | `cap < 0` or `new_len < 0`                                         | Clamps negative capacity/length to `0`                                                        |
| `tky_mut_buf_byte_at`, `tky_mut_buf_byte_at_obj_inline`                                 | `tky_rt.c:5864-5869`, `tky_rt.h:881-887`              | `idx < 0` or `idx >= b->len`                                       | Returns `0` (indistinguishable from NUL byte `0x00`; diverges from Cranelift boxed)           |
| `tky_mut_buf_set_byte`, `tky_mut_buf_set_byte_obj_inline`                               | `tky_rt.c:5871-5874`, `tky_rt.h:894-900`              | `idx < 0` or `idx >= b->len`                                       | Silent no-op (diverges from Cranelift boxed); masks `val & 0xFF`                              |
| `tky_mut_buf_slice`                                                                     | `tky_rt.c:5896-5904`                                  | `start < 0`, `end > n`, `start >= end`                             | Clamps bounds; returns `""` when `start >= end`                                               |
| `tky_mut_buf_index_of_byte_obj_inline`                                                  | `tky_rt.h:931-945`                                    | `from < 0`, `from >= n`, or not found                              | Clamps `from < 0` to `0`; normalizes `byte_val mod 256`; returns `-1` when not found          |

---

## 3. Cranelift Backend Bridge (`crates/tky-cranelift-bridge`)

### 3.1 All 4 `.trap(...)` IR Sites

All 4 Cranelift `.trap(...)` instructions serve as unreachable post-call terminators immediately following a `call` to a
`_Noreturn` C trap helper (`tky_div_zero_trap` or `tky_bounds_trap`), so the runtime abort always prints the `tky_rt`
diagnostic before terminating:

1. `crates/tky-cranelift-bridge/src/fast_lower.rs:99` — `TrapCode::user(1)` after `call(trap_fref, &[])`
   (`tky_div_zero_trap`) on `rhs == 0` in `emit_checked_div_mod`.
2. `crates/tky-cranelift-bridge/src/fast_lower.rs:118` — `TrapCode::user(1)` after `call(trap_fref, &[])`
   (`tky_div_zero_trap`) on `lhs == i64::MIN && rhs == -1` (when `!nonzero_only`) in `emit_checked_div_mod`.
3. `crates/tky-cranelift-bridge/src/fast_lower.rs:156` — `TrapCode::user(2)` after
   `call(trap_fref, &[kind_ptr, idx, len])` (`tky_bounds_trap`) on `idx >=_u len` in `emit_bounds_check`.
4. `crates/tky-cranelift-bridge/src/lower.rs:4617` — `TrapCode::user(1)` inside `emit_num_div_trap` (`L4612-4618`) after
   calling `tky_div_zero_trap` for fixed-width `MNumBinary` `Div`/`Mod`.

### 3.2 All 8 `sdiv` / `udiv` / `srem` / `urem` Sites

Every integer division/remainder instruction in `tky-cranelift-bridge` is preceded by explicit zero-divisor and signed
`MIN / -1` branching (no unguarded hardware `SIGFPE` / Cranelift division trap can fire):

1. `crates/tky-cranelift-bridge/src/fast_lower.rs:127` — `builder.ins().sdiv(lhs, rhs)` (64-bit `Int`, guarded by `rhs == 0` at `L93` and `i64::MIN / -1` at `L109`).
2. `crates/tky-cranelift-bridge/src/fast_lower.rs:129` — `builder.ins().srem(lhs, rhs)` (64-bit `Int`, guarded by `rhs == 0` at `L93` and `i64::MIN % -1` at `L109`; note `nonzero_only=true` returns `0` on `i64::MIN % -1` while `nonzero_only=false` traps at `L111-123`!).
3. `crates/tky-cranelift-bridge/src/lower.rs:4774` — `self.builder.ins().sdiv(aw, bw)` (fixed-width signed `I8..I64`, guarded by `bw == 0` at `L4748` and `aw == min_val && bw == -1` at `L4762`).
4. `crates/tky-cranelift-bridge/src/lower.rs:4776` — `self.builder.ins().srem(aw, bw)` (fixed-width signed `I8..I64`, guarded by `bw == 0` at `L4748` and `is_ovf -> 0` at `L4767-4769` — diverges from C11 `tky_mod_i*_checked` and `fast_lower.rs:115`, which trap on `MIN % -1`!).
5. `crates/tky-cranelift-bridge/src/lower.rs:4783` — `self.builder.ins().udiv(aw, bw)` (fixed-width unsigned `U8..U64`, guarded by `bw == 0` at `L4748`).
6. `crates/tky-cranelift-bridge/src/lower.rs:4785` — `self.builder.ins().urem(aw, bw)` (fixed-width unsigned `U8..U64`, guarded by `bw == 0` at `L4748`).
7. `crates/tky-cranelift-bridge/src/simd_lower.rs:324` — `self.builder.ins().sdiv(a, ov_b)` (scalarized signed SIMD lane division with `ov_b = 1` when `b == 0` or `a == MIN && b == -1`, selecting `0` / `MIN`).
8. `crates/tky-cranelift-bridge/src/simd_lower.rs:327` — `self.builder.ins().udiv(a, safe_b)` (scalarized unsigned SIMD lane division with `safe_b = 1` when `b == 0`, selecting `0`).

### 3.3 All 3 SIMD Shift Sites

In `crates/tky-cranelift-bridge/src/simd_lower.rs:807-813` (`WireStmt::SimdShift`):

1. `crates/tky-cranelift-bridge/src/simd_lower.rs:810` — `WireSimdShiftOp::Shl => self.builder.ins().ishl(v, amt_i32)`
2. `crates/tky-cranelift-bridge/src/simd_lower.rs:811` — `WireSimdShiftOp::Sshr => self.builder.ins().sshr(v, amt_i32)`
3. `crates/tky-cranelift-bridge/src/simd_lower.rs:812` — `WireSimdShiftOp::Ushr => self.builder.ins().ushr(v, amt_i32)`

Cranelift masks vector shift counts modulo `(lane_bits - 1)`, matching pure `.tky` `@simd.*Shl`/`*Shr`
(`std/simd/int_ops.tky:140-149`) and WebAssembly SIMD128 shifts (`wasm_simd.tky:277-302`), so negative or oversized
shift counts never trap or trigger hardware UB.

### 3.4 All 8 Structural `unreachable!()` Sites

All 8 `unreachable!()` sites in `tky-cranelift-bridge` sit on inner sub-matches already narrowed by an enclosing outer
`match` arm or pre-validated MIR invariant:

1. `crates/tky-cranelift-bridge/src/fast_lower.rs:1822` — inner `match op` inside `BinOp::Add | BinOp::Sub | BinOp::Mul`.
2. `crates/tky-cranelift-bridge/src/fast_lower.rs:1842` — inner `match op` inside `BinOp::Lt | BinOp::Le | BinOp::Gt | BinOp::Ge`.
3. `crates/tky-cranelift-bridge/src/fast_lower.rs:1853` — inner `match op` inside `BinOp::And | BinOp::Or`.
4. `crates/tky-cranelift-bridge/src/lower.rs:1519` — inner `match op` inside `BinOp::Add | BinOp::Sub | BinOp::Mul` (boxed `lower_stmt`).
5. `crates/tky-cranelift-bridge/src/lower.rs:1531` — inner `match op` inside `BinOp::Lt | BinOp::Le | BinOp::Gt | BinOp::Ge` (boxed `lower_stmt`).
6. `crates/tky-cranelift-bridge/src/lower.rs:1543` — inner `match op` inside `BinOp::And | BinOp::Or` (boxed `lower_stmt`).
7. `crates/tky-cranelift-bridge/src/lower.rs:5084` — `ForeignTy::SlabInt | ForeignTy::Val => unreachable!()` in C-foreign return decoding (however, if malformed wire JSON supplies `SlabInt` or `Val` as a `CallForeign` return type, this panics the compiler subprocess instead of returning `Err(String)`!).
8. `crates/tky-cranelift-bridge/src/simd_lower.rs:253` — `_ => unreachable!()` inside `lower_simd_sat_32_64` called exclusively for `AddSat` / `SubSat`.

### 3.5 Non-Test `.unwrap()` (47) and `.expect()` (7) Sites, Plus CLI `process::exit(1)` (8)

- **Non-test `panic!()`**: **0** across all files in `crates/tky-cranelift-bridge`.
- **Non-test `.unwrap()` (47 total)**:
  - **4** constant trap-code constructors `TrapCode::user(1).unwrap()` / `TrapCode::user(2).unwrap()`
    (`fast_lower.rs:99, 118, 156`; `lower.rs:4617`) — non-zero constants `1` and `2` are always `Some`.
  - **43** SSA variable / stack-slot table lookups `self.local_vars[id].unwrap()` and `self.val_slots[id].unwrap()` in
    `crates/tky-cranelift-bridge/src/fast_lower.rs` (`L528, 530, 534, 538, 547, 556, 558, 569, 571, 606, 621, 630, 643, 655, 677, 682, 698, 707, 712, 736, 739, 742, 748, 760, 762, 768, 796, 804, 822, 833, 837, 842, 850, 877, 1115, 1123, 1413, 1417, 1441, 1448, 1497, 1673, 2192`). Each relies on `local_tys[id]` matching the pre-allocated slot table; out-of-range or mismatched `MirFnFastMeta` in wire JSON would panic instead of returning `Result::Err`.
- **Non-test `.expect(...)` (7 total)**:
  - `crates/tky-cranelift-bridge/src/lower.rs:906, 907, 1214, 1215, 1216, 1217, 1255` — unwrapping `tail_args_slot`,
    `tail_reset_blk`, `tail_loop_blk`, and `cur_params_slot` when `has_tco` is active.
- **CLI `process::exit(1)` (8 total)** in `crates/tky-cranelift-bridge/src/bin/tky-cranelift-emit.rs`:
  - `L73` (CLI flag parse error), `L80` (`--batch` odd/empty positional count), `L90` (`--batch` ISA creation error),
    `L100` (`--batch` JSON read error), `L105` (`--batch` object emission error), `L140` (`--batch-stdin` error), `L147`
    (single-unit positional count `!= 2`), `L157` (single-unit JSON read or object emission error).

---

## 4. C11 Code Generation (`compiler/codegen_c/`)

### 4.1 Checked Division & Modulo Helpers

- **64-bit `Int`** (`compiler/codegen_c/codegen_c.tky:247-248, 265-266, 1611-1616`):
  - Default `MBinary OpDiv` / `OpMod` emits `tky_div_i64_checked` / `tky_mod_i64_checked` (`tky_rt.h:389-402`), checking
    both `b == 0` (trap) and `a == INT64_MIN && b == -1` (trap).
  - Proof-guided `MBinarySafe OpDiv` / `OpMod` emits `tky_div_i64_nonzero` / `tky_mod_i64_nonzero` (`tky_rt.h:406-418`),
    which still traps on `b == 0` as a defense-in-depth guard and returns `INT64_MIN` / `0` without C11 UB on
    `INT64_MIN / -1` and `INT64_MIN % -1` (notably, if PGO emits `MBinarySafe` after proving only `b != 0` without proving
    `!(a == INT64_MIN && b == -1)`, `tky_div_i64_nonzero` at `tky_rt.h:410` and `fast_lower.rs:109` wrap `INT64_MIN / -1`
    to `INT64_MIN` rather than trapping).
- **Fixed-width integers `I8..U64`** (`compiler/codegen_c/codegen_c_numeric.tky:116-130`):
  - Always emits `tky_div_{i8,i16,i32,i64,u8,u16,u32,u64}_checked` and `tky_mod_{...}_checked` (`tky_rt.h:389-525`).
  - As noted in Section 1.2 (Divergence 2), `tky_mod_i{8,16,32,64}_checked` traps on `MIN % -1`, whereas Cranelift
    `lower.rs:4767-4769` and Wasm `i64.rem_s` return `0`.

### 4.2 UB-Free Two's-Complement Arithmetic via Unsigned Casts

- `compiler/codegen_c/codegen_c.tky:244-246` (`OpAdd`, `OpSub`, `OpMul`), `L477` (`OpNeg`), `L2192` (fast `OpNeg`), and
  `compiler/codegen_c/codegen_c_numeric.tky:87-115` (`MNumUnary OpNeg`, `MNumBinary OpAdd`/`OpSub`/`OpMul` across
  `I8..I64`): Every signed integer addition, subtraction, multiplication, and negation casts operands to the matching
  unsigned C integer type (`uint64_t` / `uint32_t`), performs defined modulo-$2^N$ unsigned arithmetic, and casts back
  to the target signed width. Zero C11 signed arithmetic overflow UB exists in generated C expressions.

### 4.3 `MMatch` Zero-Trap Fallthrough

- `compiler/codegen_c/codegen_c.tky:515, 824-845` (`emitMatchArms`) and `codegen_c.tky:1804-1826, 2252`
  (`emitFastMatchArms` / `emitFastMatchArmsTail` at `L1828-1865`): Emits `if (...) { ... } else if (...) { ... }` with no
  final `else { tky_unreachable_trap(); }`, silently leaving `v[dst]` at `tky_unit()` (`0` / `false` / `NULL` in fast C)
  if all conditions fail.

### 4.4 `MSimdBinary SBinDiv` and `MSimdLoad` / `MSimdStore` Gaps

- `compiler/codegen_c/codegen_c.tky:610-616` (`emitSimdBinaryC` `SBinDiv`): Traps via `tky_div_i64_checked` on zero lane
  divisors (diverging from Cranelift and `std/simd` total `0` lane result) and casts unsigned `VU64x2` lanes to signed
  `int64_t` before dividing.
- `compiler/codegen_c/codegen_c.tky:624-628` (`emitSimdLoadC` / `emitSimdStoreC`): Emits unguarded 16-byte `memcpy` at
  `simdBufPtrC(bk, buf) + v[off].i64` without checking `off >= 0`, `off + 16 <= byte_len`, or `ptr != NULL`.

---

## 5. WebAssembly Code Generation & JS Wrappers (`compiler/codegen_wasm/`, `compiler/wasm_cm/`)

### 5.1 All 5 Wasm `unreachable` (`0x00`) Sites

1. `compiler/codegen_wasm/codegen_wasm.tky:1214` — `emitWasmInlineSlabGet` (boxed tier): traps when `!unchecked` and
   `idx >=_u slab.len` (`i64.ge_u`, opcode `90`).
2. `compiler/codegen_wasm/codegen_wasm.tky:1629` — `emitWasmBuiltin` `"rt.todoPanic"`: prints panic string via
   `hostIoEprintln` and traps with `unreachable`.
3. `compiler/codegen_wasm/codegen_wasm.tky:1634` — `emitWasmBuiltin` `"rt.contractPanic"`: prints contract failure via
   `hostIoEprintln` and traps with `unreachable`.
4. `compiler/codegen_wasm/codegen_wasm_fast.tky:747` — `"slab.get"` (scalar fast tier): traps when `!unchecked` and
   `idx >=_u slab.len` (`i64.ge_u`, opcode `90`).
5. `compiler/codegen_wasm/runtime.tky:661` — bump/free-list linear-memory allocator (`rt.allocRaw`): traps with
   `unreachable` when `memory.grow` returns `-1` (physical Wasm linear-memory OOM).

### 5.2 All 10 `div_s` / `div_u` / `rem_s` / `rem_u` Sites

| #   | `file:line`                                          | Opcode(s)                                 | Context                                       | Trap & Overflow Behavior                                                                    |
| --- | ---------------------------------------------------- | ----------------------------------------- | --------------------------------------------- | ------------------------------------------------------------------------------------------- |
| 1   | `compiler/codegen_wasm/codegen_wasm.tky:453`         | `127` (`i64.div_s`)                       | Boxed 64-bit `Int` `OpDiv`                    | Hardware Wasm trap on `rhs == 0` or `INT64_MIN / -1`                                        |
| 2   | `compiler/codegen_wasm/codegen_wasm.tky:458`         | `129` (`i64.rem_s`)                       | Boxed 64-bit `Int` `OpMod`                    | Hardware Wasm trap on `rhs == 0`; returns `0` on `INT64_MIN % -1` (diverges from C11 trap!) |
| 3   | `compiler/codegen_wasm/codegen_wasm_fast.tky:575`    | `127` (`i64.div_s`)                       | Fast 64-bit `Int` `OpDiv`                     | Hardware Wasm trap on `rhs == 0` or `INT64_MIN / -1`                                        |
| 4   | `compiler/codegen_wasm/codegen_wasm_fast.tky:580`    | `129` (`i64.rem_s`)                       | Fast 64-bit `Int` `OpMod`                     | Hardware Wasm trap on `rhs == 0`; returns `0` on `INT64_MIN % -1` (diverges from C11 trap!) |
| 5   | `compiler/codegen_wasm/codegen_wasm_numeric.tky:224` | `127` / `128` (`i64.div_s` / `i64.div_u`) | Fixed-width `I8..U64` `OpDiv`                 | Traps on `rhs == 0` and `I64::MIN / -1`, **silently wraps** `I8`/`I16`/`I32` `MIN / -1`!    |
| 6   | `compiler/codegen_wasm/codegen_wasm_numeric.tky:228` | `129` / `130` (`i64.rem_s` / `i64.rem_u`) | Fixed-width `I8..U64` `OpMod`                 | Traps on `rhs == 0`; returns `0` on `I8..I64` `MIN % -1` (diverges from C11 trap!)          |
| 7   | `compiler/codegen_wasm/runtime.tky:1801`             | `130` (`i64.rem_u`)                       | `intToStr` decimal formatting (`uval %_u 10`) | Constant divisor `10` (cannot trap)                                                         |
| 8   | `compiler/codegen_wasm/runtime.tky:1819`             | `128` (`i64.div_u`)                       | `intToStr` decimal formatting (`uval /_u 10`) | Constant divisor `10` (cannot trap)                                                         |
| 9   | `compiler/codegen_wasm/runtime.tky:1896`             | `130` (`i64.rem_u`)                       | `u64ToStr` decimal formatting (`uval %_u 10`) | Constant divisor `10` (cannot trap)                                                         |
| 10  | `compiler/codegen_wasm/runtime.tky:1912`             | `128` (`i64.div_u`)                       | `u64ToStr` decimal formatting (`uval /_u 10`) | Constant divisor `10` (cannot trap)                                                         |

### 5.3 All Shift Sites (6 Core Wasm + 2 SIMD128 Shift Emitters)

WebAssembly defines all scalar and SIMD shifts modulo bit-width (`& 31`, `& 63`, or `& (lane_bits - 1)`), so no shift
traps at the Wasm ISA level:

1. `compiler/codegen_wasm/runtime.tky:578` — `op b 116` (`i32.shl` by constant `1` in allocator size-class check).
2. `compiler/codegen_wasm/runtime.tky:642` — `op b 116` (`i32.shl` by constant `16`: `memory.size << 16` byte count).
3. `compiler/codegen_wasm/runtime.tky:655` — `op b 118` (`i32.shr_u` by constant `16`: `(bytes + 65535) >>_u 16` pages).
4. `compiler/codegen_wasm/runtime.tky:4669` — `op b 134` (`i64.shl` in `scheduleRetry`: `1i64 << shift` with `shift <= 30`, followed by wrapping `i64.mul` at `L4670` — lacks overflow saturation!).
5. `compiler/codegen_wasm/runtime_collections.tky:92` — `op b 136` (`i64.shr_u` by constant `32` in 64-bit hash mixer).
6. `compiler/codegen_wasm/runtime_collections.tky:116` — `op b 136` (`i64.shr_u` by constant `32` in float-bits hash mixer).
7. `compiler/simd_opt/wasm_simd.tky:277-288` — `emitSimdShl` (`0xFD` opcodes `107, 139, 171, 203` for `i8x16..i64x2.shl`; plus internal self-test helper uses at `wasm_simd.tky:460, 495`).
8. `compiler/simd_opt/wasm_simd.tky:290-302` — `emitSimdShr` (`0xFD` opcodes `108/109, 140/141, 172/173, 204/205` for signed/unsigned `i8x16..i64x2.shr_{s,u}`).

### 5.4 64-Bit `i32.wrap_i64` (`167`) Truncation Bugs

Across `compiler/codegen_wasm/*.tky`, `op ... 167` (`i32.wrap_i64`) appears **159** times. Most unwrap 32-bit Wasm linear
memory pointers or boolean flags stored in 64-bit `vVal` slots, or truncate `F32` bit patterns and normalized narrow ints
after 64-bit range checks (`i64.lt_u`, opcode `84`). However, **13 sites truncate user-supplied 64-bit `Int` indices,
counts, capacities, or byte offsets to 32 bits BEFORE bounds or capacity validation**, causing silent $2^{32}$ aliasing
in Wasm32:

1. **`list.get` index truncation before bounds check (2 sites)** (`codegen_wasm.tky:1580` and
   `codegen_wasm_fast.tky:1137`): Truncates 64-bit `idx` via `i32.wrap_i64` before calling
   `rt.boxGet(tag, val, idx32, outPtr)`. Passing `idx = 4294967296` ($2^{32}$) wraps `idx32` to `0` and **returns element
   `0` of a non-empty list instead of OOB**!
2. **Out-of-line runtime index helpers `emitArrSetInPlace`, `emitArrGet`, `emitArrGetOpt`, and `emitMutBufByteAt`
   (4 sites)** (`runtime_collections.tky:731, 785, 838, 3743`): Each helper checks `idx < 0` in `i64` (`i64.lt_s`), then
   immediately executes `op b 167` (`i32.wrap_i64`) **before** comparing `idx32 >=_u len` (`op b 79`)! For
   `idx = 4294967296` ($2^{32}$), `idx >= 0` passes and `idx32` wraps to `0`, reading or overwriting element/byte `0` —
   even inside total `array.getOpt` (`emitArrGetOpt` at `runtime_collections.tky:838`), which returns `Some(arr[0])`
   instead of `None`!
3. **`array.tabulate` count truncation (1 site)** (`runtime_collections.tky:1471` in `emitArrTabulate`): Checks `n <= 0`
   in `i64` (`L1451-1454`), then truncates `n` via `op b 167` (`L1471`) before `rt.arrAlloc`, aliasing `n = 4294967296`
   to an empty array `0`.
4. **`mutableArray.withCapacity` & `mutableBuffer.withCapacity` capacity truncation (4 sites)**
   (`codegen_wasm.tky:2157, 2327` and `codegen_wasm_fast.tky:1076, 1147`): Truncates 64-bit `cap` via `i32.wrap_i64`
   before `rt.arrAlloc` / `rt.mutBufNew`, so `cap = 4294967296` wraps to `0` and `cap = 2147483648` wraps to signed
   `-2147483648` (clamped to `0` in `emitMutBufNew` and trapping or mis-sizing `rt.arrAlloc`).
5. **`MSimdLoad` / `MSimdStore` `emitSimdAddrWasm` byte-offset truncation (2 sites)** (`codegen_wasm.tky:1032, 1041`):
   Wraps 64-bit `byteOffset` with `i32.wrap_i64` (`167`) with zero bounds or negative-offset check (`off = -16` wraps to
   `0xFFFFFFF0`, adding modulo $2^{32}$ in `i32.add` to read or corrupt linear memory 16 bytes _before_ `base_ptr`!).

### 5.5 `emitStrParseInt` Divergence (`runtime_stdlib.tky:185-339`)

Documented in Section 1.2 (Divergence 4): wraps modulo $2^{64}$ on overflow (`L314-322, 333-336`) rather than clamping to
`[INT64_MIN, INT64_MAX]` like C11 `strtoll`, omits `\v` (`11`) and `\f` (`12`) from leading whitespace (`L232-248`), and
silently returns `0` on empty/non-numeric strings.

### 5.6 All JS Wrapper `throw` / `abort` / `process.exit` / `Effect.die` Sites (43 Total Hits Across 3 Emitters)

| Emitter File                                                       | Construct                | Exact Line Numbers & Purpose                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                   |
| ------------------------------------------------------------------ | ------------------------ | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `compiler/codegen_wasm/js_wrapper.tky` (`wasm-jspi` / `web`)       | `throw` (15)             | `L626` (unknown Effect capability), `L632` (missing service op), `L713` (malformed HTTP frame), `L721` (malformed HTTP string length), `L1822` (rethrow host error), `L1837` (`@test.assertEq` failure), `L1839` (`@test.assertTrue` failure), `L1849` (missing Wasm export), `L1911` (rethrow host error post-run), `L1913` (uncaught Tsukuyomi error in raw JS promise API), `L1914` (interrupted fiber), `L1920` (missing Wasm export), `L1958` (uncaught error in sync helper), `L2197` (missing V8 JSPI `WebAssembly.promising`/`Suspending`), `L2343` (unsupported JS value in Wasm ABI) |
| `compiler/codegen_wasm/js_wrapper.tky`                             | `controller.abort()` (2) | `L752, L754` (`AbortController` cancellation on fiber interrupt during `fetch`)                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                |
| `compiler/codegen_wasm/js_wrapper.tky`                             | `Effect.die` (1)         | `L2033` (`resume(Effect.die(res.err))` on unexpected Wasm trap / defect inside Effect wrapper)                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                 |
| `compiler/codegen_wasm/js_wrapper.tky`                             | `process.exit` (2)       | `L2097` (`process.exit(2)` on Perceus RC leak `live_allocations !== 0n`), `L2100` (`process.exit(code)` on non-zero guest exit code)                                                                                                                                                                                                                                                                                                                                                                                                                                                           |
| `compiler/wasm_cm/core_js_wrapper.tky` (`wasm-core --emit-js`)     | `throw` (11)             | `L715` (unsupported JS ABI value), `L728` (unknown capability), `L733` (missing capability op), `L945, L947, L948, L949, L950` (`syncOnlyError` on `clock_sleep_ms`, `fiber_fork`, `fiber_join`, `fiber_zip`, `fiber_all`), `L960` (`syncOnlyError` on async Promise returned by capability), `L969` (`@test.assertEq` failure), `L970` (`@test.assertTrue` failure)                                                                                                                                                                                                                           |
| `compiler/wasm_cm/core_js_wrapper.tky`                             | `Effect.die` (2)         | `L986` (missing Wasm export), `L1004` (unexpected Wasm runtime trap / host exception)                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                          |
| `compiler/wasm_cm/core_js_wrapper.tky`                             | `process.exit` (2)       | `L1087` (`process.exit(2)` on Perceus RC leak), `L1089` (`process.exit(code)` on non-zero guest exit code)                                                                                                                                                                                                                                                                                                                                                                                                                                                                                     |
| `compiler/wasm_cm/asyncify.tky` (`wasm-core --asyncify --emit-js`) | `throw` (5)              | `L615` (Asyncify suspension outside active fiber), `L619` (rethrow `exec.resumeError`), `L809` (`@test.assertEq` failure), `L810` (`@test.assertTrue` failure), `L819` (missing Asyncify export)                                                                                                                                                                                                                                                                                                                                                                                               |
| `compiler/wasm_cm/asyncify.tky`                                    | `Effect.die` (2)         | `L829` (missing Wasm export), `L860` (unexpected Wasm runtime trap / defect)                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                   |
| `compiler/wasm_cm/asyncify.tky`                                    | `process.exit` (1)       | `L904` (`process.exit(2)` on Perceus RC leak; omits the non-zero `mod.exitCode()` forwarding check present at `js_wrapper.tky:2100` and `core_js_wrapper.tky:1089`)                                                                                                                                                                                                                                                                                                                                                                                                                            |

---

## 6. Wasmtime Runner & Optional Rust Bridges (`crates/tky-*-bridge`)

### 6.1 Zero Production `panic!()` / `.unwrap()` / `.expect()` Across All 7 Bridge Crates

Direct scan across every non-test `.rs` module in all 7 bridge crates confirms **zero** production `panic!()`,
`unreachable!()`, `todo!()`, `unimplemented!()`, `.unwrap()`, or `.expect()` calls (every hit in `tky-clipboard-bridge`,
`tky-ui-layout-bridge`, and `tky-unkernel-bridge` resides strictly inside `#[cfg(test)] mod tests`):

| Crate                         | Non-Test Files                                                                                                               | Prod `panic!` / `unreachable!` | Prod `.unwrap()` / `.expect()` | C-ABI Null-Pointer & Boundary Guards                                                                                                                                                                         |
| ----------------------------- | ---------------------------------------------------------------------------------------------------------------------------- | ------------------------------ | ------------------------------ | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| `crates/tky-wasmtime-bridge`  | `lib.rs`, `engine.rs`, `tky_abi.rs`, `core_runner.rs`, `component_runner.rs`, `plugin_sandbox.rs`, `bin/tky_wasmtime_run.rs` | **0**                          | **0**                          | `cstr_arg` / `tky_wasmtime_free_string` check `.is_null()` (`lib.rs:73, 174, 202, 207, 239, 244, 283`); Wasm linear-memory accesses validate bounds via `Memory::read`/`write` + fuel & memory `StoreLimits` |
| `crates/tky-sqlite-bridge`    | `src/lib.rs` (`L1-635` prod)                                                                                                 | **0**                          | **0**                          | Checks `.is_null()` on all C-string / error-buffer / slab pointers (`lib.rs:274, 301`) and returns structured JSON/status error codes                                                                        |
| `crates/tky-tls-bridge`       | `lib.rs`, `client.rs`, `server.rs`, `proxy.rs`, `h2_guard.rs`, `security.rs`, `tls_roots.rs`                                 | **0**                          | **0**                          | Checks `.is_null()` on `err_buf`, `ptr`, `out_json`, and `tky_tls_free_string` (`lib.rs:78, 96, 123, 156, 398`); returns `STATUS_ERR` + error payload                                                        |
| `crates/tky-clipboard-bridge` | `src/lib.rs` (`L1-98` prod)                                                                                                  | **0**                          | **0**                          | `tky_clipboard_set_text` checks `text_ptr.is_null()` (`lib.rs:82`) and returns JSON error envelope                                                                                                           |
| `crates/tky-ui-layout-bridge` | `lib.rs`, `layout.rs`, `raster.rs`, `icon_resize.rs`                                                                         | **0**                          | **0**                          | Checks `.is_null()` and `TKY_OBJ_SLAB` layout (`lib.rs:151, 182`); returns `-1` / error codes on invalid handles or slab lengths                                                                             |
| `crates/tky-unkernel-bridge`  | `src/lib.rs` (`L1-1116` prod)                                                                                                | **0**                          | **0**                          | Checks `ptr.is_null()` in `read_cstr` (`lib.rs:73`) across all 12 `extern "C"` entrypoints (`L883-1115`); returns JSON `{"ok":false,"error":...}`                                                            |
| `crates/tky-ibex-bridge`      | `src/lib.rs` (`L1-813` prod)                                                                                                 | **0**                          | **0**                          | Checks `.is_null()` on `ctx_ptr`, `out`, `argv`, `arg_tys`, `caps`, `ops`, `param_tys`, and `TKY_OBJ_SLAB` (`lib.rs:159, 171, 194, 386, 427, 600, 607, 678, 765-781`), returning `TKY_DONE_ERR`              |

_(Note: none of the Rust `extern "C"` entrypoints currently wrap their bodies in `std::panic::catch_unwind`; if a
third-party dependency ever panicked internally, unwinding across `extern "C"` would abort/UB. Adding `catch_unwind` at
FFI boundaries where third-party crates run is a low-cost defense-in-depth hardening.)_

### 6.2 `tky_wasmtime_run.rs` CLI Exit Codes (`crates/tky-wasmtime-bridge/src/bin/tky_wasmtime_run.rs`)

- `ExitCode::SUCCESS` (`0`): `--help` (`L130`), clean `wasm-core` completion with `live_allocations == 0` and
  `exit_code == 0` (`L172`), clean `wasm-cm` completion with `live_allocations == 0` (`L191`), clean `--check-plugin`
  completion (`L207`).
- `ExitCode::from(1)`: runtime trap / compile error / invalid input in `wasm-core` (`L176`), `wasm-cm` error or RC leak
  (`L195`), `--check-plugin` sandbox violation or trap (`L211`), or out-of-`u8`-range guest `resp.exit_code` fallback via
  `u8::try_from(resp.exit_code).unwrap_or(1)` (`L170`).
- `ExitCode::from(2)`: CLI argument error (`L135`) or `wasm-core` Perceus RC leak (`resp.live_allocations != 0` at
  `L165-167`, matching native `tky_main` and JS wrapper exit code `2`; note `wasm-cm` leak at `L183-189` exits `1`
  instead of `2`).

### 6.3 `core_runner.rs` Sequential Single-Fiber Host Stubs

In `crates/tky-wasmtime-bridge/src/core_runner.rs`, `wasm-core` modules run on a single Wasm linear stack without stack
switching, so concurrency host imports execute sequentially rather than concurrently:

1. `fiber_fork` (`core_runner.rs:505-545`) & `fiber_join` (`L547-595`): `fiber_fork` records the deferred thunk in
   `CoreHostState::forked_fibers` without starting it; `fiber_join` executes `run_child_thunk` lazily at join time (and a
   second `fiber_join` on the same handle returns `TKY_DONE_CANCELLED` instead of replaying the completed outcome).
2. `fiber_zip` (`core_runner.rs:619-704`): Runs `left` to completion before starting `right` sequentially.
3. `fiber_all` (`core_runner.rs:706-824`): Evaluates every thunk sequentially before checking `first_err` (does not
   short-circuit remaining fibers on first error).
4. `fiber_race` (`core_runner.rs:826-851`): Unconditionally runs **only** the left thunk `(l_tag, l_val)` and completely
   ignores `(_r_tag, _r_val)`.
5. `clock_timeout` (`core_runner.rs:853-879`): Runs the child thunk synchronously to completion first, and only checks
   `started.elapsed() > Duration::from_millis(ms as u64)` _after_ it finishes (cannot preempt a blocked/long computation).
6. `call_js_closure` (`core_runner.rs:881-907`): Stubs out JS callback invocation by writing `TKY_TAG_UNIT` and returning
   `TKY_DONE_OK` instead of returning an unsupported-host error.

---

## 7. Self-Hosted Compiler Totality & Verification Gaps (`compiler/`)

### 7.1 Pattern-Matrix `match` Exhaustiveness (`TKY-TYPE-003`) & `StmtLet` Refutable-Pattern Gap

- **`EMatch` exhaustiveness** (`compiler/types/checker.tky:2962-2978`): `checkMatch` builds a pattern matrix via
  `armsToPatMatrix` (`L2971`) and runs `findMissingWitness` (`L2972`). Non-exhaustive matches on ADTs, `Bool`, `Unit`,
  tuples, records, and open domains (`Int`, `String`, fixed-width numbers without a wildcard) emit hard type error
  **`TKY-TYPE-003`**.
- **CRITICAL GAP — `StmtLet` refutable pattern accepted without exhaustiveness or runtime check**:
  1. **Typechecker** (`compiler/types/checker.tky:1704-1709`, inside `checkStmts` at `L1697-1716`): `| @syn.StmtLet pat val ->`
     calls `bindPattern ctx u curPkg imports pat rvt locals` (`L1708`) without checking whether `pat` is irrefutable or
     running `findMissingWitness` (`[ [pat] ]` against `[rvt]`). Thus `let Some x = opt`, `let 42 = n`, `let true = b`,
     and `let "ok" = s` all pass `tky check` with **zero diagnostic**!
  2. **MIR Lowering** (`compiler/mir/lower.tky:1314, 1437, 2362, 2378` -> `bindLetPattern` at `lower.tky:1356-1380`):
     `bindLetPattern` only destructures `PatWild`, `PatUnit`, `PatVar`, `PatTuple`, `PatRecord`, and `PatAnonRecord`. Its
     catch-all `| _ -> ()` at **`compiler/mir/lower.tky:1379`** silently drops `PatCtor` (even for single-variant ADTs
     like `type Wrap = Wrap Int`!), leaving bound pattern variables absent from `st.vars` and performing zero tag check!

### 7.2 `todo` Release Gate (`TKY-TODO-001`) & `collectWorkspaceTodos` Coverage Gap

- **Existing gate** (`compiler/check_lint/check_lint.tky:950-976`, `compiler/cli_driver/build_exec.tky:1586-1628`):
  `todo` / `todo "reason"` lowers to `MCallBuiltin "rt.todoPanic"`, emits warning `TKY-TODO-001` in `tky check` and dev
  builds, and hard-fails `--release` builds (`enforceTodoGate` / `enforceTodoGateUnits`).
- **GAP — `collectWorkspaceTodos` misses `impls`, `reqExprs`, and `ensExprs`** (`compiler/types/checker.tky:5212-5247`):
  1. `collectPkgTodosFns` (`checker.tky:5212-5218`) walks **only** `fi.body` (`L5217`), skipping `fi.reqExprs` and
     `fi.ensExprs` (`FnInfo` at `checker.tky:127-128`)! In `--release`, if a function's `requires` guard is elided or its
     `ensures` clause is never lowered to MIR, a `todo` inside `requires`/`ensures` escapes MIR `rt.todoPanic` scanning as
     well.
  2. `collectWorkspacePkgTodos` (`checker.tky:5236-5247`) walks `p.fns`, `p.layers`, and `p.refinements`, **completely
     omitting `p.impls` (`p.implNames` -> `ImplInfo.methodBodies` at `compiler/types/numeric_traits.tky:14-26`)** and
     `p.uiViews` (`UiViewInfo.body` at `checker.tky:108-117`)! Dead-code-eliminated trait `impl` methods containing
     `todo` therefore bypass both AST and post-DCE MIR `--release` gates (and `tky check` `check_lint.tky` if not walked).

### 7.3 Incremental `--release` `verifyContracts` Bypass (`build_exec.tky:2398, 2673`)

- **Full `--release` builds** (`compiler/cli_driver/build_exec.tky:1661, 1839, 2722`) unconditionally run
  `enforceReleaseContractsGate` (`L1630-1641`) -> `@prove.analyzeReleaseContracts` -> `@prove.verifyContracts`
  (`compiler/prove/contracts.tky:1409-1429`), verifying **all** `requires` call obligations, `ensures` postconditions,
  and `where` refinement obligations (`TKY-PROVE-001` on failure).
- **CRITICAL BYPASS in incremental `--release` builds**:
  - `tryBuildNativeIncremental` at **`compiler/cli_driver/build_exec.tky:2398`** and `tryBuildWasmIncremental` at
    **`compiler/cli_driver/build_exec.tky:2673`** check:
    `if release && @prove.workspaceHasRequires checked then (false, "", "", [], @cache.emptyBuildTimings ())`
  - **Bypass A (`ensures` & `where` skipped):** `workspaceHasRequires` (`compiler/prove/contracts.tky:1158-1160`) checks
    **only** `@list.len finfo.reqExprs > 0` (`L1147`). Any workspace that uses `ensures` postconditions or `where`
    refinement types _without_ `requires` has `workspaceHasRequires == false`, so incremental `tky build --release`
    **never runs `verifyContracts`** and succeeds even when `ensures` or `where` proofs have counterexamples!
  - **Bypass B (`plan.fullHit` cache short-circuit):** When a prior build or cached `.iface` hits without re-proving
    edited contracts across package boundaries, skipping `enforceReleaseContractsGate` whenever `workspaceHasRequires` is
    `false` weakens the fail-closed `--release` proof invariant. Both incremental entrypoints must either run
    `enforceReleaseContractsGate` unconditionally in `release` mode or fall back to full `release` verification whenever
    any `requires`, `ensures`, or `where` contract exists in the workspace.

### 7.4 `compiler/mir/mir_codec.tky` Duplicate Statement Tag `40`

**Resolved in `tky-mir-v4`.** The encoder and decoder use `40` for `MStripMinedLoop`, `44` for `MSimdFromList`
and `59` for `MConstNum`. The round-trip test in `compiler/mir/mir_passes_wbtest.tky` covers all three in one unit.

The audited revision assigned tag **`40`** to **two distinct `MirStmt` constructors**.

1. **Serializer (`mwStmt`)**:
   - `compiler/mir/mir_codec.tky:337-341` — `| MConstNum dst nt bits -> mwInt b 40 ...` (3 fields: `dst`, `nt`, `bits`).
   - `compiler/mir/mir_codec.tky:575-582` — `| MStripMinedLoop il sl el st ch body -> mwInt b 40 ...` (5 ints + nested
     statement list `body`).
2. **Deserializer (`mrStmt`)**:
   - `compiler/mir/mir_codec.tky:983-986` — first arm `| 40 -> MConstNum dst nt (mrInt r)` **shadows** the second arm
     `| 40 -> MStripMinedLoop ...` at **`compiler/mir/mir_codec.tky:1167-1173`**!
   - Any cached `.mir` unit containing `MStripMinedLoop` (emitted by strip-mining in `compiler/simd_opt/strip_mine.tky`)
     deserializes tag `40` as `MConstNum`, misaligning the remainder of the `MirReader` token stream and either failing
     deserialization or silently decoding subsequent integers as bogus MIR instructions. The proposed v3 fix used tag `44`,
     which is reserved for `MSimdFromList` in v4.

### 7.5 `lowerOneMonoFn` Missing `emitRequiresGuards` (`compiler/mir/lower_numeric.tky:541-571`)

- Normal function lowering (`lowerFunction` at `compiler/mir/lower.tky:3699-3704`) emits runtime `requires` entry guards
  (`rt.contractPanic`) right after `MSafepoint` via `emitRequiresGuards st finfo finfo.reqExprs 0 (@list.len finfo.reqExprs)`
  (unless elided in `--release`).
- Polymorphic numeric (`Int a` / `Frac a`) monomorphized functions lowered by `lowerOneMonoFn`
  (`compiler/mir/lower_numeric.tky:541-571`) emit `MSafepoint` (`L563`) and immediately call
  `lowerExpr st finfo.body ""` (`L564`), **omitting `emitRequiresGuards` completely**! Thus any `fn f : Int a -> Int a`
  with a `requires` contract skips runtime precondition checks across all backends in dev/test builds!

---

## 8. Standard Library Totality & Partial API Census (`std/`)

Exhaustive table across all 26 audited `std/` packages classifying panicking, trapping, type-unsound, silent-sentinel,
and silent-clamping public APIs:

| Package          | `file:line`                                                                                                                                     | Public API(s)                                                                                                                                                | Current Non-Total / Sentinel / Clamping Behavior                                                                                                                                                                                                                                                                                                                               | Category                                                                      | Target Shard B Disposition                                                                                                                                                                               |
| ---------------- | ----------------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------ | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ | ----------------------------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `std/core`       | `std/core/core.tky:20-24`                                                                                                                       | `clampInt lo hi x`                                                                                                                                           | If `lo > hi`, returns `lo` whenever `x < lo` (even though `lo > hi`) instead of ordering bounds or requiring `lo <= hi`                                                                                                                                                                                                                                                        | Edge-case precondition (`lo > hi`)                                            | Document / add `requires lo <= hi` or explicit `clampIntOrdered`                                                                                                                                         |
| `std/array`      | `std/array/array.tky:18-19`                                                                                                                     | `get : Array a -> Int -> a`                                                                                                                                  | Wraps `@array.get`: **TRAPS** in Cranelift boxed (`lower.rs:2393`); **returns `tky_unit()` as type `a` (TYPE-UNSOUND!)** in C11, Cranelift fast, and Wasm                                                                                                                                                                                                                      | **Type-unsound + cross-backend divergence**                                   | Unify `@array.get` to **always trap** via `tky_bounds_trap` across all backends (or require `0 <= idx && idx < len`); prefer total `getOpt`                                                              |
| `std/array`      | `std/array/array.tky:27-31, 48-70`                                                                                                              | `set`, `slice`, `tabulate`, `parallelFill*`, `parallelMapChunked*`                                                                                           | `set` OOB returns unchanged array; `slice` clamps bounds; `tabulate`/`parallelFill` with `n <= 0` returns empty; `chunkSize <= 0` clamps to default grain                                                                                                                                                                                                                      | Silent clamping / OOB no-op                                                   | Keep `slice` clamping (documented); document `set` OOB / add `trySet : ... -> Option (Array a)`                                                                                                          |
| `std/bytes`      | `std/bytes/bytes.tky:11-23`                                                                                                                     | `ctz16`                                                                                                                                                      | Returns `-1` sentinel when low 16 bits of `mask` are all `0` (or `mask < 0` odd/even modulo behavior)                                                                                                                                                                                                                                                                          | Silent `-1` sentinel                                                          | Add `ctz16Opt : Int -> Option Int` (keep `ctz16` hot-scanner helper documented)                                                                                                                          |
| `std/bytes`      | `std/bytes/bytes.tky:40-47, 53-94, 133-495, 516, 620-715`                                                                                       | `matchByteMask16`, `indexOfByte*`, `lastIndexOfByte*`, `indexOfSlice*`, `countByte*`, `sliceToString`, `splitFieldsRanges*`                                  | `matchByteMask16` swallows `Err` -> `0`; `indexOf*` / `lastIndexOf*` return `-1` sentinel on miss, clamp offsets via `clampOffset`, and reduce `byteVal % 256`                                                                                                                                                                                                                 | Silent `-1` sentinel & offset/byte clamping                                   | Add `*Opt` (`Option Int`) counterparts for index searches; document byte mask modulo `256` & range clamping                                                                                              |
| `std/num_core`   | `std/num_core/bigint.tky:18-22, 352-370`; `std/num_core/decimal.tky:87-106`                                                                     | `bigIntDivTrap`, `bigIntModTrap`, `decimalDivTrap`                                                                                                           | Explicitly trap on zero divisor via `trapDivZero ()` (`1 / 0`) to back infix `/` and `%` operator traits                                                                                                                                                                                                                                                                       | **Intentional operator trap**                                                 | Retain for infix `/` and `%` operator traits; direct callers use total `std/num` `bigIntDiv`/`decimalDiv` (`Result`)                                                                                     |
| `std/num_core`   | `std/num_core/bigint.tky:479-483`; `std/num_core/decimal.tky:213-217`                                                                           | `bigIntParseLit`, `decimalParseLit`                                                                                                                          | Silently return `bigIntZero ()` / `decimalZero ()` if given invalid strings (compiler-internal literal lowering helpers exposed `pub`)                                                                                                                                                                                                                                         | Silent `0` fallback on invalid string                                         | Restrict to compiler-validated literals (doc-warn; user code uses `@num.bigIntParse` / `@num.decimalParse`)                                                                                              |
| `std/num`        | `std/num/bigint.tky:147-152`; `std/num/decimal.tky:183-187`; `std/num/float64.tky:348-445, 885, 1083`                                           | `bigIntFromU64`, `decimalToF64`, `parseAwkNum*`, `formatFloatG`, `printf`                                                                                    | `decimalToF64` overflows to `±Inf` / fallback `0.0`; `parseAwkNum*` parses leading numeric prefix (`0` fallback); `formatFloatG` clamps `prec < 0 -> 6`; `printf` substitutes default `0`/`""` when `argIdx >= @array.len args`                                                                                                                                                | Silent clamping / format fallback                                             | Document `parseAwkNum` prefix semantics; add `tryPrintf : ... -> Result String NumericError` for arity/spec mismatches                                                                                   |
| `std/float`      | `std/float/float.tky:47-48, 77-96, 101-102, 156, 189`                                                                                           | `toInt`, `toI8..toU64`, `f32ToInt`, `sqrt`, `f32Sqrt`                                                                                                        | Float-to-int casts saturate `NaN -> 0` and out-of-range -> `[MIN, MAX]`; `sqrt (-1.0)` returns IEEE 754 `NaN` (Tier-1 IEEE 754 semantics per ADR)                                                                                                                                                                                                                              | Tier-1 IEEE 754 saturating / `NaN`                                            | Add `tryToInt : F64 -> Option Int` (rejecting `NaN`, `±Inf`, and out-of-`I64`-range values); retain saturating `toInt` per 3-tier numeric model                                                          |
| `std/deque`      | `std/deque/deque.tky:87-225`; `std/deque/mutable_deque.tky:49-206`                                                                              | `peekFront`, `peekBack`, `popFront`, `popBack`, `get`, `mutableWithCapacity`, `mutablePeek*`, `mutablePop*`, `mutableGet`                                    | All element lookups/pops are **100% total (`Option a`)**; `mutableWithCapacity` clamps `reqCap <= 8` up to power-of-two `8` (internal `d.meta` / `d.slots` indexing uses `@mutableArray.get` within invariant bounds)                                                                                                                                                          | Clean (`Option a`), minor capacity floor clamping                             | Already total; once `@mutableArray.get` traps uniformly on OOB, internal ring-buffer invariants remain verified by `*.fsl`                                                                               |
| `std/heap`       | `std/heap/heap.tky:118-155`; `std/heap/mutable_heap.tky:57-107`                                                                                 | `peek`, `pop`, `replaceTop`, `mutableWithCapacity`, `mutablePeek`, `mutablePop`                                                                              | All lookups/pops are **100% total (`Option`)**; `mutableWithCapacity` clamps `cap < 0` to `0`                                                                                                                                                                                                                                                                                  | Clean (`Option`), minor negative-capacity clamp                               | Already total                                                                                                                                                                                            |
| `std/graph`      | `std/graph/graph.tky:40, 145-402`; `rbtree.tky:121-305`; `trie.tky:138-152`                                                                     | `graphNeighbors`, `graphBfs*`, `graphDijkstra*`, `rbtMin*`, `rbtMax*`, `trieAutocompleteLimit`                                                               | Core algorithms use `Result ... GraphError` / `! [GraphError]` / `Option`; `graphNeighbors` returns `[]` on unknown node; `trieAutocompleteLimit` uses `limit < 0` (`-1`) as "unlimited" sentinel!                                                                                                                                                                             | Negative `limit` sentinel (`trieAutocompleteLimit`)                           | Document `limit < 0` unlimited sentinel in `trieAutocompleteLimit` (or add explicit `Option Int` limit overload)                                                                                         |
| `std/binary`     | `std/binary/codec.tky:155-163, 178-185, 621-628`                                                                                                | `sourceByteAt`, `readerFromSlabPacked`, `bytesFromSlabPacked`                                                                                                | **`sourceByteAt` (`L155`) is partial & divergent**: traps on `BytesSlab`/`BytesSlabPacked` OOB, traps in Cranelift boxed on `BytesArray`/`BytesBuffer`/`BytesString` OOB, and returns `0` or `255` (`normU8 (-1)`) in C11/fast/Wasm! Also `BytesSlabPacked` with `-7 <= idx <= -1` computes `idx / 8 == 0` and reads byte 0 of word 0!                                         | **Public OOB trap + cross-backend divergence + negative-div bug**             | Guard `idx < 0` and return `Option Int` / `Result Int BinaryError` (or make `sourceByteAt` package-private behind bounds-checked `Reader`!)                                                              |
| `std/simd`       | `std/simd/bits.tky:283, 325-338, 376-425`; `int_ops.tky:112, 182, 248, 311, 372, 432, 487, 544`; `kernels.tky:24, 30, 44`; `types.tky:153..289` | `u64Div`, `getByteLE`, `setByteLE`, `slabByteAt`, `copySlabBytes`, `updateSlab16`, `*Div`, `*FromList`, `findFirstByte`, `rgbaBrighten16`, `rgbaAlphaBlend4` | `slabByteAt` (`bits.tky:376`) **traps** on `@slab.get` OOB and misreads word `0` for `-7 <= byteIdx <= -1`; `*Div` returns `0` on lane `/ 0` (diverging from C11/Wasm `MSimdBinary SBinDiv`!); `*FromList` pads short lists with `0` and truncates extra items; `findFirstByte` returns `-1`                                                                                   | **Public OOB trap + negative-index bug + 3-way backend `SBinDiv` divergence** | Fix C11 & Wasm `MSimdBinary SBinDiv` + `MSimdLoad`/`Store` to match `std/simd`; guard `byteIdx < 0` in `slabByteAt` / `Result` helpers                                                                   |
| `std/ui_test`    | `std/ui_test/matchers.tky:3-40`                                                                                                                 | `toBeVisible`, `toNotExist`, `toHaveText`, `toHaveProp`, `toMatchTreeSnapshot`                                                                               | All 5 matchers have signature `... -> Unit ! Never` but invoke `@test.assertTrue` / `@test.assertEq`, which **terminates the entire process via `exit(1)`** (native) or throws JS `Error` (Wasm), bypassing Effect `catch` and `std/expect` `AssertionError`!                                                                                                                  | **Dishonest `! Never` signature + hard `exit(1)`**                            | Add typed `check*` / `expect*` matchers raising `! [@expect.AssertionError]` (keeping `@test.assert*` strictly as thin test-runner entrypoints if needed for compatibility)                              |
| `std/pbt`        | `std/pbt/gen.tky:150-165, 310-390`                                                                                                              | `oneOf`, `frequency`, `filterGen`                                                                                                                            | **`oneOf []` (`L316-321`) and `frequency []` (`L372-375`) CRASH AT RUNTIME** (`tky_bounds_trap` in Cranelift boxed, or `tky_closure_call` `abort()` at `tky_rt.c:1776` on `tky_unit()` in C11/fast/Wasm)! `frequency` with all weights `<= 0` silently runs `entries[0]`; `filterGen` (`L164`) **silently yields an invalid value violating `pred`** after 128 failed retries! | **Runtime `abort()` crash + silent predicate violation**                      | Add safe non-empty `(Gen a, List (Gen a))` / `tryOneOf` / `tryFrequency`, guard empty fallback cleanly without calling non-closure `Unit`, and avoid returning predicate-violating values in `filterGen` |
| `std/cache`      | `std/cache/cache.tky:70-76`                                                                                                                     | `make` (`Cache`) vs `makeWeighted` (`weighted.tky:99-125`)                                                                                                   | `weighted.tky` properly validates `maxCount <= 0` / `maxWeight <= 0` returning `Result ... CacheError`, whereas `cache.tky:72-74` `make` silently clamps `capacity < 1 -> 1` and `ttl < 0 -> 0`                                                                                                                                                                                | API inconsistency (silent clamp vs `Result`)                                  | Add `tryMake : ... -> Result (Cache k v e) CacheError` / `makeOrRaise` alongside `make`                                                                                                                  |
| `std/pool`       | `std/pool/pool.tky:22-25, 56-86`                                                                                                                | `make`, `withResource`                                                                                                                                       | `make` clamps `maxSize < 1 -> 1`; calling `withResource` **after `shutdown`** (`@ref.get closed != 0`, `L68-72`) still calls `create ()`, runs `use r`, and immediately `destroy r` instead of rejecting use-after-shutdown with `PoolClosedError`!                                                                                                                            | Silent clamp + use-after-shutdown silent pass-through                         | Add `PoolError` (`PoolClosed`, `InvalidMaxSize`) + `tryMake` / `withResourceOrRaise` (or enforce `closed == 0` state invariant)                                                                          |
| `std/stream`     | `std/stream/stream.tky:42-44, 201, 323, 444`                                                                                                    | `fromArrayChunked`, `take`, `mapPar`, `groupedWithin`                                                                                                        | Silently clamps `chunkSize < 1 -> 1`, `maxConc < 1 -> 1`, `maxCount < 1 -> 1`, `windowMs < 0 -> 0` (`take n <= 0` -> `empty ()`)                                                                                                                                                                                                                                               | Silent parameter clamping                                                     | Document clamping invariants or provide validated config constructors                                                                                                                                    |
| `std/random`     | `std/random/random.tky:56-63`; `sampling.tky:5, 114, 290-303`                                                                                   | `prngNextRange`, `nextRange`, `cryptoPrngNextRange`, `nextBytes`, `sampleWithoutReplacement`                                                                 | When `hi <= lo`, `*NextRange` silently returns `lo`; `hi - lo` can overflow signed `Int` when `lo < 0 && hi > INT64_MAX + lo`; `nextBytes (count <= 0)` returns `[]`                                                                                                                                                                                                           | Silent `hi <= lo` clamp + `hi - lo` signed wrap hazard                        | Guard `hi - lo` against 64-bit signed wraparound; add `tryNextRange` or document `hi <= lo -> lo`                                                                                                        |
| `std/crypto`     | `std/crypto/csprng.tky:25-34, 65-84`; `ed25519.tky:642-649`                                                                                     | `randomBytes`, `randomBytesWithPlatform`, `ed25519GenerateKeypair`                                                                                           | `osRandomBytes` (`L41`) raises `CryptoError` on `count < 0`, whereas `randomBytes` (`L25`) and `randomBytesWithPlatform` (`L65`) silently return `@array.empty ()` on `count <= 0`; `ed25519GenerateKeypair` (`L648`) has dead `Err _` empty-keypair fallback                                                                                                                  | Minor negative-count asymmetry + dead dummy keypair arm                       | Align negative-count handling / document `count <= 0 -> []` on PRNG helpers                                                                                                                              |
| `std/ui_tui`     | `std/ui_tui/term.tky:58-74, 98-123`; `taffy_ffi.tky:92-127`                                                                                     | `createVirtualTerm`, `setCell`, `getCell`, `computeTaffyCellLayout*`                                                                                         | Clamps negative dimensions to `0`; `w * h` unguarded for huge dimensions; `setCell` OOB no-ops; `getCell` OOB returns `defaultCell ()`; `computeTaffyCellLayout*` returns `@map.empty ()` on FFI layout failure                                                                                                                                                                | Silent OOB default & FFI error -> empty `Map`                                 | Add `getCellOpt : VirtualTerm -> Int -> Int -> Option TermCell` and `tryComputeTaffyCellLayout`                                                                                                          |
| `std/datetime`   | `std/datetime/civil.tky:46-53, 176`; `datetime.tky:178-190`                                                                                     | `daysInMonthCivil`, `dayOfWeek`, `toCivilWithOffset`, `addDuration`, `diffDuration`                                                                          | Validated constructors (`fromYearMonthDayHMS`, `parseIso8601`, `parseCron`) properly return `Result ... DateTimeError`; `daysInMonthCivil y m` returns `31` for invalid month `m` outside `1..12`; `ms + ...` wraps at `INT64_MAX`                                                                                                                                             | Unvalidated month fallback in low-level civil helper                          | Add `tryDaysInMonthCivil : Int -> Int -> Result Int DateTimeError` or `requires 1 <= m && m <= 12`                                                                                                       |
| `std/parser`     | `std/parser/combinator.tky:157, 417-428`                                                                                                        | `char`, `intLiteral`                                                                                                                                         | **`intLiteral` (`L417-428`) calls `@str.parseInt digits` (`L422`)**: on `> 9223372036854775807`, C11/Cranelift silently clamps to `INT64_MAX` (and `-9223372036854775808` clamps `mag` to `INT64_MAX`, then `0 - mag` produces **`-9223372036854775807` instead of `INT64_MIN`!**), while Wasm wraps modulo $2^{64}$! Never fails with `ParseError` on integer overflow!       | **Bug + cross-backend divergence in `intLiteral`**                            | Replace `@str.parseInt` in `intLiteral` with checked 64-bit decimal accumulation that fails with `ParseFail` (`NumericOverflow` / `CustomFailure`) on overflow and parses `-9223372036854775808` exact   |
| `std/lsp`        | `std/lsp/types.tky:232-237, 317-318, 670-674, 919-926`                                                                                          | `severityFromInt`, `markupKindFromString`, `syncKindFromInt`, `uriToPath`                                                                                    | Unknown wire enum codes silently coerce (`severityFromInt _ -> SeverityHint`, `markupKindFromString _ -> PlainText`, `syncKindFromInt _ -> SyncNone`); `uriToPath` leaves malformed `%XX` escapes unvalidated                                                                                                                                                                  | Silent wire-protocol enum coercion                                            | Return `Option` / `! [LspError]` in strict JSON decoders (or add `Unknown` variants like `CompOther n` at `L418`)                                                                                        |
| `std/regex`      | `std/regex/regex.tky:850-865, 1029-1047`                                                                                                        | `isMatchFrom`, `capturesFromPos`, `findFrom`                                                                                                                 | `compile*` is 100% total (`Result Regex RegexError` + linear-time NFA/PikeVM with zero catastrophic backtracking); `*From` helpers silently clamp `startPos < 0` to `0` and return `false` / `None` for `startPos > slen`                                                                                                                                                      | Silent negative `startPos` clamping                                           | Document `startPos` clamping (or return `false`/`None` when `startPos < 0`)                                                                                                                              |
| `std/oracle`     | `std/oracle/model.tky:358-365`; `schedule.tky:62, 90, 375, 408-420, 547-555`                                                                    | `runRandomModel`, `clockSleepMs`, `clockAdvanceBy`, `runSchedule`, `exploreInterleavings`                                                                    | `runWithPicker` (`schedule.tky:375`) properly guards `@array.len ready == 0` before calling `picker`; `runRandomModel`, `clockSleepMs`, and `exploreInterleavings` silently clamp `runs <= 0 -> 1`, `maxSteps <= 0 -> 1`, and `delayMs < 0 -> 0`                                                                                                                               | Silent config clamping                                                        | Document config floor clamping or expose validated config constructors                                                                                                                                   |
| `std/quote`      | `std/quote/quote.tky:261-265, 1329-1351`                                                                                                        | `anonFieldIndex`, `evalPure`, `evalPureWithEnv`                                                                                                              | `anonFieldIndex` returns `-1` sentinel when missing; **`evalNode` (`L1347-1350`) checks `if den == 0 then raise QuoteError`, BUT `capAsInt lv / den` HARD-TRAPS the process when `lv == INT64_MIN && den == -1`** instead of raising `QuoteError`! (`"-" -> CapInt (0 - capAsInt v)` at `L1330` wraps `INT64_MIN -> INT64_MIN`)                                                | **Uncaught runtime trap on `INT64_MIN / -1` in `evalPure`**                   | Check `num == INT64_MIN && den == -1` in `evalNode` `"/"` (and `"-"` if overflow-checked) and raise `QuoteError { kind = EvalError, message = "integer overflow" }`                                      |
| `std/resilience` | `std/resilience/resilience.tky:119-120, 182-184`; `schedule.tky:21-56`                                                                          | `CircuitBreakerLayer`, `RateLimiterLayer`, `spacedMs`, `exponentialMs`, `recurs`, `upToMs`, `jittered`                                                       | `cbNewHandle` (`resilience.tky:119-120`) and `rlNewHandle` (`resilience.tky:182-184`) silently clamp `failureThreshold < 1 -> 1`, `resetTimeoutMs < 0 -> 0`, `capacity < 1 -> 1`, `refillTokens < 1 -> 1`, and `refillIntervalMs <= 0 -> 1` (preventing `/ 0` at `L200`); `schedule.tky:21-56` clamps negative delays/retries to `0` and `jittered` to `[0, 100]`              | Silent config clamping                                                        | Document clamping invariants or add validated `try*` config constructors                                                                                                                                 |

---

## 9. Remediation Plan Matrix & Target Before/After State for Shard B

| Priority & Workstream                                                                        | Current State ("Before")                                                                                                                                                                                                                                                                                                                                                   | Target State ("After" — Shard B)                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                    | Affected Files                                                                                                                                                                                                                                                                                                    |
| -------------------------------------------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| **P0-1: Unify 6-Builtin Bounds Policy & Eliminate Type-Unsound `Unit` Return**               | Cranelift boxed traps on `array.get`, `mutableArray.get`, `mutableArray.set`, `mutableBuffer.byteAt`, `mutableBuffer.setByte`, `str.byteAt`; C11, Cranelift-fast, and Wasm silently return `tky_unit()`/`0`/`-1`/no-op (`array.get` & `mutableArray.get` fabricate `Unit` for arbitrary type `a`!)                                                                         | **Zero type unsoundness & 100% cross-backend parity**: `array.get` and `mutableArray.get` (and `list.get`) trap deterministically on OOB across C11, Cranelift (boxed & fast), and Wasm (`tky_bounds_trap` / Wasm bounds trap helper) when `!unchecked`; `str.byteAt`, `mutableBuffer.byteAt`, `mutableBuffer.setByte`, `mutableArray.set`, `tky_slab_get`, and `tky_cl_slab_get` follow one identical contract across all 4 execution tiers (`tky_slab_get` traps matching `tky_slab_get_obj_inline`, and byte/set ops are unified across `lower.rs` and `fast_lower.rs`/C11/Wasm) | `crates/tky-runtime/csrc/tky_rt.{h,c}`, `crates/tky-cranelift-bridge/src/{lower,fast_lower}.rs`, `compiler/codegen_c/codegen_c.tky`, `compiler/codegen_wasm/{codegen_wasm,codegen_wasm_fast,runtime_collections,runtime_stdlib}.tky`                                                                              |
| **P0-2: Fix Wasm Fixed-Width `I8`/`I16`/`I32` `MIN / -1` & Cross-Backend `MIN % -1` Parity** | Wasm `I8`/`I16`/`I32` `MIN / -1` silently wraps to `MIN`; `MIN % -1` traps in C11 and Cranelift-fast (non-safe) but returns `0` in Cranelift-boxed `MNumBinary` and Wasm                                                                                                                                                                                                   | Wasm `emitWasmNumBinary` checks `b == 0` and signed `a == MIN && b == -1` for `MnI8`, `MnI16`, `MnI32`, `MnI64` and traps on `MIN / -1`; `MIN % -1` behavior is unified identically across C11, Cranelift (boxed & fast), and Wasm                                                                                                                                                                                                                                                                                                                                                  | `compiler/codegen_wasm/codegen_wasm_numeric.tky`, `crates/tky-runtime/csrc/tky_rt.h`, `crates/tky-cranelift-bridge/src/{lower,fast_lower}.rs`                                                                                                                                                                     |
| **P0-3: Fix `MSimdBinary SBinDiv` 3-Way Divergence & C11/Wasm `MSimdLoad`/`Store` Bounds**   | C11 `SBinDiv` traps on `0` and sign-corrupts `VU64x2`; Wasm `SBinDiv` emits `f32x4.div` for integer vectors; C11 & Wasm `MSimdLoad`/`Store` have zero bounds checks                                                                                                                                                                                                        | C11 and Wasm integer `SBinDiv` implement exact per-lane total semantics (`b == 0 -> 0`, signed `MIN / -1 -> MIN`, unsigned `VU64x2` unsigned division) matching Cranelift & `std/simd`; C11 and Wasm `MSimdLoad`/`Store` enforce 64-bit container bounds checks raising `SimdBoundsError` (matching Cranelift `emit_bounds_checked_addr`)                                                                                                                                                                                                                                           | `compiler/codegen_c/codegen_c.tky`, `compiler/codegen_wasm/codegen_wasm.tky`, `compiler/simd_opt/wasm_simd.tky`                                                                                                                                                                                                   |
| **P0-4: Fix Wasm 64-Bit `i32.wrap_i64` Truncation & `@str.parseInt` Parity**                 | Wasm truncates 64-bit indices/capacities (`list.get`, `mutArrGet`, `withCapacity`, `io.readBytes`, `emitSimdAddrWasm`) before range checking; Wasm `emitStrParseInt` wraps mod $2^{64}$ while C11 `strtoll` clamps                                                                                                                                                         | All 64-bit indices, lengths, offsets, and capacities perform 64-bit range checks (`idx < 0 \|\| idx >= len`) _before_ `i32.wrap_i64`; `@str.parseInt` semantics (overflow handling + whitespace) match identically across C11, Cranelift, and Wasm, plus total `@str.tryParseInt : String -> Option Int`                                                                                                                                                                                                                                                                            | `compiler/codegen_wasm/{codegen_wasm,codegen_wasm_fast,runtime_collections,runtime_stdlib}.tky`, `crates/tky-runtime/csrc/tky_rt.c`                                                                                                                                                                               |
| **P0-5: Fix `MMatch` Fallthrough Trap & Compiler Soundness Gaps**                            | `MMatch` silently falls through to `Unit`; `StmtLet` accepts refutable patterns and drops `PatCtor` bindings (`lower.tky:1379`); `collectWorkspaceTodos` misses `impls`/`reqExprs`/`ensExprs`/`uiViews`; incremental `--release` skips `verifyContracts` when `!workspaceHasRequires`; `mir_codec.tky` has duplicate tag `40`; `lowerOneMonoFn` skips `emitRequiresGuards` | `MMatch` emits an unreachable-exhaustiveness trap in fallthrough across all 3 backends; `StmtLet` rejects refutable patterns (`TKY-TYPE-003`) and lowers single-constructor `PatCtor` cleanly; `collectWorkspaceTodos` walks `impls`, `reqExprs`, `ensExprs`, and `uiViews`; incremental `--release` runs `verifyContracts` whenever `requires`, `ensures`, or `where` exist; `MStripMinedLoop` uses tag `44` (`tky-mir-v3`); `lowerOneMonoFn` emits `emitRequiresGuards`                                                                                                           | `compiler/types/checker.tky`, `compiler/mir/{lower,lower_numeric,mir_codec}.tky`, `compiler/cli_driver/build_exec.tky`, `compiler/prove/contracts.tky`, `compiler/codegen_c/codegen_c.tky`, `compiler/codegen_wasm/{codegen_wasm,codegen_wasm_fast}.tky`, `crates/tky-cranelift-bridge/src/{lower,fast_lower}.rs` |
| **P1-1: Fix `tky_rt.c` UB & Unchecked Allocations**                                          | `tky_schedule_retry` (`tky_rt.c:3207`) has signed multiply UB; 46 `malloc`/`calloc`/`realloc` + 1 `strdup` are unchecked; `tky_fs_read_bytes` / `tky_io_read_stdin_bytes` abort on buffer OOM instead of `IoError`                                                                                                                                                         | `tky_schedule_retry` (and Wasm `scheduleRetry`) use overflow-free saturating `uint64_t` delay math; every runtime allocation checks `SIZE_MAX` multiplication overflow and `NULL` return (propagating `IoError` in fallible I/O calls or calling a unified `tky_oom_abort` diagnostic helper in infallible VM allocations)                                                                                                                                                                                                                                                          | `crates/tky-runtime/csrc/tky_rt.c`, `compiler/codegen_wasm/runtime.tky`                                                                                                                                                                                                                                           |
| **P1-2: Harden `tky-cranelift-bridge`, `core_runner.rs`, & Rust FFI Bridges**                | `lower.rs:5084` panics on `SlabInt`/`Val` foreign return; `fast_lower.rs` has 43 `.unwrap()`s on slot tables; `core_runner.rs` silently drops right branch of `fiber_race` and stubs `call_js_closure` to `()`                                                                                                                                                             | Replace `lower.rs:5084` `unreachable!()` and `fast_lower.rs` slot `.unwrap()`s with `Result::Err(String)`; make `core_runner.rs` fail-closed or fair on `fiber_race`/`call_js_closure` and align `wasm-cm` leak exit code `2`; add `catch_unwind` guard macro at optional Rust FFI entrypoints                                                                                                                                                                                                                                                                                      | `crates/tky-cranelift-bridge/src/{lower,fast_lower}.rs`, `crates/tky-wasmtime-bridge/src/{core_runner.rs,bin/tky_wasmtime_run.rs}`, `crates/tky-*-bridge/src/lib.rs`                                                                                                                                              |
| **P1-3: Fix `std/` Crashers, Traps, and Dishonest Signatures**                               | `@pbt.oneOf []` & `frequency []` crash; `@pbt.filterGen` yields invalid values; `@parser.intLiteral` overflows/diverges via `@str.parseInt`; `@quote.evalPure` traps on `INT64_MIN / -1`; `@binary.sourceByteAt` & `@simd.slabByteAt` trap/misread negative offsets; `@ui_test` exits via `@test.assert*` under `! Never`; `@pool.withResource` runs after `shutdown`      | Make `@pbt`, `@parser.intLiteral`, `@quote.evalPure`, `@binary.sourceByteAt`, `@simd.slabByteAt`, `@pool`, and `@ui_test` total / Effect-typed (`Result`, `Option`, or `! [DomainError]`) with zero unguarded traps or backend divergences                                                                                                                                                                                                                                                                                                                                          | `std/pbt/gen.tky`, `std/parser/combinator.tky`, `std/quote/quote.tky`, `std/binary/codec.tky`, `std/simd/bits.tky`, `std/ui_test/matchers.tky`, `std/pool/pool.tky`, `std/float/float.tky`, `std/bytes/bytes.tky`, `std/cache/cache.tky`                                                                          |

---

## 10. Technical Justifications for Retained Unavoidable Low-Level VM / OS Fault Boundaries

Even in a total, capability-safe, Effect-typed language with proof-guided contract verification, six low-level
machine/tooling fault boundaries cannot and should not be modeled in every pure expression's `! [...]` error row:

1. **Physical Host / Wasm Linear-Memory Out-of-Memory (OOM) & `SIZE_MAX` Allocation Overflow**
   (`tky_rt.c:152, 231, 250, 546, 554, 2018, 2024, 2061, 2460, 4548, 4557, 4631, 4637, 4703, 4718, 5623, 5629, 6154`;
   Wasm `runtime.tky:661` `memory.grow == -1`):
   Every closure allocation, ADT constructor, string concatenation, list cons, and Perceus COW clone allocates heap
   memory. Forcing `! [OutOfMemoryError]` onto every value construction would destroy pure functional composition
   (`! Never`), prevent equationally pure `where`/`requires`/`ensures` specifications, and make recovery unsafe when the
   allocator itself lacks headroom to box an error payload. Checking `SIZE_MAX` arithmetic overflow before allocation and
   terminating deterministically via `abort()` (native) or `unreachable` (Wasm) when physical memory is exhausted is
   mandatory to prevent heap wraparound corruption while keeping pure Tsukuyomi code pure. (By contrast, large external
   OS file/socket reads such as `tky_fs_read_file` and `tky_io_read_bytes` already carry `! [IoError]` and should return
   `IoError` on buffer allocation failure rather than aborting.)

2. **OS `mmap` / `mprotect(..., PROT_NONE)` Fiber Stack Guard Pages** (`tky_rt.c:2451, 2456` and hardware guard-page
   `SIGSEGV`/`SIGBUS` on unbounded recursion):
   Stackful M:N fibers execute compiled native C11 and Cranelift machine frames directly on `mmap`-allocated stacks
   bounded by `PROT_NONE` OS guard pages (ADR 2). Unlike heap objects, native CPU call instructions (`bl` / `callq`) push
   return addresses in hardware without software checks on every prolog. If `mmap` or `mprotect` fails during fiber
   creation, continuing without a guard page would permit silent cross-fiber stack smashing; if unbounded non-tail
   recursion hits the `PROT_NONE` page (or Wasm call-stack exhaustion traps in the host VM), the kernel/VM halts the
   process immediately before memory corruption can occur.

3. **Unreachable VM ABI Corruption Invariants** (`tky_closure_call` at `tky_rt.c:1776`, `tky_env_get_cap_op` at
   `tky_rt.c:2009`, `tky_fiber_entry` at `tky_rt.c:2578`, and post-Shard-B `MMatch` exhaustiveness trap):
   In well-typed Tsukuyomi programs (once the `array.get` / `list.get` `tky_unit()` type-unsoundness and `StmtLet`
   refutable-pattern gaps are closed in Shard B), calling a non-closure `TkyVal`, indexing `cap_slot >= TKY_MAX_CAPS`,
   returning from `PARK_DONE` in `tky_fiber_entry`, or falling off an exhaustive `MMatch` is statically unreachable.
   Retaining fail-closed `abort()` / Wasm `unreachable` guards at these VM ABI boundaries ensures compiler bugs or
   malformed C/FFI hosts fail immediately and loudly rather than jumping to an arbitrary function pointer or executing
   type-confused memory.

4. **Dev-Only `rt.todoPanic` Gated Out of `--release`** (`tky_rt.c:3703-3714`, `codegen_wasm.tky:1626-1630`,
   `TKY-TODO-001` in `build_exec.tky:1586-1628`):
   Per ADR 6, `todo` / `todo "reason"` is an explicit spec-first development placeholder typed polymorphically with a
   pure effect row so signatures, `*.fsl` sync, and unaffected tests compile and run before every branch is implemented.
   Reaching an unimplemented branch during dev/test must halt execution non-zero with `file:line: reason`, whereas
   `tky build --release` statically rejects any remaining `todo` across the entire workspace (including `fns`, `layers`,
   `refinements`, `tests`, and—after Shard B—`impls`, `reqExprs`, `ensExprs`, and `uiViews`) with hard error
   `TKY-TODO-001`, guaranteeing zero `rt.todoPanic` sites exist in production release artifacts.

5. **Dev & External FFI Boundary `rt.contractPanic`** (`tky_rt.c:3716-3718`, `codegen_wasm.tky:1631-1635`,
   `compiler/mir/lower.tky:3614-3638`, `compiler/prove/contracts.tky:1369-1422`):
   `requires` preconditions express caller obligations that keep downstream proof-guided bounds/division elimination
   (`compiler/mir/pgo.tky`) sound without changing the function's pure return type or `! [...]` row. In dev/test builds,
   emitting runtime entry guards (`rt.contractPanic`) gives instant zero-solver-latency feedback and prevents broken
   callers from reaching PGO-elided unchecked operations. In `--release` builds, internal callers are statically proved
   fail-closed (`TKY-PROVE-001`) and proven internal guards are elided, while public external boundaries (`main`,
   `--emit-header` C ABI exports, libraries, Wasm exports) **must retain** `rt.contractPanic` because untrusted C, JS, or
   Wasmtime host callers are outside the Tsukuyomi static proof world.

6. **Test-Runner `@test.assertEq` / `@test.assertTrue` Primitives** (`tky_rt.c:3895-3933`,
   `js_wrapper.tky:1837-1839`, `core_js_wrapper.tky:969-970`, `asyncify.tky:809-810`):
   The built-in `@test.assertEq` and `@test.assertTrue` intrinsics exist specifically as low-level test-harness abort
   gates for `tky test` subprocesses and standalone `.tkyx` verification gates (`scripts/test.tkyx`), where non-zero
   process exit (`exit(1)`) is the protocol signaling test failure to the parent runner. User-composable and catchable
   assertions belong in `std/expect` (`! [AssertionError]`) and `std/pbt` (`! [PropertyError]`), never via `@test.assert*`
   inside reusable library packages.
