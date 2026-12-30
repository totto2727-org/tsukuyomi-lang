---
title: "Imports, prelude & pub export"
description: "Learn default import aliases, TKY-LINT-016 redundant-alias checks, std/prelude, custom prelude packages, and pub export."
section: "Language Guide"
sectionOrder: 2
group: "Modules & Packages"
groupOrder: 3
order: 2
slug: "language/imports-and-prelude"
---

# Imports, `prelude` & `pub export`

Tsukuyomi avoids hidden glob imports. Every external symbol is either explicitly qualified (`@alias.sym`) or re-exported cleanly through a `prelude` package.

## Default Aliases and `TKY-LINT-016`

When you import `"std/http"`, its default alias is the final path segment (`@http`). Only add `as @custom` when two imports collide on the same final segment:

```tky.pkg
import {
  "std/math/spatial"
  "std/math/stats"
  "acme/app/json" as @app_json
  "std/json"
}
```

Redundant aliases such as `"std/json" as @json` trigger `TKY-LINT-016` (`no-redundant-alias`), which `tky check --fix` removes automatically.

## The Default `std/prelude`

Every package implicitly receives `std/prelude`, which contains `pub export` declarations only:

- `Option`, `None`, `Some` (from `std/option`)
- `Result`, `Ok`, `Err` (from `std/result`)
- `Nullable`, `Null`, `Value` (from `std/nullable`)
- `Nullish`, `Present` (from `std/nullish`)

Listing `"std/prelude"` redundantly inside `prelude { ... }` triggers `TKY-LINT-021`.

## Re-Exporting with `pub export`

Tsukuyomi does not use `using` or `pub using`. Re-export selected symbols explicitly with `pub export @alias { ... }`:

```tky,ignore
pub export @option {
  Option,
  None,
  Some,
}
```

`tky doc` indexes `pub export` declarations under the **Re-exports** section of `/api/`.

## Custom `prelude` Packages

To define a domain-specific prelude:

1. Name the package ending in `prelude` (for example `acme/core/prelude`).
2. Only write `pub export @pkg { ... }` statements (zero direct `pub` definitions).
3. Omit `import` / `test_import` and `as @alias` on entries inside `prelude { ... }`.

```tky.pkg
prelude {
  "acme/core/prelude"
}
```

## Internal Packages (`std/internal/*`)

Packages nested under `internal/` are restricted to their owning module tree and cannot be imported by external consumers.

## Next Steps

- [Conditional Target Compilation](target-compilation.md) — split native and Wasm code cleanly in `tky.pkg`.
- [Manifest Reference](../reference/manifest.md) — full list of manifest rules and lint codes.
