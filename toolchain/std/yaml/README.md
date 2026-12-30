# `std/yaml`

Pure YAML parser, emitter, and JSON conversion helpers with strict multi-document and anchor safety limits.

## Key API

- Parse & emit: `stringify`, `stringifyWith`, `stringifyDocument`, `stringifyAll`, `quotedScalar`, `formatScalar`
- JSON interop: `toJson` (raises `YamlError`), `toJsonLossy`, `fromJson`
