# `std/toml`

Pure TOML parser and serializer with typed `Value` AST and structured `TomlError` diagnostics.

## Key API

- Types: `Value`, `TomlErrorKind`, `TomlError`, `TomlErrorInfo`
- Parse: `parse` (returns `Result Value TomlError`), `parseOrRaise` (raises `TomlError`)
- Format: `stringifyValue`, `toErrorInfo`
