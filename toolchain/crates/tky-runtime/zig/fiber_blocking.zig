const std = @import("std");
const abi = @import("abi.zig");
const rc = @import("rc.zig");
const MAX_BLOCKING_THREADS = shared_state.MAX_BLOCKING_THREADS;
const mutexInit = shared_state.mutexInit;
const mutexDestroy = shared_state.mutexDestroy;
const mutexLock = shared_state.mutexLock;
const mutexUnlock = shared_state.mutexUnlock;
const condWait = shared_state.condWait;
const condSignal = shared_state.condSignal;
const TkyZipGroup = shared_state.TkyZipGroup;
const TkyFiber = shared_state.TkyFiber;
const shared_state = @import("fiber.zig");
const zipGroupUnref = shared_state.zipGroupUnref;
const fiberUnref = shared_state.fiberUnref;
const schedEnqueueBatch = shared_state.schedEnqueueBatch;
const schedEnqueue = shared_state.schedEnqueue;
const fiberCancel = shared_state.fiberCancel;
const appendBatch = shared_state.appendBatch;
const fiber_driver = @import("fiber_driver.zig");
const retainSharedEnvForChild = fiber_driver.retainSharedEnvForChild;
const fiberCreateStacklessFromFrame = fiber_driver.fiberCreateStacklessFromFrame;
const allocCoroFrame = fiber_driver.allocCoroFrame;
const tky_coro_from_closure = fiber_driver.tky_coro_from_closure;
const tky_coro_push_frame = fiber_driver.tky_coro_push_frame;
const tky_coro_drive_sync = fiber_driver.tky_coro_drive_sync;
const fiber_combinators = @import("fiber_combinators.zig");
const fiberFinished = fiber_combinators.fiberFinished;
const fiber_sync = @import("fiber_sync.zig");
const fiberWaitSetTaskIfNotCancelled = fiber_sync.fiberWaitSetTaskIfNotCancelled;
const fiberWaitClear = fiber_sync.fiberWaitClear;

// ============================================================================
// Dedicated Blocking OS Thread Pool (@fiber.blocking) & Stackless Parallel Array
// ============================================================================

pub const TkyBlockingTask = struct {
    mu: std.c.pthread_mutex_t = std.c.PTHREAD_MUTEX_INITIALIZER,
    refs: u32 = 2,
    done: bool = false,
    cancelled: u32 = 0,
    status: c_int = abi.TKY_DONE_OK,
    outcome: abi.TkyOutcome = .{},
    thunk: abi.TkyVal = .{},
    shared_env: ?*abi.TkySharedEnv = null,
    waiter: ?*TkyFiber = null,
    next: ?*TkyBlockingTask = null,
};

pub fn blockingTaskUnref(task: *TkyBlockingTask) void {
    if (@atomicRmw(u32, &task.refs, .Sub, 1, .acq_rel) == 1) {
        rc.release(task.outcome.value);
        task.outcome.value = abi.tkyUnit();
        rc.release(task.thunk);
        task.thunk = abi.tkyUnit();
        if (task.shared_env) |se| {
            task.shared_env = null;
            rc.tky_shared_env_unref(se);
        }
        mutexDestroy(&task.mu);
        std.c.free(@ptrCast(task));
    }
}

