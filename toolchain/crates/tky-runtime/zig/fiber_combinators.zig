const std = @import("std");
const abi = @import("abi.zig");
const rc = @import("rc.zig");
const collections = @import("collections.zig");
const fiber_module = @import("fiber.zig");
const mutexInit = fiber_module.mutexInit;
const mutexLock = fiber_module.mutexLock;
const mutexUnlock = fiber_module.mutexUnlock;
const TkyZipGroup = fiber_module.TkyZipGroup;
const TkyFiber = fiber_module.TkyFiber;
const joinLock = fiber_module.joinLock;
const zipGroupUnref = fiber_module.zipGroupUnref;
const fiberUnref = fiber_module.fiberUnref;
const schedEnqueueBatch = fiber_module.schedEnqueueBatch;
const fiberCancel = fiber_module.fiberCancel;
const appendBatch = fiber_module.appendBatch;
const fiber_driver = @import("fiber_driver.zig");
const fiberCreateFromThunk = fiber_driver.fiberCreateFromThunk;
const fiberEnvHint = fiber_driver.fiberEnvHint;
const allocCoroFrame = fiber_driver.allocCoroFrame;
const tky_coro_from_closure = fiber_driver.tky_coro_from_closure;
const tky_coro_push_frame = fiber_driver.tky_coro_push_frame;
const tky_coro_replace_frame = fiber_driver.tky_coro_replace_frame;
const tky_coro_park_yield = fiber_driver.tky_coro_park_yield;
const tky_coro_park_sleep_ms = fiber_driver.tky_coro_park_sleep_ms;
const tky_rt_safepoint = fiber_driver.tky_rt_safepoint;
const tky_clock_sleep_ms = fiber_driver.tky_clock_sleep_ms;
const fiberJoinChildrenStructured = fiber_driver.fiberJoinChildrenStructured;

// ============================================================================
// Built-in Stackless Combinators (Zip, All, Race, Timeout, Retry, Sem, Scope, Layer)
// ============================================================================

fn zipFinish(left: *TkyFiber, right: *TkyFiber, out_status: *c_int, out_val: *abi.TkyOutcome) void {
    const ls = left.status;
    const rs = right.status;
    const lv = left.outcome.value;
    const rv = right.outcome.value;
    left.outcome.value = abi.tkyUnit();
    right.outcome.value = abi.tkyUnit();
    fiberUnref(left);
    fiberUnref(right);

    if (ls == abi.TKY_DONE_OK and rs == abi.TKY_DONE_OK) {
        const pair = [_]abi.TkyVal{ lv, rv };
        out_val.value = rc.tky_box_new(abi.TKY_OBJ_TUPLE, 0, 2, &pair);
        rc.release(lv);
        rc.release(rv);
        out_status.* = abi.TKY_DONE_OK;
        return;
    }
    if (ls == abi.TKY_DONE_ERR) {
        rc.release(rv);
        out_val.value = lv;
        out_status.* = abi.TKY_DONE_ERR;
        return;
    }
    if (rs == abi.TKY_DONE_ERR) {
        rc.release(lv);
        out_val.value = rv;
        out_status.* = abi.TKY_DONE_ERR;
        return;
    }
    rc.release(lv);
    rc.release(rv);
    out_val.value = abi.tkyUnit();
    out_status.* = abi.TKY_DONE_CANCELLED;
}

fn spawnPairGroup(
    self: *TkyFiber,
    env: ?*const abi.TkyEnv,
    left_thunk: abi.TkyVal,
    right_thunk: abi.TkyVal,
    is_race: bool,
    group_refs: u32,
) struct { left: *TkyFiber, right: *TkyFiber, group: *TkyZipGroup } {
    const hint = fiberEnvHint(self, env);
    const left = fiberCreateFromThunk(left_thunk, env, hint, &self.ctx);
    const right = fiberCreateFromThunk(right_thunk, env, hint, &self.ctx);
    const group: *TkyZipGroup = @ptrCast(@alignCast(rc.xcalloc(1, @sizeOf(TkyZipGroup), "spawnPairGroup").?));
    group.* = .{};
    mutexInit(&group.mu);
    @atomicStore(u32, &group.refs, group_refs, .monotonic);
    group.count = 2;
    group.is_race = is_race;
    group.winner = if (is_race) -1 else 0;
    const fibers: [*]?*TkyFiber = @ptrCast(@alignCast(rc.xcalloc(2, @sizeOf(?*TkyFiber), "spawnPairGroup").?));
    fibers[0] = left;
    fibers[1] = right;
    group.fibers = fibers;
    left.zip_group = group;
    right.zip_group = group;
    left.next = right;
    right.next = null;
    schedEnqueueBatch(left, right, 2);
    return .{ .left = left, .right = right, .group = group };
}

pub fn fiberFinished(target: *const TkyFiber) bool {
    return @atomicLoad(bool, &target.finished, .acquire);
}

const TkyFiberZipFrame = struct {
    hdr: abi.TkyCoroFrame,
    left_thunk: abi.TkyVal = .{},
    right_thunk: abi.TkyVal = .{},
    left: ?*TkyFiber = null,
    right: ?*TkyFiber = null,
    children_cancelled: bool = false,
};

fn fiberZipResume(
    ctx: ?*abi.TkyFiberCtx,
    env: ?*const abi.TkyEnv,
    raw_frame: ?*abi.TkyCoroFrame,
    _: c_int,
    _: abi.TkyVal,
    out_status: ?*c_int,
    out_val: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    const f: *TkyFiberZipFrame = @ptrCast(@alignCast(raw_frame.?));
    const self: *TkyFiber = @ptrCast(@alignCast(ctx.?.fiber.?));
    if (f.hdr.state == 0) {
        const spawned = spawnPairGroup(self, env, f.left_thunk, f.right_thunk, false, 2);
        rc.release(f.left_thunk);
        rc.release(f.right_thunk);
        f.left_thunk = abi.tkyUnit();
        f.right_thunk = abi.tkyUnit();
        f.left = spawned.left;
        f.right = spawned.right;
        f.hdr.state = 1;
    }
    if (f.hdr.state == 1) {
        const left = f.left.?;
        if (!fiberFinished(left)) {
            if (!f.children_cancelled and abi.isCancelled(ctx.?)) {
                f.children_cancelled = true;
                fiberCancel(left);
                fiberCancel(f.right);
            }
            self.park_arg = .{ .join_target = left };
            self.park_kind = if (f.children_cancelled) .join_uninterruptible else .join;
            return abi.TKY_CORO_SUSPENDED;
        }
        f.hdr.state = 2;
    }
    const right = f.right.?;
    if (!fiberFinished(right)) {
        if (!f.children_cancelled and abi.isCancelled(ctx.?)) {
            f.children_cancelled = true;
            fiberCancel(f.left);
            fiberCancel(right);
        }
        self.park_arg = .{ .join_target = right };
        self.park_kind = if (f.children_cancelled) .join_uninterruptible else .join;
        return abi.TKY_CORO_SUSPENDED;
    }
    const left = f.left.?;
    f.left = null;
    f.right = null;
    zipFinish(left, right, out_status.?, out_val.?);
    return abi.TKY_CORO_READY;
}

