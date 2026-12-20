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
| `unkernel-rs` (crates.io) | https://crates.io/crates/unkernel-rs | `0.12.0` | SHA-256 `4b8ff2b3e84a4e64701d0613cbfaaa3054b401bd2dbcfe92d8a2beac692b7254` | Planned `crates/tky-unkernel-bridge` dependency |
| `moonbitlang/core` | https://github.com/moonbitlang/core | `main` (2026-12-20) | `8b563c62242c4355d387a5471dd5adb74ddabc2e` | Module/package model, collection & stdlib compatibility reference |
| `totto2727-org/oxlint-docs` | https://github.com/totto2727-org/oxlint-docs | `main` (2026-12-20) | `8a6a3e61bc55306d975ca5c793a9629c62a12fb5` | Alchemy + Effect Cloudflare Worker pattern for versioned `.wasm` distribution |
| `totto2727-org/infra` | https://github.com/totto2727-org/infra | `main` (2026-12-20) | `b9df75e518af3dd789dcf63f4064ddeca2828882` | GitHub & Cloudflare infrastructure conventions |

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

## Internal Tsukuyomi Bootstrap Anchors

| Tag | Exact Commit SHA | Role |
| --- | --- | --- |
| `stage0-rust-bootstrap` | `7e8522f9dcee45c4beb13265a7ed5d3b20a11cd3` | Frozen final Rust Stage 0 compiler before Stage 2 cutover |
| `stage2-selfhost-cutover` | `558b8b520f87bbbb11145e7ad5ac245514b079bb` | First 100% self-hosted `.tky` compiler on `main` (Stage 0 crates removed) |
