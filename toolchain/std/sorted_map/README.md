# `std/sorted_map`

Persistent ordered map backed by a Hirai–Yamamoto `(Δ = 3, Γ = 2)` weight-balanced binary search tree, implemented in zero-`unsafe` pure Tsukuyomi.

`SortedMap k v` uses a direct two-variant opaque ADT (`Tip` unboxed, `Bin` boxed) without an outer wrapper record. Every update arm destructures its fields without retaining the matched parent node, allowing Perceus to release unique parent nodes (`rc == 1`) before descending and recycle node slots in place while keeping shared snapshots completely isolated.

## Key API

- Type: `SortedMap k v` (implements `PartialEq` and `Eq` via `O(n)` synchronized in-order traversal)
- Construction: `empty`, `singleton`, `fromArray` (`O(n)` direct build when strictly ascending, `O(n log n)` fold with last-wins duplicates otherwise)
- Queries: `len`, `isEmpty`, `has`, `get`, `getOr`, `minEntry`, `maxEntry`, `range`, `equal`
- Updates: `set`, `remove`
- Traversals (sorted ascending in `O(n)` without sorting): `entries`, `keys`, `values`, `toArray`

## Key Ordering

Builtin ordered types (`Int`, `I8..U64`, `BigInt`, `BigDecimal`, `String`, `Bool`) work across all packages.

Known upstream compiler limitation: `compiler/mir_lower_ext/lower_numeric.tky` (`findImplMethodSymWs` / `findGenericImplAndEnqueue`) searches only `std/sorted_map`'s own `traitPackages` during cross-package operator monomorphization, so downstream user-defined `impl PartialOrd` / `impl PartialEq` keys defined outside `std/sorted_map`'s imports require compiler trait-scope widening before working via `<`, `>`, `<=`, `>=`, `==`, or `!=`.

## Formal Verification

- `sorted_map_invariants.fsl`: bounded FSL 5 model checking size, presence, min/max tracking, balance/BST invariants, and persistent snapshot isolation (`fslc verify --engine explicit --deadlock error --vacuity error`).
