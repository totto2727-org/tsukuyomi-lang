# `std/bytes` (`@bytes`)

Portable 128-bit SIMD and unrolled byte/string scanning with zero-allocation
line/field range iterators and bounded binary-prefix detection (8192-byte cap).

## Co-located Proofs & Tests

- `std_bytes_simd_search.fsl` / `std_bytes_simd_search.testplan.json`: Formal
  FSL 5 specification covering SIMD lane bounds and the 8192-byte binary-prefix
  cap (synced via `tky prove`).
- `bytes_test.tky`, `bytes_conformance_test.tky`: Unit and FSL conformance
  tests.
