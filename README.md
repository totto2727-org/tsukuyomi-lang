# Tsukuyomi

Tsukuyomi (`tky`) is a statically typed, self-hosted functional language with typed effects and capabilities (`A ! E with R`), deterministic LIFO `Scope` finalizers, Perceus atomic reference counting, native formal verification (`tky prove`), and M:N parallel fibers.

## Usage

Run the language-core and quoting demo to verify closed anonymous records (`{ id = u.id, name = u.name }`), expected-type pure `@quote.Expr` auto-quoting, `comptime` folding, and `@simd` parity:

```bash
tky run examples/lang_core_quote_demo
```

Expected result:

```text
LANG_CORE_QUOTE_DEMO_OK
```

Run unified formatting, lint, and type verification across a workspace (or pass `--fix` to format files in place):

```bash
tky check .
tky check --fix .
```

Expected result:

```text
0 errors
```

The Nix toolchain includes [FSL 5.5.0](https://gitlab.com/fsl-lang/fsl/-/releases/v5.5.0). For other installations, put `fslc` on `PATH` or set `TKY_FSLC` to the executable path. An explicit `TKY_FSLC` takes precedence. If the compiler is missing, proofs for FSL models and oracle generation fail with `TKY-FSL-002`. A test cache hit needs no compiler.

To validate the external target, run `fsl-testgen plugin-check fsl-testgen-target-tky`. The Nix bundle provides both [fsl-testgen 0.2.1](https://github.com/ymm-oss/fsl-testgen/releases/tag/v0.2.1) and the target plugin.

Verify refinement types (`where`), contracts (`requires` / `ensures`), and existing co-located FSL 5 specifications (`*.fsl`). Creating a brand-new `*.fsl` is explicit opt-in via `tky fsl init <dir>` (`--init-fsl` alias). By default `tky prove` (and `tky fsl sync`) updates only packages that already have `*.fsl`, preserving handwritten `action`/`invariant`/`reachable`, then runs `fslc check`/`verify`; `--no-sync` (alias `--check-sync`) is read-only for CI (`TKY-FSL-001` on drift). `tky check` and `tky build` never rewrite `*.fsl` or test files.

```bash
tky fsl init my_stateful_pkg
tky prove examples/advanced_demo
tky fsl sync examples/advanced_demo
tky prove --no-sync examples/advanced_demo
```

Use `tky test` for unit tests. Use `tky test --e2e` to run only live scenarios or `tky test --all` to run both sets once. See [test selection and runner auditing](nix/README.md#test-selection).

Sync split `@oracle` conformance suites from `*.fsl` (`*_fsl_oracle_test.tky` overwritten on hash change, `*_fsl_adapter_test.tky` created once with `todo` and never overwritten). Default `tky test` refreshes existing oracle suites via a SHA-256 hash-cached no-op fast path AND synthesizes `where`/`requires`/`ensures` tests inside `_build/cache/synth_constraints/` (boundary-first + deterministic seeded PRNG default `--pbt-runs 32`, excluded from coverage denominator); `--no-sync` (`--check-sync`) fails closed with `TKY-FSL-003` in CI:

```bash
tky fsl test sync examples/advanced_demo
tky test --no-sync .
```

Expected result:

```text
proved
```

Generate `@oracle` and constraint-based test skeletons from `.tky` signatures and `fsl-testgen` output:

```bash
tky test --gen examples/advanced_demo
```

Use polymorphic pure `todo` / `todo "reason"` placeholders while writing signatures and specs first: dev/check emits `TKY-TODO-001` warning, dev execution traps with `<file>:<line>: <reason>`, and `tky build --release` fails closed with `TKY-TODO-001` across native and Wasm targets.

Recommended 5-step workflow (pure functions without state machines take `1 -> 4 -> 5`):

1. Write `.tky` types, signatures, `where` / `requires` / `ensures`, and `todo` placeholders.
2. Create a new spec with `tky fsl init` when stateful, and run `tky prove` (or `tky fsl sync`) to refresh existing `TKY-SYNC` blocks (`--no-sync` / `--check-sync` for read-only CI).
3. Write `action` / `invariant` / `reachable` rules outside `TKY-SYNC` blocks and verify with `fslc check` / `verify`.
4. Run `tky fsl test sync` for split `@oracle` suites (`*_fsl_oracle_test.tky` overwritten, `*_fsl_adapter_test.tky` write-once `todo`). Pure `where`/`requires`/`ensures` tests synthesize automatically in `_build/cache/synth_constraints/` during `tky test` (`--pbt-runs 32`).
5. Implement bodies and adapter bridges (removing every `todo`), run `tky check --fix`, `tky prove`, `tky test`, and reach 100% coverage.

Build a WebAssembly module for V8 JSPI environments with an `effect@4.1.5` `.mjs` / `.d.ts` wrapper:

```bash
tky build --target wasm-jspi --emit-js examples/wasm_jspi_demo
```

Expected result:

```text
examples/wasm_jspi_demo/_build/wasm/wasm_jspi_demo.wasm
examples/wasm_jspi_demo/_build/wasm/wasm_jspi_demo.mjs
examples/wasm_jspi_demo/_build/wasm/wasm_jspi_demo.d.ts
```

Run the Wasmtime self-host test from a development checkout.

```bash
(cd toolchain && tky test --e2e --no-sync cmd/tky_wasm)
```

Expected result:

```text
PASS: tky.wasm compiled & executed multi-package project via Wasmtime with guest RC checks
```

## Key features

- **Effect, Layer, and Scope model**: Row-polymorphic typed errors and capabilities (`A ! E with R`), `capability`, one-shot and tail-resumptive `handle`, `effect layer`, `scoped layer`, `Layer.provideMerge` pipelines, and uninterruptible LIFO `@scope.acquireRelease` finalizers on an M:N stackful fiber runtime.
- **Perceus RC/COW and 4+1 PGO**: Atomic Perceus reference counting with `rc == 1` copy-on-write reuse for immutable-default `Array`, `Map`, and `Set` values, paired with worker/wrapper unboxed fast paths, inline safepoint fuel, portable 128-bit `@simd` auto-vectorization, and fail-closed proof-guided MIR optimization. Unproven, aliased, or budget-exceeded sites keep full runtime checks.
- **Closed anonymous records, `@quote`, and `comptime`**: Structural closed anonymous records (`{ id = u.id, name = u.name }`), expected-type pure `@quote.Expr` auto-quoting with static-skeleton and capture-slot separation, and mandatory `comptime` folding for typed `@sql` queries and VDOM-free Signal `TemplatePlan` views in `@ui`.
- **Native C11 and two Wasm targets**. Use `wasm-jspi` for synchronous functions and JSPI effects on Node.js 26, or `wasm-cm` for components on upstream Wasmtime. The `web` profile bundles Effect 4.1.5 with Rolldown. The compiler emits Core Wasm internally for check plugins.
- **Multi-language foreign ABIs**: Supports `foreign c`, `rust`, `ts` (embedded capability-sandboxed TypeScript runtime), `swift`, `kotlin`, and `go` (single unified `c-archive` plus `--emit-go`) with zero-copy `IBSL v1` `Slab` buffers. Optional native bridges link selectively only when imported.
- **Unified tooling and compatibility**: Ships `tky check [--fix]` (no separate `lint` subcommand), single-file `tkyx` scripts, `tky prove`, `tky platform cf` with local `workerd` planning, declarative `tky db` migrations, `tky ide` / `tky info` / `tky explain` / `tky lsp`, and the [compatibility matrix](docs/COMPATIBILITY.md).

## Prerequisites

- **Nix flake route**: Nix with flakes enabled (`packages.<system>.tky` core, optional `tky-cf` / `tky-web`, `overlays.tky`).
- **Source build route**: `hermetic-llvm 23.1.8` (clang-free `llvm-as`/`opt`/`llc`/`ld.lld`/`ld64.lld`/`wasm-ld`), `rustc`/`cargo`, `zig 0.17.1`, and `git` (plus `wasmtime` and `wasm-tools` for WebAssembly targets; no `binaryen`/`wasm-opt`, `vp`, or `wrangler`).
- **Optional target toolchains**: `go` for `foreign go` unified `c-archive` builds, Swift 6.3 or JDK/Kotlin for native host bridges, `packages.<system>.tky-cf` (`miniflare` + `workerd`) for local Cloudflare dev, and `packages.<system>.tky-web` (`rolldown` + `effect` + `nodejs`) for web bundling.

## Setup

### Work on the compiler

From a checkout, run `nix develop` and then `bash scripts/dev.sh dev`. The shell provides dependencies and adds `toolchain/_build/bin` to PATH. The script builds the current sources with the local compiler and reuses its cache. See [the development guide](nix/README.md) for the first CLI, isolated caches and checks.

### Run the distribution without installing

```bash
nix run github:totto2727-org/tsukuyomi-lang#tky -- --help
nix run github:totto2727-org/tsukuyomi-lang#tkyx -- --help
```

### Install

```bash
nix profile install github:totto2727-org/tsukuyomi-lang#tky
```

`packages.<system>.tky` includes only core tools (`tky`, `tkyx`, `hermetic-llvm-noclang`, `wasmtime`, `wasm-tools`, `wac-cli`, `fslc`, `fslc-lsp`, `fsl-testgen`, `fsl-testgen-target-tky`, and `ael`). Optional bundles `packages.<system>.tky-cf` (`miniflare` + `workerd`, zero `vp`/`wrangler`) and `packages.<system>.tky-web` (`rolldown` + `effect` + `nodejs`) stay separate. There is no ambiguous `packages.<system>.default`. See the [task reference](nix/README.md) for CI, JavaScript checks (`oxfmt` + `oxlint`), and documentation builds.

### Nix flake

```nix
{
  inputs = {
    tsukuyomi.url = "github:totto2727-org/tsukuyomi-lang";
  };

  outputs = { self, tsukuyomi, ... }: {
    # Add tsukuyomi.overlays.tky to nixpkgs overlays or use tsukuyomi.packages.<system>.tky (plus optional tky-cf / tky-web).
    # Nix fetches the SHA-256-pinned Wasm seed before the sandbox build.
  };
}
```

### Native bridge builds

Run `nix build .#tky.bridgeBundle --out-link toolchain/_build/bridges` to prepare the host runtime, bridge archives, objects, headers and helper binaries. The flake dev shell and installed compiler set the corresponding paths. See [the native build instructions](nix/README.md) for the binding and linking steps.

## API

### `tky`

Core compiler, verifier, formatter, and build CLI. Run `tky build`, `tky run`, `tky check [--fix]`, `tky fmt`, `tky test`, `tky prove`, `tky lsp`, `tky lang c emit`, `tky lang go archive --emit-go`, `tky app build|dev`, `tky doc build|dev`, `tky sign keygen|certify|artifact|verify|revoke`, or `tky --schema` for the JSON CLI schema.

```bash
tky build --backend c .
tky build --release .
tky build --target wasm-jspi --emit-js examples/wasm_cm_demo/async_jspi_app
tky build --target wasm-cm --emit-wit examples/wasm_cm_demo/core_sync_app
```

Native builds accept `--backend c` and `--backend c11`. Development builds and tests use `-O0 -DTKY_RT_STATS=1` without LTO. Test batches reuse cached dependency objects and isolate test-specific code, including white-box tests.

By default, `tky build --release` compiles separate package objects and links them with ThinLTO (`-O3 -flto=thin -DTKY_RT_STATS=0`). Use `tky build --release --single-c .` to compile one C file at `-O3` without LTO. Currently `--single-c` aliases `--no-cache`.

Linux host builds and tests use mold for the final link. Install `ld.mold` on `PATH` outside Nix or select another linker with `CC="clang -fuse-ld=lld"`. macOS keeps the Apple linker. See [native toolchain requirements](nix/README.md).

### `tkyx`

Single-file script and tool runner using `#!/usr/bin/env tkyx` and `---` frontmatter (`import`, `deps`, `link`, `native_libs`).

```bash
tkyx --help
```

### `tky platform cf`

Declarative Cloudflare Workers Build Output v1 bundling, direct `miniflare` + `workerd` local dev (zero `vp`, zero `wrangler`), and static resource-graph extraction (`build`, `dev`, `resources`). Deploy or verify prebuilt bundles externally with `cf deploy --prebuilt`, `cf previews deploy --prebuilt`, or `cf workers check --prebuilt`.

```bash
tky platform cf dev --host 127.0.0.1 --port 0
```

### `tky db`

Declarative schema inspection, diffing, checksum verification, destructive-change linting, and transactional migrations (`schema`, `migrate`).

```bash
tky db migrate lint --dialect sqlite --migrations-dir migrations
```

### `tky ide`

Semantic code intelligence and workspace commands (`tky ide`, `tky info`, `tky explain`, `tky doc build|dev`, `tky coverage`, `tky bench`, `tky work init|use|sync|tree|metadata`, `tky app build|dev|manifest|targets|icons|ota`, `tky lang c emit|go archive`, `tky sign keygen|certify|artifact|verify|revoke`).

```bash
tky ide --help
tky explain --help
```

For standard library and ecosystem coverage, see [docs/COMPATIBILITY.md](docs/COMPATIBILITY.md).

## Development

For repository layout, contributor workflows, `bash scripts/dev.sh ci`, and architectural invariants, see [AGENTS.md](AGENTS.md). For Wasm seed verification, the Stage B/C fixed point, and seed promotion, see [BOOTSTRAP.md](toolchain/BOOTSTRAP.md). For recorded architecture decisions and deferred roadmap items, see [docs/DECISIONS.md](docs/DECISIONS.md) and [docs/ROADMAP.md](docs/ROADMAP.md).

## License

Tsukuyomi is licensed under the [MIT License](LICENSE) (`Copyright (c) 2026 totto2727`).

Third-party licenses and attribution notices for statically linked runtime bridges, WebAssembly components, embedded sources, and bundled toolchain binaries are listed in [THIRD_PARTY_NOTICES](THIRD_PARTY_NOTICES).

_This README was generated from the [write-readme skill](https://github.com/totto2727-org/agent/blob/main/plugins/totto2727-documentation/skills/write-readme/SKILL.md) and [README template](https://github.com/totto2727-org/agent/blob/main/plugins/totto2727-documentation/skills/write-readme/assets/template.md.jinja)._
