const std = @import("std");
const abi = @import("abi.zig");
const rc = @import("rc.zig");
const fiber = @import("fiber.zig");
const collections = @import("collections.zig");
const string = @import("string.zig");
const os = @import("os.zig");

const c = std.c;
extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

var g_tsan_mu: c.pthread_mutex_t = c.PTHREAD_MUTEX_INITIALIZER;

// ============================================================================
// Migrated from tests/tsan_freeze.c
// ============================================================================
fn readFrozen(
    ctx: ?*abi.TkyFiberCtx,
    _: ?*const abi.TkyEnv,
    captures: ?[*]const abi.TkyVal,
    _: u32,
    _: ?[*]const abi.TkyVal,
    out: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    std.debug.assert(abi.objMeta(captures.?[0].payload.obj.?).shared == abi.SHARED_ATOMIC);
    var i: usize = 0;
    while (i < 64) : (i += 1) {
        const array = rc.retain(captures.?[0]);
        const element = collections.tky_array_get(array, 0);
        std.debug.assert(abi.objMeta(element.payload.obj.?).shared == abi.SHARED_ATOMIC);
        std.debug.assert(string.tky_str_len(element) == 4);
        rc.release(element);
        rc.release(array);
        if (i % 8 == 0) {
            const st = fiber.tky_fiber_yield_now(ctx.?);
            std.debug.assert(st == abi.TKY_DONE_OK);
        }
    }
    out.?.value = abi.tkyUnit();
    return abi.TKY_DONE_OK;
}

fn freezeMain(ctx: ?*abi.TkyFiberCtx, env: ?*const abi.TkyEnv, out: ?*abi.TkyOutcome) callconv(.c) c_int {
    const local = collections.tky_mut_array_new();
    const leaf = string.tky_str_from_cstr("leaf");
    collections.tky_mut_array_push(local, leaf);
    rc.release(leaf);
    const frozen = collections.tky_mut_array_to_array(local);
    std.debug.assert(frozen.payload.obj == local.payload.obj);
    rc.release(local);

    var readers: [24]abi.TkyVal = undefined;
    for (&readers) |*r| {
        const cap = [_]abi.TkyVal{frozen};
        r.* = rc.tky_closure_new(readFrozen, 1, &cap);
    }
    rc.release(frozen);
    const arr = collections.tky_array_new(24, &readers);
    for (readers) |r| rc.release(r);
    const status = fiber.tky_fiber_all_array(ctx.?, env, arr, out.?);
    rc.release(arr);
    return status;
}

test "tsan_freeze: 24 fibers reading frozen array across 6 workers" {
    _ = c.pthread_mutex_lock(&g_tsan_mu);
    defer _ = c.pthread_mutex_unlock(&g_tsan_mu);
    const base = rc.tky_live_allocations();
    _ = setenv("TKY_WORKERS", "6", 1);
    const exit_rc = fiber.tky_runtime_run(freezeMain);
    try std.testing.expectEqual(@as(c_int, 0), exit_rc);
    try std.testing.expectEqual(base, rc.tky_live_allocations());
}

// ============================================================================
// Migrated from tests/tsan_stress.c
// ============================================================================
var g_scope_finalizers_run: i64 = 0;
var g_concurrent_rc_ops: i64 = 0;
var g_detached_completed: i64 = 0;

fn rcStressWorker(
    ctx: ?*abi.TkyFiberCtx,
    _: ?*const abi.TkyEnv,
    captures: ?[*]const abi.TkyVal,
    _: u32,
    _: ?[*]const abi.TkyVal,
    out: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    const shared_box = captures.?[0];
    var i: usize = 0;
    while (i < 64) : (i += 1) {
        if (abi.isCancelled(ctx.?)) {
            out.?.value = abi.tkyUnit();
            return abi.TKY_DONE_CANCELLED;
        }
        var st = fiber.tky_rt_safepoint(ctx.?);
        if (st != abi.TKY_DONE_OK) {
            out.?.value = abi.tkyUnit();
            return st;
        }
        if ((i & 7) == 0) {
            st = fiber.tky_fiber_yield_now(ctx.?);
            if (st != abi.TKY_DONE_OK) {
                out.?.value = abi.tkyUnit();
                return st;
            }
        }

        const r1 = rc.retain(shared_box);
        const child = rc.tky_box_get(r1, 0);
        std.debug.assert(!rc.isUnique(r1));
        rc.release(child);
        rc.release(r1);

        const leaf = string.tky_str_from_cstr("perceus-tsan-leaf");
        std.debug.assert(rc.isUnique(leaf));
        const fields = [_]abi.TkyVal{leaf};
        const parent = rc.tky_box_new(abi.TKY_OBJ_RECORD, 1, 1, &fields);
        std.debug.assert(rc.isUnique(parent));
        std.debug.assert(!rc.isUnique(leaf));
        rc.release(leaf);
        rc.release(parent);

        _ = @atomicRmw(i64, &g_concurrent_rc_ops, .Add, 1, .monotonic);
    }
    out.?.value = abi.tkyInt(1);
    return abi.TKY_DONE_OK;
}

fn acqId(_: ?*abi.TkyFiberCtx, _: ?*const abi.TkyEnv, captures: ?[*]const abi.TkyVal, _: u32, _: ?[*]const abi.TkyVal, out: ?*abi.TkyOutcome) callconv(.c) c_int {
    out.?.value = rc.retain(captures.?[0]);
    return abi.TKY_DONE_OK;
}

fn relLifoCheck(ctx: ?*abi.TkyFiberCtx, _: ?*const abi.TkyEnv, captures: ?[*]const abi.TkyVal, _: u32, argv: ?[*]const abi.TkyVal, out: ?*abi.TkyOutcome) callconv(.c) c_int {
    const expected_ref = captures.?[0];
    const my_id = argv.?[0].payload.i64_val;
    const st = fiber.tky_fiber_yield_now(ctx.?);
    std.debug.assert(st == abi.TKY_DONE_OK);
    const prev = rc.tky_ref_get(expected_ref);
    std.debug.assert(prev == my_id);
    rc.tky_ref_set(expected_ref, my_id - 1);
    _ = @atomicRmw(i64, &g_scope_finalizers_run, .Add, 1, .monotonic);
    out.?.value = abi.tkyUnit();
    return abi.TKY_DONE_OK;
}

fn useSleepCancel(ctx: ?*abi.TkyFiberCtx, _: ?*const abi.TkyEnv, captures: ?[*]const abi.TkyVal, _: u32, _: ?[*]const abi.TkyVal, out: ?*abi.TkyOutcome) callconv(.c) c_int {
    const st = fiber.tky_clock_sleep_ms(ctx.?, captures.?[0].payload.i64_val);
    out.?.value = abi.tkyUnit();
    return st;
}

fn useInnerScope(ctx: ?*abi.TkyFiberCtx, env: ?*const abi.TkyEnv, captures: ?[*]const abi.TkyVal, _: u32, _: ?[*]const abi.TkyVal, out: ?*abi.TkyOutcome) callconv(.c) c_int {
    const expected_ref = captures.?[0];
    const sleep_ms = captures.?[1];
    const cap2 = [_]abi.TkyVal{abi.tkyInt(2)};
    const acq2 = rc.tky_closure_new(acqId, 1, &cap2);
    const rel_cap = [_]abi.TkyVal{expected_ref};
    const rel2 = rc.tky_closure_new(relLifoCheck, 1, &rel_cap);
    const use_cap = [_]abi.TkyVal{sleep_ms};
    const use2 = rc.tky_closure_new(useSleepCancel, 1, &use_cap);
    const st = fiber.tky_scope_acquire_release(ctx.?, env, acq2, rel2, use2, out.?);
    rc.release(acq2);
    rc.release(rel2);
    rc.release(use2);
    return st;
}

fn sleepingScopedFiber(ctx: ?*abi.TkyFiberCtx, env: ?*const abi.TkyEnv, captures: ?[*]const abi.TkyVal, _: u32, _: ?[*]const abi.TkyVal, out: ?*abi.TkyOutcome) callconv(.c) c_int {
    const expected_ref = rc.tky_ref_new(2);
    const sleep_ms = captures.?[0];
    const cap1 = [_]abi.TkyVal{abi.tkyInt(1)};
    const acq1 = rc.tky_closure_new(acqId, 1, &cap1);
    const rel_cap = [_]abi.TkyVal{expected_ref};
    const rel1 = rc.tky_closure_new(relLifoCheck, 1, &rel_cap);
    const inner_caps = [_]abi.TkyVal{ expected_ref, sleep_ms };
    const use1 = rc.tky_closure_new(useInnerScope, 2, &inner_caps);
    const st = fiber.tky_scope_acquire_release(ctx.?, env, acq1, rel1, use1, out.?);
    std.debug.assert(rc.tky_ref_get(expected_ref) == 0);
    rc.release(acq1);
    rc.release(rel1);
    rc.release(use1);
    rc.release(expected_ref);
    return st;
}

