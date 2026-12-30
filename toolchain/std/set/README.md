# `std/set`

Canonical 32-way CHAMP persistent immutable hash set implemented in zero-`unsafe` pure Tsukuyomi.

Single-owner updates (`rc == 1`) reuse nodes in place via Perceus copy-on-write.

## Key API

- Types: `SetNode a`, `SetData a`
- Queries: `empty`, `len`, `has`
- Updates & algebra: `add`, `remove`, `union`, `diff`, `fromArray`