fn blockingThreadMain(_: ?*anyopaque) callconv(.c) ?*anyopaque {
    while (true) {
        mutexLock(&shared_state.g_sched.blk_mu);
        while (shared_state.g_sched.blk_head == null and @atomicLoad(u8, &shared_state.g_sched.shutdown, .acquire) == 0) {
            shared_state.g_sched.blk_idle_threads += 1;
            condWait(&shared_state.g_sched.blk_cv, &shared_state.g_sched.blk_mu);
            shared_state.g_sched.blk_idle_threads -= 1;
        }
        const task = shared_state.g_sched.blk_head orelse {
            mutexUnlock(&shared_state.g_sched.blk_mu);
            break;
        };
        shared_state.g_sched.blk_head = task.next;
        if (shared_state.g_sched.blk_head == null) shared_state.g_sched.blk_tail = null;
        task.next = null;
        mutexUnlock(&shared_state.g_sched.blk_mu);

        const thunk = task.thunk;
        task.thunk = abi.tkyUnit();
        const se = task.shared_env;
        task.shared_env = null;

        var res: abi.TkyOutcome = .{ .value = abi.tkyUnit() };
        var st: c_int = abi.TKY_DONE_CANCELLED;
        if (@atomicLoad(u32, &task.cancelled, .acquire) == 0) {
            var blk_fiber: TkyFiber = .{
                .jobs = @intCast(@max(1, shared_state.g_sched.num_workers)),
            };
            blk_fiber.ctx.fiber = @ptrCast(&blk_fiber);
            blk_fiber.ctx.worker_id = 0;
            blk_fiber.ctx.reductions = abi.REDUCTION_BUDGET;
            blk_fiber.ctx.fuel = abi.SINGLE_FIBER_FUEL_BUDGET;
            blk_fiber.ctx._fuel_pad = 0;
            blk_fiber.shared_env = se;
            const env_ptr = rc.tky_shared_env_ptr(se);
            const unit_arg = [_]abi.TkyVal{abi.tkyUnit()};
            st = rc.tky_closure_call(&blk_fiber.ctx, env_ptr, thunk, 1, &unit_arg, &res);
            rc.tky_promote_shared_val(res.value);
        }
        rc.release(thunk);
        if (se) |env_obj| rc.tky_shared_env_unref(env_obj);

        mutexLock(&task.mu);
        task.status = st;
        task.outcome = res;
        task.done = true;
        const waiter = task.waiter;
        task.waiter = null;
        if (waiter) |wf| fiberWaitClear(wf);
        mutexUnlock(&task.mu);

        if (waiter) |wf| schedEnqueue(wf);
        blockingTaskUnref(task);
    }
    rc.tlsCleanupCurrentThread();
    return null;
}

fn blockingPoolEnqueue(task: *TkyBlockingTask) void {
    task.next = null;
    mutexLock(&shared_state.g_sched.blk_mu);
    if (shared_state.g_sched.blk_tail) |t| {
        t.next = task;
        shared_state.g_sched.blk_tail = task;
    } else {
        shared_state.g_sched.blk_head = task;
        shared_state.g_sched.blk_tail = task;
    }
    const need_spawn = shared_state.g_sched.blk_idle_threads == 0 and shared_state.g_sched.blk_total_threads < MAX_BLOCKING_THREADS;
    if (need_spawn) {
        const idx = shared_state.g_sched.blk_total_threads;
        shared_state.g_sched.blk_total_threads += 1;
        var attr: std.c.pthread_attr_t = undefined;
        const attr_ok = std.c.pthread_attr_init(&attr) == .SUCCESS;
        const set_ok = attr_ok and std.c.pthread_attr_setstacksize(&attr, 8 * 1024 * 1024) == .SUCCESS;
        const rc_thr = std.c.pthread_create(
            &shared_state.g_sched.blk_tids[idx],
            if (set_ok) &attr else null,
            blockingThreadMain,
            null,
        );
        if (attr_ok) _ = std.c.pthread_attr_destroy(&attr);
        if (rc_thr != .SUCCESS) {
            shared_state.g_sched.blk_total_threads -= 1;
        }
    }
    condSignal(&shared_state.g_sched.blk_cv);
    mutexUnlock(&shared_state.g_sched.blk_mu);
}

fn blockingTaskCancelWake(f: *TkyFiber, arg: ?*anyopaque) void {
    const task: *TkyBlockingTask = @ptrCast(@alignCast(arg.?));
    @atomicStore(u32, &task.cancelled, 1, .release);
    mutexLock(&task.mu);
    const matched = (task.waiter == f);
    if (matched) task.waiter = null;
    mutexUnlock(&task.mu);
    if (matched) schedEnqueue(f);
}

fn blockingTaskParkCommit(f: *TkyFiber, arg: ?*anyopaque) void {
    const task: *TkyBlockingTask = @ptrCast(@alignCast(arg.?));
    mutexLock(&task.mu);
    if (task.done or !fiberWaitSetTaskIfNotCancelled(f, blockingTaskCancelWake, task)) {
        mutexUnlock(&task.mu);
        schedEnqueue(f);
        return;
    }
    task.waiter = f;
    mutexUnlock(&task.mu);
}