fn fiberZipDrop(raw_frame: ?*abi.TkyCoroFrame) callconv(.c) void {
    const f: *TkyFiberZipFrame = @ptrCast(@alignCast(raw_frame.?));
    rc.release(f.left_thunk);
    rc.release(f.right_thunk);
    fiberUnref(f.left);
    fiberUnref(f.right);
    rc.tky_shared_env_unref(f.hdr.owned_env);
    rc.tky_coro_free(@ptrCast(f), @sizeOf(TkyFiberZipFrame));
}

pub export fn tky_coro_new_fiber_zip(
    env: ?*const abi.TkyEnv,
    left_thunk: abi.TkyVal,
    right_thunk: abi.TkyVal,
) callconv(.c) *abi.TkyCoroFrame {
    const frame = allocCoroFrame(TkyFiberZipFrame, fiberZipResume, fiberZipDrop);
    frame.hdr.owned_env = rc.sharedEnvFromRaw(env);
    frame.left_thunk = rc.retain(left_thunk);
    frame.right_thunk = rc.retain(right_thunk);
    return &frame.hdr;
}

pub export fn tky_fiber_zip(
    ctx: *abi.TkyFiberCtx,
    env: ?*const abi.TkyEnv,
    left_thunk: abi.TkyVal,
    right_thunk: abi.TkyVal,
    out: *abi.TkyOutcome,
) callconv(.c) c_int {
    const self: *TkyFiber = @ptrCast(@alignCast(ctx.fiber.?));
    const spawned = spawnPairGroup(self, env, left_thunk, right_thunk, false, 2);
    const pair_children = [_]*TkyFiber{ spawned.left, spawned.right };
    fiberJoinChildrenStructured(ctx, &pair_children);
    var st: c_int = abi.TKY_DONE_OK;
    zipFinish(spawned.left, spawned.right, &st, out);
    return st;
}

const TkyFiberAllFrame = struct {
    hdr: abi.TkyCoroFrame,
    thunk_list: abi.TkyVal = .{},
    n: u32 = 0,
    idx: u32 = 0,
    children: ?[*]*TkyFiber = null,
    children_cancelled: bool = false,
};

fn fiberAllDrop(raw_frame: ?*abi.TkyCoroFrame) callconv(.c) void {
    const f: *TkyFiberAllFrame = @ptrCast(@alignCast(raw_frame.?));
    rc.release(f.thunk_list);
    if (f.children) |children| {
        for (0..f.n) |i| fiberUnref(children[i]);
        std.c.free(@ptrCast(children));
    }
    rc.tky_shared_env_unref(f.hdr.owned_env);
    rc.tky_coro_free(@ptrCast(f), @sizeOf(TkyFiberAllFrame));
}

fn collectAllResultsArray(children: [*]*TkyFiber, n: usize, out_status: *c_int, out_val: *abi.TkyOutcome) void {
    var final_status: c_int = abi.TKY_DONE_OK;
    var err_val = abi.tkyUnit();
    const out_vec = collections.arrAlloc(abi.TKY_OBJ_ARRAY, n);
    const dst = out_vec.data.?;
    for (0..n) |i| dst[i] = abi.tkyUnit();
    out_vec.len = n;

    for (0..n) |i| {
        const cs = children[i].status;
        if (cs == abi.TKY_DONE_ERR and final_status != abi.TKY_DONE_ERR) {
            rc.release(err_val);
            final_status = abi.TKY_DONE_ERR;
            err_val = children[i].outcome.value;
            children[i].outcome.value = abi.tkyUnit();
        } else if (final_status == abi.TKY_DONE_OK and cs != abi.TKY_DONE_OK) {
            final_status = cs;
            err_val = children[i].outcome.value;
            children[i].outcome.value = abi.tkyUnit();
        } else if (cs == abi.TKY_DONE_OK) {
            dst[i] = children[i].outcome.value;
            children[i].outcome.value = abi.tkyUnit();
        } else {
            rc.release(children[i].outcome.value);
            children[i].outcome.value = abi.tkyUnit();
        }
        fiberUnref(children[i]);
    }
    std.c.free(@ptrCast(children));

    if (final_status == abi.TKY_DONE_OK) {
        out_val.value = abi.tkyObj(&out_vec.hdr);
        out_status.* = abi.TKY_DONE_OK;
        return;
    }
    rc.releaseObj(&out_vec.hdr);
    out_val.value = err_val;
    out_status.* = final_status;
}

fn spawnAllGroupArray(self: *TkyFiber, env: ?*const abi.TkyEnv, thunk_arr: abi.TkyVal, n: u32) [*]*TkyFiber {
    const n_usize: usize = @intCast(n);
    const hint = fiberEnvHint(self, env);
    const group: *TkyZipGroup = @ptrCast(@alignCast(rc.xcalloc(1, @sizeOf(TkyZipGroup), "tky_fiber_all_array").?));
    group.* = .{};
    mutexInit(&group.mu);
    @atomicStore(u32, &group.refs, n, .monotonic);
    group.count = n;
    const g_fibers: [*]?*TkyFiber = @ptrCast(@alignCast(rc.xcalloc(n_usize, @sizeOf(?*TkyFiber), "tky_fiber_all_array").?));
    group.fibers = g_fibers;

    const children: [*]*TkyFiber = @ptrCast(@alignCast(rc.xcalloc(n_usize, @sizeOf(*TkyFiber), "tky_fiber_all_array").?));
    const vec_opt = collections.vecAs(thunk_arr, abi.TKY_OBJ_ARRAY);
    const is_val = if (vec_opt) |vec| vec.hdr.tag == abi.TKY_ARRAY_LAYOUT_VAL and vec.data != null else false;
    var batch_head: ?*TkyFiber = null;
    var batch_tail: ?*TkyFiber = null;
    var batch_count: u32 = 0;
    for (0..n_usize) |i| {
        const thunk = if (is_val) vec_opt.?.data.?[i] else collections.tky_array_get(thunk_arr, @intCast(i));
        const child = fiberCreateFromThunk(thunk, env, hint, &self.ctx);
        child.zip_group = group;
        children[i] = child;
        g_fibers[i] = child;
        if (!is_val) rc.release(thunk);
        appendBatch(&batch_head, &batch_tail, &batch_count, child);
    }
    schedEnqueueBatch(batch_head.?, batch_tail.?, batch_count);
    return children;
}

