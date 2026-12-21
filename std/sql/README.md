# `std/sql` (`@sql`)

Typed relational SQL schema DSL, parameterized query builder over `@quote`
skeletons, `leftJoin` `Option` lifting, mandatory row-level security (RLS)
composition, and nested `SAVEPOINT` transaction management.

## Co-located Proofs & Tests

- `std_sql_tx.{fsl,testplan.json}` and `sql_query_rls_join.{fsl,testplan.json}`:
  Formal FSL 5 specs for transaction rollback, query window bounds, and
  RLS/join compilation (synced via `tky prove`).
- `sql_test.tky`, `schema_query_test.tky`: Pure unit and schema-query tests.
  Live SQLite integration and RLS/migration conformance tests run in
  `compiler/db_cli/` (which already links `std/sql_sqlite`).
