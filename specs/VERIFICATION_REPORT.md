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
