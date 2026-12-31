# Tsukuyomi

## Repository structure

- `toolchain/cmd/`: CLI entrypoints (`toolchain/cmd/tky`, `toolchain/cmd/tkyx`, `toolchain/cmd/tky_wasm`).
- `toolchain/compiler/`: Self-hosted `.tky` compiler packages (`pkg`, `syntax`, `types`, `mir`, `prove`, `docgen`, `codegen_llvm`, `codegen_llvm_rt`, `wasm_cm`, `wasm_glue`, `cache`, `check_lint`, `check_plugin`, `fmt`, `ide`, `tkyi`, `explain`, `lsp`, `tkyx`, `cli_driver`, `cf_deploy`, `db_cli`, `foreign_go`, `ui_plan`, `simd_opt`, `wasm_runner*`, `fsl_target`, `app_cli`).
- `toolchain/crates/`: Core runtime and compiler-level bridges (`tky-runtime`, build-only `tky-wasmtime-bridge`, on-demand `tky-ibex-bridge`).
- `toolchain/std/bridges/` & `toolchain/std/wasm-components/`: `std`-owned Rust native bridges and Wasm Component providers, exposed individually via `toolchain/std/flake.nix`.
- `toolchain/bridges/`: Foreign C-ABI/host bridges (`swift`, `kotlin`, `go`) and `WRAPPER_CODEGEN_SPEC.md`.
- `toolchain/std/`: Pure-`.tky` standard library packages with co-located `*.fsl`, tests, and `README.md` (plus `toolchain/std/hot_reload/hot_reload_native.zig`, `toolchain/std/sandbox_guest_driver/guest_sys.zig`, `toolchain/std/vscode/host_bridge.mjs`).
- `toolchain/specs/`: Whole-repository runtime specs (`runtime_fiber_lifecycle.fsl`, `runtime_perceus_rc.fsl`, `mn_scheduler_wakeup.{tla,cfg}`), `testplans/`, and `VERIFICATION_REPORT.md`.
- `.ael/`, `projects/cli/`, `toolchain/scripts/`, `toolchain/tests/`, `toolchain/qa/`, `projects/vscode/`, `docs/`, `examples/`: Architecture lock model, `toolchain/cmd/fsl_testgen_target_tky`, executable `.tkyx` scripts, opt-in QA packages, ADRs/compatibility/references, and runnable demos.
- `toolchain/package.nix`, `flake.nix`, `flake.lock`: Nix packaging pinned to `nixpkgs` rev `2786a2a72088ecf32aea5b3ec52099e6a7cff78f`.

## Development workflow

