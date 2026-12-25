# std/regex Security and Complexity Audit (Item 360)

Baseline: commit `36f2b318` on branch `feat/regex-security-audit` (Tsukuyomi layout in this worktree).
Audited surface: `std/regex/regex.tky`, `std/regex/limits_test.tky`, `std/regex/regex_test.tky`,
`std/regex/regex_coverage_test.tky`, `std/regex/README.md`,
`std/regex/std_regex_linear_nfa.fsl`, and the FSL conformance replay in
`std/regex/p1a_conformance_test.tky`.

## 1. Summary

- The engine is a Thompson NFA / ordered PikeVM. It does not backtrack, so catastrophic
  backtracking patterns such as `(a+)+$`, `(a|a)*b`, `(a*)*`, `(a+)*b`, and nested quantifiers
  stayed linear in every measured input length. No exponential case was observed.
- The serious complexity defect was in all-match APIs. `capturesAll`, `findAll`, `replaceAll`,
  `split`, checked replacement, and stream capture adapters repeatedly called a fresh
  `capturesFromPos` after each match. A pattern such as `a*b|a` on a long run of `a` scanned the
  remaining suffix for every single-character match, producing quadratic time. At length 1000
  baseline `findAll` took 4,386 ms; the fixed single-pass scan took 41 ms (107x). At length 8000
  the fixed scan took 323 ms, and doubling the input doubled the time.
- Character-class membership used a linear scan over raw ranges and duplicate ranges were neither
  merged nor bounded. Classes are now sorted and merged, membership is binary search in O(log R),
  merged ranges are capped at 4096 per class with the new `ClassRangeLimitExceeded` error, and
  class range storage is charged to the compile memory budget (`24R` logical cells).
- The literal substring fast path used byte search for any non-syntax pattern, including raw
  invalid UTF-8 bytes. A one-byte invalid pattern could match a continuation byte inside a valid
  scalar, bypassing scalar semantics. The fast path now requires valid UTF-8, while preserving
  native substring performance for valid ASCII and multibyte literals.
- The public API signatures are unchanged. Internal mutation remains explicit with `{ Mut }`
  and `@mut.withLocalMut`; public entry points remain pure and return `Result`, `Option`, or `!`.
  `RegexError` gained one variant; repository callers use `toErrorInfo` and message text, with no
  exhaustive `RegexErrorKind` matches outside `std/regex` (search covered `std/cli`, `std/csv`,
  `tools/{tawk,tfd,tgrep,tjq}`, and the rest of `std`/`compiler`/`examples`).

## 2. Measurement Method

Measurements ran locally on the macOS ARM64 host with the C11 backend (`tky build --backend c`),
using the same compiler and only changing the `std/regex` package between the baseline and fixed
binaries. Each benchmark compiled the regex before starting the timer, then timed one operation on
a prebuilt input, using `@clock.nowMs`. Tables report milliseconds; timers have 1 ms resolution, so
`0` means below 1 ms. This is not a cross-engine comparison and no Cranelift or Wasm timing is
reported. The host was shared with other Orca workers, so absolute millisecond values can move
slightly; the repeated-input ratios are the meaningful result.

Reproduction sources live in the task scratch directory as benchmark drivers built from the
repository `std/regex` package. Validation tests are committed under `std/regex/`.

## 3. ReDoS / Time-Complexity Measurements

### 3.1 Single-search patterns (baseline / fixed, ms)

Input length `n` counts repeated pattern units; `invalid_mixed` repeats
`a` + raw `0x80` + `あ` per unit. `captures` is one PikeVM search with capture extraction; the
others are `isMatch`. All entries are `baseline/fixed`.

