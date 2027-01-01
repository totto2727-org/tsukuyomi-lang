const abi = @import("abi.zig");
const rc = @import("rc.zig");
const lc = @import("libc_wasm32.zig");
const collections = @import("collections.zig");
const shared_state = @import("fiber_wasm32.zig");
const WasmFiber = shared_state.WasmFiber;
const allocFiberId = shared_state.allocFiberId;
const wasmFiberRetain = shared_state.wasmFiberRetain;
const makeTimeoutError = shared_state.makeTimeoutError;
const sleepRemove = shared_state.sleepRemove;
const sleepWakeEarliest = shared_state.sleepWakeEarliest;
const sleepWakeDue = shared_state.sleepWakeDue;
const readyPush = shared_state.readyPush;
const readyPop = shared_state.readyPop;
const checkParkStall = shared_state.checkParkStall;
const waitPark = shared_state.waitPark;
const waitUnlink = shared_state.waitUnlink;
const waitWakeAll = shared_state.waitWakeAll;
const wasmFiberUnref = shared_state.wasmFiberUnref;
const TkySemaphore = shared_state.TkySemaphore;
const TkySchedule = shared_state.TkySchedule;
const monotonicNowNs = shared_state.monotonicNowNs;
const allocCoroFrame = shared_state.allocCoroFrame;
const saveAndMaskCancel = shared_state.saveAndMaskCancel;
const restoreCancel = shared_state.restoreCancel;
const stepFiber = shared_state.stepFiber;
const tky_coro_from_closure = shared_state.tky_coro_from_closure;
const tky_coro_push_frame = shared_state.tky_coro_push_frame;
const tky_coro_replace_frame = shared_state.tky_coro_replace_frame;
const tky_coro_park_sleep_ms = shared_state.tky_coro_park_sleep_ms;

// ============================================================================
// Stackless Coroutine Combinator Frames (10 constructors matching fiber.zig)
// ============================================================================

fn pushThunkOrFallback(ctx: *abi.TkyFiberCtx, env: ?*const abi.TkyEnv, thunk: abi.TkyVal, argc: u32, argv: ?[*]const abi.TkyVal, resume_state: i32, parent: *abi.TkyCoroFrame, out_st: *c_int, out_val: *abi.TkyOutcome) c_int {
    if (tky_coro_from_closure(thunk, argc, argv)) |child| {
        return tky_coro_push_frame(ctx, child, resume_state, parent);
    }
    out_st.* = rc.tky_closure_call(ctx, env, thunk, argc, argv, out_val);
    return abi.TKY_CORO_READY;
}

const TkyFiberZipFrame = extern struct {
    hdr: abi.TkyCoroFrame = undefined,
    left_thunk: abi.TkyVal = .{},
    right_thunk: abi.TkyVal = .{},
    left_val: abi.TkyVal = .{},
};

fn fiberZipDrop(raw: ?*abi.TkyCoroFrame) callconv(.c) void {
    const f: *TkyFiberZipFrame = @ptrCast(@alignCast(raw.?));
    rc.release(f.left_thunk);
    rc.release(f.right_thunk);
    rc.release(f.left_val);
    rc.tky_shared_env_unref(f.hdr.owned_env);
    rc.tky_coro_free(@ptrCast(f), @sizeOf(TkyFiberZipFrame));
}

fn fiberZipResume(ctx_o: ?*abi.TkyFiberCtx, env: ?*const abi.TkyEnv, raw: ?*abi.TkyCoroFrame, r_st: c_int, r_val: abi.TkyVal, out_st: ?*c_int, out_val: ?*abi.TkyOutcome) callconv(.c) c_int {
    const ctx = ctx_o.?;
    const f: *TkyFiberZipFrame = @ptrCast(@alignCast(raw.?));
    const unit_arg = [_]abi.TkyVal{abi.tkyUnit()};
    if (f.hdr.state == 0) {
        rc.release(r_val);
        var st: c_int = abi.TKY_DONE_OK;
        var res: abi.TkyOutcome = .{};
        const p = pushThunkOrFallback(ctx, env, f.left_thunk, 1, &unit_arg, 1, &f.hdr, &st, &res);
        if (p != abi.TKY_CORO_READY) return p;
        if (st != abi.TKY_DONE_OK) {
            out_st.?.* = st;
            out_val.?.* = res;
            return abi.TKY_CORO_READY;
        }
        f.left_val = res.value;
        f.hdr.state = 2;
        const p2 = pushThunkOrFallback(ctx, env, f.right_thunk, 1, &unit_arg, 2, &f.hdr, &st, &res);
        if (p2 != abi.TKY_CORO_READY) return p2;
        if (st != abi.TKY_DONE_OK) {
            out_st.?.* = st;
            out_val.?.* = res;
            return abi.TKY_CORO_READY;
        }
        var pair = [2]abi.TkyVal{ f.left_val, res.value };
        out_val.?.* = .{ .value = rc.tky_box_new(abi.TKY_OBJ_TUPLE, 0, 2, &pair) };
        rc.release(f.left_val);
        f.left_val = abi.tkyUnit();
        rc.release(res.value);
        out_st.?.* = abi.TKY_DONE_OK;
        return abi.TKY_CORO_READY;
    }
    if (f.hdr.state == 1) {
        if (r_st != abi.TKY_DONE_OK) {
            out_st.?.* = r_st;
            out_val.?.* = .{ .value = r_val };
            return abi.TKY_CORO_READY;
        }
        f.left_val = r_val;
        var st: c_int = abi.TKY_DONE_OK;
        var res: abi.TkyOutcome = .{};
        const p2 = pushThunkOrFallback(ctx, env, f.right_thunk, 1, &unit_arg, 2, &f.hdr, &st, &res);
        if (p2 != abi.TKY_CORO_READY) return p2;
        if (st != abi.TKY_DONE_OK) {
            out_st.?.* = st;
            out_val.?.* = res;
            return abi.TKY_CORO_READY;
        }
        var pair = [2]abi.TkyVal{ f.left_val, res.value };
        out_val.?.* = .{ .value = rc.tky_box_new(abi.TKY_OBJ_TUPLE, 0, 2, &pair) };
        rc.release(f.left_val);
        f.left_val = abi.tkyUnit();
        rc.release(res.value);
        out_st.?.* = abi.TKY_DONE_OK;
        return abi.TKY_CORO_READY;
    }
    if (r_st != abi.TKY_DONE_OK) {
        out_st.?.* = r_st;
        out_val.?.* = .{ .value = r_val };
        return abi.TKY_CORO_READY;
    }
    var pair = [2]abi.TkyVal{ f.left_val, r_val };
    out_val.?.* = .{ .value = rc.tky_box_new(abi.TKY_OBJ_TUPLE, 0, 2, &pair) };
    rc.release(f.left_val);
    f.left_val = abi.tkyUnit();
    rc.release(r_val);
    out_st.?.* = abi.TKY_DONE_OK;
    return abi.TKY_CORO_READY;
}

pub export fn tky_coro_new_fiber_zip(env: ?*const abi.TkyEnv, left_thunk: abi.TkyVal, right_thunk: abi.TkyVal) callconv(.c) *abi.TkyCoroFrame {
    const f = allocCoroFrame(TkyFiberZipFrame, fiberZipResume, fiberZipDrop);
    f.hdr.owned_env = rc.sharedEnvFromRaw(env);
    f.left_thunk = rc.retain(left_thunk);
    f.right_thunk = rc.retain(right_thunk);
    return &f.hdr;
}

