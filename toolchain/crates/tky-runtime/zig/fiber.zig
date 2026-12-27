const std = @import("std");
const builtin = @import("builtin");
const abi = @import("abi.zig");
const rc = @import("rc.zig");
const os = @import("os.zig");
const ctx_switch = @import("ctx_switch.zig");

// ============================================================================
// Hybrid Stackless + Pooled Stackful M:N Fiber Scheduler & Sync Primitives
// ============================================================================

extern "c" fn pthread_mutex_init(mutex: *std.c.pthread_mutex_t, attr: ?*const anyopaque) callconv(.c) c_int;
extern "c" fn pthread_cond_init(cond: *std.c.pthread_cond_t, attr: ?*const anyopaque) callconv(.c) c_int;
extern "c" fn signal(sig: c_int, handler: usize) callconv(.c) usize;
extern "c" fn tky_ctx_switch(from: *abi.TkyCpuCtx, to: *const abi.TkyCpuCtx) callconv(.c) void;
extern "c" fn tky_fiber_trampoline() callconv(.c) void;

comptime {
    _ = ctx_switch;
}

const tsan = if (builtin.sanitize_thread) struct {
    extern "c" fn __tsan_create_fiber(flags: c_uint) ?*anyopaque;
    extern "c" fn __tsan_destroy_fiber(fiber: ?*anyopaque) void;
    extern "c" fn __tsan_get_current_fiber() ?*anyopaque;
    extern "c" fn __tsan_switch_to_fiber(fiber: ?*anyopaque, flags: c_uint) void;
} else struct {};

pub const TsanCreateFiberFn = *const fn (c_uint) callconv(.c) ?*anyopaque;
pub const TsanDestroyFiberFn = *const fn (?*anyopaque) callconv(.c) void;
pub const TsanGetCurrentFiberFn = *const fn () callconv(.c) ?*anyopaque;
pub const TsanSwitchToFiberFn = *const fn (?*anyopaque, c_uint) callconv(.c) void;

pub export var tky_tsan_create_fiber_hook: ?TsanCreateFiberFn =
    if (builtin.sanitize_thread) &tsan.__tsan_create_fiber else null;
pub export var tky_tsan_destroy_fiber_hook: ?TsanDestroyFiberFn =
    if (builtin.sanitize_thread) &tsan.__tsan_destroy_fiber else null;
pub export var tky_tsan_get_current_fiber_hook: ?TsanGetCurrentFiberFn =
    if (builtin.sanitize_thread) &tsan.__tsan_get_current_fiber else null;
pub export var tky_tsan_switch_to_fiber_hook: ?TsanSwitchToFiberFn =
    if (builtin.sanitize_thread) &tsan.__tsan_switch_to_fiber else null;

const TsanFiberHandle = ?*anyopaque;

const SIG_IGN: usize = 1;
const MAX_WORKERS: usize = 128;
const MAX_BLOCKING_THREADS: usize = 64;
const LOCK_STRIPES: usize = 64;
const STEAL_BATCH_MAX: usize = 32;

inline fn mutexInit(mu: *std.c.pthread_mutex_t) void {
    mu.* = std.c.PTHREAD_MUTEX_INITIALIZER;
    _ = pthread_mutex_init(mu, null);
}

inline fn mutexDestroy(mu: *std.c.pthread_mutex_t) void {
    _ = std.c.pthread_mutex_destroy(mu);
}

inline fn mutexLock(mu: *std.c.pthread_mutex_t) void {
    _ = std.c.pthread_mutex_lock(mu);
}

inline fn mutexUnlock(mu: *std.c.pthread_mutex_t) void {
    _ = std.c.pthread_mutex_unlock(mu);
}

inline fn condInit(cv: *std.c.pthread_cond_t) void {
    cv.* = std.c.PTHREAD_COND_INITIALIZER;
    _ = pthread_cond_init(cv, null);
}

inline fn condDestroy(cv: *std.c.pthread_cond_t) void {
    _ = std.c.pthread_cond_destroy(cv);
}

inline fn condWait(cv: *std.c.pthread_cond_t, mu: *std.c.pthread_mutex_t) void {
    _ = std.c.pthread_cond_wait(cv, mu);
}

inline fn condTimedWait(cv: *std.c.pthread_cond_t, mu: *std.c.pthread_mutex_t, abstime: *const std.c.timespec) void {
    _ = std.c.pthread_cond_timedwait(cv, mu, abstime);
}

inline fn condSignal(cv: *std.c.pthread_cond_t) void {
    _ = std.c.pthread_cond_signal(cv);
}

inline fn condBroadcast(cv: *std.c.pthread_cond_t) void {
    _ = std.c.pthread_cond_broadcast(cv);
}

const Once = struct {
    mu: std.c.pthread_mutex_t = std.c.PTHREAD_MUTEX_INITIALIZER,
    done: u8 = 0,

    fn call(self: *Once, comptime func: fn () void) void {
        if (@atomicLoad(u8, &self.done, .acquire) != 0) return;
        mutexLock(&self.mu);
        defer mutexUnlock(&self.mu);
        if (@atomicLoad(u8, &self.done, .monotonic) == 0) {
            func();
            @atomicStore(u8, &self.done, 1, .release);
        }
    }
};

