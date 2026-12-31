const std = @import("std");
const abi = @import("abi.zig");
const rc = @import("rc.zig");
const mutexInit = shared_state.mutexInit;
const mutexDestroy = shared_state.mutexDestroy;
const mutexLock = shared_state.mutexLock;
const mutexUnlock = shared_state.mutexUnlock;
const condInit = shared_state.condInit;
const condDestroy = shared_state.condDestroy;
const condWait = shared_state.condWait;
const condSignal = shared_state.condSignal;
const condBroadcast = shared_state.condBroadcast;
const fatalWrite = shared_state.fatalWrite;
const ParkKind = shared_state.ParkKind;
const NativeFiberFn = shared_state.NativeFiberFn;
const SyncParkWait = shared_state.SyncParkWait;
const TkyFiber = shared_state.TkyFiber;
const shared_state = @import("fiber.zig");
const initStripedLocks = shared_state.initStripedLocks;
const joinLock = shared_state.joinLock;
const TkyWorker = shared_state.TkyWorker;
const currentWorker = shared_state.currentWorker;
const monotonicNowNs = shared_state.monotonicNowNs;
const zipGroupUnref = shared_state.zipGroupUnref;
const fiberFinished = shared_state.fiberFinished;
const fiberDestroy = shared_state.fiberDestroy;
const fiberMarkFinishedAndUnrefLocked = shared_state.fiberMarkFinishedAndUnrefLocked;
const fiberUnref = shared_state.fiberUnref;
const workerPushBatchLocal = shared_state.workerPushBatchLocal;
const workerPopLocal = shared_state.workerPopLocal;
const workerStealFromOthers = shared_state.workerStealFromOthers;
const globalPop = shared_state.globalPop;
const globalPopBatchWant = shared_state.globalPopBatchWant;
const schedEnqueueBatch = shared_state.schedEnqueueBatch;
const schedEnqueue = shared_state.schedEnqueue;
const schedParkTimer = shared_state.schedParkTimer;
const fiberCancel = shared_state.fiberCancel;
const spawnSpareWorkerLocked = shared_state.spawnSpareWorkerLocked;
const fiber_sync = @import("fiber_sync.zig");
const fiberWaitSetFiberIfNotCancelled = fiber_sync.fiberWaitSetFiberIfNotCancelled;
const fiberWaitClear = fiber_sync.fiberWaitClear;
const waitlistPopFront = fiber_sync.waitlistPopFront;
const TkyDeferred = fiber_sync.TkyDeferred;
const deferredParkCommit = fiber_sync.deferredParkCommit;
const TkyQueue = fiber_sync.TkyQueue;
const incWrap = fiber_sync.incWrap;
const queueTryOfferLocked = fiber_sync.queueTryOfferLocked;
const queueOfferParkCommit = fiber_sync.queueOfferParkCommit;
const queueTakeParkCommit = fiber_sync.queueTakeParkCommit;
const queueTakeOptParkCommit = fiber_sync.queueTakeOptParkCommit;

// ============================================================================
// Fiber Creation (Pure Stackless CoroFrame)
// ============================================================================

pub fn retainSharedEnvForChild(
    env: ?*const abi.TkyEnv,
    parent_hint: ?*abi.TkySharedEnv,
) ?*abi.TkySharedEnv {
    const e = env orelse return null;
    if (parent_hint) |ph| {
        if (e == rc.tky_shared_env_ptr(ph)) {
            rc.tky_shared_env_retain(ph);
            return ph;
        }
    }
    return rc.sharedEnvFromRaw(e);
}

fn noteNewLiveFiber(f: *TkyFiber, parent_ctx: ?*abi.TkyFiberCtx) void {
    const live_after = @atomicRmw(i32, &shared_state.g_sched.live_fibers, .Add, 1, .acq_rel) + 1;
    f.ctx.reductions = abi.REDUCTION_BUDGET;
    f.ctx.fuel = if (live_after <= 1) abi.SINGLE_FIBER_FUEL_BUDGET else abi.FUEL_BUDGET;
    if (live_after > 1) {
        if (parent_ctx) |pctx| {
            if (pctx.fuel > abi.FUEL_BUDGET) {
                pctx.fuel = abi.FUEL_BUDGET;
            }
        } else if (currentWorker()) |cw| {
            if (cw.current) |cur| {
                if (cur.ctx.fuel > abi.FUEL_BUDGET) {
                    cur.ctx.fuel = abi.FUEL_BUDGET;
                }
            }
        }
        if (live_after >= 2 and @atomicLoad(u32, &shared_state.g_tky_ffi_monitor, .monotonic) == 0) {
            @atomicStore(u32, &shared_state.g_tky_ffi_monitor, 1, .release);
        }
        if (live_after == 2) {
            mutexLock(&shared_state.g_sched.timer_mu);
            condSignal(&shared_state.g_sched.timer_cv);
            mutexUnlock(&shared_state.g_sched.timer_mu);
        }
    }
}

pub fn fiberCreateStacklessFromFrame(
    is_main: bool,
    frame: *abi.TkyCoroFrame,
    env: ?*const abi.TkyEnv,
    parent_shared_env: ?*abi.TkySharedEnv,
    parent_ctx: ?*abi.TkyFiberCtx,
) *TkyFiber {
    if (!is_main) {
        shared_state.ensurePoolStarted();
    }
    const jobs: u16 = blk: {
        if (parent_ctx) |pctx| {
            if (pctx.fiber) |pf_raw| {
                const pf: *const TkyFiber = @ptrCast(@alignCast(pf_raw));
                break :blk pf.jobs;
            }
        }
        if (currentWorker()) |pw| {
            if (pw.current) |cur| break :blk cur.jobs;
        }
        break :blk @intCast(@max(1, shared_state.g_sched.num_workers));
    };

    const f: *TkyFiber = if (is_main)
        @ptrCast(@alignCast(rc.xcalloc(1, @sizeOf(TkyFiber), "fiber_create_stackless").?))
    else
        @ptrCast(@alignCast(rc.tky_coro_alloc(@sizeOf(TkyFiber)).?));
    f.* = .{};
    f.id = @atomicRmw(u64, &g_next_fiber_id, .Add, 1, .monotonic);
    f.jobs = jobs;
    f.is_main = is_main;
    f.top_frame = frame;
    f.shared_env = retainSharedEnvForChild(env, parent_shared_env);
    noteNewLiveFiber(f, parent_ctx);
    @atomicStore(u32, &f.ctx.cancelled, 0, .monotonic);
    @atomicStore(u32, &f.ctx.cancel_mask_depth, 0, .monotonic);
    f.ctx.fiber = @ptrCast(f);
    f.ctx._fuel_pad = 0;
    f.status = abi.TKY_DONE_OK;
    f.outcome.value = abi.tkyUnit();
    @atomicStore(u32, &f.refs, 2, .monotonic);
    _ = @atomicRmw(i64, &shared_state.g_stackless_spawned, .Add, 1, .monotonic);
    return f;
}

