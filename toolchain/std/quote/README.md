# `std/quote` (`@quote`)

Typed static-skeleton expression quoting (`Expr t`) that separates immutable
structural skeletons from runtime capture slots and rejects impure nodes before
compilation or SQL binding.

## Co-located Proofs & Tests

- `quote_capture_purity.{fsl,testplan.json}`: Formal FSL 5 specification for
  static-skeleton capture purity and bind-slot invariants (synced via
  `tky prove`).
- `quote_test.tky`, `quote_wbtest.tky`, `quote_conformance_test.tky`: Unit,
  whitebox, and FSL conformance tests.
