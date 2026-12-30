---
title: "Manifest Reference (tky.mod & tky.pkg)"
description: "Reference every directive accepted in tky.mod and tky.pkg, including imports, prelude, targets, link options, snapshots, and run_store."
section: "Reference"
sectionOrder: 4
group: ""
groupOrder: 0
order: 2
slug: "reference/manifest"
---

# Manifest Reference (`tky.mod` & `tky.pkg`)

## `tky.mod` Directives

| Directive | Example | Description |
| --- | --- | --- |
| `module` | `module "acme/app"` | Required unique module name (`std` is reserved) |
| `version` | `version "0.1.0"` | Module semantic version string |
| `default_main` | `default_main "cmd/app"` | Default package selected when multiple `is_main true` packages exist |
| `check_plugins` | `check_plugins [...]` | Core Wasm lint plugins executed by `tky check` |

## `tky.pkg` Directives

| Directive | Description |
| --- | --- |
| `is_main true\|false` | Marks package as an executable entry point |
| `import { ... }` | Production dependencies (`"pkg/path"` or `"pkg/path" as @alias` only to resolve collisions) |
| `test_import { ... }` | Test-only dependencies excluded from production DAGs |
| `prelude { ... }` | Custom prelude packages (path must end in `prelude`, `pub export` only, no `as @alias`) |
| `supported_targets [...]` | Restrict package targets (default `["native", "wasm-jspi", "wasm-cm"]`) |
| `targets { "<file>" [...] }` | Restrict individual source files to selected targets |
| `target native\|wasm-jspi\|wasm-cm { ... }` | Target-specific `import`, `test_import`, `native_libs`, `darwin_link_flags`, `linux_link_flags`, `js_host`, `wit_plug` |
| `link { <target> { ... } }` | Artifact options: `emit_header`, `emit_js`, `emit_wit` |
| `snapshots { ... }` | Snapshot storage configuration (`store`, `dir`, `repo`, `branch`, `prefix`) |
| `run_store { ... }` | Benchmark RunStore configuration (`backend`, `compare_mode`) |

## Removed Directives

- `c_sources` — rejected by the direct LLVM backend; link prebuilt archives via `native_libs`.
- `binaryen` / `wasm-opt` manifest option — removed; optimize directly with `--release`.

## Complete Example

```tky.pkg
is_main false
supported_targets ["native", "wasm-jspi", "wasm-cm"]
import {
  "std/json"
  "std/schema"
}
test_import {
  "std/oracle"
}
link {
  wasm-jspi {
    emit_js true
  }
  wasm-cm {
    emit_wit true
  }
}
```

## Next Steps

- [Standard Library Directory](stdlib.md) — browse all 123 importable `std/` packages.
- [Diagnostics & Attributes Reference](diagnostics.md) — check manifest lint codes (`TKY-LINT-016`, `TKY-LINT-021`, `TKY-PKG-TARGET-002`).
