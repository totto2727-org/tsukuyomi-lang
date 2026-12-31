---
title: "VS Code Extensions (vscode)"
description: "Scaffold, build, and package VS Code extensions (.vsix) using tky new --vscode, std/vscode, and --target vscode (vscode-ext, vsix)."
section: "Guides"
sectionOrder: 3
group: "WebAssembly & Edge"
groupOrder: 2
order: 5
slug: "guides/vscode"
---

# VS Code Extensions (`vscode`)

`std/vscode` builds typed VS Code extensions compiled to WebAssembly (`wasm-jspi`) with Effect Layer dependency injection and deterministic `Scope` disposal mapped to VS Code `Disposable` handles.

## Scaffold a New Extension

```sh
tky new --vscode my_extension
cd my_extension
```

The scaffold includes `tky.mod`, `tky.pkg`, `main.tky`, `extension.mjs`, `package.json`, and a default 128x128 `icon.png`. You can build immediately without running `npm install`.

## Build a `.vsix` Package

```sh
tky app build --target vscode
```

Pass `-o dist/my_extension.vsix` to control the output path. This emits both the unpacked directory (`dist/my_extension/`) and the installable archive (`dist/my_extension.vsix`). The aliases `vscode-ext` and `vsix` work wherever `--target vscode` is accepted, including `tky check`.

The bundler patches the generated Wasm loader for CommonJS, bundles `extension.mjs` and its runtime dependencies via Rolldown while keeping `vscode` external, strips development fields from `extension/package.json`, and emits valid `[Content_Types].xml` and `extension.vsixmanifest` metadata.

## Install Locally

```sh
code --install-extension _build/packages/vscode.vsix
```

## Security Model

Extension launchers generated with `std/vscode` only accept absolute executable and `TKY_STD_DIR` overrides from machine-scoped user settings or environment variables. Workspace-local binaries are never executed automatically.

## Next Steps

- [Chrome Extensions (`webext`)](webext.md) — package Manifest V3 browser extensions.
- [Packaging, Hot Reload & Signing](app-packaging.md) — explore multi-target app packaging with `tky app`.
