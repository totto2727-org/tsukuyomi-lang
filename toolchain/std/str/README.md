# `std/str`

Pure Tsukuyomi string algorithms built strictly on Zig microkernel byte primitives (`@str.len`, `@str.at`, `@str.byteAtOr`, `@str.sliceAt`, `@str.sliceClamped`) with zero `unsafe` APIs.

This package implements the non-regressing Bucket P1a and Bucket P1b pure `.tky` migrations from `toolchain/crates/tky-runtime/zig/string.zig` without deleting Zig symbols still referenced by the pinned bootstrap seed (`seedWasm`).

## API

- Compiler-wired (`@str.*` redirected to `std/str.*`; `<= 1.25x` on Linux x86_64 release): `byteAt`, `slice`, `indexOfFrom`, `indexOf`, `contains`, `trimStart`, `trimEnd`, `trim`, `parseInt`
- Pure `.tky` public APIs (compiler `@str.*` redirect held in Bucket P1b after Linux x86_64 release benchmarking exceeded `1.25x`): `startsWith` (2.361x), `parseIntOr` (1.387x), `split` (1.375x single-byte / 0.833x multi-byte)
- Additional pure `.tky` helpers (import `"std/str"` with a non-colliding alias such as `as @std_str` to avoid shadowing the built-in `@str` namespace): `toLowerAscii`, `toUpperAscii`, `replace` (first match), `replaceAll` (all non-overlapping matches), `trimUnicode` (UTF-8 Unicode `White_Space` trimming), `join`, `repeat`, `padStart`, `count`, `lastIndexOf`, `isAsciiDigits`, `toUtf8Bytes`
- K-PRIM thin wrappers: `len`, `byteAtOr`, `sliceClamped`

Held in Bucket P1b (not wired; `> 1.25x` regression vs Zig): `endsWith` (1.699x), `compare` (1.562x; internal `lower_numeric.tky` builtin), and `fromInt` / `@int.toString` (1.772x).

## Verification

```sh
tky test --no-sync std/str
tky test --no-sync --target wasm-jspi std/str
tky test --no-sync --target wasm-cm std/str
```
