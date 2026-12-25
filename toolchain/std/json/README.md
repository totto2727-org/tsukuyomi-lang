# `std/json` (`@json`)

RFC 8259 JSON codec with UTF-8 surrogate-pair decoding, pretty printing,
insertion-order- and float-lexeme-preserving `JsonDoc`, and streaming NDJSON
framing via `@stream`.

## Co-located Proofs & Tests

- `std_json_utf8_ndjson.fsl` / `std_json_utf8_ndjson.testplan.json`: Formal
  FSL 5 specification for UTF-8 decoding, surrogate-pair handling, and NDJSON
  carry framing (synced via `tky prove`).
- `json_test.tky`, `json_security_test.tky`: Direct unit and security tests.
  `@oracle`/`@pbt` conformance replay lives in the enclosing non-cyclic package
  `std/oracle/json_conformance_test.tky` because `std/oracle` depends on
  `std/json`.
