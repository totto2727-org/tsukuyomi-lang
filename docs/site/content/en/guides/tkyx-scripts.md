---
title: "Scripting with .tkyx"
description: "Write typed single-file automation scripts executed directly with tkyx and #!/usr/bin/env tkyx."
section: "Guides"
sectionOrder: 3
group: "Applications & CLI"
groupOrder: 1
order: 2
slug: "guides/tkyx-scripts"
---

# Scripting with `.tkyx`

When a task needs strong types, safe path handling, and zero Python/shell quoting bugs — without creating a full `tky.mod` + `tky.pkg` project — use a `.tkyx` script executed by `tkyx`.

## Hello `.tkyx`

Create `greet.tkyx`:

```tkyx
#!/usr/bin/env tkyx

pub fn main () =
  let args = @env.args ()
  let name = @array.getOr args 0 "world"
  @io.println ("hello, " ++ name)
```

Make it executable and run it:

```sh
chmod +x greet.tkyx
./greet.tkyx tsukuyomi
# or:
tkyx greet.tkyx tsukuyomi
```

## Real-World Dogfooding in `tsukuyomi-lang`

Tsukuyomi uses `.tkyx` for its own developer automation:

- `dev.tkyx` — workspace build, test, lint, docs-build, and CI orchestrator (`scripts/dev.sh` wrapper).
- `docs/compatibility/gen_compatibility_docs.tkyx` — generates `docs/COMPATIBILITY.md` from typed metadata.

## When to Graduate to a Package

Move from `.tkyx` to a `tky.mod` + `tky.pkg` project once you want:

- Multiple source files or co-located `*_test.tky` suites.
- Custom `target` / `native_libs` / `js_host` configuration.
- Library reuse across repositories.

## Next Steps

- [WebAssembly Overview & Target Selection](wasm-overview.md) — compile Tsukuyomi for browsers, WASI 0.2, and edge runtimes.
- [CLI Reference](../reference/cli.md) — explore every `tky` and `tkyx` command.