fn coroFrameFromClosureOrSync(
    closure: abi.TkyVal,
    argc: u32,
    argv: ?[*]const abi.TkyVal,
) ?*abi.TkyCoroFrame {
    if (tky_coro_from_closure(closure, argc, argv)) |frame| {
        return frame;
    }
    _ = abi.tkyValAsObj(closure, abi.TKY_OBJ_CLOSURE) orelse return null;
    const frame = allocCoroFrame(TkySyncClosureFrame, syncClosureResume, syncClosureDrop);
    frame.closure = rc.retain(closure);
    frame.argc = argc;
    if (argc > 0) {
        const src = argv.?;
        if (argc <= 4) {
            for (0..argc) |i| frame.inline_argv[i] = rc.retain(src[i]);
        } else {
            const ha: [*]abi.TkyVal = @ptrCast(@alignCast(rc.tky_coro_alloc(@sizeOf(abi.TkyVal) * argc).?));
            for (0..argc) |i| ha[i] = rc.retain(src[i]);
            frame.heap_argv = ha;
        }
    }
    return &frame.hdr;
}

pub fn fiberCreateFromThunk(
    thunk: abi.TkyVal,
    env: ?*const abi.TkyEnv,
    parent_shared_env: ?*abi.TkySharedEnv,
    parent_ctx: ?*abi.TkyFiberCtx,
) *TkyFiber {
    shared_state.g_striped_locks_once.call(initStripedLocks);
    // Promote before coro_create_fn captures values into the child frame.
    rc.tky_promote_shared_val(thunk);
    const unit_arg = [_]abi.TkyVal{abi.tkyUnit()};
    const frame = coroFrameFromClosureOrSync(thunk, 1, &unit_arg) orelse {
        fatalWrite("tky_rt: fiberCreateFromThunk requires a closure\n");
    };
    return fiberCreateStacklessFromFrame(false, frame, env, parent_shared_env, parent_ctx);
}

pub inline fn fiberEnvHint(f: *const TkyFiber, env: ?*const abi.TkyEnv) ?*abi.TkySharedEnv {
    if (env) |e| {
        if (f.top_frame) |tf| {
            if (tf.owned_env) |oe| {
                if (e == rc.tky_shared_env_ptr(oe)) return oe;
            }
        }
        if (f.shared_env) |se| {
            if (e == rc.tky_shared_env_ptr(se)) return se;
        }
    }
    return f.shared_env;
}

// ============================================================================
// Coroutine Driver & Synchronous OS-Thread Parking
// ============================================================================

pub fn fiberParkBlocking(f: *TkyFiber, kind: ParkKind) void {
    if (kind == .requeue or kind == .preempt) {
        if (@atomicLoad(i32, &shared_state.g_sched.live_fibers, .monotonic) > 1) {
            _ = std.c.sched_yield();
        }
        return;
    }

    var sw: SyncParkWait = .{};
    const on_main = shared_state.tky_rt_is_os_main_thread();
    sw.is_main_thread = on_main;
    mutexInit(&sw.mu);
    condInit(&sw.cv);
    defer {
        condDestroy(&sw.cv);
        mutexDestroy(&sw.mu);
    }
    shared_state.ensurePoolStarted();
    _ = @atomicRmw(u32, &shared_state.g_sync_waiters, .Add, 1, .seq_cst);
    @atomicStore(?*SyncParkWait, &f.sync_wait, &sw, .release);

    if (currentWorker()) |w| {
        if (@atomicLoad(u32, &w.local_len, .acquire) > 0) {
            mutexLock(&w.local_mu);
            const lh = w.local_head;
            const lt = w.local_tail;
            const lc = w.local_len;
            w.local_head = null;
            w.local_tail = null;
            @atomicStore(u32, &w.local_len, 0, .seq_cst);
            mutexUnlock(&w.local_mu);
            if (lh) |head| {
                schedEnqueueBatch(head, lt.?, lc);
            }
        }
        mutexLock(&shared_state.g_sched.spare_mu);
        if (@atomicLoad(u8, &shared_state.g_sched.shutdown, .acquire) == 0 and
            @atomicLoad(u32, &shared_state.g_sched.idle_workers, .acquire) == 0 and
            (@atomicLoad(i32, &shared_state.g_sched.live_fibers, .acquire) > 1 or
                @atomicLoad(u32, &shared_state.g_sched.global_len, .acquire) > 0))
        {
            const cur_slots = @atomicLoad(usize, &shared_state.g_sched.active_worker_slots, .monotonic);
            _ = spawnSpareWorkerLocked(cur_slots);
        }
        mutexUnlock(&shared_state.g_sched.spare_mu);
    }

    switch (kind) {
        .timer => schedParkTimer(f, f.park_arg.wake_ns),
        .join => parkJoinCommit(f, f.park_arg.join_target.?, true),
        .join_uninterruptible => parkJoinCommit(f, f.park_arg.join_target.?, false),
        .wait => {
            const commit = f.park_commit_fn.?;
            const carg = f.park_arg.commit_arg;
            f.park_commit_fn = null;
            f.park_arg.commit_arg = null;
            commit(f, carg);
        },
        else => schedEnqueue(f),
    }

    if (on_main) {
        shared_state.waitSyncParkOnMainThread(&sw);
    } else {
        mutexLock(&sw.mu);
        while (!sw.ready) {
            condWait(&sw.cv, &sw.mu);
        }
        mutexUnlock(&sw.mu);
    }
    @atomicStore(?*SyncParkWait, &f.sync_wait, null, .release);
    _ = @atomicRmw(u32, &shared_state.g_sync_waiters, .Sub, 1, .release);
}

