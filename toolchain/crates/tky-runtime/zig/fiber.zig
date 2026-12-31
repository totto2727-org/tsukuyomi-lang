const std = @import("std");
const builtin = @import("builtin");
const abi = @import("abi.zig");
const rc = @import("rc.zig");
const os = @import("os.zig");
const collections = @import("collections.zig");

// ============================================================================
// Pure Stackless M:N Fiber Scheduler & Sync Primitives
// ============================================================================

extern "c" fn pthread_mutex_init(mutex: *std.c.pthread_mutex_t, attr: ?*const anyopaque) callconv(.c) c_int;
extern "c" fn pthread_cond_init(cond: *std.c.pthread_cond_t, attr: ?*const anyopaque) callconv(.c) c_int;
extern "c" fn pthread_equal(t1: std.c.pthread_t, t2: std.c.pthread_t) callconv(.c) c_int;
extern "c" fn signal(sig: c_int, handler: usize) callconv(.c) usize;

const darwin_main_np = if (builtin.os.tag.isDarwin()) struct {
    extern "c" fn pthread_main_np() callconv(.c) c_int;
} else struct {};

pub const TkyMainThreadFn = *const fn (?*anyopaque) callconv(.c) void;

const TkyMainThreadTask = struct {
    func: TkyMainThreadFn,
    arg: ?*anyopaque,
    done: bool = false,
    aborted: bool = false,
    cv: std.c.pthread_cond_t = std.c.PTHREAD_COND_INITIALIZER,
    next: ?*TkyMainThreadTask = null,
};

const SIG_IGN: usize = 1;
const MAX_WORKERS: usize = 128;
pub const MAX_BLOCKING_THREADS: usize = 64;
const LOCK_STRIPES: usize = 64;
const STEAL_BATCH_MAX: usize = 32;

pub inline fn mutexInit(mu: *std.c.pthread_mutex_t) void {
    mu.* = std.c.PTHREAD_MUTEX_INITIALIZER;
    _ = pthread_mutex_init(mu, null);
}

pub inline fn mutexDestroy(mu: *std.c.pthread_mutex_t) void {
    _ = std.c.pthread_mutex_destroy(mu);
}

pub inline fn mutexLock(mu: *std.c.pthread_mutex_t) void {
    _ = std.c.pthread_mutex_lock(mu);
}

pub inline fn mutexUnlock(mu: *std.c.pthread_mutex_t) void {
    _ = std.c.pthread_mutex_unlock(mu);
}

pub inline fn condInit(cv: *std.c.pthread_cond_t) void {
    cv.* = std.c.PTHREAD_COND_INITIALIZER;
    _ = pthread_cond_init(cv, null);
}

pub inline fn condDestroy(cv: *std.c.pthread_cond_t) void {
    _ = std.c.pthread_cond_destroy(cv);
}

pub inline fn condWait(cv: *std.c.pthread_cond_t, mu: *std.c.pthread_mutex_t) void {
    _ = std.c.pthread_cond_wait(cv, mu);
}

inline fn condTimedWait(cv: *std.c.pthread_cond_t, mu: *std.c.pthread_mutex_t, abstime: *const std.c.timespec) void {
    _ = std.c.pthread_cond_timedwait(cv, mu, abstime);
}

pub inline fn condSignal(cv: *std.c.pthread_cond_t) void {
    _ = std.c.pthread_cond_signal(cv);
}

pub inline fn condBroadcast(cv: *std.c.pthread_cond_t) void {
    _ = std.c.pthread_cond_broadcast(cv);
}

const Once = struct {
    mu: std.c.pthread_mutex_t = std.c.PTHREAD_MUTEX_INITIALIZER,
    done: u8 = 0,

    pub fn call(self: *Once, comptime func: fn () void) void {
        if (@atomicLoad(u8, &self.done, .acquire) != 0) return;
        mutexLock(&self.mu);
        defer mutexUnlock(&self.mu);
        if (@atomicLoad(u8, &self.done, .monotonic) == 0) {
            func();
            @atomicStore(u8, &self.done, 1, .release);
        }
    }
};

pub fn fatalWrite(msg: []const u8) noreturn {
    _ = std.c.write(2, msg.ptr, msg.len);
    std.c.abort();
}

fn parseEnvLong(name: [*:0]const u8) ?i64 {
    const raw = std.c.getenv(name) orelse return null;
    if (raw[0] == 0) return null;
    return @intCast(std.c.strtol(@ptrCast(raw), null, 10));
}

fn envIsOne(name: [*:0]const u8) bool {
    const raw = std.c.getenv(name) orelse return false;
    return raw[0] == '1' and raw[1] == 0;
}

// ============================================================================
// Core Scheduler Types & Striped Fiber Locks
// ============================================================================

pub const ParkKind = enum(u8) {
    none = 0,
    requeue = 1,
    timer = 2,
    join = 3,
    done = 4,
    wait = 5,
    preempt = 6,
    join_uninterruptible = 7,
};

const WaitWakeKind = enum(u8) {
    none = 0,
    obj = 1,
    task = 2,
    fiber = 3,
};

const ParkArg = extern union {
    wake_ns: i64,
    join_target: ?*TkyFiber,
    commit_arg: ?*anyopaque,
};

pub const NativeFiberFn = *const fn (
    ?*abi.TkyFiberCtx,
    ?*const abi.TkyEnv,
    ?*anyopaque,
    ?*abi.TkyOutcome,
) callconv(.c) c_int;

const ParkCommitFn = *const fn (*TkyFiber, ?*anyopaque) void;
pub const WaitWakeFn = *const fn (*TkyFiber, ?*anyopaque) void;

pub const TkyZipGroup = struct {
    mu: std.c.pthread_mutex_t = std.c.PTHREAD_MUTEX_INITIALIZER,
    refs: u32 = 0,
    count: u32 = 0,
    fibers: ?[*]?*TkyFiber = null,
    is_race: bool = false,
    winner: i32 = 0,
};

pub const SyncParkWait = struct {
    mu: std.c.pthread_mutex_t = std.c.PTHREAD_MUTEX_INITIALIZER,
    cv: std.c.pthread_cond_t = std.c.PTHREAD_COND_INITIALIZER,
    ready: bool = false,
    is_main_thread: bool = false,
};

// Compact fiber descriptor (<= 160 bytes on 64-bit).
// Env is externalized so 100k–1M stackless fibers stay tiny.
pub const TkyFiber = struct {
    ctx: abi.TkyFiberCtx = .{},
    outcome: abi.TkyOutcome = .{},
    shared_env: ?*abi.TkySharedEnv = null,
    top_frame: ?*abi.TkyCoroFrame = null,
    sync_wait: ?*SyncParkWait = null,
    park_arg: ParkArg = .{ .wake_ns = 0 },
    park_commit_fn: ?ParkCommitFn = null,
    wait_wake_fn: ?WaitWakeFn = null,
    wait_wake_ptr: ?*anyopaque = null,
    waiter: ?*TkyFiber = null,
    zip_group: ?*TkyZipGroup = null,
    next: ?*TkyFiber = null,
    id: u64 = 0,
    status: c_int = abi.TKY_DONE_OK,
    // Bit 31 (FIBER_FINISHED_BIT) marks completion; bits 0..30 hold the refcount (FIBER_REF_MASK).
    // Published together with releasing the worker reference under joinLock(f).
    refs: u32 = 0,
    jobs: u16 = 0,
    park_kind: ParkKind = .none,
    wait_wake_kind: WaitWakeKind = .none,
    is_main: bool = false,
};

comptime {
    std.debug.assert(@sizeOf(TkyFiber) <= 160);
}

pub var g_striped_locks_once: Once = .{};
var g_wait_locks: [LOCK_STRIPES]std.c.pthread_mutex_t = @splat(std.c.PTHREAD_MUTEX_INITIALIZER);
var g_join_locks: [LOCK_STRIPES]std.c.pthread_mutex_t = @splat(std.c.PTHREAD_MUTEX_INITIALIZER);

pub fn initStripedLocks() void {
    for (&g_wait_locks) |*mu| mutexInit(mu);
    for (&g_join_locks) |*mu| mutexInit(mu);
}

inline fn fiberStripe(f: *const TkyFiber) usize {
    return (@intFromPtr(f) >> 7) & (LOCK_STRIPES - 1);
}

// Strict lock hierarchy:
//   run_mu -> worker.local_mu
//   primitive.mu -> waitLock(f)
//   joinLock(f) -> waitLock(waiter)
//   spare_mu is a leaf lock (serializes spawnSpareWorkerLocked)
pub inline fn waitLock(f: *const TkyFiber) *std.c.pthread_mutex_t {
    return &g_wait_locks[fiberStripe(f)];
}

pub inline fn joinLock(f: *const TkyFiber) *std.c.pthread_mutex_t {
    return &g_join_locks[fiberStripe(f)];
}

pub const TkyWorker = struct {
    id: i32 = 0,
    current: ?*TkyFiber = null,
    local_mu: std.c.pthread_mutex_t = std.c.PTHREAD_MUTEX_INITIALIZER,
    local_head: ?*TkyFiber = null,
    local_tail: ?*TkyFiber = null,
    local_len: u32 = 0,
};

