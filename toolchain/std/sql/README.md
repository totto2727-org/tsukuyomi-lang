# `std/sql` (`@sql`)

Typed relational SQL schema DSL, parameterized query builder over `@quote`
skeletons, `leftJoin` `Option` lifting, mandatory row-level security (RLS)
composition, and nested `SAVEPOINT` transaction management.

## Proofs and tests

- sql_query_rls_join.fsl and its test plan describe query compilation,
  parameter binding and row-level security. Unit tests cover the query API.
- The transaction contract spans SQL and the SQLite implementation. Its
  specification and plan live in std/sql_sqlite. Run tky test --e2e
  std/sql_sqlite for native transaction, query and row-level security checks.
