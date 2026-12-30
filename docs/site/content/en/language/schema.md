---
title: "Schema & deriving (Schema)"
description: "Derive JSON codecs, distinguish missing vs null fields with Option/Nullable/Nullish, collect validation errors, and emit TypeScript .d.ts types."
section: "Language Guide"
sectionOrder: 2
group: "Refinements & Metaprogramming"
groupOrder: 6
order: 2
slug: "language/schema"
---

# Schema & `deriving (Schema)`

`deriving (Schema)` generates type-safe encoders and decoders directly from your domain records, ADTs, and refinement types — with zero reflection and automatic `.d.ts` output under `--emit-js`.

## Deriving a Schema

Add `deriving (Schema)` to any record, enum, or refinement type (note: requires importing `std/schema`):

```tky
pub type PositiveInt = Int where self > 0 deriving (Schema)

pub(all) record PatchUser {
  id : PositiveInt,
  nickname : Option String,
  deletedAt : Nullable String,
  bio : Nullish String
} deriving (Schema)
```

## Four-Valued Missing vs `null` Semantics

JSON APIs often differentiate omitted keys from explicit `null` values. Tsukuyomi models all four combinations explicitly using types re-exported by `std/prelude`:

| Field Type | Missing Key | Explicit `null` | Present Value |
| --- | --- | --- | --- |
| `T` | Decode error | Decode error | `T` |
| `Option T` | `None` | Decode error (or absent) | `Some T` |
| `Nullable T` | Decode error | `Null` | `Value T` |
| `Nullish T` | `None` / absent | `Null` | `Present T` |

## Composing Schemas and Error Collection

Use `std/schema` helpers (`@schema.array`, `@schema.decodeAll`, etc.) to validate collections and report **all** validation errors in one pass instead of failing on the first field.

> [!WARNING]
> Always use `Array` and `@schema.array` — legacy linked-list types and list-schema helpers have been completely removed.

## Custom `impl @schema.Schema`

When mapping external formats (for example semantic versions or IP addresses from `std/semver` / `std/ip`), write a manual `impl @schema.Schema for MyType` rather than losing type safety to raw strings.

## Next Steps

- [Quoting (`Expr t`) & `comptime`](quoting-and-comptime.md) — shift validation and code structure to compile time.
- [`wasm-jspi` & Effect-TS Interop](../guides/wasm-jspi.md) — share derived `.d.ts` types with TypeScript.
