[package]
name = "tsukuyomi"
edition = "v0.13.3"
version = "0.1.0"

[dependencies]
ael = { path = ".gen/ael" }
packs = { path = ".gen/packs" }

[ael]
ignore = [
  "crates/tky-cli/**",
  "crates/tky-codegen-c/**",
  "crates/tky-codegen-cranelift/**",
  "crates/tky-codegen-wasm/**",
  "crates/tky-cranelift-bridge/**",
  "crates/tky-ibex-bridge/**",
  "crates/tky-lsp/**",
  "crates/tky-mir/**",
  "crates/tky-pkg/**",
  "crates/tky-prove/**",
  "crates/tky-syntax/**",
  "crates/tky-types/**",
  "examples/**",
  "selfhost/**",
  "selfhost_ext/**",
  "std/**",
]
