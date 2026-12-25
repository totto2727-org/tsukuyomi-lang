#include "tky_rt.h"

#include <assert.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>

/* ============================================================================
 * High-Contention ThreadSanitizer (TSan) Stress Suite for tky-runtime
 *
 * Exercises across 6 OS worker threads:
 *   1. Parallel @fiber.zip & @fiber.all with cross-worker fiber migration
 *   2. Safepoint cooperative yields (tky_safepoint / tky_fiber_yield_now)
 *   3. Non-blocking timers (tky_clock_sleep_ms) racing with sibling error cancel
 *   4. Nested @scope.acquireRelease uninterruptible LIFO finalizers
 *   5. Concurrent Perceus retain/release/is_unique & box drop cascades
 *   6. Unjoined detached tky_fiber_fork handle drop while child runs
 *   7. Zero-leak check: tky_live_allocations() == 0 at shutdown
 * ========================================================================== */

static _Atomic int64_t g_scope_finalizers_run = 0;
static _Atomic int64_t g_concurrent_rc_ops = 0;
static _Atomic int64_t g_detached_completed = 0;

static TkyStatus rc_stress_worker(
    TkyFiberCtx* ctx,
    const TkyEnv* env,
    const TkyVal* captures,
    uint32_t argc,
    const TkyVal* argv,
    TkyOutcome* out
) {
    (void)env;
    (void)argc;
    (void)argv;
    TkyVal shared_box = captures[0];

    for (int i = 0; i < 64; i++) {
        TkyStatus st = tky_safepoint(ctx);
        if (st != TKY_DONE_OK) {
            out->value = tky_unit();
            return st;
        }
        if ((i & 7) == 0) {
            st = tky_fiber_yield_now(ctx);
            if (st != TKY_DONE_OK) {
                out->value = tky_unit();
                return st;
            }
        }

        /* Shared retain/release on cross-fiber object */
        TkyVal r1 = tky_retain(shared_box);
        TkyVal child = tky_box_get(r1, 0);
        assert(!tky_is_unique(r1));
        tky_release(child);
        tky_release(r1);

        /* Unique allocation + is_unique check + drop cascade */
        TkyVal leaf = tky_str_from_cstr("perceus-tsan-leaf");
        assert(tky_is_unique(leaf));
        TkyVal fields[1] = { leaf };
        TkyVal parent = tky_box_new(TKY_OBJ_RECORD, 1, 1, fields);
        assert(tky_is_unique(parent));
        assert(!tky_is_unique(leaf));
        tky_release(leaf); /* now sole owner is parent */
        tky_release(parent); /* cascades drop to leaf */

        atomic_fetch_add_explicit(&g_concurrent_rc_ops, 1, memory_order_relaxed);
    }

    out->value = tky_int(1);
    return TKY_DONE_OK;
}

static TkyStatus acq_id(
    TkyFiberCtx* ctx,
    const TkyEnv* env,
    const TkyVal* captures,
    uint32_t argc,
    const TkyVal* argv,
    TkyOutcome* out
) {
    (void)ctx;
    (void)env;
    (void)argc;
    (void)argv;
    out->value = tky_retain(captures[0]);
    return TKY_DONE_OK;
}

static TkyStatus rel_lifo_check(
    TkyFiberCtx* ctx,
    const TkyEnv* env,
    const TkyVal* captures,
    uint32_t argc,
    const TkyVal* argv,
    TkyOutcome* out
) {
    (void)env;
    (void)argc;
    /* captures[0] = ref tracking expected next LIFO id */
    TkyVal expected_ref = captures[0];
    int64_t my_id = argv[0].i64;

    /* Yield inside finalizer to prove uninterruptible cancel_mask_depth */
    TkyStatus st = tky_fiber_yield_now(ctx);
    assert(st == TKY_DONE_OK);

    int64_t prev = tky_ref_get(expected_ref);
    assert(prev == my_id);
    tky_ref_set(expected_ref, my_id - 1);
    atomic_fetch_add_explicit(&g_scope_finalizers_run, 1, memory_order_relaxed);

    out->value = tky_unit();
    return TKY_DONE_OK;
}

