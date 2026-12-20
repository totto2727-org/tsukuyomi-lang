# `std/cloudflare`, `compiler/cf_deploy`, and `workerd` Multi-Cluster Verification Report

## Summary

All components inside the four allowed directories (`std/cloudflare/`, `compiler/cf_deploy/`, `specs/std_cloudflare/`, and `examples/std_cloudflare_proof/`) pass every verification layer with **0 errors**, **0 warnings**, **0 counterexamples**, **0 deadlocks**, **0 vacuity findings**, **0 test failures**, and **0 Perceus RC leaks**.

| Layer | Artifact | Tool / Command | Result |
| --- | --- | --- | --- |
| **FSL 5 Per-Request Env Isolation** | `specs/std_cloudflare/per_request_env_isolation.fsl` | `fslc check`, `verify`, `verify --engine induction`, `verify --engine explicit --deadlock error --vacuity error` | `ok` (0 warnings); verify: `verified` (depth 8, 12 invariants incl. type bounds, 3 reachables); induction: **`proved`** (unbounded, k=8); explicit: **`proved`** (26 states, depth 4, unbounded, 0 deadlocks, 0 vacuity) |
| **FSL 5 Hybrid Resource Resolution** | `specs/std_cloudflare/hybrid_resource_resolution.fsl` | `fslc check`, `verify`, `verify --engine induction`, `verify --engine explicit --deadlock error --vacuity error` | `ok` (0 warnings); verify: `verified` (depth 8, 10 invariants incl. type bounds, 3 reachables); induction: **`proved`** (unbounded, k=8); explicit: **`proved`** (32 states, depth 5, unbounded, 0 deadlocks, 0 vacuity) |
| **FSL 5 `workerd` Multi-Cluster Lifecycle** | `specs/std_cloudflare/workerd_multicluster_lifecycle.fsl` | `fslc check`, `verify`, `verify --engine induction`, `verify --engine explicit --deadlock error --vacuity error` | `ok` (0 warnings); verify: `verified` (depth 8, 7 invariants incl. type bounds, 4 reachables); induction: **`proved`** (unbounded, k=8); explicit: **`proved`** (12 states, depth 5, unbounded, 0 deadlocks, 0 vacuity) |
| **FSL 5 Testplans (`test-plan.v1`)** | `specs/std_cloudflare/*.testplan.json` | `fslc testplan --depth 3` | `per_request_env_isolation`: 254 cases (444,143 bytes); `hybrid_resource_resolution`: 211 cases (395,928 bytes); `workerd_multicluster_lifecycle`: 89 cases (128,850 bytes); total **554 cases** (968,921 bytes; all strictly < 1 MB) |
| **`fsl-testgen` Protocol 1 & CLI** | `fsl-testgen-target-tky` + `fsl-testgen generate --target tky` | `fsl-testgen plugin-check fsl-testgen-target-tky` & `fsl-testgen generate --target tky` | `plugin-check`: **24 checks, 0 failed**; `generate --target tky`: exit 0 for all 3 specs (475,953 / 427,721 / 145,540 bytes); conformance harnesses emitted into `examples/std_cloudflare_proof/conf_{env,hybrid,workerd}/` |
| **Native `tky prove`** | `examples/std_cloudflare_proof/proofs.tky` | `./_build/bin/tky prove examples/std_cloudflare_proof` | Exit 0: **13 contract obligations + 3 flows PROVED** (`HybridResourceResolutionFlow`, `PerRequestEnvIsolationFlow`, `WorkerdClusterLifecycleFlow`) |
| **Wasm Portability Check** | `examples/std_cloudflare_proof` | `./_build/bin/tky check --target wasm examples/std_cloudflare_proof` | Exit 0 (`OK: checked examples/std_cloudflare_proof`); **0 `foreign` declarations** in `std/cloudflare/` |
| **Workspace Typecheck** | `.` | `./_build/bin/tky check .` | Exit 0 (`OK: checked .`) |
| **Cranelift E2E & Conformance** | `examples/std_cloudflare_proof` | `./_build/bin/tky run --backend cranelift examples/std_cloudflare_proof` | Exit 0: `env_conformance=254/254`, `hybrid_conformance=211/211`, `workerd_conformance=89/89` (**554/554 PASS**) |
| **Proof Suite Tests (C11)** | `examples/std_cloudflare_proof` | `./_build/bin/tky test examples/std_cloudflare_proof` | Exit 0: **795/795 PASS** (incl. 554 conformance, 5 `std/cloudflare`, 5 `e2e_pbt_oracle_test` with `@pbt` & `@oracle` Tear/MBT), 0 failures, 0 Perceus RC leaks |
| **Full Workspace Tests (C11)** | `.` | `./_build/bin/tky test .` | Exit 0: **358/358 PASS** (incl. `std/cloudflare/cloudflare_test.tky` + `compiler/cf_deploy/cf_deploy_test.tky` + `cf_deploy_wbtest.tky`), 0 failures, 0 Perceus RC leaks |

