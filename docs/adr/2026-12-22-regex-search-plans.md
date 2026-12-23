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

Callers compile patterns at runtime. They need byte offsets, ordered alternatives and greedy or lazy captures. The same implementation must run without native dependencies. Each search must use linear time for a fixed expression. A result that includes all matches can require repeated searches.

## Decision

Estimate expanded instructions, work and storage before emission. Keep the ordered Thompson machine for general patterns. Decode scalars at the cursor and retain byte offsets. Use a direct scan for exact literal programs. Skip the unanchored search loop when the first instruction requires the start of input.

For Boolean matching, compile the same ordered program into a dense byte DFA once at compile time within fixed byte-automaton, state and transition-table budgets. Expand scalar ranges and classes into UTF-8 byte paths and merge bytes whose transitions are identical into at most 256 equivalence classes. The runtime keeps only the compiled immutable tables and the input, with one table lookup per byte and no heap allocation or lock. Fall back to the scalar NFA when a pattern uses word boundaries, when the program exceeds a DFA budget, or when input bytes need scalar handling such as invalid UTF-8. Captures and all-match scans keep using the ordered Thompson machine.

<!-- prettier-ignore-start -->

| Option | Summary | Result | Rationale |
| --- | --- | --- | --- |
| [Go regexp execution](https://go.dev/src/regexp/exec.go) | Search for a required literal prefix before general execution. | Adapt | Exact literals can bypass thread queues. Only skip positions with a proof from the compiled program. |
| [Rust regex](https://docs.rs/regex/latest/regex/#iterating-over-matches) and [regex-automata PikeVM](https://docs.rs/regex-automata/latest/regex_automata/nfa/thompson/pikevm/struct.PikeVM.html) | Separate overall search from subgroup capture. A lazy DFA can locate a match before capture recovery. | Adapt | Keep separate Boolean and capture paths. Build a bounded immutable DFA at compile time for Boolean search and leave captures and all-match scans to the ordered VM. A runtime lazy cache would add a mutable memory policy and its own bounds. |
| [RE2 design](https://github.com/google/re2#readme) | Bound memory and preserve linear search with parallel alternatives. | Adopt principles | Charge the compiled program and capture slots together. Keep the portable VM and its ordered alternatives. |
| [MoonBit regular expressions](https://docs.moonbitlang.com/en/stable/language/fundamentals.html#regular-expressions) | First-match regex values and a separate longest-prefix lexer mode. | Keep first match | A lexer mode would change branch priority and restrict lazy quantifiers. |

<!-- prettier-ignore-end -->

## Consequences

- **Added:** The compiler selects a plan once and builds a bounded immutable DFA for Boolean matching when supported. Budget failures fall back to the linear NFA. Checked output and stream APIs report budget failures.
- **Existing impact:** Byte spans remain compatible. Dot and classes consume complete UTF-8 scalars. Boolean matching reads input bytes through classes and a flat transition table without per-scalar decoding, while captures keep scalar decoding.
- **Future constraints:** Every fast path must preserve the first match and scalar boundaries. DFA transitions must stay equivalent to the scalar predicates. Compare each plan on identical, precompiled workloads.
- **Costs and limitations:** A literal scan may compare the pattern at each candidate. Boolean DFA construction adds bounded compile time and table memory proportional to states times byte classes, capped at 512 states, 32768 transition cells and a 4096-instruction byte automaton. Patterns with word boundaries and invalid UTF-8 input use the scalar fallback. The search bound stays linear in input length for a fixed pattern. A single-search bound does not cover repeated searches with unbounded result counts. Storage cells model logical capacity rather than allocator bytes.

_This ADR was generated from the [write-adr skill](https://github.com/totto2727-org/agent/blob/main/plugins/totto2727-documentation/skills/write-adr/SKILL.md) and [ADR template](https://github.com/totto2727-org/agent/blob/main/plugins/totto2727-documentation/skills/write-adr/assets/template.md.jinja)._
