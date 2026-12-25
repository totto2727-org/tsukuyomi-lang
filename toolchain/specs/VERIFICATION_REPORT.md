# `tky-runtime` Formal Verification & ThreadSanitizer Hardening Report

## Summary

All five verification layers for `crates/tky-runtime` pass with zero errors and zero warnings:

| Layer | Artifact | Tool / Command | Result |
| --- | --- | --- | --- |
| **FSL 5 Fiber Lifecycle** | `specs/runtime_fiber_lifecycle.fsl` | `fslc check`, `verify --engine explicit --deadlock error --vacuity error`, `verify --engine induction` | `ok` (0 warnings); explicit: `verified` (164 states @ depth 8) / `proved` (201 states, full closure @ depth 11); induction: `proved` |
| **FSL 5 Perceus RC** | `specs/runtime_perceus_rc.fsl` | `fslc check`, `verify --engine explicit --deadlock error --vacuity error`, `verify --engine induction` | `ok` (0 warnings); explicit: `proved` (25 states, full closure @ depth 4); induction: `proved` |
| **FSL Conformance Replay** | `crates/tky-runtime/tests/formal_conformance.rs` + `specs/testplans/*.json` | `cargo test -p tky-runtime` | 228/228 Perceus RC testplan cases replayed directly against `libtky_rt.a` + 519/519 Fiber Lifecycle cases + 3 M:N runtime witnesses (0 leaks) |
| **TLA+ M:N Scheduler** | `specs/mn_scheduler_wakeup.tla` + `.cfg` | `tlc -workers auto -config specs/mn_scheduler_wakeup.cfg specs/mn_scheduler_wakeup.tla` | 0 errors; **18,461 states generated, 8,293 distinct states**, depth 29; `TypeOK`, `NoStackRace`, `NoLostWakeup`, `StructuredMainCompletion`, and `Termination` proved |
| **ThreadSanitizer Stress** | `crates/tky-runtime/tests/tsan_stress.c` | `clang -std=c11 -O1 -g -fsanitize=thread` (6 OS workers, 5 consecutive runs) | 5/5 PASS; 0 data races, 0 crashes, `rc_ops=1536`, `scope_finalizers=96`, `live_allocations=0` |
| **AEL Linkage** | `.ael/system.k`, `.ael/kcl.mod`, `.ael/ael.lock` | `AEL_NO_DAEMON=1 ael check --no-daemon` | 15 entities, **0 errors, 0 warnings**, 178/178 symbols (100%), 19/19 verifier anchors resolved |

## Bugs Caught & Fixed in `crates/tky-runtime`

1. **Critical: `_Thread_local tls_worker` CSE across stackful fiber switches (`crates/tky-runtime/csrc/tky_rt.c`)**
   - **Caught by**: ThreadSanitizer (`CHECK failed: tsan_rtl_proc.cpp:46` + data race in `fiber_yield_to_sched` vs `worker_thread_main`).
   - **Root cause**: At `-O1`/`-O2`, Apple Clang cached the `_Thread_local` address of `tls_worker` in a callee-saved register across `tky_ctx_switch`. When a fiber migrated to a different OS worker thread and yielded again, it read the *previous* worker's `TkyWorker*` and switched onto the wrong worker's scheduler stack (`w->sched_ctx`) and TSan fiber handle.
   - **Fix**: Replaced `_Thread_local tls_worker` with POSIX `pthread_key_t g_worker_key` accessed through `__attribute__((noinline)) tky_current_worker()` and marked `fiber_yield_to_sched` `__attribute__((noinline))`.

2. **Non-atomic `g_sched.shutdown` C11 data race (`crates/tky-runtime/csrc/tky_rt.c`)**
   - **Caught by**: Static concurrency audit & TSan audit.
   - **Root cause**: `g_sched.shutdown` was a plain `bool` written under `g_sched.run_mu` by the finishing worker thread while `timer_thread_main` read it under `g_sched.timer_mu`.
   - **Fix**: Converted `g_sched.shutdown` to `_Atomic bool` with `atomic_init` and acquire/release loads/stores.

3. **`tky_scope_acquire_release` lost concurrent cancellation and broke nested masking (`crates/tky-runtime/csrc/tky_rt.h`, `tky_rt.c`)**
   - **Caught by**: FSL 5 Scope finalizer modeling & concurrency audit.
   - **Root cause**: Clearing `ctx->cancelled` via `atomic_exchange(&ctx->cancelled, 0)` during `release_fn` allowed a concurrent sibling `tky_fiber_cancel` to interrupt a running finalizer and broke nested `@scope.acquireRelease` masking.
   - **Fix**: Replaced the unused `_pad` slot in `TkyFiberCtx` with `_Atomic uint32_t cancel_mask_depth` (preserving struct size and ABI offsets). `tky_scope_acquire_release` increments/decrements `cancel_mask_depth` around `release_fn`, and `tky_safepoint`, `tky_yield_from_safepoint`, `tky_clock_sleep_ms`, `sched_park_timer`, and `timer_thread_main` only observe `cancelled` when `cancel_mask_depth == 0`.

