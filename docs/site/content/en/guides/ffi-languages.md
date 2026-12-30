---
title: "Native & JS/TS Language Bridges"
description: "Connect Tsukuyomi with C, Rust, Go, Swift, Kotlin, and TypeScript/JavaScript using native_libs, js_host, and built-in bridge errors."
section: "Guides"
sectionOrder: 3
group: "Systems & Interop"
groupOrder: 4
order: 2
slug: "guides/ffi-languages"
---

# Native & JS/TS Language Bridges

Tsukuyomi supports six first-party foreign language bridges across native and WebAssembly targets:

| Language | Error Type | Link / Integration Mechanism | Example |
| --- | --- | --- | --- |
| C | *(explicit error or wrapper)* | Prebuilt archive via `target native { native_libs [...] }` + `--emit-header` | `examples/advanced_demo` |
| Rust | *(explicit error or wrapper)* | `staticlib` crate linked via `native_libs` | `examples/advanced_demo/rust_helper` |
| Go | `GoError` | `tky lang go archive` + `std/go_bridge` | `toolchain/tests/foreign_go_demo` |
| Swift | `SwiftBridgeError` | macOS/iOS native bridge + `darwin_link_flags` | `examples/pokedex_app` |
| Kotlin | `KotlinBridgeError` | Android native bridge | `std/ui_mobile` hosts |
| TypeScript / JS | `TsEvalError` | `target wasm-jspi { js_host [...] }` + `--emit-js` | `examples/wasm_jspi_demo` |

## Go Archive Workflow

Compile a Go package into a linkable archive with the built-in helper:

```sh
tky lang go archive ./go_helper
```

## TypeScript / JavaScript Host Modules

For `wasm-jspi`, declare host imports cleanly in `tky.pkg`:

```tky.pkg
target wasm-jspi {
  js_host [
    { module = "env/clock", js = "clock_host.mjs" }
  ]
}
```

## Inspecting Generated LLVM IR

When tuning native ABI boundaries, emit LLVM IR directly without leaving the toolchain:

```sh
tky lang llvm emit .
tky build --emit-llvm --llvm-ir-format ll .
```

## Next Steps

- [Unit, Snapshot & Property-Based Testing](testing.md) — test pure logic and host bridges reliably.
- [Deterministic Oracles & Sanitizers](oracles-and-sanitizers.md) — verify native bridges under ASan/TSan.
