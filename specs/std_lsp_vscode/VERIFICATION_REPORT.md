# `std/jsonrpc`, `std/lsp`, and `std/vscode` FSL 5 Formal Verification Report

## Environment

- Verifier: `fslc-rust 5.3.0` (`/nix/store/lgzadd2s829pfkxhxd5bx0dh2k53rxj5-fsl-5.3.0/bin/fslc`)
- Core: `fsl-core 5.3.0`
- Solver: `Z3 4.16.0.0` (`native-z3`)
- Edition: `fsl 5` (`edition: next`, `fsl_edition: 5`)
- References:
  - `moonbitstack/moonjrpc` `73d537355d650c7ded1a39eef658c6c0de909959`
  - `microsoft/vscode-languageserver-node` `8c3cad4a1460f9d874e698b595f8875dc3ebd80c`

## Summary Matrix

All three specifications pass bare `fslc check` (0 warnings), bare `fslc verify` (exit 0, `result: "verified"`), `fslc verify --engine induction` (exit 0, `result: "proved"`, `completeness: "unbounded"`, `k = 1`), `fslc verify --engine explicit --deadlock error --vacuity error` (exit 0), and `fslc verify --engine explicit --deadlock error --vacuity error --depth 20` (exit 0, `result: "proved"`, full state closure, `deadlock.found == false`).

| Spec File                       | Spec Name                | Reachable States | Depth Reached | Max Frontier | Full Closure | Deadlock | Domain Invariants (+ Bounds) | `trans` Props | Reachables | Actions Covered |                    Testplan Size | Testplan Cases (`setup` / `requires_failed`) |
| ------------------------------- | ------------------------ | ---------------: | ------------: | -----------: | :----------: | :------: | ---------------------------: | ------------: | ---------: | --------------: | -------------------------------: | -------------------------------------------: |
| `std_jsonrpc_framing.fsl`       | `StdJsonRpcFraming`      |            1,104 |            16 |          129 |    `true`    | `false`  |                   2 (+7 = 9) |             2 |          5 |           14/14 | 499,476 B (487.8 KiB, `depth=2`) |        261 (442 / 261; 378 avail, 117 uncov) |
| `std_lsp_lifecycle.fsl`         | `StdLspLifecycle`        |               28 |             7 |            6 |    `true`    | `false`  |                   3 (+2 = 5) |             2 |          5 |           11/11 | 327,715 B (320.0 KiB, `depth=4`) |         148 (391 / 148; 187 avail, 39 uncov) |
| `std_vscode_scope_disposal.fsl` | `StdVscodeScopeDisposal` |               42 |             9 |            8 |    `true`    | `false`  |                  3 (+7 = 10) |             2 |          4 |           12/12 | 615,445 B (601.0 KiB, `depth=4`) |         261 (702 / 261; 300 avail, 39 uncov) |

Total across all 3 models: **1,174** distinct reachable states (all with full closure and 0 deadlocks), **8** domain invariants (+16 auto-generated type bound invariants = **24** total), **6** `trans` properties, **14** `reachable` witnesses, **37/37** actions covered, and **670** `test-plan.v1` cases (**1,535** positive `setup` transitions + **670** negative `requires_failed` guard rejections = **2,205** total steps). All `.testplan.json` files are strictly under 1 MiB (1,048,576 bytes).

## Exact Per-Spec Verification Details

### 1. `std_jsonrpc_framing.fsl` (`StdJsonRpcFraming`)

- Source mapping: `std/jsonrpc/framing.tky` (`FrameDecoder`, `feedChunk`, `finishDecoder`, `@stream.Stream` adapter) and `std/jsonrpc/router.tky` (`PendingTracker`, `registerOutgoing`, `resolveIncoming`).
- Invariants proved (`k = 1` unbounded induction):
  - `_bounds_phase`, `_bounds_body_expected`, `_bounds_body_received`, `_bounds_decoded_frames`, `_bounds_in_flight`, `_bounds_matched_responses`, `_bounds_rejected_invalid`
  - `FramingBufferBounds`
  - `ExactCorrelationAccounting`
- Transition properties proved: `NoDecodeWithoutCompleteBody`, `NoResponseMatchWithoutPendingRequest`.
- Reachable witnesses: `ReachProtocolError` (step 1), `ReachSplitBodyPartial` (step 2), `ReachCoalescedTwoPending` (step 3), `ReachUnmatchedRejected` (step 3), `ReachBothResponsesMatched` (step 5).
- Testplan note: generated with `--depth 2` (499,476 B) so the artifact stays under 1 MiB (`--depth 4` was 3,400,799 B; `--depth 3` was 1,440,656 B).

### 2. `std_lsp_lifecycle.fsl` (`StdLspLifecycle`)

