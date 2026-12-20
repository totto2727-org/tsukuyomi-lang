[package]
name = "tsukuyomi"
edition = "v0.13.3"
version = "0.1.0"

[dependencies]
ael = { path = ".gen/ael" }
packs = { path = ".gen/packs" }

[ael]
ignore = [
  "cmd/**",
  "compiler/**",
  "crates/tky-cranelift-bridge/**",
  "crates/tky-ibex-bridge/**",
  "crates/tky-wasmtime-bridge/**",
  "docs-site/**",
  "editors/**",
  "examples/**",
  "scripts/**",
  "std/**",
  "tools/**",
  "vite.config.ts",
]
