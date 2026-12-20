# `std/` Priority 2 Shard A (`@otel`, `@metrics`, `@http_server`, `@rpc`) Verification Report

## Summary

All four Effect-native, 100% pure portable `.tky` standard library packages (`std/otel/`, `std/metrics/`, `std/http_server/`, `std/rpc/`), all four FSL 5 specifications (`specs/std_p2a_obs_service/*.fsl` + `*.testplan.json`), the `fsl-testgen` Protocol 1 generated conformance suites, and the native `tky prove` + `@pbt` + `@oracle` + full depth-4 replay suite (`examples/std_p2a_obs_service_proof/`) pass every verification layer with **0 errors**, **0 warnings**, **0 counterexamples**, **0 failures**, and **0 Perceus RC leaks**.

| Layer | Artifact | Tool / Command | Result |
| --- | --- | --- | --- |
| **FSL 5 OTel Span Scope** | `specs/std_p2a_obs_service/std_otel_span_scope.fsl` | `fslc check`, `verify`, `--engine induction`, `--engine explicit --depth 16 --deadlock error --vacuity error` | `ok` (0 warnings); induction: **`proved` (unbounded)**; explicit: **`proved`** (`closure: True`, 65 states, depth 13, 8 invariants/bounds, 5 reachables) |
| **FSL 5 Metrics Registry** | `specs/std_p2a_obs_service/std_metrics_registry.fsl` | `fslc check`, `verify`, `--engine induction`, `--engine explicit --depth 16 --deadlock error --vacuity error` | `ok` (0 warnings); induction: **`proved` (unbounded)**; explicit: **`proved`** (`closure: True`, 441 states, depth 11, 10 invariants/bounds, 4 reachables) |
| **FSL 5 HTTP Router & Middleware** | `specs/std_p2a_obs_service/std_http_router_middleware.fsl` | `fslc check`, `verify`, `--engine induction`, `--engine explicit --depth 16 --deadlock error --vacuity error` | `ok` (0 warnings); induction: **`proved` (unbounded)**; explicit: **`proved`** (`closure: True`, 12 states, depth 3, 6 invariants/bounds, 5 reachables) |
| **FSL 5 RPC Protocol & Stream** | `specs/std_p2a_obs_service/std_rpc_protocol_stream.fsl` | `fslc check`, `verify`, `--engine induction`, `--engine explicit --depth 16 --deadlock error --vacuity error` | `ok` (0 warnings); induction: **`proved` (unbounded)**; explicit: **`proved`** (`closure: True`, 37 states, depth 5, 7 invariants/bounds, 4 reachables) |
| **FSL 5 Depth-4 Testplans** | `specs/std_p2a_obs_service/*.testplan.json` | `fslc testplan --depth 4` | `std_otel_span_scope`: 117 cases (199,756 bytes); `std_metrics_registry`: 217 cases (565,599 bytes); `std_http_router_middleware`: 91 cases (135,302 bytes); `std_rpc_protocol_stream`: 254 cases (413,337 bytes); total **679 cases**, 1,313,994 bytes (every file strictly `< 1 MB`) |
| **`fsl-testgen` Plugin Check & Generate** | `_build/bin/fsl-testgen-target-tky` + `conf_*/*_conformance_wbtest.tky` | `fsl-testgen plugin-check`, `fsl-testgen generate --target tky`, `fsl-testgen-target-tky --testplan` | `plugin-check`: **24 checks, 0 failed**; `generate --target tky`: exit 0 (4,395 bytes stdout, compose input); depth-4 `--testplan` emission verified exit 0 on all 4 plans; **94 inline compiled depth-1 conformance harnesses** (16 + 15 + 27 + 36) wired directly to real adapters |
| **Native `tky prove`** | `examples/std_p2a_obs_service_proof/proofs.tky` | `./_build/bin/tky prove examples/std_p2a_obs_service_proof` | Exit 0: **30 contract obligations + 4 native flows PROVED** (`OtelSpanLifecycle`, `MetricsRegistryLifecycle`, `HttpPipelineLifecycle`, `RpcCallStreamLifecycle`) |
| **Workspace & Wasm Checks** | `.` and `examples/std_p2a_obs_service_proof` | `./_build/bin/tky check .`, `./_build/bin/tky check --target wasm examples/std_p2a_obs_service_proof` | Exit 0 (`OK: checked .`, `OK: checked examples/std_p2a_obs_service_proof`); **0 `foreign` declarations** |
| **Cranelift Execution** | `examples/std_p2a_obs_service_proof` | `./_build/bin/tky run --backend cranelift examples/std_p2a_obs_service_proof` | Exit 0 (`std_p2a_obs_service_proof=ok contracts=17 flows=4`) |
| **Full Test, Conformance, Replay, `@pbt`, `@oracle` Suite** | `examples/std_p2a_obs_service_proof` (+ bundled `std/*`) | `./_build/bin/tky test examples/std_p2a_obs_service_proof` | Exit 0: **348/348 PASS**, **0 failures**, **0 Perceus RC leaks** (includes 94/94 inline `fsl-testgen` conformance tests, **679/679** full depth-4 JSON replay cases, 13 P2-A package unit tests, 3 `@pbt` property suites, 2 `@oracle` MBT suites, 1 `@oracle` Tear concurrency suite, and 1 end-to-end 4-package `Layer.provideMerge` integration test) |

