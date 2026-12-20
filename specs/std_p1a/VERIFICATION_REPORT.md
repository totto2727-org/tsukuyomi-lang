# `std/` Priority 1 Shard A Formal Verification Report

## Scope

Pure `.tky` standard library packages implemented strictly inside the 7 allowed directories with zero `foreign` declarations, zero `allow(`, and zero shell heredocs (`<<`):

- `std/encoding/` (`@encoding`): RFC 4648 Base64 (standard & URL-safe, padded & unpadded), Hex (lower/upper), strict UTF-8 (RFC 3629).
- `std/url/` (`@url`): RFC 3986 / Go `net/url` parity URL parsing, formatting, normalization, dot-segment removal, relative resolution, `joinPath`, percent/path/query escaping, ordered multi-value `QueryParams`.
- `std/regex/` (`@regex`): Linear-time `O(N * M)` Thompson NFA / PikeVM regex engine (zero backtracking, ReDoS-immune `< 50ms` on `(a+)+b`, `(a|aa)+b`, `(a*)*b` against 64 `'a'`s + `'c'`).
- `std/csv/` (`@csv`): RFC 4180 CSV parser/writer, custom delimiters, quoted fields with embedded commas/CR/LF and `""` escapes, header-keyed `Map String String` records, typed `@schema` decode helpers.
- `std/toml/` (`@toml`): TOML v1.0 parser/serializer (`[section.sub]`, `[[array_of_tables]]`, dotted keys, inline tables, arrays, basic/literal/multiline strings with Unicode escapes, dec/hex/oct/bin/`_` ints, floats/`inf`/`nan`, booleans, ISO-8601 datetimes, `#` comments, duplicate-key & inline-mutation rejection), `toJsonValue`/`fromJsonValue`, `@schema` decode/encode.
- `specs/std_p1a/`: 4 FSL 5 specifications + `*.testplan.json` conformance plans (all `< 500 KB`).
- `examples/std_p1a_formal_proof/`: `where` refinements, linear-arithmetic `requires`/`ensures` contracts, 4 `flow` state machines, derived `Schema` records, and full conformance replay suite.

## Effect-ization Compliance (`msg_259ec499e697`)

1. **Structured Schema-derived domain errors + `! [DomainError]` rows**: Every package defines a `deriving (Schema)` error-kind ADT, a typed `pub error` carrying structured fields, a `deriving (Schema)` `*ErrorInfo` record with `toErrorInfo`, and pure `*OrRaise` Effect-row entrypoints alongside `Result` APIs (`EncodingError`/`EncodingErrorKind`, `UrlError`/`UrlErrorKind`, `RegexError`/`RegexErrorKind`, `CsvError`/`CsvErrorKind`, `TomlError`/`TomlErrorKind`).
2. **Pure Sans-IO cores (`! [E] with {}`)**: Zero external dependencies, zero globals, zero option-arg test mocks, zero native C/Rust resources.
3. **Chunk-boundary-safe `@stream.Stream` pipe adapters**:
   - `@encoding`: `streamBase64Encode*`, `streamBase64Decode*`, `streamHexEncode`, `streamHexDecode`, `streamUtf8Decode` (splits across 3/4-byte codepoints), `streamUtf8Encode`.
   - `@url`: `streamParse`, `streamResolveRelative`.
   - `@regex`: `streamMatches`, `streamCaptures`, `streamFilter`, `streamReplaceAll`.
   - `@csv`: `streamRows*` (tracks quote parity and split CRLF across chunks), `streamRecords*`, `streamDecodeRows*`, `streamStringify*`.
   - `@toml`: `streamParse`, `streamDecode`.
4. **C codegen compatibility**: Zero nested constructor patterns (`| Some (Ctor x)` / `| Ok (a, b)`) across all 7 directories to avoid `_nxt` redefinition in emitted C11.

## FSL 5 Model Checking (`fslc` 5.3.0 / Z3 4.16.0.0)

| Spec | `fslc check` | `explicit` (`--deadlock error --vacuity error`) | `induction` | States | Depth / Closure | User / Total Invariants | `trans` | `reachable` | Testplan (`--depth 4`) |
| --- | --- | --- | --- | ---: | --- | --- | ---: | ---: | --- |
| `specs/std_p1a/std_encoding_roundtrip.fsl` | `ok` (0 warnings) | `proved` (0 counterexamples) | `proved` | 15 | 8 / 2 | 5 / 9 | 1 | 4 | 172 cases, 211,165 bytes |
| `specs/std_p1a/std_url_normalization.fsl` | `ok` (0 warnings) | `proved` (0 counterexamples) | `proved` | 17 | 8 / 6 | 3 / 6 | 2 | 3 | 74 cases, 107,327 bytes |
| `specs/std_p1a/std_regex_linear_nfa.fsl` | `ok` (0 warnings) | `proved` (0 counterexamples) | `proved` | 28 | 8 / 5 | 5 / 10 | 2 | 2 | 80 cases, 137,104 bytes |
| `specs/std_p1a/std_csv_toml_parser.fsl` | `ok` (0 warnings) | `proved` (0 counterexamples) | `proved` | 26 | 8 / 5 | 4 / 8 | 2 | 5 | 223 cases, 418,910 bytes |

Total conformance testplan cases replayed directly against `@encoding`, `@url`, `@regex`, `@csv`, and `@toml`: **549/549**.

## Verification Commands & Results

| Command | Exit | Result |
| --- | ---: | --- |
| `fslc check` (all 4 specs in `specs/std_p1a/`) | 0 | 4/4 `ok`, 0 warnings |
| `fslc verify --engine explicit --deadlock error --vacuity error` (all 4 specs) | 0 | 4/4 `proved`, 0 counterexamples, 0 deadlocks, 0 vacuous actions |
| `fslc verify --engine induction` (all 4 specs) | 0 | 4/4 `proved` (unbounded inductive proof) |
| `./_build/bin/tky check .` | 0 | `OK: checked .` |
| `./_build/bin/tky prove examples/std_p1a_formal_proof` | 0 | `OK: proved 29 contract obligation(s) and 4 flow(s) in examples/std_p1a_formal_proof` |
| `./_build/bin/tky test examples/std_p1a_formal_proof` | 0 | 205/205 PASS (0 failures, 0 Perceus leaks), including all 549 FSL conformance cases, derived `@schema` decoding, and streamed derived `@schema` decoding |
| `./_build/bin/tky test .` | 0 | 274/274 PASS (0 failures, 0 Perceus leaks) |
| Static audit (`allow(`, `<<`, `foreign ` with `--exclude-dir=_build`) | 0 | `NONE` across all 7 directories |