const TkyTimerItem = struct {
    wake_ns: i64 = 0,
    fiber: *TkyFiber,
};

const TkyScheduler = struct {
    // Global runnable FIFO queue
    run_mu: std.c.pthread_mutex_t = std.c.PTHREAD_MUTEX_INITIALIZER,
    run_cv: std.c.pthread_cond_t = std.c.PTHREAD_COND_INITIALIZER,
    run_head: ?*TkyFiber = null,
    run_tail: ?*TkyFiber = null,
    global_len: u32 = 0,
    idle_workers: u32 = 0,

    // Worker registry for work stealing (slots 0..active_worker_slots)
    all_workers: [MAX_WORKERS]?*TkyWorker = @splat(null),
    workers_buf: ?[*]TkyWorker = null,
    tids_buf: ?[*]std.c.pthread_t = null,
    worker_cap: usize = 0,
    active_worker_slots: usize = 0,
    worker_stack_size: usize = 0,
    ffi_handoff_ns: i64 = 0,
    spare_mu: std.c.pthread_mutex_t = std.c.PTHREAD_MUTEX_INITIALIZER,

    // Timer min-heap
    timer_mu: std.c.pthread_mutex_t = std.c.PTHREAD_MUTEX_INITIALIZER,
    timer_cv: std.c.pthread_cond_t = std.c.PTHREAD_COND_INITIALIZER,
    timers: ?[*]TkyTimerItem = null,
    timer_len: usize = 0,
    timer_cap: usize = 0,
    timer_cancel_gen: u64 = 0,

    // Dedicated lazy OS thread pool for @fiber.blocking
    blk_mu: std.c.pthread_mutex_t = std.c.PTHREAD_MUTEX_INITIALIZER,
    blk_cv: std.c.pthread_cond_t = std.c.PTHREAD_COND_INITIALIZER,
    blk_head: ?*TkyBlockingTask = null,
    blk_tail: ?*TkyBlockingTask = null,
    blk_total_threads: u32 = 0,
    blk_idle_threads: u32 = 0,
    blk_tids: [MAX_BLOCKING_THREADS]std.c.pthread_t = undefined,

    // OS thread-0 service loop for GUI/AppKit main-thread trampolines
    main_mu: std.c.pthread_mutex_t = std.c.PTHREAD_MUTEX_INITIALIZER,
    main_cv: std.c.pthread_cond_t = std.c.PTHREAD_COND_INITIALIZER,
    main_head: ?*TkyMainThreadTask = null,
    main_tail: ?*TkyMainThreadTask = null,
    main_loop_active: u8 = 0,
    main_ran_task: bool = false,
    main_tid: std.c.pthread_t = undefined,
    main_tid_valid: u8 = 0,

    shutdown: u8 = 0,
    pool_started: u8 = 0,
    pool_timer_started: bool = false,
    pool_start_mu: std.c.pthread_mutex_t = std.c.PTHREAD_MUTEX_INITIALIZER,
    timer_tid: std.c.pthread_t = undefined,
    live_fibers: i32 = 0,
    num_workers: c_int = 0,
};

var g_page_size_once: Once = .{};
var g_fiber_page_size: usize = 4096;

pub var g_worker_key: std.c.pthread_key_t = undefined;
var g_worker_key_once: Once = .{};
var g_worker_key_ready: u8 = 0;

pub var g_stackless_spawned: i64 = 0;
var g_ffi_handoff_count: i64 = 0;

var g_ffi_slots: ?[*]abi.TkyFfiSlot = null;
var g_ffi_slots_cap: usize = 0;
pub var g_sync_waiters: u32 = 0;
pub export var g_tky_ffi_monitor: u32 align(64) = 0;

pub var g_sched: TkyScheduler = .{};

pub export fn tky_rt_ffi_handoffs() callconv(.c) i64 {
    return @atomicLoad(i64, &g_ffi_handoff_count, .monotonic);
}

fn enterFfiSlot(wid: u32) void {
    const slots = @atomicLoad(?[*]abi.TkyFfiSlot, &g_ffi_slots, .acquire) orelse return;
    const cap = @atomicLoad(usize, &g_ffi_slots_cap, .monotonic);
    if (wid == 0 or wid >= cap) return;
    const s = &slots[wid];
    const prev = s.depth;
    s.depth = prev +% 1;
    if (prev == 0) {
        const cur = @atomicLoad(u64, &s.seq, .monotonic);
        @atomicStore(u64, &s.seq, cur +% 1, .monotonic);
    }
}

fn exitFfiSlot(wid: u32) void {
    const slots = @atomicLoad(?[*]abi.TkyFfiSlot, &g_ffi_slots, .acquire) orelse return;
    const cap = @atomicLoad(usize, &g_ffi_slots_cap, .monotonic);
    if (wid == 0 or wid >= cap) return;
    const s = &slots[wid];
    if (s.depth == 0) return;
    const next = s.depth - 1;
    s.depth = next;
    if (next == 0) {
        const cur = @atomicLoad(u64, &s.seq, .monotonic);
        @atomicStore(u64, &s.seq, cur +% 1, .monotonic);
        if (@atomicLoad(u32, &s.handoff, .acquire) != 0) {
            @atomicStore(u32, &s.handoff, 0, .release);
        }
    }
}

pub export fn tky_rt_enter_ffi_slow(ctx: ?*abi.TkyFiberCtx) callconv(.c) void {
    const c = ctx orelse return;
    enterFfiSlot(@bitCast(c.worker_id));
}

pub export fn tky_rt_exit_ffi_slow(ctx: ?*abi.TkyFiberCtx) callconv(.c) void {
    const c = ctx orelse return;
    exitFfiSlot(@bitCast(c.worker_id));
}

pub fn enterFfiCurrent() void {
    const w = currentWorker() orelse return;
    enterFfiSlot(@bitCast(w.id));
}

pub fn exitFfiCurrent() void {
    const w = currentWorker() orelse return;
    exitFfiSlot(@bitCast(w.id));
}

pub export fn tky_rt_stackless_fibers_spawned() callconv(.c) i64 {
    return @atomicLoad(i64, &g_stackless_spawned, .monotonic);
}

const SC_NPROCESSORS_ONLN: c_int = if (builtin.os.tag.isDarwin())
    58
else if (builtin.abi.isAndroid())
    97
else
    84;

fn initPageSize() void {
    const sc_page = std.c.sysconf(@backingInt(std.c._SC.PAGESIZE));
    const page_size: usize = if (sc_page > 0) @intCast(sc_page) else 4096;
    g_fiber_page_size = if (page_size == 0) 4096 else page_size;
}

fn initWorkerKey() void {
    _ = std.c.pthread_key_create(&g_worker_key, null);
    @atomicStore(u8, &g_worker_key_ready, 1, .release);
}

pub noinline fn currentWorker() ?*TkyWorker {
    if (@atomicLoad(u8, &g_worker_key_ready, .acquire) == 0) return null;
    const raw = std.c.pthread_getspecific(g_worker_key) orelse return null;
    return @ptrCast(@alignCast(raw));
}

pub fn monotonicNowNs() i64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(std.c.CLOCK.MONOTONIC, &ts);
    return @as(i64, @intCast(ts.sec)) * 1_000_000_000 + @as(i64, @intCast(ts.nsec));
}

pub export fn tky_clock_now_ms() callconv(.c) i64 {
    return @divTrunc(monotonicNowNs(), 1_000_000);
}

pub export fn tky_clock_mono_ns() callconv(.c) i64 {
    return monotonicNowNs();
}

pub fn zipGroupUnref(g_opt: ?*TkyZipGroup) void {
    const g = g_opt orelse return;
    if (@atomicRmw(u32, &g.refs, .Sub, 1, .acq_rel) == 1) {
        mutexDestroy(&g.mu);
        if (g.fibers) |fibers| std.c.free(@ptrCast(fibers));
        std.c.free(@ptrCast(g));
    }
}

fn dropCoroStack(top: ?*abi.TkyCoroFrame) void {
    var cur = top;
    while (cur) |frame| {
        const parent = frame.parent;
        frame.drop_fn(frame);
        cur = parent;
    }
}

pub const FIBER_FINISHED_BIT: u32 = 0x8000_0000;
pub const FIBER_REF_MASK: u32 = 0x7fff_ffff;

pub inline fn fiberFinished(target: *const TkyFiber) bool {
    return (@atomicLoad(u32, &target.refs, .acquire) & FIBER_FINISHED_BIT) != 0;
}

pub fn fiberRetain(f: *TkyFiber) *TkyFiber {
    _ = @atomicRmw(u32, &f.refs, .Add, 1, .monotonic);
    return f;
}

pub fn releaseWakeHook(kind: WaitWakeKind, ptr: ?*anyopaque) void {
    const p = ptr orelse return;
    switch (kind) {
        .obj => rc.releaseObj(@ptrCast(@alignCast(p))),
        .task => blockingTaskUnref(@ptrCast(@alignCast(p))),
        .fiber => fiberUnref(@ptrCast(@alignCast(p))),
        .none => {},
    }
}

