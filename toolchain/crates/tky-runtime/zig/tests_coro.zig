const unsetenv = shared_state.unsetenv;
const string = @import("string.zig");
const std = @import("std");
const abi = @import("abi.zig");
const rc = @import("rc.zig");
const fiber = @import("fiber.zig");
const collections = @import("collections.zig");
const c = shared_state.c;
const shared_state = @import("tests_runtime.zig");
const setenv = shared_state.setenv;

// ============================================================================
// Hybrid Stackless + Pooled Stackful Runtime Tests
// ============================================================================

const SleepAndAddFrame = struct {
    hdr: abi.TkyCoroFrame,
    ms: i64 = 0,
    val: i64 = 0,
    acc: abi.TkyVal = .{},
};

fn sleepAndAddResume(
    ctx: ?*abi.TkyFiberCtx,
    _: ?*const abi.TkyEnv,
    raw: ?*abi.TkyCoroFrame,
    resume_status: c_int,
    _: abi.TkyVal,
    out_status: ?*c_int,
    out_val: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    const f: *SleepAndAddFrame = @ptrCast(@alignCast(raw.?));
    if (f.hdr.state == 0) {
        return fiber.tky_coro_park_sleep_ms(ctx.?, f.ms, 1, &f.hdr, out_status.?, out_val.?);
    }
    if (resume_status != abi.TKY_DONE_OK) {
        out_status.?.* = resume_status;
        out_val.?.value = abi.tkyUnit();
        return abi.TKY_CORO_READY;
    }
    if (f.acc.tag == abi.TKY_TAG_OBJ) {
        _ = rc.tky_ref_inc(f.acc);
    }
    out_status.?.* = abi.TKY_DONE_OK;
    out_val.?.value = abi.tkyInt(f.val);
    return abi.TKY_CORO_READY;
}

fn sleepAndAddDrop(raw: ?*abi.TkyCoroFrame) callconv(.c) void {
    const f: *SleepAndAddFrame = @ptrCast(@alignCast(raw.?));
    rc.release(f.acc);
    rc.tky_shared_env_unref(f.hdr.owned_env);
    rc.tky_coro_free(@ptrCast(f), @sizeOf(SleepAndAddFrame));
}

fn sleepAndAddCreate(captures: ?[*]const abi.TkyVal, _: u32, _: ?[*]const abi.TkyVal) callconv(.c) ?*abi.TkyCoroFrame {
    const f: *SleepAndAddFrame = @ptrCast(@alignCast(rc.tky_coro_alloc(@sizeOf(SleepAndAddFrame)).?));
    f.* = .{
        .hdr = .{ .resume_fn = sleepAndAddResume, .drop_fn = sleepAndAddDrop },
        .ms = captures.?[0].payload.i64_val,
        .val = captures.?[1].payload.i64_val,
        .acc = rc.retain(captures.?[2]),
    };
    return &f.hdr;
}

fn sleepAndAddLegacy(
    ctx: ?*abi.TkyFiberCtx,
    _: ?*const abi.TkyEnv,
    captures: ?[*]const abi.TkyVal,
    _: u32,
    _: ?[*]const abi.TkyVal,
    out: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    const st = fiber.tky_clock_sleep_ms(ctx.?, captures.?[0].payload.i64_val);
    if (st != abi.TKY_DONE_OK) {
        out.?.value = abi.tkyUnit();
        return st;
    }
    if (captures.?[2].tag == abi.TKY_TAG_OBJ) _ = rc.tky_ref_inc(captures.?[2]);
    out.?.value = abi.tkyInt(captures.?[1].payload.i64_val);
    return abi.TKY_DONE_OK;
}

const DeferredWaitFrame = struct {
    hdr: abi.TkyCoroFrame,
    deferred: abi.TkyVal = .{},
};

fn deferredWaitResume(
    ctx: ?*abi.TkyFiberCtx,
    _: ?*const abi.TkyEnv,
    raw: ?*abi.TkyCoroFrame,
    _: c_int,
    _: abi.TkyVal,
    out_status: ?*c_int,
    out_val: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    const f: *DeferredWaitFrame = @ptrCast(@alignCast(raw.?));
    return fiber.tky_coro_park_deferred_await(ctx.?, f.deferred, 1, &f.hdr, out_status.?, out_val.?);
}

fn deferredWaitDrop(raw: ?*abi.TkyCoroFrame) callconv(.c) void {
    const f: *DeferredWaitFrame = @ptrCast(@alignCast(raw.?));
    rc.release(f.deferred);
    rc.tky_shared_env_unref(f.hdr.owned_env);
    rc.tky_coro_free(@ptrCast(f), @sizeOf(DeferredWaitFrame));
}

fn deferredWaitCreate(captures: ?[*]const abi.TkyVal, _: u32, _: ?[*]const abi.TkyVal) callconv(.c) ?*abi.TkyCoroFrame {
    const f: *DeferredWaitFrame = @ptrCast(@alignCast(rc.tky_coro_alloc(@sizeOf(DeferredWaitFrame)).?));
    f.* = .{
        .hdr = .{ .resume_fn = deferredWaitResume, .drop_fn = deferredWaitDrop },
        .deferred = rc.retain(captures.?[0]),
    };
    return &f.hdr;
}

const QueueOfferFrame = struct {
    hdr: abi.TkyCoroFrame,
    queue: abi.TkyVal = .{},
    val: abi.TkyVal = .{},
};

fn queueOfferResume(
    ctx: ?*abi.TkyFiberCtx,
    _: ?*const abi.TkyEnv,
    raw: ?*abi.TkyCoroFrame,
    _: c_int,
    _: abi.TkyVal,
    out_status: ?*c_int,
    out_val: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    const f: *QueueOfferFrame = @ptrCast(@alignCast(raw.?));
    return fiber.tky_coro_park_queue_offer(ctx.?, f.queue, f.val, 1, &f.hdr, out_status.?, out_val.?);
}

fn queueOfferDrop(raw: ?*abi.TkyCoroFrame) callconv(.c) void {
    const f: *QueueOfferFrame = @ptrCast(@alignCast(raw.?));
    rc.release(f.queue);
    rc.release(f.val);
    rc.tky_shared_env_unref(f.hdr.owned_env);
    rc.tky_coro_free(@ptrCast(f), @sizeOf(QueueOfferFrame));
}

