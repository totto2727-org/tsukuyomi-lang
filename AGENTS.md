# Tsukuyomi

## Repository structure

- `cmd/`: CLI entrypoints (`cmd/tky`, `cmd/tkyx`, `cmd/tky_wasm`).
- `compiler/`: Self-hosted `.tky` compiler packages (`pkg`, `syntax`, `types`, `mir`, `prove`, `docgen`, `codegen_c`, `codegen_cranelift`, `codegen_wasm`, `wasm_cm`, `wasm_release`, `cache`, `check_lint`, `check_plugin`, `fmt`, `ide`, `tkyi`, `explain`, `lsp`, `tkyx`, `cli_driver`, `cf_deploy`, `db_cli`, `foreign_go`, `ui_plan`, `simd_opt`, `wasm_runner*`, `fsl_target`, `app_cli`).
- `crates/`: Native runtime and selective Rust/C bridges (`tky-runtime`, `tky-cranelift-bridge`, `tky-wasmtime-bridge`, `tky-sqlite-bridge`, `tky-tls-bridge`, `tky-clipboard-bridge`, `tky-ui-layout-bridge`, `tky-unkernel-bridge`, optional `tky-ibex-bridge`).
- `bridges/`: Foreign C-ABI/host bridges (`swift`, `kotlin`, `go`) and `WRAPPER_CODEGEN_SPEC.md`.
- `std/`: Pure-`.tky` standard library packages with co-located `*.fsl`, tests, and `README.md` (plus `std/sandbox_guest_driver/guest_sys.c`, `std/vscode/host_bridge.mjs`).
- `specs/`: Whole-repository runtime specs (`runtime_fiber_lifecycle.fsl`, `runtime_perceus_rc.fsl`, `mn_scheduler_wakeup.{tla,cfg}`), `testplans/`, and `VERIFICATION_REPORT.md`.
- `.ael/`, `tools/`, `scripts/`, `docs/`, `examples/`: Architecture lock model, `tools/fsl_testgen_target_tky`, executable `.tkyx` scripts, ADRs/compatibility/references, and runnable demos.
- `package.nix`, `flake.nix`, `flake.lock`: Nix packaging pinned to `nixpkgs` rev `048a61b1bf7f1d58f3103da0f7f4b2da8e5c261c`.

## Development workflow

See [`.agents/skills/tsukuyomi-dev/SKILL.md`](.agents/skills/tsukuyomi-dev/SKILL.md) for detailed commands and conventions. Pure functions without state machines follow `1 -> 4 -> 5`.

- 1. Write `.tky` types, signatures, `where`/`requires`/`ensures`, and `todo` / `todo "reason"` placeholders.
- 2. Run `tky prove` (or `tky fsl sync`) to auto-sync `TKY-SYNC` blocks only in packages with an existing `*.fsl` (opt-in new skeleton: `tky fsl init <dir>` / `--init-fsl`; read-only CI: `--no-sync` / `--check-sync`, `TKY-FSL-001`).
- 3. Author `action`/`invariant`/`reachable` outside `TKY-SYNC` blocks and run `fslc check`/`verify` (also executed by `tky prove`).
- 4. Run `tky fsl test sync` for stateful `*.fsl` packages (`*_fsl_oracle_test.tky` overwritten on hash change, `*_fsl_adapter_test.tky` write-once `todo`). Pure `where`/`requires`/`ensures` tests synthesize automatically inside `_build/cache/synth_constraints/` during `tky test` (`--pbt-runs 32`).
- 5. Implement bodies and adapter bridges (removing every `todo`), run `tky check --fix`, `tky prove`, `tky test`, and reach 100% coverage.

## Standard commands

Run all commands from the repository root (`vp install --frozen-lockfile` first in a fresh worktree; set `TKY_STD_DIR`, `TKY_RT_INCLUDE_DIR`, `TKY_RT_LIB_PATH`, `TKY_CRANELIFT_EMIT_BIN` when calling `_build/bin/tky` directly; wrap networked Nix calls with `with-auth-proxy`).

- `vp run ci`: Fast, VM-free static checks and tests (`check` + `test`).
- `vp run check:prove`: Read-only CI proof & `*.fsl` drift check via `_build/bin/tky prove --no-sync` (never rewrites files).
- `tky fsl init <path>`: Opt-in creation of a new co-located `*.fsl` skeleton from `.tky` types (`--init-fsl` alias on `prove` / `fsl sync`).
- `tky prove <path>` / `tky fsl sync <path>`: Existing-only sync of `TKY-SYNC` blocks in co-located `*.fsl` files (never touches pure/stateless modules; `--no-sync` / `--check-sync` is read-only, failing with `TKY-FSL-001`). `tky check` and `tky build` never rewrite `*.fsl` or test files.
- `tky fsl test sync <path>` / `tky test [--no-sync] [--pbt-runs <n>]`: Target-package hash-cached sync of `*_fsl_oracle_test.tky` (overwritten on hash miss) and write-once `*_fsl_adapter_test.tky` (`todo` bridge), plus in-cache constraint test synthesis (`_build/cache/synth_constraints/`, excluded from coverage denominator; boundary-first + seeded PRNG default `32`). `--no-sync` / `--check-sync` fails closed with `TKY-FSL-003`.
- `tky test --gen <path>`: Generates `@oracle` and constraint-based test skeletons from `.tky` and `*.fsl`.
- `vp run docs:api`: Builds static 3-column HTML API docs (with `*.fsl` inline `<svg>` diagrams) under `docs-site/_site/api`.
- `vp run test:e2e:vm`: Isolated-VM defensive QA (`./scripts/e2e_vm_qa.tkyx`); skips cleanly with exit `0` without VM capability.
- `vp run test:e2e:qa`: Extended host defensive QA (`./scripts/e2e_host_qa.tkyx`), separate from fast `vp run ci`.
- `vp run --no-cache check:ael` / `check:compat`: Verifies AEL lock freshness (run `ael lock` after `.ael/system.k` changes) and generated compatibility docs.
- `./scripts/bootstrap.tkyx` / `./scripts/test.tkyx`: [Verified Wasm seed bootstrap](BOOTSTRAP.md) (byte-identical Stage B/C C files and executables, then `_build/wasm/tky.wasm`) and full multi-gate verification suite.