const TkyFiberAllFrame = extern struct {
    hdr: abi.TkyCoroFrame = undefined,
    thunk_list: abi.TkyVal = .{},
    vals: ?[*]abi.TkyVal = null,
    count: u32 = 0,
    idx: u32 = 0,
};

fn fiberAllDrop(raw: ?*abi.TkyCoroFrame) callconv(.c) void {
    const f: *TkyFiberAllFrame = @ptrCast(@alignCast(raw.?));
    if (f.vals) |vs| {
        for (0..f.count) |i| rc.release(vs[i]);
        rc.tky_coro_free(@ptrCast(vs), @sizeOf(abi.TkyVal) * f.count);
    }
    rc.release(f.thunk_list);
    rc.tky_shared_env_unref(f.hdr.owned_env);
    rc.tky_coro_free(@ptrCast(f), @sizeOf(TkyFiberAllFrame));
}

fn fiberAllArrayResume(ctx_o: ?*abi.TkyFiberCtx, env: ?*const abi.TkyEnv, raw: ?*abi.TkyCoroFrame, r_st: c_int, r_val: abi.TkyVal, out_st: ?*c_int, out_val: ?*abi.TkyOutcome) callconv(.c) c_int {
    const ctx = ctx_o.?;
    const f: *TkyFiberAllFrame = @ptrCast(@alignCast(raw.?));
    if (f.hdr.state == 0) {
        rc.release(r_val);
        const n_i64 = collections.tky_array_len(f.thunk_list);
        f.count = if (n_i64 > 0) @intCast(n_i64) else 0;
        if (f.count == 0) {
            out_st.?.* = abi.TKY_DONE_OK;
            out_val.?.* = .{ .value = collections.tky_array_empty() };
            return abi.TKY_CORO_READY;
        }
        // Overlap every thunk. Sequential resume hides EntryInFlight: Err is not
        // cached, so each later get loads again. Ok hits still pass that schedule.
        if (runCooperativeAll(ctx, env, f.thunk_list, f.count, out_st.?, out_val.?)) {
            return abi.TKY_CORO_READY;
        }
        const vs: [*]abi.TkyVal = @ptrCast(@alignCast(rc.tky_coro_alloc(@sizeOf(abi.TkyVal) * f.count).?));
        for (0..f.count) |i| vs[i] = abi.tkyUnit();
        f.vals = vs;
        f.idx = 0;
    } else {
        if (r_st != abi.TKY_DONE_OK) {
            out_st.?.* = r_st;
            out_val.?.* = .{ .value = r_val };
            return abi.TKY_CORO_READY;
        }
        f.vals.?[f.idx] = r_val;
        f.idx += 1;
    }
    const unit_arg = [_]abi.TkyVal{abi.tkyUnit()};
    while (f.idx < f.count) {
        const th = collections.tky_array_get(f.thunk_list, @intCast(f.idx));
        var st: c_int = abi.TKY_DONE_OK;
        var res: abi.TkyOutcome = .{};
        const p = pushThunkOrFallback(ctx, env, th, 1, &unit_arg, 1, &f.hdr, &st, &res);
        rc.release(th);
        if (p != abi.TKY_CORO_READY) return p;
        if (st != abi.TKY_DONE_OK) {
            out_st.?.* = st;
            out_val.?.* = res;
            return abi.TKY_CORO_READY;
        }
        f.vals.?[f.idx] = res.value;
        f.idx += 1;
    }
    out_st.?.* = abi.TKY_DONE_OK;
    out_val.?.* = .{ .value = collections.tky_array_new(f.count, f.vals) };
    return abi.TKY_CORO_READY;
}

pub export fn tky_coro_new_fiber_all_array(env: ?*const abi.TkyEnv, thunk_arr: abi.TkyVal) callconv(.c) *abi.TkyCoroFrame {
    const f = allocCoroFrame(TkyFiberAllFrame, fiberAllArrayResume, fiberAllDrop);
    f.hdr.owned_env = rc.sharedEnvFromRaw(env);
    f.thunk_list = rc.retain(thunk_arr);
    return &f.hdr;
}

const TkyScopeAcqRelFrame = extern struct {
    hdr: abi.TkyCoroFrame = undefined,
    acq_thunk: abi.TkyVal = .{},
    rel_fn: abi.TkyVal = .{},
    use_fn: abi.TkyVal = .{},
    resource: abi.TkyVal = .{},
    saved_val: abi.TkyVal = .{},
    saved_status: c_int = abi.TKY_DONE_OK,
    saved_cancel: u32 = 0,
};

fn scopeAcqRelDrop(raw: ?*abi.TkyCoroFrame) callconv(.c) void {
    const f: *TkyScopeAcqRelFrame = @ptrCast(@alignCast(raw.?));
    rc.release(f.acq_thunk);
    rc.release(f.rel_fn);
    rc.release(f.use_fn);
    rc.release(f.resource);
    rc.release(f.saved_val);
    rc.tky_shared_env_unref(f.hdr.owned_env);
    rc.tky_coro_free(@ptrCast(f), @sizeOf(TkyScopeAcqRelFrame));
}

fn scopeAcqRelResume(ctx_o: ?*abi.TkyFiberCtx, env: ?*const abi.TkyEnv, raw: ?*abi.TkyCoroFrame, r_st: c_int, r_val: abi.TkyVal, out_st: ?*c_int, out_val: ?*abi.TkyOutcome) callconv(.c) c_int {
    const ctx = ctx_o.?;
    const fib: *WasmFiber = @ptrCast(@alignCast(ctx.fiber.?));
    const f: *TkyScopeAcqRelFrame = @ptrCast(@alignCast(raw.?));
    const unit_arg = [_]abi.TkyVal{abi.tkyUnit()};
    if (f.hdr.state == 0) {
        rc.release(r_val);
        var st: c_int = abi.TKY_DONE_OK;
        var res: abi.TkyOutcome = .{};
        const p = pushThunkOrFallback(ctx, env, f.acq_thunk, 1, &unit_arg, 1, &f.hdr, &st, &res);
        if (p != abi.TKY_CORO_READY) return p;
        if (st != abi.TKY_DONE_OK) {
            out_st.?.* = st;
            out_val.?.* = res;
            return abi.TKY_CORO_READY;
        }
        f.resource = res.value;
        var args = [1]abi.TkyVal{f.resource};
        const p2 = pushThunkOrFallback(ctx, env, f.use_fn, 1, &args, 2, &f.hdr, &st, &res);
        if (p2 != abi.TKY_CORO_READY) return p2;
        f.saved_status = st;
        f.saved_val = res.value;
        f.saved_cancel = saveAndMaskCancel(ctx, fib);
        const p3 = pushThunkOrFallback(ctx, env, f.rel_fn, 1, &args, 3, &f.hdr, &st, &res);
        if (p3 != abi.TKY_CORO_READY) return p3;
        rc.release(res.value);
        restoreCancel(ctx, fib, f.saved_cancel);
        out_st.?.* = f.saved_status;
        out_val.?.* = .{ .value = f.saved_val };
        f.saved_val = abi.tkyUnit();
        return abi.TKY_CORO_READY;
    }
    if (f.hdr.state == 1) {
        if (r_st != abi.TKY_DONE_OK) {
            out_st.?.* = r_st;
            out_val.?.* = .{ .value = r_val };
            return abi.TKY_CORO_READY;
        }
        f.resource = r_val;
        var args = [1]abi.TkyVal{f.resource};
        var st: c_int = abi.TKY_DONE_OK;
        var res: abi.TkyOutcome = .{};
        const p2 = pushThunkOrFallback(ctx, env, f.use_fn, 1, &args, 2, &f.hdr, &st, &res);
        if (p2 != abi.TKY_CORO_READY) return p2;
        f.saved_status = st;
        f.saved_val = res.value;
        f.saved_cancel = saveAndMaskCancel(ctx, fib);
        const p3 = pushThunkOrFallback(ctx, env, f.rel_fn, 1, &args, 3, &f.hdr, &st, &res);
        if (p3 != abi.TKY_CORO_READY) return p3;
        rc.release(res.value);
        restoreCancel(ctx, fib, f.saved_cancel);
        out_st.?.* = f.saved_status;
        out_val.?.* = .{ .value = f.saved_val };
        f.saved_val = abi.tkyUnit();
        return abi.TKY_CORO_READY;
    }
    if (f.hdr.state == 2) {
        f.saved_status = r_st;
        f.saved_val = r_val;
        f.saved_cancel = saveAndMaskCancel(ctx, fib);
        var args = [1]abi.TkyVal{f.resource};
        var st: c_int = abi.TKY_DONE_OK;
        var res: abi.TkyOutcome = .{};
        const p3 = pushThunkOrFallback(ctx, env, f.rel_fn, 1, &args, 3, &f.hdr, &st, &res);
        if (p3 != abi.TKY_CORO_READY) return p3;
        rc.release(res.value);
        restoreCancel(ctx, fib, f.saved_cancel);
        out_st.?.* = f.saved_status;
        out_val.?.* = .{ .value = f.saved_val };
        f.saved_val = abi.tkyUnit();
        return abi.TKY_CORO_READY;
    }
    rc.release(r_val);
    restoreCancel(ctx, fib, f.saved_cancel);
    out_st.?.* = f.saved_status;
    out_val.?.* = .{ .value = f.saved_val };
    f.saved_val = abi.tkyUnit();
    return abi.TKY_CORO_READY;
}

