# `std/str`

Pure Tsukuyomi string algorithms built strictly on Zig microkernel byte primitives (`@str.len`, `@str.byteAtOr`, `@str.sliceClamped`) with zero `unsafe` APIs.

This package implements the non-regressing Bucket P1a pure `.tky` migrations from `toolchain/crates/tky-runtime/zig/string.zig` without altering existing compiler builtins or runtime exports (preserving strict two-commit ABI bridge compatibility).

## API

- Compiler-wired (`@str.*` redirected to `std/str.*`; `<= 1.25x` on Linux x86_64 release): `byteAt`, `indexOfFrom`, `indexOf`, `contains`, `trimStart`, `trimEnd`, `trim`
- Pure `.tky` public APIs (compiler `@str.*` redirect held in Bucket P1b after Linux x86_64 release benchmarking exceeded `1.25x`): `slice` (1.255x), `startsWith` (1.911x), `parseInt` (1.253x), `parseIntOr` (1.425x)
- K-PRIM thin wrappers: `len`, `byteAtOr`, `sliceClamped`

Held in Bucket P1b (not yet migrated; `> 1.25x` regression vs Zig): `endsWith` (1.60x), `compare` (2.33x), `split` (1.38x on 1-byte sep), and `fromInt` (3.25x).

## Verification

```sh
tky test --no-sync std/str
tky test --no-sync --target wasm-jspi std/str
tky test --no-sync --target wasm-cm std/str
```
