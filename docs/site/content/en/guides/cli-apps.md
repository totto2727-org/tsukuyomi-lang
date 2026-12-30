---
title: "Building CLI Tools"
description: "Build fast native CLI tools using std/cli, std/term, std/fs_walk, std/glob, and direct LLVM release compilation."
section: "Guides"
sectionOrder: 3
group: "Applications & CLI"
groupOrder: 1
order: 1
slug: "guides/cli-apps"
---

# Building CLI Tools

Tsukuyomi excels at fast, self-contained CLI binaries compiled directly to native code with `hermetic-llvm 23.1.8` — zero GC warmup, zero runtime dependency, and declarative argument parsing via `std/cli`.

## Core CLI Packages

| Package | Role |
| --- | --- |
| `std/cli` | Declarative flags, options, subcommands, help output, and `--schema` |
| `std/term` | TTY detection, ANSI styling, cursor control, and terminal width |
| `std/fs_walk` | Streaming directory traversal with ignore rules |
| `std/glob` | Safe path joining (`@glob.join`) and glob pattern matching |
| `std/config` | Layered environment + file configuration |
| `std/json` / `std/toml` / `std/yaml` | Structured output and config parsing |

## Minimal Entry Point

```tky
pub fn formatStatus : String -> Int -> String
pub fn formatStatus name count =
  name ++ ": " ++ @int.toString count ++ " files"

pub fn main () =
  let args = @env.args ()
  let target = @array.getOr args 0 "."
  @io.println (formatStatus target 0)
```

## Real-World Examples in the Repository

Explore five full-featured CLI tools under `projects/cli/`:

- `projects/cli/tawk` — field/record text processor
- `projects/cli/tdu` — disk usage analyzer
- `projects/cli/tfd` — fast file finder
- `projects/cli/tgrep` — pattern search tool
- `projects/cli/tjq` — JSON query and transform utility

## Building & Distributing

```sh
tky build --release .
tky build --release --triple x86_64-unknown-linux-gnu .
```

Pass `--no-lto` during iteration if you want faster link turnaround before cutting a final release binary.

## Next Steps

- [Scripting with `.tkyx`](tkyx-scripts.md) — run single-file automation scripts without creating a project directory.
- [CLI Reference](../reference/cli.md) — inspect every `tky` flag and global option.
