# Workspace builds and distribution

## Develop in a checkout

Nix supplies dependencies. Run the compiler in the checkout so its cache survives across commands.

```sh
with-auth-proxy nix develop
bash scripts/dev.sh dev
(cd toolchain && tky check .)
tky build --backend c examples/advanced_demo
```

The shell puts `toolchain/_build/bin` on PATH. [dev-cli.sh](../scripts/dev-cli.sh) selects the initial compiler in this order.

1. An explicit executable at `TKY_BOOTSTRAP_CLI`.
2. The existing `toolchain/_build/bin/tky`, then an executable `TKY_BIN` or a `tky` on PATH.
3. A local WASI Command at `TKY_COMMAND_SEED` or the fixed-output seed at `.#seed` (from `toolchain/`, `..#seed`). Until publication, provide the [verified local Command](../toolchain/BOOTSTRAP.md#seed-input) or a native CLI. The bootstrap script validates the pinned digest before Wasmtime emits C and Clang links the initial executable in a temporary workspace directory.

From `toolchain/`, the selected CLI runs `tky build --backend c cmd/tky`. The newly built CLI compiles `cmd/tkyx` and `cmd/fsl_testgen_target_tky`. All three use stable outputs under `toolchain/_build/dev/tools`. Only after all three succeed does the script replace the executables in `toolchain/_build/bin`. Run it again after source changes. Use one checkout per concurrent build.

For a scoped check from the repository root, run `bash scripts/dev.sh packages toolchain/compiler/json toolchain/compiler/diag`. Pass repository-relative directories containing `tky.pkg`. This replaces only `toolchain/_build/bin/tky` and runs each package's check and tests from `toolchain/`.

The default caches are `toolchain/_build/cache` and `toolchain/_build/tkyx-cache`. Leave parallelism automatic or set `TKY_JOBS` according to available resources. To regenerate independently, use another checkout or new cache directories.

```sh
mkdir -p toolchain/_build
fresh=$(mktemp -d "$PWD/toolchain/_build/independent.XXXXXXXX")
TKY_CACHE_DIR="$fresh/compiler" TKYX_CACHE_DIR="$fresh/scripts" bash scripts/dev.sh dev
```

## Distribution

`nix build` produces the release bundle. `nix build .#tsukuyomi` and the explicit [bootstrap installer](../toolchain/scripts/bootstrap.tkyx) verify the Stage B/C fixed point and generate the distributed WASI Command. The default, `tky` and `tkyx` flake apps run the distribution. Use the local executables for development. Reserve a full Nix release build for the distribution itself or an explicit compiler benchmark.

## Checks and apps

Run `bash scripts/dev.sh ci` for the VM-free suite. The dispatcher enters a dependency shell as needed and prepares the workspace tools once per invocation. `nix run .#check-tky` and the other launchers below use the same script. These gates run against the working tree. `nix flake check --no-build` evaluates the flake and does not run these tests.

| Command | Result |
| --- | --- |
| `nix run .#check` | All six checks below |
| `nix run .#check-js` | Formatting, lint, Node syntax and tests, Effect import and compatibility JSON parsing |
| `nix run .#check-rust` | Workspace formatting and strict Clippy on the workspace and Ibex bridge |
| `nix run .#check-tky` | `tky check .` and compile the test and QA scripts with `--help` |
| `nix run .#check-prove` | FSL target protocol check and read-only proofs for the root, `std/ui` and `examples/advanced_demo` |
| `nix run .#check-ael` | Architecture and lock verification without a daemon |
| `nix run .#check-compat` | Generated compatibility documents and invalid-slug regression test |
| `nix run .#test` | Both test groups below |
| `nix run .#test-rust` | Workspace and bridge tests with locked Cargo dependencies and the live VM snapshot excluded |
| `nix run .#test-tky` | Read-only test sync, compiler tests, VS Code and LSP verification, demos and host bindings, including Swift on macOS |
| `nix run .#fix` | Apply Oxlint fixes and Oxfmt in the checkout, then check the result |
| `nix run .#test-e2e-qa` | Extended host QA |
| `nix run .#test-e2e-vm` | Isolated VM QA, with a skip message if VM support is unavailable |
| `nix run .#docs-api` | Generate the API reference locally |
| `nix run .#docs-build` | Rebuild `docs/site/_site` with local URL and mount settings |
| `nix run .#docs-deploy -- --dry-run` | Validate the workspace build with Wrangler. Omit `--dry-run` only to publish. |

Use `nix develop .#ci` to include the JDK, Kotlin and the platform-specific test tools. The lighter `tools` shell covers the JS and AEL checks.
Run `nix run .#setup-js` before you run Node demos or the VS Code test directly.
This creates an ignored `node_modules/effect` link and checks the installed version without replacing existing packages.
The JS checks, site builds and host QA prepare Effect automatically. The VS Code extension keeps its own manifest and language client.

The isolated VM app uses the packaged bridge and Zig. For a fresh machine, build the pinned guest image and supply its path explicitly.

```sh
guest=$(nix build --no-link --print-out-paths github:totto2727-org/unkernel-nixos/a42037596628c8487d413bf12d46b7b68cbb2034#nixos-kw-init-slim)
TKY_VM_EROFS_PATH="$guest/nixos.erofs" nix run .#test-e2e-vm
```

Check for the final seven-probe success message. A `SKIP` means the VM suite did not run.

## Native artifacts and binding generation

For native Linux builds the Nix sandbox, development shell and installed wrappers supply mold. Outside Nix, put `ld.mold` on `PATH` or set `CC="clang -fuse-ld=lld"`. A missing linker fails the build. Check the linked executable with `readelf -p .comment out` and look for the mold version. Darwin retains the system linker.

The dependency shells set the runtime, include and bridge paths from [bridges.nix](bridges.nix). To prepare those paths separately, run `nix build .#bridges --out-link toolchain/_build/bridges`. Nix can reuse each bridge derivation across worktrees. The workspace runners read the environment first and support the traditional link as a fallback.

## Linking

Declare package-owned inputs in `tky.pkg`.

```text
native_libs ["native_helper.o", "librust_helper.a"]
```

A bare filename resolves first in the package directory, then in the absolute directory named by `TKY_NATIVE_LIB_DIR`. Explicit relative paths resolve from the package. For project-specific generated adapters, pass `TKY_NATIVE_LIBS` as an ordered colon-separated list of absolute paths to objects and archives. The host linker receives them after the selected package libraries. `TKY_RT_LIB_PATH` names the runtime archive. The flake sets these paths and the runtime headers and Wasmtime CLI for you. TypeScript applications also use `libtky_ibex.a` in the native library directory.

The CLI compiles Tsukuyomi code through C11. It rejects `c_sources` and missing link inputs. Build each external source in a host derivation and provide its object or archive. Foreign declarations that are unreachable from the program need no generated adapters. Changing the contents of a linked artifact invalidates output reuse even when its name stays the same. Package objects remain in the normal Tsukuyomi cache. Native builds for a different operating system fail before invoking a cross-linker. Wasm targets use the existing independent pipeline.

## Demos

```sh
bash scripts/dev.sh demo-advanced demo-ibex demo-go demo-kotlin
# On macOS
bash scripts/dev.sh demo-swift
```

Each demo runs from `toolchain/_build/demos`. See [demo.sh](demo.sh) for the inputs and [demo-bindings.sh](demo-bindings.sh) for the adapter compilers. For example, this emits only Go source, module metadata, a C adapter and its rename flags.

```sh
tky build --emit-bindings "$PWD/toolchain/_build/bindings" toolchain/tests/foreign_go_demo/go_fixtures
```

After the external build, [demo-link.sh](demo-link.sh) passes the resulting objects to `tky build`. Kotlin uses a JNI library and a Java launcher with the generated jar. Swift uses the host Swift runtime search path from `TKY_SWIFT_LIB_DIR`. Use `--emit-header` for a C ABI header and Tsukuyomi archive, or `--emit-go` for a reverse Go client.

## Select checks for a change

Run the selector at the repository root. Stage new files first. The selector compares the tracked working tree with the specified base commit. Use the merge base for a feature branch.

```sh
python3 -B scripts/test_verify.py
python3 scripts/verify.py --mode affected --base "$(git merge-base HEAD origin/main)"
python3 scripts/verify.py --mode integration --base HEAD^
python3 scripts/verify.py --mode release
```

Run each row on the indicated OS at the same revision. Pass the selected names to one invocation, for example `with-auth-proxy bash scripts/dev.sh verify check-compat check-js`. CI uses this command with the selected targets. The release plan selects the two full test suites. It leaves distribution generation to the explicit release step.

- Use `affected` for routine changes. Documentation and architecture edits select individual checks. The `ci-tky` target includes the compiler, downstream tests, proofs, JavaScript, architecture and compatibility checks. It omits the independent Cargo checks and tests.
- Use `integration` for a merged change. macOS runs `ci`. Linux runs the affected checks for platform-sensitive changes, including linking, bridges and Nix. Only known portable paths can omit Linux. Missing history, an empty diff or an unknown path selects both full suites.
- Before a formal release, run `release` and require successful `ci` builds on macOS and Linux for the exact release commit. Keep the separate bootstrap, host and VM procedures where required.

The selector prints a plan. It does not start a build. The `--matrix` option emits compact JSON for automation.

Pull requests use the affected plan. Merge queues and pushes to main use the integration plan. Start the CI workflow manually at the release revision to run the release plan. The required `check` job succeeds only after every selected build succeeds.

## Check native bootstrap inputs

Stage the files you want to check. Run `with-auth-proxy python3 -B scripts/test_native_inputs.py` at the repository root with the locked Nix inputs cached locally. The script evaluates temporary copies of the Git index for macOS and Linux without building either toolchain.

The native bootstrap excludes regular `*_test.tky` and `*_wbtest.tky` files. The distribution retains the full standard library, including its tests. Changes to standard library tests update the distribution source and remain visible to workspace tests. Changes to implementation files also invalidate the native compiler. Run `python3 -B scripts/test_dev_inputs.py` to check both hosts’ complete dependency closures without building any compiler. Run `python3 -B scripts/test_dev.py` to exercise workspace dispatch and cold and warm bootstrap selection with local fixtures.
