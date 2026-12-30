---
title: "Conditional Target Compilation"
description: "Restrict packages with supported_targets, split files per backend with targets, and attach per-target native_libs, js_host, or wit_plug."
section: "Language Guide"
sectionOrder: 2
group: "Modules & Packages"
groupOrder: 3
order: 3
slug: "language/target-compilation"
---

# Conditional Target Compilation

Tsukuyomi compiles the same language across `native`, `wasm-jspi`, and `wasm-cm`. Rather than scattering preprocessor `#ifdef` directives inside source files, target selection lives cleanly in `tky.pkg`.

## Restricting Supported Targets (`supported_targets`)

By default every package declares support for `["native", "wasm-jspi", "wasm-cm"]`. Restrict a platform-specific package explicitly:

```tky.pkg
supported_targets ["native"]
```

Attempting to compile or import that package for an unsupported target fails immediately with `TKY-PKG-TARGET-002`.

## Per-File Backend Selection (`targets`)

Keep one shared public interface file and swap only the backend implementation files:

```tky.pkg
targets {
  "backend_native.tky" ["native"]
  "backend_wasm_jspi.tky" ["wasm-jspi"]
  "backend_wasm_cm.tky" ["wasm-cm"]
}
```

Files omitted from `targets` compile for all targets listed in `supported_targets`.

## Per-Target Dependencies and Host Hooks (`target <name>`)

Each target block can declare target-only imports, test imports, native libraries, linker flags, JS hosts (`wasm-jspi`), or WASI component plugs (`wasm-cm`):

```tky.pkg
target native {
  native_libs ["libsqlite3.a"]
  darwin_link_flags ["-framework", "Security"]
  linux_link_flags ["-lpthread"]
}
target wasm-jspi {
  js_host [
    { module = "env/host", js = "host_bridge.mjs" }
  ]
}
target wasm-cm {
  wit_plug [
    { wit = "plug.wit", component = "plug.wasm", manifest = "plug.toml" }
  ]
}
```

## Inspecting Target Differences

Use `tky info` to verify the resolved package graph and target-specific exports:

```sh
tky info --target native .
tky info --target wasm-jspi .
tky info --target wasm-cm .
```

> [!WARNING]
> Do not use `c_sources` in `tky.pkg`: the direct LLVM backend rejects `c_sources`. Precompile external C/Rust/Go code to an object/archive and link it through `native_libs`.

## Next Steps

- [WebAssembly Overview & Target Selection](../guides/wasm-overview.md) — choose between `wasm-jspi` and `wasm-cm`.
- [Foreign Function Interface & `Slab`](../guides/ffi-overview.md) — call native and JS host code safely.
