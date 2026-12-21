# `std/term` (`@term`)

Effect-native terminal capability, deterministic color policy lattice
(`ColorChoice` × `NO_COLOR` × `TERM=dumb` × `CLICOLOR_FORCE` × `isTty`), ANSI
SGR helpers, size formatters, and progress-bar renderers.

## Co-located Proofs & Tests

- `std_term_color_policy.fsl` / `std_term_color_policy.testplan.json`: Formal
  FSL 5 color-policy lattice and bar-width specification (synced via
  `tky prove`).
- `term_test.tky`, `term_wbtest.tky`, `term_conformance_test.tky`: Unit,
  mock-terminal whitebox, and FSL conformance tests.