fn fiberAllArrayResume(
    ctx: ?*abi.TkyFiberCtx,
    env: ?*const abi.TkyEnv,
    raw_frame: ?*abi.TkyCoroFrame,
    _: c_int,
    _: abi.TkyVal,
    out_status: ?*c_int,
    out_val: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    const f: *TkyFiberAllFrame = @ptrCast(@alignCast(raw_frame.?));
    const self: *TkyFiber = @ptrCast(@alignCast(ctx.?.fiber.?));
    if (f.hdr.state == 0) {
        const n_i64 = collections.tky_array_len(f.thunk_list);
        const n: u32 = if (n_i64 > 0) @intCast(n_i64) else 0;
        if (n == 0) {
            out_val.?.value = collections.tky_array_empty();
            out_status.?.* = abi.TKY_DONE_OK;
            return abi.TKY_CORO_READY;
        }
        f.n = n;
        f.idx = 0;
        f.children = spawnAllGroupArray(self, env, f.thunk_list, n);
        rc.release(f.thunk_list);
        f.thunk_list = abi.tkyUnit();
        f.hdr.state = 1;
    }
    const children = f.children.?;
    while (f.idx < f.n) {
        const child = children[f.idx];
        if (!fiberFinished(child)) {
            if (!f.children_cancelled and abi.isCancelled(ctx.?)) {
                f.children_cancelled = true;
                for (0..f.n) |k| fiberCancel(children[k]);
            }
            self.park_arg = .{ .join_target = child };
            self.park_kind = if (f.children_cancelled) .join_uninterruptible else .join;
            return abi.TKY_CORO_SUSPENDED;
        }
        f.idx += 1;
    }
    f.children = null;
    collectAllResultsArray(children, @intCast(f.n), out_status.?, out_val.?);
    return abi.TKY_CORO_READY;
}

pub export fn tky_coro_new_fiber_all_array(
    env: ?*const abi.TkyEnv,
    thunk_arr: abi.TkyVal,
) callconv(.c) *abi.TkyCoroFrame {
    const frame = allocCoroFrame(TkyFiberAllFrame, fiberAllArrayResume, fiberAllDrop);
    frame.hdr.owned_env = rc.sharedEnvFromRaw(env);
    frame.thunk_list = rc.retain(thunk_arr);
    return &frame.hdr;
}

pub export fn tky_fiber_all_array(
    ctx: *abi.TkyFiberCtx,
    env: ?*const abi.TkyEnv,
    thunk_arr: abi.TkyVal,
    out: *abi.TkyOutcome,
) callconv(.c) c_int {
    const n_i64 = collections.tky_array_len(thunk_arr);
    const n: u32 = if (n_i64 > 0) @intCast(n_i64) else 0;
    if (n == 0) {
        out.value = collections.tky_array_empty();
        return abi.TKY_DONE_OK;
    }
    const self: *TkyFiber = @ptrCast(@alignCast(ctx.fiber.?));
    const children = spawnAllGroupArray(self, env, thunk_arr, n);
    fiberJoinChildrenStructured(ctx, children[0..n]);
    var final_status: c_int = abi.TKY_DONE_OK;
    collectAllResultsArray(children, @intCast(n), &final_status, out);
    return final_status;
}

// ============================================================================
// Structured Scope Finalizers (stackless + legacy stackful entry points)
// ============================================================================

const TkyScopeAcqRelFrame = struct {
    hdr: abi.TkyCoroFrame,
    acq_thunk: abi.TkyVal = .{},
    rel_fn: abi.TkyVal = .{},
    use_fn: abi.TkyVal = .{},
    resource: abi.TkyVal = .{},
    saved_val: abi.TkyVal = .{},
    mask_ctx: ?*abi.TkyFiberCtx = null,
    saved_status: c_int = abi.TKY_DONE_OK,
    has_resource: bool = false,
    masked: bool = false,
};

fn scopeAcqRelResume(
    ctx_opt: ?*abi.TkyFiberCtx,
    env: ?*const abi.TkyEnv,
    raw_frame: ?*abi.TkyCoroFrame,
    resume_status_in: c_int,
    resume_val_in: abi.TkyVal,
    out_status: ?*c_int,
    out_val: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    const ctx = ctx_opt.?;
    const f: *TkyScopeAcqRelFrame = @ptrCast(@alignCast(raw_frame.?));
    var rs = resume_status_in;
    var rv = resume_val_in;
    const unit_arg = [_]abi.TkyVal{abi.tkyUnit()};

    while (true) {
        switch (f.hdr.state) {
            0 => {
                if (tky_coro_from_closure(f.acq_thunk, 1, &unit_arg)) |child| {
                    return tky_coro_push_frame(ctx, child, 1, &f.hdr);
                }
                var acq_out: abi.TkyOutcome = .{};
                rs = rc.tky_closure_call(ctx, env, f.acq_thunk, 1, &unit_arg, &acq_out);
                rv = acq_out.value;
                f.hdr.state = 1;
            },
            1 => {
                rc.release(f.acq_thunk);
                f.acq_thunk = abi.tkyUnit();
                if (rs != abi.TKY_DONE_OK) {
                    out_status.?.* = rs;
                    out_val.?.value = rv;
                    return abi.TKY_CORO_READY;
                }
                f.resource = rv;
                f.has_resource = true;
                f.hdr.state = 2;
            },
            2 => {
                const res_arg = [_]abi.TkyVal{f.resource};
                if (tky_coro_from_closure(f.use_fn, 1, &res_arg)) |child| {
                    return tky_coro_push_frame(ctx, child, 3, &f.hdr);
                }
                var use_out: abi.TkyOutcome = .{};
                rs = rc.tky_closure_call(ctx, env, f.use_fn, 1, &res_arg, &use_out);
                rv = use_out.value;
                f.hdr.state = 3;
            },
            3 => {
                f.saved_status = rs;
                f.saved_val = rv;
                f.hdr.state = 4;
            },
            4 => {
                if (!f.masked) {
                    _ = @atomicRmw(u32, &ctx.cancel_mask_depth, .Add, 1, .acq_rel);
                    f.masked = true;
                    f.mask_ctx = ctx;
                }
                const res_arg = [_]abi.TkyVal{f.resource};
                if (tky_coro_from_closure(f.rel_fn, 1, &res_arg)) |child| {
                    return tky_coro_push_frame(ctx, child, 5, &f.hdr);
                }
                var rel_out: abi.TkyOutcome = .{};
                _ = rc.tky_closure_call(ctx, env, f.rel_fn, 1, &res_arg, &rel_out);
                rs = abi.TKY_DONE_OK;
                rv = rel_out.value;
                f.hdr.state = 5;
            },
            5 => {
                rc.release(rv);
                if (f.masked) {
                    _ = @atomicRmw(u32, &ctx.cancel_mask_depth, .Sub, 1, .acq_rel);
                    f.masked = false;
                    f.mask_ctx = null;
                }
                if (f.has_resource) {
                    rc.release(f.resource);
                    f.resource = abi.tkyUnit();
                    f.has_resource = false;
                }
                out_status.?.* = f.saved_status;
                out_val.?.value = f.saved_val;
                f.saved_val = abi.tkyUnit();
                return abi.TKY_CORO_READY;
            },
            else => std.c.abort(),
        }
    }
}

