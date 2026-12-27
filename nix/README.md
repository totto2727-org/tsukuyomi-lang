# Workspace builds and distribution

## Develop in a checkout

Nix supplies dependencies. Run the compiler in the checkout so its cache survives across commands.

```sh
with-auth-proxy nix develop
bash scripts/dev.sh dev
(cd toolchain && tky check .)
tky build examples/advanced_demo
```

The shell puts `toolchain/_build/bin` on PATH. [dev-cli.sh](../scripts/dev-cli.sh) selects the initial compiler in this order.

1. An explicit executable at `TKY_BOOTSTRAP_CLI`.
2. The existing `toolchain/_build/bin/tky`, then an executable `TKY_BIN` or a `tky` on PATH.
3. A local WASI Command at `TKY_COMMAND_SEED` or the pinned `seedWasm` built into `stageA` (`nix build --no-link --no-update-lock-file --print-out-paths ..#tky.stageA` from `toolchain/`). `toolchain/package.nix` decompresses and verifies the `.wasm.zst` seed before Wasmtime emits LLVM IR units and `hermetic-llvm 23.1.8` (`llvm-as`, `llc`, `ld.lld` / `ld64.lld`) links `Stage A`.

From `toolchain/`, the selected CLI runs `tky build cmd/tky`. The newly built CLI compiles `cmd/tkyx` and `cmd/fsl_testgen_target_tky`. All three use stable outputs under `toolchain/_build/dev/tools`. Only after all three succeed does the script replace the executables in `toolchain/_build/bin`. Run it again after source changes. Use one checkout per concurrent build.

For a scoped check from the repository root, run `bash scripts/dev.sh packages toolchain/compiler/json toolchain/compiler/diag`. Pass repository-relative directories containing `tky.pkg`. This replaces only `toolchain/_build/bin/tky` and runs each package's check and tests from `toolchain/`.

The default caches are `toolchain/_build/cache` and `toolchain/_build/tkyx-cache`. Leave parallelism automatic or set `TKY_JOBS` according to available resources. To regenerate independently, use another checkout or new cache directories.

```sh
mkdir -p toolchain/_build
fresh=$(mktemp -d "$PWD/toolchain/_build/independent.XXXXXXXX")
TKY_CACHE_DIR="$fresh/compiler" TKYX_CACHE_DIR="$fresh/scripts" bash scripts/dev.sh dev
```

## Distribution

`nix build .#tky` produces the 2-stage core release bundle (`seedWasm -> Stage A -> bin/tky` and `tky.wasm`) without Node, Effect, Rolldown, `vp`, `wrangler`, `clang`, or `binaryen`. Optional packages `nix build .#tky-cf` (`miniflare` + `workerd`, zero `vp`/`wrangler`) and `nix build .#tky-web` (`rolldown` + `effect` + `nodejs`) wrap `tky` independently. External flakes use `overlays.tky` and explicit `packages.<system>.tky`, `tky-cf`, or `tky-web` (`packages.default` and `apps.default` are removed). Run `nix build .#tky.fixedPointCheck` explicitly to verify the opt-in Stage C/D byte-identical LLVM IR, bitcode, and binary fixed point. The `tky` and `tkyx` flake apps run the core distribution. Use the local executables for development. Reserve a full Nix release build for the distribution itself or an explicit compiler benchmark.

## Test selection

Run these commands from the repository root. The first command prepares the checkout tools. Run the package commands in the dependency shell.

```bash
bash scripts/dev.sh dev
nix develop .#ci
cd toolchain
tky test --no-sync std/compress
tky test --e2e --no-sync std/compress
tky test --all --no-sync std/compress
cd ..
bash scripts/dev.sh ci workspace-test
bash scripts/dev.sh test-e2e
```

In all three modes, a path containing `tky.pkg` selects only that package. A directory without a manifest selects the packages below it. From `toolchain/`, use `.` for all toolchain packages once. Imports still supply implementation code and types. Tests outside the selection are never discovered, synchronized, generated or run.

For a focused unit run, use `bash scripts/dev.sh packages toolchain/compiler/cli_driver` from the repository root. Append `toolchain/compiler/foreign_emit` to test the emitter too. Neither package needs the live Swift test for this task. Select it explicitly with `tky test --e2e --no-sync compiler/foreign_emit` from `toolchain/`.

The first package command runs unit cases. The second runs only files that end in `_e2e_test.tky` or `_e2e_wbtest.tky`. The third selects both sets once. Keep E2E helpers in the E2E files. Give them unique names so that both sets can compile together. Use the regular test suffixes for direct calls and tests with a substitute Layer. The E2E-only mode does not synchronize or synthesize unit tests.

