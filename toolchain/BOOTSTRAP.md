# Bootstrapping Tsukuyomi (`tky`) from Cold Source

Tsukuyomi is a **100% self-hosted compiler** written in `.tky` (`compiler/*` + `cmd/*`).

## Seed input

Cold builds bootstrap from a `zstd`-compressed WASI 0.2 Command seed (`tky.wasm.zst`, compressed target `< 25 MiB`) emitted directly by `codegen_llvm` with zero `clang` or `wasm-opt`/Binaryen dependency. `toolchain/package.nix` decompresses the seed, verifies the SHA-256 digest of the raw `.wasm` against `rawWasmSha256`, and validates the component with `wasm-tools validate` before running Stage A.

See [seed provenance](../docs/REFERENCES.md#wasm-bootstrap-seed) for exact seed URLs, commits, byte sizes, SHA-256 digests, and Nix SRIs.

For local verification with a custom WASI Command seed (raw `.wasm` or `.wasm.zst`):

```sh
export TKY_COMMAND_SEED="$PWD/toolchain/_build/wasm/tky.wasm"
nix build --impure --expr '
  let flake = builtins.getFlake (toString ./.);
  in flake.packages.${builtins.currentSystem}.tsukuyomi.override {
    seedWasm = builtins.path {
      path = builtins.getEnv "TKY_COMMAND_SEED";
      name = "tky-command.wasm";
    };
  }'
```

## Native dependencies

[The Nix bridge bundle](../nix/README.md) supplies `.bc`-only runtime and bridge archives (`libtky_rt.bc`, `libtky_rt_wasm32.bc`, and bitcode-embedded Rust `.a` archives) alongside headers. `hermetic-llvm 23.1.8` (`toolchain/std/nix/hermetic-llvm-noclang.nix`, re-exported via `nix/packages/hermetic-llvm-noclang.nix`) provides `llvm-as`, `opt`, `llc`, `llvm-ar`, `ld.lld`, `ld64.lld`, and `wasm-ld` with zero `clang` or `binaryen` in runtime closures.

## First local build

For everyday work, enter the dependency shell and build the current sources directly.

```sh
with-auth-proxy nix develop
bash scripts/dev.sh dev
(cd toolchain && tky check .)
```

Set `TKY_BOOTSTRAP_CLI` to a compatible native executable or reuse `toolchain/_build/bin/tky`. Without a native CLI, set `TKY_COMMAND_SEED` to a verified Command seed or let `scripts/dev-cli.sh` obtain `Stage A` from the pinned `seedWasm`.

## Distribution verification

Use `with-auth-proxy nix build .#tsukuyomi -L` to build the default 2-stage distribution (`seedWasm -> Stage A -> bin/tky` and `share/tsukuyomi/wasm/tky.wasm`). Run `with-auth-proxy nix build .#tsukuyomi.fixedPointCheck -L` explicitly to verify the byte-identical Stage C/D LLVM IR, bitcode, and binary fixed point. Normal checks use `bash scripts/dev.sh ci`.

## Stage A, 2-stage default, and opt-in fixed point

1. Build the `.bc`-only runtime and bridge bundle and `hermetic-llvm 23.1.8`. `toolchain/package.nix` validates `seedWasm` with `wasm-tools validate` and runs the Command with upstream Wasmtime, mounting sources, materialized bridge files, and output separately.
2. The guest runs `lang llvm emit --out-dir /out/units --triple <triple> --emit-link-args /out/link.args /src/cmd/tky`. The host assembles each emitted `.ll` unit in parallel with `llvm-as` and `llc -O0 -filetype=obj` (`-relocation-model=pic` on Linux), compiles `libtky_rt.bc` with `llc -O0`, and links `Stage A` directly with `ld.lld` (Linux) or `ld64.lld` (Darwin).
3. By default, `nativeTools` builds a `-O0` bootstrap compiler from `Stage A`, builds release `bin/tky`, `bin/tkyx`, and `bin/fsl-testgen-target-tky` (`R2 + C2` ThinLTO), and `tsukuyomi` builds the WASI 0.2 Command `share/tsukuyomi/wasm/tky.wasm` and runs `tests/wasm_command_verify`.
4. Opt-in `passthru.fixedPointCheck` (`nix build .#tsukuyomi.fixedPointCheck`) builds `Stage B` from `Stage A`, `Stage C` from `Stage B`, and `Stage D` from `Stage C` with `--no-cache --release`, emits `stageC.ll` / `stageD.ll` and `stageC.bc` / `stageD.bc` via `llvm-as`, and verifies byte-identical `.ll`, `.bc`, and `bin/tky`.

## Reproduce the WASI Command

Run from `toolchain/` with `TKY_STD_DIR`, `TKY_LLVM_BIN_DIR`, `TKY_RT_INCLUDE_DIR`, `TKY_RT_LIB_PATH`, `TKY_LLVM_WASM_RT_BC`, `TKY_WASM_TOOLS`, `TKY_WASMTIME`, and `TKY_WASI_COMMAND_ADAPTER` configured (the Nix shell provides all of them):

```sh
mkdir -p _build/wasm
"$TKY_BIN" build --no-cache --release --target wasm-cm cmd/tky_wasm -o _build/wasm/tky.wasm
sha256sum _build/wasm/tky.wasm
zstd -19 -f _build/wasm/tky.wasm -o _build/wasm/tky.wasm.zst
TKY_VERIFY_WASM_PATH="$PWD/_build/wasm/tky.wasm" \
TKY_VERIFY_WASM_PROJECT="$PWD/examples/wasm_cm_demo/core_sync_app" \
  "$TKY_BIN" test --no-sync --e2e "$PWD/tests/wasm_command_verify"
```

The control must exit successfully and the injected leak must fail with `PERCEUS RC LEAK live_allocations=1`.

## Strict two-commit bridge

Use exactly two source commits for additions, breaking changes, and removals in syntax, types, builtins, capabilities, `std/` APIs, and the `tky_rt` runtime ABI.
Every commit must independently pass the cold two-stage self-host build and fixed-point comparison.
The final source must contain no compatibility code for the old form.

### Commit 1 — Support both forms and promote the bridge seed

1. Keep the compiler and `std/` sources compatible with the current seed.
2. Add temporary support for both forms in the affected parser, type checker, code generator, standard library, and runtime.
3. Verify the build from the current seed and run the Command verification suite.
4. Compress `tky.wasm` to `tky.wasm.zst` (`zstd -19`, `< 25 MiB`) and [promote the bridge seed](#promote-a-seed) before starting commit 2.

### Commit 2 — Migrate all uses, remove the bridge, and promote the final seed

1. Rewrite the compiler and `std/` sources to use the new form.
2. In this same commit, delete the old syntax, API entries, runtime functions, and all temporary compatibility paths.
3. Build the new source with the bridge seed from commit 1.
4. Compress `tky.wasm` to `tky.wasm.zst` (`zstd -19`, `< 25 MiB`), [promote the final seed](#promote-a-seed), and verify byte-identical Stage C/D `.ll`, `.bc`, and `bin/tky` fixed-point equality on the final pinned commit.

## Promote a seed

Apply this procedure after each of the two commits.

1. Record the full source commit H for this promotion.
2. Build `tky.wasm` from H, run `tests/wasm_command_verify`, and confirm zero live allocations.
3. Publish the compressed `tky.wasm.zst` under a new immutable version V (`--set-latest false` while keeping earlier seeds intact). Record the distribution commit D.
4. Verify both the versioned CDN URL and the D-pinned raw mirror independently with `nix store prefetch-file --json`.
5. Update `toolchain/package.nix` (`urls`, `hash`, `rawWasmSha256`) and [provenance](../docs/REFERENCES.md#wasm-bootstrap-seed) together.