fn finalizeFiberDone(f: *TkyFiber) void {
    if (f.shared_env) |se| {
        f.shared_env = null;
        rc.tky_shared_env_unref(se);
    }

    if (f.zip_group) |g| {
        if (g.is_race) {
            mutexLock(&g.mu);
            if (g.winner < 0) {
                const fibers = g.fibers.?;
                for (0..g.count) |i| {
                    if (fibers[i] == f) {
                        g.winner = @intCast(i);
                    } else if (fibers[i]) |sib| {
                        fiberCancel(sib);
                    }
                }
            }
            mutexUnlock(&g.mu);
        } else if (f.status != abi.TKY_DONE_OK) {
            mutexLock(&g.mu);
            const fibers = g.fibers.?;
            for (0..g.count) |i| {
                if (fibers[i]) |sib| {
                    if (sib != f) fiberCancel(sib);
                }
            }
            mutexUnlock(&g.mu);
        }
        zipGroupUnref(g);
        f.zip_group = null;
    }

    if (!f.is_main) {
        rc.tky_promote_shared_val(f.outcome.value);
    }
}

fn resolveFrameEnv(top: ?*abi.TkyCoroFrame, base_env: *const abi.TkyEnv) *const abi.TkyEnv {
    var cur = top;
    while (cur) |frame| : (cur = frame.parent) {
        if (frame.owned_env) |oe| {
            return rc.tky_shared_env_ptr(oe);
        }
    }
    return base_env;
}

fn driveCoroSync(f: *TkyFiber, base_env: *const abi.TkyEnv, out: *abi.TkyOutcome) c_int {
    var resume_status: c_int = abi.TKY_DONE_OK;
    var resume_val: abi.TkyVal = abi.tkyUnit();
    var cur_env = resolveFrameEnv(f.top_frame, base_env);

    while (f.top_frame) |cur| {
        var out_status: c_int = abi.TKY_DONE_OK;
        var out_val: abi.TkyOutcome = .{ .value = abi.tkyUnit() };
        const prev_owned = cur.owned_env;
        const poll: abi.TkyCoroPoll = @fromBackingInt(@intCast(cur.resume_fn(
            &f.ctx,
            cur_env,
            cur,
            resume_status,
            resume_val,
            &out_status,
            &out_val,
        )));
        resume_status = abi.TKY_DONE_OK;
        resume_val = abi.tkyUnit();

        switch (poll) {
            .ready => {
                const parent = cur.parent;
                const had_owned = (prev_owned != null) or (cur.owned_env != null);
                cur.drop_fn(cur);
                f.top_frame = parent;
                if (parent == null) {
                    out.* = out_val;
                    return out_status;
                }
                resume_status = out_status;
                resume_val = out_val.value;
                if (had_owned) {
                    cur_env = resolveFrameEnv(parent, base_env);
                }
            },
            .tail_call => {
                if (f.top_frame) |nf| {
                    if (nf.owned_env) |oe| {
                        cur_env = rc.tky_shared_env_ptr(oe);
                    } else if (nf == cur or nf.parent == cur) {
                        if (cur.owned_env) |coe| {
                            cur_env = rc.tky_shared_env_ptr(coe);
                        } else if (prev_owned != null) {
                            cur_env = resolveFrameEnv(nf, base_env);
                        }
                    }
                }
            },
            .suspended => {
                const kind = f.park_kind;
                if (kind == .none) {
                    fatalWrite("tky_rt: coro frame returned SUSPENDED without park_kind\n");
                }
                f.park_kind = .none;
                fiberParkBlocking(f, kind);
                if (kind == .timer or kind == .requeue) {
                    if (abi.isCancelled(&f.ctx)) {
                        resume_status = abi.TKY_DONE_CANCELLED;
                    }
                }
            },
        }
    }

    out.value = abi.tkyUnit();
    return abi.TKY_DONE_OK;
}

pub fn stepStacklessFiber(w: *TkyWorker, f: *TkyFiber) void {
    w.current = f;
    f.ctx.worker_id = w.id;
    f.ctx.reductions = abi.REDUCTION_BUDGET;
    f.ctx.fuel = if (@atomicLoad(i32, &shared_state.g_sched.live_fibers, .acquire) <= 1)
        abi.SINGLE_FIBER_FUEL_BUDGET
    else
        abi.FUEL_BUDGET;

    const prev_park = f.park_kind;
    f.park_kind = .none;

    var resume_status: c_int = abi.TKY_DONE_OK;
    var resume_val: abi.TkyVal = abi.tkyUnit();
    if (prev_park == .timer or prev_park == .requeue) {
        if (abi.isCancelled(&f.ctx)) {
            resume_status = abi.TKY_DONE_CANCELLED;
        }
    }

    const base_env = rc.tky_shared_env_ptr(f.shared_env);
    var cur_env = resolveFrameEnv(f.top_frame, base_env);

    while (f.top_frame) |cur| {
        var out_status: c_int = abi.TKY_DONE_OK;
        var out_val: abi.TkyOutcome = .{ .value = abi.tkyUnit() };
        const prev_owned = cur.owned_env;
        const poll: abi.TkyCoroPoll = @fromBackingInt(@intCast(cur.resume_fn(
            &f.ctx,
            cur_env,
            cur,
            resume_status,
            resume_val,
            &out_status,
            &out_val,
        )));
        resume_status = abi.TKY_DONE_OK;
        resume_val = abi.tkyUnit();

        switch (poll) {
            .ready => {
                const parent = cur.parent;
                const had_owned = (prev_owned != null) or (cur.owned_env != null);
                cur.drop_fn(cur);
                f.top_frame = parent;
                if (parent == null) {
                    f.status = out_status;
                    f.outcome = out_val;
                    break;
                }
                resume_status = out_status;
                resume_val = out_val.value;
                if (had_owned) {
                    cur_env = resolveFrameEnv(parent, base_env);
                }
            },
            .tail_call => {
                if (f.top_frame) |nf| {
                    if (nf.owned_env) |oe| {
                        cur_env = rc.tky_shared_env_ptr(oe);
                    } else if (nf == cur or nf.parent == cur) {
                        if (cur.owned_env) |coe| {
                            cur_env = rc.tky_shared_env_ptr(coe);
                        } else if (prev_owned != null) {
                            cur_env = resolveFrameEnv(nf, base_env);
                        }
                    }
                }
                f.ctx.fuel -= 1;
                if (f.ctx.fuel <= 0) {
                    if (f.top_frame != null and
                        !abi.isCancelled(&f.ctx) and
                        @atomicLoad(i32, &shared_state.g_sched.live_fibers, .monotonic) > 1)
                    {
                        f.park_kind = .preempt;
                        return;
                    }
                    if (!abi.isCancelled(&f.ctx)) {
                        f.ctx.fuel = abi.SINGLE_FIBER_FUEL_BUDGET;
                    }
                }
            },
            .suspended => {
                if (f.park_kind == .none) {
                    fatalWrite("tky_rt: stackless frame returned SUSPENDED without park_kind\n");
                }
                return;
            },
        }
    }

    finalizeFiberDone(f);
    f.park_kind = .done;
}

