# Tsukuyomi `foreign go` ABI Bridge & Unified `c-archive` Verification Report (Item 316)

## Summary

All five deliverables strictly scoped to `bridges/go/`, `std/go_bridge/`, `compiler/foreign_go/`, `specs/foreign_go/`, and `examples/foreign_go_demo/` are implemented and verified with **0 errors**, **0 warnings**, **0 test failures**, **0 Perceus RC leaks**, and **0 C-heap/cgo leaks** across both forward (`Tsukuyomi -> unified libtky_go_bridge.a -> 2 Go packages`) and reverse (`Go --emit-go tkyclient -> C-ABI`) paths under real `go1.26.10` (`golang/go` `203c30e5a71d9c7be4c271af79364a1120c6c541`).

| Layer | Artifact | Tool / Command | Result |
| --- | --- | --- | --- |
| **C11 Bridge Compilation** | `bridges/go/include/tky_go_bridge.h`, `bridges/go/csrc/tky_go_bridge.c` | `/usr/bin/clang -std=c11 -O2 -Wall -Wextra -Werror -Ibridges/go/include -c bridges/go/csrc/tky_go_bridge.c` | Exit 0 (0 warnings) |
| **Go `tkygo` Helper Tests** | `bridges/go/tkygo/{go.mod,tkygo.go,tkygo_test.go}` | `CGO_ENABLED=1 GOEXPERIMENT=cgocheck2 GODEBUG=cgocheck=1 go test -v ./...` (`go1.26.10`) | Exit 0: **3/3 PASS** (`0.302s`, `0.239s`) |
| **FSL 5 Check** | `specs/foreign_go/foreign_go_cgo_ownership.fsl` | `fslc check` (`fslc 5.3.0`, Z3 `4.16.0.0`) | `ok` (0 warnings, edition 5) |
| **FSL 5 Bounded Verify** | `specs/foreign_go/foreign_go_cgo_ownership.fsl` | `fslc verify` | `verified` (6 invariants, 6 reachables) |
| **FSL 5 Induction** | `specs/foreign_go/foreign_go_cgo_ownership.fsl` | `fslc verify --engine induction` | **`proved`** (unbounded) |
| **FSL 5 Explicit Exhaustive** | `specs/foreign_go/foreign_go_cgo_ownership.fsl` | `fslc verify --engine explicit --depth 12 --deadlock error --vacuity error` | **`proved`** (`closure: true`, `deadlock: false`, `states_explored: 18`, `depth_reached: 5`, 10/10 actions covered, 6/6 reachables witnessed, 0 warnings) |
| **FSL 5 Conformance Testplan** | `specs/foreign_go/foreign_go_cgo_ownership.testplan.json` | `fslc testplan --depth 4` | **122 cases**, **257,571 bytes** (`< 1 MB`) |
| **`fsl-testgen` Protocol 1** | `_build/bin/fsl-testgen-target-tky` + `examples/foreign_go_demo/conformance/` | `fsl-testgen plugin-check _build/bin/fsl-testgen-target-tky` + `--testplan` | `plugin-check`: **24 checks, 0 failed**; generated **1,078 lines**, wired to real `@foreign_go` and `@go_bridge` APIs |
| **Workspace & Wasm Checks** | `.` & `examples/foreign_go_demo` | `./_build/bin/tky check .`, `tky check examples/foreign_go_demo`, `tky check --target wasm examples/foreign_go_demo` | All exit 0; **0 `foreign` declarations** in `std/go_bridge/` and `compiler/foreign_go/` |
| **Scoped `tky test`** | `std/go_bridge` + `compiler/foreign_go` + wired conformance + `examples/foreign_go_demo` | `TKY_STD_DIR=<11 transitive std deps> ./_build/bin/tky test examples/foreign_go_demo` | Exit 0: **157/157 PASS** (`std/go_bridge` 4/4, `compiler/foreign_go` 5/5, `ForeignGoCgoOwnership` 122/122, `examples/foreign_go_demo` 2/2, transitive `std/` 24/24), **0 failures**, **0 Perceus RC leaks** |
| **Demo Executable (`tky run`)** | `examples/foreign_go_demo/main.tky` | `./_build/bin/tky run examples/foreign_go_demo` | Exit 0: `empty_plan=NoGoLinkRequired`, `unified_archives=1 imports=2 exports=9`, `foreign_go_conformance=122/122`, **0 Perceus RC leaks** |
| **Live `go1.26.10` E2E** | `examples/foreign_go_demo/verify_foreign_go.mjs` | `node examples/foreign_go_demo/verify_foreign_go.mjs` | Exit 0 (**5/5 gates PASS**): single `libtky_go_bridge.a` (`-buildmode=c-archive -trimpath`), **`FORWARD_E2E_OK allocs=24 frees=24 live=0 tracked=17 freed_res=17`**, **`REVERSE_E2E_OK allocs=6 frees=6 live=0`** |

