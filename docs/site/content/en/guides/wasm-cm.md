---
title: "wasm-cm (WASI 0.2, WIT & wac)"
description: "Compile Tsukuyomi into WASI 0.2 WebAssembly Components, emit WIT interfaces, compose plugins with wac, and invoke via wasmtime."
section: "Guides"
sectionOrder: 3
group: "WebAssembly & Edge"
groupOrder: 2
order: 3
slug: "guides/wasm-cm"
---

# `wasm-cm` (WASI 0.2, WIT & `wac`)

Use `wasm-cm` when targeting standardized WASI 0.2 hosts, sandboxed multi-tenant runners, or polyglot component composition powered by WIT and `wac`.

## Building and Emitting WIT

```sh
tky build --target wasm-cm --emit-wit --release .
```

The `#tky` flake package bundles `wasm-tools`, `wac-cli`, and `wasmtime` so no external installs are needed.

## Running Exported Functions with `wasmtime`

```sh
tky run --target wasm-cm --invoke 'greet("tsukuyomi")' .
```

## Composing External Component Plugs (`wit_plug`)

Declare upstream components inside `tky.pkg`:

```tky.pkg
target wasm-cm {
  wit_plug [
    { wit = "plug.wit", component = "plug.wasm", manifest = "plug.toml" }
  ]
}
```

At build time `tky` validates the WIT interface contract and composes the plug via `wac`.

## Examples in the Repository

- `examples/wasm_cm_demo/minimal_pure_app` — pure compute component
- `examples/wasm_cm_demo/core_sync_app` — synchronous WASI component
- `examples/wasm_cm_demo/async_jspi_app` — async component interoperability

## Next Steps

- [Chrome Extensions (`webext`)](webext.md) — build Manifest V3 extensions with `std/webext`.
- [Cloudflare Workers](cloudflare-workers.md) — run and deploy Wasm apps on `workerd`.