pub fn handleFiberPark(f: *TkyFiber) void {
    switch (f.park_kind) {
        .requeue, .preempt => schedEnqueue(f),
        .timer => schedParkTimer(f, f.park_arg.wake_ns),
        .join => {
            const target = f.park_arg.join_target.?;
            f.park_arg.join_target = null;
            parkJoinCommit(f, target, true);
        },
        .join_uninterruptible => {
            const target = f.park_arg.join_target.?;
            f.park_arg.join_target = null;
            parkJoinCommit(f, target, false);
        },
        .wait => {
            const commit = f.park_commit_fn.?;
            const carg = f.park_arg.commit_arg;
            f.park_commit_fn = null;
            f.park_arg.commit_arg = null;
            commit(f, carg);
        },
        .done => {
            const is_main = f.is_main;
            const rem_live = @atomicRmw(i32, &shared_state.g_sched.live_fibers, .Sub, 1, .acq_rel) - 1;
            if (rem_live <= 1 and @atomicLoad(u32, &shared_state.g_tky_ffi_monitor, .monotonic) != 0) {
                @atomicStore(u32, &shared_state.g_tky_ffi_monitor, 0, .release);
            }

            const jl = joinLock(f);
            mutexLock(jl);
            var cur = f.waiter;
            f.waiter = null;
            var w_clear = cur;
            while (w_clear) |wf| {
                fiberWaitClear(wf);
                w_clear = wf.next;
            }
            const worker_was_last = fiberMarkFinishedAndUnrefLocked(f);
            mutexUnlock(jl);

            if (worker_was_last) {
                fiberDestroy(f);
            }
            while (cur) |wf| {
                const nxt = wf.next;
                wf.next = null;
                schedEnqueue(wf);
                cur = nxt;
            }
            if (is_main) {
                mutexLock(&shared_state.g_sched.run_mu);
                @atomicStore(u8, &shared_state.g_sched.shutdown, 1, .release);
                condBroadcast(&shared_state.g_sched.run_cv);
                mutexUnlock(&shared_state.g_sched.run_mu);

                mutexLock(&shared_state.g_sched.main_mu);
                condBroadcast(&shared_state.g_sched.main_cv);
                mutexUnlock(&shared_state.g_sched.main_mu);

                mutexLock(&shared_state.g_sched.timer_mu);
                condBroadcast(&shared_state.g_sched.timer_cv);
                mutexUnlock(&shared_state.g_sched.timer_mu);

                mutexLock(&shared_state.g_sched.blk_mu);
                condBroadcast(&shared_state.g_sched.blk_cv);
                mutexUnlock(&shared_state.g_sched.blk_mu);
            }
        },
        .none => {},
    }
}

pub fn runWorkerLoop(w: *TkyWorker) void {
    while (true) {
        const nw = @atomicLoad(usize, &shared_state.g_sched.active_worker_slots, .acquire);
        var f_opt = workerPopLocal(w);
        if (f_opt == null) f_opt = globalPop(w, nw);
        if (f_opt == null) f_opt = workerStealFromOthers(w, nw, false);
        if (f_opt == null) {
            var extra_head: ?*TkyFiber = null;
            var extra_tail: ?*TkyFiber = null;
            var extra_count: u32 = 0;
            mutexLock(&shared_state.g_sched.run_mu);
            _ = @atomicRmw(u32, &shared_state.g_sched.idle_workers, .Add, 1, .seq_cst);
            while (true) {
                const nw_wait = @atomicLoad(usize, &shared_state.g_sched.active_worker_slots, .acquire);
                if (shared_state.g_sched.run_head) |gf| {
                    const cur_len = @atomicLoad(u32, &shared_state.g_sched.global_len, .monotonic);
                    const want: u32 = globalPopBatchWant(cur_len, nw_wait);
                    var cur = gf.next;
                    gf.next = null;
                    var taken: u32 = 1;
                    while (taken < want) {
                        const node = cur orelse break;
                        cur = node.next;
                        node.next = null;
                        if (extra_tail) |et| {
                            et.next = node;
                            extra_tail = node;
                        } else {
                            extra_head = node;
                            extra_tail = node;
                        }
                        taken += 1;
                        extra_count += 1;
                    }
                    shared_state.g_sched.run_head = cur;
                    if (cur == null) shared_state.g_sched.run_tail = null;
                    _ = @atomicRmw(u32, &shared_state.g_sched.global_len, .Sub, taken, .monotonic);
                    f_opt = gf;
                    break;
                }
                if (workerStealFromOthers(w, nw_wait, true)) |sf| {
                    f_opt = sf;
                    break;
                }
                if (workerPopLocal(w)) |lf| {
                    f_opt = lf;
                    break;
                }
                if (@atomicLoad(u8, &shared_state.g_sched.shutdown, .acquire) != 0) {
                    break;
                }
                condWait(&shared_state.g_sched.run_cv, &shared_state.g_sched.run_mu);
            }
            _ = @atomicRmw(u32, &shared_state.g_sched.idle_workers, .Sub, 1, .seq_cst);
            mutexUnlock(&shared_state.g_sched.run_mu);
            if (extra_head) |eh| {
                workerPushBatchLocal(w, eh, extra_tail.?, extra_count);
            }
            if (f_opt == null) break;
        }

        const f = f_opt.?;
        stepStacklessFiber(w, f);

        // Back on worker's scheduler stack: safe to expose `f` to other workers.
        w.current = null;
        handleFiberPark(f);
    }
}

pub fn workerThreadMain(arg: ?*anyopaque) callconv(.c) ?*anyopaque {
    const w: *TkyWorker = @ptrCast(@alignCast(arg.?));
    _ = std.c.pthread_setspecific(shared_state.g_worker_key, @ptrCast(w));
    runWorkerLoop(w);
    rc.tlsCleanupCurrentThread();
    return null;
}

