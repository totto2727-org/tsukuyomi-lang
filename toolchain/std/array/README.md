# `std/array` (`@array`)

Immutable-by-default arrays with Perceus `rc == 1` copy-on-write reuse plus
chunked data-parallel primitives guarded against `@fiber_local` capture.

## Key APIs

- `get`, `set` and `slice` return `Option`. An invalid index or half-open range yields `None`.
  Use `getOr` for an explicit default or `at` when the index is proved in bounds.
  The discouraged `unsafeGet`, `unsafeSet` and `unsafeSlice` alternatives trap on invalid inputs.
- `@mutableArray.withCapacity` creates an empty array. A negative reservation hint or a hint above 16,777,216 acts as zero,
  as it does for mutable maps, sets and buffers.
- `tabulate`, `map`, `mapWithIndex`, `concatChunks`.
- `sort` and `sortBy` use a pure-`.tky` merge sort backed by bounds-guarded `@array.at` with zero `Option`/`Tuple` allocations (default `sort` requires `Ord`; raw floats use `@float.sortTotalOrder`).
- `[...]` literals construct immutable `Array` values directly (retired `List`, `@list.*`, and `fromList`/`toList` aliases are removed); empty and static constant literals immortalize in `.rodata`, and fixed-width primitives pack into flat `1B`/`2B`/`4B`/`8B` storage.
- `parallelFill`, `parallelMap`, `parallelMapWithIndex` and explicit
  `*Chunked` variants require `Async`, even when the input is small enough for
  sequential execution. An error cancels sibling tasks.

## Co-located Proofs & Tests

- `array_parallel_dispatch.fsl` / `array_parallel_dispatch.testplan.json`:
  Chunk dispatch, threshold fallback, and cancellation model.
- `../integration/std_collections_cow.fsl` / `../integration/std_collections_cow.testplan.json`: Immutable
  collection COW isolation specification.
- `array_test.tky`, `array_conformance_test.tky`, `array_differential_test.tky`:
  Unit, FSL conformance, and differential tests up to 50,000 elements.
