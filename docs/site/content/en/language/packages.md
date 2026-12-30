---
title: "Project Layout (tky.mod & tky.pkg)"
description: "Organize Tsukuyomi modules, packages, co-located tests, default_main, and explicit dependency manifests."
section: "Language Guide"
sectionOrder: 2
group: "Modules & Packages"
groupOrder: 3
order: 1
slug: "language/packages"
---

# Project Layout (`tky.mod` & `tky.pkg`)

Tsukuyomi keeps build configuration declarative and minimal using two manifest files: `tky.mod` at the module root and `tky.pkg` in each package directory.

## Module Root (`tky.mod`)

A module groups one or more packages under a unique name (the `std` namespace is reserved for the standard library):

```tky.mod
module "acme/billing"
version "0.1.0"
default_main "cmd/server"
```

When a module contains multiple executable packages (`is_main true`), `default_main` selects the entry point for `tky run .` and `tky build .`.

## Package Manifest (`tky.pkg`)

Each directory containing `.tky` source files is a package described by `tky.pkg`:

```tky.pkg
is_main true
import {
  "std/http"
  "std/json"
  "acme/billing/core"
}
test_import {
  "std/oracle"
  "std/pbt"
}
```

- `import` lists production dependencies compiled into `build` and `run`.
- `test_import` lists test-only dependencies completely excluded from production DAGs and cycle checks.

## File Conventions Within a Package

All `.tky` files in a package directory share one namespace (no intra-package imports required):

- `*.tky` — library or executable source files
- `*_wbtest.tky` — white-box tests with access to private helpers
- `*_test.tky` — black-box tests exercising the public package API
- `*_fsl_oracle_test.tky` / `*_fsl_adapter_test.tky` — generated FSL conformance tests
- `*.fsl` — co-located FSL 5 formal specification models
- `README.md` — package overview rendered directly in `/api/` by `tky doc`

## Multi-Package Workspaces

Use `tky work` (`init`, `use`, `sync`, `tree`, `metadata`) to link sibling modules inside a workspace without modifying published versions.

## Next Steps

- [Imports, `prelude` & `pub export`](imports-and-prelude.md) — understand aliasing rules and custom preludes.
- [Manifest Reference](../reference/manifest.md) — see every supported directive in `tky.mod` and `tky.pkg`.