// ============================================================================
// Coroutine Frame Lifecycle, Parking & Sync Driver Exports
// ============================================================================

pub fn allocCoroFrame(comptime T: type, resume_fn: abi.TkyCoroPollFn, drop_fn: abi.TkyCoroDropFn) *T {
    const raw = rc.tky_coro_alloc(@sizeOf(T)).?;
    const ptr: *T = @ptrCast(@alignCast(raw));
    ptr.* = .{ .hdr = .{ .resume_fn = resume_fn, .drop_fn = drop_fn } };
    return ptr;
}

pub const TkySyncMainFrame = struct {
    hdr: abi.TkyCoroFrame,
    entry: ?abi.TkyMainFn = null,
};

pub fn syncMainResume(
    ctx: ?*abi.TkyFiberCtx,
    env: ?*const abi.TkyEnv,
    raw_frame: ?*abi.TkyCoroFrame,
    _: c_int,
    _: abi.TkyVal,
    out_status: ?*c_int,
    out_val: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    const f: *TkySyncMainFrame = @ptrCast(@alignCast(raw_frame.?));
    out_status.?.* = f.entry.?(ctx.?, env, out_val.?);
    return abi.TKY_CORO_READY;
}

pub fn syncMainDrop(raw_frame: ?*abi.TkyCoroFrame) callconv(.c) void {
    const f: *TkySyncMainFrame = @ptrCast(@alignCast(raw_frame.?));
    rc.tky_shared_env_unref(f.hdr.owned_env);
    std.c.free(@ptrCast(f));
}

pub const TkyNativeTaskFrame = struct {
    hdr: abi.TkyCoroFrame,
    native_fn: ?NativeFiberFn = null,
    native_arg: ?*anyopaque = null,
};

pub fn nativeTaskResume(
    ctx: ?*abi.TkyFiberCtx,
    env: ?*const abi.TkyEnv,
    raw_frame: ?*abi.TkyCoroFrame,
    _: c_int,
    _: abi.TkyVal,
    out_status: ?*c_int,
    out_val: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    const f: *TkyNativeTaskFrame = @ptrCast(@alignCast(raw_frame.?));
    out_status.?.* = f.native_fn.?(ctx, env, f.native_arg, out_val);
    return abi.TKY_CORO_READY;
}

pub fn nativeTaskDrop(raw_frame: ?*abi.TkyCoroFrame) callconv(.c) void {
    const f: *TkyNativeTaskFrame = @ptrCast(@alignCast(raw_frame.?));
    rc.tky_shared_env_unref(f.hdr.owned_env);
    rc.tky_coro_free(@ptrCast(f), @sizeOf(TkyNativeTaskFrame));
}

const TkySyncClosureFrame = struct {
    hdr: abi.TkyCoroFrame,
    closure: abi.TkyVal = .{},
    argc: u32 = 0,
    _pad: u32 = 0,
    inline_argv: [4]abi.TkyVal = @splat(.{}),
    heap_argv: ?[*]abi.TkyVal = null,
};

fn syncClosureResume(
    ctx: ?*abi.TkyFiberCtx,
    env: ?*const abi.TkyEnv,
    raw_frame: ?*abi.TkyCoroFrame,
    _: c_int,
    _: abi.TkyVal,
    out_status: ?*c_int,
    out_val: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    const f: *TkySyncClosureFrame = @ptrCast(@alignCast(raw_frame.?));
    const argv: ?[*]const abi.TkyVal = if (f.argc == 0)
        null
    else if (f.argc <= 4)
        &f.inline_argv
    else
        f.heap_argv;
    out_status.?.* = rc.tky_closure_call(ctx, env, f.closure, f.argc, argv, out_val);
    return abi.TKY_CORO_READY;
}

fn syncClosureDrop(raw_frame: ?*abi.TkyCoroFrame) callconv(.c) void {
    const f: *TkySyncClosureFrame = @ptrCast(@alignCast(raw_frame.?));
    rc.release(f.closure);
    if (f.argc <= 4) {
        for (0..f.argc) |i| rc.release(f.inline_argv[i]);
    } else if (f.heap_argv) |ha| {
        for (0..f.argc) |i| rc.release(ha[i]);
        rc.tky_coro_free(@ptrCast(ha), @sizeOf(abi.TkyVal) * f.argc);
    }
    rc.tky_shared_env_unref(f.hdr.owned_env);
    rc.tky_coro_free(@ptrCast(f), @sizeOf(TkySyncClosureFrame));
}

pub export fn tky_coro_from_closure(
    closure: abi.TkyVal,
    argc: u32,
    argv: ?[*]const abi.TkyVal,
) callconv(.c) ?*abi.TkyCoroFrame {
    const obj = abi.tkyValAsObj(closure, abi.TKY_OBJ_CLOSURE) orelse return null;
    const c: *const abi.TkyClosure = @ptrCast(@alignCast(obj));
    if (c.coro_create_fn) |create_fn| {
        return create_fn(c.capturesConstPtr(), argc, argv);
    }
    return null;
}

pub export fn tky_coro_push_frame(
    ctx: *abi.TkyFiberCtx,
    child: *abi.TkyCoroFrame,
    resume_state: i32,
    parent: *abi.TkyCoroFrame,
) callconv(.c) c_int {
    parent.state = resume_state;
    child.parent = parent;
    const f: *TkyFiber = @ptrCast(@alignCast(ctx.fiber.?));
    f.top_frame = child;
    return abi.TKY_CORO_TAIL_CALL;
}

pub export fn tky_coro_replace_frame(
    ctx: *abi.TkyFiberCtx,
    next: *abi.TkyCoroFrame,
    current: *abi.TkyCoroFrame,
) callconv(.c) c_int {
    next.parent = current.parent;
    if (next.owned_env == null and current.owned_env != null) {
        next.owned_env = current.owned_env;
        current.owned_env = null;
    }
    const f: *TkyFiber = @ptrCast(@alignCast(ctx.fiber.?));
    f.top_frame = next;
    current.drop_fn(current);
    return abi.TKY_CORO_TAIL_CALL;
}

