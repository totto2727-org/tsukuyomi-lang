# `std/concurrent` (`@concurrent`)

Thread-safe fixed-length atomic integer arrays and cache-line-padded striped concurrent maps.

## Usage

```tky
let arr = @concurrent.atomicArrayZeroed 4
let _ = @concurrent.atomicArrayFetchAdd arr 0 1 @concurrent.AcqRel
let v = @concurrent.atomicArrayLoadOr arr 0 @concurrent.Acquire 0

let m = @concurrent.mapNew ()
let _ = @concurrent.mapSet m "hits" v
let total = @concurrent.mapSize m
```

## Memory Orderings

| `MemoryOrder` | Load | Store | RMW (`fetchAdd` / `fetchSub`) | CAS (success / failure) |
| --- | --- | --- | --- | --- |
| `Relaxed` | `relaxed` | `relaxed` | `relaxed` | `relaxed` / `relaxed` |
| `Acquire` | `acquire` | `seq_cst` (promoted) | `acquire` | `acquire` / `acquire` |
| `Release` | `seq_cst` (promoted) | `release` | `release` | `release` / `relaxed` |
| `AcqRel` | `seq_cst` (promoted) | `seq_cst` (promoted) | `acq_rel` | `acq_rel` / `acquire` |
| `SeqCst` | `seq_cst` | `seq_cst` | `seq_cst` | `seq_cst` / `seq_cst` |

Incompatible orderings are promoted conservatively to preserve C11 `<stdatomic.h>` validity.

## Design

- **`AtomicIntArray`**: Native builds back storage with 64-byte-aligned C11 `_Atomic uint64_t` arrays (clamped to `[0, 16_777_216]`) using two's-complement wrapping arithmetic and a custom Perceus `drop_fn`. A private `Ref` marker ensures `@mut.withLocalMut` rejects escaping handles on all backends while remaining shareable across native fibers.
- **`ConcurrentMap k v`**: Striped hash map defaulting to 64 power-of-2 stripes (`mapWithStripes` clamps to `[1, 64]` rounded up to a power of 2). Each stripe pairs a binary `Semaphore` with a `MutableMap k v`. Per-stripe element counters occupy slots separated by stride 16 (128 bytes) inside an `AtomicIntArray` to eliminate false sharing on both 64-byte and 128-byte cache lines.
- **Lock Ordering**: `mapToArray` and `mapClear` acquire stripes strictly in ascending index order (`0 .. stripes - 1`) for deadlock-free linearizable snapshots and clears. `mapSize` sums stripe counters lock-free with `Acquire` loads after `Release` updates inside each stripe lock.

## Wasm Backends

On `wasm-jspi` and `wasm-cm`, `backend_wasm.tky` implements `AtomicArrayHandle` over `Array Ref` with zero foreign imports. Both targets currently run single-threaded without shared linear memory threads; when Wasm threads and shared memory are enabled in the runtime, `backend_wasm.tky` can swap in Wasm atomic instructions without changing the public API.

## Pure `.tky` Schedule & Fiber Combinators

`fiber_combinators.tky` adds portable Bucket P1a pure `.tky` combinators built strictly on microkernel primitives (`@fiber.{fork,join}`, `@semaphore.{make,withPermits}`):

- `RetryPolicy` (`scheduleRecurs`, `scheduleSpaced`, `scheduleExponential`, `scheduleMaxRetries`, `scheduleMaxAttempts`, `scheduleDelayMs`)
- Non-cancelling structured combinators (`forkJoinPair`, `mapBounded`)

Held in Bucket P1b after release spot benchmarking (`> 1.25x` regression vs Zig): `retryResult` (1.47x; Stage 2/3) and `forkJoinAll` (1.40x; Stage 2). Cancelling `zip`, `all`, `race`, and `timeout` remain in the runtime until a Bucket K `fiber.cancel` primitive is exposed to `.tky`.

## Verification

```sh
tky test toolchain/std/concurrent
```