- Source mapping: `std/lsp/protocol.tky` (`LspSession`, `ServerState`, `beginInitialize`, `handleInitializeResponse`, `sendRequest`, `handleResponse`, `beginShutdown`, `handleShutdownResponse`, `sendExit`, `serverDispatch`).
- Invariants proved (`k = 1` unbounded induction):
  - `_bounds_phase`, `_bounds_active_requests`
  - `LifecyclePhaseCoherence`
  - `ActiveRequestsOnlyWhenRunning`
  - `CleanExitRequiresCompletedShutdown`
- Transition properties proved: `NoRunningWithoutInitialize`, `NoDirectUninitializedToShuttingDown`.
- Reachable witnesses: `ReachAbortExit` (step 1), `ReachEarlyRejected` (step 1), `ReachRejectedDuringShutdown` (step 4), `ReachTwoActiveRequests` (step 4), `ReachCleanExit` (step 5).
- Testplan: `--depth 4` (327,715 B).

### 3. `std_vscode_scope_disposal.fsl` (`StdVscodeScopeDisposal`)

- Source mapping: `std/vscode/scope.tky` (`DisposableScope`, `registerDisposable`, `closeDisposableScope`, `withDisposableScope`, `withVscodeScopeLog`) and `std/vscode/host_bridge.mjs` (`createExtensionScope`, `closeExtensionScope`).
- Invariants proved (`k = 1` unbounded induction):
  - `_bounds_phase`, `_bounds_res1`, `_bounds_res2`, `_bounds_res3`, `_bounds_stack_depth`, `_bounds_disposal_count`, `_bounds_last_disposed`
  - `StrictLifoStackShape`
  - `ZeroLeakedDisposablesOnClosed`
  - `NoLifoOrDoubleDisposeViolation`
- Transition properties proved: `StrictLifoDisposalOrder`, `NoAcquireAfterClosing`.
- Reachable witnesses: `ReachLateAcquireRejected` (step 3), `ReachClosingInterrupt` (step 4), `ReachClosingError` (step 5), `ReachFullLifoClosed` (step 8).
- Testplan: `--depth 4` (615,445 B).

## Native `tky prove` Results (`examples/std_lsp_vscode_proof`)

- Command: `./_build/bin/tky prove examples/std_lsp_vscode_proof`
- Result: `OK: proved 32 contract obligation(s) and 3 flow(s) in examples/std_lsp_vscode_proof`
- Refinement types: `FrameBodySize`, `InFlightCount`, `ScopeStackDepth`
- Proved functions: `jrpcAdvanceBody`, `jrpcRegisterInFlight`, `jrpcResolveInFlight`, `lspIncActiveReq`, `lspDecActiveReq`, `lspExitCodeForClean`, `vscodePushDisposable`, `vscodePopDisposable`, `vscodeRemainingOnClose`
- Proved flows: `JsonRpcFrameFlow`, `LspLifecycleFlow`, `VscodeScopeFlow`

## API Summary Ready for `compiler/lsp/` Adoption

| Package       | Ready-to-Adopt Surface                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                        | Replaces in `compiler/lsp/`                                                                                                                                                                 |
| ------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `std/jsonrpc` | `JsonRpcError`, `RpcErrorPayload`, `RequestId`, `ErrorObject`, `Request`, `Notification`, `Response`, `Message`, `Packet`, `decodeMessage`/`encodeMessage`, `decodePacket`/`encodePacket`, `FrameDecoder`, `framePayload`, `encodeFrame`, `feedChunk`, `feedMessages`, `finishDecoder`, `frameChunkStream`, `decodeMessageStream`, `encodeMessageStream`, `decodeStreamStrict`, `Router`, `onRequest`/`onTypedRequest`/`onNotification`/`onTypedNotification`, `dispatchMessage`/`dispatchPacket`, `PendingTracker`                                                                                                           | Custom `Content-Length` header parsing, frame formatting, and manual `responseOk`/`responseErr`/`notification` builders in `compiler/lsp/lsp_proto.tky`                                     |
| `std/lsp`     | `LspError`, `Position`, `Range`, `Location`, `DiagnosticSeverity`, `Diagnostic`, `MarkupKind`, `MarkupContent`, `Hover`, `CompletionItemKind`, `CompletionItem`, `Command`, `CodeLens`, `TextEdit`, `WorkspaceEdit`, `TextDocumentSyncKind`, `ClientInfo`, `ServerInfo`, `InitializeParams`, `ServerCapabilities`, `InitializeResult`, `PublishDiagnosticsParams`, `TextDocumentPositionParams`, `uriToPath`/`pathToUri`, `LifecyclePhase`, `LspSession`, `ServerState`, `serverDispatch`, `publishDiagnosticsNotification`, `hoverResponse`, `locationResponse`, `completionResponse`, `codeLensResponse`, `decodeLspStream` | `LspRange`, `LspDiagnostic`, `uriToPath`/`pathToUri`, `initializeResult`, `publishDiagnostics`, `hoverResult`, `locationResult`, and manual lifecycle dispatch in `compiler/lsp/server.tky` |
