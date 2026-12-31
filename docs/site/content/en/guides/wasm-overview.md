---
title: "WebAssembly Overview & Target Selection"
description: "Choose between Tsukuyomi's two explicit WebAssembly targets: wasm-jspi (JS/Effect-TS/Web/Workers) and wasm-cm (WASI 0.2 Component Model)."
section: "Guides"
sectionOrder: 3
group: "WebAssembly & Edge"
groupOrder: 2
order: 1
slug: "guides/wasm-overview"
---

# WebAssembly Overview & Target Selection

Tsukuyomi supports **two explicit WebAssembly targets**. Passing ambiguous `--target wasm` is rejected with `TKY-WASM-001` so host ABI and async semantics are always explicit.

## Comparing Targets

| Target | ABI & Host | Generated Artifacts | Typical Use Cases |
| --- | --- | --- | --- |
| `wasm-jspi` | JavaScript Promise Integration + Effect TS | `.wasm`, `.mjs`, `.d.ts` (`--emit-js`) | Browsers, Node.js, `--target web`, `--target webext`, `--target vscode`, Cloudflare Workers |
| `wasm-cm` | WASI 0.2 Component Model | Component `.wasm`, `.wit` (`--emit-wit`), `wac` plugs | `wasmtime`, portable polyglot plugins, sandboxed server workloads |

## `link` Options in `tky.pkg`

Configure artifact emission per target cleanly inside `tky.pkg`:

```tky.pkg
link {
  wasm-jspi {
    emit_js true
  }
  wasm-cm {
    emit_wit true
  }
}
```

> [!TIP]
> Pass `--release` to emit optimized WebAssembly directly via LLVM.

## Alias Targets for Web & Chrome Extensions

- `--target web` compiles `wasm-jspi` bundled with Effect TS via Rolldown.
- `--target webext` (alias `chrome-ext`) packages Chrome Manifest V3 extensions.
- `--target vscode` (aliases `vscode-ext`, `vsix`) packages VS Code extensions as `.vsix`.

## Next Steps

- [`wasm-jspi` & Effect-TS Interop](wasm-jspi.md) — ship typed `.mjs` / `.d.ts` bindings to JS/TS.
- [`wasm-cm` (WASI 0.2, WIT & `wac`)](wasm-cm.md) — build composable WASI components.
- [Chrome Extensions (`webext`)](webext.md) — target Manifest V3 cleanly.
- [VS Code Extensions (`vscode`)](vscode.md) — build installable `.vsix` packages offline.
