# `std/mutable_buffer`

Pure Tsukuyomi `MutableBuffer` algorithms built strictly on Zig microkernel byte primitives (`@mutableBuffer.{withCapacity,len,at,byteAtOr,setByteAt,pushByte,pushStr,sliceClamped}`) with zero `unsafe` APIs.

This package implements the non-regressing Bucket P1a and Bucket P1b pure `.tky` migrations from `toolchain/crates/tky-runtime/zig/buffer.zig` without deleting Zig symbols still referenced by the pinned bootstrap seed (`seedWasm`).

## API (Non-Regression Gate Passed)

- Safe accessors: `byteAt`, `setByte`, `slice`
- Construction & encoding: `fromString`, `pushU32BE`, `pushInt`

Held in Bucket P1b after release spot benchmarking (`> 1.25x` regression vs Zig): `indexOfByte` (short 2.442x scalar / 1.531x SIMD; 256B 1.717x scalar / 1.455x SIMD; use `@bytes.indexOfByteSimd` or `K-PRIM` vectorized scan).

## Verification

```sh
tky test --no-sync std/mutable_buffer
tky test --no-sync --target wasm-jspi std/mutable_buffer
tky test --no-sync --target wasm-cm std/mutable_buffer
```