pub export fn tky_coro_new_scope_acquire_release(env: ?*const abi.TkyEnv, acq_thunk: abi.TkyVal, rel_fn: abi.TkyVal, use_fn: abi.TkyVal) callconv(.c) *abi.TkyCoroFrame {
    const f = allocCoroFrame(TkyScopeAcqRelFrame, scopeAcqRelResume, scopeAcqRelDrop);
    f.hdr.owned_env = rc.sharedEnvFromRaw(env);
    f.acq_thunk = rc.retain(acq_thunk);
    f.rel_fn = rc.retain(rel_fn);
    f.use_fn = rc.retain(use_fn);
    return &f.hdr;
}

const TkyScopeHookFrame = extern struct {
    hdr: abi.TkyCoroFrame = undefined,
    body_thunk: abi.TkyVal = .{},
    hook_thunk: abi.TkyVal = .{},
    saved_val: abi.TkyVal = .{},
    saved_status: c_int = abi.TKY_DONE_OK,
    saved_cancel: u32 = 0,
    only_on_interrupt: bool = false,
};

fn scopeHookDrop(raw: ?*abi.TkyCoroFrame) callconv(.c) void {
    const f: *TkyScopeHookFrame = @ptrCast(@alignCast(raw.?));
    rc.release(f.body_thunk);
    rc.release(f.hook_thunk);
    rc.release(f.saved_val);
    rc.tky_shared_env_unref(f.hdr.owned_env);
    rc.tky_coro_free(@ptrCast(f), @sizeOf(TkyScopeHookFrame));
}

fn scopeHookResume(ctx_o: ?*abi.TkyFiberCtx, env: ?*const abi.TkyEnv, raw: ?*abi.TkyCoroFrame, r_st: c_int, r_val: abi.TkyVal, out_st: ?*c_int, out_val: ?*abi.TkyOutcome) callconv(.c) c_int {
    const ctx = ctx_o.?;
    const fib: *WasmFiber = @ptrCast(@alignCast(ctx.fiber.?));
    const f: *TkyScopeHookFrame = @ptrCast(@alignCast(raw.?));
    const unit_arg = [_]abi.TkyVal{abi.tkyUnit()};
    if (f.hdr.state == 0) {
        rc.release(r_val);
        var st: c_int = abi.TKY_DONE_OK;
        var res: abi.TkyOutcome = .{};
        const p = pushThunkOrFallback(ctx, env, f.body_thunk, 1, &unit_arg, 1, &f.hdr, &st, &res);
        if (p != abi.TKY_CORO_READY) return p;
        if (f.only_on_interrupt and st != abi.TKY_DONE_CANCELLED) {
            out_st.?.* = st;
            out_val.?.* = res;
            return abi.TKY_CORO_READY;
        }
        f.saved_status = st;
        f.saved_val = res.value;
        f.saved_cancel = saveAndMaskCancel(ctx, fib);
        const p2 = pushThunkOrFallback(ctx, env, f.hook_thunk, 1, &unit_arg, 2, &f.hdr, &st, &res);
        if (p2 != abi.TKY_CORO_READY) return p2;
        rc.release(res.value);
        restoreCancel(ctx, fib, f.saved_cancel);
        out_st.?.* = f.saved_status;
        out_val.?.* = .{ .value = f.saved_val };
        f.saved_val = abi.tkyUnit();
        return abi.TKY_CORO_READY;
    }
    if (f.hdr.state == 1) {
        if (f.only_on_interrupt and r_st != abi.TKY_DONE_CANCELLED) {
            out_st.?.* = r_st;
            out_val.?.* = .{ .value = r_val };
            return abi.TKY_CORO_READY;
        }
        f.saved_status = r_st;
        f.saved_val = r_val;
        f.saved_cancel = saveAndMaskCancel(ctx, fib);
        var st: c_int = abi.TKY_DONE_OK;
        var res: abi.TkyOutcome = .{};
        const p2 = pushThunkOrFallback(ctx, env, f.hook_thunk, 1, &unit_arg, 2, &f.hdr, &st, &res);
        if (p2 != abi.TKY_CORO_READY) return p2;
        rc.release(res.value);
        restoreCancel(ctx, fib, f.saved_cancel);
        out_st.?.* = f.saved_status;
        out_val.?.* = .{ .value = f.saved_val };
        f.saved_val = abi.tkyUnit();
        return abi.TKY_CORO_READY;
    }
    rc.release(r_val);
    restoreCancel(ctx, fib, f.saved_cancel);
    out_st.?.* = f.saved_status;
    out_val.?.* = .{ .value = f.saved_val };
    f.saved_val = abi.tkyUnit();
    return abi.TKY_CORO_READY;
}

pub export fn tky_coro_new_scope_ensuring(env: ?*const abi.TkyEnv, body_thunk: abi.TkyVal, fin_thunk: abi.TkyVal) callconv(.c) *abi.TkyCoroFrame {
    const f = allocCoroFrame(TkyScopeHookFrame, scopeHookResume, scopeHookDrop);
    f.hdr.owned_env = rc.sharedEnvFromRaw(env);
    f.body_thunk = rc.retain(body_thunk);
    f.hook_thunk = rc.retain(fin_thunk);
    f.only_on_interrupt = false;
    return &f.hdr;
}

pub export fn tky_coro_new_scope_on_interrupt(env: ?*const abi.TkyEnv, body_thunk: abi.TkyVal, int_thunk: abi.TkyVal) callconv(.c) *abi.TkyCoroFrame {
    const f = allocCoroFrame(TkyScopeHookFrame, scopeHookResume, scopeHookDrop);
    f.hdr.owned_env = rc.sharedEnvFromRaw(env);
    f.body_thunk = rc.retain(body_thunk);
    f.hook_thunk = rc.retain(int_thunk);
    f.only_on_interrupt = true;
    return &f.hdr;
}