static TkyStatus use_sleep_cancel(
    TkyFiberCtx* ctx,
    const TkyEnv* env,
    const TkyVal* captures,
    uint32_t argc,
    const TkyVal* argv,
    TkyOutcome* out
) {
    (void)env;
    (void)argc;
    (void)argv;
    int64_t ms = captures[0].i64;
    TkyStatus st = tky_clock_sleep_ms(ctx, ms);
    out->value = tky_unit();
    return st;
}

static TkyStatus use_inner_scope(
    TkyFiberCtx* ctx,
    const TkyEnv* env,
    const TkyVal* captures,
    uint32_t argc,
    const TkyVal* argv,
    TkyOutcome* out
) {
    (void)argc;
    (void)argv;
    TkyVal expected_ref = captures[0];
    TkyVal sleep_ms = captures[1];

    TkyVal cap2[1] = { tky_int(2) };
    TkyVal acq2 = tky_closure_new(acq_id, 1, cap2);
    TkyVal rel_cap[1] = { expected_ref };
    TkyVal rel2 = tky_closure_new(rel_lifo_check, 1, rel_cap);
    TkyVal use_cap[1] = { sleep_ms };
    TkyVal use2 = tky_closure_new(use_sleep_cancel, 1, use_cap);

    TkyStatus st = tky_scope_acquire_release(ctx, env, acq2, rel2, use2, out);
    tky_release(acq2);
    tky_release(rel2);
    tky_release(use2);
    return st;
}

static TkyStatus sleeping_scoped_fiber(
    TkyFiberCtx* ctx,
    const TkyEnv* env,
    const TkyVal* captures,
    uint32_t argc,
    const TkyVal* argv,
    TkyOutcome* out
) {
    (void)argc;
    (void)argv;
    TkyVal expected_ref = tky_ref_new(2);
    TkyVal sleep_ms = captures[0];

    TkyVal cap1[1] = { tky_int(1) };
    TkyVal acq1 = tky_closure_new(acq_id, 1, cap1);
    TkyVal rel_cap[1] = { expected_ref };
    TkyVal rel1 = tky_closure_new(rel_lifo_check, 1, rel_cap);
    TkyVal inner_caps[2] = { expected_ref, sleep_ms };
    TkyVal use1 = tky_closure_new(use_inner_scope, 2, inner_caps);

    TkyStatus st = tky_scope_acquire_release(ctx, env, acq1, rel1, use1, out);
    assert(tky_ref_get(expected_ref) == 0);

    tky_release(acq1);
    tky_release(rel1);
    tky_release(use1);
    tky_release(expected_ref);
    return st;
}

static TkyStatus failing_sibling_fiber(
    TkyFiberCtx* ctx,
    const TkyEnv* env,
    const TkyVal* captures,
    uint32_t argc,
    const TkyVal* argv,
    TkyOutcome* out
) {
    (void)env;
    (void)captures;
    (void)argc;
    (void)argv;
    (void)tky_clock_sleep_ms(ctx, 2);
    TkyVal msg = tky_str_from_cstr("sibling-err");
    TkyVal fields[1] = { msg };
    out->value = tky_box_new(TKY_OBJ_ERROR, 1, 1, fields);
    tky_release(msg);
    return TKY_DONE_ERR;
}

static TkyStatus detached_fiber_fn(
    TkyFiberCtx* ctx,
    const TkyEnv* env,
    const TkyVal* captures,
    uint32_t argc,
    const TkyVal* argv,
    TkyOutcome* out
) {
    (void)env;
    (void)captures;
    (void)argc;
    (void)argv;
    (void)tky_fiber_yield_now(ctx);
    out->value = tky_str_from_cstr("detached-outcome");
    atomic_fetch_add_explicit(&g_detached_completed, 1, memory_order_release);
    return TKY_DONE_OK;
}