const TkyFiberBlockingFrame = struct {
    hdr: abi.TkyCoroFrame,
    thunk: abi.TkyVal = .{},
    task: ?*TkyBlockingTask = null,
};

fn fiberBlockingResume(
    ctx_opt: ?*abi.TkyFiberCtx,
    env: ?*const abi.TkyEnv,
    raw_frame: ?*abi.TkyCoroFrame,
    _: c_int,
    _: abi.TkyVal,
    out_status: ?*c_int,
    out_val: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    const ctx = ctx_opt.?;
    const f: *TkyFiberBlockingFrame = @ptrCast(@alignCast(raw_frame.?));
    const self: *TkyFiber = @ptrCast(@alignCast(ctx.fiber.?));

    if (f.hdr.state == 0) {
        if (abi.isCancelled(ctx)) {
            out_status.?.* = abi.TKY_DONE_CANCELLED;
            out_val.?.value = abi.tkyUnit();
            return abi.TKY_CORO_READY;
        }
        rc.tky_promote_shared_val(f.thunk);
        const task: *TkyBlockingTask = @ptrCast(@alignCast(rc.xcalloc(1, @sizeOf(TkyBlockingTask), "tky_fiber_blocking").?));
        task.* = .{};
        mutexInit(&task.mu);
        @atomicStore(u32, &task.refs, 2, .monotonic);
        task.thunk = f.thunk;
        f.thunk = abi.tkyUnit();
        task.shared_env = retainSharedEnvForChild(env, f.hdr.owned_env);
        f.task = task;
        f.hdr.state = 1;
        blockingPoolEnqueue(task);
    }

    const task = f.task.?;
    mutexLock(&task.mu);
    if (task.done) {
        const st = task.status;
        const val = task.outcome;
        task.outcome = .{ .value = abi.tkyUnit() };
        mutexUnlock(&task.mu);
        f.task = null;
        blockingTaskUnref(task);
        out_status.?.* = st;
        out_val.?.* = val;
        return abi.TKY_CORO_READY;
    }
    const cancelled = abi.isCancelled(ctx);
    mutexUnlock(&task.mu);
    if (cancelled) {
        @atomicStore(u32, &task.cancelled, 1, .release);
        f.task = null;
        blockingTaskUnref(task);
        out_status.?.* = abi.TKY_DONE_CANCELLED;
        out_val.?.value = abi.tkyUnit();
        return abi.TKY_CORO_READY;
    }
    self.park_commit_fn = blockingTaskParkCommit;
    self.park_arg = .{ .commit_arg = @ptrCast(task) };
    self.park_kind = .wait;
    return abi.TKY_CORO_SUSPENDED;
}

fn fiberBlockingDrop(raw_frame: ?*abi.TkyCoroFrame) callconv(.c) void {
    const f: *TkyFiberBlockingFrame = @ptrCast(@alignCast(raw_frame.?));
    rc.release(f.thunk);
    if (f.task) |task| {
        @atomicStore(u32, &task.cancelled, 1, .release);
        f.task = null;
        blockingTaskUnref(task);
    }
    rc.tky_shared_env_unref(f.hdr.owned_env);
    rc.tky_coro_free(@ptrCast(f), @sizeOf(TkyFiberBlockingFrame));
}

pub export fn tky_coro_new_fiber_blocking(
    env: ?*const abi.TkyEnv,
    thunk: abi.TkyVal,
) callconv(.c) *abi.TkyCoroFrame {
    const frame = allocCoroFrame(TkyFiberBlockingFrame, fiberBlockingResume, fiberBlockingDrop);
    frame.hdr.owned_env = rc.sharedEnvFromRaw(env);
    frame.thunk = rc.retain(thunk);
    return &frame.hdr;
}

pub export fn tky_fiber_blocking(
    ctx: *abi.TkyFiberCtx,
    env: ?*const abi.TkyEnv,
    thunk: abi.TkyVal,
    out: *abi.TkyOutcome,
) callconv(.c) c_int {
    return tky_coro_drive_sync(ctx, env, tky_coro_new_fiber_blocking(env, thunk), out);
}

