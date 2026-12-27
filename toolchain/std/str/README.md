# `std/str`

Pure Tsukuyomi string algorithms built strictly on Zig microkernel byte primitives (`@str.len`, `@str.byteAtOr`, `@str.sliceClamped`) with zero `unsafe` APIs.

This package implements the non-regressing Bucket P1a pure `.tky` migrations from `toolchain/crates/tky-runtime/zig/string.zig` without altering existing compiler builtins or runtime exports (preserving strict two-commit ABI bridge compatibility).

## API (Non-Regression Gate Passed)

- Primitive wrappers: `len`, `byteAt`, `byteAtOr`, `slice`, `sliceClamped`
- Search: `startsWith`, `indexOfFrom`, `indexOf`, `contains`
- Trimming: `trimStart`, `trimEnd`, `trim`
- Integer parsing: `parseInt`, `parseIntOr`

Held in Bucket P1b after release spot benchmarking (`> 1.25x` regression vs Zig): `endsWith` (1.60x), `compare` (2.33x), `split` (1.38x on 1-byte sep), and `fromInt` (3.25x).

## Verification

```sh
tky test --no-sync std/str
tky test --no-sync --target wasm-jspi std/str
tky test --no-sync --target wasm-cm std/str
```
