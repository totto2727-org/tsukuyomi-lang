# `compiler/db_cli` (`@db_cli`)

Declarative database schema inspection, diffing, table-rebuild planning,
versioned migration generation, destructive-DDL linting, chained SHA-256
checksum verification, and D1/`workerd` SQLite target planning.

## Co-located Proofs & Tests

- `db_migrate_checksum_lint.{fsl,testplan.json}`: Formal FSL 5 specification
  for migration lifecycle, checksum verification, and batch invariants (synced
  via `tky prove`).
- `db_cli_test.tky`, `db_cli_wbtest.tky`, `db_migrate_conformance_test.tky`,
  `sql_rls_conformance_test.tky`, `sql_ai_conformance_test.tky`,
  `live_sqlite_conformance_test.tky`, `quote_sql_db_pbt_test.tky`: Unit,
  conformance, `@pbt`, `@oracle`, and live `@sql_sqlite` integration tests.
