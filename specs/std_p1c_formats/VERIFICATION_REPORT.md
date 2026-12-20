# P1-C Format `std/` Packages FSL 5 Formal Verification Report

## Environment

- Verifier: `fslc-rust 5.3.0` (`/nix/store/lgzadd2s829pfkxhxd5bx0dh2k53rxj5-fsl-5.3.0/bin/fslc`)
- Core: `fsl-core 5.3.0`
- Solver: `Z3 4.16.0.0` (`native-z3`)
- Edition: `fsl 5` (`edition: next`, `fsl_edition: 5`)

## Summary Matrix

All four P1-C format specifications pass `fslc check` (0 warnings), `fslc verify` (`verified`, depth 8), `fslc verify --engine induction` (`proved`, `completeness: "unbounded"`), `fslc verify --engine explicit --deadlock error --vacuity error`, and `fslc verify --engine explicit --deadlock error --vacuity error --depth 20` (`proved`, full state closure, `deadlock.found == false`, 100% action coverage).

| Spec File | Spec Name | Reachable States | Depth Reached | Max Frontier | Full Closure | Deadlock | Domain Invariants (+ Bounds) | `trans` Props | Reachables | Actions Covered | Testplan Size | Testplan Cases (`setup` / total steps) |
| --- | --- | ---: | ---: | ---: | :---: | :---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `std_yaml_anchors.fsl` | `StdYamlAnchors` | 44 | 8 | 11 | `true` | `false` | 4 (+3 = 7) | 2 | 5 | 13/13 | 330,729 B (`depth=4`) | 181 (520 / 701; 221 avail, 40 uncov) |
| `std_xml_stack.fsl` | `StdXmlStack` | 145 | 8 | 35 | `true` | `false` | 4 (+6 = 10) | 2 | 5 | 13/13 | 417,302 B (`depth=3`) | 239 (611 / 850; 364 avail, 125 uncov) |
| `std_markdown_stream.fsl` | `StdMarkdownStream` | 18 | 4 | 7 | `true` | `false` | 4 (+4 = 8) | 2 | 5 | 8/8 | 172,057 B (`depth=4`) | 109 (237 / 346; 144 avail, 35 uncov) |
| `std_mime_multipart.fsl` | `StdMimeMultipart` | 21 | 7 | 4 | `true` | `false` | 4 (+4 = 8) | 2 | 5 | 12/12 | 178,262 B (`depth=4`) | 136 (327 / 463; 168 avail, 32 uncov) |

Total across all 4 models: **228** distinct reachable states (all with full closure and 0 deadlocks), **16** domain invariants (+17 auto-generated type bound invariants = **33** total), **8** `trans` properties, **20** `reachable` witnesses, **46/46** actions covered, and **665** `test-plan.v1` cases (**1,695** positive `setup` transitions + **665** target checks = **2,360** total steps).

## Exact Per-Spec Details

### 1. `std_yaml_anchors.fsl` (`StdYamlAnchors`)

- Maps to `std/yaml/parser.tky`: anchor definition stack (`definingAnchors`), resolved anchor table (`definedAnchors`), `maxAliasExpansions` budget enforcement, cycle protection (`AliasCycle`), unknown alias rejection (`UnknownAlias`), and clean unwind.
- Domain invariants: `NoSimultaneousDefiningAndDefined`, `DepthMatchesActiveDefinitions`, `AliasBudgetBounded`, `TerminalCleanUnwind`.
- `trans` properties: `NoExpansionDuringCycle`, `NoDocDoneWhileDefining`.
- Reachable witnesses: `ReachUnknownAliasRejected` (2), `ReachDirectCycleRejected` (3), `ReachCleanDocumentDone` (5), `ReachBudgetExceededRejected` (6), `ReachNestedAnchorsResolved` (7).

### 2. `std_xml_stack.fsl` (`StdXmlStack`)

- Maps to `std/xml/parser.tky` and `std/xml/query_emit.tky`: LIFO open/close tag stack matching, self-closing elements, strict entity validation (`InvalidEntity`), safe escaping invariant, and clean error unwind.
- Domain invariants: `StackSlotCoherence`, `BalancedDoneState`, `ErrorUnwindsCleanly`, `EscapingAlwaysSafe`.
- `trans` properties: `DepthChangesByAtMostOneOnParse`, `DoneOnlyFromEmptyStack`.
- Reachable witnesses: `ReachInvalidEntityRejected` (2), `ReachMismatchRejected` (3), `ReachSelfCloseWithEntity` (3), `ReachUnclosedRejected` (3), `ReachNestedABDone` (4).
- Testplan note: generated with `--depth 3` (417,302 B) so it stays comfortably under 1 MB (`--depth 4` was 1,005,414 B).

### 3. `std_markdown_stream.fsl` (`StdMarkdownStream`)

- Maps to `std/markdown/parser.tky`: incremental chunked streaming state machine (`StreamParser`), partial trailing-line buffering, fenced code block emission deferral, finish convergence (`blocks_emitted == expected_blocks`), and post-finish rejection (`AlreadyFinished`).
- Domain invariants: `MonotonicLineProgress`, `FenceHoldsEmissionUntilClose`, `ChunkInvarianceAtFinish`, `ExpectedBlocksBounded`.
- `trans` properties: `PartialFeedNeverEmits`, `FinishedNeverEmitsMore`.
- Reachable witnesses: `ReachPartialBuffered` (1), `ReachFencedBlockCompleted` (2), `ReachBatchTwoBlocks` (2), `ReachSplitTwoBlocks` (2), `ReachRejectAfterFinish` (3).

### 4. `std_mime_multipart.fsl` (`StdMimeMultipart`)

- Maps to `std/mime/multipart.tky`: Sans-IO multipart boundary framing state machine (`Preamble -> Headers -> Body -> Done -> Closed`), `maxParts` and `maxPartBytes` guards, malformed header rejection, strict missing closing boundary rejection, and clean close part accounting.
- Domain invariants: `PartCountBounded`, `PartAccountingCoherence`, `PartBytesScopedToBody`, `CleanCloseConservation`.
- `trans` properties: `BodyOnlyAfterHeaders`, `EmittedAdvancesOnBoundary`.
- Reachable witnesses: `ReachPrematureEofRejected` (1), `ReachEmptyMultipartClosed` (2), `ReachPartLimitRejected` (5), `ReachPartSizeRejected` (5), `ReachTwoPartsClosed` (6).