| Scenario        | Pattern / input                            |                               n=1000 |    n=2000 |    n=4000 |      n=8000 |
| --------------- | ------------------------------------------ | -----------------------------------: | --------: | --------: | ----------: |
| dollar          | `(a+)+$` on `a^n!`                         |                                13/14 |     27/27 |     54/55 |     108/108 |
| alt_same        | `(a                                        |                         a)*b`on`a^n` |     18/19 |     38/37 |       75/74 | 149/148   |
| star_only       | `(a*)*` on `a^n`                           |                                  0/0 |       0/0 |       0/0 |         0/0 |
| star_b          | `(a*)*b` on `a^n`                          |                                16/17 |     33/33 |     65/66 |     132/132 |
| plus_star_b     | `(a+)*b` on `a^n`                          |                                15/15 |     31/31 |     63/63 |     126/126 |
| nested_b        | `(a+)+b` on `a^n`                          |                                15/15 |     30/30 |     60/60 |     119/119 |
| nested_captures | `captures` of `(a+)+b` on `a^n` (no match) |                                17/17 |     35/34 |     70/70 |     140/139 |
| alt_aa_b        | `(a                                        |                        aa)+b`on`a^n` |     20/20 |     40/40 |       80/80 | 160/159   |
| long_alt        | `a                                         | `repeated 200 +`b`on`z^n` (no match) |   576/574 | 1154/1154 |   2302/2298 | 4613/4600 |
| nested_quant    | `(a{0,20}){0,20}b` on `a^n`                |                            1487/1477 | 2978/2973 | 5983/5992 | 11972/11840 |
| prefix          | `foo(a+)+b` on `foo` + `a^n`               |                                17/17 |     33/33 |     65/66 |     131/131 |
| anchor          | `^(a+)+b` on `a^n`                         |                                10/10 |     20/19 |     39/39 |       79/79 |
| ci_nested       | `compileIgnoreCase "(a+)+b"` on `A^n`      |                                14/16 |     30/30 |     60/60 |     119/121 |
| utf8            | `(あ+)+b` on `あ^n`                        |                                18/17 |     35/34 |     69/69 |     137/137 |
| invalid_mixed   | `(a+)+b` on `(a + 0x80 + あ)^n`            |                                38/37 |     75/75 |   152/150 |     298/299 |
| literal_ascii   | `zz` on `x^n` + `zz`                       |                                  0/0 |       0/0 |       0/0 |         0/0 |
| literal_utf8    | `東京` on `x^n` + `東京`                   |                                  0/0 |       0/0 |       0/0 |         0/0 |

Every doubling of `n` approximately doubles the work, including the pathological nested
quantifier and long alternation. The larger constants for `nested_quant` (about 827 VM
instructions) and `long_alt` (201 branches, about 607 instructions) reflect the linear factor `M`
in O(N*M), not backtracking. `star_only` returns immediately on its first successful match.

### 3.2 Character-class normalization (baseline / fixed, ms)

`class_dup` uses `[` + 2048 copies of `a` + `]` on `b^n` (`isMatch`, no match, so every input
character checks membership). `class_negdup` uses `[^` + 2000 copies of `a` + `]` on `b^n`
(`findAll`, `n` matches).

| Operation / scenario   | n=500 | n=1000 | n=2000 | n=4000 |
| ---------------------- | ----: | -----: | -----: | -----: |
| `isMatch` class_dup    |   —/— |   73/8 | 146/17 | 295/34 |
| `findAll` class_negdup | 44/12 |  86/23 | 173/45 | 345/92 |

Sorting, merging duplicate/adjacent ranges, and binary-search membership change the duplicate
class constant by about 9x while keeping the same O(N) scaling. The test suite also verifies that
4096 merged ranges compile, 4097 fail with `ClassRangeLimitExceeded` (positive and negated), and
membership still matches normalized ranges.

### 3.3 All-match quadratic path (baseline / fixed, ms)

Pattern `a*b|a` on `a^n` matches one `a` at each position. Baseline repeated a fresh search for
every match; the fixed implementation records all non-overlapping ranges in one forward scan.
`capturesAll` additionally extracts captures for the selected spans with fixed-end PikeVM runs.

| Operation     | n=250 base/fixed | n=500 base/fixed | n=1000 base/fixed | n=2000 fixed | n=4000 fixed | n=8000 fixed |
| ------------- | ---------------: | ---------------: | ----------------: | -----------: | -----------: | -----------: |
| `findAll`     |           286/10 |          1100/20 |           4386/41 |           81 |          161 |          323 |
| `replaceAll`  |           283/17 |          1102/33 |           4382/66 |          133 |          268 |          533 |
| `split`       |           280/10 |          1105/20 |           4398/40 |           80 |          161 |          322 |
| `capturesAll` |           283/16 |          1101/34 |           4370/65 |          131 |          281 |          545 |