4. **`tky_fiber_all` returned `TKY_DONE_CANCELLED` instead of `TKY_DONE_ERR` (`crates/tky-runtime/csrc/tky_rt.c`)**
   - **Caught by**: `real_runtime_witness_fiber_all_prioritizes_err_over_cancelled` in `crates/tky-runtime/tests/formal_conformance.rs`.
   - **Root cause**: When an earlier child in `tky_fiber_all` became `TKY_DONE_CANCELLED` due to a later sibling failing with `TKY_DONE_ERR`, the loop latched the first non-`OK` status (`TKY_DONE_CANCELLED`) and discarded the `TKY_DONE_ERR` outcome.
   - **Fix**: Updated `tky_fiber_all` to prioritize `TKY_DONE_ERR` over `TKY_DONE_CANCELLED`, matching `tky_fiber_zip`, while releasing any superseded cancelled value.

5. **`tky_fiber_handle_drop` data race and leak on unjoined detached fibers (`crates/tky-runtime/csrc/tky_rt.c`)**
   - **Caught by**: Concurrency audit & verified by detached-fork stress in `crates/tky-runtime/tests/tsan_stress.c`.
   - **Root cause**: Dropping an unjoined `TkyFiberHandle` read and overwrote `h->fiber->outcome.value` while the child fiber could still be executing on another worker thread (and leaked `outcome.value` if the child finished after the handle dropped).
   - **Fix**: Moved `tky_release(f->outcome.value)` into `tky_fiber_unref` when the final reference drops to 0.

6. **`g_live_allocs` memory ordering & non-inline FFI entrypoints (`crates/tky-runtime/csrc/tky_rt.c`)**
   - Upgraded `g_live_allocs` updates to `memory_order_acq_rel` to synchronize with `tky_live_allocations()` (`memory_order_acquire`).
   - Added TSan fiber hooks (`__tsan_get_current_fiber`, `__tsan_create_fiber`, `__tsan_switch_to_fiber`, `__tsan_destroy_fiber`) guarded by `__has_feature(thread_sanitizer)`.
   - Exported non-inline FFI wrappers `tky_rt_retain`, `tky_rt_release`, `tky_rt_is_unique`, and `tky_rt_safepoint` for Rust conformance testing against `libtky_rt.a`.

## Co-located Package Specifications (ADR 6)

Per [ADR 6](../../docs/adr/2026-12-21-todo-fsl-model-sync-and-minimal-scope.md), `specs/` retains only repository-wide runtime models (`runtime_fiber_lifecycle.fsl`, `runtime_perceus_rc.fsl`, `mn_scheduler_wakeup.tla`, `mn_scheduler_wakeup.cfg`), `specs/testplans/` (replayed by `crates/tky-runtime/tests/formal_conformance.rs`), and this summary report.

Package-owned `.fsl` / `.testplan.json` specification pairs (previously under `specs/<group>/` and `examples/*_proof/`) live directly beside their owning `std/<pkg>/` or `compiler/<pkg>/` packages. Former `flow` declarations have been retired in favor of `.tky`-to-`*.fsl` `TKY-SYNC` model sync (auto-synced by `tky prove`; read-only CI check via `tky prove --no-sync` / `--check-sync`, drift error `TKY-FSL-001`), including `std/ui/std_ui_markdown.fsl` and `examples/advanced_demo/order_lifecycle.fsl`:

