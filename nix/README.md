# Native artifacts and binding generation

For native Linux builds the Nix sandbox, development shell and installed wrappers supply mold. Outside Nix, put `ld.mold` on `PATH` or set `CC="clang -fuse-ld=lld"`. A missing linker fails the build. Check the linked executable with `readelf -p .comment out` and look for the mold version. Darwin retains the system linker.

Run these commands at the repository root.

```sh
nix build .#bridges --out-link _build/bridges
nix build .#tsukuyomi --out-link _build/toolchain
nix develop
```

The first command produces `lib/`, `include/` and `bin/` from independent derivations in [bridges.nix](bridges.nix). Nix reuses store paths in other worktrees with identical inputs. The compiler package uses the same objects and archives when it builds the seed and compares the two self-hosted stages. Running `tkyx scripts/bootstrap.tkyx` installs the resulting wrappers under `_build/bin` and the Wasm compiler under `_build/wasm`.

## Linking

Declare package-owned inputs in `tky.pkg`.

```text
native_libs ["native_helper.o", "librust_helper.a"]
```

A bare filename resolves first in the package directory, then in the absolute directory named by `TKY_NATIVE_LIB_DIR`. Explicit relative paths resolve from the package. For project-specific generated adapters, pass `TKY_NATIVE_LIBS` as an ordered colon-separated list of absolute paths to objects and archives. The host linker receives them after the selected package libraries. `TKY_RT_LIB_PATH` names the runtime archive. The flake sets these paths and the runtime headers and Wasmtime runner for you. TypeScript applications also use `libtky_ibex.a` in the native library directory.

The CLI compiles Tsukuyomi code through C11. It rejects `c_sources` and missing link inputs. Build each external source in a host derivation and provide its object or archive. Foreign declarations that are unreachable from the program need no generated adapters. Changing the contents of a linked artifact invalidates output reuse even when its name stays the same. Package objects remain in the normal Tsukuyomi cache. Native builds for a different operating system fail before invoking a cross-linker. Wasm targets use the existing independent pipeline.

## Demos

```sh
nix build .#demo-advanced .#demo-ibex .#demo-go .#demo-kotlin --no-link
# On macOS
nix build .#demo-swift --no-link
```

Each demo runs as part of its derivation. See [examples.nix](examples.nix) for the inputs and [demo-bindings.sh](demo-bindings.sh) for the adapter compilers. For example, this emits only Go source, module metadata, a C adapter and its rename flags.

```sh
tky build --emit-bindings "$PWD/_build/bindings" examples/foreign_go_demo/go_fixtures
```

After the external build, [demo-link.sh](demo-link.sh) passes the resulting objects to `tky build`. Kotlin uses a JNI library and a Java launcher with the generated jar. Swift uses the host Swift runtime search path from `TKY_SWIFT_LIB_DIR`. Use `--emit-header` for a C ABI header and Tsukuyomi archive, or `--emit-go` for a reverse Go client.