const TkyTimerSleepFrame = extern struct {
    hdr: abi.TkyCoroFrame = undefined,
    ms: i64 = 0,
};

fn timerSleepDrop(raw: ?*abi.TkyCoroFrame) callconv(.c) void {
    const f: *TkyTimerSleepFrame = @ptrCast(@alignCast(raw.?));
    rc.tky_shared_env_unref(f.hdr.owned_env);
    rc.tky_coro_free(@ptrCast(f), @sizeOf(TkyTimerSleepFrame));
}

fn timerSleepResume(ctx_o: ?*abi.TkyFiberCtx, _: ?*const abi.TkyEnv, raw: ?*abi.TkyCoroFrame, _: c_int, r_val: abi.TkyVal, out_st: ?*c_int, out_val: ?*abi.TkyOutcome) callconv(.c) c_int {
    rc.release(r_val);
    const f: *TkyTimerSleepFrame = @ptrCast(@alignCast(raw.?));
    if (f.hdr.state == 0) {
        return tky_coro_park_sleep_ms(ctx_o.?, f.ms, 1, &f.hdr, out_st.?, out_val.?);
    }
    out_st.?.* = abi.TKY_DONE_OK;
    out_val.?.value = abi.tkyUnit();
    return abi.TKY_CORO_READY;
}

fn spawnTimerFiber(env: ?*const abi.TkyEnv, ms: i64) *WasmFiber {
    const frame = allocCoroFrame(TkyTimerSleepFrame, timerSleepResume, timerSleepDrop);
    frame.ms = ms;
    const wf: *WasmFiber = @ptrCast(@alignCast(rc.xcalloc(1, @sizeOf(WasmFiber), "WasmFiber").?));
    wf.* = .{
        .top_frame = &frame.hdr,
        .shared_env = rc.sharedEnvFromRaw(env),
        .refs = 1,
        .id = allocFiberId(),
    };
    shared_state.g_stackless_spawned += 1;
    return wf;
}

const TkyFiberRaceFrame = extern struct {
    hdr: abi.TkyCoroFrame = undefined,
    left_thunk: abi.TkyVal = .{},
    right_thunk: abi.TkyVal = .{},
    timeout_ms: i64 = 0,
    is_timeout: bool = false,
};

fn fiberRaceDrop(raw: ?*abi.TkyCoroFrame) callconv(.c) void {
    const f: *TkyFiberRaceFrame = @ptrCast(@alignCast(raw.?));
    rc.release(f.left_thunk);
    rc.release(f.right_thunk);
    rc.tky_shared_env_unref(f.hdr.owned_env);
    rc.tky_coro_free(@ptrCast(f), @sizeOf(TkyFiberRaceFrame));
}

fn spawnCoroFiber(env: ?*const abi.TkyEnv, thunk: abi.TkyVal) ?*WasmFiber {
    const obj = abi.tkyValAsObj(thunk, abi.TKY_OBJ_CLOSURE) orelse return null;
    const c: *const abi.TkyClosure = @ptrCast(@alignCast(obj));
    if (c.coro_create_fn == null) return null;
    const unit_arg = [_]abi.TkyVal{abi.tkyUnit()};
    const frame = tky_coro_from_closure(thunk, 1, &unit_arg) orelse return null;
    const wf: *WasmFiber = @ptrCast(@alignCast(rc.xcalloc(1, @sizeOf(WasmFiber), "WasmFiber").?));
    wf.* = .{
        .top_frame = frame,
        .shared_env = rc.sharedEnvFromRaw(env),
        .refs = 1,
        .id = allocFiberId(),
    };
    shared_state.g_stackless_spawned += 1;
    return wf;
}

fn allFibersFinished(children: [*]*WasmFiber, n: usize) bool {
    for (0..n) |i| {
        if (!children[i].finished) return false;
    }
    return true;
}

fn takeFiberOutcome(fib: *WasmFiber) abi.TkyVal {
    const value = fib.outcome.value;
    fib.outcome.value = abi.tkyUnit();
    return value;
}

fn publishAllResults(children: [*]*WasmFiber, n: u32, out_st: *c_int, out_val: *abi.TkyOutcome) void {
    const n_usize: usize = @intCast(n);
    var final_status: c_int = abi.TKY_DONE_OK;
    var err_val = abi.tkyUnit();
    const raw = rc.xcalloc(n_usize, @sizeOf(abi.TkyVal), "tky_fiber_all_array").?;
    const vals: [*]abi.TkyVal = @ptrCast(@alignCast(raw));
    for (0..n_usize) |i| vals[i] = abi.tkyUnit();
    for (0..n_usize) |i| {
        const child = children[i];
        const cs: c_int = if (child.finished) child.status else abi.TKY_DONE_CANCELLED;
        const value = takeFiberOutcome(child);
        if (cs == abi.TKY_DONE_ERR and final_status != abi.TKY_DONE_ERR) {
            rc.release(err_val);
            final_status = abi.TKY_DONE_ERR;
            err_val = value;
        } else if (final_status == abi.TKY_DONE_OK and cs != abi.TKY_DONE_OK) {
            final_status = cs;
            err_val = value;
        } else if (cs == abi.TKY_DONE_OK and final_status == abi.TKY_DONE_OK) {
            vals[i] = value;
        } else {
            rc.release(value);
        }
    }
    if (final_status == abi.TKY_DONE_OK) {
        out_val.* = .{ .value = collections.tky_array_new(n, vals) };
        out_st.* = abi.TKY_DONE_OK;
    } else {
        out_val.* = .{ .value = err_val };
        out_st.* = final_status;
    }
    for (0..n_usize) |i| rc.release(vals[i]);
    lc.wFree(raw);
}

/// Run every thunk on its own fiber. Skipped time advances only when the
/// ready queue is empty, so a sleeper is not fired early. A sleeper whose
/// logical deadline has already passed is queued even while a sibling yields.
/// Deferred, semaphore, and queue waiters park off the ready queue.
pub fn runCooperativeAll(
    ctx: *abi.TkyFiberCtx,
    env: ?*const abi.TkyEnv,
    thunk_arr: abi.TkyVal,
    n: u32,
    out_st: *c_int,
    out_val: *abi.TkyOutcome,
) bool {
    if (n == 0) {
        out_st.* = abi.TKY_DONE_OK;
        out_val.* = .{ .value = collections.tky_array_empty() };
        return true;
    }
    const n_usize: usize = @intCast(n);
    const raw = rc.xcalloc(n_usize, @sizeOf(*WasmFiber), "tky_fiber_all_array") orelse return false;
    const children: [*]*WasmFiber = @ptrCast(@alignCast(raw));
    for (0..n_usize) |i| {
        const th = collections.tky_array_get(thunk_arr, @intCast(i));
        const spawned = spawnCoroFiber(env, th);
        rc.release(th);
        if (spawned == null) {
            for (0..i) |j| wasmFiberUnref(children[j]);
            lc.wFree(raw);
            return false;
        }
        children[i] = spawned.?;
    }
    const saved_fib = ctx.fiber;
    defer ctx.fiber = saved_fib;
    for (0..n_usize) |i| readyPush(children[i]);
    var stall: usize = 0;
    while (!allFibersFinished(children, n_usize)) {
        if (abi.isCancelled(ctx)) {
            for (0..n_usize) |i| children[i].cancelled = 1;
            break;
        }
        _ = shared_state.sleepWakeDue();
        const ready_n = shared_state.readyCount();
        if (ready_n == 0) {
            if (!sleepWakeEarliest()) {
                stall += 1;
                if (stall > 4096) {
                    for (0..n_usize) |i| children[i].cancelled = 1;
                    break;
                }
                var nudged = false;
                for (0..n_usize) |i| {
                    const child = children[i];
                    if (!child.finished and !child.in_ready and !child.in_sleep and !child.in_wait) {
                        stepFiber(child);
                        nudged = true;
                        break;
                    }
                }
                if (!nudged) {
                    for (0..n_usize) |i| children[i].cancelled = 1;
                    break;
                }
            } else {
                stall = 0;
            }
        } else {
            stall = 0;
            var i: usize = 0;
            while (i < ready_n) : (i += 1) {
                const next = readyPop() orelse break;
                stepFiber(next);
                wasmFiberUnref(next);
            }
        }
    }
    for (0..n_usize) |i| {
        if (!children[i].finished) drainCancelledLoser(children[i]);
    }
    publishAllResults(children, n, out_st, out_val);
    for (0..n_usize) |i| wasmFiberUnref(children[i]);
    lc.wFree(raw);
    return true;
}