fn failingSiblingFiber(ctx: ?*abi.TkyFiberCtx, _: ?*const abi.TkyEnv, _: ?[*]const abi.TkyVal, _: u32, _: ?[*]const abi.TkyVal, out: ?*abi.TkyOutcome) callconv(.c) c_int {
    _ = fiber.tky_clock_sleep_ms(ctx.?, 2);
    const msg = string.tky_str_from_cstr("sibling-err");
    const fields = [_]abi.TkyVal{msg};
    out.?.value = rc.tky_box_new(abi.TKY_OBJ_ERROR, 1, 1, &fields);
    rc.release(msg);
    return abi.TKY_DONE_ERR;
}

fn detachedFiberFn(ctx: ?*abi.TkyFiberCtx, _: ?*const abi.TkyEnv, _: ?[*]const abi.TkyVal, _: u32, _: ?[*]const abi.TkyVal, out: ?*abi.TkyOutcome) callconv(.c) c_int {
    _ = fiber.tky_fiber_yield_now(ctx.?);
    out.?.value = string.tky_str_from_cstr("detached-outcome");
    _ = @atomicRmw(i64, &g_detached_completed, .Add, 1, .release);
    return abi.TKY_DONE_OK;
}

fn stressMain(ctx: ?*abi.TkyFiberCtx, env: ?*const abi.TkyEnv, out: ?*abi.TkyOutcome) callconv(.c) c_int {
    // 1. 24-fiber Perceus RC + yield stress
    const shared_leaf = string.tky_str_from_cstr("shared-across-workers");
    const sf = [_]abi.TkyVal{shared_leaf};
    const shared_box = rc.tky_box_new(abi.TKY_OBJ_RECORD, 0, 1, &sf);
    rc.release(shared_leaf);

    var rc_thunks: [24]abi.TkyVal = undefined;
    for (&rc_thunks) |*t| {
        const cap = [_]abi.TkyVal{shared_box};
        t.* = rc.tky_closure_new(rcStressWorker, 1, &cap);
    }
    const rc_arr = collections.tky_array_new(24, &rc_thunks);
    var rc_out: abi.TkyOutcome = .{};
    var st = fiber.tky_fiber_all_array(ctx.?, env, rc_arr, &rc_out);
    std.debug.assert(st == abi.TKY_DONE_OK);
    rc.release(rc_out.value);
    rc.release(rc_arr);
    for (rc_thunks) |t| rc.release(t);
    rc.release(shared_box);

    // 2. Repeated zip & all sibling-error cancellation + LIFO Scope finalizers
    var round: usize = 0;
    while (round < 12) : (round += 1) {
        const sleep_cap = [_]abi.TkyVal{abi.tkyInt(500)};
        const left = rc.tky_closure_new(sleepingScopedFiber, 1, &sleep_cap);
        const right = rc.tky_closure_new(failingSiblingFiber, 0, null);
        var zip_out: abi.TkyOutcome = .{};
        st = fiber.tky_fiber_zip(ctx.?, env, left, right, &zip_out);
        std.debug.assert(st == abi.TKY_DONE_ERR);
        rc.release(zip_out.value);
        rc.release(left);
        rc.release(right);

        const all_thunks = [_]abi.TkyVal{
            rc.tky_closure_new(sleepingScopedFiber, 1, &sleep_cap),
            rc.tky_closure_new(sleepingScopedFiber, 1, &sleep_cap),
            rc.tky_closure_new(failingSiblingFiber, 0, null),
            rc.tky_closure_new(sleepingScopedFiber, 1, &sleep_cap),
        };
        const arr = collections.tky_array_new(4, &all_thunks);
        var all_out: abi.TkyOutcome = .{};
        st = fiber.tky_fiber_all_array(ctx.?, env, arr, &all_out);
        std.debug.assert(st == abi.TKY_DONE_ERR);
        rc.release(all_out.value);
        rc.release(arr);
        for (all_thunks) |t| rc.release(t);
    }

    // 3. Detached unjoined fork handle drop while child runs
    var i: usize = 0;
    while (i < 8) : (i += 1) {
        const fn_val = rc.tky_closure_new(detachedFiberFn, 0, null);
        var fh: abi.TkyOutcome = .{};
        st = fiber.tky_fiber_fork(ctx.?, env, fn_val, &fh);
        std.debug.assert(st == abi.TKY_DONE_OK);
        rc.release(fh.value);
        rc.release(fn_val);
    }
    while (@atomicLoad(i64, &g_detached_completed, .acquire) < 8) {
        _ = fiber.tky_clock_sleep_ms(ctx.?, 2);
    }

    out.?.value = abi.tkyUnit();
    return abi.TKY_DONE_OK;
}

test "tsan_stress: 6-worker contention, cancellation, LIFO finalizers, RC zero leak" {
    _ = c.pthread_mutex_lock(&g_tsan_mu);
    defer _ = c.pthread_mutex_unlock(&g_tsan_mu);
    @atomicStore(i64, &g_scope_finalizers_run, 0, .seq_cst);
    @atomicStore(i64, &g_concurrent_rc_ops, 0, .seq_cst);
    @atomicStore(i64, &g_detached_completed, 0, .seq_cst);
    const base = rc.tky_live_allocations();
    _ = setenv("TKY_WORKERS", "6", 1);
    const exit_rc = fiber.tky_runtime_run(stressMain);
    try std.testing.expectEqual(@as(c_int, 0), exit_rc);
    try std.testing.expectEqual(@as(i64, 24 * 64), @atomicLoad(i64, &g_concurrent_rc_ops, .seq_cst));
    try std.testing.expectEqual(@as(i64, 12 * (2 + 6)), @atomicLoad(i64, &g_scope_finalizers_run, .seq_cst));
    try std.testing.expectEqual(base, rc.tky_live_allocations());
}

// ============================================================================
// Phase O1-B TSan Stress: central slab pool overflow, TkyFiber pool reuse,
// atomic join_state, env_mask propagation/cleanup, TLS cow_reuses.
// ============================================================================
const TSAN_SLAB_PER_PAIR: usize = 6000;

fn tsanSlabProducer(
    ctx: ?*abi.TkyFiberCtx,
    env: ?*const abi.TkyEnv,
    captures: ?[*]const abi.TkyVal,
    _: u32,
    _: ?[*]const abi.TkyVal,
    out: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    std.debug.assert(env.?.caps[5].tag == abi.TKY_TAG_OBJ);
    std.debug.assert(env.?.caps[130].tag == abi.TKY_TAG_OBJ);
    const q = captures.?[0];
    for (0..TSAN_SLAB_PER_PAIR) |i| {
        const s = string.tky_str_from_cstr("tsan-central-slab");
        const st = fiber.tky_queue_offer(ctx.?, q, s);
        std.debug.assert(st == abi.TKY_DONE_OK);
        rc.release(s);
        if ((i & 511) == 0) _ = fiber.tky_fiber_yield_now(ctx.?);
    }
    _ = fiber.tky_queue_offer(ctx.?, q, abi.tkyInt(-1));
    out.?.value = abi.tkyUnit();
    return abi.TKY_DONE_OK;
}

fn tsanSlabConsumer(
    ctx: ?*abi.TkyFiberCtx,
    env: ?*const abi.TkyEnv,
    captures: ?[*]const abi.TkyVal,
    _: u32,
    _: ?[*]const abi.TkyVal,
    out: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    std.debug.assert(env.?.caps[5].tag == abi.TKY_TAG_OBJ);
    std.debug.assert(env.?.caps[130].tag == abi.TKY_TAG_OBJ);
    const q = captures.?[0];
    var got: usize = 0;
    while (true) {
        var item_out: abi.TkyOutcome = .{};
        const st = fiber.tky_queue_take(ctx.?, q, &item_out);
        std.debug.assert(st == abi.TKY_DONE_OK);
        if (item_out.value.tag == abi.TKY_TAG_INT and item_out.value.payload.i64_val == -1) break;
        rc.release(item_out.value);
        got += 1;
    }
    std.debug.assert(got == TSAN_SLAB_PER_PAIR);
    out.?.value = abi.tkyUnit();
    return abi.TKY_DONE_OK;
}

