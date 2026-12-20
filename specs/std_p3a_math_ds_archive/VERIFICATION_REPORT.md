# `std/` Priority 3 Shard A (`@math`, `@heap`, `@deque`, `@archive`) Verification Report

## Summary

All four pure portable `.tky` standard library packages (`std/math/`, `std/heap/`, `std/deque/`, `std/archive/`), all three FSL 5 specifications (`specs/std_p3a_math_ds_archive/*.fsl` + `*.testplan.json`), the Protocol 1 `fsl-testgen` target plugin checks and generated conformance suites, and the native `tky prove` + `@pbt` + `@oracle` proof suite (`examples/std_p3a_math_ds_archive_proof/`) pass every verification layer with **0 errors**, **0 warnings**, **0 failures**, and **0 Perceus RC leaks**.

| Layer | Artifact | Tool / Command | Result |
| --- | --- | --- | --- |
| **FSL 5 Heap Priority Order** | `specs/std_p3a_math_ds_archive/heap_priority_order.fsl` | `fslc check`, `verify`, `verify --engine induction`, `verify --engine explicit --deadlock error --vacuity error` | `ok` (0 warnings); induction: **`proved`** (`unbounded`); explicit: **`proved`** (15 states, depth 4, deadlock=False, closure=True, 9 invariants, 3 reachables) |
| **FSL 5 Deque FIFO/LIFO Invariants** | `specs/std_p3a_math_ds_archive/deque_fifo_lifo_invariants.fsl` | `fslc check`, `verify`, `verify --engine induction`, `verify --engine explicit --deadlock error --vacuity error` | `ok` (0 warnings); induction: **`proved`** (`unbounded`); explicit: **`proved`** (25 states, depth 3, deadlock=False, closure=True, 9 invariants, 4 reachables) |
| **FSL 5 Archive Roundtrip & Traversal Guard** | `specs/std_p3a_math_ds_archive/archive_tar_zip_roundtrip_traversal_guard.fsl` | `fslc check`, `verify`, `verify --engine induction`, `verify --engine explicit --deadlock error --vacuity error` | `ok` (0 warnings); induction: **`proved`** (`unbounded`); explicit: **`proved`** (12 states, depth 3, deadlock=False, closure=True, 6 invariants, 4 reachables) |
| **FSL 5 Conformance Testplans** | `specs/std_p3a_math_ds_archive/*.testplan.json` | `fslc testplan --depth 4` | `heap_priority_order`: **79 cases** (110,960 bytes); `deque_fifo_lifo_invariants`: **42 cases** (50,979 bytes); `archive_tar_zip_roundtrip_traversal_guard`: **89 cases** (122,944 bytes); total **210 cases**, **284,883 bytes** (all `< 1 MB`) |
| **`fsl-testgen` Plugin & Codegen** | `examples/std_p3a_math_ds_archive_proof/gen_{heap,deque,archive}/*_wbtest.tky` | `fsl-testgen plugin-check fsl-testgen-target-tky`, `fsl-testgen generate --target tky`, `fsl-testgen-target-tky --testplan` | `plugin-check`: **24 checks, 0 failed**; Protocol 1 `generate --target tky`: **3/3 OK** (120,659 / 58,314 / 140,542 bytes); wired standalone suites: **79 + 42 + 89 = 210 conformance tests** |
| **Native `tky prove`** | `examples/std_p3a_math_ds_archive_proof/proofs.tky` | `./_build/bin/tky prove examples/std_p3a_math_ds_archive_proof` | Exit 0: **28 contract obligations + 3 flows PROVED** (`HeapDrainLifecycle`, `DequeBalanceLifecycle`, `ArchiveGuardLifecycle`) |
| **Workspace & Wasm Check** | `.` and `examples/std_p3a_math_ds_archive_proof` | `./_build/bin/tky check .` & `./_build/bin/tky check --target wasm examples/std_p3a_math_ds_archive_proof` | Exit 0 (`OK: checked`); **0 `foreign` declarations** across all 4 packages |
| **Cranelift Smoke Run** | `examples/std_p3a_math_ds_archive_proof` | `./_build/bin/tky run --backend cranelift examples/std_p3a_math_ds_archive_proof` | Exit 0: `std_p3a_math_ds_archive_proof=ok` |
| **Full Test Suite (`-O2` C11)** | `examples/std_p3a_math_ds_archive_proof` (includes all 4 new `std/` packages + all bundled `std/*` tests) | `./_build/bin/tky test examples/std_p3a_math_ds_archive_proof` | Exit 0: **461/461 PASS**, 0 failures, 0 Perceus RC leaks (includes 4 `@math`, 2 `@heap`, 2 `@deque`, 3 `@archive`, 1 contract, 4 `@pbt`, 4 `@oracle`, and 210 wired `fsl-testgen` conformance tests) |

## Package Deliverables & Effect-ization Design

All packages are **100% pure portable Sans-IO `.tky`** (zero foreign declarations, zero lint suppressions, zero shell heredocs):