pub export fn tky_coro_drive_sync(
    ctx: *abi.TkyFiberCtx,
    env: ?*const abi.TkyEnv,
    root: *abi.TkyCoroFrame,
    out: *abi.TkyOutcome,
) callconv(.c) c_int {
    const f: *TkyFiber = @ptrCast(@alignCast(ctx.fiber.?));
    const saved_top = f.top_frame;
    root.parent = null;
    f.top_frame = root;
    const base_env = env orelse rc.tky_shared_env_ptr(f.shared_env);
    const st = driveCoroSync(f, base_env, out);
    f.top_frame = saved_top;
    return st;
}

pub export fn tky_coro_park_yield(
    ctx: *abi.TkyFiberCtx,
    resume_state: i32,
    frame: *abi.TkyCoroFrame,
) callconv(.c) c_int {
    const f: *TkyFiber = @ptrCast(@alignCast(ctx.fiber.?));
    frame.state = resume_state;
    f.park_kind = .requeue;
    return abi.TKY_CORO_SUSPENDED;
}

pub export fn tky_coro_park_sleep_ms(
    ctx: *abi.TkyFiberCtx,
    ms: i64,
    resume_state: i32,
    frame: *abi.TkyCoroFrame,
    out_status: *c_int,
    out_val: *abi.TkyOutcome,
) callconv(.c) c_int {
    if (abi.isCancelled(ctx)) {
        out_status.* = abi.TKY_DONE_CANCELLED;
        out_val.value = abi.tkyUnit();
        return abi.TKY_CORO_READY;
    }
    if (ms <= 0) {
        return tky_coro_park_yield(ctx, resume_state, frame);
    }
    const f: *TkyFiber = @ptrCast(@alignCast(ctx.fiber.?));
    const delay_ns = ms *| @as(i64, 1_000_000);
    f.park_arg = .{ .wake_ns = monotonicNowNs() +| delay_ns };
    f.park_kind = .timer;
    frame.state = resume_state;
    return abi.TKY_CORO_SUSPENDED;
}

pub export fn tky_coro_park_join(
    ctx: *abi.TkyFiberCtx,
    fiber_val: abi.TkyVal,
    _: i32,
    _: *abi.TkyCoroFrame,
    out_status: *c_int,
    out_val: *abi.TkyOutcome,
) callconv(.c) c_int {
    const h: *TkyFiberHandle = @ptrCast(@alignCast(fiber_val.payload.obj.?));
    const target = h.fiber.?;
    if (fiberFinished(target)) {
        out_val.value = rc.retain(target.outcome.value);
        out_status.* = target.status;
        return abi.TKY_CORO_READY;
    }
    const jl = joinLock(target);
    mutexLock(jl);
    if (fiberFinished(target)) {
        out_val.value = rc.retain(target.outcome.value);
        out_status.* = target.status;
        mutexUnlock(jl);
        return abi.TKY_CORO_READY;
    }
    mutexUnlock(jl);
    if (abi.isCancelled(ctx)) {
        out_val.value = abi.tkyUnit();
        out_status.* = abi.TKY_DONE_CANCELLED;
        return abi.TKY_CORO_READY;
    }
    const self: *TkyFiber = @ptrCast(@alignCast(ctx.fiber.?));
    self.park_arg = .{ .join_target = target };
    self.park_kind = .join;
    return abi.TKY_CORO_SUSPENDED;
}

pub export fn tky_coro_park_deferred_await(
    ctx: *abi.TkyFiberCtx,
    dv: abi.TkyVal,
    _: i32,
    _: *abi.TkyCoroFrame,
    out_status: *c_int,
    out_val: *abi.TkyOutcome,
) callconv(.c) c_int {
    const d: *TkyDeferred = @ptrCast(@alignCast(dv.payload.obj.?));
    mutexLock(&d.mu);
    if (d.completed) {
        out_val.value = rc.retain(d.value);
        mutexUnlock(&d.mu);
        out_status.* = abi.TKY_DONE_OK;
        return abi.TKY_CORO_READY;
    }
    const cancelled = abi.isCancelled(ctx);
    mutexUnlock(&d.mu);
    if (cancelled) {
        out_val.value = abi.tkyUnit();
        out_status.* = abi.TKY_DONE_CANCELLED;
        return abi.TKY_CORO_READY;
    }
    const self: *TkyFiber = @ptrCast(@alignCast(ctx.fiber.?));
    self.park_commit_fn = deferredParkCommit;
    self.park_arg = .{ .commit_arg = @ptrCast(d) };
    self.park_kind = .wait;
    return abi.TKY_CORO_SUSPENDED;
}

pub export fn tky_coro_park_queue_offer(
    ctx: *abi.TkyFiberCtx,
    qv: abi.TkyVal,
    v: abi.TkyVal,
    _: i32,
    _: *abi.TkyCoroFrame,
    out_status: *c_int,
    out_val: *abi.TkyOutcome,
) callconv(.c) c_int {
    if (v.tag == abi.TKY_TAG_OBJ) rc.tky_promote_shared_val(v);
    const q: *TkyQueue = @ptrCast(@alignCast(qv.payload.obj.?));
    q.mu.lock();
    const res = queueTryOfferLocked(q, v);
    const cancelled = if (res.must_wait) abi.isCancelled(ctx) else false;
    q.mu.unlock();
    if (res.evicted.tag == abi.TKY_TAG_OBJ) rc.release(res.evicted);
    if (res.wake_taker) |tf| schedEnqueue(tf);
    if (!res.must_wait) {
        out_status.* = abi.TKY_DONE_OK;
        out_val.value = abi.tkyUnit();
        return abi.TKY_CORO_READY;
    }
    if (cancelled) {
        out_status.* = abi.TKY_DONE_CANCELLED;
        out_val.value = abi.tkyUnit();
        return abi.TKY_CORO_READY;
    }
    const self: *TkyFiber = @ptrCast(@alignCast(ctx.fiber.?));
    self.park_commit_fn = queueOfferParkCommit;
    self.park_arg = .{ .commit_arg = @ptrCast(q) };
    self.park_kind = .wait;
    return abi.TKY_CORO_SUSPENDED;
}