fn scopeAcqRelDrop(raw_frame: ?*abi.TkyCoroFrame) callconv(.c) void {
    const f: *TkyScopeAcqRelFrame = @ptrCast(@alignCast(raw_frame.?));
    if (f.masked) {
        if (f.mask_ctx) |mc| {
            _ = @atomicRmw(u32, &mc.cancel_mask_depth, .Sub, 1, .acq_rel);
        }
        f.masked = false;
    }
    rc.release(f.acq_thunk);
    rc.release(f.rel_fn);
    rc.release(f.use_fn);
    rc.release(f.resource);
    rc.release(f.saved_val);
    rc.tky_shared_env_unref(f.hdr.owned_env);
    rc.tky_coro_free(@ptrCast(f), @sizeOf(TkyScopeAcqRelFrame));
}

pub export fn tky_coro_new_scope_acquire_release(
    env: ?*const abi.TkyEnv,
    acq_thunk: abi.TkyVal,
    rel_fn: abi.TkyVal,
    use_fn: abi.TkyVal,
) callconv(.c) *abi.TkyCoroFrame {
    const frame = allocCoroFrame(TkyScopeAcqRelFrame, scopeAcqRelResume, scopeAcqRelDrop);
    frame.hdr.owned_env = rc.sharedEnvFromRaw(env);
    frame.acq_thunk = rc.retain(acq_thunk);
    frame.rel_fn = rc.retain(rel_fn);
    frame.use_fn = rc.retain(use_fn);
    return &frame.hdr;
}

pub export fn tky_scope_acquire_release(
    ctx: *abi.TkyFiberCtx,
    env: ?*const abi.TkyEnv,
    acquire_thunk: abi.TkyVal,
    release_fn: abi.TkyVal,
    use_fn: abi.TkyVal,
    out: *abi.TkyOutcome,
) callconv(.c) c_int {
    const unit_arg = [_]abi.TkyVal{abi.tkyUnit()};
    var acq_out: abi.TkyOutcome = .{};
    const st = rc.tky_closure_call(ctx, env, acquire_thunk, 1, &unit_arg, &acq_out);
    if (st != abi.TKY_DONE_OK) {
        out.* = acq_out;
        return st;
    }
    const resource = [_]abi.TkyVal{acq_out.value};
    var use_out: abi.TkyOutcome = .{};
    const use_st = rc.tky_closure_call(ctx, env, use_fn, 1, &resource, &use_out);

    _ = @atomicRmw(u32, &ctx.cancel_mask_depth, .Add, 1, .acq_rel);
    var rel_out: abi.TkyOutcome = .{};
    _ = rc.tky_closure_call(ctx, env, release_fn, 1, &resource, &rel_out);
    rc.release(rel_out.value);
    _ = @atomicRmw(u32, &ctx.cancel_mask_depth, .Sub, 1, .acq_rel);

    rc.release(resource[0]);
    out.* = use_out;
    return use_st;
}

const TkyScopeHookFrame = struct {
    hdr: abi.TkyCoroFrame,
    body_thunk: abi.TkyVal = .{},
    hook_thunk: abi.TkyVal = .{},
    saved_val: abi.TkyVal = .{},
    mask_ctx: ?*abi.TkyFiberCtx = null,
    saved_status: c_int = abi.TKY_DONE_OK,
    only_on_interrupt: bool = false,
    masked: bool = false,
};

fn scopeHookResume(
    ctx_opt: ?*abi.TkyFiberCtx,
    env: ?*const abi.TkyEnv,
    raw_frame: ?*abi.TkyCoroFrame,
    resume_status_in: c_int,
    resume_val_in: abi.TkyVal,
    out_status: ?*c_int,
    out_val: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    const ctx = ctx_opt.?;
    const f: *TkyScopeHookFrame = @ptrCast(@alignCast(raw_frame.?));
    var rs = resume_status_in;
    var rv = resume_val_in;
    const unit_arg = [_]abi.TkyVal{abi.tkyUnit()};

    while (true) {
        switch (f.hdr.state) {
            0 => {
                if (tky_coro_from_closure(f.body_thunk, 1, &unit_arg)) |child| {
                    return tky_coro_push_frame(ctx, child, 1, &f.hdr);
                }
                var body_out: abi.TkyOutcome = .{};
                rs = rc.tky_closure_call(ctx, env, f.body_thunk, 1, &unit_arg, &body_out);
                rv = body_out.value;
                f.hdr.state = 1;
            },
            1 => {
                if (f.only_on_interrupt and rs != abi.TKY_DONE_CANCELLED) {
                    out_status.?.* = rs;
                    out_val.?.value = rv;
                    return abi.TKY_CORO_READY;
                }
                f.saved_status = rs;
                f.saved_val = rv;
                f.hdr.state = 2;
            },
            2 => {
                if (!f.masked) {
                    _ = @atomicRmw(u32, &ctx.cancel_mask_depth, .Add, 1, .acq_rel);
                    f.masked = true;
                    f.mask_ctx = ctx;
                }
                if (tky_coro_from_closure(f.hook_thunk, 1, &unit_arg)) |child| {
                    return tky_coro_push_frame(ctx, child, 3, &f.hdr);
                }
                var hook_out: abi.TkyOutcome = .{};
                _ = rc.tky_closure_call(ctx, env, f.hook_thunk, 1, &unit_arg, &hook_out);
                rv = hook_out.value;
                f.hdr.state = 3;
            },
            3 => {
                rc.release(rv);
                if (f.masked) {
                    _ = @atomicRmw(u32, &ctx.cancel_mask_depth, .Sub, 1, .acq_rel);
                    f.masked = false;
                    f.mask_ctx = null;
                }
                out_status.?.* = f.saved_status;
                out_val.?.value = f.saved_val;
                f.saved_val = abi.tkyUnit();
                return abi.TKY_CORO_READY;
            },
            else => std.c.abort(),
        }
    }
}

fn scopeHookDrop(raw_frame: ?*abi.TkyCoroFrame) callconv(.c) void {
    const f: *TkyScopeHookFrame = @ptrCast(@alignCast(raw_frame.?));
    if (f.masked) {
        if (f.mask_ctx) |mc| {
            _ = @atomicRmw(u32, &mc.cancel_mask_depth, .Sub, 1, .acq_rel);
        }
        f.masked = false;
    }
    rc.release(f.body_thunk);
    rc.release(f.hook_thunk);
    rc.release(f.saved_val);
    rc.tky_shared_env_unref(f.hdr.owned_env);
    rc.tky_coro_free(@ptrCast(f), @sizeOf(TkyScopeHookFrame));
}