pub const ArrayParPlan = struct {
    num_chunks: usize,
    chunk_sz: usize,
    count: usize,
    use_seq: bool,
};

const TkyArrayParallelFrame = struct {
    hdr: abi.TkyCoroFrame,
    mode: i32 = 0,
    chunk_size_opt: i64 = 0,
    count_arg: i64 = 0,
    fn_val: abi.TkyVal = .{},
    src_arr: abi.TkyVal = .{},
    n: usize = 0,
    idx: usize = 0,
    tasks_raw: ?[*]u8 = null,
    out_chunks: ?[*]abi.TkyVal = null,
    children: ?[*]*TkyFiber = null,
    group: ?*TkyZipGroup = null,
    children_cancelled: bool = false,
};

const collections_mod = @import("collections.zig");

const TkyParChunkFrame = struct {
    hdr: abi.TkyCoroFrame,
    task: collections_mod.ParChunkTask = .{
        .mode = 0,
        .fn_val = .{},
        .src_arr = .{},
        .start = 0,
        .end = 0,
    },
    idx: usize = 0,
    chunk_vec: ?*abi.TkyVec = null,
    waiting_child: bool = false,
};

fn closureHasCoro(fn_val: abi.TkyVal) bool {
    const obj = abi.tkyValAsObj(fn_val, abi.TKY_OBJ_CLOSURE) orelse return false;
    const c: *const abi.TkyClosure = @ptrCast(@alignCast(obj));
    return c.coro_create_fn != null;
}

fn parChunkResume(
    ctx_opt: ?*abi.TkyFiberCtx,
    env: ?*const abi.TkyEnv,
    raw_frame: ?*abi.TkyCoroFrame,
    resume_status_in: c_int,
    resume_val_in: abi.TkyVal,
    out_status: ?*c_int,
    out_val: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    const ctx = ctx_opt.?;
    const f: *TkyParChunkFrame = @ptrCast(@alignCast(raw_frame.?));
    var rs = resume_status_in;
    var rv = resume_val_in;
    if (f.hdr.state == 0) {
        if (!closureHasCoro(f.task.fn_val)) {
            out_status.?.* = collections_mod.parChunkWorker(ctx, env, @ptrCast(&f.task), out_val);
            return abi.TKY_CORO_READY;
        }
        f.chunk_vec = collections_mod.arrAlloc(abi.TKY_OBJ_ARRAY, f.task.end - f.task.start);
        f.idx = f.task.start;
        f.waiting_child = false;
        f.hdr.state = 1;
    }

    const chunk = f.chunk_vec.?;
    const src: ?*abi.TkyVec = if (f.task.mode != 0) collections_mod.vecAs(f.task.src_arr, abi.TKY_OBJ_ARRAY) else null;
    while (true) {
        if (f.waiting_child) {
            f.waiting_child = false;
            if (rs != abi.TKY_DONE_OK) {
                rc.release(abi.tkyObj(&chunk.hdr));
                f.chunk_vec = null;
                out_status.?.* = rs;
                out_val.?.value = rv;
                return abi.TKY_CORO_READY;
            }
            chunk.data.?[chunk.len] = rv;
            chunk.len += 1;
            f.idx += 1;
            rs = abi.TKY_DONE_OK;
            rv = abi.tkyUnit();
        }
        if (f.idx >= f.task.end) {
            out_val.?.value = abi.tkyObj(&chunk.hdr);
            f.chunk_vec = null;
            out_status.?.* = abi.TKY_DONE_OK;
            return abi.TKY_CORO_READY;
        }
        if (abi.isCancelled(ctx)) {
            rc.release(abi.tkyObj(&chunk.hdr));
            f.chunk_vec = null;
            out_status.?.* = abi.TKY_DONE_CANCELLED;
            out_val.?.value = abi.tkyUnit();
            return abi.TKY_CORO_READY;
        }
        const i = f.idx;
        var args: [2]abi.TkyVal = undefined;
        var argc: u32 = 1;
        var elem = abi.tkyUnit();
        if (f.task.mode == 0) {
            args[0] = abi.tkyInt(@intCast(i));
        } else if (f.task.mode == 1) {
            elem = collections_mod.vecReadVal(src.?, i);
            args[0] = elem;
        } else {
            elem = collections_mod.vecReadVal(src.?, i);
            args[0] = abi.tkyInt(@intCast(i));
            args[1] = elem;
            argc = 2;
        }
        if (tky_coro_from_closure(f.task.fn_val, argc, &args)) |child| {
            rc.release(elem);
            f.waiting_child = true;
            return tky_coro_push_frame(ctx, child, 1, raw_frame.?);
        }
        var item_out: abi.TkyOutcome = .{ .value = abi.tkyUnit() };
        const st = rc.tky_closure_call(ctx, env, f.task.fn_val, argc, &args, &item_out);
        rc.release(elem);
        if (st != abi.TKY_DONE_OK) {
            rc.release(abi.tkyObj(&chunk.hdr));
            f.chunk_vec = null;
            out_status.?.* = st;
            out_val.?.* = item_out;
            return abi.TKY_CORO_READY;
        }
        chunk.data.?[chunk.len] = item_out.value;
        chunk.len += 1;
        f.idx += 1;
    }
}

