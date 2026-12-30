---
title: "Coming from MoonBit"
description: "Compare Tsukuyomi and MoonBit across package manifests, memory management, error handling, tests, and Wasm/LLVM targets."
section: "Guides"
sectionOrder: 3
group: "Migration"
groupOrder: 6
order: 2
slug: "guides/from-moonbit"
---

# Coming from MoonBit

MoonBit and Tsukuyomi share clean functional ML ergonomics, WebAssembly strength, and fast compilation. Here are the key differences when switching or sharing designs.

## Side-by-Side Comparison

| Area | MoonBit | Tsukuyomi (`tky`) |
| --- | --- | --- |
| Block syntax | Braces `{ ... }` | Offside rule (2-space indentation) |
| Manifests | `moon.mod.json` / `moon.pkg.json` | `tky.mod` / `tky.pkg` |
| Effects & DI | Checked errors (`raise`) | Typed errors (`! [E]`) + capabilities (`with { R }`) + `layer` / `Scope` |
| Default sequence | `Array` (mutable by default) | `Array` (immutable with COW `rc == 1` reuse) + `Mutable*` builders |
| Memory model | Reference counting / GC per target | Unified Perceus RC + `@fiber_local` static isolation |
| Native backend | C / LLVM backends | Single direct `hermetic-llvm 23.1.8` backend (no C compiler) |
| Wasm targets | `wasm`, `wasm-gc`, `js` | Explicit `wasm-jspi` (`effect@4.1.5`) and `wasm-cm` (WASI 0.2/WIT) |
| Verification | Unit / snapshot / quickcheck | Contracts (`requires`/`ensures` proofs), FSL 5 (`tky prove`), `std/oracle`, `--mutate`, ASan/TSan |
| `std/webext` | *(third-party / custom)* | First-party implemented (`std/webext`, `--target webext`) |

## Key Habit Adjustments

- **Immutable by default**: use `@array.set` (returns `Option (Array a)`) or `@mut.withLocalMut` for local scratch loops.
- **No redundant import aliases**: write `"std/json"` instead of `"std/json" as @json` (`TKY-LINT-016`).
- **Explicit target flags**: choose `wasm-jspi` or `wasm-cm`; `--target wasm` is rejected (`TKY-WASM-001`).

## Full Compatibility Matrix

See `docs/COMPATIBILITY.md` for the generated 515-item comparison matrix covering MoonBit, moonbitstack, and Effect TS concepts.

## Next Steps

- [CLI Reference](../reference/cli.md) — browse all 24 top-level `tky` commands.
- [Manifest Reference](../reference/manifest.md) — full `tky.mod` and `tky.pkg` specification.