## Core invariants

- Use the [strict two-commit bridge](BOOTSTRAP.md#strict-two-commit-bridge) for syntax, types, builtins, capabilities, `std/` APIs, and the `tky_rt` C ABI. Commit 1 keeps old sources and supports both forms. Commit 2 migrates sources and immediately removes all old support.
  Every commit must independently pass two-stage self-hosting and the fixed-point checks. Promote the seed after each commit. Leave no compatibility code.
- Keep pure signatures deterministic. Declare capabilities and errors on foreign operations and callbacks. Use persistent collections or `@mut.withLocalMut` only for scratch state whose captures and results contain no mutable or fiber-local state. Require `Mut` for externally observable mutation.
- Expose partial operations through `Option`, `Result`, a typed error, or a proved precondition. Use `getOr` for an explicit default and `at` only with proven bounds. Keep trapping escape hatches under discouraged `unsafe*` names. The `no-unsafe-api` lint requires a local audit reason for any suppression.
- Treat `withCapacity` as a reservation hint for mutable arrays, maps, sets and buffers. Negative hints and hints above 16,777,216 mean zero, and every new collection starts empty.
- Link optional native bridges selectively only when imported; keep them out of `libtky_rt.a` and pure `tky.wasm`.
- Keep Perceus atomic RC leak-free (`live_allocations == 0`) across native, Cranelift, Wasmtime, and foreign bridges.
- Keep `todo` release-gated: `TKY-TODO-001` warns in dev/check, traps at runtime in dev, and hard-fails `tky build --release` (native and Wasm).
- Do not reintroduce `flow` syntax (`*_flow.tky`); model state machines in co-located `*.fsl` auto-synced by `tky prove` (`--no-sync` / `--check-sync` in CI).
- Keep proof-guided MIR optimization (`compiler/mir/pgo.tky`) fail-closed, Wasm split into `wasm-core [--asyncify]` / `wasm-jspi` / `wasm-cm`, and linting/formatting unified under `tky check [--fix]`.
- Keep normal tests VM-free and isolated-VM QA strictly inside `test:e2e:vm`.
- Compose Effect Layers sequentially with `.pipe(Layer.provideMerge(...))`; avoid lint suppressions and shell heredocs.
- Co-locate docs, tests, and `*.fsl` specs at minimal scope (`inline` -> sibling `*_test.tky`/`*_wbtest.tky`/`*.fsl` -> small submodule -> package + `README.md` -> feature/group -> repo root only when repo-wide).
- Keep direct dependencies explicit and upstream SHAs in `docs/REFERENCES.md`; generalize all non-dependency design-reference product names to neutral technical terms.
- Keep `.ael/ael.lock` free of volatile CLI driver paths in `verifier_files`.
- Keep the threat model, security audit policy, and differential review policy current: [THREAT-MODEL.md](THREAT-MODEL.md), [docs/DECISIONS.md](docs/DECISIONS.md#security-audit--differential-review-policy).

## Task-specific documentation

- Development workflow skill: [`.agents/skills/tsukuyomi-dev/SKILL.md`](.agents/skills/tsukuyomi-dev/SKILL.md)
- Decisions & roadmap: [docs/DECISIONS.md](docs/DECISIONS.md), [docs/ROADMAP.md](docs/ROADMAP.md)
- Bootstrap, compatibility, references, verification, FFI ABI: [BOOTSTRAP.md](BOOTSTRAP.md), [docs/COMPATIBILITY.md](docs/COMPATIBILITY.md), [docs/REFERENCES.md](docs/REFERENCES.md), [specs/VERIFICATION_REPORT.md](specs/VERIFICATION_REPORT.md), [bridges/WRAPPER_CODEGEN_SPEC.md](bridges/WRAPPER_CODEGEN_SPEC.md)

_This AGENTS.md was generated from the [write-agents-md skill](https://github.com/totto2727-org/agent/blob/main/plugins/totto2727-documentation/skills/write-agents-md/SKILL.md) and [AGENTS template](https://github.com/totto2727-org/agent/blob/main/plugins/totto2727-documentation/skills/write-agents-md/assets/template.md.jinja)._
