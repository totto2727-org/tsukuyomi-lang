[package]
name = "tsukuyomi"
edition = "v0.13.3"
version = "0.1.0"

[dependencies]
ael = { path = ".gen/ael" }
packs = { path = ".gen/packs" }

[ael]
ignore = [
  "docs/site/**",
  "projects/**",
  "examples/**",
  "scripts/**",
  "toolchain/scripts/**",
  "toolchain/tests/**",
  "docs/compatibility/gen_compatibility_docs.tkyx",
  ".oxfmtrc.json",
  ".oxlintrc.json",
]
