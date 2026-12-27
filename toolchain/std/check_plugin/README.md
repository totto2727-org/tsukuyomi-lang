# `std/check_plugin` (`@check_plugin`)

Pure check-plugin ABI types, diagnostic builders, and canonical `TKAR` v1
`ast-arena` encoder/accessors matching
[`toolchain/wit/check-plugin.wit`](../../wit/check-plugin.wit).

## `TKAR` v1 Binary Format

All multi-byte integer fields are unsigned 32-bit little-endian (`u32` LE).

### Fixed 96-Byte Header

| Offset | Field | Value / Description |
| --- | --- | --- |
| `+0` | `magic` | ASCII `"TKAR"` (`0x54, 0x4B, 0x41, 0x52`) |
| `+4` | `version` | `1` |
| `+8` | `flags` | Bit 0 = `parse_ok` |
| `+12` | `decl_count` | Number of declarations |
| `+16` | `entry_table_off` | Byte offset to entry table (`96`) |
| `+20` | `entry_count` | Total string-table entries |
| `+24` | `str_pool_off` | Byte offset to UTF-8 string pool |
| `+28` | `str_pool_len` | Byte length of UTF-8 string pool |
| `+32`, `+36` | `fn_start`, `fn_count` | Function name entry slice |
| `+40`, `+44` | `type_start`, `type_count` | Type name entry slice |
| `+48`, `+52` | `record_start`, `record_count` | Record name entry slice |
| `+56`, `+60` | `error_start`, `error_count` | Error name entry slice |
| `+64`, `+68` | `cap_start`, `cap_count` | Capability name entry slice |
| `+72`, `+76` | `import_start`, `import_count` | Import path entry slice |
| `+80`, `+84` | `export_start`, `export_count` | Export name entry slice |
| `+88`, `+92` | `ast_nodes_off`, `ast_nodes_len` | Reserved (`0, 0`) for future AST node arena |

### Entry Table and String Pool

- Entry table: `entry_count` pairs of `(str_off: u32 LE, str_len: u32 LE)` (8 bytes each).
- String pool: contiguous UTF-8 bytes indexed relative to `str_pool_off`.
- Every accessor validates header bounds, magic, version, section slices, and
  entry spans in `O(1)` time and returns `false`, `0`, or `None` on invalid input.

## Writing a Check Plugin

Plugins import `std/check_plugin` and export a pure `check` function using the
diagnostic builders (`errorDiag`, `warning`, `info`, `textEdit`, `withFix`;
`error` is a language keyword so the error-severity helper is named `errorDiag`):

```tsukuyomi
pub fn check : @check_plugin.CheckInput -> Array @check_plugin.Diagnostic
pub fn check input =
  if @check_plugin.parseOk input && @check_plugin.importCount input > 0 then
    match @check_plugin.importAt input 0 with
      | Some pkg ->
        let diag = @check_plugin.warning 1 1 1 1 "PLG-001" ("imports " ++ pkg)
        [@check_plugin.withFix diag (@check_plugin.textEdit 1 1 1 1 "")]
      | None -> []
  else
    []
```

## Verification

- `check_plugin_test.tky`: tests `TKAR` v1 roundtrip, lazy `O(1)` accessors,
  adversarial bounds safety, diagnostic builders, and closed parity against
  [`toolchain/wit/check-plugin.wit`](../../wit/check-plugin.wit).
