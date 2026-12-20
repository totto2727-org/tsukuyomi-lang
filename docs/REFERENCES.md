# External References & Exact Commit Hashes

Recorded on `2026-12-20`.

**Policy**: Whenever an external repository, runtime, or specification is referenced in Tsukuyomi (compiler, stdlib, runtime bridges, documentation, or benchmarks), record its exact 40-character Git commit SHA (and package version / checksum where applicable) in this file.

## External Repositories

| Repository | URL | Ref / Version | Exact Commit SHA / Checksum | Where Referenced |
| --- | --- | --- | --- | --- |
| `expo/ibex` | https://github.com/expo/ibex | embedded snapshot | `df84f720a958faaaaff78c425be40b92bf6266e7` | `crates/tky-ibex-bridge` (`foreign ts` VM, zero-copy Slab, CapSec) |
| `Effect-TS/effect` | https://github.com/Effect-TS/effect | tag `effect@4.1.5` | `e3aca1f1484e623cee09b7f3fa18d6ff5d66c0e8` | Wasm JSPI wrapper (`effect@4.1.5`), Effect/Layer/Scope/Stream/SQL/AI stdlib design |
| `Effect-TS/effect` | https://github.com/Effect-TS/effect | `main` (2026-12-20) | `53597b351b6677a2a6e8f7b84cfebd960aaafe11` | Reference check at design time |
| `Effect-TS/effect-smol` | https://github.com/Effect-TS/effect-smol | `main` (2026-12-20) | `3a1128c7684e04d34d9f541f77adaac38a513056` | Reference check at design time |
| `totto2727-org/e2e` (Caseyard) | https://github.com/totto2727-org/e2e | PR #31 (`unkernel-rs` + `.ukram`) | `6a7f908dd70b9214aa0484724062c8ceec60d06b` | `std/caseyard`, `std/caseyard_unkernel`, `std/expect`, guest driver design |
| `totto2727-org/e2e` (Caseyard) | https://github.com/totto2727-org/e2e | `main` (2026-12-20) | `43e2846302be924c31c66237eb4c5edd909308fc` | Baseline reference check at design time |
| `totto2727-org/unkernel-nixos` | https://github.com/totto2727-org/unkernel-nixos | tag `v0.2.1` | `a42037596628c8487d413bf12d46b7b68cbb2034` | Default `nixos-kw-init-slim` EROFS guest image for Caseyard backend |
| `totto2727-org/unkernel-nixos` | https://github.com/totto2727-org/unkernel-nixos | `main` (2026-12-20) | `9eb1031eaa63d7d0f6f1a941aa6dd38fe99af7f6` | Reference check at design time |
| `unkernel-rs` (crates.io) | https://crates.io/crates/unkernel-rs | `0.12.0` | SHA-256 `4b8ff2b3e84a4e64701d0613cbfaaa3054b401bd2dbcfe92d8a2beac692b7254` | `crates/tky-unkernel-bridge` dependency |
| `moonbitlang/core` | https://github.com/moonbitlang/core | `main` (2026-12-20) | `8b563c62242c4355d387a5471dd5adb74ddabc2e` | Module/package model, collection & stdlib compatibility reference |
| `totto2727-org/oxlint-docs` | https://github.com/totto2727-org/oxlint-docs | `main` (2026-12-20) | `8a6a3e61bc55306d975ca5c793a9629c62a12fb5` | Alchemy + Effect Cloudflare Worker pattern for versioned `.wasm` distribution; `docs-site/` Effront-style documentation UI reference |
| `totto2727-org/effront` | https://github.com/totto2727-org/effront | `HEAD` (2026-12-20) | `fec89709dfbe1aac21803a7e081381e6bdc9d7f4` | `docs-site/` Effront-style documentation UI, sidebar/TOC layout & zero-FOUC dark mode reference |
| `totto2727-org/infra` | https://github.com/totto2727-org/infra | `main` (2026-12-20) | `b9df75e518af3dd789dcf63f4064ddeca2828882` | GitHub & Cloudflare infrastructure conventions |
| `longbridge/nsh` | https://github.com/longbridge/nsh | tag `v0.6.0` | `554163758e30d2f62f814096a6327937dcb4fe49` | `std/ui*`, `compiler/ui_plan`, `compiler/app_cli` fine-grained Signal & multi-target CLI design |
| `longbridge/nsh` | https://github.com/longbridge/nsh | `HEAD` (2026-12-20) | `5948d15538d68fde0154471c023848eef473e0c3` | Reference check at design time |
| `totto2727-org/moonbit-nsh` | https://github.com/totto2727-org/moonbit-nsh | `HEAD` (2026-12-20) | `e464c953b5906737f2f5737c8cd66e02ec4eea0c` | MoonBit NSH Signal & native host architecture reference |
| `totto2727-org/effect-ui-plugins` | https://github.com/totto2727-org/effect-ui-plugins | `HEAD` (2026-12-20) | `18f58497b65a3fac86f0245be4af1559ca8a954d` | Effect UI `Model/Msg/init/update/view` × NSH Signal integration reference |
| `expo/exact` | https://github.com/expo/exact | `HEAD` (2026-12-20) | `318e91c83c92a653d2049b53cd9274f67922bf85` | Native Swift/Kotlin/TS capability-safe zero-copy bridge architecture reference |
| `NixOS/nixpkgs` | https://github.com/NixOS/nixpkgs | `flake.lock` (2026-12-20) | `048a61b1bf7f1d58f3103da0f7f4b2da8e5c261c` | Nix toolchain pinning (`ghc 9.10.3`, reproducible benchmark & musl builds) |
| `WebAssembly/binaryen` | https://github.com/WebAssembly/binaryen | tag `version_129` | `d0e2be9edd0052e487dde1d8d85d10f1338af584` | Wasm `--release` optimizer `wasm-opt -O3` via Nix `binaryen 129` |
| `WebAssembly/binaryen` | https://github.com/WebAssembly/binaryen | `HEAD` (2026-12-20) | `a416df179a054e361d64f930a41969a4ce5a9f35` | Reference check at design time |
| `DioxusLabs/taffy` | https://github.com/DioxusLabs/taffy | tag `v0.15.1` | `0064bd54cbe38bf1d8bcd6ec6ab0704d45fb048a` (crates.io SHA-256 `31f7bd2d97198df05186f93a3a3c306845f40e8b3c22bf9279cdd7e5cf5fea7d`) | `crates/tky-ui-layout-bridge` Flexbox/Grid layout engine |
| `DioxusLabs/taffy` | https://github.com/DioxusLabs/taffy | `HEAD` (2026-12-20) | `c74da34971bf2dceb597dedb937e7dbbf83a96dc` | Reference check at design time |
| `WebAssembly/component-model` | https://github.com/WebAssembly/component-model | `HEAD` (2026-12-20) | `6dc9ecfe6ff795c9a14a167d441ac3559c8c3d72` | `--target wasm-cm` Canonical ABI & Component binary specification |
| `bytecodealliance/wasm-tools` | https://github.com/bytecodealliance/wasm-tools | tag `v1.249.0` | `efeee7cafa5a3dcdddb5aab27bc0c05f279929ed` | Component `.wasm` & `.wit` validation (`wasm-tools 1.249.0` via Nix) |
| `bytecodealliance/wasm-tools` | https://github.com/bytecodealliance/wasm-tools | `HEAD` (2026-12-20) | `c42b6f1e79b4aa64cc5fa570d4bcaba3139a5f2c` | Reference check at design time |
| `bytecodealliance/wasmtime` | https://github.com/bytecodealliance/wasmtime | tag `v45.0.2` | `a7c209dfb4fd584c65b532f82d98a19031cd49ec` | Component Model execution verification (`wasmtime 45.0.2` via Nix) |
| `bytecodealliance/wasmtime` | https://github.com/bytecodealliance/wasmtime | `HEAD` (2026-12-20) | `150776ea0b44aca413f97aa259968c9c7da83649` | Reference check at design time |
| `totto2727-org/admiral` | https://github.com/totto2727-org/admiral | `HEAD` (2026-12-20) | `ffbecd2e41b01b7779c05cfa1d9851f3e99b0092` | `std/cli` (`@cli`) declarative options, 4-stage `argv > env > config > default`, field-level interactive `Editor`, `renderSchema`, and `.gitignore`-aware target-file discovery |
| `fsl-lang/fsl` | https://gitlab.com/fsl-lang/fsl | tag `v5.3.0` | `0e4b7e05891c2e52ac446f5a9052fba927e01227` | FSL 5 formal specification & explicit/induction verification (`tky prove`, `specs/**/*.fsl`) |
| `ymm-oss/fsl-testgen` | https://github.com/ymm-oss/fsl-testgen | `0.1.0-unstable-2026-11-24` | `f800c5547d21e4a2d534e2ea3013bb56978b9fdf` | Protocol 1 conformance test generator (`tools/fsl_testgen_target_tky`, `compiler/fsl_target`) |
| `totto2727-org/fsl-testgen-target-tanstack-oracles` | https://github.com/totto2727-org/fsl-testgen-target-tanstack-oracles | `HEAD` (2026-12-20) | `4918e9760104f7d1f64c7c78e5a6b1f27196a11` | Protocol 1 Oracle/MBT target plugin reference for `fsl-testgen` + `std/oracle` |
| `anomalyco/tear` | https://github.com/anomalyco/tear | `HEAD` (2026-12-20) | `943babb17c85230fad141a27c7b2ba7de0822684` | `std/oracle` virtual clock, deterministic fiber interleaving race explorer & schedule shrinking |
| `totto2727-org/ael` | https://github.com/totto2727-org/ael | `0.2.0-unstable-2026-12-15` | `10cfab29b5205755a65902305bdf5f796fd5d5ac` | Architecture & formal verification linkage (`ael check` / `.ael/`) |