pub export fn tky_coro_park_queue_offer_ex(
    ctx: *abi.TkyFiberCtx,
    qv: abi.TkyVal,
    v: abi.TkyVal,
    _: i32,
    _: *abi.TkyCoroFrame,
    out_status: *c_int,
    out_val: *abi.TkyOutcome,
) callconv(.c) c_int {
    if (v.tag == abi.TKY_TAG_OBJ) rc.tky_promote_shared_val(v);
    const q: *TkyQueue = @ptrCast(@alignCast(qv.payload.obj.?));
    q.mu.lock();
    const res = queueTryOfferLocked(q, v);
    const cancelled = if (res.must_wait) abi.isCancelled(ctx) else false;
    q.mu.unlock();
    if (res.evicted.tag == abi.TKY_TAG_OBJ) rc.release(res.evicted);
    if (res.wake_taker) |tf| schedEnqueue(tf);
    if (!res.must_wait) {
        out_status.* = abi.TKY_DONE_OK;
        out_val.value = abi.tkyInt(res.outcome);
        return abi.TKY_CORO_READY;
    }
    if (cancelled) {
        out_status.* = abi.TKY_DONE_CANCELLED;
        out_val.value = abi.tkyUnit();
        return abi.TKY_CORO_READY;
    }
    const self: *TkyFiber = @ptrCast(@alignCast(ctx.fiber.?));
    self.park_commit_fn = queueOfferParkCommit;
    self.park_arg = .{ .commit_arg = @ptrCast(q) };
    self.park_kind = .wait;
    return abi.TKY_CORO_SUSPENDED;
}

pub export fn tky_coro_park_queue_take(
    ctx: *abi.TkyFiberCtx,
    qv: abi.TkyVal,
    _: i32,
    _: *abi.TkyCoroFrame,
    out_status: *c_int,
    out_val: *abi.TkyOutcome,
) callconv(.c) c_int {
    const q: *TkyQueue = @ptrCast(@alignCast(qv.payload.obj.?));
    q.mu.lock();
    if (q.len > 0) {
        const items = q.items.?;
        const item = items[q.head];
        q.head = incWrap(q.head, q.buf_cap);
        q.len -= 1;
        const offerer = if (q.offer_waiters.head < q.offer_waiters.len) waitlistPopFront(&q.offer_waiters) else null;
        if (offerer) |of| fiberWaitClear(of);
        q.mu.unlock();
        if (offerer) |of| schedEnqueue(of);
        out_status.* = abi.TKY_DONE_OK;
        out_val.value = item;
        return abi.TKY_CORO_READY;
    }
    const cancelled = abi.isCancelled(ctx);
    q.mu.unlock();
    if (cancelled) {
        out_status.* = abi.TKY_DONE_CANCELLED;
        out_val.value = abi.tkyUnit();
        return abi.TKY_CORO_READY;
    }
    const self: *TkyFiber = @ptrCast(@alignCast(ctx.fiber.?));
    self.park_commit_fn = queueTakeParkCommit;
    self.park_arg = .{ .commit_arg = @ptrCast(q) };
    self.park_kind = .wait;
    return abi.TKY_CORO_SUSPENDED;
}

pub export fn tky_coro_park_queue_take_opt(
    ctx: *abi.TkyFiberCtx,
    qv: abi.TkyVal,
    _: i32,
    _: *abi.TkyCoroFrame,
    out_status: *c_int,
    out_val: *abi.TkyOutcome,
) callconv(.c) c_int {
    const q: *TkyQueue = @ptrCast(@alignCast(qv.payload.obj.?));
    q.mu.lock();
    if (q.len > 0) {
        const items = q.items.?;
        const item = items[q.head];
        q.head = incWrap(q.head, q.buf_cap);
        q.len -= 1;
        const offerer = if (q.offer_waiters.head < q.offer_waiters.len) waitlistPopFront(&q.offer_waiters) else null;
        if (offerer) |of| fiberWaitClear(of);
        q.mu.unlock();
        if (offerer) |of| schedEnqueue(of);
        out_status.* = abi.TKY_DONE_OK;
        out_val.value = rc.tky_option_some(item);
        rc.release(item);
        return abi.TKY_CORO_READY;
    }
    if (q.closed) {
        q.mu.unlock();
        out_status.* = abi.TKY_DONE_OK;
        out_val.value = rc.tky_option_none();
        return abi.TKY_CORO_READY;
    }
    const cancelled = abi.isCancelled(ctx);
    q.mu.unlock();
    if (cancelled) {
        out_status.* = abi.TKY_DONE_CANCELLED;
        out_val.value = abi.tkyUnit();
        return abi.TKY_CORO_READY;
    }
    const self: *TkyFiber = @ptrCast(@alignCast(ctx.fiber.?));
    self.park_commit_fn = queueTakeOptParkCommit;
    self.park_arg = .{ .commit_arg = @ptrCast(q) };
    self.park_kind = .wait;
    return abi.TKY_CORO_SUSPENDED;
}

// ============================================================================
// Safepoint & Core Fiber Primitives
// ============================================================================

pub export fn tky_safepoint_slow(ctx: *abi.TkyFiberCtx) callconv(.c) c_int {
    if (abi.isCancelled(ctx)) {
        ctx.fuel = -1;
        return abi.TKY_DONE_CANCELLED;
    }
    if (ctx.fiber == null or @atomicLoad(i32, &shared_state.g_sched.live_fibers, .monotonic) <= 1) {
        ctx.fuel = abi.SINGLE_FIBER_FUEL_BUDGET;
        return abi.TKY_DONE_OK;
    }
    ctx.fuel = abi.FUEL_BUDGET;
    const st = tky_yield_from_safepoint(ctx);
    if (st != abi.TKY_DONE_OK) {
        ctx.fuel = -1;
    }
    return st;
}

pub export fn tky_yield_from_safepoint(ctx: *abi.TkyFiberCtx) callconv(.c) c_int {
    if (abi.isCancelled(ctx)) return abi.TKY_DONE_CANCELLED;
    if (@atomicLoad(i32, &shared_state.g_sched.live_fibers, .monotonic) > 1) {
        _ = std.c.sched_yield();
    }
    if (abi.isCancelled(ctx)) return abi.TKY_DONE_CANCELLED;
    return abi.TKY_DONE_OK;
}

pub export fn tky_rt_safepoint(ctx: *abi.TkyFiberCtx) callconv(.c) c_int {
    if (abi.isCancelled(ctx)) return abi.TKY_DONE_CANCELLED;
    ctx.reductions -= 1;
    if (ctx.reductions <= 0) {
        return tky_yield_from_safepoint(ctx);
    }
    return abi.TKY_DONE_OK;
}

pub export fn tky_fiber_yield_now(ctx: *abi.TkyFiberCtx) callconv(.c) c_int {
    return tky_yield_from_safepoint(ctx);
}

