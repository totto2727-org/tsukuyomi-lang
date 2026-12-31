# `std/json` (`@json`)

RFC 8259 JSON codec with UTF-8 surrogate-pair decoding, unordered fast default
serialization (`stringify`, `stringifyPretty`, `stringifyPretty2`), explicit
deterministic canonical serialization (`stringifyCanonical`,
`stringifyPrettyCanonical`, `stringifyPretty2Canonical`), order-independent
`JsonValue` `PartialEq`/`Eq`, insertion-order- and float-lexeme-preserving
`Doc`, streaming NDJSON framing via `@stream`, RFC 6901 JSON Pointer
(`pointer.tky`), typed object-property path traversal with 3-state
`optional`/`nullable`/`nullish` presence (`lens.tky`), non-destructive atomic
`JsonBuilder` (`builder.tky`), and aggregate check-only `validate`
(`validate.tky`).

## Custom Codecs Without Import Cycles

`std/schema` imports `std/json`, so `std/json` does not import `std/schema`.
Custom `@schema.Schema` codecs plug into typed lenses via `codecFromSchemaPath`
(passing `@schema.decodeErrorParts` on failure and `schema.encodeJson` for
encoding) or via `codec` / `codecWithPath` / `customFn`.

## Co-located Proofs & Tests

- `std_json_utf8_ndjson.fsl` / `std_json_utf8_ndjson.testplan.json`: Formal
  FSL 5 specification for UTF-8 decoding, surrogate-pair handling, and NDJSON
  carry framing (synced via `tky prove`).
- `json_test.tky`, `json_security_test.tky`, `lens_test.tky`: Direct unit,
  security, and lens/presence/builder/validate tests. `@oracle`/`@pbt`
  conformance replay lives in the enclosing non-cyclic package
  `std/oracle/json_conformance_test.tky` because `std/oracle` depends on
  `std/json`.