## Deliverables & Exported APIs

1. **`bridges/go/`** (`include/tky_go_bridge.h`, `csrc/tky_go_bridge.c`, `tkygo/{go.mod,tkygo.go,tkygo_test.go}`, `.gitignore`):
   - `TkyGoResult` strict C11 envelope (`status`, `payload_kind`, `i64_val`, `f64_val`, C-heap `data_ptr`/`data_len`, C-heap `err_code`/`err_msg`), `TKY_BUILTIN_GO_BRIDGE_ERROR_TAG = 900008U`, `TKY_GO_STATUS_FREED = 0xFFFFFFFFU` idempotency sentinel.
   - C-heap helpers: `tky_go_alloc_copy`, `tky_go_strdup`, `tky_go_copy_slab` (64-byte aligned IBSL v1), `tky_go_slab_inspect`, `tky_go_free_buf`, `tky_go_owned_buf_free`, `tky_go_owned_err_free`, `tky_go_result_track_incoming`, `tky_go_result_free`, atomic counters, `tky_go_result_ok_*` / `tky_go_result_err`, and `tky_go_decode_*`.
   - `package tkygo`: `Result`, `(Result).IntoC`, `FreeResult`, `CodedError`, `ClassifyError`, `OkUnit`/`OkInt64`/`OkFloat64`/`OkBool`/`OkString`/`OkBytes`/`OkSlab`, `ErrCode`, `FromResult*`, `CopyFromCBytes`, `CopyFromCString`, `CopyFromCSlab` (zero Go GC pointers stored in C memory).

2. **`std/go_bridge/`** (`@go_bridge`, pure portable `.tky`):
   - `goBridgeErrorTag` (`900008`), `GoError { code, message }`, `GoPayloadKind`, `GoLinkMode`, `GoResultEnvelope`.
   - `payloadKindCode`, `payloadKindFromCode`, `payloadKindName`, `samePayloadKind`, `requiresGoRuntime`, `goLinkModeName`.
   - `ok*Envelope`, `errEnvelope`, `markReleased`, `raiseGoError`, `goErrorCode`, `goErrorMessage`.
   - `decodeGoUnit`, `decodeGoInt`, `decodeGoFloat64Bits`, `decodeGoBool`, `decodeGoString`, `decodeGoBytes`, `decodeGoSlab`.
   - `withGoBoundary` (built on `@scope.acquireRelease` for exact-once release on normal return, `GoError`, and cancellation).

3. **`compiler/foreign_go/`** (`@foreign_go`, pure portable `.tky`):
   - `types.tky`: `GoAbiType`, `ForeignGoErrorKind`, `ForeignGoError`, `GoForeignDecl`, `GoImportBinding`, `GoExportBinding`, `GoArchiveBuildConfig`, `UnifiedGoArchivePlan`, `GoArchivePlan`, `defaultGoArchiveBuildConfig`, `parseGoAbiType`, `goAbiTypeToTky`, `renderTkyForeignSig`.
   - `planner.tky`: `planUnifiedGoArchive`, `planUnifiedGoArchiveOrRaise`, `buildGoCArchiveArgs`, `platformLinkFlags` (`darwin`/`macos`: `-lpthread -framework CoreFoundation -framework Security`; `linux`: `-lpthread -ldl -lm`), `fgSanitizeIdent`, `fgValidateGoIdent`, `fgValidateExportedGoSymbol`, `fgValidateGoImportPath`. Empty input emits `NoGoLinkRequired` (0 files, 0 Go runtime linked); non-empty input across 1+ packages emits exactly 1 `package main` (`tky_go_unified_main.go`) + 1 C11 shim/header (`tky_go_unified.{h,c}`).
   - `reverse_emit.tky`: `TkyExportDecl`, `GoReverseEmitConfig`, `GoReverseEmitOutput`, `emitGoReverseBindings` (generates `package tkyclient` with `TkyError`, C-heap copy + `defer C.free`, `defer C.tky_go_result_free(&res)`, minimal conditional imports).
   - `wasm_roadmap.tky`: `renderGoWasmWitFragment`, `renderGoWasmExportNotes` (Phase 2 Go 1.24+ / TinyGo `go:wasmexport` & Component Model guidance).

