---
title: "Quickstart"
description: "Create your first Tsukuyomi app with tky new, inspect the generated layout, and run check, fmt, test, and release builds."
section: "Getting Started"
sectionOrder: 1
group: ""
groupOrder: 0
order: 2
slug: "getting-started/quickstart"
---

# Quickstart

In this tutorial you will create a new Tsukuyomi application, inspect its manifest files, run type checks and tests, and produce an optimized LLVM native binary.

## 1. Scaffold a Project

Use `tky new` with one of the project templates (`--app`, `--lib`, `--ui`, or `--webext`):

```sh
tky new --app hello_tky
cd hello_tky
```

This creates a clean minimal layout:

- `tky.mod` — module identity and workspace-level settings
- `tky.pkg` — package flags (`is_main true`) and explicit dependencies
- `main.tky` — entry point containing `pub fn main`
- `main_test.tky` — co-located unit tests (excluded from production builds)

## 2. Inspect the Manifests

A minimal `tky.mod` declares the module name:

```tky.mod
module "example/hello_tky"
version "0.1.0"
```

And `tky.pkg` marks the package as an executable entry point:

```tky.pkg
is_main true
```

Standard prelude types (`Option`, `Result`, `Nullable`, `Nullish`) and builtin package aliases (`@io`, `@str`, `@int`, `@array`, `@map`, `@set`, `@test`) are available without listing redundant imports.

## 3. Write and Run `main.tky`

Replace `main.tky` with a small program that uses typed errors and pipeline syntax:

```tky
pub error ParsePortError { raw : String }

pub fn parsePort : String -> Int ! [ParsePortError]
pub fn parsePort raw =
  match @str.parseInt raw with
    | Some n ->
      if n > 0 && n <= 65535 then n
      else raise (ParsePortError { raw = raw })
    | None -> raise (ParsePortError { raw = raw })

pub fn main () =
  let port =
    parsePort "8080"
      |> catch
        | ParsePortError { raw = _ } -> 3000
  @io.println ("Listening on :" ++ @int.toString port)
```

Run it directly:

```sh
tky run .
```

## 4. Check, Format, and Test

`tky check` unifies formatting checks, type checking, effect checking, static contract proving, built-in lint rules (`TKY-LINT-*`), and `check_plugins` in one pass:

```sh
tky check .
tky check --fix .
tky test .
```

## 5. Build a Release Binary

For production binaries, add `--release` to enable LLVM release optimizations (LTO) and mandatory static proof checking for `where`/`requires`/`ensures` contracts:

```sh
tky build --release .
tky build --release --no-lto .
```

Build artifacts land under `_build/` by default (configurable via `--target-dir`).

## Common Pitfalls

- Do not add `import { "std/option" as @option }` in `tky.pkg`; redundant aliases trigger `TKY-LINT-016` and `std/prelude` already exports `Option` and `Result`.
- `tky run` passes arguments to your program after `--`, for example `tky run . -- --port 8080`.
- `todo` expressions warn in dev builds and become a hard error (`TKY-TODO-001`) under `--release`.

## Next Steps

- [Editor & IDE Setup](editor-setup.md) — configure `tky lsp` and VS Code.
- [A 5-Minute Tour](tour.md) — walk through Tsukuyomi's core syntax and typed effects.