pub export fn tky_coro_new_scope_ensuring(
    env: ?*const abi.TkyEnv,
    body_thunk: abi.TkyVal,
    fin_thunk: abi.TkyVal,
) callconv(.c) *abi.TkyCoroFrame {
    const frame = allocCoroFrame(TkyScopeHookFrame, scopeHookResume, scopeHookDrop);
    frame.hdr.owned_env = rc.sharedEnvFromRaw(env);
    frame.body_thunk = rc.retain(body_thunk);
    frame.hook_thunk = rc.retain(fin_thunk);
    frame.only_on_interrupt = false;
    return &frame.hdr;
}

pub export fn tky_coro_new_scope_on_interrupt(
    env: ?*const abi.TkyEnv,
    body_thunk: abi.TkyVal,
    int_thunk: abi.TkyVal,
) callconv(.c) *abi.TkyCoroFrame {
    const frame = allocCoroFrame(TkyScopeHookFrame, scopeHookResume, scopeHookDrop);
    frame.hdr.owned_env = rc.sharedEnvFromRaw(env);
    frame.body_thunk = rc.retain(body_thunk);
    frame.hook_thunk = rc.retain(int_thunk);
    frame.only_on_interrupt = true;
    return &frame.hdr;
}

pub export fn tky_scope_ensuring(
    ctx: *abi.TkyFiberCtx,
    env: ?*const abi.TkyEnv,
    body_thunk: abi.TkyVal,
    finalizer_thunk: abi.TkyVal,
    out: *abi.TkyOutcome,
) callconv(.c) c_int {
    const unit_arg = [_]abi.TkyVal{abi.tkyUnit()};
    var body_out: abi.TkyOutcome = .{};
    const body_st = rc.tky_closure_call(ctx, env, body_thunk, 1, &unit_arg, &body_out);

    _ = @atomicRmw(u32, &ctx.cancel_mask_depth, .Add, 1, .acq_rel);
    var fin_out: abi.TkyOutcome = .{};
    _ = rc.tky_closure_call(ctx, env, finalizer_thunk, 1, &unit_arg, &fin_out);
    rc.release(fin_out.value);
    _ = @atomicRmw(u32, &ctx.cancel_mask_depth, .Sub, 1, .acq_rel);

    out.* = body_out;
    return body_st;
}

pub export fn tky_scope_on_interrupt(
    ctx: *abi.TkyFiberCtx,
    env: ?*const abi.TkyEnv,
    body_thunk: abi.TkyVal,
    interrupt_thunk: abi.TkyVal,
    out: *abi.TkyOutcome,
) callconv(.c) c_int {
    const unit_arg = [_]abi.TkyVal{abi.tkyUnit()};
    var body_out: abi.TkyOutcome = .{};
    const body_st = rc.tky_closure_call(ctx, env, body_thunk, 1, &unit_arg, &body_out);

    if (body_st == abi.TKY_DONE_CANCELLED) {
        _ = @atomicRmw(u32, &ctx.cancel_mask_depth, .Add, 1, .acq_rel);
        var int_out: abi.TkyOutcome = .{};
        _ = rc.tky_closure_call(ctx, env, interrupt_thunk, 1, &unit_arg, &int_out);
        rc.release(int_out.value);
        _ = @atomicRmw(u32, &ctx.cancel_mask_depth, .Sub, 1, .acq_rel);
    }

    out.* = body_out;
    return body_st;
}

// ============================================================================
// Race & Timeout (stackless timer sleep child!)
// ============================================================================

const TkyTimerSleepFrame = struct {
    hdr: abi.TkyCoroFrame,
    ms: i64 = 0,
};

fn timerSleepResume(
    ctx: ?*abi.TkyFiberCtx,
    _: ?*const abi.TkyEnv,
    raw_frame: ?*abi.TkyCoroFrame,
    resume_status: c_int,
    _: abi.TkyVal,
    out_status: ?*c_int,
    out_val: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    const f: *TkyTimerSleepFrame = @ptrCast(@alignCast(raw_frame.?));
    if (f.hdr.state == 0) {
        return tky_coro_park_sleep_ms(ctx.?, f.ms, 1, &f.hdr, out_status.?, out_val.?);
    }
    out_status.?.* = resume_status;
    out_val.?.value = abi.tkyUnit();
    return abi.TKY_CORO_READY;
}

fn timerSleepDrop(raw_frame: ?*abi.TkyCoroFrame) callconv(.c) void {
    const f: *TkyTimerSleepFrame = @ptrCast(@alignCast(raw_frame.?));
    rc.tky_shared_env_unref(f.hdr.owned_env);
    rc.tky_coro_free(@ptrCast(f), @sizeOf(TkyTimerSleepFrame));
}

fn timeoutSleepCreate(
    captures: ?[*]const abi.TkyVal,
    _: u32,
    _: ?[*]const abi.TkyVal,
) callconv(.c) ?*abi.TkyCoroFrame {
    const frame = allocCoroFrame(TkyTimerSleepFrame, timerSleepResume, timerSleepDrop);
    frame.ms = captures.?[0].payload.i64_val;
    return &frame.hdr;
}

fn timeoutSleepTrampoline(
    ctx: ?*abi.TkyFiberCtx,
    _: ?*const abi.TkyEnv,
    captures: ?[*]const abi.TkyVal,
    _: u32,
    _: ?[*]const abi.TkyVal,
    out: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    const st = tky_clock_sleep_ms(ctx.?, captures.?[0].payload.i64_val);
    out.?.value = abi.tkyUnit();
    return st;
}

fn makeTimeoutError(ms: i64) abi.TkyVal {
    var msg_buf: [128]u8 = undefined;
    const msg_slice = std.fmt.bufPrint(&msg_buf, "operation timed out after {d}ms", .{ms}) catch "operation timed out";
    const msg_arr = [_]abi.TkyVal{rc.makeStr(msg_slice)};
    const err_val = rc.tky_box_new(abi.TKY_OBJ_ERROR, abi.BUILTIN_TIMEOUT_ERROR_TAG, 1, &msg_arr);
    rc.release(msg_arr[0]);
    return err_val;
}

const TkyFiberRaceFrame = struct {
    hdr: abi.TkyCoroFrame,
    left_thunk: abi.TkyVal = .{},
    right_thunk: abi.TkyVal = .{},
    left: ?*TkyFiber = null,
    right: ?*TkyFiber = null,
    group: ?*TkyZipGroup = null,
    timeout_ms: i64 = 0,
    is_timeout: bool = false,
    children_cancelled: bool = false,
};