pub fn fiberDestroy(f: *TkyFiber) void {
    if (f.top_frame) |top| {
        f.top_frame = null;
        dropCoroStack(top);
    }
    if (f.shared_env) |se| {
        f.shared_env = null;
        rc.tky_shared_env_unref(se);
    }
    rc.release(f.outcome.value);
    f.outcome.value = abi.tkyUnit();
    const wk = f.wait_wake_kind;
    const wp = f.wait_wake_ptr;
    f.wait_wake_kind = .none;
    f.wait_wake_ptr = null;
    releaseWakeHook(wk, wp);
    if (f.is_main) {
        std.c.free(@ptrCast(f));
    } else {
        rc.tky_coro_free(@ptrCast(f), @sizeOf(TkyFiber));
    }
}

// Atomically sets FIBER_FINISHED_BIT and decrements the worker's ref in one RMW
// while holding joinLock(f). Returns true iff the worker held the final reference
// and must call fiberDestroy(f) after releasing joinLock(f).
pub fn fiberMarkFinishedAndUnrefLocked(f: *TkyFiber) bool {
    const prev = @atomicRmw(u32, &f.refs, .Add, FIBER_FINISHED_BIT -% 1, .acq_rel);
    std.debug.assert((prev & FIBER_FINISHED_BIT) == 0);
    std.debug.assert((prev & FIBER_REF_MASK) >= 1);
    return (prev & FIBER_REF_MASK) == 1;
}

pub fn fiberUnref(f_opt: ?*TkyFiber) void {
    const f = f_opt orelse return;
    const prev = @atomicRmw(u32, &f.refs, .Sub, 1, .acq_rel);
    if ((prev & FIBER_REF_MASK) == 1) {
        fiberDestroy(f);
    }
}

// ============================================================================
// Per-Worker Local FIFO Queues, Work Stealing & Batched Global Queue
// ============================================================================

fn workerPushLocal(w: *TkyWorker, f: *TkyFiber) void {
    f.next = null;
    mutexLock(&w.local_mu);
    if (w.local_tail) |tail| {
        tail.next = f;
        w.local_tail = f;
    } else {
        w.local_head = f;
        w.local_tail = f;
    }
    _ = @atomicRmw(u32, &w.local_len, .Add, 1, .seq_cst);
    mutexUnlock(&w.local_mu);
}

pub fn workerPushBatchLocal(w: *TkyWorker, head: *TkyFiber, tail: *TkyFiber, count: u32) void {
    tail.next = null;
    mutexLock(&w.local_mu);
    if (w.local_tail) |old_tail| {
        old_tail.next = head;
        w.local_tail = tail;
    } else {
        w.local_head = head;
        w.local_tail = tail;
    }
    _ = @atomicRmw(u32, &w.local_len, .Add, count, .seq_cst);
    mutexUnlock(&w.local_mu);
}

pub fn workerPopLocal(w: *TkyWorker) ?*TkyFiber {
    if (@atomicLoad(u32, &w.local_len, .acquire) == 0) return null;
    mutexLock(&w.local_mu);
    const f = w.local_head orelse {
        mutexUnlock(&w.local_mu);
        return null;
    };
    w.local_head = f.next;
    if (w.local_head == null) w.local_tail = null;
    f.next = null;
    _ = @atomicRmw(u32, &w.local_len, .Sub, 1, .seq_cst);
    mutexUnlock(&w.local_mu);
    return f;
}

