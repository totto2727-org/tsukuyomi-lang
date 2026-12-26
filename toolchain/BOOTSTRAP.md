# Bootstrapping Tsukuyomi (`tky`) from Cold Source

Tsukuyomi is a **100% self-hosted compiler** written in `.tky` (`compiler/*` + `cmd/*`).

## Seed input

The previous public Core seed remains available as [seed 0.3.0-seed.c67cf0f75a8d](https://tsukuyomi-wasm.totto2727.dev/v/0.3.0-seed.c67cf0f75a8d/tky.wasm).
The [pinned mirror](https://raw.githubusercontent.com/totto2727-org/tsukuyomi-wasm/b7d6bc967bb91246967304e251c6c19e89a51e0c/public/v/0.3.0-seed.c67cf0f75a8d/tky.wasm) serves the same 25,126,290 bytes.
The SHA-256 is `93808fccdc0ce3cc9261941fc12053ab87b7695ceaf1e0b89517e11c6932c73b`.
See [seed provenance](../docs/REFERENCES.md#wasm-bootstrap-seed) for both commits, the Nix SRI, and the Binaryen 133 optimization passes.

The pending WASI Command version is `0.3.0-cm.1` (25,592,768 bytes).
The source integration branch has no download URL for this Command.
Use an existing compatible CLI for source checks.
After the history rebuild, regenerate each stage from the official seed and verify each fixed point before publication.
Do not substitute earlier artifacts for these checks.

For local distribution verification, supply the verified file from the repository root.

```sh
export TKY_COMMAND_SEED="$PWD/toolchain/_build/wasm/candidate.wasm"
nix build --impure --expr '
  let flake = builtins.getFlake (toString ./.);
  in flake.packages.${builtins.currentSystem}.tsukuyomi.override {
    seedWasm = builtins.path {
      path = builtins.getEnv "TKY_COMMAND_SEED";
      name = "tky-command.wasm";
    };
  }'
```

The local file must match SHA-256 `84bf8c0e990103d4709c3a2d9100dcdbd421d74ca5386734b56f9f562547e995`.
There is no fallback to the previous seed or generated C.

## Native dependencies

[The Nix bridge bundle](../nix/README.md) supplies the runtime, native archives, host objects, and headers. Each input is a separate derivation. Nix fetches the [pinned Ibex source](../docs/REFERENCES.md) for the TypeScript bridge. Local Cargo tests can also use a checkout of that revision under `_build/ibex`.

## First local build

For everyday work, enter the dependency shell and build the current sources directly.

```sh
with-auth-proxy nix develop
bash scripts/dev.sh dev
(cd toolchain && tky check .)
```

Set `TKY_BOOTSTRAP_CLI` to a compatible native executable or reuse `toolchain/_build/bin/tky`. Without a native CLI, set `TKY_COMMAND_SEED` to the verified Command above until it is published. The workspace launcher checks the digest and obtains Stage A locally. It builds the three workspace tools with the compiler cache enabled. See [development tasks](../nix/README.md) for the lookup order and independent runs.

## Distribution verification

Use `with-auth-proxy nix build .#tsukuyomi -L` to build the default 2-stage distribution (`seedWasm -> Stage A -> bin/tky`) after publishing the pinned seed. Run `with-auth-proxy nix build .#tsukuyomi.fixedPointCheck -L` explicitly when verifying the opt-in Stage B/C byte-identical fixed point. Normal checks use `bash scripts/dev.sh ci`.

## Stage A, 2-stage default, and opt-in fixed point

1. Build the runtime and bridges. `toolchain/package.nix` inlines the `seedWasm -> Stage A` step: it validates the seed with `wasm-tools validate` and runs the Command with upstream Wasmtime, mounting sources, materialized bridge files, and output separately.
2. The guest emits C and one literal Clang argument per line. Translate guest paths into host paths and pass the arguments as an array to link `Stage A` (`tsukuyomi-stageA`). Cold checkouts invoke `scripts/dev-cli.sh`, which fetches `Stage A` via `nix build --no-link --no-update-lock-file --print-out-paths ..#tsukuyomi.stageA`.
3. By default, `nativeTools` builds the final `bin/tky`, `bin/tkyx`, and `bin/fsl-testgen-target-tky` directly from `Stage A` (2 stages), and `tsukuyomi` builds the statistics-enabled Command.
4. Opt-in `passthru.fixedPointCheck` (`nix build .#tsukuyomi.fixedPointCheck`) builds `Stage B` from `Stage A` and `Stage C` from `Stage B` with identical paths, `--no-cache`, and `--release`, then compares both the emitted C11 and the executables byte for byte.

## Reproduce the candidate

Use compiler and sources from `d5837ecddda147cb75beb0deff1f0f2a28889e78`, the matching native bridges and Binaryen 133. Keep the checkout path stable because contract diagnostics can contain source paths. Set `TOOLS` to the checkout containing these verification scripts and `TKY_BIN` to the matching native compiler. Run in the source checkout. Omit `--release` to keep guest RC counters enabled.

```sh
mkdir -p _build/wasm
export TKY_STD_DIR="$PWD/std"
TKY_WASM_OPT="$BINARYEN_133/bin/wasm-opt" "$TKY_BIN" build --no-cache --target wasm-cm --wasm-opt cmd/tky_wasm -o _build/wasm/candidate.wasm
sha256sum _build/wasm/candidate.wasm
TKY_VERIFY_WASM_PATH="$PWD/_build/wasm/candidate.wasm" \
TKY_VERIFY_WASM_PROJECT="$PWD/examples/wasm_cm_demo/core_sync_app" \
  "$TKY_BIN" test --no-sync --e2e "$TOOLS/toolchain/tests/wasm_command_verify"
```

Set `TKY_RT_INCLUDE_DIR` and `TKY_RT_LIB_PATH` to the runtime headers and archive before verification.
Only the program Core passes through Binaryen. The prelude and adapter stay intact.
The control must exit successfully and the injected leak must fail with `PERCEUS RC LEAK live_allocations=1`.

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
5. Update the local and Nix pins and [provenance](../docs/REFERENCES.md#wasm-bootstrap-seed) together. Check that both digests identify the same bytes. Repeat the cold builds and self-host checks before merging the promotion.
