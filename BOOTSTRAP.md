# Bootstrapping Tsukuyomi (`tky`) from Cold Source

Tsukuyomi is a **100% self-hosted compiler** written in `.tky` (`compiler/*` + `cmd/*`).

## Seed input

Use [seed 0.3.0-seed.c67cf0f75a8d](https://tsukuyomi-wasm.totto2727.dev/v/0.3.0-seed.c67cf0f75a8d/tky.wasm).
The [pinned mirror](https://raw.githubusercontent.com/totto2727-org/tsukuyomi-wasm/b7d6bc967bb91246967304e251c6c19e89a51e0c/public/v/0.3.0-seed.c67cf0f75a8d/tky.wasm) serves the same 25,126,290 bytes.
The SHA-256 is `93808fccdc0ce3cc9261941fc12053ab87b7695ceaf1e0b89517e11c6932c73b`.
See [seed provenance](docs/REFERENCES.md#wasm-bootstrap-seed) for both commits, the Nix SRI, and the Binaryen 133 optimization passes.

The local script caches the input at `_build/bootstrap/seed/<V>/tky.wasm`, where V is the seed version.
On a cache miss, fetch the versioned URL. Use the D-pinned mirror only if retrieval fails.
Check the SHA-256 before every use, including cache hits. Stop on empty input or a digest mismatch.
Reserve `_build/wasm/tky.wasm` for output.

Nix uses a fixed-output `fetchurl` with the same digest in SRI format.
The sandbox needs no Git history or network access. A failed Wasm build must never trigger a C seed fallback.

## Native dependencies

The checkout supplies the native runtime and bridges.

- `crates/tky-runtime`: C11 + `aarch64`/`x86_64` assembly M:N stackful fiber runtime (`libtky_rt.a`).
- `crates/tky-cranelift-bridge`: Standalone Cranelift MIR-JSON to `.o` emitter (`tky-cranelift-emit` + `libtky_cranelift_bridge.a`).
- `crates/tky-wasmtime-bridge`: Wasmtime 51 Core/Component host runner (`tky-wasmtime-run` + `libtky_wasmtime_bridge.a`) for `tky.wasm` and check-plugin sandboxing.
- `crates/tky-sqlite-bridge`: Selective `rusqlite` 0.41 C-ABI bridge (`libtky_sqlite_bridge.a`).
- `crates/tky-tls-bridge`: TLS bridge for `std/http_tls` tests (`libtky_tls_bridge.a`).
- `crates/tky-ui-layout-bridge`: Selective Taffy 0.15.1 layout, RGBA raster, and PNG C-ABI bridge (`libtky_ui_layout_bridge.a`).
- `crates/tky-unkernel-bridge`: Selective `unkernel-rs` 0.12.0 Sandbox VM C-ABI bridge (`libtky_unkernel_bridge.a`).
- `crates/tky-ibex-bridge`: Optional `expo/ibex` staticlib (`libtky_ibex.a`) for Node-free `foreign ts` native sideloading.

## Ibex source for the optional bridge

The standalone Cargo manifest and local CI use the [pinned Ibex source](docs/REFERENCES.md) under `_build/ibex`. Prepare this checkout before the first cold bootstrap. Nix uses its `ibexSrc` input.

```sh
git init _build/ibex
with-auth-proxy git -C _build/ibex fetch --depth=1 https://github.com/expo/ibex.git df84f720a958faaaaff78c425be40b92bf6266e7
git -C _build/ibex checkout --detach FETCH_HEAD
```

## First local build

From the repository root, prepare the Ibex checkout above. If you need `tkyx`, obtain it from the Nix package first.

```sh
with-auth-proxy nix build .#tsukuyomi -L
export PATH="$PWD/result/bin:$PATH"
```

Use the local Cargo executable and run the bootstrap script.

```sh
export CARGO="$(command -v cargo)"
./scripts/bootstrap.tkyx
```

For `vp run ci`, set `TKY_NODE` to the Node.js executable if the default path is unavailable.
Use [Binaryen 129](docs/REFERENCES.md) for the release tests. If multiple versions are installed, set `TKY_WASM_OPT` to its `wasm-opt` executable.

## Stage A and the two-stage fixed point

1. Build the runtime and required bridges from the checkout. Run the verified seed with `tky-wasmtime-run --print-stats --max-memory-mib 4096` and the checkout's `std/`. The 4 GiB limit applies only to trusted compiler runs.
2. Use `emit-c` on `cmd/tky` to produce `seed.c`. Require exit code zero, nonempty C, and `live_allocations=0`. Link the C with Clang and the native dependencies to produce Stage A.
3. Stage A builds Stage B from `cmd/tky`. Stage B repeats the build to produce Stage C. Both use `build --no-cache --backend c --release`.
4. Run `emit-c` with Stage B and Stage C on the same `cmd/tky` source. Compare their C11 files and executables with SHA-256 and `cmp`.
5. Install Stage C only if both comparisons succeed. The local script atomically installs it at `_build/bin/tky`.

```sh
cmp _build/bootstrap/stageB.c _build/bootstrap/stageC.c
cmp _build/bootstrap/stageB/tky _build/bootstrap/stageC/tky
```

Stage C builds `cmd/tky_wasm` with `--no-cache --target wasm-core`. Verify the output with the Wasmtime runner and require zero live allocations.
For byte comparisons, keep the absolute checkout path and build flags identical. Contract diagnostics in the module can contain absolute source paths.
Nix uses `--release`, so its Wasm bytes can differ from the local output.

On AArch64, Cranelift may exceed its branch range when linking the self-hosted Wasm module. For this specific linker failure the script retries with Binaryen's unused-element removal, duplicate and similar function merging, and function reordering passes. Make `wasm-opt` available on `PATH` or set `TKY_WASM_OPT` to its executable path. The retry keeps allocation tracking enabled and installs the compact module only after it emits C11 with zero live allocations.

The AArch64 Nix build runs `--version` with the release module. Only the same branch-range error triggers `wasm-opt --reorder-functions-by-name`.
The runner must load the reordered module and report its version before installation.

## `tky.wasm` Wasmtime Seed Execution

The self-hosted Wasm compiler artifact is standardized as `tky.wasm` (`_build/wasm/tky.wasm` locally, `$out/share/tsukuyomi/wasm/tky.wasm` in Nix outputs).

Verify `_build/wasm/tky.wasm` directly via `tky-wasmtime-run`:

```sh
TKY_STD_DIR=/tmp/empty_std \
  ./crates/tky-wasmtime-bridge/target/release/tky-wasmtime-run \
  --print-stats ./_build/wasm/tky.wasm -- emit-c /path/to/workspace /tmp/out.c
```

The standalone E2E check runs this workflow against a temporary multi-package project and verifies `exit_code=0`, `live_allocations=0`, and zero `PERCEUS RC LEAK` warnings:

```sh
./scripts/test_wasm_selfhost.tkyx
```

## Strict two-commit bridge

Use exactly two source commits for additions, breaking changes, and removals in syntax, types, builtins, capabilities, `std/` APIs, and the `tky_rt` C ABI.
Every commit must independently pass the two-stage self-host build and both fixed-point comparisons.
The final source must contain no compatibility code for the old form.

A single breaking commit can fail in either direction.
The current seed cannot build the first compiler if the source already uses an unknown form.
If the new compiler drops the old form while its own source still uses it, the next build fails.

### Commit 1 — Support both forms and promote the bridge seed

1. Keep the compiler and `std/` sources in the old form so the current seed can build them.
2. Add temporary support for both forms in the affected parser, type checker, code generator, standard library, and runtime.
3. Test both forms. Bootstrap this commit with the current seed. Require byte-identical Stage B/C C11 files and executables.
4. Generate `tky.wasm` and [promote the bridge seed](#promote-a-seed) before starting commit 2.

### Commit 2 — Migrate all uses, remove the bridge, and promote the final seed

1. Rewrite the compiler and `std/` sources to use the new form.
2. In this same commit, delete the old syntax, API entries, runtime functions, and all temporary compatibility paths. Never defer removal.
3. Build the new source with the bridge seed from commit 1. The resulting compiler accepts only the new form and rebuilds the same source.
4. Require byte-identical Stage B/C C11 files and executables again. Check that no obsolete callers, declarations, aliases, exports, or fallback branches remain.
5. Confirm that tests for the new form pass and that the old form is rejected or unavailable. Generate `tky.wasm` and [promote the final seed](#promote-a-seed).

### Examples

- **Syntax.** In commit 1, parse both spellings and lower them to the same representation. Keep the old spelling in compiler and library sources. After bridge promotion, change every use and delete the old parser branch in commit 2. Verify that the parser rejects the old spelling.
- **`std/` API.** In commit 1, expose both function names and keep callers on the old name. After bridge promotion, migrate all calls and remove the old export and wrapper in commit 2. Check that the old name no longer resolves.
- **`tky_rt` C ABI.** In commit 1, provide both C entry points and support both call conventions in code generation. Keep existing calls valid. After bridge promotion, switch all generated and handwritten calls in commit 2. Delete the old declaration, implementation, and adapter. Check the emitted C and runtime archive for obsolete symbols.

In each example, promote the final seed only after commit 2 passes the fixed-point and removal checks.

## Promote a seed

Apply this procedure after each of the two commits. A seed promotion alone leaves the language version unchanged.

1. Record the full source commit H for this promotion.
2. Build the candidate from H. Run the sample check above and regenerate the full compiler with the candidate. Verify the fixed point, successful C emission, and zero live allocations.
3. Publish the verified bytes under a new immutable V. Record the distribution commit D. Verify both the versioned URL and the D-pinned mirror against the published manifest entry `versions[V].wasm.sri`.
4. If either check fails, stop. Publish corrections under a new V. Never overwrite a published seed or pin `latest`.
5. Update the local and Nix pins and [provenance](docs/REFERENCES.md#wasm-bootstrap-seed) together. Check that both digests identify the same bytes. Repeat the cold builds and self-host checks before merging the promotion.