fn drainCancelledLoser(loser: *WasmFiber) void {
    loser.cancelled = 1;
    if (loser.in_wait) {
        waitUnlink(loser);
        readyPush(loser);
    }
    if (sleepRemove(loser)) {
        loser.park_kind = .none;
        readyPush(loser);
    }
    var steps: usize = 0;
    while (!loser.finished and steps < 4096) : (steps += 1) {
        _ = sleepWakeDue();
        if (readyPop()) |next| {
            stepFiber(next);
            wasmFiberUnref(next);
        } else if (!sleepWakeEarliest()) {
            stepFiber(loser);
            if (!loser.finished and !loser.in_ready and !loser.in_sleep and !loser.in_wait) break;
        }
    }
}

pub fn runCooperativeRace(
    ctx: *abi.TkyFiberCtx,
    env: ?*const abi.TkyEnv,
    left_thunk: abi.TkyVal,
    right_thunk: abi.TkyVal,
    out_st: *c_int,
    out_val: *abi.TkyOutcome,
) bool {
    const lf = spawnCoroFiber(env, left_thunk) orelse return false;
    const rf = spawnCoroFiber(env, right_thunk) orelse {
        wasmFiberUnref(lf);
        return false;
    };
    const saved_fib = ctx.fiber;
    defer ctx.fiber = saved_fib;
    readyPush(lf);
    readyPush(rf);
    var stall: usize = 0;
    while (!lf.finished and !rf.finished) {
        _ = sleepWakeDue();
        if (readyPop()) |next| {
            stepFiber(next);
            wasmFiberUnref(next);
            stall = 0;
        } else if (!sleepWakeEarliest()) {
            stall += 1;
            if (stall > 4096) {
                lf.cancelled = 1;
                rf.cancelled = 1;
                break;
            }
            stepFiber(lf);
            if (!lf.finished) stepFiber(rf);
        }
    }
    const winner = if (lf.finished) lf else rf;
    const loser = if (lf.finished) rf else lf;
    drainCancelledLoser(loser);
    if (!winner.finished) {
        out_st.* = abi.TKY_DONE_CANCELLED;
        out_val.* = .{ .value = abi.tkyUnit() };
    } else {
        out_st.* = winner.status;
        out_val.* = .{ .value = rc.retain(winner.outcome.value) };
    }
    wasmFiberUnref(lf);
    wasmFiberUnref(rf);
    return true;
}

fn checkDeadlineImpl(ctx: *abi.TkyFiberCtx, fib: *WasmFiber) void {
    if (fib.deadline_ns > 0 and monotonicNowNs() >= fib.deadline_ns) {
        fib.cancelled = 1;
        if (ctx.cancel_mask_depth == 0) ctx.cancelled = 1;
    }
}

pub fn runTimeoutRace(
    ctx: *abi.TkyFiberCtx,
    env: ?*const abi.TkyEnv,
    ms: i64,
    thunk: abi.TkyVal,
    out_st: *c_int,
    out_val: *abi.TkyOutcome,
) void {
    if (ms <= 0) {
        out_st.* = abi.TKY_DONE_ERR;
        out_val.* = .{ .value = makeTimeoutError(ms) };
        return;
    }
    shared_state.registerDeadlineCheckHook(checkDeadlineImpl);
    if (spawnCoroFiber(env, thunk)) |lf| {
        const timer_f = spawnTimerFiber(env, ms);
        const saved_fib = ctx.fiber;
        defer ctx.fiber = saved_fib;
        readyPush(lf);
        readyPush(timer_f);
        var stall: usize = 0;
        while (!lf.finished and !timer_f.finished) {
            if (abi.isCancelled(ctx)) {
                lf.cancelled = 1;
                timer_f.cancelled = 1;
                break;
            }
            _ = sleepWakeDue();
            if (readyPop()) |next| {
                stepFiber(next);
                wasmFiberUnref(next);
                stall = 0;
            } else if (!sleepWakeEarliest()) {
                stall += 1;
                if (stall > 4096) {
                    lf.cancelled = 1;
                    timer_f.cancelled = 1;
                    break;
                }
                stepFiber(lf);
                if (!lf.finished) stepFiber(timer_f);
            }
        }
        if (lf.finished) {
            drainCancelledLoser(timer_f);
            out_st.* = lf.status;
            out_val.* = .{ .value = rc.retain(lf.outcome.value) };
        } else if (timer_f.finished) {
            drainCancelledLoser(lf);
            out_st.* = abi.TKY_DONE_ERR;
            out_val.* = .{ .value = makeTimeoutError(ms) };
        } else {
            drainCancelledLoser(lf);
            drainCancelledLoser(timer_f);
            out_st.* = abi.TKY_DONE_CANCELLED;
            out_val.* = .{ .value = abi.tkyUnit() };
        }
        wasmFiberUnref(lf);
        wasmFiberUnref(timer_f);
        return;
    }

    const fib: *WasmFiber = @ptrCast(@alignCast(ctx.fiber.?));
    const prev_deadline = fib.deadline_ns;
    const prev_cancelled = fib.cancelled | ctx.cancelled;
    const ns = ms *| 1_000_000;
    const new_deadline = monotonicNowNs() +| ns;
    fib.deadline_ns = if (prev_deadline > 0 and prev_deadline < new_deadline) prev_deadline else new_deadline;
    const unit_arg = [_]abi.TkyVal{abi.tkyUnit()};
    const st = rc.tky_closure_call(ctx, env, thunk, 1, &unit_arg, out_val);
    const timed_out = monotonicNowNs() >= new_deadline;
    fib.deadline_ns = prev_deadline;
    if (st == abi.TKY_DONE_CANCELLED and timed_out and prev_cancelled == 0) {
        rc.release(out_val.value);
        fib.cancelled = 0;
        ctx.cancelled = 0;
        out_st.* = abi.TKY_DONE_ERR;
        out_val.* = .{ .value = makeTimeoutError(ms) };
        return;
    }
    out_st.* = st;
}

fn fiberRaceResume(ctx_o: ?*abi.TkyFiberCtx, env: ?*const abi.TkyEnv, raw: ?*abi.TkyCoroFrame, r_st: c_int, r_val: abi.TkyVal, out_st: ?*c_int, out_val: ?*abi.TkyOutcome) callconv(.c) c_int {
    const f: *TkyFiberRaceFrame = @ptrCast(@alignCast(raw.?));
    const unit_arg = [_]abi.TkyVal{abi.tkyUnit()};
    if (f.hdr.state == 0) {
        rc.release(r_val);
        if (f.is_timeout) {
            runTimeoutRace(ctx_o.?, env, f.timeout_ms, f.left_thunk, out_st.?, out_val.?);
            return abi.TKY_CORO_READY;
        }
        if (abi.tkyValAsObj(f.right_thunk, abi.TKY_OBJ_CLOSURE) != null) {
            if (runCooperativeRace(ctx_o.?, env, f.left_thunk, f.right_thunk, out_st.?, out_val.?)) {
                return abi.TKY_CORO_READY;
            }
        }
        return pushThunkOrFallback(ctx_o.?, env, f.left_thunk, 1, &unit_arg, 1, &f.hdr, out_st.?, out_val.?);
    }
    out_st.?.* = r_st;
    out_val.?.* = .{ .value = r_val };
    return abi.TKY_CORO_READY;
}

