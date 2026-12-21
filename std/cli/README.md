# `std/cli` (`@cli`)

Declarative CLI builder with single-source-of-truth options, clustered short
flags, 4-stage resolution (`argv > env > config > default`), field-level
interactive `Editor` pipeline, `renderSchema`, shell completions, and
`.gitignore`-aware target discovery.

## Co-located Proofs & Tests

- `std_cli_resolution_editor.{fsl,testplan.json}`: Formal FSL 5 specification
  for the precedence lattice and editor abort order (synced via
  `tky prove`).
- `cli_test.tky`, `cli_conformance_wbtest.tky`, `cli_foundation_pbt_test.tky`:
  Unit, exhaustive 54-case precedence replay, and `@pbt`/schema suites.