Earlier baseline measurements on the same baseline binary at n=2000 took 17,363 ms for
`findAll`, and `replaceAll`, `split`, and `capturesAll` each exceeded a 30 s timeout. The fixed
implementation doubles time for every doubling of input length from 250 through 8000, giving a
107x speedup at n=1000 and eliminating the quadratic suffix rescan. Semantics (leftmost-first
spans, anchors, duplicate-empty skip, UTF-8 scalar advance, aligned invalid-byte starts, and stream
`maxMatches` overflow offsets) are checked against a `capturesFromPos` reference implementation in
4,953 differential cases (1,113 selected + 3,840 generated fuzz cases, zero mismatches).

## 4. Resource Exhaustion and Boundary Tests

Observed with committed blackbox tests (`std/regex/limits_test.tky`, `std/regex/regex_test.tky`) and
the stress probe used to time the largest source inputs.

| Case                                                                   | Result                                                                                                 |
| ---------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------ |
| `(a{1000}){1000}`                                                      | `InstructionLimitExceeded` at plan end; no overflow or emission                                        |
| `a` repeated 65,536 bytes                                              | `InstructionLimitExceeded` at offset 65536 (281 ms)                                                    |
| `a` repeated 65,537 bytes                                              | `CompileWorkLimitExceeded` at offset 0 (pre-parse source check)                                        |
| `a                                                                     | `repeated 3000 +`b`                                                                                    | `InstructionLimitExceeded` at offset 6001 (19 ms) |
| 64 nested groups / 65 nested groups                                    | 64 compiles and matches; 65 returns `DepthLimitExceeded`                                               |
| 10,000 unclosed `(`                                                    | `DepthLimitExceeded` at offset 64, no deep recursion                                                   |
| `[a]` budget cells 170 / 169                                           | 170 compiles; 169 returns `MemoryLimitExceeded`                                                        |
| `[ac]` budget cells 210 / 209                                          | 210 compiles; 209 returns `MemoryLimitExceeded`                                                        |
| 4096 / 4097 merged class ranges                                        | 4096 compiles; 4097 returns `ClassRangeLimitExceeded` at offset 0                                      |
| `[^` with 4097 merged ranges                                           | `ClassRangeLimitExceeded` at offset 0                                                                  |
| `CompileLimits` field `-1`                                             | Each field clamps to zero and fails with its corresponding limit kind                                  |
| Values above default ceilings                                          | Clamped to defaults; boundary compile succeeds                                                         |
| `a{0}` / `^a{1000}$` / `a{1001}`                                       | Zero matches empty; 1000 matches exactly 1000 but not 999/1001; 1001 returns `QuantifierLimitExceeded` |
| Stream `maxMatches` 3 / 2 / 0 on `a*` over `"bb"`                      | 3 captures succeeds; 2 fails with `StreamLimitExceeded` offset 2; 0 fails at offset 0                  |
| Stream `maxMatches=1` on `b*` over `"bb"`                              | Succeeds with one match; duplicate trailing empty is skipped before the limit check                    |
| `replaceAllWithLimit` empty matches on `"ab"`, max bytes 5 / 4         | 5 returns `"xaxbx"`; 4 fails with `OutputLimitExceeded` offset 4                                       |
| Invalid UTF-8 literal pattern (`0x80`) vs raw `0x80`, `"Ā"`, and `"�"` | No byte-substring false match; scalar replacement semantics preserved                                  |
| 200,000 raw continuation bytes, `findAll "a"`                          | Completes without stack overflow (`len=0`, 1,619 ms)                                                   |
| 20,000 ASCII `a`, `findAll "a"`                                        | Completes linearly (`len=20000`, 494 ms)                                                               |

The compile budget sources checked include `RegexErrorKind` schema derivation and all repository
callers of `@regex`. No caller outside `std/regex` matches `RegexErrorKind` exhaustively: they
format errors through `@regex.toErrorInfo`. The new variant therefore needs no external match-arm
change; `std/regex/p1a_conformance_test.tky` was updated for the expanded FSL all-match actions.

## 5. Fixes Applied