The `ci`, `ci-tky`, `test`, `workspace-test` and `packages` tasks run without live scenarios. Use `test-compat` to test the slug validator directly. Run `bash scripts/dev.sh check-compat` explicitly to compare generated files with their inputs. Use `test-e2e` for the same document check, the invalid-slug CLI diagnostic, toolchain cases, external projects, host bridges, demos and editor integration. It can run commands, use the network and access the clipboard. Select the E2E input on a manual CI run for the release matrix. Pull requests, pushes and merge queues do not select it. Keep the [distribution checks](../toolchain/BOOTSTRAP.md) separate.

The combined `ci workspace-test` run selects the slug package and the toolchain root once, then adds the `examples/parallel_demo` directory. The E2E task selects the toolchain root and six external packages. Both `examples/domain_sql_ai_demo` and its `wasm` child have manifests, so the task names them separately. When adding an external E2E package, update the list in `scripts/dev.tkyx` and run `(cd toolchain && tky test --no-sync --e2e tests/repo_verify)`.

For an isolated VM snapshot test, set `CASEYARD_UNKERNEL_EROFS` to the guest image and run `bash scripts/dev.sh test-e2e-snapshot` on a VM-capable host. The separate `test-e2e-vm` task runs defensive QA.

### Audit macOS native runners

Run the following commands from `toolchain/` in the dependency shell. Use an empty log for each invocation. The library records events only in processes named `tky_test_runner*`. Compiler, linker and runner startup are separate from calls inside a test. The audit is an observation tool. It does not block a call.

```bash
zig build-lib -dynamic -O ReleaseSafe -lc ../scripts/runner_audit.zig -femit-bin=_build/runner-audit.dylib
export TKY_RUNNER_AUDIT="$PWD/_build/runner.audit"
: > "$TKY_RUNNER_AUDIT"
DYLD_INSERT_LIBRARIES="$PWD/_build/runner-audit.dylib" _build/bin/tky test --timings --no-sync .
awk '$2 == "start" {starts++; next} {print; hits++} END {exit (!starts || hits > 0)}' "$TKY_RUNNER_AUDIT"
```

Require a successful test command and a start record for every native batch. Compare the starts with the timing report. An empty log gives no evidence. The interposed functions cover spawn, execve, system, socket, connect and address resolution. A call can enter more than one hook. Do not count hooks as distinct processes. A direct system call or an uninstrumented binary can bypass this observation. Use `--e2e std/compress` as a positive process control. Keep audit output outside the input tree for fixed-input runs.

## Checks and apps

Run `bash scripts/dev.sh ci` for the unit and static checks. The dispatcher enters a dependency shell as needed and prepares the workspace tools once per invocation. `nix run .#check-tky` and the other launchers below use the same script. These gates run against the working tree. `nix flake check --no-build` evaluates the flake and does not run these tests.

| Command | Result |
| --- | --- |
| `nix run .#check` | All six checks below |
| `nix run .#check-js` | Standalone `oxfmt --check`, `oxlint --deny-warnings`, and Node site/VS Code tests |
| `nix run .#check-rust` | Workspace formatting and strict Clippy on the workspace and Ibex bridge |
| `nix run .#check-tky` | `tky check .` and compile the workspace script with `--help` |
| `nix run .#check-prove` | FSL target protocol check and read-only proofs for the root, `std/ui` and `examples/advanced_demo` |
| `nix run .#check-ael` | Architecture and lock verification without a daemon |
| `nix run .#check-compat` | Explicit generated-document freshness check. The live invalid-slug diagnostic runs in `test-e2e` |
| `nix run .#test-compat` | Unit tests for the category slug validator |
| `nix run .#test` | Both test groups below |
| `nix run .#test-rust` | Workspace and bridge tests with locked Cargo dependencies and the live VM snapshot excluded |
| `nix run .#test-tky` | Read-only test sync and unit cases |
| `nix run .#fix` | Apply `oxfmt --write` and `oxlint --fix --deny-warnings` |
| `nix run .#fmt-js` | Apply `oxfmt --write` and `oxlint --fix --deny-warnings` |
| `nix run .#test-e2e-qa` | Extended host QA |
| `nix run .#test-e2e-vm` | Isolated VM QA, with a skip message if VM support is unavailable |
| `nix run .#docs-api` | Generate the API reference locally |
| `nix run .#docs-build` | Rebuild `docs/site/_site` with local URL and mount settings |
| `nix run .#docs-deploy -- --dry-run` | Validate the generated Build Output v1 tree with `cf deploy --prebuilt --dry-run`. Omit `--dry-run` only to publish. |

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

Native and Wasm32 builds use `clang`-free `hermetic-llvm 23.1.8` (`ld.lld` on Linux, `ld64.lld` on Darwin, `wasm-ld` on Wasm32) with zero external `clang`, `mold`, or `wasm-opt`/Binaryen dependency. `--release` defaults to ThinLTO (`R2 + C2`); pass `--no-lto` for non-LTO `.o` release compilation.