pub export fn tky_coro_new_fiber_race(env: ?*const abi.TkyEnv, left_thunk: abi.TkyVal, right_thunk: abi.TkyVal) callconv(.c) *abi.TkyCoroFrame {
    const f = allocCoroFrame(TkyFiberRaceFrame, fiberRaceResume, fiberRaceDrop);
    f.hdr.owned_env = rc.sharedEnvFromRaw(env);
    f.left_thunk = rc.retain(left_thunk);
    f.right_thunk = rc.retain(right_thunk);
    f.is_timeout = false;
    return &f.hdr;
}

pub export fn tky_coro_new_clock_timeout(env: ?*const abi.TkyEnv, ms: i64, thunk: abi.TkyVal) callconv(.c) *abi.TkyCoroFrame {
    const f = allocCoroFrame(TkyFiberRaceFrame, fiberRaceResume, fiberRaceDrop);
    f.hdr.owned_env = rc.sharedEnvFromRaw(env);
    f.left_thunk = rc.retain(thunk);
    f.right_thunk = abi.tkyUnit();
    f.timeout_ms = ms;
    f.is_timeout = true;
    return &f.hdr;
}

const TkyScheduleRetryFrame = extern struct {
    hdr: abi.TkyCoroFrame = undefined,
    sched: abi.TkyVal = .{},
    thunk: abi.TkyVal = .{},
    attempt: i64 = 0,
    max_r: i64 = 0,
};

fn scheduleRetryDrop(raw: ?*abi.TkyCoroFrame) callconv(.c) void {
    const f: *TkyScheduleRetryFrame = @ptrCast(@alignCast(raw.?));
    rc.release(f.sched);
    rc.release(f.thunk);
    rc.tky_shared_env_unref(f.hdr.owned_env);
    rc.tky_coro_free(@ptrCast(f), @sizeOf(TkyScheduleRetryFrame));
}

fn scheduleRetryResume(ctx_o: ?*abi.TkyFiberCtx, env: ?*const abi.TkyEnv, raw: ?*abi.TkyCoroFrame, r_st: c_int, r_val: abi.TkyVal, out_st: ?*c_int, out_val: ?*abi.TkyOutcome) callconv(.c) c_int {
    const f: *TkyScheduleRetryFrame = @ptrCast(@alignCast(raw.?));
    if (f.hdr.state == 0) {
        rc.release(r_val);
        if (abi.tkyValAsObj(f.sched, abi.TKY_OBJ_SCHEDULE)) |obj| {
            const s: *const TkySchedule = @ptrCast(@alignCast(obj));
            f.max_r = s.max_retries;
        }
    } else {
        if (r_st == abi.TKY_DONE_OK or f.attempt >= f.max_r or r_st == abi.TKY_DONE_CANCELLED) {
            out_st.?.* = r_st;
            out_val.?.* = .{ .value = r_val };
            return abi.TKY_CORO_READY;
        }
        rc.release(r_val);
        f.attempt += 1;
    }
    const unit_arg = [_]abi.TkyVal{abi.tkyUnit()};
    while (true) {
        var st: c_int = abi.TKY_DONE_OK;
        var res: abi.TkyOutcome = .{};
        const p = pushThunkOrFallback(ctx_o.?, env, f.thunk, 1, &unit_arg, 1, &f.hdr, &st, &res);
        if (p != abi.TKY_CORO_READY) return p;
        if (st == abi.TKY_DONE_OK or f.attempt >= f.max_r or st == abi.TKY_DONE_CANCELLED) {
            out_st.?.* = st;
            out_val.?.* = res;
            return abi.TKY_CORO_READY;
        }
        rc.release(res.value);
        f.attempt += 1;
    }
}

pub export fn tky_coro_new_schedule_retry(env: ?*const abi.TkyEnv, sched: abi.TkyVal, thunk: abi.TkyVal) callconv(.c) *abi.TkyCoroFrame {
    const f = allocCoroFrame(TkyScheduleRetryFrame, scheduleRetryResume, scheduleRetryDrop);
    f.hdr.owned_env = rc.sharedEnvFromRaw(env);
    f.sched = rc.retain(sched);
    f.thunk = rc.retain(thunk);
    return &f.hdr;
}

const TkyLayerProvideFrame = extern struct {
    hdr: abi.TkyCoroFrame = undefined,
    layer: abi.TkyVal = .{},
    body_thunk: abi.TkyVal = .{},
    saved_val: abi.TkyVal = .{},
    pending_res: abi.TkyVal = .{},
    prev_caps: ?[*]abi.TkyVal = null,
    built_vtables: ?[*]abi.TkyVal = null,
    acquired_res: ?[*]abi.TkyVal = null,
    acquired_rel: ?[*]abi.TkyVal = null,
    mask_fib: ?*WasmFiber = null,
    n: usize = 0,
    idx: usize = 0,
    acquired: usize = 0,
    unwind_idx: usize = 0,
    saved_status: c_int = abi.TKY_DONE_OK,
    masked: bool = false,
};

fn layerProvideSetCap(f: *TkyLayerProvideFrame, slot: u32, val: abi.TkyVal) void {
    f.hdr.owned_env = rc.sharedEnvSetCapCow(f.hdr.owned_env, slot, val);
}

fn freeValSlice(ptr_opt: ?[*]abi.TkyVal, n: usize) void {
    const ptr = ptr_opt orelse return;
    for (0..n) |i| rc.release(ptr[i]);
    rc.tky_coro_free(@ptrCast(ptr), @sizeOf(abi.TkyVal) * n);
}

fn layerProvideDrop(raw: ?*abi.TkyCoroFrame) callconv(.c) void {
    const f: *TkyLayerProvideFrame = @ptrCast(@alignCast(raw.?));
    if (f.masked) {
        if (f.mask_fib) |mf| {
            if (mf.cancel_mask_depth > 0) mf.cancel_mask_depth -= 1;
            wasmFiberUnref(mf);
            f.mask_fib = null;
        }
        f.masked = false;
    }
    freeValSlice(f.prev_caps, f.n);
    freeValSlice(f.built_vtables, f.n);
    freeValSlice(f.acquired_res, f.n);
    freeValSlice(f.acquired_rel, f.n);
    rc.release(f.pending_res);
    rc.release(f.saved_val);
    rc.release(f.layer);
    rc.release(f.body_thunk);
    rc.tky_shared_env_unref(f.hdr.owned_env);
    rc.tky_coro_free(@ptrCast(f), @sizeOf(TkyLayerProvideFrame));
}