fn queueOfferCreate(captures: ?[*]const abi.TkyVal, _: u32, _: ?[*]const abi.TkyVal) callconv(.c) ?*abi.TkyCoroFrame {
    const f: *QueueOfferFrame = @ptrCast(@alignCast(rc.tky_coro_alloc(@sizeOf(QueueOfferFrame)).?));
    f.* = .{
        .hdr = .{ .resume_fn = queueOfferResume, .drop_fn = queueOfferDrop },
        .queue = rc.retain(captures.?[0]),
        .val = rc.retain(captures.?[1]),
    };
    return &f.hdr;
}

const QueueTakeFrame = struct {
    hdr: abi.TkyCoroFrame,
    queue: abi.TkyVal = .{},
};

fn queueTakeResume(
    ctx: ?*abi.TkyFiberCtx,
    _: ?*const abi.TkyEnv,
    raw: ?*abi.TkyCoroFrame,
    _: c_int,
    _: abi.TkyVal,
    out_status: ?*c_int,
    out_val: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    const f: *QueueTakeFrame = @ptrCast(@alignCast(raw.?));
    return fiber.tky_coro_park_queue_take(ctx.?, f.queue, 1, &f.hdr, out_status.?, out_val.?);
}

fn queueTakeDrop(raw: ?*abi.TkyCoroFrame) callconv(.c) void {
    const f: *QueueTakeFrame = @ptrCast(@alignCast(raw.?));
    rc.release(f.queue);
    rc.tky_shared_env_unref(f.hdr.owned_env);
    rc.tky_coro_free(@ptrCast(f), @sizeOf(QueueTakeFrame));
}

fn queueTakeCreate(captures: ?[*]const abi.TkyVal, _: u32, _: ?[*]const abi.TkyVal) callconv(.c) ?*abi.TkyCoroFrame {
    const f: *QueueTakeFrame = @ptrCast(@alignCast(rc.tky_coro_alloc(@sizeOf(QueueTakeFrame)).?));
    f.* = .{
        .hdr = .{ .resume_fn = queueTakeResume, .drop_fn = queueTakeDrop },
        .queue = rc.retain(captures.?[0]),
    };
    return &f.hdr;
}

const YieldAndCheckMaskFrame = struct {
    hdr: abi.TkyCoroFrame,
    log: abi.TkyVal = .{},
    id: i64 = 0,
    expect_masked: bool = false,
};

fn yieldMaskResume(
    ctx: ?*abi.TkyFiberCtx,
    _: ?*const abi.TkyEnv,
    raw: ?*abi.TkyCoroFrame,
    _: c_int,
    _: abi.TkyVal,
    out_status: ?*c_int,
    out_val: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    const f: *YieldAndCheckMaskFrame = @ptrCast(@alignCast(raw.?));
    if (f.hdr.state == 0) {
        if (f.expect_masked) {
            std.debug.assert(@atomicLoad(u32, &ctx.?.cancel_mask_depth, .acquire) > 0);
        }
        return fiber.tky_coro_park_yield(ctx.?, 1, &f.hdr);
    }
    if (f.expect_masked) {
        std.debug.assert(@atomicLoad(u32, &ctx.?.cancel_mask_depth, .acquire) > 0);
    }
    const prev = rc.tky_ref_get(f.log);
    rc.tky_ref_set(f.log, prev * 10 + f.id);
    out_status.?.* = abi.TKY_DONE_OK;
    out_val.?.value = abi.tkyUnit();
    return abi.TKY_CORO_READY;
}

fn yieldMaskDrop(raw: ?*abi.TkyCoroFrame) callconv(.c) void {
    const f: *YieldAndCheckMaskFrame = @ptrCast(@alignCast(raw.?));
    rc.release(f.log);
    rc.tky_shared_env_unref(f.hdr.owned_env);
    rc.tky_coro_free(@ptrCast(f), @sizeOf(YieldAndCheckMaskFrame));
}

fn yieldMaskCreate(captures: ?[*]const abi.TkyVal, _: u32, _: ?[*]const abi.TkyVal) callconv(.c) ?*abi.TkyCoroFrame {
    const f: *YieldAndCheckMaskFrame = @ptrCast(@alignCast(rc.tky_coro_alloc(@sizeOf(YieldAndCheckMaskFrame)).?));
    f.* = .{
        .hdr = .{ .resume_fn = yieldMaskResume, .drop_fn = yieldMaskDrop },
        .log = rc.retain(captures.?[0]),
        .id = captures.?[1].payload.i64_val,
        .expect_masked = captures.?[2].payload.b_val,
    };
    return &f.hdr;
}