## Deliverables

1. **`std/cloudflare/` (`@cloudflare`, 100% pure portable `.tky`)**:
   - `tky.pkg`, `errors.tky`, `env.tky`, `http.tky`, `bindings.tky`, `worker_entry.tky`, `workerd_runtime.tky`, `cloudflare_test.tky`.
   - 11 capabilities (`CfD1` bidirectional with `@sql.SqlClient`, `CfR2` with `@stream.Stream` + `withScopedR2Stream`, `CfKv` with TTL/metadata, `CfQueue` with ack/retry/DLQ, `CfDurableObject` with hibernation + `withScopedDoWebSocket`, `CfWorkflow` with deterministic step memoization, `CfAi` integrated with `@ai.LanguageModel`, `CfEmail`, `CfRateLimit`, `CfServiceBinding` with pure passthrough, `CfSecret` strict missing/empty failure).
   - Strict per-request `CfRequestEnvLayer` (`acquire`/`release` zeroing state, no global cache or isolate-level env memoization), `HttpMiddleware` composition guards, `@ui`/`@ui_web` SSR/SSG response helpers, thin Workers JS entry emitter (`CfWasmJspi` and `CfWasmCore`), shared `workerd.capnp` emitter, hybrid existing-instance/`rustfs` resolver, and `Scope`-managed lifecycle state machine.

2. **`compiler/cf_deploy/` (`@cf_deploy`)**:
   - `tky.pkg`, `errors.tky`, `extractor.tky`, `deploy_plan.tky`, `workerd_orchestrator.tky`, `cf_deploy_test.tky`, `cf_deploy_wbtest.tky`.
   - Static `.tky` AST resource-graph extractor using `@syn.parseSourceWithFile`, declarative deploy diff & stage planner covering `CfDev`/`CfDeploy`/`CfPreview`/`CfRollback`/`CfTail`/`CfResources`, multi-cluster `workerd` topology planner & `workerd.capnp` generator rejecting dangling `BindService` targets, and `Scope`-managed lifecycle orchestration via `@platform.CommandExecutor` Effect DI.

3. **`specs/std_cloudflare/` & `examples/std_cloudflare_proof/`**:
   - 3 inductive FSL 5 specs + 3 `.testplan.json` files (554 total cases).
   - 3 wired conformance adapter subpackages (`conf_env/`, `conf_hybrid/`, `conf_workerd/`), native `proofs.tky` contracts & flows, 2-Worker `multi_worker_app.tky` executing the exact same handler across existing-instance and `rustfs`-auto-provision modes, `main.tky`, and `e2e_pbt_oracle_test.tky` (JS/capnp hygiene, unwired fail-closed check per Issue #1200, `@pbt`, `@oracle` Tear PCT-2 interleaving exploration & MBT).

## Hygiene Audit

- Writable boundary: strictly `std/cloudflare/`, `compiler/cf_deploy/`, `specs/std_cloudflare/`, and `examples/std_cloudflare_proof/`.
- `grep -rn "allow("` -> **0** matches.
- `grep -rn "<<"` -> **0** matches.
- `grep -rn "foreign " std/cloudflare` -> **0** matches.
- `grep -rn "Layer\.merge"` -> **0** matches.
- `grep -rn "readonly"` -> **0** matches.
- `grep -rn "Reflect\."` -> **0** matches.
- `grep -rn "WeakMap"` -> **0** code/emitted-JS matches (1 header comment mention in `std/cloudflare/worker_entry.tky`).
- Note: `tky check --target wasm` was used because this branch's `tky` CLI accepts `wasm` (not `wasm-core`) as its Wasm check target name.