4. **`specs/foreign_go/`**:
   - `foreign_go_cgo_ownership.fsl` (refined `BufferOrigin` enum so `NoGoGcPtrEscape` is non-vacuous under `--vacuity error`), `foreign_go_cgo_ownership.testplan.json`, and this `VERIFICATION_REPORT.md`.

5. **`examples/foreign_go_demo/`**:
   - Wired Protocol 1 conformance harness (`conformance/adapter.tky`, `conformance/foreign_go_cgo_ownership_conformance.tky`).
   - Demo generator & blackbox tests (`main.tky`, `foreign_go_demo_wbtest.tky`).
   - Two live Go packages (`go_fixtures/pkg_math/math.go`, `go_fixtures/pkg_text/text.go`) using goroutines (`sync.WaitGroup` + channels) and `(T, error)` returns.
   - C11 forward driver (`c_drivers/forward_e2e_driver.c`), mock C-ABI server (`c_drivers/mock_tky_server.{h,c}`), Go reverse test helper (`c_drivers/mock_counters.go`, `c_drivers/reverse_e2e_test.go`), and end-to-end runner (`verify_foreign_go.mjs`).

## Toolchain & Upstream Integration Notes

- **Pre-existing `TKY_MAX_CAPS = 64` limit on `main` (`dffea5c`)**: The full `std/` tree on `dffea5c` already contains **66** `capability` declarations (`grep -rn "^capability \|^pub capability \|^pub(all) capability " std/ | wc -l`), while `crates/tky-runtime/csrc/tky_rt.h` defines `TKY_MAX_CAPS 64`. `std/go_bridge/`, `compiler/foreign_go/`, and `examples/foreign_go_demo/` declare **0** capabilities. Unscoped `tky test examples/foreign_go_demo` passed all 4 `std/go_bridge`, 5 `compiler/foreign_go`, 122 `ForeignGoCgoOwnership`, and 2 `examples/foreign_go_demo` tests (plus ~427 bundled `std/` tests) before aborting in `std/ui_web` with `tky_rt: invalid capability slot 64` (exit 134). `crates/tky-runtime/csrc/tky_rt.h` was intentionally left untouched (outside writable boundaries); `TKY_MAX_CAPS` should be increased during the unified integration pass (e.g., to `128`).
- **Go 1.26.10 `cgocheck2` mode**: Go 1.26.10 removed runtime `GODEBUG=cgocheck=2` (`fatal error: cgocheck > 1 mode is no longer supported at runtime. Use GOEXPERIMENT=cgocheck2 at build time instead.`). All Go builds and tests in `verify_foreign_go.mjs` run with build-time `GOEXPERIMENT=cgocheck2` and runtime `GODEBUG=cgocheck=1`.
- **Workspace root requirement for `tky test`**: `std/go_bridge/` and `compiler/foreign_go/` intentionally omit `tky.mod` so `tky check .` discovers them directly as workspace packages; their tests run via `tky test` from a workspace root (verified via the isolated `TKY_STD_DIR` pass: 157/157 PASS, 0 leaks).
- **Compiler & Go edge cases worked around**:
  - Unwrapped 2-level nested constructor matches (e.g., `@result.Ok (UnifiedGoArchive plan)`) into nested single-level `match` blocks.
  - Added explicit type annotations on intermediate `let` bindings before `.field` projection on `@array.get`, `@list.get`, and `@mutableArray.get`.
  - Prefixed conformance adapter record fields with `fg*` to avoid field-name collisions in untyped lambdas.
  - Named package test files `*_wbtest.tky` because `*_test.tky` enforces external blackbox qualification.
  - Kept `import "C"` counter helpers in `c_drivers/mock_counters.go` (Go forbids `import "C"` in `*_test.go`).
  - Avoided literal `<<` bit-shift operators in C (`memcpy` / arithmetic) and Go (`encoding/binary`).

## Hygiene & Boundary Verification

- Writable boundary: strictly `bridges/go/`, `std/go_bridge/`, `compiler/foreign_go/`, `specs/foreign_go/`, and `examples/foreign_go_demo/`.
- `allow(` scan across all 5 directories: **0 matches**.
- `<<` scan across all 5 directories: **0 matches**.
- `Layer.merge` scan across all 5 directories: **0 matches**.
- `foreign ` scan in `std/go_bridge/` and `compiler/foreign_go/`: **0 matches**.
- No `.a`, `.o`, `_build/`, or compiled binaries tracked in Git.
