# `std/schema` (`@schema`)

Composable runtime codecs and derived `Schema` support preserving strict
4-way nullability (`T`, `Option T`, `Nullable T`, `Nullish T`, and
`Option (Nullable T)`).

## Co-located Proofs & Tests

- `std_schema_nullability.{fsl,testplan.json}`: Formal FSL 5 nullability
  specification (synced via `tky prove`).
- `schema_conformance_wbtest.tky`: Collection COW, nullability distinction, and
  JSON combinator conformance tests.
