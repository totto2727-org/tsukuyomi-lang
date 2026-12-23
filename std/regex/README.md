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

Character-class ranges are sorted and merged before compilation. Membership uses binary search in O(log R) time for R merged ranges. A class that still has more than 4096 disjoint ranges fails with ClassRangeLimitExceeded at the opening bracket. Duplicate ranges, overlapping ranges and adjacent single-character ranges merge into one interval.

For B pattern bytes, M instructions, S capture slots (two per group including group zero) and R stored ranges in the parsed tree, reserve 16B + M(8 + 3S) + 24R logical cells. This accounts for source, parse storage, code, visited generations, active lists, capture snapshots and immutable class ranges shared by instruction copies. This portable size metric excludes runtime object headers, allocator overhead, caller input and returned text. It is not a process memory limit.

A compile error reports a byte offset. Source budget failures use zero. A depth failure identifies the opening parenthesis. Plan failures use the end of the pattern. The existing throwing entry points raise the same RegexError.

## Output and stream limits

Use `replaceWithLimit re input template maxBytes` or `replaceAllWithLimit` to bound the entire UTF-8 result, including unchanged text and capture substitutions. The operation returns `OutputLimitExceeded` before the first write that would exceed the budget. The offset is the number of bytes already written. No partial string escapes.

The four `stream*WithLimits` adapters accept StreamLimits before the source stream. Each input string is one independent record. Limit each record to maxRecordBytes, maxMatches emitted matches or replacements, and maxOutputBytes for replacement text. Filter tests one Boolean per record. A record over budget fails with StreamLimitExceeded at the byte limit or the first excess match start. Replacement overflow retains OutputLimitExceeded. Stream errors distinguish UpstreamError from RegexFailure. A failed record emits nothing. Use stream.take separately to bound the total number of results.

The original String and generic stream APIs retain their signatures and have no caller-specified output limits. Use the checked APIs when a limit is required.

## Text and matching

A literal, dot, class or quantifier consumes Unicode scalar values. Dot excludes LF. Case folding, word boundaries and shorthand positive classes use ASCII rules. Match offsets remain half-open UTF-8 byte ranges. A search that starts inside a scalar advances to its end. An empty match advances one scalar. No normalization or grapheme segmentation occurs.

Each single search visits each program counter at most once per scalar boundary. With a fixed pattern, this gives linear search time.

`isMatch` and `isMatchFrom` use a dense byte DFA built once at compile time from the same program when it fits the DFA budget. Scalar ranges and classes compile to UTF-8 byte paths, and byte values with identical transitions share one of at most 256 equivalence classes. A runtime step reads one class and one flat transition-table entry per input byte without decoding UTF-8 or allocating. Programs with word boundaries, invalid or truncated UTF-8 input, and programs beyond the DFA budget fall back to the scalar NFA with identical results. Captures and all-match operations keep using the ordered Thompson machine.

`capturesAll`, `findAll`, `replaceAll` (including both checked variants and the stream adapters) and `split` use one forward scan instead of searching the remaining suffix again for every match. The scan keeps O(M) active threads for a pattern of M instructions, records one best end per start offset, and releases starts that a tentative leftmost match covers. Capture slots are recovered only for selected non-overlapping spans. With a fixed pattern, all-match time is linear in the input length plus output size, preserving leftmost-first alternation, anchors, the duplicate-empty-match skip, scalar advance after an empty match and aligned search starts over invalid UTF-8 bytes. `replace` and `replaceWithLimit` still perform one search. Auxiliary storage for the all-match scan is O(N + M) for an N-byte input, separate from the returned array or string.