fn fiberRaceResume(
    ctx: ?*abi.TkyFiberCtx,
    env: ?*const abi.TkyEnv,
    raw_frame: ?*abi.TkyCoroFrame,
    _: c_int,
    _: abi.TkyVal,
    out_status: ?*c_int,
    out_val: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    const f: *TkyFiberRaceFrame = @ptrCast(@alignCast(raw_frame.?));
    const self: *TkyFiber = @ptrCast(@alignCast(ctx.?.fiber.?));
    if (f.hdr.state == 0) {
        const spawned = spawnPairGroup(self, env, f.left_thunk, f.right_thunk, true, 3);
        rc.release(f.left_thunk);
        rc.release(f.right_thunk);
        f.left_thunk = abi.tkyUnit();
        f.right_thunk = abi.tkyUnit();
        f.left = spawned.left;
        f.right = spawned.right;
        f.group = spawned.group;
        f.hdr.state = 1;
    }
    if (f.hdr.state == 1) {
        const left = f.left.?;
        if (!fiberFinished(left)) {
            if (!f.children_cancelled and abi.isCancelled(ctx.?)) {
                f.children_cancelled = true;
                fiberCancel(left);
                fiberCancel(f.right);
            }
            self.park_arg = .{ .join_target = left };
            self.park_kind = if (f.children_cancelled) .join_uninterruptible else .join;
            return abi.TKY_CORO_SUSPENDED;
        }
        f.hdr.state = 2;
    }
    const right = f.right.?;
    if (!fiberFinished(right)) {
        if (!f.children_cancelled and abi.isCancelled(ctx.?)) {
            f.children_cancelled = true;
            fiberCancel(f.left);
            fiberCancel(right);
        }
        self.park_arg = .{ .join_target = right };
        self.park_kind = if (f.children_cancelled) .join_uninterruptible else .join;
        return abi.TKY_CORO_SUSPENDED;
    }
    const group = f.group.?;
    mutexLock(&group.mu);
    const winner = group.winner;
    mutexUnlock(&group.mu);
    f.group = null;
    zipGroupUnref(group);

    const left = f.left.?;
    f.left = null;
    f.right = null;
    const ls = left.status;
    const rs = right.status;
    const lv = left.outcome.value;
    const rv = right.outcome.value;
    left.outcome.value = abi.tkyUnit();
    right.outcome.value = abi.tkyUnit();
    fiberUnref(left);
    fiberUnref(right);

    if (f.is_timeout) {
        rc.release(rv);
        if (winner == 0) {
            out_val.?.value = lv;
            out_status.?.* = ls;
        } else if (f.children_cancelled and rs == abi.TKY_DONE_CANCELLED) {
            rc.release(lv);
            out_val.?.value = abi.tkyUnit();
            out_status.?.* = abi.TKY_DONE_CANCELLED;
        } else {
            rc.release(lv);
            out_val.?.value = makeTimeoutError(f.timeout_ms);
            out_status.?.* = abi.TKY_DONE_ERR;
        }
    } else if (winner == 1) {
        rc.release(lv);
        out_val.?.value = rv;
        out_status.?.* = rs;
    } else {
        rc.release(rv);
        out_val.?.value = lv;
        out_status.?.* = ls;
    }
    return abi.TKY_CORO_READY;
}

fn fiberRaceDrop(raw_frame: ?*abi.TkyCoroFrame) callconv(.c) void {
    const f: *TkyFiberRaceFrame = @ptrCast(@alignCast(raw_frame.?));
    rc.release(f.left_thunk);
    rc.release(f.right_thunk);
    fiberUnref(f.left);
    fiberUnref(f.right);
    zipGroupUnref(f.group);
    rc.tky_shared_env_unref(f.hdr.owned_env);
    rc.tky_coro_free(@ptrCast(f), @sizeOf(TkyFiberRaceFrame));
}

pub export fn tky_coro_new_fiber_race(
    env: ?*const abi.TkyEnv,
    left_thunk: abi.TkyVal,
    right_thunk: abi.TkyVal,
) callconv(.c) *abi.TkyCoroFrame {
    const frame = allocCoroFrame(TkyFiberRaceFrame, fiberRaceResume, fiberRaceDrop);
    frame.hdr.owned_env = rc.sharedEnvFromRaw(env);
    frame.left_thunk = rc.retain(left_thunk);
    frame.right_thunk = rc.retain(right_thunk);
    frame.is_timeout = false;
    return &frame.hdr;
}

pub export fn tky_coro_new_clock_timeout(
    env: ?*const abi.TkyEnv,
    ms: i64,
    thunk: abi.TkyVal,
) callconv(.c) *abi.TkyCoroFrame {
    const ms_val = [_]abi.TkyVal{abi.tkyInt(ms)};
    const timer_thunk = rc.tky_closure_new_coro(timeoutSleepTrampoline, timeoutSleepCreate, abi.TKY_CLOS_FLAG_NONE, 1, &ms_val);
    const frame = allocCoroFrame(TkyFiberRaceFrame, fiberRaceResume, fiberRaceDrop);
    frame.hdr.owned_env = rc.sharedEnvFromRaw(env);
    frame.left_thunk = rc.retain(thunk);
    frame.right_thunk = timer_thunk; // takes ownership of timer_thunk (+1)
    frame.timeout_ms = ms;
    frame.is_timeout = true;
    return &frame.hdr;
}

pub export fn tky_fiber_race(
    ctx: *abi.TkyFiberCtx,
    env: ?*const abi.TkyEnv,
    left_thunk: abi.TkyVal,
    right_thunk: abi.TkyVal,
    out: *abi.TkyOutcome,
) callconv(.c) c_int {
    const self: *TkyFiber = @ptrCast(@alignCast(ctx.fiber.?));
    const spawned = spawnPairGroup(self, env, left_thunk, right_thunk, true, 3);
    const pair_children = [_]*TkyFiber{ spawned.left, spawned.right };
    fiberJoinChildrenStructured(ctx, &pair_children);

    mutexLock(&spawned.group.mu);
    const winner = spawned.group.winner;
    mutexUnlock(&spawned.group.mu);
    zipGroupUnref(spawned.group);

    const ls = spawned.left.status;
    const rs = spawned.right.status;
    const lv = spawned.left.outcome.value;
    const rv = spawned.right.outcome.value;
    spawned.left.outcome.value = abi.tkyUnit();
    spawned.right.outcome.value = abi.tkyUnit();
    fiberUnref(spawned.left);
    fiberUnref(spawned.right);

    if (winner == 1) {
        rc.release(lv);
        out.value = rv;
        return rs;
    }
    rc.release(rv);
    out.value = lv;
    return ls;
}

