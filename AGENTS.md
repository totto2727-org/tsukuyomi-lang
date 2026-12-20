# Tsukuyomi

## Repository structure

- `cmd/`: CLI entrypoints (`cmd/tky`, `cmd/tkyx`, `cmd/tky_wasm`).
- `compiler/`: Self-hosted `.tky` compiler packages (`pkg`, `syntax`, `types`, `mir`, `prove`, `codegen_c`, `codegen_cranelift`, `codegen_wasm`, `wasm_cm`, `wasm_release`, `cache`, `check_lint`, `check_plugin`, `fmt`, `ide`, `tkyi`, `explain`, `lsp`, `tkyx`, `cli_driver`, `cf_deploy`, `db_cli`, `foreign_go`, `ui_plan`, `simd_opt`, `wasm_runner*`, `fsl_target`, `app_cli`).
- `crates/`: Native runtime and selective Rust/C bridge crates (`tky-runtime`, `tky-cranelift-bridge`, `tky-wasmtime-bridge`, `tky-sqlite-bridge`, `tky-ui-layout-bridge`, `tky-unkernel-bridge`, and optional `tky-ibex-bridge`).
- `bridges/`: Foreign C-ABI and host runtime bridges (`swift`, `kotlin`, `go`) and `WRAPPER_CODEGEN_SPEC.md`.
- `std/`: Bundled pure-`.tky` standard library packages plus `std/caseyard_guest_driver/guest_sys.c` and `std/vscode/host_bridge.mjs`.
- `specs/`: FSL 5 formal specifications, `.testplan.json` outputs, and `mn_scheduler_wakeup.tla`.
- `.ael/`: AEL architecture model (`kcl.mod`, `system.k`, `ael.lock`).
- `tools/`: Standalone tooling (`tools/fsl_testgen_target_tky`).
- `scripts/`: Executable `.tkyx` scripts (`bootstrap.tkyx`, `test.tkyx`, `test_e2e_checks.tkyx`, `test_lsp.tkyx`, `test_wasm_selfhost.tkyx`, `gen_compatibility_docs.tkyx`).
- `docs/`: Generated compatibility matrix (`COMPATIBILITY.md`, `compatibility/`) and pinned upstream SHAs (`REFERENCES.md`).
- `examples/`: Runnable demos and formal conformance proof suites (`examples/*_proof/`).
- `package.nix`, `flake.nix`, `flake.lock`: Reproducible Nix packaging and dev shell pinned to `nixpkgs` rev `048a61b1bf7f1d58f3103da0f7f4b2da8e5c261c`.

## Development commands

### Execution rules

- Run all tasks from the repository root.
- Run `vp install --frozen-lockfile` in a fresh worktree before invoking `vp check` or `vp run`.
- Set `TKY_STD_DIR`, `TKY_RT_INCLUDE_DIR`, `TKY_RT_LIB_PATH`, and `TKY_CRANELIFT_EMIT_BIN` when running `_build/bin/tky` directly outside `vp run` or the Nix wrapper.
- Wrap networked Nix commands with `with-auth-proxy` when running inside the AI auth-proxy environment.
- Run `ael lock` after changing `.ael/system.k` or anchored verifier files, and commit `.ael/` changes before running `vp run --no-cache check:ael` without `--yes`.

### Standard tasks

