# `std/map`

32-way CHAMP persistent immutable hash map with a flat unsorted `CLeaf` (up to 16 entries) fast path, implemented in zero-`unsafe` pure Tsukuyomi.

Single-owner updates (`rc == 1`) reuse nodes and leaf arrays in place via Perceus copy-on-write while preserving full isolation for shared snapshots.

Default iteration (`entries`, `toArray`, `keys`, `values`) is **unordered** (zero sorting). Use `entriesSorted` or `keysSorted` when ascending key order is required.

## Key API

- Types: `ChampNode k v`, `MapData k v`
- Queries: `empty`, `len`, `has`, `get`, `getOpt`, `getOr`, `equal`
- Updates: `set`, `remove`, `fromArray`
- Iteration: `entries`, `toArray`, `keys`, `values` (unordered); `entriesSorted`, `keysSorted` (ascending key order)
- Traits: `PartialEq` (`k : Eq, v : PartialEq`), `Eq` (`k : Eq, v : Eq`) — order-independent equality with same-index `CLeaf` fast path
