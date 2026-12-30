# `std/map`

Canonical 32-way CHAMP persistent immutable hash map implemented in zero-`unsafe` pure Tsukuyomi.

Single-owner updates (`rc == 1`) reuse nodes in place via Perceus copy-on-write while preserving full isolation for shared snapshots.

## Key API

- Types: `ChampNode k v`, `MapData k v`
- Queries: `empty`, `len`, `has`, `get`, `getOpt`, `getOr`
- Updates: `set`, `remove`