- `vp run ci` — Runs the full check and test pipeline (`check` and `test`).
- `vp run check` — Runs static checks (`check:js`, `check:rust`, `check:tky`, `check:ael`, `check:compat`).
- `vp run test` — Runs behavior tests (`test:rust`, `test:tky`).
- `vp check` — Formats and lints JS/TS/JSON/config files via Vite+ (static analysis).
- `vp run --no-cache check:ael` — Verifies AEL ownership, anchors, invariants, and lock freshness (static analysis).
- `vp run --no-cache check:compat` — Verifies `docs/COMPATIBILITY.md` and generated compatibility pages match source data.
- `./scripts/bootstrap.tkyx` — Runs the full cold bootstrap from Git history, verifies `stageA.c == stageB.c`, and emits `_build/wasm/tky.wasm`.
- `./scripts/test.tkyx` — Runs the full multi-gate Clippy, Cargo, compiler, E2E, LSP, Wasm self-host, and AEL verification suite.
- `nix eval .#packages.aarch64-darwin.default.drvPath` — Evaluates the Tsukuyomi Nix package derivation without building.
- `nix flake show --no-write-lock-file` — Lists flake outputs without mutating `flake.lock`.

## Architecture

### Core invariants

- Link optional native bridges (`tky-sqlite-bridge`, `tky-ui-layout-bridge`, `tky-unkernel-bridge`, `tky-wasmtime-bridge`, `tky-ibex-bridge`, Swift/Kotlin/Go bridges) selectively only when imported; keep them out of `libtky_rt.a` and pure `tky.wasm` builds.
- Keep Perceus atomic reference counting leak-free (`live_allocations == 0`) across native, Cranelift, Wasmtime, and foreign bridge executions.
- Keep proof-guided MIR optimization (`compiler/mir/pgo.tky`) fail-closed: preserve full runtime checks for unproven, aliased, or budget-exceeded sites.
- Keep the Wasm backend split into three explicit targets (`wasm-core [--asyncify]`, `wasm-jspi`, `wasm-cm`) with no bare `--target wasm` alias, and keep linting and formatting unified under `tky check [--fix]`.
- Compose Effect Layers sequentially through `.pipe(Layer.provideMerge(...))` chains.
- Do not add lint-suppression attributes or shell heredocs; fix root causes instead.
- Keep `.ael/ael.lock` free of volatile CLI driver paths (`cmd/tky/`, `cmd/tky_wasm/`, `compiler/cli_driver/`, `scripts/`, `examples/ide_info_explain_demo/`) in `verifier_files`.
- Keep `CLAUDE.md` as the relative symlink `CLAUDE.md -> AGENTS.md`.

## Development tools

- **Vite+ (`vp`)**: Task runner, formatter, and Oxlint/type-check frontend configured in `vite.config.ts`.
- **AEL (`ael`)**: Deterministic architecture and lock verifier driven by `.ael/kcl.mod`, `.ael/system.k`, and `.ael/ael.lock` (`AEL_NO_DAEMON=1`).
- **Nix Flakes**: Reproducible toolchain and bridge builder pinned to `NixOS/nixpkgs` rev `048a61b1bf7f1d58f3103da0f7f4b2da8e5c261c`.
- **FSL / `fsl-testgen-target-tky`**: Formal specification checker and conformance test generator for `specs/**/*.fsl`.

## Task-specific documentation

- Cold bootstrap, `langBridgeSha`, or `tky.wasm` Wasmtime seed execution: [BOOTSTRAP.md](BOOTSTRAP.md).
- Ecosystem compatibility matrix or regeneration: [docs/COMPATIBILITY.md](docs/COMPATIBILITY.md).
- Pinned upstream commit SHAs and toolchain versions: [docs/REFERENCES.md](docs/REFERENCES.md).
- Runtime formal verification evidence: [specs/VERIFICATION_REPORT.md](specs/VERIFICATION_REPORT.md).
- Foreign wrapper codegen ABI and `IBSL v1` layout: [bridges/WRAPPER_CODEGEN_SPEC.md](bridges/WRAPPER_CODEGEN_SPEC.md).

_This AGENTS.md was generated from the [write-agents-md skill](https://github.com/totto2727-org/agent/blob/main/plugins/totto2727-documentation/skills/write-agents-md/SKILL.md) and [AGENTS template](https://github.com/totto2727-org/agent/blob/main/plugins/totto2727-documentation/skills/write-agents-md/assets/template.md.jinja)._