pub fn workerStealFromOthers(self: *TkyWorker, nw: usize, seq_cst_check: bool) ?*TkyFiber {
    if (nw <= 1) return null;
    const start: usize = @as(usize, @intCast(self.id - 1)) % nw;
    var offset: usize = 1;
    while (offset < nw) : (offset += 1) {
        const other = g_sched.all_workers[(start + offset) % nw] orelse continue;
        if (other == self) continue;
        const len_est = if (seq_cst_check)
            @atomicLoad(u32, &other.local_len, .seq_cst)
        else
            @atomicLoad(u32, &other.local_len, .acquire);
        if (len_est == 0) continue;

        mutexLock(&other.local_mu);
        const first = other.local_head orelse {
            mutexUnlock(&other.local_mu);
            continue;
        };
        const cur_len = @atomicLoad(u32, &other.local_len, .monotonic);
        // Steal 1 item directly plus up to half (capped) into our local queue.
        var steal_extras: u32 = 0;
        if (!seq_cst_check and cur_len > 1) {
            const half = cur_len / 2;
            steal_extras = @min(half -| 1, @as(u32, STEAL_BATCH_MAX));
        }

        var extra_head: ?*TkyFiber = null;
        var extra_tail: ?*TkyFiber = null;
        var cur: ?*TkyFiber = first.next;
        first.next = null;
        var taken: u32 = 1;
        var extra_count: u32 = 0;
        while (extra_count < steal_extras) {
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
        other.local_head = cur;
        if (cur == null) other.local_tail = null;
        _ = @atomicRmw(u32, &other.local_len, .Sub, taken, .seq_cst);
        mutexUnlock(&other.local_mu);

        if (extra_head) |eh| {
            workerPushBatchLocal(self, eh, extra_tail.?, extra_count);
            if (@atomicLoad(u32, &g_sched.idle_workers, .seq_cst) > 0) {
                mutexLock(&g_sched.run_mu);
                condSignal(&g_sched.run_cv);
                mutexUnlock(&g_sched.run_mu);
            }
        }
        return first;
    }
    return null;
}

pub fn globalPopBatchWant(cur_len: u32, nw: usize) u32 {
    const nw_u32 = @max(@as(u32, @intCast(nw)), 1);
    if (cur_len <= 2 * nw_u32) return 1;
    return @min(@max(cur_len / nw_u32, 1), @as(u32, STEAL_BATCH_MAX));
}

pub fn globalPop(w: *TkyWorker, nw: usize) ?*TkyFiber {
    if (@atomicLoad(u32, &g_sched.global_len, .acquire) == 0) return null;
    mutexLock(&g_sched.run_mu);
    const first = g_sched.run_head orelse {
        mutexUnlock(&g_sched.run_mu);
        return null;
    };
    const cur_len = @atomicLoad(u32, &g_sched.global_len, .monotonic);
    const want: u32 = globalPopBatchWant(cur_len, nw);
    var extra_head: ?*TkyFiber = null;
    var extra_tail: ?*TkyFiber = null;
    var extra_count: u32 = 0;
    var cur = first.next;
    first.next = null;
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
    g_sched.run_head = cur;
    if (cur == null) g_sched.run_tail = null;
    _ = @atomicRmw(u32, &g_sched.global_len, .Sub, taken, .monotonic);
    mutexUnlock(&g_sched.run_mu);
    if (extra_head) |eh| {
        workerPushBatchLocal(w, eh, extra_tail.?, extra_count);
    }
    return first;
}

fn wakeSyncWaiterIfPresent(f: *TkyFiber) bool {
    const sw = @atomicLoad(?*SyncParkWait, &f.sync_wait, .acquire) orelse return false;
    if (sw.is_main_thread) {
        mutexLock(&g_sched.main_mu);
        sw.ready = true;
        condBroadcast(&g_sched.main_cv);
        mutexUnlock(&g_sched.main_mu);
        return true;
    }
    mutexLock(&sw.mu);
    sw.ready = true;
    condSignal(&sw.cv);
    mutexUnlock(&sw.mu);
    return true;
}

pub fn schedEnqueueBatch(head: *TkyFiber, tail: *TkyFiber, count: u32) void {
    tail.next = null;
    if (@atomicLoad(u32, &g_sync_waiters, .acquire) == 0) {
        mutexLock(&g_sched.run_mu);
        if (g_sched.run_tail) |old_tail| {
            old_tail.next = head;
            g_sched.run_tail = tail;
        } else {
            g_sched.run_head = head;
            g_sched.run_tail = tail;
        }
        _ = @atomicRmw(u32, &g_sched.global_len, .Add, count, .release);
        if (count > 1) {
            condBroadcast(&g_sched.run_cv);
        } else {
            condSignal(&g_sched.run_cv);
        }
        mutexUnlock(&g_sched.run_mu);
        return;
    }
    var rem_head: ?*TkyFiber = null;
    var rem_tail: ?*TkyFiber = null;
    var rem_count: u32 = 0;
    var cur: ?*TkyFiber = head;
    while (cur) |node| {
        const nxt = node.next;
        node.next = null;
        if (!wakeSyncWaiterIfPresent(node)) {
            appendBatch(&rem_head, &rem_tail, &rem_count, node);
        }
        cur = nxt;
    }
    const rh = rem_head orelse return;
    mutexLock(&g_sched.run_mu);
    if (g_sched.run_tail) |old_tail| {
        old_tail.next = rh;
        g_sched.run_tail = rem_tail.?;
    } else {
        g_sched.run_head = rh;
        g_sched.run_tail = rem_tail.?;
    }
    _ = @atomicRmw(u32, &g_sched.global_len, .Add, rem_count, .release);
    if (rem_count > 1) {
        condBroadcast(&g_sched.run_cv);
    } else {
        condSignal(&g_sched.run_cv);
    }
    mutexUnlock(&g_sched.run_mu);
}

pub fn schedEnqueue(f: *TkyFiber) void {
    if (@atomicLoad(u32, &g_sync_waiters, .acquire) != 0 and wakeSyncWaiterIfPresent(f)) return;
    if (currentWorker()) |cw| {
        workerPushLocal(cw, f);
        if (@atomicLoad(u32, &g_sched.idle_workers, .seq_cst) > 0) {
            mutexLock(&g_sched.run_mu);
            condSignal(&g_sched.run_cv);
            mutexUnlock(&g_sched.run_mu);
        }
        return;
    }
    schedEnqueueBatch(f, f, 1);
}

// ============================================================================
// Timer Min-Heap (O(log N) expiry, generation-gated cancel scan)
// ============================================================================

fn timerHeapSiftDownLocked(start_idx: usize) void {
    const timers = g_sched.timers orelse return;
    var idx = start_idx;
    while (true) {
        const left = 2 * idx + 1;
        const right = 2 * idx + 2;
        var smallest = idx;
        if (left < g_sched.timer_len and timers[left].wake_ns < timers[smallest].wake_ns) {
            smallest = left;
        }
        if (right < g_sched.timer_len and timers[right].wake_ns < timers[smallest].wake_ns) {
            smallest = right;
        }
        if (smallest == idx) break;
        const tmp = timers[idx];
        timers[idx] = timers[smallest];
        timers[smallest] = tmp;
        idx = smallest;
    }
}

fn timerHeapPushLocked(wake_ns: i64, f: *TkyFiber) bool {
    if (g_sched.timer_len == g_sched.timer_cap) {
        const new_cap: usize = if (g_sched.timer_cap == 0) 32 else g_sched.timer_cap * 2;
        const raw = rc.xreallocArray(
            if (g_sched.timers) |p| @ptrCast(p) else null,
            new_cap,
            @sizeOf(TkyTimerItem),
            "timer_heap_push_locked",
        );
        g_sched.timers = @ptrCast(@alignCast(raw));
        g_sched.timer_cap = new_cap;
    }
    const timers = g_sched.timers.?;
    var idx = g_sched.timer_len;
    g_sched.timer_len += 1;
    timers[idx] = .{ .wake_ns = wake_ns, .fiber = f };
    while (idx > 0) {
        const parent = (idx - 1) / 2;
        if (timers[parent].wake_ns <= timers[idx].wake_ns) break;
        const tmp = timers[parent];
        timers[parent] = timers[idx];
        timers[idx] = tmp;
        idx = parent;
    }
    return idx == 0;
}

fn timerHeapPopLocked() TkyTimerItem {
    const timers = g_sched.timers.?;
    const top = timers[0];
    g_sched.timer_len -= 1;
    if (g_sched.timer_len > 0) {
        timers[0] = timers[g_sched.timer_len];
        timerHeapSiftDownLocked(0);
    }
    return top;
}

pub fn schedParkTimer(f: *TkyFiber, wake_ns: i64) void {
    ensurePoolStarted();
    mutexLock(&g_sched.timer_mu);
    if (@atomicLoad(u8, &g_sched.shutdown, .acquire) != 0) {
        @atomicStore(u32, &f.ctx.cancelled, 1, .release);
        mutexUnlock(&g_sched.timer_mu);
        schedEnqueue(f);
        return;
    }
    if (abi.isCancelled(&f.ctx)) {
        mutexUnlock(&g_sched.timer_mu);
        schedEnqueue(f);
        return;
    }
    const at_root = timerHeapPushLocked(wake_ns, f);
    if (at_root) {
        condSignal(&g_sched.timer_cv);
    }
    mutexUnlock(&g_sched.timer_mu);
}

pub fn fiberCancel(f_opt: ?*TkyFiber) void {
    const f = f_opt orelse return;
    @atomicStore(u32, &f.ctx.cancelled, 1, .release);
    _ = @atomicRmw(u64, &g_sched.timer_cancel_gen, .Add, 1, .release);

    // Wake timer thread only if timers are queued.
    mutexLock(&g_sched.timer_mu);
    if (g_sched.timer_len > 0) {
        condSignal(&g_sched.timer_cv);
    }
    mutexUnlock(&g_sched.timer_mu);

    // Wake sync-primitive or join waiter if parked (waitLock unlocked before invoking wake_fn).
    const wl = waitLock(f);
    mutexLock(wl);
    const wake_fn = f.wait_wake_fn;
    const wake_kind = f.wait_wake_kind;
    const wake_ptr = f.wait_wake_ptr;
    f.wait_wake_fn = null;
    f.wait_wake_kind = .none;
    f.wait_wake_ptr = null;
    mutexUnlock(wl);
    if (wake_fn) |wfn| {
        wfn(f, wake_ptr);
        releaseWakeHook(wake_kind, wake_ptr);
    } else {
        releaseWakeHook(wake_kind, wake_ptr);
    }
}

pub fn appendBatch(head: *?*TkyFiber, tail: *?*TkyFiber, count: *u32, f: *TkyFiber) void {
    f.next = null;
    if (tail.*) |t| {
        t.next = f;
        tail.* = f;
    } else {
        head.* = f;
        tail.* = f;
    }
    count.* += 1;
}

pub fn spawnSpareWorkerLocked(slot: usize) bool {
    const workers = g_sched.workers_buf orelse return false;
    const tids = g_sched.tids_buf orelse return false;
    if (slot >= g_sched.worker_cap) return false;
    const w = &workers[slot];
    g_sched.all_workers[slot] = w;
    var worker_attr: std.c.pthread_attr_t = undefined;
    const attr_inited = std.c.pthread_attr_init(&worker_attr) == .SUCCESS;
    const have_worker_attr = attr_inited and
        std.c.pthread_attr_setstacksize(&worker_attr, g_sched.worker_stack_size) == .SUCCESS;
    const rc_thr = std.c.pthread_create(
        &tids[slot],
        if (have_worker_attr) &worker_attr else null,
        workerThreadMain,
        @ptrCast(w),
    );
    if (attr_inited) _ = std.c.pthread_attr_destroy(&worker_attr);
    if (rc_thr != .SUCCESS) {
        g_sched.all_workers[slot] = null;
        return false;
    }
    @atomicStore(usize, &g_sched.active_worker_slots, slot + 1, .release);
    return true;
}

fn sysmonCheckFfiStalls(
    now: i64,
    seen_seq: *[MAX_WORKERS + 1]u64,
    seen_since_ns: *[MAX_WORKERS + 1]i64,
) void {
    const active_nw = @atomicLoad(usize, &g_sched.active_worker_slots, .acquire);
    const threshold_ns = if (g_sched.ffi_handoff_ns > 0) g_sched.ffi_handoff_ns else 5_000_000;
    const slots = @atomicLoad(?[*]abi.TkyFfiSlot, &g_ffi_slots, .acquire) orelse return;
    const slots_cap = @atomicLoad(usize, &g_ffi_slots_cap, .monotonic);
    for (0..active_nw) |i| {
        const w = g_sched.all_workers[i] orelse continue;
        const wid: usize = @intCast(w.id);
        if (wid == 0 or wid >= slots_cap) continue;
        const s = &slots[wid];
        const seq = @atomicLoad(u64, &s.seq, .monotonic);
        if ((seq & 1) == 0) {
            seen_seq[wid] = seq;
            seen_since_ns[wid] = 0;
            continue;
        }
        if (seq != seen_seq[wid]) {
            seen_seq[wid] = seq;
            seen_since_ns[wid] = now;
            continue;
        }
        if (now -| seen_since_ns[wid] < threshold_ns) continue;
        if (@atomicLoad(u32, &s.handoff, .acquire) != 0) continue;

        const has_local = @atomicLoad(u32, &w.local_len, .acquire) > 0;
        const has_global_pressure = (@atomicLoad(u32, &g_sched.global_len, .acquire) > 0 and
            @atomicLoad(u32, &g_sched.idle_workers, .acquire) == 0);
        if (!has_local and !has_global_pressure) continue;

        if (has_local) {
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
        @atomicStore(u32, &s.handoff, 1, .release);
        _ = @atomicRmw(i64, &g_ffi_handoff_count, .Add, 1, .monotonic);
        if (@atomicLoad(u8, &g_sched.shutdown, .acquire) == 0) {
            if (@atomicLoad(u32, &g_sched.idle_workers, .acquire) == 0) {
                mutexLock(&g_sched.spare_mu);
                if (@atomicLoad(u8, &g_sched.shutdown, .acquire) == 0 and
                    @atomicLoad(u32, &g_sched.idle_workers, .acquire) == 0)
                {
                    const cur_slots = @atomicLoad(usize, &g_sched.active_worker_slots, .monotonic);
                    _ = spawnSpareWorkerLocked(cur_slots);
                }
                mutexUnlock(&g_sched.spare_mu);
            } else {
                mutexLock(&g_sched.run_mu);
                condBroadcast(&g_sched.run_cv);
                mutexUnlock(&g_sched.run_mu);
            }
        }
    }
}

fn timerThreadMain(_: ?*anyopaque) callconv(.c) ?*anyopaque {
    var last_cancel_gen: u64 = 0;
    var seen_seq: [MAX_WORKERS + 1]u64 = @splat(0);
    var seen_since_ns: [MAX_WORKERS + 1]i64 = @splat(0);
    mutexLock(&g_sched.timer_mu);
    while (@atomicLoad(u8, &g_sched.shutdown, .acquire) == 0) {
        const now = monotonicNowNs();
        var wake_head: ?*TkyFiber = null;
        var wake_tail: ?*TkyFiber = null;
        var wake_count: u32 = 0;

        // Only run linear heap cancel scan when fiberCancel bumped timer_cancel_gen.
        const cur_cancel_gen = @atomicLoad(u64, &g_sched.timer_cancel_gen, .acquire);
        if (cur_cancel_gen != last_cancel_gen) {
            last_cancel_gen = cur_cancel_gen;
            var removed_any = false;
            var i: usize = 0;
            while (i < g_sched.timer_len) {
                const timers = g_sched.timers.?;
                const f = timers[i].fiber;
                if (abi.isCancelled(&f.ctx)) {
                    g_sched.timer_len -= 1;
                    timers[i] = timers[g_sched.timer_len];
                    removed_any = true;
                    appendBatch(&wake_head, &wake_tail, &wake_count, f);
                } else {
                    i += 1;
                }
            }
            if (removed_any and g_sched.timer_len > 1) {
                var h: usize = g_sched.timer_len / 2;
                while (h > 0) : (h -= 1) {
                    timerHeapSiftDownLocked(h - 1);
                }
            }
        }

        while (g_sched.timer_len > 0 and g_sched.timers.?[0].wake_ns <= now) {
            const item = timerHeapPopLocked();
            appendBatch(&wake_head, &wake_tail, &wake_count, item.fiber);
        }

        if (wake_head) |wh| {
            mutexUnlock(&g_sched.timer_mu);
            schedEnqueueBatch(wh, wake_tail.?, wake_count);
            mutexLock(&g_sched.timer_mu);
            continue;
        }

        if (@atomicLoad(u8, &g_sched.shutdown, .acquire) != 0) break;

        const multi_live = @atomicLoad(i32, &g_sched.live_fibers, .acquire) > 1;
        if (multi_live) {
            mutexUnlock(&g_sched.timer_mu);
            sysmonCheckFfiStalls(now, &seen_seq, &seen_since_ns);
            mutexLock(&g_sched.timer_mu);
            if (@atomicLoad(u8, &g_sched.shutdown, .acquire) != 0) break;
        }

        if (g_sched.timer_len == 0 and !multi_live) {
            condWait(&g_sched.timer_cv, &g_sched.timer_mu);
        } else {
            var wait_ns: i64 = 2_000_000;
            if (g_sched.timer_len > 0) {
                const timer_wait = g_sched.timers.?[0].wake_ns -| now;
                wait_ns = if (multi_live) @min(timer_wait, 2_000_000) else timer_wait;
            }
            if (wait_ns < 0) wait_ns = 0;
            var rt: std.c.timespec = undefined;
            _ = std.c.clock_gettime(std.c.CLOCK.REALTIME, &rt);
            const add_sec = @divTrunc(wait_ns, 1_000_000_000);
            const add_nsec = @rem(wait_ns, 1_000_000_000);
            var nsec = @as(i64, @intCast(rt.nsec)) + add_nsec;
            var sec_inc = add_sec;
            if (nsec >= 1_000_000_000) {
                nsec -= 1_000_000_000;
                sec_inc += 1;
            }
            const max_sec: i64 = @intCast(std.math.maxInt(@TypeOf(rt.sec)));
            const cur_sec: i64 = @intCast(rt.sec);
            rt.sec = if (sec_inc > max_sec - cur_sec)
                std.math.maxInt(@TypeOf(rt.sec))
            else
                @intCast(cur_sec + sec_inc);
            rt.nsec = @intCast(nsec);
            condTimedWait(&g_sched.timer_cv, &g_sched.timer_mu, &rt);
        }
    }
    var drain_head: ?*TkyFiber = null;
    var drain_tail: ?*TkyFiber = null;
    var drain_count: u32 = 0;
    while (g_sched.timer_len > 0) {
        const item = timerHeapPopLocked();
        @atomicStore(u32, &item.fiber.ctx.cancelled, 1, .release);
        appendBatch(&drain_head, &drain_tail, &drain_count, item.fiber);
    }
    mutexUnlock(&g_sched.timer_mu);
    if (drain_head) |dh| {
        schedEnqueueBatch(dh, drain_tail.?, drain_count);
    }
    return null;
}

// ============================================================================
// Runtime Startup, Worker Count & Shutdown
// ============================================================================

fn detectWorkerCount() c_int {
    const raw_opt = blk: {
        if (std.c.getenv("TKY_FIBER_WORKERS")) |w| {
            if (w[0] != 0) break :blk w;
        }
        if (std.c.getenv("TKY_WORKERS")) |w| {
            if (w[0] != 0) break :blk w;
        }
        break :blk null;
    };
    if (raw_opt) |raw| {
        const n = std.c.strtol(@ptrCast(raw), null, 10);
        if (n >= 1 and n <= MAX_WORKERS) return @intCast(n);
    }
    const ncpu = std.c.sysconf(SC_NPROCESSORS_ONLN);
    if (ncpu <= 0) return 4;
    if (ncpu < 4) return 4;
    if (ncpu > 16) return 16;
    return @intCast(ncpu);
}

pub export fn tky_rt_worker_count() callconv(.c) i64 {
    return if (g_sched.num_workers > 0) @intCast(g_sched.num_workers) else 1;
}

pub export fn tky_sys_jobs() callconv(.c) i64 {
    if (currentWorker()) |w| {
        if (w.current) |cur| return @intCast(cur.jobs);
    }
    return tky_rt_worker_count();
}

pub export fn tky_proc_set_jobs(requested: i64) callconv(.c) void {
    const limit = tky_rt_worker_count();
    if (currentWorker()) |w| {
        if (w.current) |cur| {
            cur.jobs = if (requested > 0 and requested < limit) @intCast(requested) else @intCast(limit);
        }
    }
}

pub export fn tky_rt_is_os_main_thread() callconv(.c) bool {
    if (@atomicLoad(u8, &g_sched.main_tid_valid, .acquire) != 0) {
        return pthread_equal(std.c.pthread_self(), g_sched.main_tid) != 0;
    }
    if (comptime builtin.os.tag.isDarwin()) {
        return darwin_main_np.pthread_main_np() != 0;
    }
    return false;
}

pub export fn tky_rt_run_on_main_thread(func_opt: ?TkyMainThreadFn, arg: ?*anyopaque) callconv(.c) c_int {
    const func = func_opt orelse return -1;
    if (tky_rt_is_os_main_thread()) {
        if (isPoolStarted()) {
            enterFfiCurrent();
            defer exitFfiCurrent();
            func(arg);
            return 0;
        }
        func(arg);
        return 0;
    }
    if (@atomicLoad(u8, &g_sched.main_loop_active, .acquire) == 0) {
        return -1;
    }

    enterFfiCurrent();
    defer exitFfiCurrent();

    var task: TkyMainThreadTask = .{
        .func = func,
        .arg = arg,
    };
    condInit(&task.cv);
    defer condDestroy(&task.cv);

    mutexLock(&g_sched.main_mu);
    if (@atomicLoad(u8, &g_sched.main_loop_active, .acquire) == 0 or
        @atomicLoad(u8, &g_sched.shutdown, .acquire) != 0)
    {
        mutexUnlock(&g_sched.main_mu);
        return -1;
    }
    if (g_sched.main_tail) |tail| {
        tail.next = &task;
    } else {
        g_sched.main_head = &task;
    }
    g_sched.main_tail = &task;
    condSignal(&g_sched.main_cv);
    while (!task.done) {
        condWait(&task.cv, &g_sched.main_mu);
    }
    const aborted = task.aborted;
    mutexUnlock(&g_sched.main_mu);
    return if (aborted) -1 else 0;
}

pub export fn tky_runtime_run(entry: abi.TkyMainFn) callconv(.c) c_int {
    return runtimeRunImpl(entry, null);
}

pub export fn tky_runtime_run_coro(entry_create: abi.TkyMainCoroCreateFn) callconv(.c) c_int {
    return runtimeRunImpl(null, entry_create);
}

pub fn isPoolStarted() bool {
    return @atomicLoad(u8, &g_sched.pool_started, .acquire) != 0;
}

fn startPoolLocked() void {
    g_striped_locks_once.call(initStripedLocks);

    const nw: usize = @intCast(g_sched.num_workers);
    const cap_workers = g_sched.worker_cap;
    const workers = g_sched.workers_buf.?;
    const tids = g_sched.tids_buf.?;

    const slots: [*]abi.TkyFfiSlot = @ptrCast(@alignCast(rc.xcalloc(cap_workers + 1, @sizeOf(abi.TkyFfiSlot), "tky_ffi_slots").?));
    @atomicStore(usize, &g_ffi_slots_cap, cap_workers + 1, .monotonic);
    @atomicStore(?[*]abi.TkyFfiSlot, &g_ffi_slots, slots, .release);

    for (1..cap_workers) |i| {
        mutexInit(&workers[i].local_mu);
    }
    for (1..nw) |i| {
        g_sched.all_workers[i] = &workers[i];
    }
    @atomicStore(usize, &g_sched.active_worker_slots, nw, .release);

    const WORKER_MIN_STACK_BYTES: usize = 8 * 1024 * 1024;
    g_page_size_once.call(initPageSize);
    const default_worker_stack: usize = if (builtin.sanitize_thread)
        16 * 1024 * 1024
    else
        64 * 1024 * 1024;
    const raw_worker_stack: usize = blk: {
        if (parseEnvLong("TKY_MAIN_STACK_MB")) |mb| {
            if (mb >= 8 and mb <= 1024) break :blk @as(usize, @intCast(mb)) * 1024 * 1024;
        }
        break :blk @max(WORKER_MIN_STACK_BYTES, default_worker_stack);
    };
    const worker_stack_size: usize =
        ((raw_worker_stack + g_fiber_page_size - 1) / g_fiber_page_size) * g_fiber_page_size;
    g_sched.worker_stack_size = worker_stack_size;

    if (std.c.pthread_create(&g_sched.timer_tid, null, timerThreadMain, null) != .SUCCESS) {
        fatalWrite("tky_rt: failed to create timer thread\n");
    }
    g_sched.pool_timer_started = true;

    if (nw > 1) {
        var worker_attr: std.c.pthread_attr_t = undefined;
        const attr_inited = std.c.pthread_attr_init(&worker_attr) == .SUCCESS;
        var chosen_stack = worker_stack_size;
        var have_worker_attr = false;
        if (attr_inited) {
            const fallbacks = [_]usize{ worker_stack_size, 64 * 1024 * 1024, 32 * 1024 * 1024, 16 * 1024 * 1024, 8 * 1024 * 1024 };
            for (fallbacks) |cand| {
                if (cand <= worker_stack_size and std.c.pthread_attr_setstacksize(&worker_attr, cand) == .SUCCESS) {
                    chosen_stack = cand;
                    have_worker_attr = true;
                    break;
                }
            }
        }
        g_sched.worker_stack_size = chosen_stack;
        for (1..nw) |i| {
            if (std.c.pthread_create(
                &tids[i],
                if (have_worker_attr) &worker_attr else null,
                workerThreadMain,
                @ptrCast(&workers[i]),
            ) != .SUCCESS) {
                fatalWrite("tky_rt: failed to create worker thread\n");
            }
        }
        if (attr_inited) {
            _ = std.c.pthread_attr_destroy(&worker_attr);
        }
    }
}

fn drainMainThreadTasksNonBlocking() void {
    mutexLock(&g_sched.main_mu);
    while (g_sched.main_head) |task| {
        g_sched.main_head = task.next;
        if (g_sched.main_head == null) {
            g_sched.main_tail = null;
        }
        task.next = null;
        mutexUnlock(&g_sched.main_mu);
        g_sched.main_ran_task = true;
        task.func(task.arg);
        mutexLock(&g_sched.main_mu);
        task.done = true;
        condSignal(&task.cv);
    }
    mutexUnlock(&g_sched.main_mu);
}

pub fn waitSyncParkOnMainThread(sw: *SyncParkWait) void {
    mutexLock(&g_sched.main_mu);
    while (true) {
        if (g_sched.main_head) |task| {
            g_sched.main_head = task.next;
            if (g_sched.main_head == null) {
                g_sched.main_tail = null;
            }
            task.next = null;
            mutexUnlock(&g_sched.main_mu);
            g_sched.main_ran_task = true;
            task.func(task.arg);
            mutexLock(&g_sched.main_mu);
            task.done = true;
            condSignal(&task.cv);
            continue;
        }
        if (sw.ready) {
            break;
        }
        condWait(&g_sched.main_cv, &g_sched.main_mu);
    }
    mutexUnlock(&g_sched.main_mu);
}

fn runMainThreadServiceLoop() void {
    // Service OS thread-0 callbacks until the main fiber triggers shutdown.
    mutexLock(&g_sched.main_mu);
    while (true) {
        if (g_sched.main_head) |task| {
            g_sched.main_head = task.next;
            if (g_sched.main_head == null) {
                g_sched.main_tail = null;
            }
            task.next = null;
            mutexUnlock(&g_sched.main_mu);
            g_sched.main_ran_task = true;
            task.func(task.arg);
            mutexLock(&g_sched.main_mu);
            task.done = true;
            condSignal(&task.cv);
            continue;
        }
        if (@atomicLoad(u8, &g_sched.shutdown, .acquire) != 0) {
            @atomicStore(u8, &g_sched.main_loop_active, 0, .release);
            break;
        }
        condWait(&g_sched.main_cv, &g_sched.main_mu);
    }
    while (g_sched.main_head) |aborted_task| {
        g_sched.main_head = aborted_task.next;
        aborted_task.next = null;
        aborted_task.aborted = true;
        aborted_task.done = true;
        condSignal(&aborted_task.cv);
    }
    g_sched.main_tail = null;
    mutexUnlock(&g_sched.main_mu);
}

fn finishMainThreadLoop() void {
    mutexLock(&g_sched.main_mu);
    @atomicStore(u8, &g_sched.main_loop_active, 0, .release);
    while (g_sched.main_head) |aborted_task| {
        g_sched.main_head = aborted_task.next;
        aborted_task.next = null;
        aborted_task.aborted = true;
        aborted_task.done = true;
        condSignal(&aborted_task.cv);
    }
    g_sched.main_tail = null;
    mutexUnlock(&g_sched.main_mu);
}

fn spawnWorkerZeroThread() void {
    const workers = g_sched.workers_buf.?;
    const tids = g_sched.tids_buf.?;
    var worker_attr: std.c.pthread_attr_t = undefined;
    const attr_inited = std.c.pthread_attr_init(&worker_attr) == .SUCCESS;
    const have_worker_attr = attr_inited and
        std.c.pthread_attr_setstacksize(&worker_attr, g_sched.worker_stack_size) == .SUCCESS;
    const rc_thr = std.c.pthread_create(
        &tids[0],
        if (have_worker_attr) &worker_attr else null,
        workerThreadMain,
        @ptrCast(&workers[0]),
    );
    if (attr_inited) _ = std.c.pthread_attr_destroy(&worker_attr);
    if (rc_thr != .SUCCESS) {
        fatalWrite("tky_rt: failed to create worker thread\n");
    }
}

pub fn ensurePoolStarted() void {
    if (@atomicLoad(u8, &g_sched.pool_started, .acquire) != 0) return;
    mutexLock(&g_sched.pool_start_mu);
    defer mutexUnlock(&g_sched.pool_start_mu);
    if (@atomicLoad(u8, &g_sched.pool_started, .monotonic) != 0) return;
    startPoolLocked();
    @atomicStore(u8, &g_sched.pool_started, 1, .release);
}

fn runtimeRunImpl(entry: ?abi.TkyMainFn, entry_create: ?abi.TkyMainCoroCreateFn) c_int {
    if (builtin.target.os.tag != .windows) {
        _ = signal(@backingInt(std.c.SIG.PIPE), SIG_IGN);
    }
    os.resetRuntimeExitState();
    g_worker_key_once.call(initWorkerKey);

    g_sched = .{};
    @atomicStore(u8, &g_sched.shutdown, 0, .monotonic);
    @atomicStore(u8, &g_sched.pool_started, 0, .monotonic);
    @atomicStore(i32, &g_sched.live_fibers, 0, .monotonic);
    @atomicStore(u32, &g_sched.global_len, 0, .monotonic);
    @atomicStore(u32, &g_sched.idle_workers, 0, .monotonic);
    @atomicStore(u64, &g_sched.timer_cancel_gen, 0, .monotonic);
    mutexInit(&g_sched.run_mu);
    condInit(&g_sched.run_cv);
    mutexInit(&g_sched.timer_mu);
    condInit(&g_sched.timer_cv);
    mutexInit(&g_sched.blk_mu);
    condInit(&g_sched.blk_cv);
    mutexInit(&g_sched.spare_mu);
    mutexInit(&g_sched.pool_start_mu);
    mutexInit(&g_sched.main_mu);
    condInit(&g_sched.main_cv);
    g_sched.main_head = null;
    g_sched.main_tail = null;
    g_sched.main_ran_task = false;
    g_sched.main_tid = std.c.pthread_self();
    @atomicStore(u8, &g_sched.main_tid_valid, 1, .release);
    @atomicStore(u8, &g_sched.main_loop_active, 1, .release);
    g_sched.blk_head = null;
    g_sched.blk_tail = null;
    g_sched.blk_total_threads = 0;
    g_sched.blk_idle_threads = 0;

    @atomicStore(u32, &g_sync_waiters, 0, .monotonic);
    @atomicStore(u32, &g_tky_ffi_monitor, 0, .monotonic);
    g_sched.num_workers = detectWorkerCount();
    const handoff_ms_raw = parseEnvLong("TKY_FFI_HANDOFF_MS") orelse 5;
    const handoff_ms = std.math.clamp(handoff_ms_raw, 2, 10);
    g_sched.ffi_handoff_ns = handoff_ms * 1_000_000;

    const nw: usize = @intCast(g_sched.num_workers);
    const max_spares: usize = @min(MAX_WORKERS - nw, @as(usize, 16));
    const cap_workers: usize = nw + max_spares;
    const workers: [*]TkyWorker = @ptrCast(@alignCast(rc.xcalloc(cap_workers, @sizeOf(TkyWorker), "tky_runtime_run").?));
    const tids: [*]std.c.pthread_t = @ptrCast(@alignCast(rc.xcalloc(cap_workers, @sizeOf(std.c.pthread_t), "tky_runtime_run").?));
    g_sched.workers_buf = workers;
    g_sched.tids_buf = tids;
    g_sched.worker_cap = cap_workers;

    for (0..cap_workers) |i| {
        workers[i] = .{ .id = @intCast(i + 1) };
    }
    mutexInit(&workers[0].local_mu);
    g_sched.all_workers[0] = &workers[0];
    @atomicStore(usize, &g_sched.active_worker_slots, 1, .release);

    const main_frame = if (entry_create) |create_fn|
        create_fn().?
    else blk: {
        const mf: *TkySyncMainFrame = @ptrCast(@alignCast(rc.xcalloc(1, @sizeOf(TkySyncMainFrame), "TkySyncMainFrame").?));
        mf.* = .{ .hdr = .{ .resume_fn = syncMainResume, .drop_fn = syncMainDrop }, .entry = entry.? };
        break :blk &mf.hdr;
    };
    const main_fiber = fiberCreateStacklessFromFrame(true, main_frame, null, null, null);

    // Run main_fiber directly on the OS main thread (worker slot 0) with 0 background threads
    // until it finishes or triggers lazy pool startup (spawn, timer, parallel, blocking/wait).
    _ = std.c.pthread_setspecific(g_worker_key, @ptrCast(&workers[0]));
    var os_main_handed_off = false;
    while (true) {
        stepStacklessFiber(&workers[0], main_fiber);
        workers[0].current = null;
        if (isPoolStarted()) {
            drainMainThreadTasksNonBlocking();
        }
        const pk = main_fiber.park_kind;
        if (pk == .done) {
            handleFiberPark(main_fiber);
            break;
        }
        if (!isPoolStarted() and (pk == .requeue or pk == .preempt)) {
            continue;
        }
        ensurePoolStarted();
        handleFiberPark(main_fiber);
        _ = std.c.pthread_setspecific(g_worker_key, null);
        spawnWorkerZeroThread();
        os_main_handed_off = true;
        runMainThreadServiceLoop();
        break;
    }
    if (!os_main_handed_off) {
        finishMainThreadLoop();
        _ = std.c.pthread_setspecific(g_worker_key, null);
    }
    if (g_sched.main_ran_task) {
        rc.tlsCleanupCurrentThread();
    }

    const pool_was_started = isPoolStarted();
    if (pool_was_started) {
        // Join sysmon FIRST, then loop under spare_mu until all spawned workers have been joined.
        if (g_sched.pool_timer_started) {
            _ = std.c.pthread_join(g_sched.timer_tid, null);
        }
        var joined: usize = if (os_main_handed_off) 0 else 1;
        while (true) {
            mutexLock(&g_sched.spare_mu);
            const cur_nw = @atomicLoad(usize, &g_sched.active_worker_slots, .acquire);
            mutexUnlock(&g_sched.spare_mu);
            if (joined >= cur_nw) break;
            while (joined < cur_nw) : (joined += 1) {
                _ = std.c.pthread_join(tids[joined], null);
            }
        }
    }
    mutexLock(&g_sched.blk_mu);
    condBroadcast(&g_sched.blk_cv);
    const blk_count = g_sched.blk_total_threads;
    mutexUnlock(&g_sched.blk_mu);
    for (0..blk_count) |i| {
        _ = std.c.pthread_join(g_sched.blk_tids[i], null);
    }

    const destroy_end: usize = if (pool_was_started) cap_workers else 1;
    for (0..destroy_end) |i| {
        g_sched.all_workers[i] = null;
        mutexDestroy(&workers[i].local_mu);
    }

    const main_ok = (main_fiber.status == abi.TKY_DONE_OK or main_fiber.status == abi.TKY_DONE_EXIT);
    os.setMainOk(main_ok);
    const exit_code: c_int = if (main_ok) os.getExitCode() else 1;
    rc.release(main_fiber.outcome.value);
    main_fiber.outcome.value = abi.tkyUnit();
    fiberUnref(main_fiber);

    std.c.free(@ptrCast(workers));
    std.c.free(@ptrCast(tids));
    if (@atomicLoad(?[*]abi.TkyFfiSlot, &g_ffi_slots, .acquire)) |sl| {
        std.c.free(@ptrCast(sl));
        @atomicStore(?[*]abi.TkyFfiSlot, &g_ffi_slots, null, .release);
        @atomicStore(usize, &g_ffi_slots_cap, 0, .release);
    }
    @atomicStore(u32, &g_sync_waiters, 0, .monotonic);
    @atomicStore(u32, &g_tky_ffi_monitor, 0, .monotonic);
    if (g_sched.timers) |timers| std.c.free(@ptrCast(timers));
    @atomicStore(u8, &g_sched.main_loop_active, 0, .release);
    @atomicStore(u8, &g_sched.main_tid_valid, 0, .release);
    mutexDestroy(&g_sched.main_mu);
    condDestroy(&g_sched.main_cv);
    mutexDestroy(&g_sched.pool_start_mu);
    mutexDestroy(&g_sched.spare_mu);
    mutexDestroy(&g_sched.blk_mu);
    condDestroy(&g_sched.blk_cv);
    mutexDestroy(&g_sched.run_mu);
    condDestroy(&g_sched.run_cv);
    mutexDestroy(&g_sched.timer_mu);
    condDestroy(&g_sched.timer_cv);

    return exit_code;
}

// ============================================================================
// Internal Helpers Exposed to Sibling Runtime Modules (rc.zig, collections.zig)
// ============================================================================

pub fn promoteDeferred(obj: *abi.TkyObjHeader) void {
    const d: *TkyDeferred = @ptrCast(@alignCast(obj));
    mutexLock(&d.mu);
    if (d.completed) {
        rc.tky_promote_shared_val(d.value);
    }
    mutexUnlock(&d.mu);
}

pub fn promoteQueue(obj: *abi.TkyObjHeader) void {
    const q: *TkyQueue = @ptrCast(@alignCast(obj));
    q.mu.lock();
    if (q.items) |items| {
        for (0..q.len) |i| {
            rc.tky_promote_shared_val(items[fiber_sync.wrapAdd(q.head, i, q.buf_cap)]);
        }
    }
    q.mu.unlock();
}

pub fn runParallelChunks(
    ctx: ?*abi.TkyFiberCtx,
    env: ?*const abi.TkyEnv,
    num_chunks: usize,
    native_fn: NativeFiberFn,
    tasks_ptr: [*]u8,
    task_stride: usize,
    out_chunks: [*]abi.TkyVal,
    out_err: *abi.TkyVal,
) c_int {
    if (num_chunks == 0) {
        out_err.* = abi.tkyUnit();
        return abi.TKY_DONE_OK;
    }

    const group: *TkyZipGroup = @ptrCast(@alignCast(rc.xcalloc(1, @sizeOf(TkyZipGroup), "runParallelChunks").?));
    group.* = .{};
    mutexInit(&group.mu);
    @atomicStore(u32, &group.refs, @intCast(num_chunks), .monotonic);
    group.count = @intCast(num_chunks);
    const g_fibers: [*]?*TkyFiber = @ptrCast(@alignCast(rc.xcalloc(num_chunks, @sizeOf(?*TkyFiber), "runParallelChunks").?));
    group.fibers = g_fibers;

    const children: [*]*TkyFiber = @ptrCast(@alignCast(rc.xcalloc(num_chunks, @sizeOf(*TkyFiber), "runParallelChunks").?));
    var batch_head: ?*TkyFiber = null;
    var batch_tail: ?*TkyFiber = null;
    var batch_count: u32 = 0;
    for (0..num_chunks) |c| {
        const tf = allocCoroFrame(TkyNativeTaskFrame, nativeTaskResume, nativeTaskDrop);
        tf.native_fn = native_fn;
        tf.native_arg = @ptrCast(tasks_ptr + c * task_stride);
        const child = fiberCreateStacklessFromFrame(false, &tf.hdr, env, null, ctx);
        child.zip_group = group;
        children[c] = child;
        g_fibers[c] = child;
        out_chunks[c] = abi.tkyUnit();
        appendBatch(&batch_head, &batch_tail, &batch_count, child);
    }
    schedEnqueueBatch(batch_head.?, batch_tail.?, batch_count);

    fiberJoinChildrenStructured(ctx.?, children[0..num_chunks]);

    var final_status: c_int = abi.TKY_DONE_OK;
    var err_val = abi.tkyUnit();
    for (0..num_chunks) |c| {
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

    if (final_status != abi.TKY_DONE_OK) {
        for (0..num_chunks) |c| {
            rc.release(out_chunks[c]);
            out_chunks[c] = abi.tkyUnit();
        }
        out_err.* = err_val;
    } else {
        rc.release(err_val);
        out_err.* = abi.tkyUnit();
    }
    return final_status;
}

const fiber_driver = @import("fiber_driver.zig");
const fiberCreateStacklessFromFrame = fiber_driver.fiberCreateStacklessFromFrame;
const stepStacklessFiber = fiber_driver.stepStacklessFiber;
const handleFiberPark = fiber_driver.handleFiberPark;
const runWorkerLoop = fiber_driver.runWorkerLoop;
const workerThreadMain = fiber_driver.workerThreadMain;
const allocCoroFrame = fiber_driver.allocCoroFrame;
const TkySyncMainFrame = fiber_driver.TkySyncMainFrame;
const syncMainResume = fiber_driver.syncMainResume;
const syncMainDrop = fiber_driver.syncMainDrop;
const TkyNativeTaskFrame = fiber_driver.TkyNativeTaskFrame;
const nativeTaskResume = fiber_driver.nativeTaskResume;
const nativeTaskDrop = fiber_driver.nativeTaskDrop;
pub const tky_coro_from_closure = fiber_driver.tky_coro_from_closure;
pub const tky_coro_push_frame = fiber_driver.tky_coro_push_frame;
pub const tky_coro_replace_frame = fiber_driver.tky_coro_replace_frame;
pub const tky_coro_drive_sync = fiber_driver.tky_coro_drive_sync;
pub const tky_coro_park_yield = fiber_driver.tky_coro_park_yield;
pub const tky_coro_park_sleep_ms = fiber_driver.tky_coro_park_sleep_ms;
pub const tky_coro_park_join = fiber_driver.tky_coro_park_join;
pub const tky_coro_park_deferred_await = fiber_driver.tky_coro_park_deferred_await;
pub const tky_coro_park_queue_offer = fiber_driver.tky_coro_park_queue_offer;
pub const tky_coro_park_queue_offer_ex = fiber_driver.tky_coro_park_queue_offer_ex;
pub const tky_coro_park_queue_take = fiber_driver.tky_coro_park_queue_take;
pub const tky_coro_park_queue_take_opt = fiber_driver.tky_coro_park_queue_take_opt;
pub const tky_safepoint_slow = fiber_driver.tky_safepoint_slow;
pub const tky_yield_from_safepoint = fiber_driver.tky_yield_from_safepoint;
pub const tky_rt_safepoint = fiber_driver.tky_rt_safepoint;
pub const tky_fiber_yield_now = fiber_driver.tky_fiber_yield_now;
pub const tky_fiber_worker_id = fiber_driver.tky_fiber_worker_id;
pub const tky_rt_current_fiber_id = fiber_driver.tky_rt_current_fiber_id;
pub const tky_fiber_current_id = fiber_driver.tky_fiber_current_id;
pub const tky_clock_sleep_ms = fiber_driver.tky_clock_sleep_ms;
const fiberJoinChildrenStructured = fiber_driver.fiberJoinChildrenStructured;
pub const tky_fiber_fork = fiber_driver.tky_fiber_fork;
pub const tky_fiber_join = fiber_driver.tky_fiber_join;
const fiber_combinators = @import("fiber_combinators.zig");
pub const tky_coro_new_fiber_zip = fiber_combinators.tky_coro_new_fiber_zip;
pub const tky_fiber_zip = fiber_combinators.tky_fiber_zip;
pub const tky_coro_new_fiber_all_array = fiber_combinators.tky_coro_new_fiber_all_array;
pub const tky_fiber_all_array = fiber_combinators.tky_fiber_all_array;
pub const tky_coro_new_scope_acquire_release = fiber_combinators.tky_coro_new_scope_acquire_release;
pub const tky_scope_acquire_release = fiber_combinators.tky_scope_acquire_release;
pub const tky_coro_new_scope_ensuring = fiber_combinators.tky_coro_new_scope_ensuring;
pub const tky_coro_new_scope_on_interrupt = fiber_combinators.tky_coro_new_scope_on_interrupt;
pub const tky_scope_ensuring = fiber_combinators.tky_scope_ensuring;
pub const tky_scope_on_interrupt = fiber_combinators.tky_scope_on_interrupt;
pub const tky_coro_new_fiber_race = fiber_combinators.tky_coro_new_fiber_race;
pub const tky_coro_new_clock_timeout = fiber_combinators.tky_coro_new_clock_timeout;
pub const tky_fiber_race = fiber_combinators.tky_fiber_race;
pub const tky_clock_timeout = fiber_combinators.tky_clock_timeout;
pub const tky_schedule_recurs = fiber_combinators.tky_schedule_recurs;
pub const tky_schedule_spaced = fiber_combinators.tky_schedule_spaced;
pub const tky_schedule_exponential = fiber_combinators.tky_schedule_exponential;
pub const tky_schedule_max_retries = fiber_combinators.tky_schedule_max_retries;
pub const tky_coro_new_schedule_retry = fiber_combinators.tky_coro_new_schedule_retry;
pub const tky_schedule_retry = fiber_combinators.tky_schedule_retry;
pub const tky_coro_new_layer_provide = fiber_combinators.tky_coro_new_layer_provide;
const fiber_sync = @import("fiber_sync.zig");
const TkyDeferred = fiber_sync.TkyDeferred;
pub const tky_deferred_make = fiber_sync.tky_deferred_make;
pub const tky_deferred_succeed = fiber_sync.tky_deferred_succeed;
pub const tky_deferred_await = fiber_sync.tky_deferred_await;
const TkyQueue = fiber_sync.TkyQueue;
pub const QueueStrategy = fiber_sync.QueueStrategy;
pub const QUEUE_STRATEGY_MAX_CAP = fiber_sync.QUEUE_STRATEGY_MAX_CAP;
pub const QUEUE_OFFER_WOULD_BLOCK = fiber_sync.QUEUE_OFFER_WOULD_BLOCK;
pub const QUEUE_OFFER_DROPPED = fiber_sync.QUEUE_OFFER_DROPPED;
pub const QUEUE_OFFER_CLOSED = fiber_sync.QUEUE_OFFER_CLOSED;
pub const QUEUE_OFFER_ACCEPTED = fiber_sync.QUEUE_OFFER_ACCEPTED;
pub const QUEUE_OFFER_SLID = fiber_sync.QUEUE_OFFER_SLID;
pub const tky_queue_bounded = fiber_sync.tky_queue_bounded;
pub const tky_queue_unbounded = fiber_sync.tky_queue_unbounded;
pub const tky_queue_with_strategy = fiber_sync.tky_queue_with_strategy;
pub const tky_queue_offer = fiber_sync.tky_queue_offer;
pub const tky_queue_offer_ex = fiber_sync.tky_queue_offer_ex;
pub const tky_queue_try_offer = fiber_sync.tky_queue_try_offer;
pub const tky_queue_take = fiber_sync.tky_queue_take;
pub const tky_queue_take_opt = fiber_sync.tky_queue_take_opt;
pub const tky_queue_poll = fiber_sync.tky_queue_poll;
pub const tky_queue_take_all = fiber_sync.tky_queue_take_all;
pub const tky_queue_clear = fiber_sync.tky_queue_clear;
pub const tky_queue_close = fiber_sync.tky_queue_close;
pub const tky_queue_is_closed = fiber_sync.tky_queue_is_closed;
pub const tky_queue_capacity = fiber_sync.tky_queue_capacity;
pub const tky_queue_strategy = fiber_sync.tky_queue_strategy;
pub const tky_queue_dropped_count = fiber_sync.tky_queue_dropped_count;
pub const tky_queue_size = fiber_sync.tky_queue_size;
pub const tky_semaphore_make = fiber_sync.tky_semaphore_make;
pub const tky_coro_new_sem_with_permits = fiber_sync.tky_coro_new_sem_with_permits;
pub const tky_semaphore_with_permits = fiber_sync.tky_semaphore_with_permits;
const fiber_blocking = @import("fiber_blocking.zig");
const TkyBlockingTask = fiber_blocking.TkyBlockingTask;
const blockingTaskUnref = fiber_blocking.blockingTaskUnref;
pub const tky_coro_new_fiber_blocking = fiber_blocking.tky_coro_new_fiber_blocking;
pub const tky_fiber_blocking = fiber_blocking.tky_fiber_blocking;
pub const ArrayParPlan = fiber_blocking.ArrayParPlan;
pub const tky_coro_new_array_parallel = fiber_blocking.tky_coro_new_array_parallel;
pub const tky_coro_new_hof = fiber_blocking.tky_coro_new_hof;
comptime {
    _ = @import("fiber_driver.zig");
}
comptime {
    _ = @import("fiber_combinators.zig");
}
comptime {
    _ = @import("fiber_sync.zig");
}
comptime {
    _ = @import("fiber_blocking.zig");
}
