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

<!-- prettier-ignore-start -->

| Option | Summary | Result | Rationale |
| --- | --- | --- | --- |
| [Go regexp execution](https://go.dev/src/regexp/exec.go) | Search for a required literal prefix before general execution. | Adapt | Exact literals can bypass thread queues. Only skip positions with a proof from the compiled program. |
| [Rust regex](https://docs.rs/regex/latest/regex/#iterating-over-matches) and [regex-automata PikeVM](https://docs.rs/regex-automata/latest/regex_automata/nfa/thompson/pikevm/struct.PikeVM.html) | Separate overall search from subgroup capture. A lazy DFA can locate a match before capture recovery. | Adapt | Keep separate Boolean and capture paths. A DFA cache adds a second memory policy. Repeated searches need separate bounds. |
| [RE2 design](https://github.com/google/re2#readme) | Bound memory and preserve linear search with parallel alternatives. | Adopt principles | Charge the compiled program and capture slots together. Keep the portable VM and its ordered alternatives. |
| [MoonBit regular expressions](https://docs.moonbitlang.com/en/stable/language/fundamentals.html#regular-expressions) | First-match regex values and a separate longest-prefix lexer mode. | Keep first match | A lexer mode would change branch priority and restrict lazy quantifiers. |

<!-- prettier-ignore-end -->

## Consequences

- **Added:** The compiler selects a plan once. Checked output and stream APIs report budget failures.
- **Existing impact:** Byte spans remain compatible. Dot and classes now consume complete UTF-8 scalars.
- **Future constraints:** Every fast path must preserve the first match and scalar boundaries. Compare each plan on identical, precompiled workloads.
- **Costs and limitations:** A literal scan may compare the pattern at each candidate. The bound is linear in input length for a fixed pattern. A single-search bound does not cover repeated searches with unbounded result counts. Storage cells model logical capacity rather than allocator bytes.

_This ADR was generated from the [write-adr skill](https://github.com/totto2727-org/agent/blob/main/plugins/totto2727-documentation/skills/write-adr/SKILL.md) and [ADR template](https://github.com/totto2727-org/agent/blob/main/plugins/totto2727-documentation/skills/write-adr/assets/template.md.jinja)._