## Package Deliverables & Effect-ization Design

1. **`std/otel/` (`@otel`)**:
   - W3C Trace Context Level 1 `traceparent` / `tracestate` strict parser/formatter and case-insensitive header propagation (`extractContext`, `injectContext`).
   - Structured `Schema`-derived `OtelErrorKind` / `OtelErrorInfo` and `! [OtelError]` error row.
   - `TimeSource` DI capability (`LiveTimeSourceLayer` backed by host `Clock`, `DeterministicTimeSourceLayer` for pure `@oracle` / `@pbt` verification) and `Tracer` capability (`MemoryTracerLayer`, `NoopTracerLayer`).
   - `Scope`-bound `withSpan`, `withSpanOptions`, `withSpanResult`, `withSpanRaising` closing spans with `StatusOk` / `StatusError` / `StatusError "cancelled"` on normal exit, error, and `@clock.timeout` fiber cancellation.
   - Explicit typed `Span` / `SpanHandle` / `SpanStatus` accessors avoiding `lower.tky` `findFieldIndexFallback` collisions.

2. **`std/metrics/` (`@metrics`)**:
   - Exact milli-unit `Int` quantities (`1000 == 1.0`) for deterministic cross-backend formatting (`formatMillis`, `formatQuantile`, `canonicalLabelsKey`).
   - `Counter`, `Gauge`, `Histogram` (cumulative buckets), and `Summary` (nearest-rank quantiles) with strict validation (`InvalidMetricName`, `InvalidLabelName`, `NegativeCounterIncrement`, `EmptyBuckets`, `UnsortedBuckets`, `InvalidQuantile`, `MetricTypeConflict`).
   - Structured `Schema`-derived `MetricErrorKind` / `MetricErrorInfo` and `! [MetricError]` error row.
   - `Metrics` capability with `MemoryMetricsLayer` and `NoopMetricsLayer`, plus deterministic Prometheus 0.0.4 text exposition renderer.

3. **`std/http_server/` (`@http_server`)**:
   - Sans-IO HTTP/1.1 wire codec (`parseHttp1Request`, `formatHttp1Response`), typed `HttpRouter` (static, `:param`, `*wildcard`, query params, sub-router mounting, 404 vs 405 with canonical `Allow` header), and `/metrics` Prometheus exposition handler.
   - `HttpMiddleware.make` composition preserving exact outer-to-inner ordering: `errorMappingMiddleware`, `bearerAuthMiddleware`, `bearerTokenSetAuthMiddleware`, `tracingMiddleware`, `metricsMiddleware`, and `corsMiddleware`.
   - SSE framing over `@stream.Stream` (`formatSseEvent`, `parseSseFrames`, `sseStreamEncode`, `sseStreamToResponse`, `sseStreamFromResponse`).
   - Structured `Schema`-derived `HttpServerErrorKind` / `HttpServerErrorInfo`, `! [HttpServerError]` error row, `HttpServer` capability, `MemoryHttpServerLayer` (DI over `@otel.Tracer`, `@metrics.Metrics`, `@otel.TimeSource`), and `Scope`-bound `withScopedServer`.

4. **`std/rpc/` (`@rpc`)**:
   - `@schema`-derived `RpcRequest`, `RpcResponse`, `RpcOutcome`, `RpcBatchRequest`, `RpcBatchResponse`, and `RpcStreamFrame` (`FrameChunk`, `FrameEnd`, `FrameError`) plus SSE frame conversion.
   - `RpcEndpoint` / `RpcStreamEndpoint`, `rpcMiddlewareMake` (`rpcAuthMiddleware`, `rpcTracingMiddleware`, `rpcMetricsMiddleware`), unary/batch/stream dispatch (`BatchEmpty`, `MethodNotFound`, `PayloadDecodeFailed`, `ResponseDecodeFailed`, `Unauthorized`, `HandlerFailed`, `StreamFailed`).
   - Structured `Schema`-derived `RpcErrorKind` / `RpcErrorInfo`, `! [RpcError]` error row, `RpcTransport` capability, `HttpRpcTransportLayer` layered seamlessly atop `@http_server.HttpServer`, `mountRpcOnHttpServer`, and `Scope`-bound `withScopedRpcStream`.

## Hygiene & Boundary Notes

- Writable boundary strictly respected: `std/otel/`, `std/metrics/`, `std/http_server/`, `std/rpc/`, `specs/std_p2a_obs_service/`, and `examples/std_p2a_obs_service_proof/`.
- `allow(`: 0 matches.
- `<<` (heredocs): 0 matches.
- `Layer.merge` / `Layer.mergeAll`: 0 matches (all compositions use `Layer.provideMerge` chains).
- `foreign `: 0 matches (100% pure portable `.tky`).
- Design note: inline compiled `fsl-testgen-target-tky` harnesses use `--depth 1` (94 tests) to avoid a 46.8 MB single-file `tky_test_runner.c` under `clang -O2`, while `specs/std_p2a_obs_service/*.testplan.json` retains all 679 `--depth 4` cases and `examples/std_p2a_obs_service_proof/replay.tky` replays **679/679** cases directly through the exact same 4 real `@oracle.ConformanceAdapter`s.
- No `_build/`, `target/`, or compiled binaries committed.
