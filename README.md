# Tsukuyomi

Tsukuyomi (`tky`) is a self-hosted functional programming language with typed effects and capabilities (`A ! E with R`), zero `unsafe` blocks, Perceus reference counting, stackless M:N fibers, refinement types with FSL 5 verification, direct LLVM IR 23 compilation, WebAssembly targets, and zero-VDOM multi-target UI.

- **Documentation**: [https://tsukuyomi.totto2727.dev](https://tsukuyomi.totto2727.dev) (English `/` and Japanese `/ja/`)
- **API Reference**: [https://tsukuyomi.totto2727.dev/api/](https://tsukuyomi.totto2727.dev/api/)

```tky
pub error BalanceError { reason : String }

pub capability Ledger {
  record : Int -> Unit ! Never
}

pub fn charge : Int -> Int -> Int ! [BalanceError] with { Ledger }
pub fn charge balance amount =
  if amount > balance then raise (BalanceError { reason = "insufficient" })
  else
    let _ = Ledger.record amount
    balance - amount
```

## Usage

Install the core toolchain with Nix Flakes, scaffold a project, and run it:

```sh
nix profile install github:totto2727-org/tsukuyomi-lang#tky
tky new --app hello_tky
cd hello_tky
tky run .
```

Run unified formatting, type checking, effect checking, proof verification, lint, and tests:

```sh
tky check .
tky check --fix .
tky test .
```

Build optimized artifacts across native LLVM and explicit WebAssembly targets:

```sh
tky build --release .
tky build --target wasm-jspi --emit-js --release .
tky build --target wasm-cm --emit-wit --release .
```

Run standalone typed scripts with `tkyx`:

```sh
tkyx script.tkyx
```

## Key features

- **Typed effects, layers, and strict LIFO `Scope`**: Express return types, errors, and capabilities in `A ! [E] with { R }`, wire dependencies via `layer` / `scoped layer` / `Layer.provideMerge`, and handle one-shot effects with `handle`.
- **Zero `unsafe`, Perceus RC, and COW reuse**: Reference counting with `rc == 1` in-place updates, flat AoS layouts, zero GC pauses, and `@fiber_local` static isolation blocking non-shareable mutable state from crossing fiber boundaries.
- **Stackless M:N fibers**: Unified `CoroFrame` concurrency across Native LLVM and WebAssembly (`@fiber.zip`, `all`, `race`, `fork`, `join`, `@fiber.blocking`) plus parallel array helpers under `with { Async }`.
- **Direct LLVM IR 23 and explicit Wasm targets**: Clang-free `hermetic-llvm 23.1.8` ThinLTO native builds, `wasm-jspi` (`effect@4.1.5` `.mjs`/`.d.ts`), `wasm-cm` (WASI 0.2/WIT + `wac`), Chrome MV3 (`webext`), and Cloudflare Workers Build Output v1 (`tky platform cf`).
- **Refinements, contracts, and FSL 5 verification**: `where` / `record ... where` / `requires` / `ensures` release proofs (`TKY-PROVE-001`), `deriving (Schema)` JSON codecs, `tky prove`, `std/oracle` deterministic concurrency testing, `tky test --mutate`, and LLVM ASan/TSan (`--sanitize=address|thread`).
- **Zero-VDOM multi-target UI and 123 `std/` packages**: Reactive `Signal` / `ReactiveScope` and `comptime @ui.view` across Web, Desktop, Mobile, TUI, Canvas, and SVG, plus `std/hot_reload`, `std/mcp`, `std/ai`, `std/sql`, `std/http`, and `std/webext`.

## Prerequisites

- **Nix Flakes** (recommended): provides reproducible, self-contained packages with `hermetic-llvm 23.1.8`, `wasmtime`, `wasm-tools`, `wac-cli`, `fslc` 5.5.0, `fsl-testgen` 0.2.1, and `ael`.
- No system C compiler, `binaryen`, `wrangler`, or `vp` is required.

## Setup

Choose one of the explicit flake outputs (there is intentionally no ambiguous `default` package):

| Flake Output | Included Tools |
| --- | --- |
| `github:totto2727-org/tsukuyomi-lang#tky` | `tky`, `tkyx`, `hermetic-llvm-noclang 23.1.8`, `wasmtime`, `wasm-tools`, `wac-cli`, `fslc`/`fslc-lsp` 5.5.0, `fsl-testgen` 0.2.1, `ael` |
| `github:totto2727-org/tsukuyomi-lang#tky-cf` | `#tky` plus `cf` 1.4.0, `miniflare`, `workerd`, `nodejs` |
| `github:totto2727-org/tsukuyomi-lang#tky-web` | `#tky` plus `rolldown`, `effect` 4.1.5, `nodejs` |

Install into your profile:

```sh
nix profile install github:totto2727-org/tsukuyomi-lang#tky
```

Or run without installing:

```sh
nix run github:totto2727-org/tsukuyomi-lang#tky -- --help
```

Or add `overlays.tky` in a project `flake.nix`:

```nix
{
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    tsukuyomi.url = "github:totto2727-org/tsukuyomi-lang";
  };

  outputs = { nixpkgs, tsukuyomi, ... }:
    let
      system = "aarch64-darwin";
      pkgs = import nixpkgs {
        inherit system;
        overlays = [ tsukuyomi.overlays.tky ];
      };
    in {
      devShells.${system}.default = pkgs.mkShell {
        packages = [ pkgs.tky ];
      };
    };
}
```

For Wasm bootstrapping seeds, see `https://tsukuyomi-wasm.totto2727.dev`.

## API

### Core Commands (`tky` — 24 top-level commands)

| Area | Commands |
| --- | --- |
| Build & Run | `new`, `init`, `build`, `run`, `check`, `fmt`, `test` (`--bench`, `--mutate`, `--sanitize`, `-u`), `compare`, `prove`, `clean` |
| Intelligence & Docs | `lsp`, `ide` (`hover`, `hints`, `outline`, `ir`, `ir-diff`, ...), `info`, `explain`, `coverage`, `doc` (`build`, `dev`), `shell-completion` |
| Domain Namespaces | `fsl`, `work`, `platform cf`, `db`, `lang` (`llvm emit`, `go archive`), `app`, `sign` |

Inspect the full machine-readable CLI schema anytime:

```sh
tky --schema
```

### Target Matrix

| Target | Command | Output |
| --- | --- | --- |
| Native LLVM | `tky build --release .` | Direct `hermetic-llvm 23.1.8` ThinLTO binary (`--no-lto`, `--emit-llvm`, `--emit-shared`, `--sanitize=address\|thread`) |
| `wasm-jspi` | `tky build --target wasm-jspi --emit-js .` | `.wasm`, `.mjs`, `.d.ts` (`effect@4.1.5`) |
| `wasm-cm` | `tky build --target wasm-cm --emit-wit .` | WASI 0.2 component `.wasm` + `.wit` (`wac` composition) |
| Web / Chrome MV3 | `tky build --target web` / `tky app build --target webext` | Rolldown-bundled browser app or Chrome Manifest V3 extension |
| Cloudflare Workers | `tky platform cf build` / `cf deploy --prebuilt` | Build Output Specification v1 (`.cloudflare/output/v1/`) |

Full documentation and generated standard library API docs:

- [Documentation site](https://tsukuyomi.totto2727.dev)
- [Standard library API Reference (123 packages)](https://tsukuyomi.totto2727.dev/api/)
- [Compatibility Matrix (`docs/COMPATIBILITY.md`)](docs/COMPATIBILITY.md)

## Development

Contributor and internal architecture guides live in the repository:

- [AGENTS.md](AGENTS.md) — repository rules and workflow
- [docs/DESIGN.md](docs/DESIGN.md) — authoritative language, runtime, and toolchain specification
- [nix/README.md](nix/README.md) — Nix tasks, `docs-build`, test selection, and development setup
- [toolchain/BOOTSTRAP.md](toolchain/BOOTSTRAP.md) — Wasm seed verification and fixed-point bootstrap
- [THREAT-MODEL.md](THREAT-MODEL.md) — security model and trust boundaries

## License

Tsukuyomi is licensed under the [MIT License](LICENSE) (`Copyright (c) 2026 totto2727`).

Third-party licenses and attribution notices for linked runtime bridges, WebAssembly components, embedded sources, and bundled toolchain binaries are listed in [THIRD_PARTY_NOTICES](THIRD_PARTY_NOTICES).
