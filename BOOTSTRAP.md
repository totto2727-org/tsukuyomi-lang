# Bootstrapping Tsukuyomi (`tky`) from Cold Source

Tsukuyomi is a **100% self-hosted compiler** written in `.tky` (`compiler/*` + `cmd/*`).

## Seed input

Use [seed 0.3.0-seed.c67cf0f75a8d](https://tsukuyomi-wasm.totto2727.dev/v/0.3.0-seed.c67cf0f75a8d/tky.wasm).
The [pinned mirror](https://raw.githubusercontent.com/totto2727-org/tsukuyomi-wasm/b7d6bc967bb91246967304e251c6c19e89a51e0c/public/v/0.3.0-seed.c67cf0f75a8d/tky.wasm) serves the same 25,126,290 bytes.
The SHA-256 is `93808fccdc0ce3cc9261941fc12053ab87b7695ceaf1e0b89517e11c6932c73b`.
See [seed provenance](docs/REFERENCES.md#wasm-bootstrap-seed) for both commits, the Nix SRI, and the Binaryen 133 optimization passes.

The local launcher delegates seed retrieval and verification to Nix. Reserve `_build/wasm/tky.wasm` for output.

Nix uses a fixed-output `fetchurl` with the same digest in SRI format.
The sandbox needs no Git history or network access. A failed Wasm build must never trigger a C seed fallback.

## Native dependencies

[The Nix bridge bundle](nix/README.md) supplies the runtime, native archives, host objects, headers and Wasmtime runner. Each input is a separate derivation. Nix fetches the [pinned Ibex source](docs/REFERENCES.md) for the TypeScript bridge. Local Cargo tests can also use a checkout of that revision under `_build/ibex`.

## First local build

From the repository root, obtain the verified compiler and `tkyx` from Nix.

```sh
with-auth-proxy nix build .#tsukuyomi -L
export PATH="$PWD/result/bin:$PATH"
```

Run the launcher to create `_build/bridges` and `_build/toolchain` and install the CLI wrappers and Wasm module. Keep both output links while using this installation.

```sh
./scripts/bootstrap.tkyx
```

For `vp run ci`, set `TKY_NODE` to the Node.js executable if the default path is unavailable.
Use [Binaryen 129](docs/REFERENCES.md) for the release tests. If multiple versions are installed, set `TKY_WASM_OPT` to its `wasm-opt` executable.

## Stage A and the two-stage fixed point

1. Build the runtime and required bridges from the checkout. Run the verified seed with `tky-wasmtime-run --print-stats --max-memory-mib 4096` and the checkout's `std/`. The 4 GiB limit applies only to trusted compiler runs.
2. Use `emit-c` on `cmd/tky` to produce `seed.c`. Require exit code zero, nonempty C, and `live_allocations=0`. Link the C with Clang and the native dependencies to produce Stage A.
3. Stage A builds Stage B from `cmd/tky`. Stage B repeats the build to produce Stage C. Both use `build --no-cache --backend c --release`.
4. Run `emit-c` with Stage B and Stage C on the same `cmd/tky` source. Compare their C11 files and executables with SHA-256 and `cmp`.
5. Install Stage C only if both comparisons succeed. Nix prints both SHA-256 pairs in the build log. The local launcher atomically installs the wrapper at `_build/bin/tky`.

Stage C builds `cmd/tky_wasm` with `--no-cache --target wasm-core --release`. For byte comparisons, keep the absolute checkout path and build flags identical. Contract diagnostics in the module can contain absolute source paths.

The AArch64 Nix build runs `--version` with the release module. Only the same branch-range error triggers `wasm-opt --reorder-functions-by-name`.
The runner must load the reordered module and report its version before installation. [The final check](nix/verify-wasm.sh) also requires successful C emission and zero live allocations. It can merge duplicate and similar functions only for that same AArch64 branch-range failure.

## `tky.wasm` Wasmtime Seed Execution

The self-hosted Wasm compiler artifact is standardized as `tky.wasm` (`_build/wasm/tky.wasm` locally, `$out/share/tsukuyomi/wasm/tky.wasm` in Nix outputs).

Verify `_build/wasm/tky.wasm` directly via `tky-wasmtime-run`:

```sh
TKY_STD_DIR=/tmp/empty_std \
  ./_build/bridges/bin/tky-wasmtime-run \
  --print-stats ./_build/wasm/tky.wasm -- emit-c /path/to/workspace /tmp/out.c
```

The standalone E2E check runs this workflow against a temporary multi-package project and verifies `exit_code=0`, `live_allocations=0`, and zero `PERCEUS RC LEAK` warnings:

```sh
./scripts/test_wasm_selfhost.tkyx
```

## Exporting compiler arguments

With a compiler supporting argument export, run `tky emit-c cmd/tky seed.c --triple aarch64-unknown-linux-gnu --emit-cc-args cc.args`. Without `--triple`, the driver uses `TKY_TRIPLE`, then the host.

The bootstrap module imports `tky_host` and runs under `tky-wasmtime-run`. Plain `wasmtime run --dir` cannot supply these imports. Give the guest access to the workspace, bridge bundle and output directory. Pass an explicit triple or set `TKY_TRIPLE` to avoid invoking `uname` in the guest.

Each line of `cc.args` is one literal Clang argument. Preserve spaces and argument order when reading it into an array. The list includes the C source, runtime headers, resolved native libraries, runtime archive and platform flags. Supply the optimization level and `-o` yourself. Avoid shell evaluation and response-file expansion. Older seeds can still use plain `emit-c` with the existing explicit link command.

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