fn fatalWrite(msg: []const u8) noreturn {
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

const ParkKind = enum(u8) {
    none = 0,
    requeue = 1,
    timer = 2,
    join = 3,
    done = 4,
    wait = 5,
    preempt = 6,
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
const WaitWakeFn = *const fn (*TkyFiber, ?*anyopaque) void;

const TkyZipGroup = struct {
    mu: std.c.pthread_mutex_t = std.c.PTHREAD_MUTEX_INITIALIZER,
    refs: u32 = 0,
    count: u32 = 0,
    fibers: ?[*]?*TkyFiber = null,
    is_race: bool = false,
    winner: i32 = 0,
};

const TkyStackfulExt = struct {
    cpu: abi.TkyCpuCtx = .{},
    stack_mmap: ?*anyopaque = null,
    stack_total_size: usize = 0,
    child_stack_total: usize = 0,
    main_fn: ?abi.TkyMainFn = null,
    native_fn: ?NativeFiberFn = null,
    native_arg: ?*anyopaque = null,
    thunk: abi.TkyVal = .{},
    tsan_fiber: TsanFiberHandle = null,
};

// Compact fiber descriptor (<= 160 bytes on 64-bit).
// Env and stackful fields are externalized so 100k–1M stackless fibers stay tiny.
pub const TkyFiber = struct {
    ctx: abi.TkyFiberCtx = .{},
    outcome: abi.TkyOutcome = .{},
    shared_env: ?*abi.TkySharedEnv = null,
    top_frame: ?*abi.TkyCoroFrame = null,
    ext: ?*TkyStackfulExt = null,
    park_arg: ParkArg = .{ .wake_ns = 0 },
    park_commit_fn: ?ParkCommitFn = null,
    wait_wake_fn: ?WaitWakeFn = null,
    wait_wake_obj: ?*abi.TkyObjHeader = null,
    wait_wake_task: ?*TkyBlockingTask = null,
    waiter: ?*TkyFiber = null,
    zip_group: ?*TkyZipGroup = null,
    next: ?*TkyFiber = null,
    status: c_int = abi.TKY_DONE_OK,
    refs: u32 = 0,
    child_stack_kb: u32 = 0,
    jobs: u16 = 0,
    park_kind: ParkKind = .none,
    is_main: bool = false,
    is_stackless: bool = false,
    finished: bool = false,
};

comptime {
    std.debug.assert(@sizeOf(TkyFiber) <= 160);
}

var g_striped_locks_once: Once = .{};
var g_wait_locks: [LOCK_STRIPES]std.c.pthread_mutex_t = @splat(std.c.PTHREAD_MUTEX_INITIALIZER);
var g_join_locks: [LOCK_STRIPES]std.c.pthread_mutex_t = @splat(std.c.PTHREAD_MUTEX_INITIALIZER);

fn initStripedLocks() void {
    for (&g_wait_locks) |*mu| mutexInit(mu);
    for (&g_join_locks) |*mu| mutexInit(mu);
}

inline fn fiberStripe(f: *const TkyFiber) usize {
    return (@intFromPtr(f) >> 7) & (LOCK_STRIPES - 1);
}

// Strict lock hierarchy:
//   run_mu -> worker.local_mu
//   primitive.mu -> waitLock(f)
//   joinLock(f) is always a leaf lock
inline fn waitLock(f: *const TkyFiber) *std.c.pthread_mutex_t {
    return &g_wait_locks[fiberStripe(f)];
}

inline fn joinLock(f: *const TkyFiber) *std.c.pthread_mutex_t {
    return &g_join_locks[fiberStripe(f)];
}

const WORKER_STACK_CACHE_CAP: usize = 8;
const GLOBAL_STACK_POOL_CAP: usize = 64;

const TkyWorker = struct {
    id: i32 = 0,
    sched_ctx: abi.TkyCpuCtx = .{},
    current: ?*TkyFiber = null,
    local_mu: std.c.pthread_mutex_t = std.c.PTHREAD_MUTEX_INITIALIZER,
    local_head: ?*TkyFiber = null,
    local_tail: ?*TkyFiber = null,
    local_len: u32 = 0,
    stack_cache: [WORKER_STACK_CACHE_CAP]?*anyopaque = @splat(null),
    stack_cache_len: u32 = 0,
    tsan_sched_fiber: TsanFiberHandle = null,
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
    ffi_handoff_ns: i64 = 5_000_000,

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

    shutdown: u8 = 0,
    live_fibers: i32 = 0,
    num_workers: c_int = 0,
};

var g_fiber_stack_cfg_once: Once = .{};
var g_fiber_page_size: usize = 4096;
var g_fiber_default_stack_total: usize = 0;
var g_fiber_stack_pool_enabled: bool = true;
var g_stack_pool_mu: std.c.pthread_mutex_t = std.c.PTHREAD_MUTEX_INITIALIZER;
var g_stack_pool: [GLOBAL_STACK_POOL_CAP]?*anyopaque = @splat(null);
var g_stack_pool_len: u32 = 0;

var g_worker_key: std.c.pthread_key_t = undefined;
var g_worker_key_once: Once = .{};
var g_worker_key_ready: u8 = 0;

var g_force_stackful: bool = false;
var g_stackless_spawned: i64 = 0;
var g_stackful_spawned: i64 = 0;
var g_stackful_promotions: i64 = 0;
var g_ffi_handoff_count: i64 = 0;

var g_ffi_slots: ?[*]abi.TkyFfiSlot = null;
var g_ffi_slots_cap: usize = 0;
pub export var g_tky_ffi_monitor: u32 = 0;

var g_sched: TkyScheduler = .{};

pub export fn tky_rt_ffi_handoffs() callconv(.c) i64 {
    return @atomicLoad(i64, &g_ffi_handoff_count, .monotonic);
}

fn enterFfiSlot(wid: u32) void {
    const slots = g_ffi_slots orelse return;
    if (wid == 0 or wid >= g_ffi_slots_cap) return;
    const s = &slots[wid];
    const prev = s.depth;
    s.depth = prev +% 1;
    if (prev == 0) {
        const cur = @atomicLoad(u64, &s.seq, .monotonic);
        @atomicStore(u64, &s.seq, cur +% 1, .monotonic);
    }
}

fn exitFfiSlot(wid: u32) void {
    const slots = g_ffi_slots orelse return;
    if (wid == 0 or wid >= g_ffi_slots_cap) return;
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

pub export fn tky_rt_stackful_fibers_spawned() callconv(.c) i64 {
    return @atomicLoad(i64, &g_stackful_spawned, .monotonic);
}

pub export fn tky_rt_stackful_promotions() callconv(.c) i64 {
    return @atomicLoad(i64, &g_stackful_promotions, .monotonic);
}

const SC_NPROCESSORS_ONLN: c_int = if (builtin.os.tag.isDarwin())
    58
else if (builtin.abi.isAndroid())
    97
else
    84;

const FIBER_STACK_HOT_KEEP_BYTES: usize = 64 * 1024;

fn initFiberStackCfg() void {
    const sc_page = std.c.sysconf(@intFromEnum(std.c._SC.PAGESIZE));
    var page_size: usize = if (sc_page > 0) @intCast(sc_page) else 4096;
    if (page_size == 0) page_size = 4096;

    var usable: usize = 2 * 1024 * 1024;
    if (parseEnvLong("TKY_FIBER_STACK_KB")) |kb| {
        if (kb >= 64 and kb <= 65536) {
            usable = @as(usize, @intCast(kb)) * 1024;
        }
    }
    usable = ((usable + page_size - 1) / page_size) * page_size;
    if (std.c.getenv("TKY_FIBER_STACK_POOL")) |pool_env| {
        if (std.mem.eql(u8, std.mem.span(pool_env), "0")) {
            g_fiber_stack_pool_enabled = false;
        }
    }
    g_fiber_page_size = page_size;
    g_fiber_default_stack_total = page_size + usable;
}

fn initWorkerKey() void {
    _ = std.c.pthread_key_create(&g_worker_key, null);
    @atomicStore(u8, &g_worker_key_ready, 1, .release);
}

noinline fn currentWorker() ?*TkyWorker {
    if (@atomicLoad(u8, &g_worker_key_ready, .acquire) == 0) return null;
    const raw = std.c.pthread_getspecific(g_worker_key) orelse return null;
    return @ptrCast(@alignCast(raw));
}

fn monotonicNowNs() i64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(std.c.CLOCK.MONOTONIC, &ts);
    return @as(i64, @intCast(ts.sec)) * 1_000_000_000 + @as(i64, @intCast(ts.nsec));
}

pub export fn tky_clock_now_ms() callconv(.c) i64 {
    return @divTrunc(monotonicNowNs(), 1_000_000);
}

fn zipGroupUnref(g_opt: ?*TkyZipGroup) void {
    const g = g_opt orelse return;
    if (@atomicRmw(u32, &g.refs, .Sub, 1, .acq_rel) == 1) {
        mutexDestroy(&g.mu);
        if (g.fibers) |fibers| std.c.free(@ptrCast(fibers));
        std.c.free(@ptrCast(g));
    }
}

fn munmapStack(mem: *anyopaque, total_size: usize) void {
    const aligned: *align(std.heap.page_size_min) const anyopaque = @alignCast(mem);
    _ = std.c.munmap(aligned, total_size);
}

const FiberStackColdRange = struct {
    ptr: *align(std.heap.page_size_min) anyopaque,
    len: usize,
};

fn fiberStackColdRange(mem: *anyopaque, total_size: usize) ?FiberStackColdRange {
    const page_size = g_fiber_page_size;
    if (page_size == 0 or total_size <= page_size) return null;
    const usable = total_size - page_size;
    const keep = @max(FIBER_STACK_HOT_KEEP_BYTES, page_size);
    if (usable <= keep) return null;
    const cold_len = ((usable - keep) / page_size) * page_size;
    if (cold_len == 0) return null;
    const cold_addr = @intFromPtr(mem) + page_size;
    return .{
        .ptr = @alignCast(@as(*anyopaque, @ptrFromInt(cold_addr))),
        .len = cold_len,
    };
}

fn fiberStackReclaimColdPages(mem: *anyopaque, total_size: usize) void {
    const cold = fiberStackColdRange(mem, total_size) orelse return;
    if (comptime builtin.target.os.tag == .linux) {
        _ = std.c.madvise(cold.ptr, cold.len, std.c.MADV.DONTNEED);
    } else if (comptime builtin.target.os.tag.isDarwin()) {
        // MADV_FREE_REUSABLE = 7
        _ = std.c.madvise(cold.ptr, cold.len, 7);
    }
}

fn fiberStackPrepareForReuse(mem: *anyopaque, total_size: usize) void {
    if (comptime builtin.target.os.tag.isDarwin()) {
        const cold = fiberStackColdRange(mem, total_size) orelse return;
        // MADV_FREE_REUSE = 8
        _ = std.c.madvise(cold.ptr, cold.len, 8);
    }
}

fn fiberStackFree(mem_opt: ?*anyopaque, total_size: usize) void {
    const mem = mem_opt orelse return;
    if (g_fiber_stack_pool_enabled and
        total_size == g_fiber_default_stack_total and
        @atomicLoad(u8, &g_sched.shutdown, .acquire) == 0)
    {
        fiberStackReclaimColdPages(mem, total_size);
        if (currentWorker()) |cw| {
            if (cw.stack_cache_len < WORKER_STACK_CACHE_CAP) {
                cw.stack_cache[cw.stack_cache_len] = mem;
                cw.stack_cache_len += 1;
                return;
            }
        }
        mutexLock(&g_stack_pool_mu);
        if (g_stack_pool_len < GLOBAL_STACK_POOL_CAP) {
            g_stack_pool[g_stack_pool_len] = mem;
            g_stack_pool_len += 1;
            mutexUnlock(&g_stack_pool_mu);
            return;
        }
        mutexUnlock(&g_stack_pool_mu);
    }
    munmapStack(mem, total_size);
}

fn fiberStackAlloc(total_size: usize, page_size: usize) *anyopaque {
    if (g_fiber_stack_pool_enabled and total_size == g_fiber_default_stack_total) {
        if (currentWorker()) |cw| {
            if (cw.stack_cache_len > 0) {
                cw.stack_cache_len -= 1;
                const pooled = cw.stack_cache[cw.stack_cache_len].?;
                fiberStackPrepareForReuse(pooled, total_size);
                return pooled;
            }
        }
        mutexLock(&g_stack_pool_mu);
        if (g_stack_pool_len > 0) {
            g_stack_pool_len -= 1;
            const pooled = g_stack_pool[g_stack_pool_len].?;
            mutexUnlock(&g_stack_pool_mu);
            fiberStackPrepareForReuse(pooled, total_size);
            return pooled;
        }
        mutexUnlock(&g_stack_pool_mu);
    }
    const mem = std.c.mmap(
        null,
        total_size,
        .{ .READ = true, .WRITE = true },
        .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
        -1,
        0,
    );
    if (mem == std.c.MAP_FAILED) {
        fatalWrite("tky_rt: mmap failed for fiber stack\n");
    }
    const guard_ptr: *align(std.heap.page_size_min) anyopaque = @alignCast(mem);
    if (std.c.mprotect(guard_ptr, page_size, .{}) != 0) {
        fatalWrite("tky_rt: mprotect guard page failed\n");
    }
    return mem;
}

fn workerDrainStackCache(w: *TkyWorker) void {
    while (w.stack_cache_len > 0) {
        w.stack_cache_len -= 1;
        if (w.stack_cache[w.stack_cache_len]) |mem| {
            munmapStack(mem, g_fiber_default_stack_total);
            w.stack_cache[w.stack_cache_len] = null;
        }
    }
}

fn globalDrainStackPool() void {
    mutexLock(&g_stack_pool_mu);
    while (g_stack_pool_len > 0) {
        g_stack_pool_len -= 1;
        if (g_stack_pool[g_stack_pool_len]) |mem| {
            munmapStack(mem, g_fiber_default_stack_total);
            g_stack_pool[g_stack_pool_len] = null;
        }
    }
    mutexUnlock(&g_stack_pool_mu);
}

fn dropCoroStack(top: ?*abi.TkyCoroFrame) void {
    var cur = top;
    while (cur) |frame| {
        const parent = frame.parent;
        frame.drop_fn(frame);
        cur = parent;
    }
}

fn fiberUnref(f_opt: ?*TkyFiber) void {
    const f = f_opt orelse return;
    if (@atomicRmw(u32, &f.refs, .Sub, 1, .acq_rel) == 1) {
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
        if (f.wait_wake_obj) |wo| {
            f.wait_wake_obj = null;
            rc.releaseObj(wo);
        }
        if (f.wait_wake_task) |wt| {
            f.wait_wake_task = null;
            blockingTaskUnref(wt);
        }
        if (f.ext) |ext| {
            f.ext = null;
            rc.release(ext.thunk);
            ext.thunk = abi.tkyUnit();
            if (tky_tsan_destroy_fiber_hook) |destroy_fn| {
                if (ext.tsan_fiber) |tf| {
                    destroy_fn(tf);
                    ext.tsan_fiber = null;
                }
            }
            fiberStackFree(ext.stack_mmap, ext.stack_total_size);
            std.c.free(@ptrCast(ext));
        }
        std.c.free(@ptrCast(f));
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

fn workerPushBatchLocal(w: *TkyWorker, head: *TkyFiber, tail: *TkyFiber, count: u32) void {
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

fn workerPopLocal(w: *TkyWorker) ?*TkyFiber {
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

fn workerStealFromOthers(self: *TkyWorker, nw: usize, seq_cst_check: bool) ?*TkyFiber {
    if (nw <= 1) return null;
    const start: usize = @as(usize, @intCast(self.id)) % nw;
    var offset: usize = 1;
    while (offset < nw) : (offset += 1) {
        const other = g_sched.all_workers[(start + offset) % nw] orelse continue;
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

fn globalPop() ?*TkyFiber {
    if (@atomicLoad(u32, &g_sched.global_len, .acquire) == 0) return null;
    mutexLock(&g_sched.run_mu);
    const f = g_sched.run_head orelse {
        mutexUnlock(&g_sched.run_mu);
        return null;
    };
    g_sched.run_head = f.next;
    if (g_sched.run_head == null) g_sched.run_tail = null;
    f.next = null;
    _ = @atomicRmw(u32, &g_sched.global_len, .Sub, 1, .monotonic);
    mutexUnlock(&g_sched.run_mu);
    return f;
}

fn schedEnqueueBatch(head: *TkyFiber, tail: *TkyFiber, count: u32) void {
    tail.next = null;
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
}

fn schedEnqueue(f: *TkyFiber) void {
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

fn schedParkTimer(f: *TkyFiber, wake_ns: i64) void {
    mutexLock(&g_sched.timer_mu);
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

fn fiberCancel(f_opt: ?*TkyFiber) void {
    const f = f_opt orelse return;
    @atomicStore(u32, &f.ctx.cancelled, 1, .release);
    _ = @atomicRmw(u64, &g_sched.timer_cancel_gen, .Add, 1, .release);

    // Wake timer thread only if timers are queued.
    mutexLock(&g_sched.timer_mu);
    if (g_sched.timer_len > 0) {
        condSignal(&g_sched.timer_cv);
    }
    mutexUnlock(&g_sched.timer_mu);

    // Wake sync-primitive waiter if parked (waitLock unlocked before invoking wake_fn).
    const wl = waitLock(f);
    mutexLock(wl);
    const wake_fn = f.wait_wake_fn;
    const wake_obj = f.wait_wake_obj;
    const wake_task = f.wait_wake_task;
    f.wait_wake_fn = null;
    f.wait_wake_obj = null;
    f.wait_wake_task = null;
    mutexUnlock(wl);
    if (wake_fn) |wfn| {
        if (wake_task) |wt| {
            wfn(f, @ptrCast(wt));
            blockingTaskUnref(wt);
        } else {
            wfn(f, @ptrCast(wake_obj));
            rc.releaseObj(wake_obj);
        }
    }
}

fn appendBatch(head: *?*TkyFiber, tail: *?*TkyFiber, count: *u32, f: *TkyFiber) void {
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

fn spawnSpareWorkerLocked(slot: usize) bool {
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
    const threshold_ns = g_sched.ffi_handoff_ns;
    const slots = g_ffi_slots orelse return;
    for (0..active_nw) |i| {
        const w = g_sched.all_workers[i] orelse continue;
        const wid: usize = @intCast(w.id);
        if (wid == 0 or wid >= g_ffi_slots_cap) continue;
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
                const cur_slots = @atomicLoad(usize, &g_sched.active_worker_slots, .monotonic);
                _ = spawnSpareWorkerLocked(cur_slots);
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
    mutexUnlock(&g_sched.timer_mu);
    return null;
}

// ============================================================================
// Fiber Creation (Stackless Fast-Path & Pooled Stackful Extension)
// ============================================================================

fn initCpuCtx(cpu: *abi.TkyCpuCtx, f: *TkyFiber, mem: *anyopaque, total_size: usize) void {
    const stack_top: usize = (@intFromPtr(mem) + total_size) & ~@as(usize, 15);
    switch (builtin.target.cpu.arch) {
        .aarch64 => {
            cpu.regs[0] = @intFromPtr(f); // x19 = TkyFiber*
            cpu.regs[10] = 0; // x29 (fp) = 0
            cpu.regs[11] = @intFromPtr(&tky_fiber_trampoline); // x30 (lr)
            cpu.regs[12] = @intCast(stack_top); // sp (16-byte aligned)
        },
        .x86_64 => {
            cpu.regs[2] = @intFromPtr(f); // r12 = TkyFiber*
            cpu.regs[1] = 0; // rbp = 0
            cpu.regs[6] = @intCast(stack_top); // rsp
            cpu.regs[7] = @intFromPtr(&tky_fiber_trampoline); // rip
        },
        else => @compileError("Unsupported architecture for Tsukuyomi stackful fiber initialization"),
    }
}

fn retainSharedEnvForChild(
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

fn noteNewLiveFiber(f: *TkyFiber) void {
    const live_after = @atomicRmw(i32, &g_sched.live_fibers, .Add, 1, .acq_rel) + 1;
    f.ctx.reductions = abi.REDUCTION_BUDGET;
    f.ctx.fuel = if (live_after <= 1) abi.SINGLE_FIBER_FUEL_BUDGET else abi.FUEL_BUDGET;
    if (live_after > 1) {
        if (currentWorker()) |cw| {
            if (cw.current) |cur| {
                if (cur.ctx.fuel > abi.FUEL_BUDGET) {
                    cur.ctx.fuel = abi.FUEL_BUDGET;
                }
            }
        }
        if (live_after >= 2) {
            @atomicStore(u32, &g_tky_ffi_monitor, 1, .release);
        }
        if (live_after == 2) {
            mutexLock(&g_sched.timer_mu);
            condSignal(&g_sched.timer_cv);
            mutexUnlock(&g_sched.timer_mu);
        }
    }
}

fn currentInheritedChildStack() usize {
    const pw = currentWorker() orelse return 0;
    const cur = pw.current orelse return 0;
    if (cur.ext) |ce| {
        if (ce.child_stack_total > 0) return ce.child_stack_total;
    }
    if (cur.child_stack_kb > 0) {
        return @as(usize, cur.child_stack_kb) * 1024;
    }
    return 0;
}

fn allocStackfulExt(
    f: *TkyFiber,
    is_main: bool,
    main_fn: ?abi.TkyMainFn,
    thunk: abi.TkyVal,
    inherited_child_stack: usize,
) *TkyStackfulExt {
    g_fiber_stack_cfg_once.call(initFiberStackCfg);
    const page_size = g_fiber_page_size;
    var total_size = g_fiber_default_stack_total;
    if (!is_main and inherited_child_stack > total_size) {
        total_size = ((inherited_child_stack + page_size - 1) / page_size) * page_size;
    }
    if (is_main) {
        var usable_stack: usize = 64 * 1024 * 1024;
        if (parseEnvLong("TKY_MAIN_STACK_MB")) |mb| {
            if (mb >= 8 and mb <= 1024) {
                usable_stack = @as(usize, @intCast(mb)) * 1024 * 1024;
            }
        }
        total_size = page_size + usable_stack;
    }
    const mem = fiberStackAlloc(total_size, page_size);
    const ext: *TkyStackfulExt = @ptrCast(@alignCast(rc.xcalloc(1, @sizeOf(TkyStackfulExt), "tky_stackful_ext").?));
    ext.* = .{};
    ext.stack_mmap = mem;
    ext.stack_total_size = total_size;
    ext.child_stack_total = inherited_child_stack;
    ext.main_fn = main_fn;
    if (thunk.tag != abi.TKY_TAG_UNIT) {
        rc.tky_promote_shared_val(thunk);
        ext.thunk = rc.retain(thunk);
    }
    if (tky_tsan_create_fiber_hook) |create_fn| {
        ext.tsan_fiber = create_fn(0);
    }
    initCpuCtx(&ext.cpu, f, mem, total_size);
    return ext;
}

fn fiberCreateStackful(
    is_main: bool,
    main_fn: ?abi.TkyMainFn,
    thunk: abi.TkyVal,
    env: ?*const abi.TkyEnv,
    parent_shared_env: ?*abi.TkySharedEnv,
) *TkyFiber {
    g_striped_locks_once.call(initStripedLocks);
    const parent_w = if (is_main) null else currentWorker();
    const inherited_child_stack: usize = if (is_main) 0 else currentInheritedChildStack();
    const jobs: u16 = if (parent_w) |pw|
        (if (pw.current) |cur| cur.jobs else @intCast(@max(1, g_sched.num_workers)))
    else
        @intCast(@max(1, g_sched.num_workers));

    const f: *TkyFiber = @ptrCast(@alignCast(rc.xcalloc(1, @sizeOf(TkyFiber), "tky_fiber_create").?));
    f.* = .{};
    f.jobs = jobs;
    f.child_stack_kb = @intCast(@min(inherited_child_stack / 1024, std.math.maxInt(u32)));
    f.is_main = is_main;
    f.is_stackless = false;
    f.shared_env = retainSharedEnvForChild(env, parent_shared_env);
    f.ext = allocStackfulExt(f, is_main, main_fn, thunk, inherited_child_stack);
    noteNewLiveFiber(f);
    @atomicStore(u32, &f.ctx.cancelled, 0, .monotonic);
    @atomicStore(u32, &f.ctx.cancel_mask_depth, 0, .monotonic);
    f.ctx.fiber = @ptrCast(f);
    f.ctx._fuel_pad = 0;
    f.status = abi.TKY_DONE_OK;
    f.outcome.value = abi.tkyUnit();
    @atomicStore(u32, &f.refs, 2, .monotonic);
    _ = @atomicRmw(i64, &g_stackful_spawned, .Add, 1, .monotonic);
    return f;
}

fn fiberCreateStacklessFromFrame(
    is_main: bool,
    frame: *abi.TkyCoroFrame,
    env: ?*const abi.TkyEnv,
    parent_shared_env: ?*abi.TkySharedEnv,
) *TkyFiber {
    const parent_w = currentWorker();
    const inherited_child_stack = currentInheritedChildStack();
    const jobs: u16 = if (parent_w) |pw|
        (if (pw.current) |cur| cur.jobs else @intCast(@max(1, g_sched.num_workers)))
    else
        @intCast(@max(1, g_sched.num_workers));

    const f: *TkyFiber = @ptrCast(@alignCast(rc.xcalloc(1, @sizeOf(TkyFiber), "fiber_create_stackless").?));
    f.* = .{};
    f.jobs = jobs;
    f.child_stack_kb = @intCast(@min(inherited_child_stack / 1024, std.math.maxInt(u32)));
    f.is_main = is_main;
    f.is_stackless = true;
    f.top_frame = frame;
    f.shared_env = retainSharedEnvForChild(env, parent_shared_env);
    noteNewLiveFiber(f);
    @atomicStore(u32, &f.ctx.cancelled, 0, .monotonic);
    @atomicStore(u32, &f.ctx.cancel_mask_depth, 0, .monotonic);
    f.ctx.fiber = @ptrCast(f);
    f.ctx._fuel_pad = abi.TKY_CTX_FLAG_STACKLESS;
    f.status = abi.TKY_DONE_OK;
    f.outcome.value = abi.tkyUnit();
    @atomicStore(u32, &f.refs, 2, .monotonic);
    _ = @atomicRmw(i64, &g_stackless_spawned, .Add, 1, .monotonic);
    return f;
}

fn fiberCreateFromThunk(
    thunk: abi.TkyVal,
    env: ?*const abi.TkyEnv,
    parent_shared_env: ?*abi.TkySharedEnv,
) *TkyFiber {
    g_striped_locks_once.call(initStripedLocks);
    // Promote before coro_create_fn captures values into the child frame.
    rc.tky_promote_shared_val(thunk);

    if (!g_force_stackful) {
        const unit_arg = [_]abi.TkyVal{abi.tkyUnit()};
        if (tky_coro_from_closure(thunk, 1, &unit_arg)) |frame| {
            return fiberCreateStacklessFromFrame(false, frame, env, parent_shared_env);
        }
    }
    return fiberCreateStackful(false, null, thunk, env, parent_shared_env);
}

inline fn fiberEnvHint(f: *const TkyFiber, env: ?*const abi.TkyEnv) ?*abi.TkySharedEnv {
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
// Context Switching, Coroutine Driver & Dynamic Stackful Promotion
// ============================================================================

noinline fn fiberYieldToSched(f: *TkyFiber, kind: ParkKind) void {
    if (f.is_stackless) {
        fatalWrite("tky_rt: blocking fiberYieldToSched called on stackless fiber\n");
    }
    const w = currentWorker().?;
    const ext = f.ext.?;
    f.park_kind = kind;
    if (tky_tsan_switch_to_fiber_hook) |switch_fn| {
        if (w.tsan_sched_fiber) |sf| {
            switch_fn(sf, 0);
        }
    }
    tky_ctx_switch(&ext.cpu, &w.sched_ctx);
    f.ctx.worker_id = currentWorker().?.id;
}

fn finalizeFiberDone(f: *TkyFiber) void {
    if (f.ext) |ext| {
        rc.release(ext.thunk);
        ext.thunk = abi.tkyUnit();
    }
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

fn driveStackOnStackful(f: *TkyFiber, base_env: *const abi.TkyEnv, out: *abi.TkyOutcome) c_int {
    var resume_status: c_int = abi.TKY_DONE_OK;
    var resume_val: abi.TkyVal = abi.tkyUnit();
    var cur_env = resolveFrameEnv(f.top_frame, base_env);

    while (f.top_frame) |cur| {
        var out_status: c_int = abi.TKY_DONE_OK;
        var out_val: abi.TkyOutcome = .{ .value = abi.tkyUnit() };
        const prev_owned = cur.owned_env;
        const poll: abi.TkyCoroPoll = @enumFromInt(cur.resume_fn(
            &f.ctx,
            cur_env,
            cur,
            resume_status,
            resume_val,
            &out_status,
            &out_val,
        ));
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
                if (f.is_stackless and (kind == .requeue or kind == .preempt)) {
                    if (abi.isCancelled(&f.ctx)) {
                        resume_status = abi.TKY_DONE_CANCELLED;
                    }
                } else {
                    fiberYieldToSched(f, kind);
                    if (kind == .timer or kind == .requeue) {
                        if (abi.isCancelled(&f.ctx)) {
                            resume_status = abi.TKY_DONE_CANCELLED;
                        }
                    }
                }
            },
            .need_stack => {
                fatalWrite("tky_rt: coro frame returned NEED_STACK on stackful fiber\n");
            },
        }
    }

    out.value = abi.tkyUnit();
    return abi.TKY_DONE_OK;
}

pub export fn tky_fiber_entry(raw_f: *anyopaque) callconv(.c) void {
    const f: *TkyFiber = @ptrCast(@alignCast(raw_f));
    f.ctx.worker_id = currentWorker().?.id;
    const ext = f.ext.?;
    const base_env = rc.tky_shared_env_ptr(f.shared_env);

    if (f.top_frame != null) {
        // Promoted seamlessly from stackless execution.
        f.status = driveStackOnStackful(f, base_env, &f.outcome);
    } else if (f.is_main and ext.main_fn != null) {
        f.status = ext.main_fn.?(&f.ctx, base_env, &f.outcome);
    } else if (ext.native_fn) |nfn| {
        f.status = nfn(&f.ctx, base_env, ext.native_arg, &f.outcome);
    } else {
        const unit_arg = [_]abi.TkyVal{abi.tkyUnit()};
        f.status = rc.tky_closure_call(&f.ctx, base_env, ext.thunk, 1, &unit_arg, &f.outcome);
    }

    finalizeFiberDone(f);
    fiberYieldToSched(f, .done);
    std.c.abort();
}

fn promoteAndRunStackful(w: *TkyWorker, f: *TkyFiber) void {
    _ = @atomicRmw(i64, &g_stackful_promotions, .Add, 1, .monotonic);
    const inherited: usize = @as(usize, f.child_stack_kb) * 1024;
    const ext = allocStackfulExt(f, false, null, abi.tkyUnit(), inherited);
    f.ext = ext;
    f.is_stackless = false;
    f.ctx._fuel_pad &= ~abi.TKY_CTX_FLAG_STACKLESS;
    f.park_kind = .none;

    if (tky_tsan_switch_to_fiber_hook) |switch_fn| {
        if (ext.tsan_fiber) |tf| {
            switch_fn(tf, 0);
        }
    }
    tky_ctx_switch(&w.sched_ctx, &ext.cpu);
}

fn stepStacklessFiber(w: *TkyWorker, f: *TkyFiber) void {
    w.current = f;
    f.ctx.worker_id = w.id;
    f.ctx.reductions = abi.REDUCTION_BUDGET;
    f.ctx.fuel = if (@atomicLoad(i32, &g_sched.live_fibers, .acquire) <= 1)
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
        const poll: abi.TkyCoroPoll = @enumFromInt(cur.resume_fn(
            &f.ctx,
            cur_env,
            cur,
            resume_status,
            resume_val,
            &out_status,
            &out_val,
        ));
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
                if (f.ctx.fuel <= 0 and
                    f.top_frame != null and
                    !abi.isCancelled(&f.ctx) and
                    @atomicLoad(i32, &g_sched.live_fibers, .monotonic) > 1)
                {
                    f.park_kind = .preempt;
                    return;
                }
            },
            .suspended => {
                if (f.park_kind == .none) {
                    fatalWrite("tky_rt: stackless frame returned SUSPENDED without park_kind\n");
                }
                return;
            },
            .need_stack => {
                promoteAndRunStackful(w, f);
                return;
            },
        }
    }

    finalizeFiberDone(f);
    f.park_kind = .done;
}

fn workerThreadMain(arg: ?*anyopaque) callconv(.c) ?*anyopaque {
    const w: *TkyWorker = @ptrCast(@alignCast(arg.?));
    _ = std.c.pthread_setspecific(g_worker_key, @ptrCast(w));
    if (tky_tsan_get_current_fiber_hook) |get_fn| {
        w.tsan_sched_fiber = get_fn();
    }

    while (true) {
        const nw = @atomicLoad(usize, &g_sched.active_worker_slots, .acquire);
        var f_opt = workerPopLocal(w);
        if (f_opt == null) f_opt = globalPop();
        if (f_opt == null) f_opt = workerStealFromOthers(w, nw, false);
        if (f_opt == null) {
            mutexLock(&g_sched.run_mu);
            _ = @atomicRmw(u32, &g_sched.idle_workers, .Add, 1, .seq_cst);
            while (true) {
                const nw_wait = @atomicLoad(usize, &g_sched.active_worker_slots, .acquire);
                if (g_sched.run_head) |gf| {
                    g_sched.run_head = gf.next;
                    if (g_sched.run_head == null) g_sched.run_tail = null;
                    gf.next = null;
                    _ = @atomicRmw(u32, &g_sched.global_len, .Sub, 1, .monotonic);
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
                if (@atomicLoad(u8, &g_sched.shutdown, .acquire) != 0) {
                    break;
                }
                condWait(&g_sched.run_cv, &g_sched.run_mu);
            }
            _ = @atomicRmw(u32, &g_sched.idle_workers, .Sub, 1, .seq_cst);
            mutexUnlock(&g_sched.run_mu);
            if (f_opt == null) break;
        }

        const f = f_opt.?;
        if (f.is_stackless) {
            stepStacklessFiber(w, f);
        } else {
            w.current = f;
            f.ctx.worker_id = w.id;
            f.ctx.reductions = abi.REDUCTION_BUDGET;
            f.ctx.fuel = if (@atomicLoad(i32, &g_sched.live_fibers, .acquire) <= 1)
                abi.SINGLE_FIBER_FUEL_BUDGET
            else
                abi.FUEL_BUDGET;
            f.park_kind = .none;

            const ext = f.ext.?;
            if (tky_tsan_switch_to_fiber_hook) |switch_fn| {
                if (ext.tsan_fiber) |tf| {
                    switch_fn(tf, 0);
                }
            }
            tky_ctx_switch(&w.sched_ctx, &ext.cpu);
        }

        // Back on worker's scheduler stack: safe to expose `f` to other workers.
        w.current = null;

        switch (f.park_kind) {
            .requeue, .preempt => schedEnqueue(f),
            .timer => schedParkTimer(f, f.park_arg.wake_ns),
            .join => {
                const target = f.park_arg.join_target.?;
                f.park_arg.join_target = null;
                const jl = joinLock(target);
                mutexLock(jl);
                if (target.finished) {
                    mutexUnlock(jl);
                    schedEnqueue(f);
                } else {
                    f.next = target.waiter;
                    target.waiter = f;
                    mutexUnlock(jl);
                }
            },
            .wait => {
                const commit = f.park_commit_fn.?;
                const carg = f.park_arg.commit_arg;
                f.park_commit_fn = null;
                f.park_arg.commit_arg = null;
                commit(f, carg);
            },
            .done => {
                const jl = joinLock(f);
                mutexLock(jl);
                f.finished = true;
                var cur = f.waiter;
                f.waiter = null;
                mutexUnlock(jl);

                while (cur) |wf| {
                    const nxt = wf.next;
                    wf.next = null;
                    schedEnqueue(wf);
                    cur = nxt;
                }
                if (f.is_main) {
                    mutexLock(&g_sched.run_mu);
                    @atomicStore(u8, &g_sched.shutdown, 1, .release);
                    condBroadcast(&g_sched.run_cv);
                    mutexUnlock(&g_sched.run_mu);

                    mutexLock(&g_sched.timer_mu);
                    condBroadcast(&g_sched.timer_cv);
                    mutexUnlock(&g_sched.timer_mu);

                    mutexLock(&g_sched.blk_mu);
                    condBroadcast(&g_sched.blk_cv);
                    mutexUnlock(&g_sched.blk_mu);
                }
                const rem_live = @atomicRmw(i32, &g_sched.live_fibers, .Sub, 1, .acq_rel) - 1;
                if (rem_live <= 1) {
                    @atomicStore(u32, &g_tky_ffi_monitor, 0, .release);
                }
                fiberUnref(f);
            },
            .none => {},
        }
    }
    workerDrainStackCache(w);
    rc.tlsCleanupCurrentThread();
    return null;
}

// ============================================================================
// Coroutine Frame Lifecycle, Parking & Sync Driver Exports
// ============================================================================

fn allocCoroFrame(comptime T: type, resume_fn: abi.TkyCoroPollFn, drop_fn: abi.TkyCoroDropFn) *T {
    const raw = rc.tky_coro_alloc(@sizeOf(T)).?;
    const ptr: *T = @ptrCast(@alignCast(raw));
    ptr.* = .{ .hdr = .{ .resume_fn = resume_fn, .drop_fn = drop_fn } };
    return ptr;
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
    if ((c.flags & abi.TKY_CLOS_FLAG_SYNC_SAFE) != 0) {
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
    const saved_fuel_pad = f.ctx._fuel_pad;
    if (f.is_stackless) {
        f.ctx._fuel_pad &= ~abi.TKY_CTX_FLAG_STACKLESS;
    }
    root.parent = null;
    f.top_frame = root;
    const base_env = env orelse rc.tky_shared_env_ptr(f.shared_env);
    const st = driveStackOnStackful(f, base_env, out);
    f.top_frame = saved_top;
    f.ctx._fuel_pad = saved_fuel_pad;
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
    const jl = joinLock(target);
    mutexLock(jl);
    if (target.finished) {
        out_val.value = rc.retain(target.outcome.value);
        out_status.* = target.status;
        mutexUnlock(jl);
        return abi.TKY_CORO_READY;
    }
    mutexUnlock(jl);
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
    rc.tky_promote_shared_val(v);
    const q: *TkyQueue = @ptrCast(@alignCast(qv.payload.obj.?));
    mutexLock(&q.mu);
    if (!q.bounded or q.len < q.max_cap) {
        queuePushLocked(q, v);
        const taker = waitlistPopFront(&q.take_waiters);
        if (taker) |tf| fiberWaitClear(tf);
        mutexUnlock(&q.mu);
        if (taker) |tf| schedEnqueue(tf);
        out_status.* = abi.TKY_DONE_OK;
        out_val.value = abi.tkyUnit();
        return abi.TKY_CORO_READY;
    }
    const cancelled = abi.isCancelled(ctx);
    mutexUnlock(&q.mu);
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
    mutexLock(&q.mu);
    if (q.len > 0) {
        const items = q.items.?;
        const item = items[q.head];
        items[q.head] = abi.tkyUnit();
        q.head = (q.head + 1) % q.buf_cap;
        q.len -= 1;
        const offerer = waitlistPopFront(&q.offer_waiters);
        if (offerer) |of| fiberWaitClear(of);
        mutexUnlock(&q.mu);
        if (offerer) |of| schedEnqueue(of);
        out_status.* = abi.TKY_DONE_OK;
        out_val.value = item;
        return abi.TKY_CORO_READY;
    }
    const cancelled = abi.isCancelled(ctx);
    mutexUnlock(&q.mu);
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

// ============================================================================
// Safepoint & Core Fiber Primitives
// ============================================================================

inline fn ctxFiberIsStackless(ctx: *const abi.TkyFiberCtx) bool {
    if (abi.isStackless(ctx)) return true;
    if (ctx.fiber) |fp| {
        const f: *const TkyFiber = @ptrCast(@alignCast(fp));
        return f.is_stackless;
    }
    return false;
}

pub export fn tky_safepoint_slow(ctx: *abi.TkyFiberCtx) callconv(.c) c_int {
    if (abi.isCancelled(ctx)) {
        ctx.fuel = -1;
        return abi.TKY_DONE_CANCELLED;
    }
    if (ctxFiberIsStackless(ctx)) {
        ctx.fuel = if (@atomicLoad(i32, &g_sched.live_fibers, .monotonic) <= 1)
            abi.SINGLE_FIBER_FUEL_BUDGET
        else
            abi.FUEL_BUDGET;
        return abi.TKY_DONE_OK;
    }
    if (ctx.fiber == null or @atomicLoad(i32, &g_sched.live_fibers, .monotonic) <= 1) {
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
    if (ctxFiberIsStackless(ctx)) return abi.TKY_DONE_OK;
    const f: *TkyFiber = @ptrCast(@alignCast(ctx.fiber.?));
    fiberYieldToSched(f, .requeue);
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

pub export fn tky_fiber_worker_id(ctx: *abi.TkyFiberCtx) callconv(.c) i64 {
    return @intCast(ctx.worker_id);
}

pub export fn tky_clock_sleep_ms(ctx: *abi.TkyFiberCtx, ms: i64) callconv(.c) c_int {
    if (abi.isCancelled(ctx)) return abi.TKY_DONE_CANCELLED;
    if (ms <= 0) return tky_yield_from_safepoint(ctx);
    const f: *TkyFiber = @ptrCast(@alignCast(ctx.fiber.?));
    const delay_ns = ms *| @as(i64, 1_000_000);
    f.park_arg = .{ .wake_ns = monotonicNowNs() +| delay_ns };
    fiberYieldToSched(f, .timer);
    if (abi.isCancelled(ctx)) return abi.TKY_DONE_CANCELLED;
    return abi.TKY_DONE_OK;
}

fn fiberJoinRaw(ctx: *abi.TkyFiberCtx, target: *TkyFiber) void {
    const self: *TkyFiber = @ptrCast(@alignCast(ctx.fiber.?));
    const jl = joinLock(target);
    mutexLock(jl);
    const done = target.finished;
    mutexUnlock(jl);
    if (!done) {
        self.park_arg = .{ .join_target = target };
        fiberYieldToSched(self, .join);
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
    const child = fiberCreateFromThunk(thunk, env, fiberEnvHint(parent, env));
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
    const jl = joinLock(target);
    mutexLock(jl);
    out.value = rc.retain(target.outcome.value);
    const status = target.status;
    mutexUnlock(jl);
    return status;
}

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
    const left = fiberCreateFromThunk(left_thunk, env, hint);
    const right = fiberCreateFromThunk(right_thunk, env, hint);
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

fn fiberFinished(target: *const TkyFiber) bool {
    const jl = joinLock(target);
    mutexLock(jl);
    const done = target.finished;
    mutexUnlock(jl);
    return done;
}

const TkyFiberZipFrame = struct {
    hdr: abi.TkyCoroFrame,
    left_thunk: abi.TkyVal = .{},
    right_thunk: abi.TkyVal = .{},
    left: ?*TkyFiber = null,
    right: ?*TkyFiber = null,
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
            self.park_arg = .{ .join_target = left };
            self.park_kind = .join;
            return abi.TKY_CORO_SUSPENDED;
        }
        f.hdr.state = 2;
    }
    const right = f.right.?;
    if (!fiberFinished(right)) {
        self.park_arg = .{ .join_target = right };
        self.park_kind = .join;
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
    fiberJoinRaw(ctx, spawned.left);
    fiberJoinRaw(ctx, spawned.right);
    var st: c_int = abi.TKY_DONE_OK;
    zipFinish(spawned.left, spawned.right, &st, out);
    return st;
}

fn collectAllResults(children: [*]*TkyFiber, n: usize, out_status: *c_int, out_val: *abi.TkyOutcome) void {
    var final_status: c_int = abi.TKY_DONE_OK;
    var err_val = abi.tkyUnit();
    const vals: [*]abi.TkyVal = @ptrCast(@alignCast(rc.xcalloc(n, @sizeOf(abi.TkyVal), "collectAllResults").?));
    for (0..n) |i| vals[i] = abi.tkyUnit();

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
            vals[i] = children[i].outcome.value;
            children[i].outcome.value = abi.tkyUnit();
        } else {
            rc.release(children[i].outcome.value);
            children[i].outcome.value = abi.tkyUnit();
        }
        fiberUnref(children[i]);
    }
    std.c.free(@ptrCast(children));

    if (final_status == abi.TKY_DONE_OK) {
        out_val.value = rc.tky_list_new(@intCast(n), vals);
        for (0..n) |i| rc.release(vals[i]);
        std.c.free(@ptrCast(vals));
        out_status.* = abi.TKY_DONE_OK;
        return;
    }
    for (0..n) |i| rc.release(vals[i]);
    std.c.free(@ptrCast(vals));
    out_val.value = err_val;
    out_status.* = final_status;
}

fn spawnAllGroup(self: *TkyFiber, env: ?*const abi.TkyEnv, thunk_list: abi.TkyVal, n: u32) [*]*TkyFiber {
    const n_usize: usize = @intCast(n);
    const hint = fiberEnvHint(self, env);
    const group: *TkyZipGroup = @ptrCast(@alignCast(rc.xcalloc(1, @sizeOf(TkyZipGroup), "tky_fiber_all").?));
    group.* = .{};
    mutexInit(&group.mu);
    @atomicStore(u32, &group.refs, n, .monotonic);
    group.count = n;
    const g_fibers: [*]?*TkyFiber = @ptrCast(@alignCast(rc.xcalloc(n_usize, @sizeOf(?*TkyFiber), "tky_fiber_all").?));
    group.fibers = g_fibers;

    const children: [*]*TkyFiber = @ptrCast(@alignCast(rc.xcalloc(n_usize, @sizeOf(*TkyFiber), "tky_fiber_all").?));
    var batch_head: ?*TkyFiber = null;
    var batch_tail: ?*TkyFiber = null;
    var batch_count: u32 = 0;
    for (0..n_usize) |i| {
        const thunk = rc.tky_box_get(thunk_list, @intCast(i));
        const child = fiberCreateFromThunk(thunk, env, hint);
        child.zip_group = group;
        children[i] = child;
        g_fibers[i] = child;
        rc.release(thunk);
        appendBatch(&batch_head, &batch_tail, &batch_count, child);
    }
    schedEnqueueBatch(batch_head.?, batch_tail.?, batch_count);
    return children;
}

const TkyFiberAllFrame = struct {
    hdr: abi.TkyCoroFrame,
    thunk_list: abi.TkyVal = .{},
    n: u32 = 0,
    idx: u32 = 0,
    children: ?[*]*TkyFiber = null,
};

fn fiberAllResume(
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
        const n: u32 = rc.tky_box_len(f.thunk_list);
        if (n == 0) {
            out_val.?.value = rc.tky_list_new(0, null);
            out_status.?.* = abi.TKY_DONE_OK;
            return abi.TKY_CORO_READY;
        }
        f.n = n;
        f.idx = 0;
        f.children = spawnAllGroup(self, env, f.thunk_list, n);
        rc.release(f.thunk_list);
        f.thunk_list = abi.tkyUnit();
        f.hdr.state = 1;
    }
    const children = f.children.?;
    while (f.idx < f.n) {
        const child = children[f.idx];
        if (!fiberFinished(child)) {
            self.park_arg = .{ .join_target = child };
            self.park_kind = .join;
            return abi.TKY_CORO_SUSPENDED;
        }
        f.idx += 1;
    }
    f.children = null;
    collectAllResults(children, @intCast(f.n), out_status.?, out_val.?);
    return abi.TKY_CORO_READY;
}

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

pub export fn tky_coro_new_fiber_all(
    env: ?*const abi.TkyEnv,
    thunk_list: abi.TkyVal,
) callconv(.c) *abi.TkyCoroFrame {
    const frame = allocCoroFrame(TkyFiberAllFrame, fiberAllResume, fiberAllDrop);
    frame.hdr.owned_env = rc.sharedEnvFromRaw(env);
    frame.thunk_list = rc.retain(thunk_list);
    return &frame.hdr;
}

pub export fn tky_fiber_all(
    ctx: *abi.TkyFiberCtx,
    env: ?*const abi.TkyEnv,
    thunk_list: abi.TkyVal,
    out: *abi.TkyOutcome,
) callconv(.c) c_int {
    const n: u32 = rc.tky_box_len(thunk_list);
    if (n == 0) {
        out.value = rc.tky_list_new(0, null);
        return abi.TKY_DONE_OK;
    }
    const self: *TkyFiber = @ptrCast(@alignCast(ctx.fiber.?));
    const children = spawnAllGroup(self, env, thunk_list, n);
    for (0..n) |i| {
        fiberJoinRaw(ctx, children[i]);
    }
    var final_status: c_int = abi.TKY_DONE_OK;
    collectAllResults(children, @intCast(n), &final_status, out);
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
                if (abi.isStackless(ctx)) return abi.TKY_CORO_NEED_STACK;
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
                if (abi.isStackless(ctx)) return abi.TKY_CORO_NEED_STACK;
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
                if (abi.isStackless(ctx)) return abi.TKY_CORO_NEED_STACK;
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
                if (abi.isStackless(ctx)) return abi.TKY_CORO_NEED_STACK;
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
                if (abi.isStackless(ctx)) return abi.TKY_CORO_NEED_STACK;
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
            self.park_arg = .{ .join_target = left };
            self.park_kind = .join;
            return abi.TKY_CORO_SUSPENDED;
        }
        f.hdr.state = 2;
    }
    const right = f.right.?;
    if (!fiberFinished(right)) {
        self.park_arg = .{ .join_target = right };
        self.park_kind = .join;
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
    fiberJoinRaw(ctx, spawned.left);
    fiberJoinRaw(ctx, spawned.right);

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

    fiberJoinRaw(ctx, spawned.left);
    fiberJoinRaw(ctx, spawned.right);

    mutexLock(&spawned.group.mu);
    const winner = spawned.group.winner;
    mutexUnlock(&spawned.group.mu);
    zipGroupUnref(spawned.group);

    const ws = spawned.left.status;
    const wv = spawned.left.outcome.value;
    spawned.left.outcome.value = abi.tkyUnit();
    rc.release(spawned.right.outcome.value);
    spawned.right.outcome.value = abi.tkyUnit();
    fiberUnref(spawned.left);
    fiberUnref(spawned.right);

    if (winner == 0) {
        out.value = wv;
        return ws;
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
                if (abi.isStackless(ctx)) return abi.TKY_CORO_NEED_STACK;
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
                    if (abi.isStackless(ctx)) return abi.TKY_CORO_NEED_STACK;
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
                    if (abi.isStackless(ctx)) return abi.TKY_CORO_NEED_STACK;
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
                if (abi.isStackless(ctx)) return abi.TKY_CORO_NEED_STACK;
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
                if (abi.isStackless(ctx)) return abi.TKY_CORO_NEED_STACK;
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
                    if (abi.isStackless(ctx)) return abi.TKY_CORO_NEED_STACK;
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
                if (abi.isStackless(ctx)) return abi.TKY_CORO_NEED_STACK;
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

// ============================================================================
// Fiber-Parking Waiter Helpers (O(1) head-indexed FIFO, race-free cancel)
// ============================================================================

inline fn fiberIsCancelledUnmasked(f: *const TkyFiber) bool {
    return abi.isCancelled(&f.ctx);
}

// Returns false without installing the wake hook if f is already cancelled (unmasked),
// closing the lost-wakeup race between fiberCancel and primitive park commit.
fn fiberWaitSetIfNotCancelled(f: *TkyFiber, wake_fn: WaitWakeFn, obj: *abi.TkyObjHeader) bool {
    const wl = waitLock(f);
    mutexLock(wl);
    if (fiberIsCancelledUnmasked(f)) {
        mutexUnlock(wl);
        return false;
    }
    const old_obj = f.wait_wake_obj;
    const old_task = f.wait_wake_task;
    f.wait_wake_fn = wake_fn;
    f.wait_wake_obj = rc.retainObj(obj);
    f.wait_wake_task = null;
    mutexUnlock(wl);
    rc.releaseObj(old_obj);
    if (old_task) |ot| blockingTaskUnref(ot);
    return true;
}

fn fiberWaitSetTaskIfNotCancelled(f: *TkyFiber, wake_fn: WaitWakeFn, task: *TkyBlockingTask) bool {
    const wl = waitLock(f);
    mutexLock(wl);
    if (fiberIsCancelledUnmasked(f)) {
        mutexUnlock(wl);
        return false;
    }
    const old_obj = f.wait_wake_obj;
    const old_task = f.wait_wake_task;
    f.wait_wake_fn = wake_fn;
    f.wait_wake_obj = null;
    _ = @atomicRmw(u32, &task.refs, .Add, 1, .monotonic);
    f.wait_wake_task = task;
    mutexUnlock(wl);
    rc.releaseObj(old_obj);
    if (old_task) |ot| blockingTaskUnref(ot);
    return true;
}

fn fiberWaitClear(f: *TkyFiber) void {
    const wl = waitLock(f);
    mutexLock(wl);
    const old_obj = f.wait_wake_obj;
    const old_task = f.wait_wake_task;
    f.wait_wake_fn = null;
    f.wait_wake_obj = null;
    f.wait_wake_task = null;
    mutexUnlock(wl);
    rc.releaseObj(old_obj);
    if (old_task) |ot| blockingTaskUnref(ot);
}

const TkyWaitList = struct {
    data: ?[*]*TkyFiber = null,
    head: usize = 0,
    len: usize = 0,
    cap: usize = 0,
};

fn waitlistPush(wl: *TkyWaitList, f: *TkyFiber) void {
    if (wl.len == wl.cap) {
        if (wl.head > 0) {
            const live = wl.len - wl.head;
            const data = wl.data.?;
            if (live > 0) {
                std.mem.copyForwards(*TkyFiber, data[0..live], data[wl.head..wl.len]);
            }
            wl.head = 0;
            wl.len = live;
        } else {
            const nc: usize = if (wl.cap == 0) 4 else wl.cap * 2;
            const raw = rc.xreallocArray(
                if (wl.data) |p| @ptrCast(p) else null,
                nc,
                @sizeOf(*TkyFiber),
                "waitlist_push",
            );
            wl.data = @ptrCast(@alignCast(raw));
            wl.cap = nc;
        }
    }
    wl.data.?[wl.len] = f;
    wl.len += 1;
}

fn waitlistPopFront(wl: *TkyWaitList) ?*TkyFiber {
    if (wl.head >= wl.len) return null;
    const f = wl.data.?[wl.head];
    wl.head += 1;
    if (wl.head == wl.len) {
        wl.head = 0;
        wl.len = 0;
    }
    return f;
}

fn waitlistRemove(wl: *TkyWaitList, f: *TkyFiber) bool {
    const data = wl.data orelse return false;
    var i = wl.head;
    while (i < wl.len) : (i += 1) {
        if (data[i] == f) {
            wl.len -= 1;
            if (i < wl.len) {
                std.mem.copyForwards(*TkyFiber, data[i..wl.len], data[i + 1 .. wl.len + 1]);
            }
            if (wl.head == wl.len) {
                wl.head = 0;
                wl.len = 0;
            }
            return true;
        }
    }
    return false;
}

fn waitlistDrainLocked(wl: *TkyWaitList) struct { head: ?*TkyFiber, tail: ?*TkyFiber, count: u32 } {
    const data = wl.data orelse return .{ .head = null, .tail = null, .count = 0 };
    const start = wl.head;
    const end = wl.len;
    wl.* = .{};
    var head: ?*TkyFiber = null;
    var tail: ?*TkyFiber = null;
    var count: u32 = 0;
    for (start..end) |i| {
        fiberWaitClear(data[i]);
        appendBatch(&head, &tail, &count, data[i]);
    }
    std.c.free(@ptrCast(data));
    return .{ .head = head, .tail = tail, .count = count };
}

// ============================================================================
// Deferred a
// ============================================================================

const TkyDeferred = struct {
    hdr: abi.TkyObjHeader = .{},
    mu: std.c.pthread_mutex_t = std.c.PTHREAD_MUTEX_INITIALIZER,
    completed: bool = false,
    value: abi.TkyVal = .{},
    waiters: TkyWaitList = .{},
};

fn deferredDrop(obj: ?*abi.TkyObjHeader) callconv(.c) void {
    const hdr = obj orelse return;
    const d: *TkyDeferred = @ptrCast(@alignCast(hdr));
    rc.release(d.value);
    if (d.waiters.data) |data| std.c.free(@ptrCast(data));
    mutexDestroy(&d.mu);
}

pub export fn tky_deferred_make() callconv(.c) abi.TkyVal {
    const d: *TkyDeferred = @ptrCast(@alignCast(rc.allocObj(
        @sizeOf(TkyDeferred),
        abi.TKY_OBJ_DEFERRED,
        0,
        deferredDrop,
    )));
    mutexInit(&d.mu);
    d.completed = false;
    d.value = abi.tkyUnit();
    d.waiters = .{};
    return abi.tkyObj(&d.hdr);
}

fn deferredCancelWake(f: *TkyFiber, arg: ?*anyopaque) void {
    const d: *TkyDeferred = @ptrCast(@alignCast(arg.?));
    mutexLock(&d.mu);
    const removed = waitlistRemove(&d.waiters, f);
    mutexUnlock(&d.mu);
    if (removed) schedEnqueue(f);
}

fn deferredParkCommit(f: *TkyFiber, arg: ?*anyopaque) void {
    const d: *TkyDeferred = @ptrCast(@alignCast(arg.?));
    mutexLock(&d.mu);
    if (d.completed or !fiberWaitSetIfNotCancelled(f, deferredCancelWake, &d.hdr)) {
        mutexUnlock(&d.mu);
        schedEnqueue(f);
        return;
    }
    waitlistPush(&d.waiters, f);
    mutexUnlock(&d.mu);
}

pub export fn tky_deferred_succeed(dv: abi.TkyVal, v: abi.TkyVal) callconv(.c) bool {
    rc.tky_promote_shared_val(v);
    const d: *TkyDeferred = @ptrCast(@alignCast(dv.payload.obj.?));
    mutexLock(&d.mu);
    if (d.completed) {
        mutexUnlock(&d.mu);
        return false;
    }
    d.completed = true;
    d.value = rc.retain(v);
    const batch = waitlistDrainLocked(&d.waiters);
    mutexUnlock(&d.mu);
    if (batch.head) |h| {
        schedEnqueueBatch(h, batch.tail.?, batch.count);
    }
    return true;
}

pub export fn tky_deferred_await(
    ctx: *abi.TkyFiberCtx,
    dv: abi.TkyVal,
    out: *abi.TkyOutcome,
) callconv(.c) c_int {
    const d: *TkyDeferred = @ptrCast(@alignCast(dv.payload.obj.?));
    const self: *TkyFiber = @ptrCast(@alignCast(ctx.fiber.?));
    while (true) {
        mutexLock(&d.mu);
        if (d.completed) {
            out.value = rc.retain(d.value);
            mutexUnlock(&d.mu);
            return abi.TKY_DONE_OK;
        }
        const cancelled = fiberIsCancelledUnmasked(self);
        mutexUnlock(&d.mu);
        if (cancelled) {
            out.value = abi.tkyUnit();
            return abi.TKY_DONE_CANCELLED;
        }
        self.park_commit_fn = deferredParkCommit;
        self.park_arg = .{ .commit_arg = @ptrCast(d) };
        fiberYieldToSched(self, .wait);
    }
}

// ============================================================================
// Queue a (Bounded + Unbounded)
// ============================================================================

const TkyQueue = struct {
    hdr: abi.TkyObjHeader = .{},
    mu: std.c.pthread_mutex_t = std.c.PTHREAD_MUTEX_INITIALIZER,
    bounded: bool = false,
    max_cap: usize = 0,
    items: ?[*]abi.TkyVal = null,
    buf_cap: usize = 0,
    head: usize = 0,
    len: usize = 0,
    take_waiters: TkyWaitList = .{},
    offer_waiters: TkyWaitList = .{},
};

fn queueDrop(obj: ?*abi.TkyObjHeader) callconv(.c) void {
    const hdr = obj orelse return;
    const q: *TkyQueue = @ptrCast(@alignCast(hdr));
    if (q.items) |items| {
        for (0..q.len) |i| {
            const idx = (q.head + i) % q.buf_cap;
            rc.release(items[idx]);
        }
        std.c.free(@ptrCast(items));
    }
    if (q.take_waiters.data) |data| std.c.free(@ptrCast(data));
    if (q.offer_waiters.data) |data| std.c.free(@ptrCast(data));
    mutexDestroy(&q.mu);
}

fn queueNew(bounded: bool, cap: i64) abi.TkyVal {
    const q: *TkyQueue = @ptrCast(@alignCast(rc.allocObj(
        @sizeOf(TkyQueue),
        abi.TKY_OBJ_QUEUE,
        0,
        queueDrop,
    )));
    mutexInit(&q.mu);
    q.bounded = bounded;
    q.max_cap = if (bounded) @intCast(if (cap < 1) @as(i64, 1) else cap) else 0;
    q.buf_cap = if (bounded) q.max_cap else 8;
    const items: [*]abi.TkyVal = @ptrCast(@alignCast(rc.xcalloc(q.buf_cap, @sizeOf(abi.TkyVal), "tky_queue_new").?));
    q.items = items;
    q.head = 0;
    q.len = 0;
    q.take_waiters = .{};
    q.offer_waiters = .{};
    return abi.tkyObj(&q.hdr);
}

pub export fn tky_queue_bounded(cap: i64) callconv(.c) abi.TkyVal {
    return queueNew(true, cap);
}

pub export fn tky_queue_unbounded() callconv(.c) abi.TkyVal {
    return queueNew(false, 0);
}

fn queuePushLocked(q: *TkyQueue, v: abi.TkyVal) void {
    if (!q.bounded and q.len == q.buf_cap) {
        const new_cap = q.buf_cap * 2;
        const next: [*]abi.TkyVal = @ptrCast(@alignCast(rc.xcalloc(new_cap, @sizeOf(abi.TkyVal), "tky_queue_offer").?));
        const old_items = q.items.?;
        for (0..q.len) |i| {
            next[i] = old_items[(q.head + i) % q.buf_cap];
        }
        std.c.free(@ptrCast(old_items));
        q.items = next;
        q.head = 0;
        q.buf_cap = new_cap;
    }
    const tail = (q.head + q.len) % q.buf_cap;
    q.items.?[tail] = rc.retain(v);
    q.len += 1;
}

fn queueOfferCancelWake(f: *TkyFiber, arg: ?*anyopaque) void {
    const q: *TkyQueue = @ptrCast(@alignCast(arg.?));
    mutexLock(&q.mu);
    const removed = waitlistRemove(&q.offer_waiters, f);
    mutexUnlock(&q.mu);
    if (removed) schedEnqueue(f);
}

fn queueTakeCancelWake(f: *TkyFiber, arg: ?*anyopaque) void {
    const q: *TkyQueue = @ptrCast(@alignCast(arg.?));
    mutexLock(&q.mu);
    const removed = waitlistRemove(&q.take_waiters, f);
    mutexUnlock(&q.mu);
    if (removed) schedEnqueue(f);
}

fn queueOfferParkCommit(f: *TkyFiber, arg: ?*anyopaque) void {
    const q: *TkyQueue = @ptrCast(@alignCast(arg.?));
    mutexLock(&q.mu);
    if (!q.bounded or q.len < q.max_cap or !fiberWaitSetIfNotCancelled(f, queueOfferCancelWake, &q.hdr)) {
        mutexUnlock(&q.mu);
        schedEnqueue(f);
        return;
    }
    waitlistPush(&q.offer_waiters, f);
    mutexUnlock(&q.mu);
}

fn queueTakeParkCommit(f: *TkyFiber, arg: ?*anyopaque) void {
    const q: *TkyQueue = @ptrCast(@alignCast(arg.?));
    mutexLock(&q.mu);
    if (q.len > 0 or !fiberWaitSetIfNotCancelled(f, queueTakeCancelWake, &q.hdr)) {
        mutexUnlock(&q.mu);
        schedEnqueue(f);
        return;
    }
    waitlistPush(&q.take_waiters, f);
    mutexUnlock(&q.mu);
}

pub export fn tky_queue_offer(ctx: *abi.TkyFiberCtx, qv: abi.TkyVal, v: abi.TkyVal) callconv(.c) c_int {
    rc.tky_promote_shared_val(v);
    const q: *TkyQueue = @ptrCast(@alignCast(qv.payload.obj.?));
    const self: *TkyFiber = @ptrCast(@alignCast(ctx.fiber.?));
    while (true) {
        mutexLock(&q.mu);
        if (!q.bounded or q.len < q.max_cap) {
            queuePushLocked(q, v);
            const taker = waitlistPopFront(&q.take_waiters);
            if (taker) |tf| fiberWaitClear(tf);
            mutexUnlock(&q.mu);
            if (taker) |tf| schedEnqueue(tf);
            return abi.TKY_DONE_OK;
        }
        const cancelled = fiberIsCancelledUnmasked(self);
        mutexUnlock(&q.mu);
        if (cancelled) return abi.TKY_DONE_CANCELLED;
        self.park_commit_fn = queueOfferParkCommit;
        self.park_arg = .{ .commit_arg = @ptrCast(q) };
        fiberYieldToSched(self, .wait);
    }
}

pub export fn tky_queue_take(
    ctx: *abi.TkyFiberCtx,
    qv: abi.TkyVal,
    out: *abi.TkyOutcome,
) callconv(.c) c_int {
    const q: *TkyQueue = @ptrCast(@alignCast(qv.payload.obj.?));
    const self: *TkyFiber = @ptrCast(@alignCast(ctx.fiber.?));
    while (true) {
        mutexLock(&q.mu);
        if (q.len > 0) {
            const items = q.items.?;
            const item = items[q.head];
            items[q.head] = abi.tkyUnit();
            q.head = (q.head + 1) % q.buf_cap;
            q.len -= 1;
            const offerer = waitlistPopFront(&q.offer_waiters);
            if (offerer) |of| fiberWaitClear(of);
            mutexUnlock(&q.mu);
            if (offerer) |of| schedEnqueue(of);
            out.value = item;
            return abi.TKY_DONE_OK;
        }
        const cancelled = fiberIsCancelledUnmasked(self);
        mutexUnlock(&q.mu);
        if (cancelled) {
            out.value = abi.tkyUnit();
            return abi.TKY_DONE_CANCELLED;
        }
        self.park_commit_fn = queueTakeParkCommit;
        self.park_arg = .{ .commit_arg = @ptrCast(q) };
        fiberYieldToSched(self, .wait);
    }
}

pub export fn tky_queue_size(qv: abi.TkyVal) callconv(.c) i64 {
    const q: *TkyQueue = @ptrCast(@alignCast(qv.payload.obj.?));
    mutexLock(&q.mu);
    const n: i64 = @intCast(q.len);
    mutexUnlock(&q.mu);
    return n;
}

// ============================================================================
// Semaphore (stackless + legacy stackful)
// ============================================================================

const TkySemaphore = struct {
    hdr: abi.TkyObjHeader = .{},
    mu: std.c.pthread_mutex_t = std.c.PTHREAD_MUTEX_INITIALIZER,
    available: i64 = 0,
    waiters: TkyWaitList = .{},
};

const TkySemWaitReq = struct {
    sem: *TkySemaphore,
    need: i64,
};

fn semaphoreDrop(obj: ?*abi.TkyObjHeader) callconv(.c) void {
    const hdr = obj orelse return;
    const s: *TkySemaphore = @ptrCast(@alignCast(hdr));
    if (s.waiters.data) |data| std.c.free(@ptrCast(data));
    mutexDestroy(&s.mu);
}

pub export fn tky_semaphore_make(permits: i64) callconv(.c) abi.TkyVal {
    const s: *TkySemaphore = @ptrCast(@alignCast(rc.allocObj(
        @sizeOf(TkySemaphore),
        abi.TKY_OBJ_SEMAPHORE,
        0,
        semaphoreDrop,
    )));
    mutexInit(&s.mu);
    s.available = if (permits < 0) 0 else permits;
    s.waiters = .{};
    return abi.tkyObj(&s.hdr);
}

fn semCancelWake(f: *TkyFiber, arg: ?*anyopaque) void {
    const s: *TkySemaphore = @ptrCast(@alignCast(arg.?));
    mutexLock(&s.mu);
    const removed = waitlistRemove(&s.waiters, f);
    mutexUnlock(&s.mu);
    if (removed) schedEnqueue(f);
}

fn semParkCommit(f: *TkyFiber, arg: ?*anyopaque) void {
    const req: *TkySemWaitReq = @ptrCast(@alignCast(arg.?));
    const s = req.sem;
    mutexLock(&s.mu);
    if (s.available >= req.need or !fiberWaitSetIfNotCancelled(f, semCancelWake, &s.hdr)) {
        mutexUnlock(&s.mu);
        schedEnqueue(f);
        return;
    }
    waitlistPush(&s.waiters, f);
    mutexUnlock(&s.mu);
}

fn semReleasePermits(ctx: *abi.TkyFiberCtx, s: *TkySemaphore, permits: i64) void {
    _ = @atomicRmw(u32, &ctx.cancel_mask_depth, .Add, 1, .acq_rel);
    mutexLock(&s.mu);
    s.available += permits;
    const batch = waitlistDrainLocked(&s.waiters);
    mutexUnlock(&s.mu);
    if (batch.head) |h| {
        schedEnqueueBatch(h, batch.tail.?, batch.count);
    }
    _ = @atomicRmw(u32, &ctx.cancel_mask_depth, .Sub, 1, .acq_rel);
}

const TkySemWithPermitsFrame = struct {
    hdr: abi.TkyCoroFrame,
    sem: abi.TkyVal = .{},
    thunk: abi.TkyVal = .{},
    permits: i64 = 0,
    req: TkySemWaitReq = undefined,
    held_ctx: ?*abi.TkyFiberCtx = null,
    held: bool = false,
};

fn semWithPermitsResume(
    ctx_opt: ?*abi.TkyFiberCtx,
    env: ?*const abi.TkyEnv,
    raw_frame: ?*abi.TkyCoroFrame,
    resume_status: c_int,
    resume_val: abi.TkyVal,
    out_status: ?*c_int,
    out_val: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    const ctx = ctx_opt.?;
    const f: *TkySemWithPermitsFrame = @ptrCast(@alignCast(raw_frame.?));
    const unit_arg = [_]abi.TkyVal{abi.tkyUnit()};
    if (f.hdr.state == 0) {
        if (f.permits <= 0) {
            if (tky_coro_from_closure(f.thunk, 1, &unit_arg)) |child| {
                return tky_coro_replace_frame(ctx, child, &f.hdr);
            }
            if (abi.isStackless(ctx)) return abi.TKY_CORO_NEED_STACK;
            out_status.?.* = rc.tky_closure_call(ctx, env, f.thunk, 1, &unit_arg, out_val);
            return abi.TKY_CORO_READY;
        }
        const s: *TkySemaphore = @ptrCast(@alignCast(f.sem.payload.obj.?));
        mutexLock(&s.mu);
        if (s.available >= f.permits) {
            s.available -= f.permits;
            mutexUnlock(&s.mu);
            f.held = true;
            f.held_ctx = ctx;
            f.hdr.state = 1;
        } else {
            const cancelled = abi.isCancelled(ctx);
            mutexUnlock(&s.mu);
            if (cancelled) {
                out_status.?.* = abi.TKY_DONE_CANCELLED;
                out_val.?.value = abi.tkyUnit();
                return abi.TKY_CORO_READY;
            }
            f.req = .{ .sem = s, .need = f.permits };
            const self: *TkyFiber = @ptrCast(@alignCast(ctx.fiber.?));
            self.park_commit_fn = semParkCommit;
            self.park_arg = .{ .commit_arg = @ptrCast(&f.req) };
            self.park_kind = .wait;
            return abi.TKY_CORO_SUSPENDED;
        }
    }
    if (f.hdr.state == 1) {
        if (tky_coro_from_closure(f.thunk, 1, &unit_arg)) |child| {
            return tky_coro_push_frame(ctx, child, 2, &f.hdr);
        }
        if (abi.isStackless(ctx)) return abi.TKY_CORO_NEED_STACK;
        var body_out: abi.TkyOutcome = .{};
        const body_st = rc.tky_closure_call(ctx, env, f.thunk, 1, &unit_arg, &body_out);
        if (f.held) {
            const s: *TkySemaphore = @ptrCast(@alignCast(f.sem.payload.obj.?));
            semReleasePermits(ctx, s, f.permits);
            f.held = false;
            f.held_ctx = null;
        }
        out_status.?.* = body_st;
        out_val.?.* = body_out;
        return abi.TKY_CORO_READY;
    }
    if (f.held) {
        const s: *TkySemaphore = @ptrCast(@alignCast(f.sem.payload.obj.?));
        semReleasePermits(ctx, s, f.permits);
        f.held = false;
        f.held_ctx = null;
    }
    out_status.?.* = resume_status;
    out_val.?.value = resume_val;
    return abi.TKY_CORO_READY;
}

fn semWithPermitsDrop(raw_frame: ?*abi.TkyCoroFrame) callconv(.c) void {
    const f: *TkySemWithPermitsFrame = @ptrCast(@alignCast(raw_frame.?));
    if (f.held) {
        if (f.held_ctx) |hc| {
            const s: *TkySemaphore = @ptrCast(@alignCast(f.sem.payload.obj.?));
            semReleasePermits(hc, s, f.permits);
        }
        f.held = false;
    }
    rc.release(f.sem);
    rc.release(f.thunk);
    rc.tky_shared_env_unref(f.hdr.owned_env);
    rc.tky_coro_free(@ptrCast(f), @sizeOf(TkySemWithPermitsFrame));
}

pub export fn tky_coro_new_sem_with_permits(
    env: ?*const abi.TkyEnv,
    sem: abi.TkyVal,
    permits: i64,
    thunk: abi.TkyVal,
) callconv(.c) *abi.TkyCoroFrame {
    const frame = allocCoroFrame(TkySemWithPermitsFrame, semWithPermitsResume, semWithPermitsDrop);
    frame.hdr.owned_env = rc.sharedEnvFromRaw(env);
    frame.sem = rc.retain(sem);
    frame.permits = permits;
    frame.thunk = rc.retain(thunk);
    return &frame.hdr;
}

pub export fn tky_semaphore_with_permits(
    ctx: *abi.TkyFiberCtx,
    env: ?*const abi.TkyEnv,
    sem_val: abi.TkyVal,
    permits: i64,
    thunk: abi.TkyVal,
    out: *abi.TkyOutcome,
) callconv(.c) c_int {
    const unit_arg = [_]abi.TkyVal{abi.tkyUnit()};
    if (permits <= 0) {
        return rc.tky_closure_call(ctx, env, thunk, 1, &unit_arg, out);
    }
    const s: *TkySemaphore = @ptrCast(@alignCast(sem_val.payload.obj.?));
    const self: *TkyFiber = @ptrCast(@alignCast(ctx.fiber.?));

    while (true) {
        mutexLock(&s.mu);
        if (s.available >= permits) {
            s.available -= permits;
            mutexUnlock(&s.mu);
            break;
        }
        const cancelled = fiberIsCancelledUnmasked(self);
        mutexUnlock(&s.mu);
        if (cancelled) {
            out.value = abi.tkyUnit();
            return abi.TKY_DONE_CANCELLED;
        }
        var req: TkySemWaitReq = .{ .sem = s, .need = permits };
        self.park_commit_fn = semParkCommit;
        self.park_arg = .{ .commit_arg = @ptrCast(&req) };
        fiberYieldToSched(self, .wait);
    }

    var body_out: abi.TkyOutcome = .{};
    const body_st = rc.tky_closure_call(ctx, env, thunk, 1, &unit_arg, &body_out);
    semReleasePermits(ctx, s, permits);
    out.* = body_out;
    return body_st;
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
            if (cur.ext) |ext| {
                ext.child_stack_total = ext.stack_total_size;
                cur.child_stack_kb = @intCast(@min(ext.stack_total_size / 1024, std.math.maxInt(u32)));
            }
            cur.jobs = if (requested > 0 and requested < limit) @intCast(requested) else @intCast(limit);
        }
    }
}

// Keep asm-referenced fiber entry and context-switch symbols alive under ThinLTO.
noinline fn retainFiberAsmSymbolsForThinLto() void {
    const keep_switch: *const anyopaque = @ptrCast(&tky_ctx_switch);
    const keep_tramp: *const anyopaque = @ptrCast(&tky_fiber_trampoline);
    const keep_entry: *const anyopaque = @ptrCast(&tky_fiber_entry);
    std.mem.doNotOptimizeAway(keep_switch);
    std.mem.doNotOptimizeAway(keep_tramp);
    std.mem.doNotOptimizeAway(keep_entry);
}

pub export fn tky_runtime_run(entry: abi.TkyMainFn) callconv(.c) c_int {
    return runtimeRunImpl(entry, null);
}

pub export fn tky_runtime_run_coro(entry_create: abi.TkyMainCoroCreateFn) callconv(.c) c_int {
    return runtimeRunImpl(null, entry_create);
}

fn runtimeRunImpl(entry: ?abi.TkyMainFn, entry_create: ?abi.TkyMainCoroCreateFn) c_int {
    retainFiberAsmSymbolsForThinLto();
    if (builtin.target.os.tag != .windows) {
        _ = signal(@intFromEnum(std.c.SIG.PIPE), SIG_IGN);
    }
    os.resetRuntimeExitState();
    g_worker_key_once.call(initWorkerKey);
    g_striped_locks_once.call(initStripedLocks);
    g_force_stackful = envIsOne("TKY_FORCE_STACKFUL");

    g_sched = .{};
    @atomicStore(u8, &g_sched.shutdown, 0, .monotonic);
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
    g_sched.blk_head = null;
    g_sched.blk_tail = null;
    g_sched.blk_total_threads = 0;
    g_sched.blk_idle_threads = 0;

    @atomicStore(u32, &g_tky_ffi_monitor, 0, .monotonic);
    g_sched.num_workers = detectWorkerCount();
    const handoff_ms_raw = parseEnvLong("TKY_FFI_HANDOFF_MS") orelse 5;
    const handoff_ms = std.math.clamp(handoff_ms_raw, 2, 10);
    g_sched.ffi_handoff_ns = handoff_ms * 1_000_000;

    const nw: usize = @intCast(g_sched.num_workers);
    const max_spares: usize = @min(MAX_WORKERS - nw, @as(usize, 16));
    const cap_workers: usize = nw + max_spares;
    const slots: [*]abi.TkyFfiSlot = @ptrCast(@alignCast(rc.xcalloc(cap_workers + 1, @sizeOf(abi.TkyFfiSlot), "tky_ffi_slots").?));
    g_ffi_slots = slots;
    g_ffi_slots_cap = cap_workers + 1;
    const workers: [*]TkyWorker = @ptrCast(@alignCast(rc.xcalloc(cap_workers, @sizeOf(TkyWorker), "tky_runtime_run").?));
    const tids: [*]std.c.pthread_t = @ptrCast(@alignCast(rc.xcalloc(cap_workers, @sizeOf(std.c.pthread_t), "tky_runtime_run").?));
    g_sched.workers_buf = workers;
    g_sched.tids_buf = tids;
    g_sched.worker_cap = cap_workers;

    for (0..cap_workers) |i| {
        workers[i] = .{ .id = @intCast(i + 1) };
        mutexInit(&workers[i].local_mu);
    }
    for (0..nw) |i| {
        g_sched.all_workers[i] = &workers[i];
    }
    @atomicStore(usize, &g_sched.active_worker_slots, nw, .release);

    const main_fiber = if (entry_create) |create_fn| blk: {
        const mf = create_fn().?;
        break :blk fiberCreateStacklessFromFrame(true, mf, null, null);
    } else fiberCreateStackful(true, entry, abi.tkyUnit(), null, null);
    schedEnqueue(main_fiber);

    const WORKER_MIN_STACK_BYTES: usize = 8 * 1024 * 1024;
    g_fiber_stack_cfg_once.call(initFiberStackCfg);
    const fiber_usable: usize = if (g_fiber_default_stack_total > g_fiber_page_size)
        g_fiber_default_stack_total - g_fiber_page_size
    else
        2 * 1024 * 1024;
    const raw_worker_stack: usize = blk: {
        if (parseEnvLong("TKY_MAIN_STACK_MB")) |mb| {
            if (mb > 0) break :blk @max(WORKER_MIN_STACK_BYTES, @as(usize, @intCast(mb)) * 1024 * 1024);
        }
        break :blk @max(WORKER_MIN_STACK_BYTES, fiber_usable);
    };
    const worker_stack_size: usize =
        ((raw_worker_stack + g_fiber_page_size - 1) / g_fiber_page_size) * g_fiber_page_size;
    g_sched.worker_stack_size = worker_stack_size;

    var timer_tid: std.c.pthread_t = undefined;
    _ = std.c.pthread_create(&timer_tid, null, timerThreadMain, null);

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
    for (0..nw) |i| {
        _ = std.c.pthread_create(
            &tids[i],
            if (have_worker_attr) &worker_attr else null,
            workerThreadMain,
            @ptrCast(&workers[i]),
        );
    }
    if (attr_inited) {
        _ = std.c.pthread_attr_destroy(&worker_attr);
    }

    // Join sysmon FIRST so active_worker_slots is frozen before joining workers.
    _ = std.c.pthread_join(timer_tid, null);
    const final_nw = @atomicLoad(usize, &g_sched.active_worker_slots, .acquire);
    for (0..final_nw) |i| {
        _ = std.c.pthread_join(tids[i], null);
    }
    mutexLock(&g_sched.blk_mu);
    condBroadcast(&g_sched.blk_cv);
    const blk_count = g_sched.blk_total_threads;
    mutexUnlock(&g_sched.blk_mu);
    for (0..blk_count) |i| {
        _ = std.c.pthread_join(g_sched.blk_tids[i], null);
    }

    for (0..cap_workers) |i| {
        g_sched.all_workers[i] = null;
        mutexDestroy(&workers[i].local_mu);
    }

    const main_ok = (main_fiber.status == abi.TKY_DONE_OK or main_fiber.status == abi.TKY_DONE_EXIT);
    os.setMainOk(main_ok);
    const exit_code: c_int = if (main_ok) os.getExitCode() else 1;
    rc.release(main_fiber.outcome.value);
    main_fiber.outcome.value = abi.tkyUnit();
    fiberUnref(main_fiber);
    globalDrainStackPool();

    std.c.free(@ptrCast(workers));
    std.c.free(@ptrCast(tids));
    if (g_ffi_slots) |sl| {
        std.c.free(@ptrCast(sl));
        g_ffi_slots = null;
        g_ffi_slots_cap = 0;
    }
    @atomicStore(u32, &g_tky_ffi_monitor, 0, .monotonic);
    if (g_sched.timers) |timers| std.c.free(@ptrCast(timers));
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
    mutexLock(&q.mu);
    if (q.items) |items| {
        for (0..q.len) |i| {
            rc.tky_promote_shared_val(items[(q.head + i) % q.buf_cap]);
        }
    }
    mutexUnlock(&q.mu);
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
        const child = fiberCreateStackful(false, null, abi.tkyUnit(), env, null);
        const ext = child.ext.?;
        ext.native_fn = native_fn;
        ext.native_arg = @ptrCast(tasks_ptr + c * task_stride);
        child.zip_group = group;
        children[c] = child;
        g_fibers[c] = child;
        out_chunks[c] = abi.tkyUnit();
        appendBatch(&batch_head, &batch_tail, &batch_count, child);
    }
    schedEnqueueBatch(batch_head.?, batch_tail.?, batch_count);

    for (0..num_chunks) |c| {
        fiberJoinRaw(ctx.?, children[c]);
    }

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

pub fn createFiberForTest(is_main: bool) *TkyFiber {
    return fiberCreateStackful(is_main, null, abi.tkyUnit(), null, null);
}

pub fn fiberUnrefForTest(f: *TkyFiber) void {
    fiberUnref(f);
}

pub fn fiberStackPtr(f: *const TkyFiber) u64 {
    const ext = f.ext orelse return 0;
    return switch (builtin.target.cpu.arch) {
        .x86_64 => ext.cpu.regs[6],
        .aarch64 => ext.cpu.regs[12],
        else => 0,
    };
}

// ============================================================================
// Dedicated Blocking OS Thread Pool (@fiber.blocking) & Stackless Parallel Array
// ============================================================================

const TkyBlockingTask = struct {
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
    sync_cv: ?*std.c.pthread_cond_t = null,
};

fn blockingTaskUnref(task: *TkyBlockingTask) void {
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
        mutexLock(&g_sched.blk_mu);
        while (g_sched.blk_head == null and @atomicLoad(u8, &g_sched.shutdown, .acquire) == 0) {
            g_sched.blk_idle_threads += 1;
            condWait(&g_sched.blk_cv, &g_sched.blk_mu);
            g_sched.blk_idle_threads -= 1;
        }
        const task = g_sched.blk_head orelse {
            mutexUnlock(&g_sched.blk_mu);
            break;
        };
        g_sched.blk_head = task.next;
        if (g_sched.blk_head == null) g_sched.blk_tail = null;
        task.next = null;
        mutexUnlock(&g_sched.blk_mu);

        const thunk = task.thunk;
        task.thunk = abi.tkyUnit();
        const se = task.shared_env;
        task.shared_env = null;

        var res: abi.TkyOutcome = .{ .value = abi.tkyUnit() };
        var st: c_int = abi.TKY_DONE_CANCELLED;
        if (@atomicLoad(u32, &task.cancelled, .acquire) == 0) {
            var blk_fiber: TkyFiber = .{
                .is_stackless = true,
                .jobs = @intCast(@max(1, g_sched.num_workers)),
            };
            blk_fiber.ctx.fiber = @ptrCast(&blk_fiber);
            blk_fiber.ctx.worker_id = 0;
            blk_fiber.ctx.reductions = abi.REDUCTION_BUDGET;
            blk_fiber.ctx.fuel = abi.SINGLE_FIBER_FUEL_BUDGET;
            blk_fiber.ctx._fuel_pad = abi.TKY_CTX_FLAG_STACKLESS;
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
        const cv_opt = task.sync_cv;
        if (waiter) |wf| fiberWaitClear(wf);
        if (cv_opt) |cv| condSignal(cv);
        mutexUnlock(&task.mu);

        if (waiter) |wf| schedEnqueue(wf);
        blockingTaskUnref(task);
    }
    rc.tlsCleanupCurrentThread();
    return null;
}

fn blockingPoolEnqueue(task: *TkyBlockingTask) void {
    task.next = null;
    mutexLock(&g_sched.blk_mu);
    if (g_sched.blk_tail) |t| {
        t.next = task;
        g_sched.blk_tail = task;
    } else {
        g_sched.blk_head = task;
        g_sched.blk_tail = task;
    }
    const need_spawn = g_sched.blk_idle_threads == 0 and g_sched.blk_total_threads < MAX_BLOCKING_THREADS;
    if (need_spawn) {
        const idx = g_sched.blk_total_threads;
        g_sched.blk_total_threads += 1;
        var attr: std.c.pthread_attr_t = undefined;
        const attr_ok = std.c.pthread_attr_init(&attr) == .SUCCESS;
        const set_ok = attr_ok and std.c.pthread_attr_setstacksize(&attr, 8 * 1024 * 1024) == .SUCCESS;
        const rc_thr = std.c.pthread_create(
            &g_sched.blk_tids[idx],
            if (set_ok) &attr else null,
            blockingThreadMain,
            null,
        );
        if (attr_ok) _ = std.c.pthread_attr_destroy(&attr);
        if (rc_thr != .SUCCESS) {
            g_sched.blk_total_threads -= 1;
        }
    }
    condSignal(&g_sched.blk_cv);
    mutexUnlock(&g_sched.blk_mu);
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
    if (abi.isCancelled(ctx)) {
        out.value = abi.tkyUnit();
        return abi.TKY_DONE_CANCELLED;
    }
    const self: *TkyFiber = @ptrCast(@alignCast(ctx.fiber.?));
    rc.tky_promote_shared_val(thunk);
    const task: *TkyBlockingTask = @ptrCast(@alignCast(rc.xcalloc(1, @sizeOf(TkyBlockingTask), "tky_fiber_blocking").?));
    task.* = .{};
    mutexInit(&task.mu);
    @atomicStore(u32, &task.refs, 2, .monotonic);
    task.thunk = rc.retain(thunk);
    task.shared_env = retainSharedEnvForChild(env, fiberEnvHint(self, env));
    if (self.is_stackless) {
        var sync_cv: std.c.pthread_cond_t = std.c.PTHREAD_COND_INITIALIZER;
        condInit(&sync_cv);
        defer condDestroy(&sync_cv);
        mutexLock(&task.mu);
        task.sync_cv = &sync_cv;
        mutexUnlock(&task.mu);
        blockingPoolEnqueue(task);
        enterFfiCurrent();
        defer exitFfiCurrent();
        mutexLock(&task.mu);
        while (!task.done) {
            condWait(&sync_cv, &task.mu);
        }
        task.sync_cv = null;
        const st = task.status;
        out.* = task.outcome;
        task.outcome = .{ .value = abi.tkyUnit() };
        mutexUnlock(&task.mu);
        blockingTaskUnref(task);
        return st;
    }
    blockingPoolEnqueue(task);
    while (true) {
        mutexLock(&task.mu);
        if (task.done) {
            const st = task.status;
            out.* = task.outcome;
            task.outcome = .{ .value = abi.tkyUnit() };
            mutexUnlock(&task.mu);
            blockingTaskUnref(task);
            return st;
        }
        const cancelled = fiberIsCancelledUnmasked(self);
        mutexUnlock(&task.mu);
        if (cancelled) {
            @atomicStore(u32, &task.cancelled, 1, .release);
            blockingTaskUnref(task);
            out.value = abi.tkyUnit();
            return abi.TKY_DONE_CANCELLED;
        }
        self.park_commit_fn = blockingTaskParkCommit;
        self.park_arg = .{ .commit_arg = @ptrCast(task) };
        fiberYieldToSched(self, .wait);
    }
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
            const child = fiberCreateStacklessFromFrame(false, &pcf.hdr, env, null);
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
            self.park_arg = .{ .join_target = child };
            self.park_kind = .join;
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

// Unified stackless HOF frame: 0=list.map, 1=list.fold, 2=array.map,
// 3=array.fold, 4=array.filter, 5=array.tabulate, 6=array.mapWithIndex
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
        0 => rc.tky_list_map(ctx, env, f.fn_val, f.col_val, out_val),
        1 => rc.tky_list_fold(ctx, env, f.fn_val, f.acc, f.col_val, out_val),
        2 => collections_mod.tky_array_map(ctx, env, f.fn_val, f.col_val, out_val),
        3 => collections_mod.tky_array_fold(ctx, env, f.fn_val, f.acc, f.col_val, out_val),
        4 => collections_mod.tky_array_filter(ctx, env, f.fn_val, f.col_val, out_val),
        5 => collections_mod.tky_array_tabulate(ctx, env, f.col_val.payload.i64_val, f.fn_val, out_val),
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
            0, 1 => blk: {
                const l = rc.tky_list_len(f.col_val);
                break :blk if (l > 0) @intCast(l) else 0;
            },
            5 => blk: {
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
        if (f.op == 0 or f.op == 2 or f.op == 4 or f.op == 5 or f.op == 6) {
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
            if (f.op == 1 or f.op == 3) {
                rc.release(f.acc);
                f.acc = rv;
            } else if (f.op == 4) {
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
            if (f.op == 1 or f.op == 3) {
                out_val.?.value = f.acc;
                f.acc = abi.tkyUnit();
            } else if (f.op == 0) {
                const ov = f.out_vec.?;
                out_val.?.value = rc.tky_list_new(@intCast(ov.len), ov.data);
                rc.release(abi.tkyObj(&ov.hdr));
                f.out_vec = null;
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
                elem = rc.tky_list_get(f.col_val, @intCast(i));
                args[0] = elem;
            },
            1 => {
                elem = rc.tky_list_get(f.col_val, @intCast(i));
                args[0] = f.acc;
                args[1] = elem;
                argc = 2;
            },
            2 => {
                elem = collections_mod.vecReadVal(collections_mod.vecAs(f.col_val, abi.TKY_OBJ_ARRAY).?, i);
                args[0] = elem;
            },
            3 => {
                elem = collections_mod.vecReadVal(collections_mod.vecAs(f.col_val, abi.TKY_OBJ_ARRAY).?, i);
                args[0] = f.acc;
                args[1] = elem;
                argc = 2;
            },
            4 => {
                elem = collections_mod.vecReadVal(collections_mod.vecAs(f.col_val, abi.TKY_OBJ_ARRAY).?, i);
                args[0] = elem;
            },
            5 => {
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
            if (f.op == 4) {
                f.pending_elem = elem;
            } else {
                rc.release(elem);
            }
            f.waiting_child = true;
            return tky_coro_push_frame(ctx, child, 1, raw_frame.?);
        }
        var item_out: abi.TkyOutcome = .{ .value = abi.tkyUnit() };
        const st = rc.tky_closure_call(ctx, env, f.fn_val, argc, &args, &item_out);
        if (f.op == 4) {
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
            1, 3 => if (argc >= 3) {
                frame.fn_val = rc.retain(av[0]);
                frame.acc = rc.retain(av[1]);
                frame.col_val = rc.retain(av[2]);
            },
            5 => if (argc >= 2) {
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
