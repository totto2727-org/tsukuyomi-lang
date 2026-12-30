---
title: "Collections (Array, Map, Set, Bytes & Slab)"
description: "Work with Tsukuyomi's single-sequence Array model, CHAMP Map/Set, Bytes, zero-copy Slab, and safe Option-returning APIs."
section: "Language Guide"
sectionOrder: 2
group: "Memory & Concurrency"
groupOrder: 5
order: 2
slug: "language/collections"
---

# Collections (`Array`, `Map`, `Set`, `Bytes` & `Slab`)

Tsukuyomi standardizes on a single default sequence type (`Array a`). Immutable persistent structures are the default, paired with zero-copy `Bytes` and `Slab` for systems and FFI workloads.

## `Array a` — Safe Indexing

Safe accessors never panic:

- `@array.get arr idx` returns `Option a`
- `@array.set arr idx value` returns `Option (Array a)`
- `@array.getOr arr idx fallback` returns `a`
- `@array.at arr idx` requires a statically provable `0 <= idx && idx < @array.len arr` bound (`TKY-PROVE-001` otherwise)

```tky
pub fn sumHeadTail : Array Int -> Int
pub fn sumHeadTail xs =
  let first = @array.getOr xs 0 0
  let last =
    if @array.len xs > 0 then @array.getOr xs (@array.len xs - 1) 0
    else 0
  first + last
```

## Immutable `Map` and `Set`

`std/map` and `std/set` implement 32-way CHAMP tries in pure Tsukuyomi:

```tky
pub fn countTags : Array String -> Map String Int
pub fn countTags tags =
  @array.fold (\m tag ->
    let cur = @map.getOr m tag 0
    @map.set m tag (cur + 1)
  ) (@map.empty ()) tags
```

Keys must implement `Eq` and `Hash`, which intentionally prevents raw `F32`/`F64` keys (wrap with `TotalOrderFloat` / `FiniteFloat` when needed).

## `Bytes` and `Slab`

- **`Bytes` (`std/bytes`)**: compact byte sequences for network protocols, hashing, and serialization.
- **`Slab Int` (`std/slab`)**: 64-byte aligned zero-copy buffer (`IBSL v1`) used to share large numeric buffers across C, Rust, Go, Swift, Kotlin, and JS/Wasm boundaries without copying.
- **`SlotSlab a`**: pure-Tsukuyomi generic slab container.

## Additional Data Structures

The standard library also ships `std/deque`, `std/heap`, and `std/graph` for specialized algorithms.

## Next Steps

- [Controlled Mutability (`Mut`)](mutability.md) — use `MutableArray`, `MutableBuffer`, `MutableMap`, and `MutableSet`.
- [Foreign Function Interface & `Slab`](../guides/ffi-overview.md) — pass zero-copy buffers across languages.