fn parChunkDrop(raw_frame: ?*abi.TkyCoroFrame) callconv(.c) void {
    const f: *TkyParChunkFrame = @ptrCast(@alignCast(raw_frame.?));
    if (f.chunk_vec) |cv| {
        rc.release(abi.tkyObj(&cv.hdr));
        f.chunk_vec = null;
    }
    rc.tky_shared_env_unref(f.hdr.owned_env);
    rc.tky_coro_free(@ptrCast(f), @sizeOf(TkyParChunkFrame));
}

fn arrayParallelResume(
    ctx_opt: ?*abi.TkyFiberCtx,
    env: ?*const abi.TkyEnv,
    raw_frame: ?*abi.TkyCoroFrame,
    _: c_int,
    _: abi.TkyVal,
    out_status: ?*c_int,
    out_val: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    const ctx = ctx_opt.?;
    const f: *TkyArrayParallelFrame = @ptrCast(@alignCast(raw_frame.?));
    const self: *TkyFiber = @ptrCast(@alignCast(ctx.fiber.?));
    if (f.hdr.state == 0) {
        const prep = collections_mod.prepareParallelChunks(f.mode, f.chunk_size_opt, f.count_arg, f.fn_val, f.src_arr);
        if (prep.use_seq) {
            out_status.?.* = collections_mod.runParallelSequential(ctx, env, f.mode, f.count_arg, f.fn_val, f.src_arr, out_val.?);
            return abi.TKY_CORO_READY;
        }
        const n_chunks = prep.num_chunks;
        const group: *TkyZipGroup = @ptrCast(@alignCast(rc.xcalloc(1, @sizeOf(TkyZipGroup), "tky_coro_array_parallel").?));
        group.* = .{};
        mutexInit(&group.mu);
        @atomicStore(u32, &group.refs, @intCast(n_chunks), .monotonic);
        group.count = @intCast(n_chunks);
        const g_fibers: [*]?*TkyFiber = @ptrCast(@alignCast(rc.xcalloc(n_chunks, @sizeOf(?*TkyFiber), "tky_coro_array_parallel").?));
        group.fibers = g_fibers;

        const children: [*]*TkyFiber = @ptrCast(@alignCast(rc.xcalloc(n_chunks, @sizeOf(*TkyFiber), "tky_coro_array_parallel").?));
        const tasks_typed: [*]const collections_mod.ParChunkTask = @ptrCast(@alignCast(prep.tasks_raw));
        var batch_head: ?*TkyFiber = null;
        var batch_tail: ?*TkyFiber = null;
        var batch_count: u32 = 0;
        for (0..n_chunks) |c| {
            const pcf = allocCoroFrame(TkyParChunkFrame, parChunkResume, parChunkDrop);
            pcf.task = tasks_typed[c];
            const child = fiberCreateStacklessFromFrame(false, &pcf.hdr, env, null, ctx);
            child.zip_group = group;
            children[c] = child;
            g_fibers[c] = child;
            prep.out_chunks[c] = abi.tkyUnit();
            appendBatch(&batch_head, &batch_tail, &batch_count, child);
        }
        f.n = n_chunks;
        f.idx = 0;
        f.tasks_raw = prep.tasks_raw;
        f.out_chunks = prep.out_chunks;
        f.children = children;
        f.group = group;
        f.hdr.state = 1;
        schedEnqueueBatch(batch_head.?, batch_tail.?, batch_count);
    }

    const children = f.children.?;
    while (f.idx < f.n) {
        const child = children[f.idx];
        if (!fiberFinished(child)) {
            if (!f.children_cancelled and abi.isCancelled(ctx)) {
                f.children_cancelled = true;
                for (0..f.n) |k| fiberCancel(children[k]);
            }
            self.park_arg = .{ .join_target = child };
            self.park_kind = if (f.children_cancelled) .join_uninterruptible else .join;
            return abi.TKY_CORO_SUSPENDED;
        }
        f.idx += 1;
    }

    const out_chunks = f.out_chunks.?;
    _ = f.group;
    f.group = null;
    var final_status: c_int = abi.TKY_DONE_OK;
    var err_val = abi.tkyUnit();
    for (0..f.n) |c| {
        const cs = children[c].status;
        if (cs == abi.TKY_DONE_ERR and final_status != abi.TKY_DONE_ERR) {
            rc.release(err_val);
            final_status = abi.TKY_DONE_ERR;
            err_val = children[c].outcome.value;
            children[c].outcome.value = abi.tkyUnit();
        } else if (final_status == abi.TKY_DONE_OK and cs != abi.TKY_DONE_OK) {
            final_status = cs;
            err_val = children[c].outcome.value;
            children[c].outcome.value = abi.tkyUnit();
        } else if (cs == abi.TKY_DONE_OK) {
            out_chunks[c] = children[c].outcome.value;
            children[c].outcome.value = abi.tkyUnit();
        } else {
            rc.release(children[c].outcome.value);
            children[c].outcome.value = abi.tkyUnit();
        }
        fiberUnref(children[c]);
    }
    std.c.free(@ptrCast(children));
    f.children = null;
    f.group = null;
    const tasks_raw = f.tasks_raw.?;
    f.tasks_raw = null;
    f.out_chunks = null;
    out_status.?.* = collections_mod.finishParallelChunks(final_status, err_val, f.n, f.count_arg, f.src_arr, out_chunks, tasks_raw, out_val.?);
    return abi.TKY_CORO_READY;
}