1. **`std/math/` (`@math`)**:
   - Exact IEEE-754 `f64` bit-pattern constants (`pi`, `tau`, `halfPi`, `quarterPi`, `sixthPi`, `e`, `ln2`, `ln10`, `log2E`, `log10E`, `sqrt2`, `sqrt3`, `frac1Sqrt2`, `tanPi12`, `epsilon`, `degToRadFactor`, `radToDegFactor`).
   - Checked integer ops (`absInt`, `clampInt`, `checkedAdd`/`Sub`/`Mul`/`Div`/`Mod`, `gcd`, `lcm`, `isqrt`, `ipow`, `sumInt`, `meanIntF64`, `varianceIntF64`, `sampleVarianceIntF64`) and fixed-point (scale `1_000_000`) arithmetic (`fixedMul`, `fixedDiv`, `fixedSqrt`, `fixedLerp`).
   - Finite-guarded `f64` rounding, `f64Ldexp`, `f64Exp`, `f64Ln`, `f64Log2`, `f64Log10`, `f64Pow`, `f64Sin`, `f64Cos`, `f64Tan`, `f64Atan`, `f64Atan2`, `f64Asin`, `f64Acos`, `f64Hypot`, and Kahan-compensated statistics (`f64Sum`, `f64Mean`, `f64Variance`, `f64SampleVariance`, `f64StdDev`, `f64MinArray`, `f64MaxArray`).
   - `@simd`-backed `Vec2` (`F64x2`), `Vec3` (`2x F64x2`), `Vec4` (`2x F64x2`), and `Vec4F32` (`F32x4`).
   - Typed `MathError` (`MathErrorKind`) with `mathErrorKindSchema` (`@schema.Schema`).

2. **`std/heap/` (`@heap`)**:
   - Immutable-by-default persistent Leftist `Heap a` (Perceus COW) with `compareInt`/`compareIntDesc`/`compareString`/`compareStringDesc`/`invertCmp`, `empty*`, `singleton`, `fromArray`, `fromList`, `peek`, `push`, `pop`, `merge`, `replaceTop`, `toSortedArray`, `toSortedList`, and `@stream.Stream` adapters (`toStream`, `fromStream`).
   - Explicit `MutableHeap a` (0-indexed binary heap over `MutableArray a` with Floyd heapify), conversion helpers (`mutableToHeap`, `mutableFromHeap`), and `withScopedMutableHeap` via `@scope.acquireRelease`.

3. **`std/deque/` (`@deque`)**:
   - Immutable-by-default persistent Banker's two-list `Deque a` (`c = 2` rebalance invariant, amortized `O(1)` push/pop at both ends, `O(1)` `reverse`), `get`, `concat`, `fromArray`/`toArray`, `fromList`/`toList`, and `@stream.Stream` adapters (`toStream`, `fromStream`).
   - Explicit `MutableDeque a` (growable in-place circular ring buffer over `MutableArray (Option a)` with `None`-clearing on pop/clear for zero RC leaks and pure-row `meta : MutableArray Int` tracking `[head, len]`) and `withScopedMutableDeque` via `@scope.acquireRelease`.

4. **`std/archive/` (`@archive`)**:
   - Typed `ArchiveError` (`ArchiveErrorKind`) with `archiveErrorKindSchema` (`@schema.Schema`).
   - Strict `validateArchivePath` / `isSafeArchivePath` path-traversal guard rejecting empty strings, NUL bytes, backslashes, leading `/`, Windows drive prefixes, `.`-only paths, and `..` segments on both write and read (plus TAR hardlink/symlink rejection).
   - Pure Sans-IO POSIX UStar `tar` (`name` + `prefix` long paths up to 255 bytes, header checksum & magic validation) with `.tar.gz` and `.tar.zst` helpers over `@compress`.
   - Pure Sans-IO PKZIP APPNOTE `zip` (Stored + Deflate via `@compress`) with EOCD/CD/LFH path & CRC-32 verification.
   - Typed `ArchiveEntry` accessors (`entryPath`, `entryKind`, `entryData`, `entryMode`, `entryMtime`, `entryText`), lazy `@stream.Stream` adapters (`tarEntriesStream`, `tarGzEntriesStream`, `tarZstEntriesStream`, `zipEntriesStream`, `tarWriteStream`, `zipWriteStream`), and `withScopedArchiveEntries` via `@scope.acquireRelease`.

## Notable Finding During Verification

- Tsukuyomi's C11 lowering currently emits field index `0` when projecting record fields off unannotated `@array.get` locals (`e2.data`, `e3.path`, `entry.kind`). Typed accessor functions in `std/archive/types.tky` and `writeZipEntry : ArchiveEntry -> ...` in `std/archive/zip.tky` resolve this cleanly inside the package boundary.

## Hygiene & Boundary Verification

- Writable boundary: strictly `std/math/`, `std/heap/`, `std/deque/`, `std/archive/`, `specs/std_p3a_math_ds_archive/`, and `examples/std_p3a_math_ds_archive_proof/`.
- Lint-suppression token grep across all 6 directories -> 0 matches.
- Shell-heredoc token grep across all 6 directories -> 0 matches.
- Foreign-declaration grep across all 4 new `std/` packages -> 0 matches.
- No `_build/`, `target/`, or compiled binaries committed.