pub export fn tky_clock_timeout(
    ctx: *abi.TkyFiberCtx,
    env: ?*const abi.TkyEnv,
    ms: i64,
    thunk: abi.TkyVal,
    out: *abi.TkyOutcome,
) callconv(.c) c_int {
    const ms_val = [_]abi.TkyVal{abi.tkyInt(ms)};
    const timer_thunk = rc.tky_closure_new_coro(timeoutSleepTrampoline, timeoutSleepCreate, abi.TKY_CLOS_FLAG_NONE, 1, &ms_val);
    const self: *TkyFiber = @ptrCast(@alignCast(ctx.fiber.?));
    const spawned = spawnPairGroup(self, env, thunk, timer_thunk, true, 3);
    rc.release(timer_thunk);

    const pair_children = [_]*TkyFiber{ spawned.left, spawned.right };
    fiberJoinChildrenStructured(ctx, &pair_children);

    mutexLock(&spawned.group.mu);
    const winner = spawned.group.winner;
    mutexUnlock(&spawned.group.mu);
    zipGroupUnref(spawned.group);

    const ws = spawned.left.status;
    const wv = spawned.left.outcome.value;
    const rs = spawned.right.status;
    spawned.left.outcome.value = abi.tkyUnit();
    rc.release(spawned.right.outcome.value);
    spawned.right.outcome.value = abi.tkyUnit();
    fiberUnref(spawned.left);
    fiberUnref(spawned.right);

    if (winner == 0) {
        out.value = wv;
        return ws;
    }
    if (abi.isCancelled(ctx) and rs == abi.TKY_DONE_CANCELLED) {
        rc.release(wv);
        out.value = abi.tkyUnit();
        return abi.TKY_DONE_CANCELLED;
    }
    rc.release(wv);
    out.value = makeTimeoutError(ms);
    return abi.TKY_DONE_ERR;
}

// ============================================================================
// Schedule & Retry
// ============================================================================

const TkySchedule = struct {
    hdr: abi.TkyObjHeader = .{},
    delay_kind: i64 = 0, // 0 = none, 1 = fixed, 2 = exponential
    max_retries: i64 = -1, // < 0 means unlimited
    base_ms: i64 = 0,
};

fn scheduleDelayMs(s: *const TkySchedule, attempt: i64) i64 {
    if (s.delay_kind == 1) return s.base_ms;
    if (s.delay_kind == 2) {
        const shift: u6 = if (attempt >= 0 and attempt < 30) @intCast(attempt) else 30;
        const max_i64: u64 = @intCast(std.math.maxInt(i64));
        if (s.base_ms <= 0) return 0;
        if (@as(u64, @intCast(s.base_ms)) > (max_i64 >> shift)) return std.math.maxInt(i64);
        return @intCast(@as(u64, @intCast(s.base_ms)) << shift);
    }
    return 0;
}

fn scheduleNew(delay_kind: i64, max_retries: i64, base_ms: i64) abi.TkyVal {
    const s: *TkySchedule = @ptrCast(@alignCast(rc.allocObj(
        @sizeOf(TkySchedule),
        abi.TKY_OBJ_SCHEDULE,
        0,
        null,
    )));
    s.delay_kind = delay_kind;
    s.max_retries = max_retries;
    s.base_ms = base_ms;
    return abi.tkyObj(&s.hdr);
}

pub export fn tky_schedule_recurs(n: i64) callconv(.c) abi.TkyVal {
    return scheduleNew(0, if (n < 0) 0 else n, 0);
}

pub export fn tky_schedule_spaced(ms: i64) callconv(.c) abi.TkyVal {
    return scheduleNew(1, -1, if (ms < 0) 0 else ms);
}

pub export fn tky_schedule_exponential(base_ms: i64) callconv(.c) abi.TkyVal {
    return scheduleNew(2, -1, if (base_ms < 0) 0 else base_ms);
}

pub export fn tky_schedule_max_retries(n: i64, sched: abi.TkyVal) callconv(.c) abi.TkyVal {
    const old: *const TkySchedule = @ptrCast(@alignCast(sched.payload.obj.?));
    var limit: i64 = if (n < 0) 0 else n;
    if (old.max_retries >= 0 and old.max_retries < limit) {
        limit = old.max_retries;
    }
    return scheduleNew(old.delay_kind, limit, old.base_ms);
}

const TkyScheduleRetryFrame = struct {
    hdr: abi.TkyCoroFrame,
    sched: abi.TkyVal = .{},
    thunk: abi.TkyVal = .{},
    attempt: i64 = 0,
};

fn scheduleRetryResume(
    ctx_opt: ?*abi.TkyFiberCtx,
    env: ?*const abi.TkyEnv,
    raw_frame: ?*abi.TkyCoroFrame,
    resume_status_in: c_int,
    resume_val_in: abi.TkyVal,
    out_status: ?*c_int,
    out_val: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    const ctx = ctx_opt.?;
    const f: *TkyScheduleRetryFrame = @ptrCast(@alignCast(raw_frame.?));
    const s: *const TkySchedule = @ptrCast(@alignCast(f.sched.payload.obj.?));
    const unit_arg = [_]abi.TkyVal{abi.tkyUnit()};
    var rs = resume_status_in;
    var rv = resume_val_in;

    while (true) {
        switch (f.hdr.state) {
            0 => {
                if (tky_coro_from_closure(f.thunk, 1, &unit_arg)) |child| {
                    return tky_coro_push_frame(ctx, child, 1, &f.hdr);
                }
                var res: abi.TkyOutcome = .{};
                rs = rc.tky_closure_call(ctx, env, f.thunk, 1, &unit_arg, &res);
                rv = res.value;
                f.hdr.state = 1;
            },
            1 => {
                if (rs == abi.TKY_DONE_OK or rs == abi.TKY_DONE_CANCELLED) {
                    out_status.?.* = rs;
                    out_val.?.value = rv;
                    return abi.TKY_CORO_READY;
                }
                if (s.max_retries >= 0 and f.attempt >= s.max_retries) {
                    out_status.?.* = abi.TKY_DONE_ERR;
                    out_val.?.value = rv;
                    return abi.TKY_CORO_READY;
                }
                rc.release(rv);
                const delay_ms = scheduleDelayMs(s, f.attempt);
                if (delay_ms > 0) {
                    return tky_coro_park_sleep_ms(ctx, delay_ms, 2, &f.hdr, out_status.?, out_val.?);
                }
                return tky_coro_park_yield(ctx, 2, &f.hdr);
            },
            2 => {
                if (rs != abi.TKY_DONE_OK) {
                    out_status.?.* = rs;
                    out_val.?.value = abi.tkyUnit();
                    return abi.TKY_CORO_READY;
                }
                f.attempt += 1;
                f.hdr.state = 0;
            },
            else => std.c.abort(),
        }
    }
}