fn arrayParallelDrop(raw_frame: ?*abi.TkyCoroFrame) callconv(.c) void {
    const f: *TkyArrayParallelFrame = @ptrCast(@alignCast(raw_frame.?));
    if (f.children) |children| {
        for (0..f.n) |c| fiberUnref(children[c]);
        std.c.free(@ptrCast(children));
    }
    if (f.out_chunks) |oc| {
        for (0..f.n) |c| rc.release(oc[c]);
        std.c.free(@ptrCast(oc));
    }
    if (f.tasks_raw) |tr| std.c.free(@ptrCast(tr));
    if (f.group) |g| {
        if (f.children == null) zipGroupUnref(g);
        f.group = null;
    }
    rc.release(f.fn_val);
    rc.release(f.src_arr);
    rc.tky_shared_env_unref(f.hdr.owned_env);
    rc.tky_coro_free(@ptrCast(f), @sizeOf(TkyArrayParallelFrame));
}

pub export fn tky_coro_new_array_parallel(
    env: ?*const abi.TkyEnv,
    mode: i32,
    chunk_size: i64,
    count_arg: i64,
    fn_val: abi.TkyVal,
    src_arr: abi.TkyVal,
) callconv(.c) *abi.TkyCoroFrame {
    const frame = allocCoroFrame(TkyArrayParallelFrame, arrayParallelResume, arrayParallelDrop);
    frame.hdr.owned_env = rc.sharedEnvFromRaw(env);
    frame.mode = mode;
    frame.chunk_size_opt = chunk_size;
    frame.count_arg = count_arg;
    frame.fn_val = rc.retain(fn_val);
    frame.src_arr = rc.retain(src_arr);
    return &frame.hdr;
}