fn layerProvideResume(ctx_o: ?*abi.TkyFiberCtx, env_in: ?*const abi.TkyEnv, raw: ?*abi.TkyCoroFrame, rs_in: c_int, rv_in: abi.TkyVal, out_st: ?*c_int, out_val: ?*abi.TkyOutcome) callconv(.c) c_int {
    const ctx = ctx_o.?;
    const f: *TkyLayerProvideFrame = @ptrCast(@alignCast(raw.?));
    var rs = rs_in;
    var rv = rv_in;
    var env = env_in;
    const unit_arg = [_]abi.TkyVal{abi.tkyUnit()};

    while (true) {
        switch (f.hdr.state) {
            0 => {
                const l_obj = abi.tkyValAsObj(f.layer, abi.TKY_OBJ_LAYER) orelse {
                    if (tky_coro_from_closure(f.body_thunk, 1, &unit_arg)) |child| {
                        return tky_coro_replace_frame(ctx, child, &f.hdr);
                    }
                    out_st.?.* = rc.tky_closure_call(ctx, env, f.body_thunk, 1, &unit_arg, out_val.?);
                    return abi.TKY_CORO_READY;
                };
                const l: *const abi.TkyLayer = @ptrCast(@alignCast(l_obj));
                const n: usize = l.count;
                f.n = n;
                if (f.hdr.owned_env == null) {
                    f.hdr.owned_env = rc.sharedEnvFromRaw(env);
                }
                if (n > 0) {
                    f.prev_caps = @ptrCast(@alignCast(rc.tky_coro_alloc(@sizeOf(abi.TkyVal) * n).?));
                    f.built_vtables = @ptrCast(@alignCast(rc.tky_coro_alloc(@sizeOf(abi.TkyVal) * n).?));
                    f.acquired_res = @ptrCast(@alignCast(rc.tky_coro_alloc(@sizeOf(abi.TkyVal) * n).?));
                    f.acquired_rel = @ptrCast(@alignCast(rc.tky_coro_alloc(@sizeOf(abi.TkyVal) * n).?));
                }
                f.idx = 0;
                f.acquired = 0;
                f.hdr.state = 1;
            },
            1 => {
                const l: *const abi.TkyLayer = @ptrCast(@alignCast(f.layer.payload.obj.?));
                const entries = l.entriesConstPtr();
                while (f.idx < f.n) {
                    const i = f.idx;
                    const e = &entries[i];
                    const cur_env_ptr = rc.tky_shared_env_ptr(f.hdr.owned_env);
                    if (e.cap_slot < abi.MAX_CAPS) {
                        rc.release(f.prev_caps.?[i]);
                        f.prev_caps.?[i] = rc.retain(cur_env_ptr.caps[e.cap_slot]);
                    }
                    if (e.build_fn.tag == abi.TKY_TAG_UNIT) {
                        f.built_vtables.?[i] = rc.retain(e.vtable);
                        layerProvideSetCap(f, e.cap_slot, f.built_vtables.?[i]);
                        env = rc.tky_shared_env_ptr(f.hdr.owned_env);
                        f.idx += 1;
                        f.acquired = f.idx;
                        continue;
                    }
                    if (tky_coro_from_closure(e.build_fn, 1, &unit_arg)) |child| {
                        const next_state: i32 = if (e.make_fn.tag == abi.TKY_TAG_UNIT) 2 else 3;
                        return tky_coro_push_frame(ctx, child, next_state, &f.hdr);
                    }
                    var step_out: abi.TkyOutcome = .{};
                    rs = rc.tky_closure_call(ctx, rc.tky_shared_env_ptr(f.hdr.owned_env), e.build_fn, 1, &unit_arg, &step_out);
                    rv = step_out.value;
                    f.hdr.state = if (e.make_fn.tag == abi.TKY_TAG_UNIT) 2 else 3;
                    break;
                }
                if (f.hdr.state == 1) f.hdr.state = 6;
            },
            2 => {
                if (rs != abi.TKY_DONE_OK) {
                    f.saved_status = rs;
                    f.saved_val = rv;
                    f.unwind_idx = f.acquired;
                    f.hdr.state = 8;
                } else {
                    const l: *const abi.TkyLayer = @ptrCast(@alignCast(f.layer.payload.obj.?));
                    const e = &l.entriesConstPtr()[f.idx];
                    f.built_vtables.?[f.idx] = rv;
                    layerProvideSetCap(f, e.cap_slot, rv);
                    env = rc.tky_shared_env_ptr(f.hdr.owned_env);
                    f.idx += 1;
                    f.acquired = f.idx;
                    f.hdr.state = 1;
                }
            },
            3 => {
                if (rs != abi.TKY_DONE_OK) {
                    f.saved_status = rs;
                    f.saved_val = rv;
                    f.unwind_idx = f.acquired;
                    f.hdr.state = 8;
                } else {
                    f.pending_res = rv;
                    f.hdr.state = 4;
                }
            },
            4 => {
                const l: *const abi.TkyLayer = @ptrCast(@alignCast(f.layer.payload.obj.?));
                const e = &l.entriesConstPtr()[f.idx];
                const res_arg = [_]abi.TkyVal{f.pending_res};
                if (tky_coro_from_closure(e.make_fn, 1, &res_arg)) |child| {
                    return tky_coro_push_frame(ctx, child, 5, &f.hdr);
                }
                var make_out: abi.TkyOutcome = .{};
                rs = rc.tky_closure_call(ctx, rc.tky_shared_env_ptr(f.hdr.owned_env), e.make_fn, 1, &res_arg, &make_out);
                rv = make_out.value;
                f.hdr.state = 5;
            },
            5 => {
                const l: *const abi.TkyLayer = @ptrCast(@alignCast(f.layer.payload.obj.?));
                const e = &l.entriesConstPtr()[f.idx];
                if (rs != abi.TKY_DONE_OK) {
                    f.saved_status = rs;
                    f.saved_val = rv;
                    f.hdr.state = 10;
                } else {
                    f.built_vtables.?[f.idx] = rv;
                    f.acquired_res.?[f.idx] = f.pending_res;
                    f.pending_res = abi.tkyUnit();
                    f.acquired_rel.?[f.idx] = rc.retain(e.release_fn);
                    layerProvideSetCap(f, e.cap_slot, rv);
                    env = rc.tky_shared_env_ptr(f.hdr.owned_env);
                    f.idx += 1;
                    f.acquired = f.idx;
                    f.hdr.state = 1;
                }
            },
            6 => {
                if (tky_coro_from_closure(f.body_thunk, 1, &unit_arg)) |child| {
                    return tky_coro_push_frame(ctx, child, 7, &f.hdr);
                }
                var body_out: abi.TkyOutcome = .{};
                rs = rc.tky_closure_call(ctx, rc.tky_shared_env_ptr(f.hdr.owned_env), f.body_thunk, 1, &unit_arg, &body_out);
                rv = body_out.value;
                f.hdr.state = 7;
            },
            7 => {
                f.saved_status = rs;
                f.saved_val = rv;
                f.unwind_idx = f.acquired;
                f.hdr.state = 8;
            },
            8 => {
                if (f.unwind_idx == 0) {
                    out_st.?.* = f.saved_status;
                    out_val.?.value = f.saved_val;
                    f.saved_val = abi.tkyUnit();
                    return abi.TKY_CORO_READY;
                }
                const l: *const abi.TkyLayer = @ptrCast(@alignCast(f.layer.payload.obj.?));
                const k = f.unwind_idx - 1;
                const slot = l.entriesConstPtr()[k].cap_slot;
                layerProvideSetCap(f, slot, f.prev_caps.?[k]);
                if (f.acquired_rel.?[k].tag != abi.TKY_TAG_UNIT) {
                    if (!f.masked) {
                        const mf: *WasmFiber = @ptrCast(@alignCast(ctx.fiber.?));
                        wasmFiberRetain(mf);
                        mf.cancel_mask_depth += 1;
                        ctx.cancel_mask_depth = mf.cancel_mask_depth;
                        ctx.cancelled = 0;
                        f.masked = true;
                        f.mask_fib = mf;
                    }
                    const res_arg = [_]abi.TkyVal{f.acquired_res.?[k]};
                    if (tky_coro_from_closure(f.acquired_rel.?[k], 1, &res_arg)) |child| {
                        return tky_coro_push_frame(ctx, child, 9, &f.hdr);
                    }
                    var rel_out: abi.TkyOutcome = .{};
                    _ = rc.tky_closure_call(ctx, rc.tky_shared_env_ptr(f.hdr.owned_env), f.acquired_rel.?[k], 1, &res_arg, &rel_out);
                    rv = rel_out.value;
                    f.hdr.state = 9;
                } else {
                    f.unwind_idx = k;
                }
            },
            9 => {
                rc.release(rv);
                if (f.masked) {
                    if (f.mask_fib) |mf| {
                        if (mf.cancel_mask_depth > 0) mf.cancel_mask_depth -= 1;
                        ctx.cancel_mask_depth = mf.cancel_mask_depth;
                        ctx.cancelled = if (mf.cancel_mask_depth > 0) 0 else mf.cancelled;
                        wasmFiberUnref(mf);
                        f.mask_fib = null;
                    }
                    f.masked = false;
                }
                f.unwind_idx -= 1;
                f.hdr.state = 8;
            },
            10 => {
                const l: *const abi.TkyLayer = @ptrCast(@alignCast(f.layer.payload.obj.?));
                const e = &l.entriesConstPtr()[f.idx];
                if (!f.masked) {
                    const mf: *WasmFiber = @ptrCast(@alignCast(ctx.fiber.?));
                    wasmFiberRetain(mf);
                    mf.cancel_mask_depth += 1;
                    ctx.cancel_mask_depth = mf.cancel_mask_depth;
                    ctx.cancelled = 0;
                    f.masked = true;
                    f.mask_fib = mf;
                }
                const res_arg = [_]abi.TkyVal{f.pending_res};
                if (tky_coro_from_closure(e.release_fn, 1, &res_arg)) |child| {
                    return tky_coro_push_frame(ctx, child, 11, &f.hdr);
                }
                var rel_out: abi.TkyOutcome = .{};
                _ = rc.tky_closure_call(ctx, rc.tky_shared_env_ptr(f.hdr.owned_env), e.release_fn, 1, &res_arg, &rel_out);
                rv = rel_out.value;
                f.hdr.state = 11;
            },
            11 => {
                rc.release(rv);
                if (f.masked) {
                    if (f.mask_fib) |mf| {
                        if (mf.cancel_mask_depth > 0) mf.cancel_mask_depth -= 1;
                        ctx.cancel_mask_depth = mf.cancel_mask_depth;
                        ctx.cancelled = if (mf.cancel_mask_depth > 0) 0 else mf.cancelled;
                        wasmFiberUnref(mf);
                        f.mask_fib = null;
                    }
                    f.masked = false;
                }
                rc.release(f.pending_res);
                f.pending_res = abi.tkyUnit();
                f.unwind_idx = f.acquired;
                f.hdr.state = 8;
            },
            else => lc.wAbort(),
        }
    }
}

