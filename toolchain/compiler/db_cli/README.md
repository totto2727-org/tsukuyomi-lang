# `compiler/db_cli` (`@db_cli`)

Declarative database schema inspection, diffing, table-rebuild planning,
versioned migration generation, destructive-DDL linting, chained SHA-256
checksum verification, and D1/`workerd` SQLite target planning.

## Co-located Proofs & Tests

- `db_migrate_checksum_lint.{fsl,testplan.json}`: Formal FSL 5 specification
  for migration lifecycle, checksum verification, and batch invariants (synced
  via `tky prove`).
- Pure schema planning and checksum tests run with the ordinary suite.
- Run tky test --e2e compiler/db_cli for native migration probes, the
  generated migration oracle and live inspection. The SQL compiler and
  SQLite integration suites live in std/sql_sqlite.
