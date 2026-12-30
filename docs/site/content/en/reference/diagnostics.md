---
title: "Diagnostics & Attributes Reference"
description: "Look up TKY-* diagnostic families, key lint and proof codes, attributes such as @fiber_local, and how to query tky explain."
section: "Reference"
sectionOrder: 4
group: ""
groupOrder: 0
order: 4
slug: "reference/diagnostics"
---

# Diagnostics & Attributes Reference

Every diagnostic emitted by `tky check`, `tky build`, `tky test`, and `tky prove` carries a stable code you can inspect locally with `tky explain <code>`.

## Key Diagnostic Codes

| Code | Meaning |
| --- | --- |
| `TKY-TYPE-001` | Type mismatch or unknown record field on an untyped parameter |
| `TKY-TYPE-007` | `@fiber_local` value attempted to cross a fiber boundary |
| `TKY-EFF-002` | Missing capability (`with { R }`) in function signature |
| `TKY-EFF-004` | Multi-shot continuation resume attempted inside `handle` |
| `TKY-PROVE-001` | Unproven `where`, `requires`, `ensures`, or `@array.at` bounds obligation |
| `TKY-TODO-001` | `todo` expression remaining under `--release` |
| `TKY-WASM-001` | Ambiguous `--target wasm`; specify `wasm-jspi` or `wasm-cm` |
| `TKY-PKG-TARGET-002` | Package imported on a target excluded by `supported_targets` |
| `TKY-CHECK-006` | Attempted inline suppression of a non-suppressible safety rule |
| `TKY-LINT-007` | `no-nan-comparison`: direct IEEE-754 `NaN` comparison |
| `TKY-LINT-008` | `no-inexact-float-eq`: inexact floating-point equality comparison |
| `TKY-LINT-016` | `no-redundant-alias`: unnecessary `as @alias` matching the default segment |
| `TKY-LINT-021` | Redundant `"std/prelude"` entry inside `prelude { ... }` |

## Key Attributes & Markers

- **`@fiber_local`**: marks non-thread-shareable mutable containers (`MutableArray`, `MutableBuffer`, `MutableMap`, `MutableSet`). Cannot be suppressed inline.
- **`@fiber.blocking`**: offloads synchronous blocking work to the dedicated OS pool.
- **`comptime`**: marks staged compile-time expressions such as `comptime @quote.Expr t`.

## Running `tky explain`

```sh
tky explain TKY-PROVE-001
tky explain TKY-EFF-002
tky explain TKY-LINT-016
```

## Size Limits Enforced by `tky check`

Default lint rules keep packages maintainable and fast to compile:

- `max-file-lines`: 2,000 lines per `.tky` file
- `max-package-lines`: 10,000 lines per package directory

## Next Steps

- [Installation](../getting-started/installation.md) — revisit Nix package setup.
- [API Reference](/api/) — browse all generated standard library docs.
