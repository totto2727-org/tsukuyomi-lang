# Regular expressions

Use `compile` or `compileIgnoreCase` for the default limits. Use `compileWithLimits pattern limits` or `compileIgnoreCaseWithLimits pattern limits` for smaller budgets. Each field is inclusive. Values above the defaults use the default ceiling. Negative values count as zero.

| CompileLimits field | Default | Unit | RegexError kind |
| --- | ---: | --- | --- |
| maxInstructions | 4096 | VM instructions including six search and capture instructions | InstructionLimitExceeded |
| maxWork | 65536 | Pattern bytes plus expanded AST visits and instructions | CompileWorkLimitExceeded |
| maxCells | 1048576 | Logical storage cells for the pattern and VM | MemoryLimitExceeded |
| maxDepth | 64 | Open groups, including noncapturing and scoped flags | DepthLimitExceeded |

| Character-class limit | Value | Unit | RegexError kind |
| --- | ---: | --- | --- |
| merged ranges per class | 4096 | Sorted, disjoint ranges after adjacent and duplicate merging | ClassRangeLimitExceeded |

The parser charges the source before it reads the pattern. A planning pass counts copies before the compiler emits code. Empty nodes consume work even when they emit no instructions. The existing quantifier bound is 1000.

Character-class ranges are sorted and merged before compilation. The scalar Boolean engine uses a 256-bit set for values below 256. Other class checks use binary search in O(log R) time for R merged ranges. A class that still has more than 4096 disjoint ranges fails with ClassRangeLimitExceeded at the opening bracket. Duplicate ranges, overlapping ranges and adjacent single-character ranges merge into one interval.

For B pattern bytes, M instructions, S capture slots (two per group including group zero) and R stored ranges in the parsed tree, reserve 16B + M(8 + 3S) + 24R logical cells. This accounts for source, parse storage, code, visited generations, active lists, capture snapshots and immutable class ranges shared by instruction copies. This portable size metric excludes runtime object headers, allocator overhead, caller input and returned text. It is not a process memory limit.

A compile error reports a byte offset. Source budget failures use zero. A depth failure identifies the opening parenthesis. Plan failures use the end of the pattern. The existing throwing entry points raise the same RegexError.

## Output and stream limits

Use `replaceWithLimit re input template maxBytes` or `replaceAllWithLimit` to bound the entire UTF-8 result, including unchanged text and capture substitutions. The operation returns `OutputLimitExceeded` before the first write that would exceed the budget. The offset is the number of bytes already written. No partial string escapes.

`replaceAll`, `replaceAllWithLimit` and the stream replacements use every span from `findAll`. A template can refer to the entire span with `$0`. For example, the pattern `(?:ab)+a|\s??|b` selects `[0, 3)` and `[3, 4)` in `abab`. The template `z` produces `zz`, `$0` produces `abab`, and `[$0]` produces `[aba][b]`.

The four `stream*WithLimits` adapters accept StreamLimits before the source stream. Each input string is one independent record. Limit each record to maxRecordBytes, maxMatches emitted matches or replacements, and maxOutputBytes for replacement text. Filter tests one Boolean per record. A record over budget fails with StreamLimitExceeded at the byte limit or the first excess match start. Replacement overflow retains OutputLimitExceeded. Stream errors distinguish UpstreamError from RegexFailure. A failed record emits nothing. Use stream.take separately to bound the total number of results.

The original String and generic stream APIs retain their signatures and have no caller-specified output limits. Use the checked APIs when a limit is required.

## Text and matching

A literal, dot, class or quantifier consumes Unicode scalar values. Dot excludes LF. Case folding, word boundaries and shorthand positive classes use ASCII rules. Match offsets remain half-open UTF-8 byte ranges. A search that starts inside a scalar advances to its end. An empty match advances one scalar. No normalization or grapheme segmentation occurs.

A mandatory prefix or first-byte set can rule out starts before the search. A required internal literal can reject the input in one pass. Nullable alternatives disable prefix skipping. During a scan, each malformed byte decodes to U+FFFD and consumes one byte. A literal `�a` therefore matches bytes `C2 61` at offset 0, `C0 80 61` at offset 1 and `F0 9F 8C 99 80 61` at offset 4. The match text retains the original bytes.

A nonnegative search start skips consecutive UTF-8 continuation bytes, including stray ones. Thus `isMatch` skips the leading `80` in `80 61`. A search from an earlier scalar in `78 80 61` reaches that byte and matches `�a` at offset 1. A negative start passed to `isMatchFrom` or `findFrom` starts directly at byte zero.

`isMatch` and `isMatchFrom` use immutable byte transitions when the compiled table fits. If determinization exceeds its budget, a local lazy DFA builds rows on demand. It clears once and then falls back to the scalar NFA on the next overflow. Word boundaries and invalid byte paths also use the scalar engine.

`find` selects the end in priority order and searches backward for the earliest compatible start. `captures` and `capturesAll` recover groups only inside each selected span. An earlier empty match cannot replace a selected nonempty span. Among paths that reach the selected end, the first in pattern priority wins. `findAll`, `capturesAll`, `split` and `replaceAll` consume disjoint windows. If a higher-priority path needs more lookahead, the scalar scanner finishes the remaining window and suffix once.

For a fixed expression, search time is linear in input length plus output size. The fallback all-match scan needs O(N + M) auxiliary cells for N input bytes and M instructions. The [search plan decision](https://github.com/totto2727-org/tsukuyomi-lang/blob/main/docs/adr/2026-12-22-regex-search-plans.md) lists the separate optimization budgets. Flat scalar instructions use three cells per instruction and four more per class. Caller limits still apply to the logical VM estimate above.
