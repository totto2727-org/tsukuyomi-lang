# `std/slab`

Pure Tsukuyomi generic generational/free-list slot arena (`SlotSlab a`) backed by `MutableArray (Option a)` and a narrow `I32` free-list.

Separate from the built-in 64-byte-aligned SIMD/FFI `Slab Int` (`@slab.*`).

## Key API

- Type: `SlotSlab a`
- Construction: `new`, `withCapacity`
- Inspection: `len`, `capacity`, `get`, `getOr`
- Mutation (`Mut`): `insert`, `set`, `remove`