fn tsanPoolWaveWorker(
    ctx: ?*abi.TkyFiberCtx,
    env: ?*const abi.TkyEnv,
    _: ?[*]const abi.TkyVal,
    _: u32,
    _: ?[*]const abi.TkyVal,
    out: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    std.debug.assert(env.?.caps[5].tag == abi.TKY_TAG_OBJ);
    std.debug.assert(env.?.caps[130].tag == abi.TKY_TAG_OBJ);
    var arr = collections.tky_array_empty();
    var i: i64 = 0;
    while (i < 25) : (i += 1) {
        const next = collections.tky_array_push(arr, abi.tkyInt(i));
        rc.release(arr);
        arr = next;
    }
    rc.release(arr);
    _ = fiber.tky_fiber_yield_now(ctx.?);
    out.?.value = abi.tkyUnit();
    return abi.TKY_DONE_OK;
}

fn o1bPoolBody(
    ctx: ?*abi.TkyFiberCtx,
    env: ?*const abi.TkyEnv,
    _: ?[*]const abi.TkyVal,
    _: u32,
    _: ?[*]const abi.TkyVal,
    out: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    // 1. 4 producer + 4 consumer fibers overflowing TKY_POOL_MAX_PER_CLASS (4096) into central pool.
    var queues: [4]abi.TkyVal = undefined;
    var pair_thunks: [8]abi.TkyVal = undefined;
    for (0..4) |p| {
        queues[p] = fiber.tky_queue_unbounded();
        const cap = [_]abi.TkyVal{queues[p]};
        pair_thunks[p * 2] = rc.tky_closure_new(tsanSlabProducer, 1, &cap);
        pair_thunks[p * 2 + 1] = rc.tky_closure_new(tsanSlabConsumer, 1, &cap);
    }
    const pair_arr = collections.tky_array_new(8, &pair_thunks);
    for (pair_thunks) |t| rc.release(t);
    var pair_out: abi.TkyOutcome = .{};
    var st = fiber.tky_fiber_all_array(ctx.?, env, pair_arr, &pair_out);
    std.debug.assert(st == abi.TKY_DONE_OK);
    rc.release(pair_out.value);
    rc.release(pair_arr);
    for (queues) |q| rc.release(q);

    // 2. 4 waves x 16 fibers exercising TkyFiber pool reuse, atomic join_state, env_mask, TLS cow_reuses.
    for (0..4) |_| {
        var wave: [16]abi.TkyVal = undefined;
        for (&wave) |*t| t.* = rc.tky_closure_new(tsanPoolWaveWorker, 0, null);
        const warr = collections.tky_array_new(16, &wave);
        for (wave) |t| rc.release(t);
        var wout: abi.TkyOutcome = .{};
        st = fiber.tky_fiber_all_array(ctx.?, env, warr, &wout);
        std.debug.assert(st == abi.TKY_DONE_OK);
        rc.release(wout.value);
        rc.release(warr);
    }

    out.?.value = abi.tkyUnit();
    return abi.TKY_DONE_OK;
}

fn o1bPoolsMain(ctx: ?*abi.TkyFiberCtx, env: ?*const abi.TkyEnv, out: ?*abi.TkyOutcome) callconv(.c) c_int {
    const cap5 = string.tky_str_from_cstr("cap-slot-5");
    const cap130 = string.tky_str_from_cstr("cap-slot-130");
    const l5 = rc.tky_layer_single(5, cap5);
    const l130 = rc.tky_layer_single(130, cap130);
    const merged = rc.tky_layer_merge(l5, l130);
    const body = rc.tky_closure_new(o1bPoolBody, 0, null);
    const st = rc.tky_layer_provide(ctx.?, env.?, merged, body, out.?);
    rc.release(body);
    rc.release(merged);
    rc.release(l130);
    rc.release(l5);
    rc.release(cap130);
    rc.release(cap5);
    return st;
}

test "tsan_o1b_pools: central slab overflow, fiber pool reuse, atomic join_state, env_mask, cow_reuses" {
    _ = c.pthread_mutex_lock(&g_tsan_mu);
    defer _ = c.pthread_mutex_unlock(&g_tsan_mu);
    const base = rc.tky_live_allocations();
    const cow_before = rc.tky_cow_reuses();
    _ = setenv("TKY_WORKERS", "6", 1);
    const exit_rc = fiber.tky_runtime_run(o1bPoolsMain);
    try std.testing.expectEqual(@as(c_int, 0), exit_rc);
    // First push allocates off immortal empty singleton; remaining 24 reuse in place.
    try std.testing.expectEqual(cow_before + 4 * 16 * 24, rc.tky_cow_reuses());
    try std.testing.expectEqual(base, rc.tky_live_allocations());
}

// ============================================================================
// Hybrid Stackless + Pooled Stackful TSan Stress Test (1,024+ fibers)
// ============================================================================

var g_sl_done: i64 = 0;

const TsanSleepFrame = struct {
    hdr: abi.TkyCoroFrame,
    ms: i64 = 0,
    q: abi.TkyVal = .{},
    d: abi.TkyVal = .{},
};

fn tsanSleepResume(
    ctx: ?*abi.TkyFiberCtx,
    _: ?*const abi.TkyEnv,
    raw: ?*abi.TkyCoroFrame,
    resume_status_in: c_int,
    resume_val_in: abi.TkyVal,
    out_status: ?*c_int,
    out_val: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    const f: *TsanSleepFrame = @ptrCast(@alignCast(raw.?));
    var rs = resume_status_in;
    var rv = resume_val_in;
    while (true) {
        if (f.hdr.state == 0) {
            if (f.d.tag == abi.TKY_TAG_OBJ) {
                var st_out: c_int = abi.TKY_DONE_OK;
                var val_out: abi.TkyOutcome = .{};
                const p = fiber.tky_coro_park_deferred_await(ctx.?, f.d, 1, &f.hdr, &st_out, &val_out);
                if (p == abi.TKY_CORO_SUSPENDED) return p;
                rs = st_out;
                rv = val_out.value;
                f.hdr.state = 1;
                continue;
            }
            return fiber.tky_coro_park_sleep_ms(ctx.?, f.ms, 1, &f.hdr, out_status.?, out_val.?);
        }
        if (f.hdr.state == 1) {
            rc.release(rv);
            rv = abi.tkyUnit();
            if (rs != abi.TKY_DONE_OK) {
                out_status.?.* = rs;
                out_val.?.value = abi.tkyUnit();
                return abi.TKY_CORO_READY;
            }
            if (f.q.tag == abi.TKY_TAG_OBJ) {
                var st_out: c_int = abi.TKY_DONE_OK;
                var val_out: abi.TkyOutcome = .{};
                const p = fiber.tky_coro_park_queue_offer(ctx.?, f.q, abi.tkyInt(1), 2, &f.hdr, &st_out, &val_out);
                if (p == abi.TKY_CORO_SUSPENDED) return p;
                rc.release(val_out.value);
                rs = st_out;
                f.hdr.state = 2;
                continue;
            }
            _ = @atomicRmw(i64, &g_sl_done, .Add, 1, .monotonic);
            out_status.?.* = abi.TKY_DONE_OK;
            out_val.?.value = abi.tkyInt(1);
            return abi.TKY_CORO_READY;
        }
        _ = @atomicRmw(i64, &g_sl_done, .Add, 1, .monotonic);
        out_status.?.* = rs;
        out_val.?.value = abi.tkyInt(1);
        return abi.TKY_CORO_READY;
    }
}

fn tsanSleepDrop(raw: ?*abi.TkyCoroFrame) callconv(.c) void {
    const f: *TsanSleepFrame = @ptrCast(@alignCast(raw.?));
    rc.release(f.q);
    rc.release(f.d);
    rc.tky_shared_env_unref(f.hdr.owned_env);
    rc.tky_coro_free(@ptrCast(f), @sizeOf(TsanSleepFrame));
}

fn tsanSleepCreate(captures: ?[*]const abi.TkyVal, _: u32, _: ?[*]const abi.TkyVal) callconv(.c) ?*abi.TkyCoroFrame {
    const f: *TsanSleepFrame = @ptrCast(@alignCast(rc.tky_coro_alloc(@sizeOf(TsanSleepFrame)).?));
    f.* = .{
        .hdr = .{ .resume_fn = tsanSleepResume, .drop_fn = tsanSleepDrop },
        .ms = captures.?[0].payload.i64_val,
        .q = rc.retain(captures.?[1]),
        .d = rc.retain(captures.?[2]),
    };
    return &f.hdr;
}

fn tsanNoopLegacy(
    _: ?*abi.TkyFiberCtx,
    _: ?*const abi.TkyEnv,
    _: ?[*]const abi.TkyVal,
    _: u32,
    _: ?[*]const abi.TkyVal,
    out: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    out.?.value = abi.tkyUnit();
    return abi.TKY_DONE_OK;
}