Follow the [compiler development and integration procedure](.agents/skills/tsukuyomi-dev/SKILL.md#compiler-development-and-integration) and the [five-step workflow](.agents/skills/tsukuyomi-dev/SKILL.md#5-step-development-workflow). For pure functions without state machines, use steps 1, 4 and 5.

## Standard commands

Run Nix and `scripts/dev.sh` from the repository root. Run compiler, Cargo and toolchain script commands from `toolchain/`. Use `nix develop` for dependencies and `bash scripts/dev.sh dev` for cached workspace tools. Reuse a local CLI or set `TKY_BOOTSTRAP_CLI` as described in [the task guide](nix/README.md). Run `nix run .#setup-js` before invoking Node consumers directly. The dependency shell sets `TKY_STD_DIR`, `TKY_RT_INCLUDE_DIR`, and `TKY_RT_LIB_PATH` for the local CLI. Wrap networked Nix calls with `with-auth-proxy`.

- Run `bash scripts/dev.sh packages toolchain/compiler/json toolchain/compiler/diag` with repository-relative paths to build the compiler once and check and test only the named packages. Include direct consumers when you change an interface.
- Run `bash scripts/dev.sh ci workspace-test` once on the integrated tree to share the tool build across CI and toolchain verification. For host selection, see the [integration procedure](.agents/skills/tsukuyomi-dev/SKILL.md#compiler-development-and-integration).
- `nix run .#check-prove`: Read-only CI proof & `*.fsl` drift check via `tky prove --no-sync` (never rewrites files).
- `tky fsl init <path>`: Opt-in creation of a new co-located `*.fsl` skeleton from `.tky` types (`--init-fsl` alias on `prove` / `fsl sync`).
- `tky prove <path>` / `tky fsl sync <path>`: Existing-only sync of `TKY-SYNC` blocks in co-located `*.fsl` files (never touches pure/stateless modules; `--no-sync` / `--check-sync` is read-only, failing with `TKY-FSL-001`). `tky check` and `tky build` never rewrite `*.fsl` or test files.
- `tky fsl test sync <path>` / `tky test [--no-sync] [--pbt-runs <n>]`: Target-package hash-cached sync of `*_fsl_oracle_test.tky` (overwritten on hash miss) and write-once `*_fsl_adapter_test.tky` (`todo` bridge), plus in-cache constraint test synthesis (`_build/cache/synth_constraints/`, excluded from coverage denominator; boundary-first + seeded PRNG default `32`). `--no-sync` / `--check-sync` fails closed with `TKY-FSL-003`.
- `tky test --gen <path>`: Generates `@oracle` and constraint-based test skeletons from `.tky` and `*.fsl`.
- `nix run .#docs-api`: Builds static 3-column HTML API docs (with `*.fsl` inline `<svg>` diagrams) under `docs/site/_site/api`.
- Run `bash scripts/dev.sh test-e2e` explicitly for live builds, network and platform checks. Keep them out of routine integration. See [test selection](nix/README.md#test-selection).
- `nix run .#test-e2e-vm`: Isolated-VM defensive QA (`toolchain/qa/vm_qa` via `tky test --no-sync --e2e qa/vm_qa`); skips cleanly with exit `0` on non-VM hosts unless `TKY_REQUIRE_VM_QA=1` or Linux `TKY_DEV_ENV=vm`.
- `nix run .#test-e2e-qa`: Extended host defensive QA (`toolchain/qa/host_qa` via `tky test --no-sync --e2e qa/host_qa`), separate from fast `nix run .#ci`.
- `bash scripts/dev.sh check-ael test-compat` verifies AEL lock freshness and the slug validator. Run `ael lock` after `.ael/system.k` changes. Select `bash scripts/dev.sh check-compat` explicitly for generated compatibility docs.
- `nix build .#tky` / `nix build .#tky-cf` / `nix build .#tky-web` / `nix build .#tky.fixedPointCheck` / `bash scripts/dev.sh workspace-test`: Explicit flake outputs (`overlays.tky`; no `packages.default`), [2-stage Wasm seed bootstrap](toolchain/BOOTSTRAP.md) (`seedWasm -> Stage A -> bin/tky` and `tky.wasm`), opt-in Stage C/D byte-identical LLVM IR/bc and binary fixed-point check, and the workspace verification suite (including `tky test --no-sync --e2e tests/rust_pragma_check`).

## Core invariants

- Use the [strict two-commit bridge](toolchain/BOOTSTRAP.md#strict-two-commit-bridge) for syntax, types, builtins, capabilities, `toolchain/std/` APIs, and the `tky_rt` runtime ABI. Commit 1 keeps old sources and supports both forms. Commit 2 migrates sources and immediately removes all old support.
  Verify the distribution fixed point explicitly for each bridge stage before promoting its seed. During development use direct, cached `tky build` commands and separate caches for independent runs. Reserve a full Nix release build for distribution verification or a compiler benchmark. Leave no compatibility code.
- Keep pure signatures deterministic. Declare capabilities and errors on foreign operations and callbacks. Use persistent collections or `@mut.withLocalMut` only for scratch state whose captures and results contain no mutable or fiber-local state. Require `Mut` for externally observable mutation.
- Expose partial operations through `Option`, `Result`, a typed error, or a proved precondition. Use `getOr` for an explicit default and `at` only with proven bounds. Keep trapping escape hatches under discouraged `unsafe*` names. The `no-unsafe-api` lint requires a local audit reason for any suppression.
- Treat `withCapacity` as a reservation hint for mutable arrays, maps, sets and buffers. Negative hints and hints above 16,777,216 mean zero, and every new collection starts empty.
- Link optional native bridges selectively only when imported; keep them out of `libtky_rt.bc` and pure `tky.wasm`.
- Keep Perceus atomic RC leak-free (`live_allocations == 0`) across native targets, Wasmtime, and foreign bridges.
- Keep `todo` release-gated: `TKY-TODO-001` warns in dev/check, traps at runtime in dev, and hard-fails `tky build --release` (native and Wasm).
- Do not reintroduce `flow` syntax (`*_flow.tky`); model state machines in co-located `*.fsl` auto-synced by `tky prove` (`--no-sync` / `--check-sync` in CI).
- Keep proof-guided MIR optimization (`toolchain/compiler/mir/pgo.tky`) fail-closed, Wasm split into `wasm-jspi` / `wasm-cm`, and linting/formatting unified under `tky check [--fix]`.
- Do not use Python (`*.py` or `python3`) in builds, tests, verification, or helper scripts; Wasm optimization runs solely through LLVM (`opt`/`wasm-ld`) in `tky build --target wasm-cm --release` with zero `wasm-opt`/Binaryen dependency. Only upstream tool definitions in `nix/packages/fsl.nix` and `nix/packages/fsl-testgen.nix` are exempt.
- Consolidate all tests and verification into standard test runners (`tky test` / `tky test --e2e` / `cargo test`); do not add standalone test or verification scripts (including `.py`, `.mjs`, `.sh`, or `.tkyx`) without prior approval.
- Write all Tsukuyomi scripts (helpers, generators, and launch orchestration) in `.tky`/`.tkyx` without exception, restricting `.sh` strictly to minimal pre-bootstrap shims; when compiler or `std/` capabilities are missing, extend `tky`/`std/` rather than falling back to shell, Node/TS, Python, or `.mjs` scripts (see [docs/DESIGN.md](docs/DESIGN.md#5-compiler-architecture-backend--distribution)).
- Keep normal tests VM-free and isolated-VM QA strictly inside `nix run .#test-e2e-vm`.
- Compose Effect Layers sequentially with `.pipe(Layer.provideMerge(...))`; avoid lint suppressions and shell heredocs.
- Co-locate docs, tests, and `*.fsl` specs at minimal scope (`inline` -> sibling `*_test.tky`/`*_wbtest.tky`/`*.fsl` -> small submodule -> package + `README.md` -> feature/group -> repo root only when repo-wide).
- Keep direct dependencies explicit and upstream SHAs in `docs/REFERENCES.md`; generalize all non-dependency design-reference product names to neutral technical terms.
- Keep `.ael/ael.lock` free of volatile CLI driver paths in `verifier_files`.
- Keep the threat model, security audit policy, and differential review policy current: [THREAT-MODEL.md](THREAT-MODEL.md), [docs/DECISIONS.md](docs/DECISIONS.md#security-audit--differential-review-policy).
- At major fixes, integration checkpoints, and significant compiler, runtime, or standard library changes, run `tsukuyomi-benchmarks` and compare against the previous saved result (`bench:compare` / `--prev`) to catch compile-time, binary-size, runtime, and RSS regressions (skipping unchanged comparison languages); see [docs/DESIGN.md](docs/DESIGN.md#7-testing-security-audit--benchmarking).

## Task-specific documentation

- Canonical design specification: [docs/DESIGN.md](docs/DESIGN.md)
- Development workflow skill: [`.agents/skills/tsukuyomi-dev/SKILL.md`](.agents/skills/tsukuyomi-dev/SKILL.md)
- Decisions & roadmap: [docs/DECISIONS.md](docs/DECISIONS.md), [docs/ROADMAP.md](docs/ROADMAP.md)
- Bootstrap, compatibility, references, verification, FFI ABI: [BOOTSTRAP.md](toolchain/BOOTSTRAP.md), [docs/COMPATIBILITY.md](docs/COMPATIBILITY.md), [docs/REFERENCES.md](docs/REFERENCES.md), [specs/VERIFICATION_REPORT.md](toolchain/specs/VERIFICATION_REPORT.md), [bridges/WRAPPER_CODEGEN_SPEC.md](toolchain/bridges/WRAPPER_CODEGEN_SPEC.md)

_This AGENTS.md was generated from the [write-agents-md skill](https://github.com/totto2727-org/agent/blob/main/plugins/totto2727-documentation/skills/write-agents-md/SKILL.md) and [AGENTS template](https://github.com/totto2727-org/agent/blob/main/plugins/totto2727-documentation/skills/write-agents-md/assets/template.md.jinja)._
