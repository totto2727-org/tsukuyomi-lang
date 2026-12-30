---
title: "FFI Overview & Zero-Copy Slab"
description: "Keep user code unsafe-free by isolating foreign calls behind Ffi capability boundaries and sharing 64-byte aligned Slab buffers."
section: "Guides"
sectionOrder: 3
group: "Systems & Interop"
groupOrder: 4
order: 1
slug: "guides/ffi-overview"
---

# FFI Overview & Zero-Copy `Slab`

Tsukuyomi forbids `unsafe` blocks in `.tky` source files. When you need to reuse an existing C, Rust, Go, Swift, Kotlin, or JavaScript/TypeScript library, declare explicit `foreign` bindings guarded by the `Ffi` capability.

## Explicit Capability Isolation

Every external call site carries `with { Ffi }` (or is wrapped inside a typed `capability` + `layer`), so pure packages can guarantee statically that they never invoke foreign code.

## Zero-Copy Numeric Buffers (`Slab Int`)

`std/slab` provides a 64-byte aligned buffer (`IBSL v1`) optimized for passing numeric arrays across language boundaries without copying:

```tky
pub fn slabLength : Slab Int -> Int
pub fn slabLength s = @slab.len s
```

On the JavaScript/Wasm side, `Slab` values expose `.toArray()` and `.release()`; call `.release()` deterministically to maintain `liveAllocations() === 0n`.

## Selective Linking

The compiler only links the foreign bridge runtimes your dependency graph actually uses. Pure Tsukuyomi binaries never pay binary-size or initialization overhead for unused bridges.

## Emitting Headers and Bindings

```sh
tky build --emit-header .
tky build --emit-go .
tky build --emit-bindings .
tky build --emit-link-args .
```

> [!WARNING]
> `c_sources` is rejected by the direct LLVM backend. Build external C/Rust/Go libraries into static archives or objects and pass them via `native_libs` inside `target native { ... }` in `tky.pkg`.

## Common Pitfalls

- Synchronous FFI calls are monitored for scheduler stalls (2–10 ms threshold). Wrap slow blocking calls in `@fiber.blocking`.
- Never return dangling pointers to stack memory from foreign libraries; copy small results into managed strings/arrays or share ownership via `Slab`.

## Next Steps

- [Native & JS/TS Language Bridges](ffi-languages.md) — language-by-language setup for C, Rust, Go, Swift, Kotlin, and TypeScript.
- [Conditional Target Compilation](../language/target-compilation.md) — gate `native_libs` and `js_host` cleanly per target.