fn hybridTsanMain(ctx: ?*abi.TkyFiberCtx, env: ?*const abi.TkyEnv, out: ?*abi.TkyOutcome) callconv(.c) c_int {
    const n: usize = 1024;
    const sl0 = fiber.tky_rt_stackless_fibers_spawned();

    const q = fiber.tky_queue_unbounded();
    const d = fiber.tky_deferred_make();
    var thunks: [n]abi.TkyVal = undefined;
    for (&thunks, 0..) |*t, i| {
        const use_d = (i & 3) == 0;
        const caps = [_]abi.TkyVal{
            abi.tkyInt(@intCast(i % 3)),
            q,
            if (use_d) d else abi.tkyUnit(),
        };
        t.* = rc.tky_closure_new_coro(tsanNoopLegacy, tsanSleepCreate, abi.TKY_CLOS_FLAG_NONE, 3, &caps);
    }
    const list = collections.tky_array_new(@intCast(n), &thunks);
    for (thunks) |t| rc.release(t);

    var fh: abi.TkyOutcome = .{};
    const AllWrap = struct {
        const Frame = struct { hdr: abi.TkyCoroFrame, list: abi.TkyVal };
        fn r(c2: ?*abi.TkyFiberCtx, e2: ?*const abi.TkyEnv, raw: ?*abi.TkyCoroFrame, _: c_int, _: abi.TkyVal, _: ?*c_int, _: ?*abi.TkyOutcome) callconv(.c) c_int {
            const f: *Frame = @ptrCast(@alignCast(raw.?));
            return fiber.tky_coro_replace_frame(c2.?, fiber.tky_coro_new_fiber_all_array(e2, f.list), &f.hdr);
        }
        fn drp(raw: ?*abi.TkyCoroFrame) callconv(.c) void {
            const f: *Frame = @ptrCast(@alignCast(raw.?));
            rc.release(f.list);
            rc.tky_coro_free(@ptrCast(f), @sizeOf(Frame));
        }
        fn mk(caps: ?[*]const abi.TkyVal, _: u32, _: ?[*]const abi.TkyVal) callconv(.c) ?*abi.TkyCoroFrame {
            const f: *Frame = @ptrCast(@alignCast(rc.tky_coro_alloc(@sizeOf(Frame)).?));
            f.* = .{ .hdr = .{ .resume_fn = r, .drop_fn = drp }, .list = rc.retain(caps.?[0]) };
            return &f.hdr;
        }
    };
    const wrap = rc.tky_closure_new_coro(tsanNoopLegacy, AllWrap.mk, abi.TKY_CLOS_FLAG_NONE, 1, @ptrCast(&list));
    var st = fiber.tky_fiber_fork(ctx.?, env, wrap, &fh);
    std.debug.assert(st == abi.TKY_DONE_OK);
    _ = fiber.tky_clock_sleep_ms(ctx.?, 5);
    std.debug.assert(fiber.tky_deferred_succeed(d, abi.tkyInt(99)));
    var res: abi.TkyOutcome = .{};
    st = fiber.tky_fiber_join(ctx.?, fh.value, &res);
    std.debug.assert(st == abi.TKY_DONE_OK);
    std.debug.assert(fiber.tky_queue_size(q) == @as(i64, @intCast(n)));
    std.debug.assert(@atomicLoad(i64, &g_sl_done, .acquire) == @as(i64, @intCast(n)));
    std.debug.assert(fiber.tky_rt_stackless_fibers_spawned() >= sl0 + @as(i64, @intCast(n)));

    // Race cancellation wave on stackless sleepers
    var round: usize = 0;
    while (round < 8) : (round += 1) {
        const fast_caps = [_]abi.TkyVal{ abi.tkyInt(1), abi.tkyUnit(), abi.tkyUnit() };
        const slow_caps = [_]abi.TkyVal{ abi.tkyInt(500), abi.tkyUnit(), abi.tkyUnit() };
        const fast = rc.tky_closure_new_coro(tsanNoopLegacy, tsanSleepCreate, abi.TKY_CLOS_FLAG_NONE, 3, &fast_caps);
        const slow = rc.tky_closure_new_coro(tsanNoopLegacy, tsanSleepCreate, abi.TKY_CLOS_FLAG_NONE, 3, &slow_caps);
        var r_out: abi.TkyOutcome = .{};
        st = fiber.tky_coro_drive_sync(ctx.?, env, fiber.tky_coro_new_fiber_race(env, fast, slow), &r_out);
        std.debug.assert(st == abi.TKY_DONE_OK);
        rc.release(r_out.value);
        rc.release(fast);
        rc.release(slow);
    }

    rc.release(res.value);
    rc.release(fh.value);
    rc.release(wrap);
    rc.release(list);
    rc.release(d);
    rc.release(q);
    out.?.value = abi.tkyUnit();
    return abi.TKY_DONE_OK;
}

test "tsan_stackless: 1024+ stackless fibers, work-stealing, timer/deferred/queue" {
    _ = c.pthread_mutex_lock(&g_tsan_mu);
    defer _ = c.pthread_mutex_unlock(&g_tsan_mu);
    @atomicStore(i64, &g_sl_done, 0, .seq_cst);
    const base = rc.tky_live_allocations();
    _ = setenv("TKY_WORKERS", "6", 1);
    const exit_rc = fiber.tky_runtime_run(hybridTsanMain);
    try std.testing.expectEqual(@as(c_int, 0), exit_rc);
    try std.testing.expectEqual(base, rc.tky_live_allocations());
}

// Track A: Flat unboxed Array Int / Float shared promotion + concurrent COW
// ============================================================================
fn readAndCowFlat(
    ctx: ?*abi.TkyFiberCtx,
    _: ?*const abi.TkyEnv,
    captures: ?[*]const abi.TkyVal,
    _: u32,
    _: ?[*]const abi.TkyVal,
    out: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    const arr_i = captures.?[0];
    const arr_f = captures.?[1];
    std.debug.assert(abi.objMeta(arr_i.payload.obj.?).shared == abi.SHARED_ATOMIC);
    std.debug.assert(abi.objMeta(arr_f.payload.obj.?).shared == abi.SHARED_ATOMIC);
    std.debug.assert(arr_i.payload.obj.?.tag == abi.TKY_ARRAY_LAYOUT_I64);
    std.debug.assert(arr_f.payload.obj.?.tag == abi.TKY_ARRAY_LAYOUT_F64);
    var i: usize = 0;
    while (i < 32) : (i += 1) {
        const ei = collections.tky_array_get(arr_i, 1);
        std.debug.assert(ei.payload.i64_val == 20);
        const ef = collections.tky_array_get_or(arr_f, 2, abi.tkyF64(0.0));
        std.debug.assert(ef.payload.f64_val == 3.5);
        const ci = collections.tky_array_push_i64(arr_i, @intCast(i));
        std.debug.assert(ci.payload.obj != arr_i.payload.obj);
        std.debug.assert(ci.payload.obj.?.tag == abi.TKY_ARRAY_LAYOUT_I64);
        std.debug.assert(collections.tky_array_len(ci) == 4);
        rc.release(ci);
        const cf_opt = collections.tky_array_set_f64(arr_f, 0, 9.25);
        const cf = rc.tky_box_get(cf_opt, 0);
        std.debug.assert(cf.payload.obj != arr_f.payload.obj);
        std.debug.assert(cf.payload.obj.?.tag == abi.TKY_ARRAY_LAYOUT_F64);
        rc.release(cf);
        rc.release(cf_opt);
        if (i % 8 == 0) {
            const st = fiber.tky_fiber_yield_now(ctx.?);
            std.debug.assert(st == abi.TKY_DONE_OK);
        }
    }
    out.?.value = abi.tkyUnit();
    return abi.TKY_DONE_OK;
}

