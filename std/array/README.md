# `std/array` (`@array`)

Immutable-by-default arrays with Perceus `rc == 1` copy-on-write reuse plus
chunked data-parallel primitives guarded against `@fiber_local` capture.

## Key APIs

- `tabulate`, `map`, `mapWithIndex`, `concatChunks`.
- `parallelFill`, `parallelMap`, `parallelMapWithIndex` and explicit
  `*Chunked` variants with sequential fallback below threshold and structured
  error cancellation.

## Co-located Proofs & Tests

- `array_parallel_dispatch.fsl` / `array_parallel_dispatch.testplan.json`:
  Chunk dispatch, threshold fallback, and cancellation model.
- `std_collections_cow.fsl` / `std_collections_cow.testplan.json`: Immutable
  collection COW isolation specification.
- `array_test.tky`, `array_conformance_test.tky`, `array_differential_test.tky`:
  Unit, FSL conformance, and differential tests up to 50,000 elements.
