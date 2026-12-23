---
confirmed: false
scope: general
---

# ADR: Select a search plan for bounded regular expressions

- **Filed at:** 2026-12-22
- **Decision owner:** Tsukuyomi standard library maintainers
- **Origin:** Runtime pattern compilation and search in std/regex
- **Storage path:** docs/adr/2026-12-22-regex-search-plans.md

## Context

Callers compile patterns at runtime. They need byte offsets, ordered alternatives and greedy or lazy captures. The same implementation must run without native dependencies. Each search must use linear time for a fixed expression. A high-priority branch can scan an entire suffix before a shorter alternative wins. Repeating that search after each match would cost quadratic time.

## Decision

Estimate expanded instructions, work and storage before emission. Return a typed `RegexError` for invalid patterns and exceeded caller limits. Each optimization has a separate fixed ceiling. Exceeding one selects a less expensive plan.

### Eliminate impossible starts

Compile a 256-entry first-byte set and up to 16 alternative prefixes of at most 32 scalars each. A nullable or unknown branch disables prefix skipping. An unconditional sequence member can also supply a required internal literal. Check for its absence once per search. Checking every remaining suffix could take quadratic time.

Scan exact literals directly when byte equality preserves scalar equality. A literal U+FFFD can also match a malformed byte, so it needs the general path. All plans report half-open byte offsets. The scalar decoder consumes one byte on each error. For example, `�a` matches the last two bytes of `C0 80 61`. Preserve the original bytes in the result. A nonnegative start skips leading continuation bytes before decoding. Thus an initial `80` in `80 61` is skipped at offset zero, while the same byte encountered during a scan matches U+FFFD.

### Select the search engine

Expand scalar predicates into UTF-8 byte paths. Bytes with identical transitions share a class. Build immutable flat tables for at most 256 classes. A dense scan needs no locks or heap allocation.

For Boolean searches, retain the byte program if dense determinization exceeds its budget. Build missing rows in a search-local cache. On the first overflow, copy only the current subset to a fresh cache. On the second, abandon the cache and run the scalar NFA once. Word assertions, an oversized byte program and malformed paths also use the scalar engine.

Use a 64-bit frontier for up to 64 scalar instructions. Larger programs reuse two queues and stamp visited instructions with the byte position. Flat triples encode the opcode and operands. Four words per class cover values 0 through 255. Other values use the merged ranges. Mutable state stays inside `withLocalMut`.

### Select spans before captures

The forward closure visits split arms in priority order and stops at the first match. Keep higher-priority threads alive until they fail or improve the tentative end. For that end, the longest anchored reverse match gives the earliest start. Reverse the sequence, each UTF-8 path and the two absolute anchors. Stop at the candidate floor.

For iteration, commit only disjoint windows. If a tentative match needs speculative continuation past a scalar boundary, transfer the uncommitted window and suffix to the lockstep scanner once. Preserve the previous end and output count. This prevents repeated suffix scans for patterns such as `a.*z|a`. Skip duplicate empty matches and advance one scalar after an empty match.

A scalar first search needs only two whole-match offsets. Recover subgroup slots with an anchored PikeVM inside each selected span. Assertions still refer to the original input. During replay, ignore every accepting thread before the selected end and continue with lower-priority threads. At the selected end, take the first accepting thread in priority order. An open search still stops at the first accepting thread at each position.

This distinction matters when the scanner suppresses a duplicate empty match. For `(?:ab)+a|\s??|b` on `abab`, the second span is `[3, 4)`. The empty branch at offset 3 must not hide the final `b` during replay. All replacement paths use both spans, including checked and streaming replacements. A plain replacement that fits the output budget can skip capture recovery.

<!-- prettier-ignore-start -->

| Option | Summary | Result | Rationale |
| --- | --- | --- | --- |
| [Go regexp execution](https://go.dev/src/regexp/exec.go) | Search for a required literal prefix before general execution. | Adapt | Use mandatory literals and a conservative first-byte set to reject impossible starts. |
| [Rust regex](https://docs.rs/regex/latest/regex/#iterating-over-matches) and [regex-automata PikeVM](https://docs.rs/regex-automata/latest/regex_automata/nfa/thompson/pikevm/struct.PikeVM.html) | Separate overall search from subgroup capture. A lazy DFA can locate a match before capture recovery. | Adapt | Use ordered forward and anchored reverse tables for spans. Bound lazy rows per Boolean search and retire a cache that fills twice. |
| [RE2 design](https://github.com/google/re2#readme) | Bound memory and preserve linear search with parallel alternatives. | Adopt principles | Charge the compiled program and capture slots together. Keep the portable VM and its ordered alternatives. |
| [MoonBit regular expressions](https://docs.moonbitlang.com/en/stable/language/fundamentals.html#regular-expressions) | First-match regex values and a separate longest-prefix lexer mode. | Keep first match | A lexer mode would change branch priority and restrict lazy quantifiers. |

<!-- prettier-ignore-end -->

## Consequences

- **Added:** Each direction permits 4,096 byte instructions, 512 states, 32,768 transition cells and 2,000,000 work units. Lazy caches retire at 128 states or an 8,192-cell row budget per generation.
- **Existing impact:** Match order, scalar boundaries, checked output limits and stream error offsets stay the same. Compiled programs share only immutable tables.
- **Future constraints:** Compare optimized results with the scalar engines on malformed input, empty spans, overlapping alternatives and cache retirement. Regenerate the conformance plan with `fslc testplan std/regex/std_regex_linear_nfa.fsl --depth 4`.
- **Costs and limitations:** Two tables add compile time and storage. For fixed patterns, search time is linear in input plus output size. The fallback all-match scanner uses O(N + M) auxiliary cells for N input bytes and M instructions. The FSL model checks bounded phase transitions and work accounting. Differential tests check expression semantics.

_This ADR was generated from the [write-adr skill](https://github.com/totto2727-org/agent/blob/main/plugins/totto2727-documentation/skills/write-adr/SKILL.md) and [ADR template](https://github.com/totto2727-org/agent/blob/main/plugins/totto2727-documentation/skills/write-adr/assets/template.md.jinja)._