fn flatTsanMain(ctx: ?*abi.TkyFiberCtx, env: ?*const abi.TkyEnv, out: ?*abi.TkyOutcome) callconv(.c) c_int {
    const mi = collections.tky_mut_array_new_i64();
    const mi_v: *abi.TkyVec = @ptrCast(@alignCast(mi.payload.obj.?));
    collections.tky_mut_array_push_i64_slow(mi_v, 10);
    collections.tky_mut_array_push_i64_slow(mi_v, 20);
    collections.tky_mut_array_push_i64_slow(mi_v, 30);
    const fi = collections.tky_mut_array_to_array(mi);
    std.debug.assert(fi.payload.obj == mi.payload.obj);
    rc.release(mi);

    const mf = collections.tky_mut_array_new_f64();
    const mf_v: *abi.TkyVec = @ptrCast(@alignCast(mf.payload.obj.?));
    collections.tky_mut_array_push_f64_slow(mf_v, 1.5);
    collections.tky_mut_array_push_f64_slow(mf_v, 2.5);
    collections.tky_mut_array_push_f64_slow(mf_v, 3.5);
    const ff = collections.tky_mut_array_to_array(mf);
    std.debug.assert(ff.payload.obj == mf.payload.obj);
    rc.release(mf);

    var workers: [24]abi.TkyVal = undefined;
    for (&workers) |*w| {
        const caps = [_]abi.TkyVal{ fi, ff };
        w.* = rc.tky_closure_new(readAndCowFlat, 2, &caps);
    }
    rc.release(fi);
    rc.release(ff);
    const arr = collections.tky_array_new(24, &workers);
    for (workers) |w| rc.release(w);
    const status = fiber.tky_fiber_all_array(ctx.?, env, arr, out.?);
    rc.release(arr);
    return status;
}

test "tsan_flat_array: 24 fibers reading and COW-cloning frozen flat i64/f64 arrays across 6 workers" {
    _ = c.pthread_mutex_lock(&g_tsan_mu);
    defer _ = c.pthread_mutex_unlock(&g_tsan_mu);
    const base = rc.tky_live_allocations();
    _ = setenv("TKY_WORKERS", "6", 1);
    const exit_rc = fiber.tky_runtime_run(flatTsanMain);
    try std.testing.expectEqual(@as(c_int, 0), exit_rc);
    try std.testing.expectEqual(base, rc.tky_live_allocations());
}

fn tsanBlockingWork(
    _: ?*abi.TkyFiberCtx,
    _: ?*const abi.TkyEnv,
    caps: ?[*]const abi.TkyVal,
    _: u32,
    _: ?[*]const abi.TkyVal,
    out: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    var req: c.timespec = .{ .sec = 0, .nsec = 2 * 1_000_000 };
    _ = c.nanosleep(&req, null);
    out.?.value = abi.tkyInt(caps.?[0].payload.i64_val * 2);
    return abi.TKY_DONE_OK;
}

fn tsanBlockingCaller(
    ctx: ?*abi.TkyFiberCtx,
    env: ?*const abi.TkyEnv,
    caps: ?[*]const abi.TkyVal,
    _: u32,
    _: ?[*]const abi.TkyVal,
    out: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    const id = caps.?[0].payload.i64_val;
    const w = rc.tky_closure_new_coro(tsanBlockingWork, null, abi.TKY_CLOS_FLAG_SYNC_SAFE, 1, &.{abi.tkyInt(id)});
    const st = fiber.tky_fiber_blocking(ctx.?, env, w, out.?);
    rc.release(w);
    return st;
}

fn tsanBlockingMain(ctx: ?*abi.TkyFiberCtx, env: ?*const abi.TkyEnv, out: ?*abi.TkyOutcome) callconv(.c) c_int {
    var workers: [16]abi.TkyVal = undefined;
    for (&workers, 0..) |*w, i| {
        w.* = rc.tky_closure_new(tsanBlockingCaller, 1, &.{abi.tkyInt(@intCast(i))});
    }
    const arr = collections.tky_array_new(16, &workers);
    for (workers) |w| rc.release(w);
    const st = fiber.tky_fiber_all_array(ctx.?, env, arr, out.?);
    rc.release(arr);
    return st;
}

test "tsan_blocking: 16 concurrent fiber.blocking calls across blocking OS thread pool" {
    _ = c.pthread_mutex_lock(&g_tsan_mu);
    defer _ = c.pthread_mutex_unlock(&g_tsan_mu);
    const base = rc.tky_live_allocations();
    _ = setenv("TKY_WORKERS", "4", 1);
    const exit_rc = fiber.tky_runtime_run(tsanBlockingMain);
    try std.testing.expectEqual(@as(c_int, 0), exit_rc);
    try std.testing.expectEqual(base, rc.tky_live_allocations());
}

fn tsanFfiStallFn(
    _: ?*abi.TkyFiberCtx,
    _: ?*const abi.TkyEnv,
    _: ?[*]const abi.TkyVal,
    _: u32,
    _: ?[*]const abi.TkyVal,
    out: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    fiber.enterFfiCurrent();
    var req: c.timespec = .{ .sec = 0, .nsec = 10 * 1_000_000 };
    _ = c.nanosleep(&req, null);
    fiber.exitFfiCurrent();
    out.?.value = abi.tkyInt(1);
    return abi.TKY_DONE_OK;
}

fn tsanSysmonMain(ctx: ?*abi.TkyFiberCtx, env: ?*const abi.TkyEnv, out: ?*abi.TkyOutcome) callconv(.c) c_int {
    var workers: [8]abi.TkyVal = undefined;
    for (&workers) |*w| {
        w.* = rc.tky_closure_new(tsanFfiStallFn, 0, null);
    }
    const arr = collections.tky_array_new(8, &workers);
    for (workers) |w| rc.release(w);
    const st = fiber.tky_fiber_all_array(ctx.?, env, arr, out.?);
    rc.release(arr);
    return st;
}

test "tsan_sysmon_ffi_handoff: concurrent FFI enter/exit and spare worker handoff" {
    _ = c.pthread_mutex_lock(&g_tsan_mu);
    defer _ = c.pthread_mutex_unlock(&g_tsan_mu);
    const base = rc.tky_live_allocations();
    _ = setenv("TKY_WORKERS", "1", 1);
    _ = setenv("TKY_FFI_HANDOFF_MS", "2", 1);
    defer _ = unsetenv("TKY_FFI_HANDOFF_MS");
    const exit_rc = fiber.tky_runtime_run(tsanSysmonMain);
    try std.testing.expectEqual(@as(c_int, 0), exit_rc);
    try std.testing.expectEqual(base, rc.tky_live_allocations());
}

fn tsanAwaitFreshDeferred(
    ctx: ?*abi.TkyFiberCtx,
    _: ?*const abi.TkyEnv,
    caps: ?[*]const abi.TkyVal,
    _: u32,
    _: ?[*]const abi.TkyVal,
    out: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    const st = fiber.tky_deferred_await(ctx.?, caps.?[0], out.?);
    return st;
}

fn tsanTakeFreshQueue(
    ctx: ?*abi.TkyFiberCtx,
    _: ?*const abi.TkyEnv,
    caps: ?[*]const abi.TkyVal,
    _: u32,
    _: ?[*]const abi.TkyVal,
    out: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    return fiber.tky_queue_take(ctx.?, caps.?[0], out.?);
}

fn tsanSemNoop(
    _: ?*abi.TkyFiberCtx,
    _: ?*const abi.TkyEnv,
    _: ?[*]const abi.TkyVal,
    _: u32,
    _: ?[*]const abi.TkyVal,
    out: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    out.?.value = abi.tkyUnit();
    return abi.TKY_DONE_OK;
}

fn tsanSemFreshWait(
    ctx: ?*abi.TkyFiberCtx,
    env: ?*const abi.TkyEnv,
    caps: ?[*]const abi.TkyVal,
    _: u32,
    _: ?[*]const abi.TkyVal,
    out: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    const noop = rc.tky_closure_new(tsanSemNoop, 0, null);
    const st = fiber.tky_semaphore_with_permits(ctx.?, env, caps.?[0], 1, noop, out.?);
    rc.release(noop);
    return st;
}

fn tsanCancelSyncPrimitivesMain(ctx: ?*abi.TkyFiberCtx, env: ?*const abi.TkyEnv, out: ?*abi.TkyOutcome) callconv(.c) c_int {
    var round: usize = 0;
    while (round < 24) : (round += 1) {
        const d = fiber.tky_deferred_make();
        const q = fiber.tky_queue_bounded(1);
        const s = fiber.tky_semaphore_make(0);

        const td = rc.tky_closure_new(tsanAwaitFreshDeferred, 1, &.{d});
        const tq = rc.tky_closure_new(tsanTakeFreshQueue, 1, &.{q});
        const ts = rc.tky_closure_new(tsanSemFreshWait, 1, &.{s});

        const thunks = [_]abi.TkyVal{ td, tq, ts };
        for (thunks) |th| {
            var tout: abi.TkyOutcome = .{};
            const st = fiber.tky_clock_timeout(ctx.?, env, 5, th, &tout);
            std.debug.assert(st == abi.TKY_DONE_ERR);
            rc.release(tout.value);
        }
        rc.release(ts);
        rc.release(tq);
        rc.release(td);
        rc.release(s);
        rc.release(q);
        rc.release(d);
    }
    out.?.value = abi.tkyUnit();
    return abi.TKY_DONE_OK;
}