The dependency shells set the runtime, include and bridge paths from [bridges.nix](bridges.nix). To prepare those paths separately, run `nix build .#tky.bridgeBundle --out-link toolchain/_build/bridges`. Nix distributes `.bc`-only runtime and bitcode-embedded bridge archives (`libtky_rt.bc`, `libtky_rt_wasm32.bc`, and Rust `.a` archives), expanded lazily on first non-LTO build via `llvm-ar xN` with a header-magic guard.

## Linking

Declare package-owned inputs in `tky.pkg`.

```text
native_libs ["native_helper.o", "librust_helper.a"]
```

A bare filename resolves first in the package directory, then in the absolute directory named by `TKY_NATIVE_LIB_DIR`. Explicit relative paths resolve from the package. For project-specific generated adapters, pass `TKY_NATIVE_LIBS` as an ordered colon-separated list of absolute paths to objects and archives. The host linker receives them after the selected package libraries. `TKY_RT_LIB_PATH` names the runtime archive. The flake sets these paths and the runtime headers and Wasmtime CLI for you. TypeScript applications also use `libtky_ibex.a` in the native library directory.

The CLI compiles Tsukuyomi code directly through LLVM IR (`codegen_llvm` / `codegen_llvm_rt`). It rejects `c_sources` and missing link inputs. Build each external source in a host derivation and provide its object or archive. Foreign declarations that are unreachable from the program need no generated adapters. Changing the contents of a linked artifact invalidates output reuse even when its name stays the same. Package objects remain in the normal Tsukuyomi cache. Native builds for a different operating system fail cleanly. Wasm targets (`wasm-jspi`, `wasm-cm`) share the same LLVM IR pipeline via `wasm32-unknown-unknown` and `wasm-ld`.

## Demos

```sh
bash scripts/dev.sh demo-advanced demo-ibex demo-go demo-kotlin
# On macOS
bash scripts/dev.sh demo-swift
```

Each demo runs from `toolchain/_build/demos`. See [demo.tkyx](demo.tkyx) for the inputs and [demo-bindings.tkyx](demo-bindings.tkyx) for the adapter compilers. For example, this emits only Go source, module metadata, a C adapter and its rename flags.

```sh
tky build --emit-bindings "$PWD/toolchain/_build/bindings" toolchain/tests/foreign_go_demo/go_fixtures
```

After the external build, [demo-link.tkyx](demo-link.tkyx) passes the resulting objects to `tky build`. Kotlin uses a JNI library and a Java launcher with the generated jar. Swift uses the host Swift runtime search path from `TKY_SWIFT_LIB_DIR`. Use `--emit-header` for a C ABI header and Tsukuyomi archive, or `--emit-go` for a reverse Go client.

## Select checks for a change

Run the selector at the repository root. Stage new files first. The selector compares the tracked working tree with the specified base commit. Use the merge base for a feature branch.

```sh
(cd toolchain && tky test --no-sync tests/repo_verify)
bash scripts/dev.sh plan --mode affected --base "$(git merge-base HEAD origin/main)"
bash scripts/dev.sh plan --mode integration --base HEAD^
bash scripts/dev.sh plan --mode release
```

Run each row on the indicated OS at the same revision. Pass the selected names to one invocation, for example `with-auth-proxy bash scripts/dev.sh verify test-compat check-js`. CI uses this command with the selected targets. The release plan selects `ci test-e2e` on both hosts. It leaves distribution generation to the explicit release step.

- Use `affected` for routine changes. Documentation and architecture edits select individual checks. The `ci-tky` target includes the compiler, downstream tests, proofs, JavaScript, architecture and compatibility checks. It omits the independent Cargo checks and tests.
- Use `integration` for a merged change. macOS runs `ci`. Linux runs the affected checks for platform-sensitive changes, including linking, bridges and Nix. Only known portable paths can omit Linux. Missing history, an empty diff or an unknown path selects both full suites.
- Before a formal release, run `release` and require successful `ci test-e2e` runs on macOS and Linux for the exact release commit. Keep the separate bootstrap, host and VM procedures where required.

The selector prints a plan. It does not start a build. The `--matrix` option emits compact JSON for automation.

Pull requests use the affected plan. Merge queues and pushes to main use the integration plan. Start the CI workflow manually at the release revision and select the E2E input to run the release plan. The required `check` job succeeds only after every selected build succeeds.

## Check native bootstrap inputs

Stage the files you want to check. Run `(cd toolchain && with-auth-proxy tky test --no-sync --e2e tests/nix_inputs_verify)` with the locked Nix inputs cached locally. The E2E suite evaluates temporary copies of the Git index for macOS and Linux without building either toolchain.

The native bootstrap excludes regular `*_test.tky` and `*_wbtest.tky` files. The distribution retains the full standard library, including its tests. Changes to standard library tests update the distribution source and remain visible to workspace tests. Changes to implementation files also invalidate the native compiler. The same `tests/nix_inputs_verify` suite checks both hosts’ complete dependency closures without building any compiler. Run `(cd toolchain && tky test --no-sync --e2e tests/repo_verify)` to exercise workspace dispatch and cold and warm bootstrap selection with local fixtures.