| Previous Group | Migrated Owning Package Locations |
| --- | --- |
| `specs/compiler_and_core/` | `compiler/cache/compiler_build_cache.{fsl,testplan.json}`, `compiler/mir/compiler_perceus_mir_cow.{fsl,testplan.json}`, `compiler/pkg/compiler_wasm_target_matrix.{fsl,testplan.json}`, `std/cache/std_cache_lifecycle.{fsl,testplan.json}`, `std/pool/std_pool_lifecycle.{fsl,testplan.json}`, `std/pubsub/std_pubsub_lifecycle.{fsl,testplan.json}`, `std/cli/std_cli_resolution_editor.{fsl,testplan.json}`, `std/integration/std_collections_cow.{fsl,testplan.json}`, `std/schema/std_schema_nullability.{fsl,testplan.json}` |
| `specs/foreign_go/` | `compiler/foreign_go/foreign_go_cgo_ownership.{fsl,testplan.json}` |
| `specs/std_array_parallel/` | `std/array/array_parallel_dispatch.{fsl,testplan.json}` |
| `specs/std_cli_foundation/` | `std/bytes/std_bytes_simd_search.{fsl,testplan.json}`, `std/fs_walk/std_fs_ignore_walk.{fsl,testplan.json}`, `std/json/std_json_utf8_ndjson.{fsl,testplan.json}`, `std/term/std_term_color_policy.{fsl,testplan.json}` |
| `specs/std_cloudflare/` | `std/cloudflare/{hybrid_resource_resolution,per_request_env_isolation,workerd_multicluster_lifecycle}.{fsl,testplan.json}` |
| `specs/std_domain/` | `std/sandbox_vm/std_sandbox_vm.{fsl,testplan.json}`, `std/resilience/std_resilience.{fsl,testplan.json}`, `std/sql_sqlite/std_sql_tx.{fsl,testplan.json}`, `std/stream/std_stream_backpressure.{fsl,testplan.json}`, `std/ui/std_ui_signal_scope.{fsl,testplan.json}` |
| `specs/std_http_tls/` | `std/http_tls/http_client_security_guard.{fsl,testplan.json}`, `std/http_server/http2_frame_dos_guard.{fsl,testplan.json}` |
| `specs/std_lsp_vscode/` | `std/jsonrpc/std_jsonrpc_framing.{fsl,testplan.json}`, `std/lsp/std_lsp_lifecycle.{fsl,testplan.json}`, `std/vscode/std_vscode_scope_disposal.{fsl,testplan.json}` |
| `specs/std_p1a/` | `std/csv/std_csv_parser.{fsl,testplan.json}`, `std/toml/std_toml_parser.{fsl,testplan.json}`, `std/encoding/std_encoding_roundtrip.{fsl,testplan.json}`, `std/regex/std_regex_linear_nfa.{fsl,testplan.json}`, `std/url/std_url_normalization.{fsl,testplan.json}` |
| `specs/std_p1b/` | `std/binary/std_binary_bounds.{fsl,testplan.json}`, `std/compress/std_compress_frame_integrity.{fsl,testplan.json}`, `std/crypto/std_crypto_mac_ed25519.{fsl,testplan.json}` |
| `specs/std_p1c_formats/` | `std/markdown/std_markdown_stream.{fsl,testplan.json}`, `std/mime/std_mime_multipart.{fsl,testplan.json}`, `std/xml/std_xml_stack.{fsl,testplan.json}`, `std/yaml/std_yaml_anchors.{fsl,testplan.json}` |
| `specs/std_p1d_net_id_text/` | `std/glob/std_glob_sandbox.{fsl,testplan.json}`, `std/ip/std_ip_cidr.{fsl,testplan.json}`, `std/semver/std_semver_order.{fsl,testplan.json}`, `std/unicode/std_unicode_grapheme.{fsl,testplan.json}`, `std/uuid/std_uuid_v1_v8.{fsl,testplan.json}`, `std/varint/std_varint_codec.{fsl,testplan.json}` |
| `specs/std_p2a_obs_service/` | `std/http_server/std_http_router_middleware.{fsl,testplan.json}`, `std/metrics/std_metrics_registry.{fsl,testplan.json}`, `std/otel/std_otel_span_scope.{fsl,testplan.json}`, `std/rpc/std_rpc_protocol_stream.{fsl,testplan.json}` |
| `specs/std_p2b_num_graph_parser_i18n/` | `std/graph/std_graph_topo_rbt.{fsl,testplan.json}`, `std/i18n/std_i18n_bcp47_plural.{fsl,testplan.json}`, `std/num/std_num_decimal_rational.{fsl,testplan.json}`, `std/parser/std_parser_chunk_attempt.{fsl,testplan.json}` |
| `specs/std_p2c_cred_core/` | `std/cred/cred_jwt_verification.{fsl,testplan.json}`, `std/datetime/cron_schedule_monotonicity.{fsl,testplan.json}`, `std/resilience/resilience_schedule_semaphore.{fsl,testplan.json}`, `std/cache/weighted_cache_lru_ttl.{fsl,testplan.json}` |
| `specs/std_p3a_math_ds_archive/` | `std/archive/archive_tar_zip_roundtrip_traversal_guard.{fsl,testplan.json}`, `std/deque/deque_fifo_lifo_invariants.{fsl,testplan.json}`, `std/heap/heap_priority_order.{fsl,testplan.json}` |
| `specs/std_p3b_dns_proto_mcp/` | `std/dns/dns_pointer_loop_guard.{fsl,testplan.json}`, `std/mcp/mcp_session_capability_lifecycle.{fsl,testplan.json}`, `std/proto/proto_wire_roundtrip.{fsl,testplan.json}` |
| `specs/std_quote_sql_db/` | `compiler/db_cli/db_migrate_checksum_lint.{fsl,testplan.json}`, `std/quote/quote_capture_purity.{fsl,testplan.json}`, `std/sql/sql_query_rls_join.{fsl,testplan.json}` |

Tests live with the behavior they exercise. For example, `std/stream/stream_resilience_conformance_test.tky` checks stream operations and `std/ui/ui_signal_conformance_test.tky` checks signal behavior. Suites that require a higher-level dependency or a native bridge live in the narrowest package that can run them, including `std/oracle/json_conformance_test.tky`, `std/sandbox_local/sandbox_conformance_test.tky` and `std/sql_sqlite/live_sqlite_conformance_e2e_test.tky`.
