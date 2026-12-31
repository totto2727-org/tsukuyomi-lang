---
title: "Packaging, Hot Reload & Signing"
description: "Package apps with tky app, use host-boundary hot reload (std/hot_reload, --emit-shared), and sign/verify artifacts with tky sign."
section: "Guides"
sectionOrder: 3
group: "UI & Multi-Target Apps"
groupOrder: 3
order: 3
slug: "guides/app-packaging"
---

# Packaging, Hot Reload & Signing

Once your app runs locally, `tky app`, `std/hot_reload`, and `tky sign` cover development loops, multi-target bundling, over-the-air updates, and cryptographic verification.

## Multi-Target App Workflow (`tky app`)

| Command | Purpose |
| --- | --- |
| `tky app targets` | Inspect configured app targets in the workspace |
| `tky app manifest` | Generate or inspect platform manifests (Web, MV3, Desktop, Mobile) |
| `tky app icons` | Generate resized icon assets from a master icon |
| `tky app dev` | Start the interactive development loop with hot reload |
| `tky app build` | Package release bundles for the chosen target (`web`, `webext`, `vscode`, desktop, mobile, `tui`, `headless`) |
| `tky app ota generate` / `verify` | Produce and verify over-the-air update bundles |

## Host-Boundary Hot Reload (`std/hot_reload`)

Tsukuyomi keeps hot reload explicit and type-checked across both Native and Web targets:

- **Web (`wasm-jspi`)**: live module swaps via the `/__tky_hmr` endpoint.
- **Native**: compile reloadable shared libraries with `tky build --emit-shared` (`.dylib` / `.so`) and swap them across `dlopen` boundaries via `std/hot_reload`.

## Cryptographic Signing (`tky sign`)

| Command | Purpose |
| --- | --- |
| `tky sign keygen` | Generate a signing key pair |
| `tky sign certify` | Issue certificates for signing keys |
| `tky sign artifact` | Sign binaries, Wasm bundles, or OTA archives |
| `tky sign verify` | Verify signatures and certificate chains |
| `tky sign revoke` | Publish revocation records |

## Next Steps

- [Foreign Function Interface Overview & `Slab`](ffi-overview.md) — call C, Rust, Go, Swift, Kotlin, and JS safely.
- [CLI Reference](../reference/cli.md) — full option reference for `tky app` and `tky sign`.