## Local Toolchains Observed at Reference Time

| Tool | Version / Revision |
| --- | --- |
| `moon` | `0.1.20261012` (`748b63c`, 2026-10-12) |
| `moonc` | `v0.10.15+943464bfa` (`943464bfa`, 2026-10-12) |
| `moonrun` | `0.1.20261012` (`748b63c`, 2026-10-12) |
| `rustc` | `1.97.1` (`8bab26f4f`, 2026-07-14) |
| `node` | `v26.15.1` |
| `bun` | `1.5.0` |
| `clang` | `Apple clang version 21.0.0 (clang-2100.1.1.101)` |
| `nix` | `Determinate Nix 3.16.0` (`2.33.3`) |
| `ghc` | `9.10.3` (`nixpkgs` `048a61b1bf7f1d58f3103da0f7f4b2da8e5c261c`) |
| `swiftc` | `Apple Swift version 6.3.3 (swiftlang-6.3.3.1.3 clang-2100.1.1.101)`, `swift-driver 1.148.6` (`arm64-apple-macosx28.0`) |
| `java` (JNI) | `Zulu 21.0.13.1` (`build 21.0.13.1+2-LTS`) |
| `kotlinc-jvm` | `2.5.0` |
| `wasm-opt` | `Binaryen version 129` (`nixpkgs` `048a61b1bf7f1d58f3103da0f7f4b2da8e5c261c`) |
| `wasm-tools` | `1.249.0` (`nixpkgs` `048a61b1bf7f1d58f3103da0f7f4b2da8e5c261c`) |
| `wasmtime` | `45.0.2` (`nixpkgs` `048a61b1bf7f1d58f3103da0f7f4b2da8e5c261c`) |
| `fslc` | `5.3.0` (`0e4b7e05891c2e52ac446f5a9052fba927e01227`) |
| `fsl-testgen` | `0.1.0-unstable-2026-11-24` (`f800c5547d21e4a2d534e2ea3013bb56978b9fdf`) |
| `ael` | `0.2.0-unstable-2026-12-15` (`10cfab29b5205755a65902305bdf5f796fd5d5ac`) |

## Internal Tsukuyomi Bootstrap Anchors

| Tag | Exact Commit SHA | Role |
| --- | --- | --- |
| `stage0-rust-bootstrap` | `7e8522f9dcee45c4beb13265a7ed5d3b20a11cd3` | Frozen final Rust Stage 0 compiler before Stage 2 cutover |
| `stage2-selfhost-cutover` | `558b8b520f87bbbb11145e7ad5ac245514b079bb` | First 100% self-hosted `.tky` compiler on `main` (Stage 0 crates removed) |