test "tsan_sync_cancel: concurrent cancel on freshly created Deferred, Queue, and Semaphore" {
    _ = c.pthread_mutex_lock(&g_tsan_mu);
    defer _ = c.pthread_mutex_unlock(&g_tsan_mu);
    const base = rc.tky_live_allocations();
    _ = setenv("TKY_WORKERS", "4", 1);
    const exit_rc = fiber.tky_runtime_run(tsanCancelSyncPrimitivesMain);
    try std.testing.expectEqual(@as(c_int, 0), exit_rc);
    try std.testing.expectEqual(base, rc.tky_live_allocations());
}

fn tsanCovHitThread(_: ?*anyopaque) callconv(.c) ?*anyopaque {
    var i: i64 = 0;
    while (i < 5000) : (i += 1) {
        os.tky_cov_hit(@mod(i, 64));
    }
    return null;
}

fn tsanCovChurnThread(_: ?*anyopaque) callconv(.c) ?*anyopaque {
    const empty = string.tky_str_from_cstr("");
    defer rc.release(empty);
    var i: usize = 0;
    while (i < 64) : (i += 1) {
        os.tky_cov_init(64);
        os.tky_cov_hit(3);
        os.tky_cov_dump(empty);
    }
    return null;
}

test "tsan_cov: concurrent tky_cov_init, tky_cov_hit, and tky_cov_dump are race-free" {
    _ = c.pthread_mutex_lock(&g_tsan_mu);
    defer _ = c.pthread_mutex_unlock(&g_tsan_mu);
    const base = rc.tky_live_allocations();
    os.tky_cov_init(64);
    var threads: [4]c.pthread_t = undefined;
    try std.testing.expectEqual(c.E.SUCCESS, c.pthread_create(&threads[0], null, tsanCovHitThread, null));
    try std.testing.expectEqual(c.E.SUCCESS, c.pthread_create(&threads[1], null, tsanCovHitThread, null));
    try std.testing.expectEqual(c.E.SUCCESS, c.pthread_create(&threads[2], null, tsanCovChurnThread, null));
    try std.testing.expectEqual(c.E.SUCCESS, c.pthread_create(&threads[3], null, tsanCovHitThread, null));
    for (threads) |t| _ = c.pthread_join(t, null);
    const empty = string.tky_str_from_cstr("");
    os.tky_cov_dump(empty);
    rc.release(empty);
    try std.testing.expectEqual(base, rc.tky_live_allocations());
}

// ============================================================================
// Regression Test: .done completion notification vs worker fiberUnref race
// ============================================================================
var g_done_unref_detached: i64 = 0;

fn doneUnrefFastFn(
    _: ?*abi.TkyFiberCtx,
    _: ?*const abi.TkyEnv,
    _: ?[*]const abi.TkyVal,
    _: u32,
    _: ?[*]const abi.TkyVal,
    out: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    out.?.value = abi.tkyInt(1);
    return abi.TKY_DONE_OK;
}

fn doneUnrefYieldStrFn(
    ctx: ?*abi.TkyFiberCtx,
    _: ?*const abi.TkyEnv,
    _: ?[*]const abi.TkyVal,
    _: u32,
    _: ?[*]const abi.TkyVal,
    out: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    _ = fiber.tky_fiber_yield_now(ctx.?);
    out.?.value = string.tky_str_from_cstr("done-unref-payload");
    return abi.TKY_DONE_OK;
}

fn doneUnrefDetachedFn(
    ctx: ?*abi.TkyFiberCtx,
    _: ?*const abi.TkyEnv,
    _: ?[*]const abi.TkyVal,
    _: u32,
    _: ?[*]const abi.TkyVal,
    out: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    _ = fiber.tky_fiber_yield_now(ctx.?);
    out.?.value = abi.tkyUnit();
    _ = @atomicRmw(i64, &g_done_unref_detached, .Add, 1, .release);
    return abi.TKY_DONE_OK;
}

fn doneUnrefParMapFn(
    _: ?*abi.TkyFiberCtx,
    _: ?*const abi.TkyEnv,
    _: ?[*]const abi.TkyVal,
    _: u32,
    argv: ?[*]const abi.TkyVal,
    out: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    out.?.value = abi.tkyInt(argv.?[0].payload.i64_val * 7 - 5);
    return abi.TKY_DONE_OK;
}

fn doneUnrefJoinWaiterFn(
    ctx: ?*abi.TkyFiberCtx,
    _: ?*const abi.TkyEnv,
    caps: ?[*]const abi.TkyVal,
    _: u32,
    _: ?[*]const abi.TkyVal,
    out: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    return fiber.tky_fiber_join(ctx.?, caps.?[0], out.?);
}

fn doneUnrefJoinCoroCreate(captures: ?[*]const abi.TkyVal, _: u32, _: ?[*]const abi.TkyVal) callconv(.c) ?*abi.TkyCoroFrame {
    const S = struct {
        const Frame = struct { hdr: abi.TkyCoroFrame, handle: abi.TkyVal };
        fn res(
            c2: ?*abi.TkyFiberCtx,
            _: ?*const abi.TkyEnv,
            raw: ?*abi.TkyCoroFrame,
            _: c_int,
            _: abi.TkyVal,
            os2: ?*c_int,
            ov2: ?*abi.TkyOutcome,
        ) callconv(.c) c_int {
            const f: *Frame = @ptrCast(@alignCast(raw.?));
            return fiber.tky_coro_park_join(c2.?, f.handle, 1, &f.hdr, os2.?, ov2.?);
        }
        fn drp(raw: ?*abi.TkyCoroFrame) callconv(.c) void {
            const f: *Frame = @ptrCast(@alignCast(raw.?));
            rc.release(f.handle);
            rc.tky_coro_free(@ptrCast(f), @sizeOf(Frame));
        }
    };
    const f: *S.Frame = @ptrCast(@alignCast(rc.tky_coro_alloc(@sizeOf(S.Frame)).?));
    f.* = .{
        .hdr = .{ .resume_fn = S.res, .drop_fn = S.drp },
        .handle = rc.retain(captures.?[0]),
    };
    return &f.hdr;
}