fn scheduleRetryDrop(raw_frame: ?*abi.TkyCoroFrame) callconv(.c) void {
    const f: *TkyScheduleRetryFrame = @ptrCast(@alignCast(raw_frame.?));
    rc.release(f.sched);
    rc.release(f.thunk);
    rc.tky_shared_env_unref(f.hdr.owned_env);
    rc.tky_coro_free(@ptrCast(f), @sizeOf(TkyScheduleRetryFrame));
}

pub export fn tky_coro_new_schedule_retry(
    env: ?*const abi.TkyEnv,
    sched: abi.TkyVal,
    thunk: abi.TkyVal,
) callconv(.c) *abi.TkyCoroFrame {
    const frame = allocCoroFrame(TkyScheduleRetryFrame, scheduleRetryResume, scheduleRetryDrop);
    frame.hdr.owned_env = rc.sharedEnvFromRaw(env);
    frame.sched = rc.retain(sched);
    frame.thunk = rc.retain(thunk);
    return &frame.hdr;
}

pub export fn tky_schedule_retry(
    ctx: *abi.TkyFiberCtx,
    env: ?*const abi.TkyEnv,
    sched: abi.TkyVal,
    thunk: abi.TkyVal,
    out: *abi.TkyOutcome,
) callconv(.c) c_int {
    const s: *const TkySchedule = @ptrCast(@alignCast(sched.payload.obj.?));
    var attempt: i64 = 0;
    const unit_arg = [_]abi.TkyVal{abi.tkyUnit()};

    while (true) {
        var res: abi.TkyOutcome = .{};
        const st = rc.tky_closure_call(ctx, env, thunk, 1, &unit_arg, &res);
        if (st == abi.TKY_DONE_OK or st == abi.TKY_DONE_CANCELLED) {
            out.* = res;
            return st;
        }
        if (s.max_retries >= 0 and attempt >= s.max_retries) {
            out.* = res;
            return abi.TKY_DONE_ERR;
        }
        rc.release(res.value);

        const delay_ms = scheduleDelayMs(s, attempt);
        const wait_st = if (delay_ms > 0)
            tky_clock_sleep_ms(ctx, delay_ms)
        else
            tky_rt_safepoint(ctx);
        if (wait_st != abi.TKY_DONE_OK) {
            out.value = abi.tkyUnit();
            return wait_st;
        }
        attempt += 1;
    }
}

// ============================================================================
// Layer Provide (Stackless LIFO unwind + dynamic owned_env)
// ============================================================================

const TkyLayerProvideFrame = struct {
    hdr: abi.TkyCoroFrame,
    layer: abi.TkyVal = .{},
    body_thunk: abi.TkyVal = .{},
    saved_val: abi.TkyVal = .{},
    pending_res: abi.TkyVal = .{},
    prev_caps: ?[*]abi.TkyVal = null,
    built_vtables: ?[*]abi.TkyVal = null,
    acquired_res: ?[*]abi.TkyVal = null,
    acquired_rel: ?[*]abi.TkyVal = null,
    mask_ctx: ?*abi.TkyFiberCtx = null,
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

fn layerProvideResume(
    ctx_opt: ?*abi.TkyFiberCtx,
    env_in: ?*const abi.TkyEnv,
    raw_frame: ?*abi.TkyCoroFrame,
    resume_status_in: c_int,
    resume_val_in: abi.TkyVal,
    out_status: ?*c_int,
    out_val: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    const ctx = ctx_opt.?;
    const f: *TkyLayerProvideFrame = @ptrCast(@alignCast(raw_frame.?));
    var rs = resume_status_in;
    var rv = resume_val_in;
    var env = env_in;
    const unit_arg = [_]abi.TkyVal{abi.tkyUnit()};

    while (true) {
        switch (f.hdr.state) {
            0 => {
                const l_obj = abi.tkyValAsObj(f.layer, abi.TKY_OBJ_LAYER) orelse {
                    if (tky_coro_from_closure(f.body_thunk, 1, &unit_arg)) |child| {
                        return tky_coro_replace_frame(ctx, child, &f.hdr);
                    }
                    out_status.?.* = rc.tky_closure_call(ctx, env, f.body_thunk, 1, &unit_arg, out_val);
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
                if (f.hdr.state == 1) {
                    f.hdr.state = 6;
                }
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
                    out_status.?.* = f.saved_status;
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
                        _ = @atomicRmw(u32, &ctx.cancel_mask_depth, .Add, 1, .acq_rel);
                        f.masked = true;
                        f.mask_ctx = ctx;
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
                    _ = @atomicRmw(u32, &ctx.cancel_mask_depth, .Sub, 1, .acq_rel);
                    f.masked = false;
                    f.mask_ctx = null;
                }
                f.unwind_idx -= 1;
                f.hdr.state = 8;
            },
            10 => {
                const l: *const abi.TkyLayer = @ptrCast(@alignCast(f.layer.payload.obj.?));
                const e = &l.entriesConstPtr()[f.idx];
                if (!f.masked) {
                    _ = @atomicRmw(u32, &ctx.cancel_mask_depth, .Add, 1, .acq_rel);
                    f.masked = true;
                    f.mask_ctx = ctx;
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
                    _ = @atomicRmw(u32, &ctx.cancel_mask_depth, .Sub, 1, .acq_rel);
                    f.masked = false;
                    f.mask_ctx = null;
                }
                rc.release(f.pending_res);
                f.pending_res = abi.tkyUnit();
                f.unwind_idx = f.acquired;
                f.hdr.state = 8;
            },
            else => std.c.abort(),
        }
    }
}

fn freeValSlice(ptr_opt: ?[*]abi.TkyVal, n: usize) void {
    const ptr = ptr_opt orelse return;
    for (0..n) |i| rc.release(ptr[i]);
    rc.tky_coro_free(@ptrCast(ptr), @sizeOf(abi.TkyVal) * n);
}

fn layerProvideDrop(raw_frame: ?*abi.TkyCoroFrame) callconv(.c) void {
    const f: *TkyLayerProvideFrame = @ptrCast(@alignCast(raw_frame.?));
    if (f.masked) {
        if (f.mask_ctx) |mc| {
            _ = @atomicRmw(u32, &mc.cancel_mask_depth, .Sub, 1, .acq_rel);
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

pub export fn tky_coro_new_layer_provide(
    env: ?*const abi.TkyEnv,
    layer: abi.TkyVal,
    body_thunk: abi.TkyVal,
) callconv(.c) *abi.TkyCoroFrame {
    const frame = allocCoroFrame(TkyLayerProvideFrame, layerProvideResume, layerProvideDrop);
    frame.hdr.owned_env = rc.sharedEnvFromRaw(env);
    frame.layer = rc.retain(layer);
    frame.body_thunk = rc.retain(body_thunk);
    return &frame.hdr;
}