1. **Single-pass all-match scan** (`std/regex/regex.tky`):
   - Added `AllThread`, `MatchRanges`, `RangeState`, `AllCtx`, `scanAllRanges`, and the
     `addAllThread`/`stepAllThreads`/`drainLoop`/`runAllLoop` scanner.
   - Keeps at most one thread per nonterminal program counter per generation, tracks the owning
     start offset, records the best end per start, commits leftmost matches in order, and prunes
     starts covered by a tentative leftmost span. Capture slots are rebuilt only for selected
     non-overlapping spans through `capturesAtKnownEnd` and fixed-end PikeVM stepping.
   - Rewired `capturesAll`, `findAll`, `replace`, `replaceAll`, checked replacement, `split`, and
     stream `recordCaptures` to the scan. `replace`/`replaceWithLimit` remain one search.
   - Preserved `alignStart` epoch alignment (including raw continuation bytes), `IStart`/`IEnd`/
     word-boundary checks, leftmost-first ordering, duplicate-empty skipping before match limits,
     scalar advancement after empty matches, and `maxMatches` excess offsets.
   - Added `entryPc` to `CompiledRegex` so the scanner starts at the body entry without the
     unanchored `ISplit`/`IScan` prefix; `startPc` remains unchanged for single searches.
2. **Character-class hardening**:
   - Sorts and merges overlapping/adjacent ranges in `normalizeRanges`, uses binary search in
     `scalarInRanges`, and caps merged ranges at 4096 (`ClassRangeLimitExceeded`).
   - Added `rangeCells = 24 * merged-range count` to the compile memory budget and clamped
     counters to avoid overflow.
   - Verified class membership for positive, negated, and ignore-case classes against the old
     semantics with differential tests.
3. **Literal fast path correctness**:
   - `plainLiteral` now requires syntax-free valid UTF-8 (ASCII fast path is unchanged, valid
     multibyte literals keep `@str.contains` performance via `@unicode.isValidUtf8`).
   - Invalid raw-byte patterns no longer use byte substring search, eliminating the
     byte-vs-scalar false match.
4. **Regression tests and documentation**:
   - Added budget clamp, class cap/normalization, depth/quantifier boundary, stream match-limit,
     empty-match output-limit, all-match semantics, literal fallback, and linear-scaling tests.
   - Updated `std/regex/README.md` with the class limit, `24R` memory accounting, O(log R)
     membership, and the single-pass all-match behavior.
   - Extended `std_regex_linear_nfa.fsl` with a bounded all-match scan state machine
     (`AllScanning`/`AllDone`, `start_all_scan`, `step_all_scan_1/3`, `commit_all_span`,
     `finish_all_scan`) and monotonic/work-bound invariants; regenerated
     `std_regex_linear_nfa.testplan.json` (305 cases) and updated the CSV conformance replay.
5. **Resource and API compatibility**:
   - All public function signatures remain identical to `36f2b318`, including the Item 350
     public API surface.
   - Internal mutation stays behind explicit `{ Mut }` annotations and `@mut.withLocalMut` entry
     points; public signatures stay pure.
   - New bounds checks were added where the scanner indexes mutable arrays so `tky prove`
     obligations pass without weakening checks.

## 6. Residual Constraints

- Fixed-pattern all-match time is O(N*M) plus output size, with M the compiled instruction count.
  Nested quantifiers and long alternations are linear but can have a large constant
  (`nested_quant` at n=8000 was 11.8 s). Untrusted patterns should use tighter `CompileLimits`;
  untrusted input should be bounded by the caller or by stream `maxRecordBytes`.
- The all-match scanner allocates O(N+M) auxiliary integer arrays (`ends`, `live`, visited/owner
  generations) before returning materialized output. Unchecked APIs do not bound N; checked
  stream adapters check `maxRecordBytes` first. `replaceAllWithLimit` bounds output bytes but not
  input length.
- Output arrays and replacement strings are still materialized as required by the public API;
  `maxMatches` is available through `StreamLimits` and is not a parameter of the unchecked
  `findAll`/`capturesAll`/`split` functions.
- Capture extraction is linear in N for a fixed pattern because selected spans are
  non-overlapping, though each span costs O(M*S) PikeVM work with S capture slots. Very large
  capture slot counts remain bounded by the compile memory budget.
- The regex language intentionally has no backreferences or look-around; ASCII-only case folding,
  word boundaries, and shorthand classes are unchanged. Invalid UTF-8 bytes use the existing
  replacement-scalar and `alignStart` behavior, including skipping leading continuation-byte
  offsets when a search starts there.
- FSL verification is bounded (depth 8, M=3/input_len=3 model) and models the linear work bound
  and monotonic commit rules, not a full proof of every Rust/C/Wasm runtime interaction. The
  conformance replay complements it with executable regression cases.
- Measurements are single-run C11-host numbers under a shared machine load; they establish
  scaling and order-of-magnitude improvements, not portable wall-clock guarantees.

## 7. Validation Record