// Unified stackless HOF frame: 0=array.map, 1=array.fold, 2=array.filter,
// 3=array.tabulate, 4=array.mapWithIndex
const TkyHofFrame = struct {
    hdr: abi.TkyCoroFrame,
    op: i32 = 0,
    waiting_child: bool = false,
    _pad: [3]u8 = @splat(0),
    fn_val: abi.TkyVal = .{},
    col_val: abi.TkyVal = .{},
    acc: abi.TkyVal = .{},
    pending_elem: abi.TkyVal = .{},
    out_vec: ?*abi.TkyVec = null,
    idx: usize = 0,
    len: usize = 0,
};

fn hofRunSync(ctx: *abi.TkyFiberCtx, env: ?*const abi.TkyEnv, f: *TkyHofFrame, out_val: *abi.TkyOutcome) c_int {
    return switch (f.op) {
        0 => collections_mod.tky_array_map(ctx, env, f.fn_val, f.col_val, out_val),
        1 => collections_mod.tky_array_fold(ctx, env, f.fn_val, f.acc, f.col_val, out_val),
        2 => collections_mod.tky_array_filter(ctx, env, f.fn_val, f.col_val, out_val),
        3 => collections_mod.tky_array_tabulate(ctx, env, f.col_val.payload.i64_val, f.fn_val, out_val),
        else => collections_mod.tky_array_map_with_index(ctx, env, f.fn_val, f.col_val, out_val),
    };
}