fn doneUnrefRaceMain(ctx: ?*abi.TkyFiberCtx, env: ?*const abi.TkyEnv, out: ?*abi.TkyOutcome) callconv(.c) c_int {
    const fast = rc.tky_closure_new(doneUnrefFastFn, 0, null);
    const yield_str = rc.tky_closure_new(doneUnrefYieldStrFn, 0, null);
    const par_fn = rc.tky_closure_new(doneUnrefParMapFn, 0, null);
    var all_thunks: [16]abi.TkyVal = undefined;
    for (&all_thunks) |*t| t.* = rc.retain(fast);
    const all_arr = collections.tky_array_new(16, &all_thunks);
    for (all_thunks) |t| rc.release(t);

    var xs_elems: [300]abi.TkyVal = undefined;
    for (&xs_elems, 0..) |*e, idx| e.* = abi.tkyInt(@intCast(idx));
    const xs = collections.tky_array_new(300, &xs_elems);

    // 1. Structured combinators must expose zero transient +1 live_allocations delta on return.
    for (0..64) |_| {
        const before_zip = rc.tky_live_allocations();
        var zout: abi.TkyOutcome = .{};
        std.debug.assert(fiber.tky_fiber_zip(ctx.?, env, fast, fast, &zout) == abi.TKY_DONE_OK);
        rc.release(zout.value);
        std.debug.assert(rc.tky_live_allocations() == before_zip);

        const before_all = rc.tky_live_allocations();
        var aout: abi.TkyOutcome = .{};
        std.debug.assert(fiber.tky_fiber_all_array(ctx.?, env, all_arr, &aout) == abi.TKY_DONE_OK);
        rc.release(aout.value);
        std.debug.assert(rc.tky_live_allocations() == before_all);

        const before_par = rc.tky_live_allocations();
        var pout: abi.TkyOutcome = .{};
        const pframe = fiber.tky_coro_new_array_parallel(env, 1, 0, 0, par_fn, xs);
        std.debug.assert(fiber.tky_coro_drive_sync(ctx.?, env, pframe, &pout) == abi.TKY_DONE_OK);
        rc.release(pout.value);
        std.debug.assert(rc.tky_live_allocations() == before_par);
    }

    // 2. Sync and stackless fork+join followed by immediate handle drop must hit live_allocations == before.
    for (0..64) |i| {
        const thunk = if ((i & 1) == 0) fast else yield_str;
        const before_sync = rc.tky_live_allocations();
        var fh: abi.TkyOutcome = .{};
        std.debug.assert(fiber.tky_fiber_fork(ctx.?, env, thunk, &fh) == abi.TKY_DONE_OK);
        var jout: abi.TkyOutcome = .{};
        std.debug.assert(fiber.tky_fiber_join(ctx.?, fh.value, &jout) == abi.TKY_DONE_OK);
        rc.release(jout.value);
        rc.release(fh.value);
        std.debug.assert(rc.tky_live_allocations() == before_sync);

        const before_coro = rc.tky_live_allocations();
        var cfh: abi.TkyOutcome = .{};
        std.debug.assert(fiber.tky_fiber_fork(ctx.?, env, thunk, &cfh) == abi.TKY_DONE_OK);
        var cjout: abi.TkyOutcome = .{};
        const jframe = doneUnrefJoinCoroCreate(@ptrCast(&cfh.value), 1, null).?;
        std.debug.assert(fiber.tky_coro_drive_sync(ctx.?, env, jframe, &cjout) == abi.TKY_DONE_OK);
        rc.release(cjout.value);
        rc.release(cfh.value);
        std.debug.assert(rc.tky_live_allocations() == before_coro);
    }

    // 3. Concurrent multi-waiter join + timeout-cancellation racing .done.
    for (0..24) |_| {
        const before = rc.tky_live_allocations();
        var fh: abi.TkyOutcome = .{};
        std.debug.assert(fiber.tky_fiber_fork(ctx.?, env, yield_str, &fh) == abi.TKY_DONE_OK);
        const waiter = rc.tky_closure_new(doneUnrefJoinWaiterFn, 1, @ptrCast(&fh.value));
        var tout: abi.TkyOutcome = .{};
        _ = fiber.tky_clock_timeout(ctx.?, env, 1, waiter, &tout);
        rc.release(tout.value);
        rc.release(waiter);
        var jout: abi.TkyOutcome = .{};
        std.debug.assert(fiber.tky_fiber_join(ctx.?, fh.value, &jout) == abi.TKY_DONE_OK);
        rc.release(jout.value);
        rc.release(fh.value);
        std.debug.assert(rc.tky_live_allocations() == before);
    }

    rc.release(xs);
    rc.release(all_arr);
    rc.release(par_fn);
    rc.release(yield_str);
    rc.release(fast);

    // 4. Detached fork handle drop racing .done (exercises both worker_was_last branches).
    for (0..64) |_| {
        const dfn = rc.tky_closure_new(doneUnrefDetachedFn, 0, null);
        var fh: abi.TkyOutcome = .{};
        std.debug.assert(fiber.tky_fiber_fork(ctx.?, env, dfn, &fh) == abi.TKY_DONE_OK);
        rc.release(fh.value);
        rc.release(dfn);
    }
    while (@atomicLoad(i64, &g_done_unref_detached, .acquire) < 64) {
        _ = fiber.tky_clock_sleep_ms(ctx.?, 1);
    }

    out.?.value = abi.tkyUnit();
    return abi.TKY_DONE_OK;
}

test "tsan_done_unref_race: immediate live_allocations == base after join, parallel, and detached drop" {
    _ = c.pthread_mutex_lock(&g_tsan_mu);
    defer _ = c.pthread_mutex_unlock(&g_tsan_mu);
    @atomicStore(i64, &g_done_unref_detached, 0, .seq_cst);
    const base = rc.tky_live_allocations();
    _ = setenv("TKY_WORKERS", "6", 1);
    const exit_rc = fiber.tky_runtime_run(doneUnrefRaceMain);
    try std.testing.expectEqual(@as(c_int, 0), exit_rc);
    try std.testing.expectEqual(@as(i64, 64), @atomicLoad(i64, &g_done_unref_detached, .seq_cst));
    try std.testing.expectEqual(base, rc.tky_live_allocations());
}

// ============================================================================
// Rt-2: TSan Stress for Strategy TkyQueue & Lock-Free TkySemaphore
// ============================================================================

var g_tsan_rt2_shared: i64 = 0;

fn tsanRt2QueueWorkerFn(
    ctx: ?*abi.TkyFiberCtx,
    _: ?*const abi.TkyEnv,
    caps: ?[*]const abi.TkyVal,
    _: u32,
    _: ?[*]const abi.TkyVal,
    out: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    const cv = caps.?;
    const q = cv[0];
    const mode = cv[1].payload.i64_val;
    if (mode == 0) {
        // Producer: offer heap strings until closed or done.
        for (0..128) |i| {
            var buf: [32]u8 = undefined;
            const txt = std.fmt.bufPrint(&buf, "item-{d}", .{i}) catch "item";
            const s = rc.makeStr(txt);
            var offer_out: abi.TkyOutcome = .{};
            const st = fiber.tky_queue_offer_ex(ctx.?, q, s, &offer_out);
            rc.release(s);
            if (st != abi.TKY_DONE_OK or offer_out.value.payload.i64_val == fiber.QUEUE_OFFER_CLOSED) break;
        }
    } else if (mode == 1) {
        // Consumer: drain via take_opt until closed.
        while (true) {
            var tout: abi.TkyOutcome = .{};
            const st = fiber.tky_queue_take_opt(ctx.?, q, &tout);
            if (st != abi.TKY_DONE_OK) break;
            const is_none = tout.value.payload.obj.?.tag == 0;
            rc.release(tout.value);
            if (is_none) break;
        }
    } else if (mode == 2) {
        // Sliding/Dropping producer with heap strings.
        for (0..256) |i| {
            var buf: [32]u8 = undefined;
            const txt = std.fmt.bufPrint(&buf, "sd-{d}", .{i}) catch "sd";
            const s = rc.makeStr(txt);
            _ = fiber.tky_queue_try_offer(q, s);
            rc.release(s);
        }
    } else {
        // Polling / take_all / clear drainer.
        for (0..64) |i| {
            if ((i & 3) == 0) {
                const a = fiber.tky_queue_take_all(q);
                rc.release(a);
            } else if ((i & 3) == 1) {
                _ = fiber.tky_queue_clear(q);
            } else {
                const p = fiber.tky_queue_poll(q);
                rc.release(p);
            }
        }
    }
    out.?.value = abi.tkyUnit();
    return abi.TKY_DONE_OK;
}

fn tsanRt2QueueMain(ctx: ?*abi.TkyFiberCtx, env: ?*const abi.TkyEnv, out: ?*abi.TkyOutcome) callconv(.c) c_int {
    // 1. Bounded queue with concurrent producers/consumers racing close.
    const qb = fiber.tky_queue_with_strategy(0, 4);
    var handles: [6]abi.TkyVal = undefined;
    for (0..6) |i| {
        const mode: i64 = if (i < 3) 0 else 1;
        const caps = [_]abi.TkyVal{ qb, abi.tkyInt(mode) };
        const clo = rc.tky_closure_new(tsanRt2QueueWorkerFn, 2, &caps);
        var fh: abi.TkyOutcome = .{};
        std.debug.assert(fiber.tky_fiber_fork(ctx.?, env, clo, &fh) == abi.TKY_DONE_OK);
        handles[i] = fh.value;
        rc.release(clo);
    }
    _ = fiber.tky_clock_sleep_ms(ctx.?, 2);
    fiber.tky_queue_close(qb);
    for (0..6) |i| {
        var jout: abi.TkyOutcome = .{};
        _ = fiber.tky_fiber_join(ctx.?, handles[i], &jout);
        rc.release(jout.value);
        rc.release(handles[i]);
    }
    rc.release(qb);

    // 2. Sliding and Dropping queues with concurrent heap-string producers + poll/take_all/clear.
    for ([_]i64{ 1, 2 }) |strat| {
        const qs = fiber.tky_queue_with_strategy(strat, 8);
        var sh: [6]abi.TkyVal = undefined;
        for (0..6) |i| {
            const mode: i64 = if (i < 4) 2 else 3;
            const caps = [_]abi.TkyVal{ qs, abi.tkyInt(mode) };
            const clo = rc.tky_closure_new(tsanRt2QueueWorkerFn, 2, &caps);
            var fh: abi.TkyOutcome = .{};
            std.debug.assert(fiber.tky_fiber_fork(ctx.?, env, clo, &fh) == abi.TKY_DONE_OK);
            sh[i] = fh.value;
            rc.release(clo);
        }
        for (0..6) |i| {
            var jout: abi.TkyOutcome = .{};
            std.debug.assert(fiber.tky_fiber_join(ctx.?, sh[i], &jout) == abi.TKY_DONE_OK);
            rc.release(jout.value);
            rc.release(sh[i]);
        }
        rc.release(qs);
    }

    out.?.value = abi.tkyUnit();
    return abi.TKY_DONE_OK;
}

