# `std/` Priority 2 Shard B (`@num`, `@graph`, `@parser`, `@i18n`) Verification Report

## Summary

All four pure portable `.tky` standard library packages (`std/num/`, `std/graph/`, `std/parser/`, `std/i18n/`), all four FSL 5 specifications (`specs/std_p2b_num_graph_parser_i18n/*.fsl` + `*.testplan.json`), all four `fsl-testgen`-generated conformance harnesses wired to real package adapters, the native `tky prove` proof suite, and the `@pbt`/`@oracle` test suite pass every verification layer with **0 errors**, **0 warnings**, **0 counterexamples**, **0 deadlocks**, **0 vacuous actions**, **0 failures**, and **0 Perceus RC leaks**.

## Package Deliverables & Effect-ization Compliance

All packages are **100% pure portable `.tky`** (zero `foreign` declarations, zero `allow(`, zero shell heredocs `<<`, zero `Layer.merge`/`Layer.mergeAll`, immutable-by-default `Array`/`Map`/`Set`, zero chained `.field` projections on non-`Var` expressions, zero 2-level nested constructor match patterns):

1. **`std/num/` (`@num`)**:
   - Arbitrary-precision `BigInt` (little-endian base `10^9` limbs, overflow-free `Int64` multiplication and `i64Min` handling, binary-search-per-limb long division, `pow`, `gcd`, `lcm`), exact decimal `BigDecimal` (canonical scale normalization, `MAX_DECIMAL_SCALE = 1000` guard, scientific-notation parser, rounding modes `HalfUp`/`HalfEven`/`Floor`/`Ceil`/`Trunc`), reduced `Rational` (`den > 0`, `gcd(|num|, den) == 1`, `0 => den = 1`), and `BigDecimal`-backed `Complex`.
   - Structured Schema-derived errors: `NumericErrorKind`, `NumericError`, `NumericErrorInfo`, `toErrorInfo`, `orRaise`, and `*OrRaise` entrypoints with `! [NumericError] with {}`.
2. **`std/graph/` (`@graph`)**:
   - Pure immutable directed/undirected `Graph` (BFS, DFS, Kahn topological sort with cycle detection, Dijkstra shortest path + `graphDijkstraAll`, Kosaraju 2-pass SCC), persistent `RedBlackTree` (flattened Okasaki insert + Kahrs/Germane-Might delete, range queries, min/max, `rbtValidateInvariants`), and byte-keyed `Trie` (prefix lookup, pruning remove, deterministic sorted autocomplete).
   - Structured Schema-derived errors: `GraphErrorKind`, `GraphError`, `GraphErrorInfo`, `toErrorInfo`, `orRaise`, and `*OrRaise` entrypoints with `! [GraphError] with {}`.
3. **`std/parser/` (`@parser`)**:
   - Sans-IO parser combinators (`pure`, `fail`, `lazy`, `label`, `eof`, `anyChar`, `satisfy`, `char`, `tag`, `takeWhile`, `takeWhile1`, `spaces`, `spaces1`, `digit`, `ident`, `intLiteral`, `map`, `flatMap`, `seq`, `keepLeft`, `keepRight`, `between`, explicit `attempt` rollback, `orElse`, `choice`, `optional`, `many`, `many1`, `sepBy`, `sepBy1`), rich `line:col` + `expected`/`found` `ParseError`, Pratt precedence-climbing table (prefix, postfix, left/right-assoc infix, longest-token-first), and incremental chunked state machine + `@stream.Stream` adapters (`streamParseDelimited`, `streamParseLines`, `streamParseAll`).
   - Structured Schema-derived errors: `ParseErrorKind`, `ParseError`, `ParseErrorInfo`, `formatParseError`, `toErrorInfo`, `orRaise`, and `*OrRaise` entrypoints with `! [ParseError]`.
4. **`std/i18n/` (`@i18n`)**:
   - Zero-IO BCP 47 tag parser & canonicalizer, deduplicated fallback chain, `negotiateLocale`, integer milli-weight `Accept-Language` parser, total CLDR cardinal rules (`ja`/`zh`/`ko`/`vi`/`th`/`id`/`ms`/`tr`, `en`/`de`/`es`/`it`/`pt`/`nl`/`sv`/`da`/`nb`/`nn`/`no`/`el`/`fi`/`hu`, `fr`, `ar`, `ru`/`uk`/`sr`/`hr`/`bs`, `pl`, `cs`/`sk`, `cy`) + `en` ordinal rules across all 6 `PluralCategory` constructors, typed `Catalog` interpolation & pluralization, and deterministic `Locale` Effect capability with `EnUsLayer`, `JaJpLayer`, `ArEgLayer`, `RuRuLayer`, `FrFrLayer`, `ZhHantTwLayer`, `ScopedLocaleLayer`, and `withLocale` (`Layer.provideMerge` composition tested in `std/i18n/i18n_wbtest.tky` and `examples/std_p2b_num_graph_parser_i18n_proof/pbt_oracle_test.tky`).
   - Structured Schema-derived errors: `I18nErrorKind`, `I18nError`, `I18nErrorInfo`, `toErrorInfo`, `orRaise`, and `*OrRaise` entrypoints with `! [I18nError]`.