Commands were run in this worktree with the prebuilt C11 compiler and repository standard
library. Timing numbers in Section 3 come from the same C11 backend; Cranelift was checked for
functional parity, not timed.

| Command                                                      | Result                                                                                       |
| ------------------------------------------------------------ | -------------------------------------------------------------------------------------------- |
| `tky check std/regex`                                        | `OK: checked std/regex`                                                                      |
| `tky prove --no-sync std/regex`                              | `OK: proved 5128 contract obligation(s) and 3 fsl check(s) in std/regex`                     |
| `fslc check std/regex/std_regex_linear_nfa.fsl`              | `result: ok`, no warnings                                                                    |
| `fslc verify std/regex/std_regex_linear_nfa.fsl`             | `result: verified`; 12 invariants, 3 transitions, 3 reachables                               |
| `tky test --backend c std/regex`                             | 24 tests passed (all blackbox tests)                                                         |
| `tky test --backend cranelift std/regex`                     | 24 tests passed (all blackbox tests)                                                         |
| `tky test --backend c std/csv`                               | 18 tests passed, including `conformance replay std_regex_linear_nfa testplan against @regex` |
| `tky test --backend c std/cli`                               | 18 tests passed                                                                              |
| `tky check std/cli`, `tky check std/csv`                     | `OK: checked std/cli`, `OK: checked std/csv`                                                 |
| Differential reference harness                               | 4,953 cases, 0 mismatches (all spans, captures, replace, split)                              |
| `fslc testplan std/regex/std_regex_linear_nfa.fsl --depth 4` | regenerated 305-case `std_regex_linear_nfa.testplan.json`                                    |

Repository tool packages `tools/{tawk,tfd,tgrep,tjq}` were also checked for regex error handling.
Their current baseline fails `tky check` with pre-existing `TKY-EFF-002` missing `Mut` errors in
unrelated lexer/parser/state functions; the same failures reproduce against the baseline
`std/regex` overlay. No `RegexErrorKind` exhaustive match or regex-specific signature failure was
found, so no tool source was changed.

`ael lock` on this worktree refreshes 106 verifier hashes across the repository because the
baseline `.ael/ael.lock` is already stale. To keep this audit's commit within the requested
`std/regex`/tests/FSL/docs scope, `.ael/ael.lock` was restored to HEAD; the integration owner
should run the normal AEL lock refresh with the rest of the workspace when merging.

## 8. Phase 2 Re-Audit (`9ef823b`)

### 8.1 Scope and resolution of F-1/F-2

Re-audited commit `9ef823b103997cba3e6cbd0f18a3900c0e4c8309` on `feat/regex-phase2-dfa`
against the previous audited commit `9f9f51383ace2d227a6195ceb826e3d507824fc1` (baseline
`a51dbfc`). The new commit changes fixed-end Pike replay (`pikeFixedEndLoop` and the
`stopAtMatch` flag in `stepPikeThreads`), the corresponding call in `std/regex/search.tky`,
the regex README/ADR, and adds `std/regex/selected_spans_test.tky`. Compile budgets, class
normalization, prefilter, dense DFA, and lazy tables are unchanged from the already audited
base and were re-verified on this SHA. No compiler rebuild was used; all checks use the
existing `_build/bin/tky`.

**F-1 (capture recovery at a previous empty match) is fixed.** `pikeFixedEndLoop` now replays
with `stopAtMatch=false` until the selected end (`me`), then chooses the first accepting
thread at `me` (`std/regex/regex.tky:1129-1182`, `1578-1605`). This prevents an empty branch
at the previous match end from hiding a lower-priority path that reaches the selected end.
The two new regression tests cover:

- `(?:ab)+a|\s??|b` on `abab`: `findAll` and `capturesAll` full spans are `(0,3)`, `(3,4)`;
  `replaceAll` with `z`, `$0`, and `[$0]` gives `zz`, `abab`, and `[aba][b]`; the limited
  replacement returns `OutputLimitExceeded` at offset 3; a standalone `findFrom` at offset 3
  still prefers the empty match.
- `(?:ab)+a|\s??|(b)|(b)` keeps the first capturing path among paths reaching the selected end
  (`groups` = `[Some "b", None]` on the second span), including replacement templates `$1`/`$2`.

