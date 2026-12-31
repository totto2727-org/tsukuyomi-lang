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

## Frontmatter & Git Dependencies

Add an optional `--- ... ---` frontmatter block immediately after the shebang line to declare local or Git dependencies, explicit imports, and link options:

```tkyx
#!/usr/bin/env tkyx
---
deps {
  "my/helper" = { path = "./helper" }
  "org/tool" = { git = "https://github.com/org/tool.git", branch = "main", subdir = "packages/tool" }
}
import {
  "my/helper"
  "org/tool"
}
---

pub fn main () =
  @io.println (@tool.run (@helper.label ()))
```

On the first run of a writable regular file containing an unpinned Git dependency, `tkyx` resolves the ref to an exact 40-character commit SHA, computes the Nix NAR `sha256-...` SRI digest, and atomically updates the entry inline (preserving line numbers and the executable bit):

```tkyx
  "org/tool" = { git = "https://github.com/org/tool.git", rev = "<40-char-sha>", subdir = "packages/tool", hash = "sha256-..." }
```

If fetched dependencies declare transitive `require` entries in `tky.mod`, `tkyx` emits a deterministic `lock { repos { ... } modules { ... } }` block inside the frontmatter (and removes it on `--update-lock` if no transitives remain). Local `path` dependencies and `std/*` imports are never pinned in the script. Once all remote dependencies are pinned and verified, `tkyx` performs zero writes to the script file and can run from read-only filesystems or `/nix/store`.

Cached Git repositories live under the shared module store (`$TKY_CACHE_DIR/modules/<hash>/`) and are NAR-verified on every fetch and cache hit.

### Lock & Execution Flags

Place `tkyx` flags before the script path:

- `--locked` (`TKY_LOCKED=1` / `TKYX_LOCKED=1`): fail if any remote or transitive dependency is unpinned, drifted, or corrupt; never mutate the script.
- `--frozen`: disallow lock writes and unpinned fetches (`--locked` + `--no-lock-write`).
- `--offline` (`TKY_OFFLINE=1`): disallow Git fetches and verify from local cache only.
- `--no-lock-write`: resolve and cache dependencies without modifying the script (useful for symlinks or read-only directories).
- `--lock`: resolve and write missing lock metadata without executing the script.
- `--check-lock`: verify lock completeness and hashes without writing or executing.
- `--update-lock`: re-resolve declared remote refs and rewrite pinned hashes and the `lock` block without executing.

`tky fmt` formats `.tkyx` script bodies while preserving shebangs and frontmatter verbatim.

## When to Graduate to a Package

Move from `.tkyx` to a `tky.mod` + `tky.pkg` project once you want:

- Multiple source files or co-located `*_test.tky` suites.
- Custom `target` / `native_libs` / `js_host` configuration.
- Library reuse across repositories.

## Next Steps

- [WebAssembly Overview & Target Selection](wasm-overview.md) — compile Tsukuyomi for browsers, WASI 0.2, and edge runtimes.
- [CLI Reference](../reference/cli.md) — explore every `tky` and `tkyx` command.