## FSL 5 Model Checking (`fslc` 5.3.0 / Z3 4.16.0.0)

| Spec | `check` | `verify` (BMC) | `explicit` (`--deadlock error --vacuity error`) | `induction` | States | Closure / Depth | Invariants (User / Total) | `reachable` | Testplan |
| --- | --- | --- | --- | --- | ---: | --- | --- | ---: | --- |
| `std_num_decimal_rational.fsl` | `ok` (0 warnings) | `verified` | `proved` | `proved` (unbounded) | 25 | `True` / 5 | 4 / 6 | 4 | depth 4: 101 cases, 195,082 B |
| `std_graph_topo_rbt.fsl` | `ok` (0 warnings) | `verified` | `proved` | `proved` (unbounded) | 36 | `True` / 5 | 4 / 8 | 4 | depth 4: 117 cases, 220,559 B |
| `std_parser_chunk_attempt.fsl` | `ok` (0 warnings) | `verified` | `proved` (`--depth 12`) | `proved` (unbounded) | 44 | `True` / 8 | 5 / 12 | 4 | depth 3: 98 cases, 161,943 B |
| `std_i18n_bcp47_plural.fsl` | `ok` (0 warnings) | `verified` | `proved` | `proved` (unbounded) | 20 | `True` / 3 | 4 / 8 | 7 | depth 4: 99 cases, 118,366 B |

Total conformance testplan cases generated and executed against real package adapters: **415/415** (all `.testplan.json` files `< 250 KB`, strictly `< 1 MB`).

## `fsl-testgen` Conformance Harness Verification

| Check | Command | Result |
| --- | --- | --- |
| Protocol 1 Plugin Check | `PATH="$PWD/_build/bin:$PATH" fsl-testgen plugin-check "$PWD/_build/bin/fsl-testgen-target-tky"` | Exit 0 (`24 checks, 0 failed`) |
| Protocol 1 End-to-End Generate | `PATH="$PWD/_build/bin:$PATH" fsl-testgen generate --target tky --allow-unwired` (stdin JSON) | Exit 0 (`4,254 bytes`, info diagnostic emitted) |
| Standalone Testplan Generation | `./_build/bin/fsl-testgen-target-tky --testplan <file> -o <wbtest.tky>` | 4/4 harnesses generated & wired to real `@num`/`@graph`/`@parser`/`@i18n` adapters |

## Native Verification Commands & Results

| Command | Exit | Result |
| --- | ---: | --- |
| `./_build/bin/tky check .` | 0 | `OK: checked .` |
| `./_build/bin/tky check --target wasm examples/std_p2b_num_graph_parser_i18n_proof` | 0 | `OK: checked examples/std_p2b_num_graph_parser_i18n_proof` |
| `./_build/bin/tky prove examples/std_p2b_num_graph_parser_i18n_proof` | 0 | `OK: proved 25 contract obligation(s) and 4 flow(s)` (`NumericDivLifecycle`, `GraphTopoLifecycle`, `ParserStreamLifecycle`, `I18nLocaleLifecycle`) |
| `./_build/bin/tky run --backend cranelift examples/std_p2b_num_graph_parser_i18n_proof` | 0 | `OK: std_p2b_num_graph_parser_i18n_proof` |
| `./_build/bin/tky test examples/std_p2b_num_graph_parser_i18n_proof` | 0 | **665/665 PASS** (425 whitebox + 240 blackbox; includes 415/415 FSL conformance tests, 3 `@pbt`, 2 `@oracle` MBT + Graph topo invariant, 1 cross-package integration test; 0 failures, 0 Perceus RC leaks) |

## Hygiene & Boundary Audit

- Writable boundary: strictly `std/num/`, `std/graph/`, `std/parser/`, `std/i18n/`, `specs/std_p2b_num_graph_parser_i18n/`, and `examples/std_p2b_num_graph_parser_i18n_proof/`.
- `grep -rn --exclude-dir=_build "allow("` -> `0` matches.
- `grep -rn --exclude-dir=_build "<<"` -> `0` matches.
- `grep -rn --exclude-dir=_build "foreign "` -> `0` matches.
- `grep -rn --exclude-dir=_build "Layer\.merge"` -> `0` matches.
- No `_build/`, `target/`, or compiled binaries committed.