fn hofResume(
    ctx_opt: ?*abi.TkyFiberCtx,
    env: ?*const abi.TkyEnv,
    raw_frame: ?*abi.TkyCoroFrame,
    resume_status_in: c_int,
    resume_val_in: abi.TkyVal,
    out_status: ?*c_int,
    out_val: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    const ctx = ctx_opt.?;
    const f: *TkyHofFrame = @ptrCast(@alignCast(raw_frame.?));
    var rs = resume_status_in;
    var rv = resume_val_in;

    if (f.hdr.state == 0) {
        if (!closureHasCoro(f.fn_val)) {
            out_status.?.* = hofRunSync(ctx, env, f, out_val.?);
            return abi.TKY_CORO_READY;
        }
        const total: usize = switch (f.op) {
            3 => blk: {
                const n = f.col_val.payload.i64_val;
                break :blk if (n > 0) @intCast(n) else 0;
            },
            else => blk: {
                const v = collections_mod.vecAs(f.col_val, abi.TKY_OBJ_ARRAY) orelse break :blk 0;
                break :blk v.len;
            },
        };
        f.len = total;
        f.idx = 0;
        f.waiting_child = false;
        if (f.op != 1) {
            f.out_vec = collections_mod.arrAlloc(abi.TKY_OBJ_ARRAY, total);
        }
        f.hdr.state = 1;
    }

    while (true) {
        if (f.waiting_child) {
            f.waiting_child = false;
            if (rs != abi.TKY_DONE_OK) {
                rc.release(f.pending_elem);
                f.pending_elem = abi.tkyUnit();
                out_status.?.* = rs;
                out_val.?.value = rv;
                return abi.TKY_CORO_READY;
            }
            if (f.op == 1) {
                rc.release(f.acc);
                f.acc = rv;
            } else if (f.op == 2) {
                const keep = (rv.tag == abi.TKY_TAG_BOOL and rv.payload.b_val);
                rc.release(rv);
                const pe = f.pending_elem;
                f.pending_elem = abi.tkyUnit();
                if (keep) {
                    const ov = f.out_vec.?;
                    ov.data.?[ov.len] = pe;
                    ov.len += 1;
                } else {
                    rc.release(pe);
                }
            } else {
                const ov = f.out_vec.?;
                ov.data.?[ov.len] = rv;
                ov.len += 1;
            }
            f.idx += 1;
            rs = abi.TKY_DONE_OK;
            rv = abi.tkyUnit();
        }

        if (f.idx >= f.len) {
            if (f.op == 1) {
                out_val.?.value = f.acc;
                f.acc = abi.tkyUnit();
            } else {
                const ov = f.out_vec.?;
                out_val.?.value = abi.tkyObj(&ov.hdr);
                f.out_vec = null;
            }
            out_status.?.* = abi.TKY_DONE_OK;
            return abi.TKY_CORO_READY;
        }
        if (abi.isCancelled(ctx)) {
            out_status.?.* = abi.TKY_DONE_CANCELLED;
            out_val.?.value = abi.tkyUnit();
            return abi.TKY_CORO_READY;
        }

        const i = f.idx;
        var args: [2]abi.TkyVal = undefined;
        var argc: u32 = 1;
        var elem = abi.tkyUnit();
        switch (f.op) {
            0 => {
                elem = collections_mod.vecReadVal(collections_mod.vecAs(f.col_val, abi.TKY_OBJ_ARRAY).?, i);
                args[0] = elem;
            },
            1 => {
                elem = collections_mod.vecReadVal(collections_mod.vecAs(f.col_val, abi.TKY_OBJ_ARRAY).?, i);
                args[0] = f.acc;
                args[1] = elem;
                argc = 2;
            },
            2 => {
                elem = collections_mod.vecReadVal(collections_mod.vecAs(f.col_val, abi.TKY_OBJ_ARRAY).?, i);
                args[0] = elem;
            },
            3 => {
                args[0] = abi.tkyInt(@intCast(i));
            },
            else => {
                elem = collections_mod.vecReadVal(collections_mod.vecAs(f.col_val, abi.TKY_OBJ_ARRAY).?, i);
                args[0] = abi.tkyInt(@intCast(i));
                args[1] = elem;
                argc = 2;
            },
        }
        if (tky_coro_from_closure(f.fn_val, argc, &args)) |child| {
            if (f.op == 2) {
                f.pending_elem = elem;
            } else {
                rc.release(elem);
            }
            f.waiting_child = true;
            return tky_coro_push_frame(ctx, child, 1, raw_frame.?);
        }
        var item_out: abi.TkyOutcome = .{ .value = abi.tkyUnit() };
        const st = rc.tky_closure_call(ctx, env, f.fn_val, argc, &args, &item_out);
        if (f.op == 2) {
            f.pending_elem = elem;
        } else {
            rc.release(elem);
        }
        f.waiting_child = true;
        rs = st;
        rv = item_out.value;
    }
}

fn hofDrop(raw_frame: ?*abi.TkyCoroFrame) callconv(.c) void {
    const f: *TkyHofFrame = @ptrCast(@alignCast(raw_frame.?));
    if (f.out_vec) |ov| {
        rc.release(abi.tkyObj(&ov.hdr));
        f.out_vec = null;
    }
    rc.release(f.fn_val);
    rc.release(f.col_val);
    rc.release(f.acc);
    rc.release(f.pending_elem);
    rc.tky_shared_env_unref(f.hdr.owned_env);
    rc.tky_coro_free(@ptrCast(f), @sizeOf(TkyHofFrame));
}

pub export fn tky_coro_new_hof(
    env: ?*const abi.TkyEnv,
    op: i32,
    argc: u32,
    argv: ?[*]const abi.TkyVal,
) callconv(.c) *abi.TkyCoroFrame {
    const frame = allocCoroFrame(TkyHofFrame, hofResume, hofDrop);
    frame.hdr.owned_env = rc.sharedEnvFromRaw(env);
    frame.op = op;
    if (argv) |av| {
        switch (op) {
            1 => if (argc >= 3) {
                frame.fn_val = rc.retain(av[0]);
                frame.acc = rc.retain(av[1]);
                frame.col_val = rc.retain(av[2]);
            },
            3 => if (argc >= 2) {
                frame.col_val = rc.retain(av[0]);
                frame.fn_val = rc.retain(av[1]);
            },
            else => if (argc >= 2) {
                frame.fn_val = rc.retain(av[0]);
                frame.col_val = rc.retain(av[1]);
            },
        }
    }
    return &frame.hdr;
}