static TkyStatus stress_main(TkyFiberCtx* ctx, const TkyEnv* env, TkyOutcome* out) {
    /* 1. High-contention @fiber.all Perceus RC + cooperative yield stress */
    TkyVal shared_leaf = tky_str_from_cstr("shared-across-workers");
    TkyVal sf[1] = { shared_leaf };
    TkyVal shared_box = tky_box_new(TKY_OBJ_RECORD, 0, 1, sf);
    tky_release(shared_leaf);

    const uint32_t N_RC = 24;
    TkyVal rc_thunks[24];
    for (uint32_t i = 0; i < N_RC; i++) {
        TkyVal caps[1] = { shared_box };
        rc_thunks[i] = tky_closure_new(rc_stress_worker, 1, caps);
    }
    TkyVal rc_list = tky_list_new(N_RC, rc_thunks);
    TkyOutcome rc_out = { tky_unit() };
    TkyStatus st = tky_fiber_all(ctx, env, rc_list, &rc_out);
    assert(st == TKY_DONE_OK);
    tky_release(rc_out.value);
    tky_release(rc_list);
    for (uint32_t i = 0; i < N_RC; i++) tky_release(rc_thunks[i]);
    tky_release(shared_box);

    /* 2. Repeated @fiber.zip & @fiber.all sibling-error cancellation + LIFO Scope finalizers */
    for (int round = 0; round < 12; round++) {
        TkyVal sleep_cap[1] = { tky_int(500) };
        TkyVal left = tky_closure_new(sleeping_scoped_fiber, 1, sleep_cap);
        TkyVal right = tky_closure_new(failing_sibling_fiber, 0, NULL);
        TkyOutcome zip_out = { tky_unit() };
        st = tky_fiber_zip(ctx, env, left, right, &zip_out);
        assert(st == TKY_DONE_ERR);
        tky_release(zip_out.value);
        tky_release(left);
        tky_release(right);

        /* Also test @fiber.all with 3 sleepers + 1 failing sibling */
        TkyVal all_thunks[4];
        all_thunks[0] = tky_closure_new(sleeping_scoped_fiber, 1, sleep_cap);
        all_thunks[1] = tky_closure_new(sleeping_scoped_fiber, 1, sleep_cap);
        all_thunks[2] = tky_closure_new(failing_sibling_fiber, 0, NULL);
        all_thunks[3] = tky_closure_new(sleeping_scoped_fiber, 1, sleep_cap);
        TkyVal list = tky_list_new(4, all_thunks);
        TkyOutcome all_out = { tky_unit() };
        st = tky_fiber_all(ctx, env, list, &all_out);
        assert(st == TKY_DONE_ERR);
        tky_release(all_out.value);
        tky_release(list);
        for (int i = 0; i < 4; i++) tky_release(all_thunks[i]);
    }

    /* 3. Detached unjoined tky_fiber_fork handle drop while child executes */
    for (int i = 0; i < 8; i++) {
        TkyVal fn = tky_closure_new(detached_fiber_fn, 0, NULL);
        TkyOutcome fh = { tky_unit() };
        st = tky_fiber_fork(ctx, env, fn, &fh);
        assert(st == TKY_DONE_OK);
        /* Drop handle immediately without joining! */
        tky_release(fh.value);
        tky_release(fn);
    }
    /* Wait briefly for detached fibers to finish before main exits */
    while (atomic_load_explicit(&g_detached_completed, memory_order_acquire) < 8) {
        (void)tky_clock_sleep_ms(ctx, 2);
    }

    out->value = tky_unit();
    return TKY_DONE_OK;
}

int main(void) {
    setenv("TKY_WORKERS", "6", 1);
    int rc = tky_runtime_run(stress_main);
    assert(rc == 0);

    int64_t live = tky_live_allocations();
    int64_t rc_ops = atomic_load(&g_concurrent_rc_ops);
    int64_t fins = atomic_load(&g_scope_finalizers_run);
    printf("TSAN STRESS PASS: rc_ops=%lld scope_finalizers=%lld live_allocations=%lld\n",
           (long long)rc_ops, (long long)fins, (long long)live);
    assert(rc_ops == 24 * 64);
    assert(fins == 12 * (2 + 6)); /* 12 rounds * (1 zip sleeper + 3 all sleepers) * 2 scopes each */
    assert(live == 0);
    return 0;
}