pub export fn tky_coro_new_layer_provide(env: ?*const abi.TkyEnv, layer: abi.TkyVal, body_thunk: abi.TkyVal) callconv(.c) *abi.TkyCoroFrame {
    const f = allocCoroFrame(TkyLayerProvideFrame, layerProvideResume, layerProvideDrop);
    f.hdr.owned_env = rc.sharedEnvFromRaw(env);
    f.layer = rc.retain(layer);
    f.body_thunk = rc.retain(body_thunk);
    return &f.hdr;
}

const TkySemWithPermitsFrame = extern struct {
    hdr: abi.TkyCoroFrame = undefined,
    sem: abi.TkyVal = .{},
    permits: i64 = 0,
    thunk: abi.TkyVal = .{},
    held: bool = false,
};

fn semWithPermitsDrop(raw: ?*abi.TkyCoroFrame) callconv(.c) void {
    const f: *TkySemWithPermitsFrame = @ptrCast(@alignCast(raw.?));
    if (f.held) {
        if (abi.tkyValAsObj(f.sem, abi.TKY_OBJ_SEMAPHORE)) |o| {
            const s: *TkySemaphore = @ptrCast(@alignCast(o));
            s.permits = s.permits +| f.permits;
            waitWakeAll(&s.wait_head);
        }
        f.held = false;
    }
    rc.release(f.sem);
    rc.release(f.thunk);
    rc.tky_shared_env_unref(f.hdr.owned_env);
    rc.tky_coro_free(@ptrCast(f), @sizeOf(TkySemWithPermitsFrame));
}

fn semWithPermitsResume(ctx_o: ?*abi.TkyFiberCtx, env: ?*const abi.TkyEnv, raw: ?*abi.TkyCoroFrame, r_st: c_int, r_val: abi.TkyVal, out_st: ?*c_int, out_val: ?*abi.TkyOutcome) callconv(.c) c_int {
    const ctx = ctx_o.?;
    const f: *TkySemWithPermitsFrame = @ptrCast(@alignCast(raw.?));
    const s_opt: ?*TkySemaphore = if (abi.tkyValAsObj(f.sem, abi.TKY_OBJ_SEMAPHORE)) |o| @ptrCast(@alignCast(o)) else null;
    const unit_arg = [_]abi.TkyVal{abi.tkyUnit()};
    if (f.hdr.state == 0) {
        rc.release(r_val);
        if (f.permits > 0) {
            if (s_opt) |s| {
                if (s.permits < f.permits) {
                    if (abi.isCancelled(ctx) or checkParkStall()) {
                        out_st.?.* = abi.TKY_DONE_CANCELLED;
                        out_val.?.* = .{ .value = abi.tkyUnit() };
                        return abi.TKY_CORO_READY;
                    }
                    const self: *WasmFiber = @ptrCast(@alignCast(ctx.fiber.?));
                    waitPark(self, &s.wait_head);
                    return abi.TKY_CORO_SUSPENDED;
                }
                s.permits -= f.permits;
                f.held = true;
            }
        }
        var st: c_int = abi.TKY_DONE_OK;
        var res: abi.TkyOutcome = .{};
        const p = pushThunkOrFallback(ctx, env, f.thunk, 1, &unit_arg, 1, &f.hdr, &st, &res);
        if (p != abi.TKY_CORO_READY) return p;
        if (f.held) {
            if (s_opt) |s| {
                s.permits = s.permits +| f.permits;
                waitWakeAll(&s.wait_head);
            }
            f.held = false;
        }
        out_st.?.* = st;
        out_val.?.* = res;
        return abi.TKY_CORO_READY;
    }
    if (f.held) {
        if (s_opt) |s| {
            s.permits = s.permits +| f.permits;
            waitWakeAll(&s.wait_head);
        }
        f.held = false;
    }
    out_st.?.* = r_st;
    out_val.?.* = .{ .value = r_val };
    return abi.TKY_CORO_READY;
}

pub export fn tky_coro_new_sem_with_permits(env: ?*const abi.TkyEnv, sem: abi.TkyVal, permits: i64, thunk: abi.TkyVal) callconv(.c) *abi.TkyCoroFrame {
    const f = allocCoroFrame(TkySemWithPermitsFrame, semWithPermitsResume, semWithPermitsDrop);
    f.hdr.owned_env = rc.sharedEnvFromRaw(env);
    f.sem = rc.retain(sem);
    f.permits = permits;
    f.thunk = rc.retain(thunk);
    return &f.hdr;
}