pub fn dummyLegacy(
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

fn failErrCreate(_: ?[*]const abi.TkyVal, _: u32, _: ?[*]const abi.TkyVal) callconv(.c) ?*abi.TkyCoroFrame {
    const S = struct {
        fn res(_: ?*abi.TkyFiberCtx, _: ?*const abi.TkyEnv, _: ?*abi.TkyCoroFrame, _: c_int, _: abi.TkyVal, out_status: ?*c_int, out_val: ?*abi.TkyOutcome) callconv(.c) c_int {
            out_status.?.* = abi.TKY_DONE_ERR;
            out_val.?.value = abi.tkyInt(-42);
            return abi.TKY_CORO_READY;
        }
        fn drp(raw: ?*abi.TkyCoroFrame) callconv(.c) void {
            rc.tky_coro_free(@ptrCast(raw.?), @sizeOf(abi.TkyCoroFrame));
        }
    };
    const f: *abi.TkyCoroFrame = @ptrCast(@alignCast(rc.tky_coro_alloc(@sizeOf(abi.TkyCoroFrame)).?));
    f.* = .{ .resume_fn = S.res, .drop_fn = S.drp };
    return f;
}

fn failAfterSleepCreate(captures: ?[*]const abi.TkyVal, _: u32, _: ?[*]const abi.TkyVal) callconv(.c) ?*abi.TkyCoroFrame {
    const S = struct {
        const Frame = struct { hdr: abi.TkyCoroFrame, ms: i64 };
        fn res(ctx: ?*abi.TkyFiberCtx, _: ?*const abi.TkyEnv, raw: ?*abi.TkyCoroFrame, _: c_int, _: abi.TkyVal, out_status: ?*c_int, out_val: ?*abi.TkyOutcome) callconv(.c) c_int {
            const f: *Frame = @ptrCast(@alignCast(raw.?));
            if (f.hdr.state == 0) {
                return fiber.tky_coro_park_sleep_ms(ctx.?, f.ms, 1, &f.hdr, out_status.?, out_val.?);
            }
            out_status.?.* = abi.TKY_DONE_ERR;
            out_val.?.value = abi.tkyInt(-7);
            return abi.TKY_CORO_READY;
        }
        fn drp(raw: ?*abi.TkyCoroFrame) callconv(.c) void {
            rc.tky_coro_free(@ptrCast(raw.?), @sizeOf(Frame));
        }
    };
    const f: *S.Frame = @ptrCast(@alignCast(rc.tky_coro_alloc(@sizeOf(S.Frame)).?));
    f.* = .{ .hdr = .{ .resume_fn = S.res, .drop_fn = S.drp }, .ms = captures.?[0].payload.i64_val };
    return &f.hdr;
}

fn syncSafeFn(
    _: ?*abi.TkyFiberCtx,
    env: ?*const abi.TkyEnv,
    captures: ?[*]const abi.TkyVal,
    argc: u32,
    argv: ?[*]const abi.TkyVal,
    out: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    _ = argc;
    const cap_bonus: i64 = if (env) |e| (if (e.caps[2].tag == abi.TKY_TAG_INT) e.caps[2].payload.i64_val else 0) else 0;
    out.?.value = abi.tkyInt(captures.?[0].payload.i64_val + argv.?[0].payload.i64_val + cap_bonus);
    return abi.TKY_DONE_OK;
}

fn hybridMain(ctx: ?*abi.TkyFiberCtx, env: ?*const abi.TkyEnv, out: ?*abi.TkyOutcome) callconv(.c) c_int {
    const sl0 = fiber.tky_rt_stackless_fibers_spawned();

    // 1. Stackless fiber_zip + sleep + SYNC_SAFE
    const ref_cnt = rc.tky_ref_new(0);
    const l_caps = [_]abi.TkyVal{ abi.tkyInt(2), abi.tkyInt(10), ref_cnt };
    const r_caps = [_]abi.TkyVal{ abi.tkyInt(2), abi.tkyInt(20), ref_cnt };
    const l_thunk = rc.tky_closure_new_coro(sleepAndAddLegacy, sleepAndAddCreate, abi.TKY_CLOS_FLAG_NONE, 3, &l_caps);
    const r_thunk = rc.tky_closure_new_coro(sleepAndAddLegacy, sleepAndAddCreate, abi.TKY_CLOS_FLAG_NONE, 3, &r_caps);
    const zip_frame = fiber.tky_coro_new_fiber_zip(env, l_thunk, r_thunk);
    var res: abi.TkyOutcome = .{};
    var st = fiber.tky_coro_drive_sync(ctx.?, env, zip_frame, &res);
    std.debug.assert(st == abi.TKY_DONE_OK);
    std.debug.assert(rc.tky_box_get(res.value, 0).payload.i64_val == 10);
    std.debug.assert(rc.tky_box_get(res.value, 1).payload.i64_val == 20);
    std.debug.assert(rc.tky_ref_get(ref_cnt) == 2);
    rc.release(res.value);
    rc.release(l_thunk);
    rc.release(r_thunk);
    std.debug.assert(fiber.tky_rt_stackless_fibers_spawned() >= sl0 + 2);

    // 2. Stackless fiber_all error priority (ERR > CANCELLED)
    const sleep_long_caps = [_]abi.TkyVal{ abi.tkyInt(5000), abi.tkyInt(1), ref_cnt };
    const err_delay_caps = [_]abi.TkyVal{abi.tkyInt(5)};
    const t0 = rc.tky_closure_new_coro(sleepAndAddLegacy, sleepAndAddCreate, abi.TKY_CLOS_FLAG_NONE, 3, &sleep_long_caps);
    const t1 = rc.tky_closure_new_coro(dummyLegacy, failAfterSleepCreate, abi.TKY_CLOS_FLAG_NONE, 1, &err_delay_caps);
    const all_arr = [_]abi.TkyVal{ t0, t1 };
    const all_list = collections.tky_array_new(2, &all_arr);
    const all_frame = fiber.tky_coro_new_fiber_all_array(env, all_list);
    st = fiber.tky_coro_drive_sync(ctx.?, env, all_frame, &res);
    std.debug.assert(st == abi.TKY_DONE_ERR);
    std.debug.assert(res.value.payload.i64_val == -7);
    rc.release(all_list);
    rc.release(t0);
    rc.release(t1);

    // 3. Stackless fiber_race + timeout (loser cancelled, timer is stackless)
    const fast_caps = [_]abi.TkyVal{ abi.tkyInt(1), abi.tkyInt(55), ref_cnt };
    const fast = rc.tky_closure_new_coro(sleepAndAddLegacy, sleepAndAddCreate, abi.TKY_CLOS_FLAG_NONE, 3, &fast_caps);
    const slow = rc.tky_closure_new_coro(sleepAndAddLegacy, sleepAndAddCreate, abi.TKY_CLOS_FLAG_NONE, 3, &sleep_long_caps);
    const race_frame = fiber.tky_coro_new_fiber_race(env, fast, slow);
    st = fiber.tky_coro_drive_sync(ctx.?, env, race_frame, &res);
    std.debug.assert(st == abi.TKY_DONE_OK and res.value.payload.i64_val == 55);
    const to_frame = fiber.tky_coro_new_clock_timeout(env, 10, slow);
    st = fiber.tky_coro_drive_sync(ctx.?, env, to_frame, &res);
    std.debug.assert(st == abi.TKY_DONE_ERR and rc.tky_box_tag(res.value) == abi.BUILTIN_TIMEOUT_ERROR_TAG);
    rc.release(res.value);
    rc.release(fast);
    rc.release(slow);

    // 4. Stackless deferred, bounded queue, semaphore
    const d = fiber.tky_deferred_make();
    const d_caps = [_]abi.TkyVal{d};
    const d_waiter = rc.tky_closure_new_coro(dummyLegacy, deferredWaitCreate, abi.TKY_CLOS_FLAG_NONE, 1, &d_caps);
    var fh_out: abi.TkyOutcome = .{};
    st = fiber.tky_fiber_fork(ctx.?, env, d_waiter, &fh_out);
    std.debug.assert(st == abi.TKY_DONE_OK);
    _ = fiber.tky_clock_sleep_ms(ctx.?, 3);
    std.debug.assert(fiber.tky_deferred_succeed(d, abi.tkyInt(123)));
    st = fiber.tky_fiber_join(ctx.?, fh_out.value, &res);
    std.debug.assert(st == abi.TKY_DONE_OK and res.value.payload.i64_val == 123);
    rc.release(fh_out.value);
    rc.release(d_waiter);
    rc.release(d);

    const q = fiber.tky_queue_bounded(1);
    const q_caps1 = [_]abi.TkyVal{ q, abi.tkyInt(10) };
    const q_caps2 = [_]abi.TkyVal{ q, abi.tkyInt(20) };
    const q_q = [_]abi.TkyVal{q};
    const q_off1 = rc.tky_closure_new_coro(dummyLegacy, queueOfferCreate, abi.TKY_CLOS_FLAG_NONE, 2, &q_caps1);
    const q_off2 = rc.tky_closure_new_coro(dummyLegacy, queueOfferCreate, abi.TKY_CLOS_FLAG_NONE, 2, &q_caps2);
    const q_tak1 = rc.tky_closure_new_coro(dummyLegacy, queueTakeCreate, abi.TKY_CLOS_FLAG_NONE, 1, &q_q);
    const q_tak2 = rc.tky_closure_new_coro(dummyLegacy, queueTakeCreate, abi.TKY_CLOS_FLAG_NONE, 1, &q_q);
    const q_list_arr = [_]abi.TkyVal{ q_off1, q_off2, q_tak1, q_tak2 };
    const q_list = collections.tky_array_new(4, &q_list_arr);
    st = fiber.tky_coro_drive_sync(ctx.?, env, fiber.tky_coro_new_fiber_all_array(env, q_list), &res);
    std.debug.assert(st == abi.TKY_DONE_OK);
    std.debug.assert(fiber.tky_queue_size(q) == 0);
    rc.release(res.value);
    rc.release(q_list);
    for (q_list_arr) |v| rc.release(v);
    rc.release(q);

    const sem = fiber.tky_semaphore_make(1);
    const sem_in_use = rc.tky_ref_new(0);
    const sem_max = rc.tky_ref_new(0);
    const SemBody = struct {
        const Frame = struct { hdr: abi.TkyCoroFrame, cur: abi.TkyVal, max: abi.TkyVal };
        fn r(c2: ?*abi.TkyFiberCtx, _: ?*const abi.TkyEnv, raw: ?*abi.TkyCoroFrame, _: c_int, _: abi.TkyVal, os2: ?*c_int, ov2: ?*abi.TkyOutcome) callconv(.c) c_int {
            const f: *Frame = @ptrCast(@alignCast(raw.?));
            if (f.hdr.state == 0) {
                const now = rc.tky_ref_inc(f.cur);
                if (now > rc.tky_ref_get(f.max)) rc.tky_ref_set(f.max, now);
                return fiber.tky_coro_park_sleep_ms(c2.?, 2, 1, &f.hdr, os2.?, ov2.?);
            }
            rc.tky_ref_set(f.cur, rc.tky_ref_get(f.cur) - 1);
            os2.?.* = abi.TKY_DONE_OK;
            ov2.?.value = abi.tkyUnit();
            return abi.TKY_CORO_READY;
        }
        fn drp(raw: ?*abi.TkyCoroFrame) callconv(.c) void {
            const f: *Frame = @ptrCast(@alignCast(raw.?));
            rc.release(f.cur);
            rc.release(f.max);
            rc.tky_coro_free(@ptrCast(f), @sizeOf(Frame));
        }
        fn mk(caps: ?[*]const abi.TkyVal, _: u32, _: ?[*]const abi.TkyVal) callconv(.c) ?*abi.TkyCoroFrame {
            const f: *Frame = @ptrCast(@alignCast(rc.tky_coro_alloc(@sizeOf(Frame)).?));
            f.* = .{ .hdr = .{ .resume_fn = r, .drop_fn = drp }, .cur = rc.retain(caps.?[0]), .max = rc.retain(caps.?[1]) };
            return &f.hdr;
        }
    };
    const sb_caps = [_]abi.TkyVal{ sem_in_use, sem_max };
    const sem_body = rc.tky_closure_new_coro(dummyLegacy, SemBody.mk, abi.TKY_CLOS_FLAG_NONE, 2, &sb_caps);
    const sem_wrap_mk = struct {
        const Frame = struct { hdr: abi.TkyCoroFrame, sem: abi.TkyVal, body: abi.TkyVal };
        fn r(c2: ?*abi.TkyFiberCtx, e2: ?*const abi.TkyEnv, raw: ?*abi.TkyCoroFrame, _: c_int, _: abi.TkyVal, _: ?*c_int, _: ?*abi.TkyOutcome) callconv(.c) c_int {
            const f: *Frame = @ptrCast(@alignCast(raw.?));
            return fiber.tky_coro_replace_frame(c2.?, fiber.tky_coro_new_sem_with_permits(e2, f.sem, 1, f.body), &f.hdr);
        }
        fn drp(raw: ?*abi.TkyCoroFrame) callconv(.c) void {
            const f: *Frame = @ptrCast(@alignCast(raw.?));
            rc.release(f.sem);
            rc.release(f.body);
            rc.tky_coro_free(@ptrCast(f), @sizeOf(Frame));
        }
        fn mk(caps: ?[*]const abi.TkyVal, _: u32, _: ?[*]const abi.TkyVal) callconv(.c) ?*abi.TkyCoroFrame {
            const f: *Frame = @ptrCast(@alignCast(rc.tky_coro_alloc(@sizeOf(Frame)).?));
            f.* = .{ .hdr = .{ .resume_fn = r, .drop_fn = drp }, .sem = rc.retain(caps.?[0]), .body = rc.retain(caps.?[1]) };
            return &f.hdr;
        }
    }.mk;
    const sw_caps = [_]abi.TkyVal{ sem, sem_body };
    const sw = rc.tky_closure_new_coro(dummyLegacy, sem_wrap_mk, abi.TKY_CLOS_FLAG_NONE, 2, &sw_caps);
    const sw_arr = [_]abi.TkyVal{ sw, sw, sw, sw };
    const sw_list = collections.tky_array_new(4, &sw_arr);
    st = fiber.tky_coro_drive_sync(ctx.?, env, fiber.tky_coro_new_fiber_all_array(env, sw_list), &res);
    std.debug.assert(st == abi.TKY_DONE_OK and rc.tky_ref_get(sem_max) == 1);
    rc.release(res.value);
    rc.release(sw_list);
    rc.release(sw);
    rc.release(sem_body);
    rc.release(sem_max);
    rc.release(sem_in_use);
    rc.release(sem);

    // 5. Stackless scope_acquire_release + ensuring + on_interrupt with suspending masked finalizers
    const log = rc.tky_ref_new(0);
    const acq_caps = [_]abi.TkyVal{ log, abi.tkyInt(1), abi.tkyBool(false) };
    const fin_caps = [_]abi.TkyVal{ log, abi.tkyInt(2), abi.tkyBool(true) };
    const int_caps = [_]abi.TkyVal{ log, abi.tkyInt(3), abi.tkyBool(true) };
    const acq_fn = rc.tky_closure_new_coro(dummyLegacy, yieldMaskCreate, abi.TKY_CLOS_FLAG_NONE, 3, &acq_caps);
    const fin_fn = rc.tky_closure_new_coro(dummyLegacy, yieldMaskCreate, abi.TKY_CLOS_FLAG_NONE, 3, &fin_caps);
    const int_fn = rc.tky_closure_new_coro(dummyLegacy, yieldMaskCreate, abi.TKY_CLOS_FLAG_NONE, 3, &int_caps);
    const err_body = rc.tky_closure_new_coro(dummyLegacy, failErrCreate, abi.TKY_CLOS_FLAG_NONE, 0, null);
    st = fiber.tky_coro_drive_sync(ctx.?, env, fiber.tky_coro_new_scope_ensuring(env, err_body, fin_fn), &res);
    std.debug.assert(st == abi.TKY_DONE_ERR and rc.tky_ref_get(log) == 2);
    std.debug.assert(@atomicLoad(u32, &ctx.?.cancel_mask_depth, .acquire) == 0);
    st = fiber.tky_coro_drive_sync(ctx.?, env, fiber.tky_coro_new_scope_acquire_release(env, acq_fn, fin_fn, err_body), &res);
    std.debug.assert(st == abi.TKY_DONE_ERR and rc.tky_ref_get(log) == 212);
    std.debug.assert(@atomicLoad(u32, &ctx.?.cancel_mask_depth, .acquire) == 0);
    st = fiber.tky_coro_drive_sync(ctx.?, env, fiber.tky_coro_new_scope_on_interrupt(env, err_body, int_fn), &res);
    std.debug.assert(st == abi.TKY_DONE_ERR and rc.tky_ref_get(log) == 212); // not cancelled, hook skipped
    rc.release(err_body);
    rc.release(int_fn);
    rc.release(fin_fn);
    rc.release(acq_fn);
    rc.release(log);

    // 6. Layer provide (pure) + non-coro SYNC_SAFE closure runs inline (no coro frame)
    const sync_cap = abi.tkyInt(100);
    const sync_cls = rc.tky_closure_new_coro(syncSafeFn, null, abi.TKY_CLOS_FLAG_SYNC_SAFE, 1, @ptrCast(&sync_cap));
    const one_arg = [_]abi.TkyVal{abi.tkyInt(5)};
    std.debug.assert(fiber.tky_coro_from_closure(sync_cls, 1, &one_arg) == null);
    const layer = rc.tky_layer_single(2, abi.tkyInt(7));
    const BodyWrap = struct {
        const Frame = struct { hdr: abi.TkyCoroFrame, cls: abi.TkyVal };
        fn r(c2: ?*abi.TkyFiberCtx, e2: ?*const abi.TkyEnv, raw: ?*abi.TkyCoroFrame, _: c_int, _: abi.TkyVal, os2: ?*c_int, ov2: ?*abi.TkyOutcome) callconv(.c) c_int {
            const f: *Frame = @ptrCast(@alignCast(raw.?));
            const arg = [_]abi.TkyVal{abi.tkyInt(5)};
            os2.?.* = rc.tky_closure_call(c2, e2, f.cls, 1, &arg, ov2);
            return abi.TKY_CORO_READY;
        }
        fn drp(raw: ?*abi.TkyCoroFrame) callconv(.c) void {
            const f: *Frame = @ptrCast(@alignCast(raw.?));
            rc.release(f.cls);
            rc.tky_coro_free(@ptrCast(f), @sizeOf(Frame));
        }
        fn mk(caps: ?[*]const abi.TkyVal, _: u32, _: ?[*]const abi.TkyVal) callconv(.c) ?*abi.TkyCoroFrame {
            const f: *Frame = @ptrCast(@alignCast(rc.tky_coro_alloc(@sizeOf(Frame)).?));
            f.* = .{ .hdr = .{ .resume_fn = r, .drop_fn = drp }, .cls = rc.retain(caps.?[0]) };
            return &f.hdr;
        }
    };
    const bw = rc.tky_closure_new_coro(dummyLegacy, BodyWrap.mk, abi.TKY_CLOS_FLAG_NONE, 1, @ptrCast(&sync_cls));
    st = rc.tky_closure_call(ctx, env, sync_cls, 1, &one_arg, &res);
    std.debug.assert(st == abi.TKY_DONE_OK and res.value.payload.i64_val == 105);
    st = fiber.tky_coro_drive_sync(ctx.?, env, fiber.tky_coro_new_layer_provide(env, layer, bw), &res);
    std.debug.assert(st == abi.TKY_DONE_OK and res.value.payload.i64_val == 112);
    rc.release(bw);
    rc.release(layer);
    rc.release(sync_cls);
    rc.release(ref_cnt);

    // 8. schedule_retry with stackless body
    const retry_cnt = rc.tky_ref_new(0);
    const RetryBody = struct {
        const Frame = struct { hdr: abi.TkyCoroFrame, cnt: abi.TkyVal };
        fn r(_: ?*abi.TkyFiberCtx, _: ?*const abi.TkyEnv, raw: ?*abi.TkyCoroFrame, _: c_int, _: abi.TkyVal, os2: ?*c_int, ov2: ?*abi.TkyOutcome) callconv(.c) c_int {
            const f: *Frame = @ptrCast(@alignCast(raw.?));
            const n = rc.tky_ref_inc(f.cnt);
            if (n < 3) {
                os2.?.* = abi.TKY_DONE_ERR;
                ov2.?.value = abi.tkyInt(-1);
            } else {
                os2.?.* = abi.TKY_DONE_OK;
                ov2.?.value = abi.tkyInt(n);
            }
            return abi.TKY_CORO_READY;
        }
        fn drp(raw: ?*abi.TkyCoroFrame) callconv(.c) void {
            const f: *Frame = @ptrCast(@alignCast(raw.?));
            rc.release(f.cnt);
            rc.tky_coro_free(@ptrCast(f), @sizeOf(Frame));
        }
        fn mk(caps: ?[*]const abi.TkyVal, _: u32, _: ?[*]const abi.TkyVal) callconv(.c) ?*abi.TkyCoroFrame {
            const f: *Frame = @ptrCast(@alignCast(rc.tky_coro_alloc(@sizeOf(Frame)).?));
            f.* = .{ .hdr = .{ .resume_fn = r, .drop_fn = drp }, .cnt = rc.retain(caps.?[0]) };
            return &f.hdr;
        }
    };
    const rbody = rc.tky_closure_new_coro(dummyLegacy, RetryBody.mk, abi.TKY_CLOS_FLAG_NONE, 1, @ptrCast(&retry_cnt));
    const sched = fiber.tky_schedule_recurs(4);
    st = fiber.tky_coro_drive_sync(ctx.?, env, fiber.tky_coro_new_schedule_retry(env, sched, rbody), &res);
    std.debug.assert(st == abi.TKY_DONE_OK and res.value.payload.i64_val == 3);
    rc.release(sched);
    rc.release(rbody);
    rc.release(retry_cnt);

    out.?.value = abi.tkyUnit();
    return abi.TKY_DONE_OK;
}

test "stackless_runtime: compact sizes, stackless combinators, inline sync closures, zero leaks" {
    _ = c.pthread_mutex_lock(&shared_state.g_rt_test_mu);
    defer _ = c.pthread_mutex_unlock(&shared_state.g_rt_test_mu);

    try std.testing.expect(@sizeOf(fiber.TkyFiber) <= 160);
    try std.testing.expectEqual(@as(usize, 40), @sizeOf(abi.TkyCoroFrame));
    try std.testing.expectEqual(@as(usize, 48), @sizeOf(abi.TkyClosure));

    const base = rc.tky_live_allocations();
    _ = setenv("TKY_WORKERS", "4", 1);
    try std.testing.expectEqual(@as(c_int, 0), fiber.tky_runtime_run(hybridMain));
    try std.testing.expectEqual(base, rc.tky_live_allocations());
}

fn blockingSleepOk(
    _: ?*abi.TkyFiberCtx,
    _: ?*const abi.TkyEnv,
    _: ?[*]const abi.TkyVal,
    _: u32,
    _: ?[*]const abi.TkyVal,
    out: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    var req: std.c.timespec = .{ .sec = 0, .nsec = 25 * 1_000_000 };
    _ = std.c.nanosleep(&req, null);
    out.?.value = abi.tkyInt(42);
    return abi.TKY_DONE_OK;
}

fn blockingFailErr(
    _: ?*abi.TkyFiberCtx,
    _: ?*const abi.TkyEnv,
    _: ?[*]const abi.TkyVal,
    _: u32,
    _: ?[*]const abi.TkyVal,
    out: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    out.?.value = string.tky_str_from_cstr("blk-err");
    return abi.TKY_DONE_ERR;
}

var g_blk_peer_ran: i64 = 0;

fn blockingPeerWorker(
    _: ?*abi.TkyFiberCtx,
    _: ?*const abi.TkyEnv,
    _: ?[*]const abi.TkyVal,
    _: u32,
    _: ?[*]const abi.TkyVal,
    out: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    @atomicStore(i64, &g_blk_peer_ran, fiber.tky_clock_now_ms(), .release);
    out.?.value = abi.tkyInt(7);
    return abi.TKY_DONE_OK;
}

fn blockingMain(ctx: ?*abi.TkyFiberCtx, env: ?*const abi.TkyEnv, out: ?*abi.TkyOutcome) callconv(.c) c_int {
    @atomicStore(i64, &g_blk_peer_ran, 0, .monotonic);
    const t0 = fiber.tky_clock_now_ms();
    const blk_fn = rc.tky_closure_new_coro(blockingSleepOk, null, abi.TKY_CLOS_FLAG_SYNC_SAFE, 0, null);
    const err_fn = rc.tky_closure_new_coro(blockingFailErr, null, abi.TKY_CLOS_FLAG_SYNC_SAFE, 0, null);
    const peer_fn = rc.tky_closure_new_coro(blockingPeerWorker, null, abi.TKY_CLOS_FLAG_SYNC_SAFE, 0, null);

    // Run blocking task on a forked stackless fiber while peer runs on TKY_WORKERS=1
    const blk_frame = fiber.tky_coro_new_fiber_blocking(env, blk_fn);
    var res1: abi.TkyOutcome = .{};
    const st1 = fiber.tky_coro_drive_sync(ctx.?, env, blk_frame, &res1);
    std.debug.assert(st1 == abi.TKY_DONE_OK);
    std.debug.assert(res1.value.payload.i64_val == 42);
    rc.release(res1.value);

    // Run peer concurrently with blocking frame via fiber_zip on TKY_WORKERS=1
    const Wrapper = struct {
        fn call(fctx: ?*abi.TkyFiberCtx, e: ?*const abi.TkyEnv, caps: ?[*]const abi.TkyVal, _: u32, _: ?[*]const abi.TkyVal, o: ?*abi.TkyOutcome) callconv(.c) c_int {
            return fiber.tky_fiber_blocking(fctx.?, e, caps.?[0], o.?);
        }
    };
    const wrap = rc.tky_closure_new(Wrapper.call, 1, &.{blk_fn});
    var z_out: abi.TkyOutcome = .{};
    const z_st = fiber.tky_fiber_zip(ctx.?, env, wrap, peer_fn, &z_out);
    std.debug.assert(z_st == abi.TKY_DONE_OK);
    std.debug.assert(rc.tky_box_get(z_out.value, 0).payload.i64_val == 42);
    std.debug.assert(rc.tky_box_get(z_out.value, 1).payload.i64_val == 7);
    std.debug.assert(@atomicLoad(i64, &g_blk_peer_ran, .acquire) - t0 < 100);
    rc.release(z_out.value);
    rc.release(wrap);

    var res_err: abi.TkyOutcome = .{};
    const st_err = fiber.tky_fiber_blocking(ctx.?, env, err_fn, &res_err);
    std.debug.assert(st_err == abi.TKY_DONE_ERR);
    rc.release(res_err.value);

    rc.release(blk_fn);
    rc.release(err_fn);
    rc.release(peer_fn);
    out.?.value = abi.tkyUnit();
    return abi.TKY_DONE_OK;
}

test "fiber.blocking runs off-worker concurrently on TKY_WORKERS=1, propagates error, zero leaks" {
    const base = rc.tky_live_allocations();
    _ = setenv("TKY_WORKERS", "1", 1);
    const exit_rc = fiber.tky_runtime_run(blockingMain);
    try std.testing.expectEqual(@as(c_int, 0), exit_rc);
    try std.testing.expectEqual(base, rc.tky_live_allocations());
}

var g_handoff_peer_ms: i64 = 0;

fn sysmonStalledFfi(
    _: ?*abi.TkyFiberCtx,
    _: ?*const abi.TkyEnv,
    _: ?[*]const abi.TkyVal,
    _: u32,
    _: ?[*]const abi.TkyVal,
    out: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    fiber.enterFfiCurrent();
    var req: c.timespec = .{ .sec = 0, .nsec = 40 * 1_000_000 };
    _ = c.nanosleep(&req, null);
    fiber.exitFfiCurrent();
    out.?.value = abi.tkyInt(11);
    return abi.TKY_DONE_OK;
}

fn sysmonPeerFast(
    _: ?*abi.TkyFiberCtx,
    _: ?*const abi.TkyEnv,
    _: ?[*]const abi.TkyVal,
    _: u32,
    _: ?[*]const abi.TkyVal,
    out: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    @atomicStore(i64, &g_handoff_peer_ms, fiber.tky_clock_now_ms(), .release);
    out.?.value = abi.tkyInt(22);
    return abi.TKY_DONE_OK;
}

fn sysmonHandoffMain(ctx: ?*abi.TkyFiberCtx, env: ?*const abi.TkyEnv, out: ?*abi.TkyOutcome) callconv(.c) c_int {
    @atomicStore(i64, &g_handoff_peer_ms, 0, .monotonic);
    const t0 = fiber.tky_clock_now_ms();
    const h0 = fiber.tky_rt_ffi_handoffs();
    const a_fn = rc.tky_closure_new(sysmonStalledFfi, 0, null);
    const b_fn = rc.tky_closure_new(sysmonPeerFast, 0, null);
    var fa_out: abi.TkyOutcome = .{};
    var fb_out: abi.TkyOutcome = .{};
    std.debug.assert(fiber.tky_fiber_fork(ctx.?, env, a_fn, &fa_out) == abi.TKY_DONE_OK);
    std.debug.assert(fiber.tky_fiber_fork(ctx.?, env, b_fn, &fb_out) == abi.TKY_DONE_OK);
    rc.release(a_fn);
    rc.release(b_fn);
    var ja: abi.TkyOutcome = .{};
    var jb: abi.TkyOutcome = .{};
    std.debug.assert(fiber.tky_fiber_join(ctx.?, fa_out.value, &ja) == abi.TKY_DONE_OK);
    std.debug.assert(fiber.tky_fiber_join(ctx.?, fb_out.value, &jb) == abi.TKY_DONE_OK);
    rc.release(fa_out.value);
    rc.release(fb_out.value);
    std.debug.assert(ja.value.payload.i64_val == 11);
    std.debug.assert(jb.value.payload.i64_val == 22);
    const peer_dt = @atomicLoad(i64, &g_handoff_peer_ms, .acquire) - t0;
    std.debug.assert(peer_dt < 30);
    std.debug.assert(fiber.tky_rt_ffi_handoffs() >= h0 + 1);
    out.?.value = abi.tkyUnit();
    return abi.TKY_DONE_OK;
}

test "sysmon hands off queued fibers to spare worker when FFI stalls beyond TKY_FFI_HANDOFF_MS" {
    const base = rc.tky_live_allocations();
    _ = setenv("TKY_WORKERS", "1", 1);
    _ = setenv("TKY_FFI_HANDOFF_MS", "2", 1);
    defer _ = unsetenv("TKY_FFI_HANDOFF_MS");
    const exit_rc = fiber.tky_runtime_run(sysmonHandoffMain);
    try std.testing.expectEqual(@as(c_int, 0), exit_rc);
    try std.testing.expectEqual(base, rc.tky_live_allocations());
}

const TestYieldMapFrame = struct {
    hdr: abi.TkyCoroFrame,
    val: i64 = 0,
};

fn testYieldMapResume(
    ctx: ?*abi.TkyFiberCtx,
    _: ?*const abi.TkyEnv,
    raw: ?*abi.TkyCoroFrame,
    _: c_int,
    _: abi.TkyVal,
    out_status: ?*c_int,
    out_val: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    const f: *TestYieldMapFrame = @ptrCast(@alignCast(raw.?));
    if (f.hdr.state == 0) {
        return fiber.tky_coro_park_yield(ctx.?, 1, raw.?);
    }
    out_status.?.* = abi.TKY_DONE_OK;
    out_val.?.value = abi.tkyInt(f.val * 3);
    return abi.TKY_CORO_READY;
}

fn testYieldMapDrop(raw: ?*abi.TkyCoroFrame) callconv(.c) void {
    rc.tky_coro_free(raw, @sizeOf(TestYieldMapFrame));
}

fn testYieldMapCreate(_: ?[*]const abi.TkyVal, argc: u32, argv: ?[*]const abi.TkyVal) callconv(.c) ?*abi.TkyCoroFrame {
    const f: *TestYieldMapFrame = @ptrCast(@alignCast(rc.tky_coro_alloc(@sizeOf(TestYieldMapFrame)).?));
    f.* = .{
        .hdr = .{ .resume_fn = testYieldMapResume, .drop_fn = testYieldMapDrop },
        .val = if (argc >= 1) argv.?[0].payload.i64_val else 0,
    };
    return &f.hdr;
}

fn testYieldMapSync(
    _: ?*abi.TkyFiberCtx,
    _: ?*const abi.TkyEnv,
    _: ?[*]const abi.TkyVal,
    argc: u32,
    argv: ?[*]const abi.TkyVal,
    out: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    out.?.value = abi.tkyInt((if (argc >= 1) argv.?[0].payload.i64_val else 0) * 3);
    return abi.TKY_DONE_OK;
}

const TestMainCoroFrame = struct {
    hdr: abi.TkyCoroFrame,
};

fn testMainCoroResume(
    ctx: ?*abi.TkyFiberCtx,
    env: ?*const abi.TkyEnv,
    raw: ?*abi.TkyCoroFrame,
    resume_status: c_int,
    resume_val: abi.TkyVal,
    out_status: ?*c_int,
    out_val: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    const f: *TestMainCoroFrame = @ptrCast(@alignCast(raw.?));
    if (f.hdr.state == 0) {
        const elems = [_]abi.TkyVal{ abi.tkyInt(1), abi.tkyInt(2), abi.tkyInt(3) };
        const arr = collections.tky_array_new(3, &elems);
        const fn_v = rc.tky_closure_new_coro(testYieldMapSync, testYieldMapCreate, 0, 0, null);
        const args = [_]abi.TkyVal{ fn_v, arr };
        const child = fiber.tky_coro_new_hof(env, 0, 2, &args);
        rc.release(fn_v);
        rc.release(arr);
        return fiber.tky_coro_push_frame(ctx.?, child, 1, raw.?);
    }
    if (f.hdr.state == 1) {
        std.debug.assert(resume_status == abi.TKY_DONE_OK);
        std.debug.assert(collections.tky_array_len(resume_val) == 3);
        const v0 = collections.tky_array_get(resume_val, 0);
        const v2 = collections.tky_array_get(resume_val, 2);
        std.debug.assert(v0.payload.i64_val == 3 and v2.payload.i64_val == 9);
        rc.release(resume_val);

        const fn_v = rc.tky_closure_new_coro(testYieldMapSync, testYieldMapCreate, 0, 0, null);
        const child = fiber.tky_coro_new_array_parallel(env, 0, 64, 300, fn_v, abi.tkyUnit());
        rc.release(fn_v);
        return fiber.tky_coro_push_frame(ctx.?, child, 2, raw.?);
    }
    std.debug.assert(resume_status == abi.TKY_DONE_OK);
    std.debug.assert(collections.tky_array_len(resume_val) == 300);
    std.debug.assert(collections.tky_array_get(resume_val, 100).payload.i64_val == 300);
    rc.release(resume_val);
    out_status.?.* = abi.TKY_DONE_OK;
    out_val.?.value = abi.tkyUnit();
    return abi.TKY_CORO_READY;
}

fn testMainCoroDrop(raw: ?*abi.TkyCoroFrame) callconv(.c) void {
    rc.tky_coro_free(raw, @sizeOf(TestMainCoroFrame));
}

fn testMainCoroCreate() callconv(.c) ?*abi.TkyCoroFrame {
    const f: *TestMainCoroFrame = @ptrCast(@alignCast(rc.tky_coro_alloc(@sizeOf(TestMainCoroFrame)).?));
    f.* = .{ .hdr = .{ .resume_fn = testMainCoroResume, .drop_fn = testMainCoroDrop } };
    return &f.hdr;
}

test "tky_runtime_run_coro runs main, array.map HOF, and parallel array 100% stacklessly" {
    const base = rc.tky_live_allocations();
    _ = setenv("TKY_WORKERS", "2", 1);
    const exit_rc = fiber.tky_runtime_run_coro(testMainCoroCreate);
    try std.testing.expectEqual(@as(c_int, 0), exit_rc);
    try std.testing.expectEqual(base, rc.tky_live_allocations());
}

fn singleFiberTailFuelRefillCreate() callconv(.c) ?*abi.TkyCoroFrame {
    const S = struct {
        const Frame = struct {
            hdr: abi.TkyCoroFrame,
            steps: i32,
            saw_negative: bool,
            saw_refill: bool,
        };
        fn res(
            ctx: ?*abi.TkyFiberCtx,
            _: ?*const abi.TkyEnv,
            raw: ?*abi.TkyCoroFrame,
            _: c_int,
            _: abi.TkyVal,
            out_st: ?*c_int,
            out_val: ?*abi.TkyOutcome,
        ) callconv(.c) c_int {
            const f: *Frame = @ptrCast(@alignCast(raw.?));
            const fctx = ctx.?;
            if (fctx.fuel < 0) f.saw_negative = true;
            if (f.steps == 0) {
                fctx.fuel = 1;
                f.steps = 1;
                return abi.TKY_CORO_TAIL_CALL;
            }
            if (f.steps == 1) {
                if (fctx.fuel == abi.SINGLE_FIBER_FUEL_BUDGET) f.saw_refill = true;
                f.steps = 2;
                return abi.TKY_CORO_TAIL_CALL;
            }
            out_st.?.* = if (!f.saw_negative and f.saw_refill) abi.TKY_DONE_OK else abi.TKY_DONE_ERR;
            out_val.?.value = abi.tkyUnit();
            return abi.TKY_CORO_READY;
        }
        fn drp(raw: ?*abi.TkyCoroFrame) callconv(.c) void {
            rc.tky_coro_free(@ptrCast(raw.?), @sizeOf(Frame));
        }
    };
    const f: *S.Frame = @ptrCast(@alignCast(rc.tky_coro_alloc(@sizeOf(S.Frame)).?));
    f.* = .{
        .hdr = .{ .resume_fn = S.res, .drop_fn = S.drp },
        .steps = 0,
        .saw_negative = false,
        .saw_refill = false,
    };
    return &f.hdr;
}

test "single-fiber tail_call refills fuel instead of underflowing negative" {
    const base = rc.tky_live_allocations();
    const exit_rc = fiber.tky_runtime_run_coro(singleFiberTailFuelRefillCreate);
    try std.testing.expectEqual(@as(c_int, 0), exit_rc);
    try std.testing.expectEqual(base, rc.tky_live_allocations());
}
