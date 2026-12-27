# `std/mutable_buffer`

Pure Tsukuyomi `MutableBuffer` algorithms built strictly on Zig microkernel byte primitives (`@mutableBuffer.{withCapacity,len,byteAtOr,setByteAt,pushByte,pushStr,sliceClamped}`) with zero `unsafe` APIs.

This package implements the non-regressing Bucket P1a pure `.tky` migrations from `toolchain/crates/tky-runtime/zig/buffer.zig` without altering existing compiler builtins or runtime exports (preserving strict two-commit ABI bridge compatibility).

## API (Non-Regression Gate Passed)

- Safe accessors: `byteAt`, `setByte`, `slice`
- Construction & encoding: `fromString`, `pushU32BE`

Held in Bucket P1b after release spot benchmarking (`> 1.25x` regression vs Zig): `pushInt` (2.33x) and `indexOfByte` (17.00x; use `@bytes.indexOfByteSimd` or `K-PRIM` vectorized scan).

## Verification

```sh
tky test --no-sync std/mutable_buffer
tky test --no-sync --target wasm-jspi std/mutable_buffer
tky test --no-sync --target wasm-cm std/mutable_buffer
```