fn tsanRt2SemCritFn(_: ?*abi.TkyFiberCtx, _: ?*const abi.TkyEnv, _: ?[*]const abi.TkyVal, _: u32, _: ?[*]const abi.TkyVal, out: ?*abi.TkyOutcome) callconv(.c) c_int {
    // Non-atomic read-modify-write MUST be race-free under binary semaphore!
    const v = g_tsan_rt2_shared;
    g_tsan_rt2_shared = v + 1;
    out.?.value = abi.tkyUnit();
    return abi.TKY_DONE_OK;
}

fn tsanRt2SemWorkerFn(
    ctx: ?*abi.TkyFiberCtx,
    env: ?*const abi.TkyEnv,
    caps: ?[*]const abi.TkyVal,
    _: u32,
    _: ?[*]const abi.TkyVal,
    out: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    const cv = caps.?;
    const sem = cv[0];
    const crit = cv[1];
    for (0..64) |i| {
        var rout: abi.TkyOutcome = .{};
        if ((i & 7) == 0) {
            const sframe = fiber.tky_coro_new_sem_with_permits(env, sem, 1, crit);
            _ = fiber.tky_coro_drive_sync(ctx.?, env, sframe, &rout);
        } else {
            _ = fiber.tky_semaphore_with_permits(ctx.?, env, sem, 1, crit, &rout);
        }
        rc.release(rout.value);
    }
    out.?.value = abi.tkyUnit();
    return abi.TKY_DONE_OK;
}

fn tsanRt2SemMain(ctx: ?*abi.TkyFiberCtx, env: ?*const abi.TkyEnv, out: ?*abi.TkyOutcome) callconv(.c) c_int {
    g_tsan_rt2_shared = 0;
    const sem = fiber.tky_semaphore_make(1);
    const crit = rc.tky_closure_new(tsanRt2SemCritFn, 0, null);
    var handles: [6]abi.TkyVal = undefined;
    for (0..6) |i| {
        const caps = [_]abi.TkyVal{ sem, crit };
        const clo = rc.tky_closure_new(tsanRt2SemWorkerFn, 2, &caps);
        var fh: abi.TkyOutcome = .{};
        std.debug.assert(fiber.tky_fiber_fork(ctx.?, env, clo, &fh) == abi.TKY_DONE_OK);
        handles[i] = fh.value;
        rc.release(clo);
    }
    for (0..6) |i| {
        var jout: abi.TkyOutcome = .{};
        std.debug.assert(fiber.tky_fiber_join(ctx.?, handles[i], &jout) == abi.TKY_DONE_OK);
        rc.release(jout.value);
        rc.release(handles[i]);
    }
    std.debug.assert(g_tsan_rt2_shared == 6 * 64);
    rc.release(crit);
    rc.release(sem);
    out.?.value = abi.tkyUnit();
    return abi.TKY_DONE_OK;
}

test "tsan_rt2_strategy_queue_and_semaphore_fast_path" {
    _ = c.pthread_mutex_lock(&g_tsan_mu);
    defer _ = c.pthread_mutex_unlock(&g_tsan_mu);
    const base = rc.tky_live_allocations();
    _ = setenv("TKY_WORKERS", "6", 1);
    try std.testing.expectEqual(@as(c_int, 0), fiber.tky_runtime_run(tsanRt2QueueMain));
    try std.testing.expectEqual(@as(c_int, 0), fiber.tky_runtime_run(tsanRt2SemMain));
    try std.testing.expectEqual(base, rc.tky_live_allocations());
}

// ============================================================================
// Rt-4: TSan Cross-Thread Cross-Class Slab Reclamation Stress
// ============================================================================

fn tsanRt4WorkerFn(
    _: ?*abi.TkyFiberCtx,
    _: ?*const abi.TkyEnv,
    caps: ?[*]const abi.TkyVal,
    _: u32,
    _: ?[*]const abi.TkyVal,
    out: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    const id: usize = @intCast(caps.?[0].payload.i64_val);
    const sizes = [_]usize{ 32, 48, 64, 80, 112, 160 };
    var ptrs: [1024]?*anyopaque = undefined;
    for (0..4) |round| {
        const sz = sizes[(id + round) % sizes.len];
        for (0..ptrs.len) |i| {
            ptrs[i] = rc.tky_coro_alloc(sz);
        }
        for (0..ptrs.len) |i| {
            rc.tky_coro_free(ptrs[i], sz);
        }
    }
    out.?.value = abi.tkyUnit();
    return abi.TKY_DONE_OK;
}

fn tsanRt4Main(ctx: ?*abi.TkyFiberCtx, env: ?*const abi.TkyEnv, out: ?*abi.TkyOutcome) callconv(.c) c_int {
    var handles: [6]abi.TkyVal = undefined;
    for (0..6) |i| {
        const id_val = [_]abi.TkyVal{abi.tkyInt(@intCast(i))};
        const clo = rc.tky_closure_new(tsanRt4WorkerFn, 1, &id_val);
        var fh: abi.TkyOutcome = .{};
        std.debug.assert(fiber.tky_fiber_fork(ctx.?, env, clo, &fh) == abi.TKY_DONE_OK);
        handles[i] = fh.value;
        rc.release(clo);
    }
    for (0..6) |i| {
        var jout: abi.TkyOutcome = .{};
        std.debug.assert(fiber.tky_fiber_join(ctx.?, handles[i], &jout) == abi.TKY_DONE_OK);
        rc.release(jout.value);
        rc.release(handles[i]);
    }
    out.?.value = abi.tkyUnit();
    return abi.TKY_DONE_OK;
}

test "tsan_rt4_slab_reclamation_cross_class" {
    _ = c.pthread_mutex_lock(&g_tsan_mu);
    defer _ = c.pthread_mutex_unlock(&g_tsan_mu);
    const base = rc.tky_live_allocations();
    _ = setenv("TKY_WORKERS", "6", 1);
    try std.testing.expectEqual(@as(c_int, 0), fiber.tky_runtime_run(tsanRt4Main));
    try std.testing.expectEqual(base, rc.tky_live_allocations());
}

// ============================================================================
// R1: TSan Concurrent 2 MiB Superblock Arena Purge & Unmap Stress
// ============================================================================

fn tsanR1WorkerFn(
    _: ?*abi.TkyFiberCtx,
    _: ?*const abi.TkyEnv,
    caps: ?[*]const abi.TkyVal,
    _: u32,
    _: ?[*]const abi.TkyVal,
    out: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    const id: usize = @intCast(caps.?[0].payload.i64_val);
    const sizes = [_]usize{ 48, 64, 80, 112 };
    const n: usize = 12_000;
    const ptrs = std.heap.c_allocator.alloc(?*anyopaque, n) catch unreachable;
    defer std.heap.c_allocator.free(ptrs);

    for (0..3) |wave| {
        const sz = sizes[(id + wave) % sizes.len];
        for (0..n) |i| {
            ptrs[i] = rc.tky_coro_alloc(sz);
        }
        for (0..n) |i| {
            rc.tky_coro_free(ptrs[i], sz);
        }
    }
    out.?.value = abi.tkyUnit();
    return abi.TKY_DONE_OK;
}

fn tsanR1Main(ctx: ?*abi.TkyFiberCtx, env: ?*const abi.TkyEnv, out: ?*abi.TkyOutcome) callconv(.c) c_int {
    var handles: [6]abi.TkyVal = undefined;
    for (0..6) |i| {
        const id_val = [_]abi.TkyVal{abi.tkyInt(@intCast(i))};
        const clo = rc.tky_closure_new(tsanR1WorkerFn, 1, &id_val);
        var fh: abi.TkyOutcome = .{};
        std.debug.assert(fiber.tky_fiber_fork(ctx.?, env, clo, &fh) == abi.TKY_DONE_OK);
        handles[i] = fh.value;
        rc.release(clo);
    }
    for (0..6) |i| {
        var jout: abi.TkyOutcome = .{};
        std.debug.assert(fiber.tky_fiber_join(ctx.?, handles[i], &jout) == abi.TKY_DONE_OK);
        rc.release(jout.value);
        rc.release(handles[i]);
    }
    out.?.value = abi.tkyUnit();
    return abi.TKY_DONE_OK;
}

test "tsan_r1_superblock_arena_concurrent_purge_unmap" {
    _ = c.pthread_mutex_lock(&g_tsan_mu);
    defer _ = c.pthread_mutex_unlock(&g_tsan_mu);
    const base = rc.tky_live_allocations();
    _ = setenv("TKY_WORKERS", "6", 1);
    try std.testing.expectEqual(@as(c_int, 0), fiber.tky_runtime_run(tsanR1Main));
    try std.testing.expectEqual(base, rc.tky_live_allocations());
}