The previous fuzz representative pattern
`(🌙*((é)??([a-z]+\w*?[一-龥])(^?(?:a|b)\d??a)(?i:a)?){0,1}\B*((?:(?:a|b)\s[a-c]?|[a-z][a-c]?b?\d|^+\W?(?i)[a-z]+)+|$$+?月*)+?|^??|[^a])`
also shows the correction: on `a月` and `éa月b`, `9ef823b` returns all selected spans
(`(0,1),(1,4)` and `(0,3),(3,6),(6,7)`) in `findAll`/`capturesAll` and replacements, whereas
`9f9f513` retained only the first span in capture-dependent outputs.

**F-2 (malformed-byte replacement scalar) is resolved and documented.** The README now
states that each malformed byte consumes one byte as `U+FFFD` during a scan and that a literal
`U+FFFD` followed by `a` matches `C2 61` at offset 0, `C0 80 61` at offset 1, and
`F0 9F 8C 99 80 61` at offset 4; a nonnegative search start skips leading UTF-8 continuation
bytes, while a negative start begins at byte zero (`std/regex/README.md:38-42`). The ADR
records the corresponding fixed-end replacement-span rule
(`docs/adr/2026-12-22-regex-search-plans.md:43`). The new regression test
`a literal replacement scalar consumes one malformed byte before a` checks those offsets,
the rejection of valid `Āa`, initial continuation-byte alignment, negative-start behavior,
and the stream-filter result on malformed input.

### 8.2 Verification across the six required areas

1. **Compile-time resource bounds and DoS probes.** A 32-pattern compile probe on `9ef823b`
   observed no panic or non-termination. The largest successful timing was the 1,805-byte
   `clsstar800` class pattern at 1,294 ms; other successful probes included `a1000` (294 ms),
   `a{600}` (276 ms), `a{650}` (279 ms), `a{1000}` (280 ms), and `alt2x600` (290 ms).
   `a` repeated 65,536 times returned `InstructionLimitExceeded` at offset 65,536 in 49 ms;
   `a` repeated 65,537 times returned `CompileWorkLimitExceeded` at offset 0 in under 1 ms.
   `nested-expand`, `alt-1000`, `alt-3000`, and `alt-empty` returned instruction-limit errors
   in 0-11 ms. `depth64` compiled in 11 ms and `depth65` returned `DepthLimitExceeded` at
   offset 64 under 1 ms. A disjoint 4,096-range class compiled in 15 ms, while 4,097 ranges
   returned `ClassRangeLimitExceeded` at offset 0 in 13 ms. No limit overflow or unbounded
   work was observed.
2. **Prefilter, malformed UTF-8, and class boundaries.** The existing prefilter tests for
   alternative prefixes, internal required literals, nullable branches, folded classes, and
   malformed-byte versus valid-continuation distinctions pass on C11, Cranelift, and
   wasm-core. The 4,096/4,097 range boundary and 64/65 depth boundary are covered above and
   by the passing blackbox/whitebox suites. Differential checks on 6,763 malformed and
   Unicode cases found no undocumented mismatch against the documented semantics.
3. **Dense DFA forward/reverse capture selection.** The all-match scanner and selected-span
   extraction were re-exercised with the new fixed-end regression tests and the 6,763-case
   differential harness. `findAll`, `capturesAll`, `captures`, `find`, `replaceAll`,
   checked replacements, and stream equivalents agree on selected spans and priorities
   across 6,715 compilable cases; the two new tests enforce the previously failing empty
   branch and capture-priority cases.
4. **Lazy cache and 64-row boundary.** The lazy-table tests
   `bounded lazy rows handle hits and retire on a second overflow` and
   `one cache clear preserves the live subset through a successful match` pass in all three
   backends; no state-mutation or cache-retention issue was observed. The compile/run probes
   include bounded cache limits and the changed commit does not alter lazy-table code.