var g_next_fiber_id: u64 = 2;

pub export fn tky_fiber_worker_id(ctx: *abi.TkyFiberCtx) callconv(.c) i64 {
    return @intCast(ctx.worker_id);
}

pub export fn tky_rt_current_fiber_id() callconv(.c) i64 {
    if (currentWorker()) |w| {
        if (w.current) |cur| {
            if (cur.id != 0) return @bitCast(cur.id);
        }
    }
    return 1;
}

pub export fn tky_fiber_current_id(ctx: ?*abi.TkyFiberCtx) callconv(.c) i64 {
    if (ctx) |c| {
        if (c.fiber) |raw| {
            const f: *const TkyFiber = @ptrCast(@alignCast(raw));
            if (f.id != 0) return @bitCast(f.id);
        }
    }
    return tky_rt_current_fiber_id();
}

pub export fn tky_clock_sleep_ms(ctx: *abi.TkyFiberCtx, ms: i64) callconv(.c) c_int {
    if (abi.isCancelled(ctx)) return abi.TKY_DONE_CANCELLED;
    if (ms <= 0) return tky_yield_from_safepoint(ctx);
    const f: *TkyFiber = @ptrCast(@alignCast(ctx.fiber.?));
    const delay_ns = ms *| @as(i64, 1_000_000);
    f.park_arg = .{ .wake_ns = monotonicNowNs() +| delay_ns };
    fiberParkBlocking(f, .timer);
    if (abi.isCancelled(ctx)) return abi.TKY_DONE_CANCELLED;
    return abi.TKY_DONE_OK;
}

fn joinCancelWake(f: *TkyFiber, arg: ?*anyopaque) void {
    const target: *TkyFiber = @ptrCast(@alignCast(arg.?));
    const jl = joinLock(target);
    mutexLock(jl);
    var prev: ?*TkyFiber = null;
    var cur = target.waiter;
    var removed = false;
    while (cur) |node| {
        if (node == f) {
            if (prev) |p| {
                p.next = node.next;
            } else {
                target.waiter = node.next;
            }
            node.next = null;
            removed = true;
            break;
        }
        prev = node;
        cur = node.next;
    }
    mutexUnlock(jl);
    if (removed) schedEnqueue(f);
}

fn parkJoinCommit(f: *TkyFiber, target: *TkyFiber, interruptible: bool) void {
    f.park_arg.join_target = null;
    const jl = joinLock(target);
    mutexLock(jl);
    if (fiberFinished(target) or (interruptible and !fiberWaitSetFiberIfNotCancelled(f, joinCancelWake, target))) {
        mutexUnlock(jl);
        schedEnqueue(f);
        return;
    }
    f.next = target.waiter;
    target.waiter = f;
    mutexUnlock(jl);
}

fn fiberJoinRaw(ctx: *abi.TkyFiberCtx, target: *TkyFiber) void {
    const self: *TkyFiber = @ptrCast(@alignCast(ctx.fiber.?));
    while (!fiberFinished(target)) {
        if (abi.isCancelled(ctx)) return;
        self.park_arg = .{ .join_target = target };
        fiberParkBlocking(self, .join);
    }
}

fn fiberJoinUninterruptible(ctx: *abi.TkyFiberCtx, target: *TkyFiber) void {
    const self: *TkyFiber = @ptrCast(@alignCast(ctx.fiber.?));
    while (!fiberFinished(target)) {
        self.park_arg = .{ .join_target = target };
        fiberParkBlocking(self, .join_uninterruptible);
    }
}

pub fn fiberJoinChildrenStructured(ctx: *abi.TkyFiberCtx, children: []const *TkyFiber) void {
    var cancelled_children = false;
    for (children) |child| {
        while (!fiberFinished(child)) {
            if (!cancelled_children and abi.isCancelled(ctx)) {
                cancelled_children = true;
                for (children) |c| fiberCancel(c);
            }
            if (cancelled_children) {
                fiberJoinUninterruptible(ctx, child);
            } else {
                const self: *TkyFiber = @ptrCast(@alignCast(ctx.fiber.?));
                self.park_arg = .{ .join_target = child };
                fiberParkBlocking(self, .join);
            }
        }
    }
}

const TkyFiberHandle = struct {
    hdr: abi.TkyObjHeader = .{},
    fiber: ?*TkyFiber = null,
    joined: bool = false,
};

fn fiberHandleDrop(obj: ?*abi.TkyObjHeader) callconv(.c) void {
    const hdr = obj orelse return;
    const h: *TkyFiberHandle = @ptrCast(@alignCast(hdr));
    if (h.fiber) |fiber| {
        fiberUnref(fiber);
        h.fiber = null;
    }
}

pub export fn tky_fiber_fork(
    ctx: *abi.TkyFiberCtx,
    env: ?*const abi.TkyEnv,
    thunk: abi.TkyVal,
    out: *abi.TkyOutcome,
) callconv(.c) c_int {
    const parent: *TkyFiber = @ptrCast(@alignCast(ctx.fiber.?));
    const child = fiberCreateFromThunk(thunk, env, fiberEnvHint(parent, env), ctx);
    const h: *TkyFiberHandle = @ptrCast(@alignCast(rc.allocObj(
        @sizeOf(TkyFiberHandle),
        abi.TKY_OBJ_FIBER,
        0,
        fiberHandleDrop,
    )));
    h.fiber = child;
    h.joined = false;
    schedEnqueue(child);
    out.value = abi.tkyObj(&h.hdr);
    return abi.TKY_DONE_OK;
}

pub export fn tky_fiber_join(
    ctx: *abi.TkyFiberCtx,
    fiber_val: abi.TkyVal,
    out: *abi.TkyOutcome,
) callconv(.c) c_int {
    const h: *TkyFiberHandle = @ptrCast(@alignCast(fiber_val.payload.obj.?));
    const target = h.fiber.?;
    fiberJoinRaw(ctx, target);
    if (fiberFinished(target)) {
        out.value = rc.retain(target.outcome.value);
        return target.status;
    }
    const jl = joinLock(target);
    mutexLock(jl);
    if (!fiberFinished(target)) {
        mutexUnlock(jl);
        out.value = abi.tkyUnit();
        return abi.TKY_DONE_CANCELLED;
    }
    out.value = rc.retain(target.outcome.value);
    const status = target.status;
    mutexUnlock(jl);
    return status;
}
