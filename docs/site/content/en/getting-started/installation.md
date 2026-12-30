---
title: "Installation"
description: "Install Tsukuyomi (tky) with Nix Flakes, choose between tky, tky-cf, and tky-web packages, or wire overlays.tky into a project."
section: "Getting Started"
sectionOrder: 1
group: ""
groupOrder: 0
order: 1
slug: "getting-started/installation"
---

# Installation

In this guide you will install the Tsukuyomi toolchain (`tky` and `tkyx`) using Nix Flakes and pick the right package bundle for native, Cloudflare Workers, or web builds.

## Requirements

Tsukuyomi distributes reproducible, self-contained toolchains through [Nix Flakes](https://nixos.org/manual/nix/stable/command-ref/new-cli/nix3-flake.html). The flake intentionally omits a `default` package so you choose the exact capability bundle you need.

| Flake Output | Included Tools | Best For |
| --- | --- | --- |
| `#tky` | `tky`, `tkyx`, bundled LLVM toolchain, Wasm tools (`wasmtime`, `wasm-tools`, `wac-cli`), and FSL 5 verification tools (`fslc`, `fsl-testgen`) | CLI apps, native LLVM binaries, `wasm-cm`, formal verification |
| `#tky-cf` | Everything in `#tky` plus `cf`, `miniflare`, `workerd`, and `nodejs` | Cloudflare Workers Build Output v1 builds and local edge dev |
| `#tky-web` | Everything in `#tky` plus `rolldown`, `effect`, and `nodejs` | Browser apps, `wasm-jspi` JS/TS bundles, and Chrome extensions |

> [!NOTE]
> Native compilation uses the bundled LLVM toolchain directly with no system C compiler required.

## Install with `nix profile`

Install the core toolchain into your user profile:

```sh
nix profile install github:totto2727-org/tsukuyomi-lang#tky
tky --version
tkyx --help
```

To try `tky` without installing it permanently:

```sh
nix run github:totto2727-org/tsukuyomi-lang#tky -- --help
```

For Cloudflare Workers or browser builds, swap `#tky` for `#tky-cf` or `#tky-web`:

```sh
nix profile install github:totto2727-org/tsukuyomi-lang#tky-cf
# or
nix profile install github:totto2727-org/tsukuyomi-lang#tky-web
```

## Use `overlays.tky` in a Project Flake

Pin Tsukuyomi inside your project's `flake.nix` so every contributor and CI runner builds with the exact same compiler and LLVM version:

```nix
{
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    tsukuyomi.url = "github:totto2727-org/tsukuyomi-lang";
  };

  outputs = { nixpkgs, tsukuyomi, ... }:
    let
      system = "aarch64-darwin"; # or "x86_64-linux", "x86_64-darwin", "aarch64-linux"
      pkgs = import nixpkgs {
        inherit system;
        overlays = [ tsukuyomi.overlays.tky ];
      };
    in {
      devShells.${system}.default = pkgs.mkShell {
        packages = [ pkgs.tky pkgs.tky-web ];
      };
    };
}
```

## Verify Your Environment

Check shell completions and inspect the declarative CLI schema:

```sh
tky shell-completion zsh > "${fpath[1]}/_tky"
tky --schema | head -n 20
```

> [!TIP]
> Standalone non-Nix binary installers are not yet published. For Wasm-only bootstrapping seeds, see the companion `tsukuyomi-wasm` distribution at `https://tsukuyomi-wasm.totto2727.dev`.

## Common Pitfalls

- Use `github:totto2727-org/tsukuyomi-lang`, not `tsukuyomi`.
- Do not reference `#default`: the flake explicitly requires `#tky`, `#tky-cf`, or `#tky-web`.

## Next Steps

- [Quickstart](quickstart.md) — scaffold, run, check, and test your first project.
- [Editor & IDE Setup](editor-setup.md) — enable `tky lsp` and VS Code syntax highlighting.