5. **Pathological-input linear scaling.** The full matrix of 6 patterns, 13 APIs, and 5
   input lengths was run on C11 (390 combinations; low-load rerun below). Times in
   milliseconds:

   | Pattern / operation    | n=1,000 | n=4,000 | n=8,000 | n=16,000 | n=64,000 |
   | ---------------------- | ------: | ------: | ------: | -------: | -------: |
   | `astarb` `findAll`     |      15 |      59 |     119 |      231 |      938 |
   | `astarb` `capturesAll` |      12 |      49 |      97 |      196 |      792 |
   | `a600` `findAll`       |     418 |   1,876 |   3,832 |    7,675 |   30,961 |
   | `a600` `replaceAll`    |     207 |     922 |   1,909 |    3,833 |   15,112 |
   | `a600` `capturesAll`   |     206 |     928 |   1,897 |    3,860 |   15,316 |
   | `dotstar` `findAll`    |      17 |      65 |     130 |      261 |    1,022 |
   | `dotlazy` `findAll`    |      17 |      65 |     130 |      254 |    1,017 |
   | multialt `findAll`     |     375 |   1,546 |   3,086 |    6,157 |   24,734 |
   | multialt `capturesAll` |     219 |     882 |   1,766 |    3,536 |   14,123 |
   | multialt `replaceAll`  |     186 |     774 |   1,540 |    3,077 |   12,433 |

   Labels are `astarb` = `a*b|a`, `a600` = `a{600}`, `dotstar` = `a.*z|a`,
   `dotlazy` = `a.*?z|a`, and `multialt` = the 20-way `a{1}z|...|a{20}z|a` alternation.
   Across all non-trivial matrix rows, doubling or quadrupling the input scales with the
   expected linear factor (the largest adjusted ratio was 1.13 at the shortest startup
   measurement). `(a+)+b` on `a` input contains a required `b` and rejects in one pass
   (0-1 ms at every size, not a pathological match). No superlinear suffix rescan appeared
   and the fixed-end replay remains linear in input length. As in Section 7, these are
   single-run C11-host measurements under shared machine conditions, not portable wall-clock
   guarantees.

6. **Backend parity, Wasm allocation safety, and API shareability.** The parity harness
   produced 390 non-DONE rows on C11 (`parity_c.bin`, exit 0), Cranelift (`parity_cr.bin`,
   exit 0), and wasm-core (21 release packages, exit 0): all three sets have identical keys
   and zero `v` differences. The combined wasm output contains exactly 390 rows and 21
   `DONE` markers; `tky run --target wasm-core --release` enforces
   `liveAllocations=0` at `compiler/cli_driver/build_exec.tky:3272-3273`, and all 21 packages
   passed. The C11 performance matrix agrees with the parity values (zero `v` differences).
   The `tky check std/regex` result is `OK: checked std/regex`; all 41 regex tests pass on C11,
   Cranelift, and wasm-core (41 PASS / 0 FAIL each). Sharing one immutable `Regex` value
   across two `@fiber.fork` closures that call `isMatch`, `findAll`, `captures`, and
   `replaceAll` passes `tky check`, confirming the public immutable API respects
   `TKY-TYPE-007` fiber-boundary shareability; no mutable capture state escapes a public
   signature.

### 8.3 Differential and property results

The public-API differential corpus contains 6,763 cases (6,715 compilable, 48 expected
compile errors) covering directed and random captures, empty matches, anchors, UTF-8 and
malformed bytes, `U+FFFD` literals, replacement limits, stream limits, and the previous fuzz
representative. Comparing `9ef823b` with `9f9f513`, 21 cases differ and every differing field
is capture-related: `capsAll` 21, `replaceAllTmpl` 21, `replaceAllLimitTmpl` 21,
`streamCaptures` 21, `streamMatchesLimits` 12, `streamReplaceAllLimitsTmpl` 12, `replaceAll0`
21, and `replaceAllLimit0` 21; all non-capture fields are identical. This matches the F-1
selected-end fix.

Against baseline `a51dbfc`, 51 cases differ. The 74 non-capture field differences (`isMatch`
22, `isMatchFrom` 30, `streamFilter` 22) occur only in patterns containing a literal
`U+FFFD` and match the F-2 documented replacement-scalar behavior. Remaining baseline
differences are capture fields explained by F-1/F-2 (including `capturesAll`, template
replacements, and stream replacement limits); no unexpected field difference was found.
Across all 6,715 compilable cases, structural invariants had zero violations:
`replaceAll "$0"` and limited `$0` reconstruct the input, static `z` replacements cover the
selected spans, `capturesAll` full spans equal `findAll`, `captures` full spans equal `find`,
stream APIs mirror the array APIs, and `streamFilter` agrees with `isMatch`/`isMatchFrom`.

### 8.4 Disposition

On `9ef823b103997cba3e6cbd0f18a3900c0e4c8309`, all six required verification areas pass.
The F-1 fixed-end capture defect and F-2 malformed-byte documentation/regression gap are
resolved. No new defects, panics, allocation leaks, backend divergences, or undocumented
differentials remain. Residual vulnerabilities or unresolved differences: 0.
