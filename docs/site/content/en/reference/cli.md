---
title: "CLI Reference"
description: "Complete reference for all 24 top-level tky commands, global flags, and the tkyx script runner."
section: "Reference"
sectionOrder: 4
group: ""
groupOrder: 0
order: 1
slug: "reference/cli"
---

# CLI Reference

Tsukuyomi v0.3.0 exposes **24 top-level `tky` commands** (inspectable programmatically with `tky --schema`) plus the standalone `tkyx` script runner.

## Global Options

| Flag | Description |
| --- | --- |
| `-C`, `--directory <dir>` | Change working directory before executing |
| `--target-dir <dir>` | Build output directory relative to project root (default `_build`) |
| `--output-json`, `--json` | Emit structured JSON output |
| `-q`, `--quiet` | Suppress non-essential output |
| `-v`, `--verbose` | Enable verbose diagnostic output |
| `--dry-run` | Plan actions without mutating files or running external commands |
| `-j`, `--jobs <n>` | Parallel job count (`0` = auto) |
| `--deny-warn` | Treat warnings as errors |
| `--frozen` | Disallow lockfile and dependency mutations |
| `--schema` | Print the declarative CLI JSON schema and exit |

## Core Development (10 Commands)

| Command | Summary & Key Flags |
| --- | --- |
| `tky new` | Scaffold a new project (`--app`, `--lib`, `--ui`, `--webext`, `--vscode`, `--force`) |
| `tky init` | Initialize manifests in an existing directory (`--app`, `--lib`, `--ui`, `--webext`, `--vscode`, `--force`) |
| `tky build` | Compile Native/Wasm artifacts (`--target`, `--triple`, `--release`, `--no-lto`, `--no-cache`, `--emit-header`, `--emit-js`, `--emit-wit`, `--emit-go`, `--emit-shared`, `--emit-llvm`, `--llvm-ir-format ll\|bc`, `--emit-bindings`, `--emit-link-args`, `--out-dir`, `--sanitize address\|thread`, `--build-stats`, `--timings`, `-o`) |
| `tky run` | Build and run (`--target`, `--invoke`, `--release`, `--no-lto`, `--sanitize`, `--timings`, `-- <args>`) |
| `tky check` | Unified fmt, typecheck, effect/proof check, lint, and plugins (`--fix`, `--target`, `--no-fmt`, `--no-lint`, `--no-plugins`, `--timings`) |
| `tky fmt` | Format `.tky` and `.tkyx` source files (`--check`) |
| `tky test` | Unit, snapshot, PBT, constraint synthesis, benchmark, mutation, sanitizer runner (`--e2e`, `--all`, `--bench`, `-k`/`--filter`, `--timeout-ms`, `--mutate`, `--max-mutants`, `--fail-fast`, `--enable-coverage`, `--gen`, `--no-sync`, `--check-sync`, `--pbt-runs`, `-u`/`--update-snapshots`, `--snapshot-upload`, `--record`, `--save-local`, `--save-remote`, `--prev`, `--compare-mode significant\|strict`, `--strict`, `--sanitize address\|thread`, `--report-md`) |
| `tky compare` | Statistical benchmark comparison against saved baselines |
| `tky prove` | Verify `*.fsl` formal models and contracts (`--no-sync`, `--check-sync`, `--init-fsl`) |
| `tky clean` | Clean build and cache directories (`--global-cache`, `--plugin-cache`, `--all`, `--prune`, `--max-size-mb`, `--max-age-days`) |

## Code Intelligence, Docs & Completion (7 Commands)

| Command | Summary & Subcommands |
| --- | --- |
| `tky lsp` | Start the stdio Language Server Protocol server |
| `tky ide` | `peek-def`, `find-references`, `hints`, `hover`, `rename`, `outline`, `doc`, `workspace-symbols`, `analyze`, `codelens`, `gen-symbols`, `ir`, `ir-diff` |
| `tky info` | Print `.tkyi` interface metadata and target differences |
| `tky explain` | Print rationale and fixes for `TKY-*` diagnostic codes and attributes |
| `tky coverage` | `analyze`, `report`, `clean` |
| `tky doc` | `build`, `dev` — generate API docs, `.tkyi`, search index, and inline FSL `<svg>` diagrams |
| `tky shell-completion` | Generate completions for `bash`, `zsh`, `fish`, `pwsh`, `elvish` |

## Domain Namespaces (7 Commands)

| Command | Subcommands |
| --- | --- |
| `tky fsl` | `init`, `sync`, `test sync` |
| `tky work` | `init`, `use`, `sync`, `tree`, `metadata` |
| `tky platform` | `cf build`, `cf dev`, `cf resources` |
| `tky db` | `schema inspect\|diff\|apply`, `migrate diff\|lint\|apply\|status` |
| `tky lang` | `llvm emit`, `go archive` |
| `tky app` | `build`, `dev`, `manifest`, `targets`, `icons`, `ota generate\|verify` |
| `tky sign` | `keygen`, `certify`, `artifact`, `verify`, `revoke` |

## Standalone Script Runner

- **`tkyx`**: executes single-file `.tkyx` scripts directly (`#!/usr/bin/env tkyx`). Supports `--no-cache`, `--build-stats`, `--release`, `--target <native|wasm-jspi>`, `--locked`, `--frozen`, `--offline`, `--no-lock-write`, `--lock`, `--check-lock`, and `--update-lock` before the target script path.

## Next Steps

- [Manifest Reference](manifest.md) — every `tky.mod` and `tky.pkg` directive.
- [Standard Library Directory](stdlib.md) — browse the importable `std/` packages by category.
