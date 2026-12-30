---
title: "Editor & IDE Setup"
description: "Configure VS Code, tky lsp, and the tky ide query subcommands for definitions, hover, inlay hints, and IR diffs."
section: "Getting Started"
sectionOrder: 1
group: ""
groupOrder: 0
order: 3
slug: "getting-started/editor-setup"
---

# Editor & IDE Setup

Tsukuyomi ships both a Language Server Protocol implementation (`tky lsp`) and scriptable code-intelligence commands (`tky ide`), plus a first-party VS Code extension under `projects/vscode/`.

## VS Code Extension

The extension registers `.tky`, `.tkyx`, `tky.mod`, and `tky.pkg` files, bundles a TextMate grammar (`syntaxes/tsukuyomi.tmLanguage.json`), and connects to `tky lsp` over stdio.

Install or build it from the repository checkout:

```sh
cd projects/vscode
npm install
npm run compile
```

Then configure the extension to point to your `tky` binary if it is not already on `PATH`.

## Running `tky lsp` in Any Editor

Any editor with LSP support (Neovim, Helix, Zed, Emacs) can start the language server directly:

```sh
tky lsp
```

The server provides live diagnostics, hover types (including `! [E]` errors and `with { R }` capabilities), go-to-definition, find-references, rename, document symbols, formatting, and inlay hints.

## Scriptable Code Intelligence (`tky ide`)

Agents, CI scripts, and terminal workflows can query the exact same index through `tky ide`:

| Subcommand | Purpose |
| --- | --- |
| `tky ide peek-def` | Jump to and print the definition of a symbol |
| `tky ide find-references` | List all references across the module |
| `tky ide hover` | Print inferred type, error set, and capabilities |
| `tky ide hints` | Inspect inlay hints for inferred types and effects |
| `tky ide outline` | Show package or file declaration structure |
| `tky ide doc` | Query inline documentation for a symbol |
| `tky ide rename` | Plan or apply safe workspace-wide renames |
| `tky ide workspace-symbols` | Search symbols across the module |
| `tky ide analyze` | Run targeted analysis diagnostics |
| `tky ide codelens` | List executable tests and proof lenses |
| `tky ide ir` / `ir-diff` | Inspect lowered IR or compare two optimization revisions |

Example:

```sh
tky ide hover main.tky:12:5
tky ide outline .
tky ide ir --release .
```

## Diagnostics Help (`tky explain`)

When `tky check` prints a diagnostic code such as `TKY-LINT-016` or `TKY-PROVE-001`, run `tky explain` to read the rule rationale and autofix guidance:

```sh
tky explain TKY-PROVE-001
tky explain TKY-LINT-016
```

## Next Steps

- [A 5-Minute Tour](tour.md) — learn core expressions, pattern matching, and effects.
- [Diagnostics & Attributes Reference](../reference/diagnostics.md) — look up diagnostic families and attributes.
