const std = @import("std");
const builtin = @import("builtin");
const abi = @import("abi.zig");
const rc = @import("rc.zig");
const os = @import("os.zig");
const ctx_switch = @import("ctx_switch.zig");

// ============================================================================
// True M:N Multi-Core Stackful Fiber Scheduler & Sync Primitives (Zig 0.17.1)
// Migrated from csrc/tky_rt.c lines 2912–4579 and 4834–4931.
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

const TsanFiberHandle = if (builtin.sanitize_thread) ?*anyopaque else void;

const SIG_IGN: usize = 1;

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

// ============================================================================
// Core Scheduler Types
// ============================================================================

const ParkKind = enum(u32) {
    none = 0,
    requeue = 1,
    timer = 2,
    join = 3,
    done = 4,
    wait = 5,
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

const JOIN_NONE: usize = 0;
const JOIN_DONE: usize = 1;

const SC_NPROCESSORS_ONLN: c_int = if (builtin.os.tag.isDarwin())
    58
else if (builtin.abi.isAndroid())
    97
else
    84;

const FIBER_STACK_HOT_KEEP_BYTES: usize = 64 * 1024;
const WORKER_FIBER_CACHE_CAP: usize = 16;
const GLOBAL_FIBER_POOL_CAP: usize = 64;

pub const TkyFiber = struct {
    cpu: abi.TkyCpuCtx = .{},
    ctx: abi.TkyFiberCtx = .{},

    stack_mmap: ?*anyopaque = null,
    stack_total_size: usize = 0,

    // Execution payload
    jobs: c_int = 0,
    child_stack_total: usize = 0,
    is_main: bool = false,
    main_fn: ?abi.TkyMainFn = null,
    native_fn: ?NativeFiberFn = null,
    native_arg: ?*anyopaque = null,
    thunk: abi.TkyVal = .{},
    env: abi.TkyEnv = .{},
    env_mask: [abi.MAX_CAPS / 64]u64 = @splat(0),

    // Result
    status: c_int = abi.TKY_DONE_OK,
    outcome: abi.TkyOutcome = .{},

    // Post-switch park command (executed on worker scheduler stack only!)
    park_kind: ParkKind = .none,
    wake_ns: i64 = 0,
    join_target: ?*TkyFiber = null,
    park_commit_fn: ?ParkCommitFn = null,
    park_commit_arg: ?*anyopaque = null,

    // Sync-primitive cancellation wake hook
    wait_mu: std.c.pthread_mutex_t = std.c.PTHREAD_MUTEX_INITIALIZER,
    wait_wake_fn: ?WaitWakeFn = null,
    wait_wake_obj: abi.TkyVal = .{},

    // Atomic join state: JOIN_NONE (0), JOIN_DONE (1), or waiter *TkyFiber address.
    join_state: usize = JOIN_NONE,

    // Structured concurrency sibling group
    zip_group: ?*TkyZipGroup = null,

    // Intrusive runnable FIFO link
    next: ?*TkyFiber = null,

    // 2-owner lifetime refcount: scheduler + parent handle
    refs: u32 = 0,

    tsan_fiber: TsanFiberHandle = if (builtin.sanitize_thread) null else {},
};

const WORKER_STACK_CACHE_CAP: usize = 8;
const GLOBAL_STACK_POOL_CAP: usize = 64;

const TkyWorker = struct {
    id: i32 = 0,
    sched_ctx: abi.TkyCpuCtx = .{},
    current: ?*TkyFiber = null,
    stack_cache: [WORKER_STACK_CACHE_CAP]?*anyopaque = @splat(null),
    stack_cache_len: u32 = 0,
    fiber_cache: [WORKER_FIBER_CACHE_CAP]?*TkyFiber = @splat(null),
    fiber_cache_len: u32 = 0,
    tsan_sched_fiber: TsanFiberHandle = if (builtin.sanitize_thread) null else {},
};

const TkyTimerItem = struct {
    wake_ns: i64 = 0,
    fiber: *TkyFiber,
};

const TkyScheduler = struct {
    // Runnable FIFO queue
    run_mu: std.c.pthread_mutex_t = std.c.PTHREAD_MUTEX_INITIALIZER,
    run_cv: std.c.pthread_cond_t = std.c.PTHREAD_COND_INITIALIZER,
    run_head: ?*TkyFiber = null,
    run_tail: ?*TkyFiber = null,

    // Timer min-heap
    timer_mu: std.c.pthread_mutex_t = std.c.PTHREAD_MUTEX_INITIALIZER,
    timer_cv: std.c.pthread_cond_t = std.c.PTHREAD_COND_INITIALIZER,
    timers: ?[*]TkyTimerItem = null,
    timer_len: usize = 0,
    timer_cap: usize = 0,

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

var g_fiber_pool_mu: std.c.pthread_mutex_t = std.c.PTHREAD_MUTEX_INITIALIZER;
var g_fiber_pool: [GLOBAL_FIBER_POOL_CAP]?*TkyFiber = @splat(null);
var g_fiber_pool_len: u32 = 0;

var g_worker_key: std.c.pthread_key_t = undefined;
var g_worker_key_once: Once = .{};
var g_worker_key_ready: u8 = 0;

var g_sched: TkyScheduler = .{};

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
                cw.stack_cache[cw.stack_cache_len] = null;
                fiberStackPrepareForReuse(pooled, total_size);
                return pooled;
            }
        }
        mutexLock(&g_stack_pool_mu);
        if (g_stack_pool_len > 0) {
            g_stack_pool_len -= 1;
            const pooled = g_stack_pool[g_stack_pool_len].?;
            g_stack_pool[g_stack_pool_len] = null;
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

fn fiberStructAlloc() *TkyFiber {
    if (currentWorker()) |cw| {
        if (cw.fiber_cache_len > 0) {
            cw.fiber_cache_len -= 1;
            const f = cw.fiber_cache[cw.fiber_cache_len].?;
            cw.fiber_cache[cw.fiber_cache_len] = null;
            return f;
        }
    }
    mutexLock(&g_fiber_pool_mu);
    if (g_fiber_pool_len > 0) {
        g_fiber_pool_len -= 1;
        const f = g_fiber_pool[g_fiber_pool_len].?;
        g_fiber_pool[g_fiber_pool_len] = null;
        mutexUnlock(&g_fiber_pool_mu);
        return f;
    }
    mutexUnlock(&g_fiber_pool_mu);
    const f: *TkyFiber = @ptrCast(@alignCast(rc.xcalloc(1, @sizeOf(TkyFiber), "tky_fiber_create").?));
    f.* = .{};
    mutexInit(&f.wait_mu);
    return f;
}

fn fiberStructFree(f: *TkyFiber) void {
    if (@atomicLoad(u8, &g_sched.shutdown, .acquire) == 0) {
        if (currentWorker()) |cw| {
            if (cw.fiber_cache_len < WORKER_FIBER_CACHE_CAP) {
                cw.fiber_cache[cw.fiber_cache_len] = f;
                cw.fiber_cache_len += 1;
                return;
            }
        }
        mutexLock(&g_fiber_pool_mu);
        if (g_fiber_pool_len < GLOBAL_FIBER_POOL_CAP) {
            g_fiber_pool[g_fiber_pool_len] = f;
            g_fiber_pool_len += 1;
            mutexUnlock(&g_fiber_pool_mu);
            return;
        }
        mutexUnlock(&g_fiber_pool_mu);
    }
    mutexDestroy(&f.wait_mu);
    std.c.free(@ptrCast(f));
}

inline fn envCleanupMask(f: *TkyFiber) void {
    for (0..f.env_mask.len) |w| {
        var bits = f.env_mask[w];
        if (bits == 0) continue;
        while (bits != 0) {
            const bit: u6 = @intCast(@ctz(bits));
            const idx = (w << 6) | bit;
            rc.release(f.env.caps[idx]);
            f.env.caps[idx] = abi.tkyUnit();
            bits &= bits - 1;
        }
        f.env_mask[w] = 0;
    }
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

fn workerDrainFiberCache(w: *TkyWorker) void {
    while (w.fiber_cache_len > 0) {
        w.fiber_cache_len -= 1;
        if (w.fiber_cache[w.fiber_cache_len]) |f| {
            mutexDestroy(&f.wait_mu);
            std.c.free(@ptrCast(f));
            w.fiber_cache[w.fiber_cache_len] = null;
        }
    }
}

fn globalDrainFiberPool() void {
    mutexLock(&g_fiber_pool_mu);
    while (g_fiber_pool_len > 0) {
        g_fiber_pool_len -= 1;
        if (g_fiber_pool[g_fiber_pool_len]) |f| {
            mutexDestroy(&f.wait_mu);
            std.c.free(@ptrCast(f));
            g_fiber_pool[g_fiber_pool_len] = null;
        }
    }
    mutexUnlock(&g_fiber_pool_mu);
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
    globalDrainFiberPool();
}

fn fiberUnref(f_opt: ?*TkyFiber) void {
    const f = f_opt orelse return;
    if (@atomicRmw(u32, &f.refs, .Sub, 1, .acq_rel) == 1) {
        envCleanupMask(f);
        rc.release(f.thunk);
        f.thunk = abi.tkyUnit();
        rc.release(f.outcome.value);
        f.outcome.value = abi.tkyUnit();
        rc.release(f.wait_wake_obj);
        f.wait_wake_obj = abi.tkyUnit();
        if (builtin.sanitize_thread) {
            if (f.tsan_fiber) |tf| {
                tsan.__tsan_destroy_fiber(tf);
                f.tsan_fiber = null;
            }
        }
        fiberStackFree(f.stack_mmap, f.stack_total_size);
        f.stack_mmap = null;
        f.stack_total_size = 0;
        fiberStructFree(f);
    }
}

fn schedEnqueue(f: *TkyFiber) void {
    mutexLock(&g_sched.run_mu);
    f.next = null;
    if (g_sched.run_tail) |tail| {
        tail.next = f;
        g_sched.run_tail = f;
    } else {
        g_sched.run_head = f;
        g_sched.run_tail = f;
    }
    condSignal(&g_sched.run_cv);
    mutexUnlock(&g_sched.run_mu);
}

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

fn timerHeapPushLocked(wake_ns: i64, f: *TkyFiber) void {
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
    timerHeapPushLocked(wake_ns, f);
    condSignal(&g_sched.timer_cv);
    mutexUnlock(&g_sched.timer_mu);
}

fn fiberCancel(f_opt: ?*TkyFiber) void {
    const f = f_opt orelse return;
    @atomicStore(u32, &f.ctx.cancelled, 1, .release);
    // Wake timer thread so sleeping cancelled fibers wake immediately
    mutexLock(&g_sched.timer_mu);
    condSignal(&g_sched.timer_cv);
    mutexUnlock(&g_sched.timer_mu);
    // Wake sync-primitive waiter if parked (wait_mu unlocked before invoking wake_fn)
    mutexLock(&f.wait_mu);
    const wake_fn = f.wait_wake_fn;
    const wake_obj = f.wait_wake_obj;
    f.wait_wake_fn = null;
    f.wait_wake_obj = abi.tkyUnit();
    mutexUnlock(&f.wait_mu);
    if (wake_fn) |wfn| {
        const arg: ?*anyopaque = if (wake_obj.tag == abi.TKY_TAG_OBJ) @ptrCast(wake_obj.payload.obj) else null;
        wfn(f, arg);
        rc.release(wake_obj);
    }
}

fn timerThreadMain(_: ?*anyopaque) callconv(.c) ?*anyopaque {
    mutexLock(&g_sched.timer_mu);
    while (@atomicLoad(u8, &g_sched.shutdown, .acquire) == 0) {
        const now = monotonicNowNs();

        // First wake any unmasked cancelled sleeping fibers immediately
        var i: usize = 0;
        while (i < g_sched.timer_len) {
            const timers = g_sched.timers.?;
            const f = timers[i].fiber;
            if (abi.isCancelled(&f.ctx)) {
                g_sched.timer_len -= 1;
                timers[i] = timers[g_sched.timer_len];
                schedEnqueue(f);
            } else {
                i += 1;
            }
        }
        // Re-heapify
        var h: usize = g_sched.timer_len / 2;
        while (h > 0) : (h -= 1) {
            timerHeapSiftDownLocked(h - 1);
        }

        while (g_sched.timer_len > 0 and g_sched.timers.?[0].wake_ns <= now) {
            const item = timerHeapPopLocked();
            schedEnqueue(item.fiber);
        }

        if (@atomicLoad(u8, &g_sched.shutdown, .acquire) != 0) break;

        if (g_sched.timer_len == 0) {
            condWait(&g_sched.timer_cv, &g_sched.timer_mu);
        } else {
            var wait_ns = g_sched.timers.?[0].wake_ns -| now;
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

fn fiberCreate(is_main: bool, main_fn: ?abi.TkyMainFn, thunk: abi.TkyVal, env: ?*const abi.TkyEnv) *TkyFiber {
    g_fiber_stack_cfg_once.call(initFiberStackCfg);
    const page_size = g_fiber_page_size;
    const parent = if (is_main) null else currentWorker();
    var total_size = g_fiber_default_stack_total;
    if (parent) |pw| {
        if (pw.current) |cur| {
            if (cur.child_stack_total > total_size) {
                total_size = cur.child_stack_total;
            }
        }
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
    const f = fiberStructAlloc();

    // Reset all fields except f.env (guaranteed all-unit) and f.wait_mu (already initialized).
    f.cpu = .{};
    f.ctx = .{};
    f.stack_mmap = mem;
    f.stack_total_size = total_size;
    f.child_stack_total = if (parent) |pw| (if (pw.current) |cur| cur.child_stack_total else 0) else 0;
    f.jobs = if (parent) |pw| (if (pw.current) |cur| cur.jobs else g_sched.num_workers) else g_sched.num_workers;
    f.is_main = is_main;
    f.main_fn = main_fn;
    f.native_fn = null;
    f.native_arg = null;
    rc.tky_promote_shared_val(thunk);
    f.thunk = rc.retain(thunk);
    f.env_mask = @splat(0);
    if (env) |e| {
        const cur_opt: ?*TkyFiber = if (parent) |pw| pw.current else null;
        if (cur_opt != null and @intFromPtr(e) == @intFromPtr(&cur_opt.?.env)) {
            const cur = cur_opt.?;
            for (0..cur.env_mask.len) |w| {
                var bits = cur.env_mask[w];
                if (bits == 0) continue;
                var out_bits: u64 = 0;
                while (bits != 0) {
                    const bit: u6 = @intCast(@ctz(bits));
                    const idx = (w << 6) | bit;
                    rc.tky_promote_shared_val(e.caps[idx]);
                    f.env.caps[idx] = rc.retain(e.caps[idx]);
                    out_bits |= (@as(u64, 1) << bit);
                    bits &= bits - 1;
                }
                f.env_mask[w] = out_bits;
            }
        } else {
            for (0..abi.MAX_CAPS) |i| {
                if (e.caps[i].tag == abi.TKY_TAG_UNIT) continue;
                rc.tky_promote_shared_val(e.caps[i]);
                f.env.caps[i] = rc.retain(e.caps[i]);
                f.env_mask[i >> 6] |= (@as(u64, 1) << @intCast(i & 63));
            }
        }
    }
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
    }
    @atomicStore(u32, &f.ctx.cancelled, 0, .monotonic);
    @atomicStore(u32, &f.ctx.cancel_mask_depth, 0, .monotonic);
    f.ctx.fiber = @ptrCast(f);
    f.status = abi.TKY_DONE_OK;
    f.outcome = .{};
    f.park_kind = .none;
    f.wake_ns = 0;
    f.join_target = null;
    f.park_commit_fn = null;
    f.park_commit_arg = null;
    f.wait_wake_fn = null;
    f.wait_wake_obj = abi.tkyUnit();
    @atomicStore(usize, &f.join_state, JOIN_NONE, .monotonic);
    f.zip_group = null;
    f.next = null;
    @atomicStore(u32, &f.refs, 2, .monotonic); // 1 for scheduler, 1 for parent/caller
    if (builtin.sanitize_thread) {
        f.tsan_fiber = tsan.__tsan_create_fiber(0);
    }

    const stack_top: usize = (@intFromPtr(mem) + total_size) & ~@as(usize, 15);
    switch (builtin.target.cpu.arch) {
        .aarch64 => {
            f.cpu.regs[0] = @intFromPtr(f); // x19 = TkyFiber*
            f.cpu.regs[10] = 0; // x29 (fp) = 0
            f.cpu.regs[11] = @intFromPtr(&tky_fiber_trampoline); // x30 (lr)
            f.cpu.regs[12] = @intCast(stack_top); // sp (16-byte aligned)
        },
        .x86_64 => {
            // x86_64 SysV ABI: stack must be 16-byte aligned before `call`, so trampoline jumps directly.
            f.cpu.regs[2] = @intFromPtr(f); // r12 = TkyFiber*
            f.cpu.regs[1] = 0; // rbp = 0
            f.cpu.regs[6] = @intCast(stack_top); // rsp
            f.cpu.regs[7] = @intFromPtr(&tky_fiber_trampoline); // rip
        },
        else => @compileError("Unsupported architecture for Tsukuyomi stackful fiber initialization"),
    }

    return f;
}

noinline fn fiberYieldToSched(f: *TkyFiber, kind: ParkKind) void {
    const w = currentWorker().?;
    f.park_kind = kind;
    if (builtin.sanitize_thread) {
        tsan.__tsan_switch_to_fiber(w.tsan_sched_fiber, 0);
    }
    tky_ctx_switch(&f.cpu, &w.sched_ctx);
    // Resumed on a (possibly different!) worker thread.
    f.ctx.worker_id = currentWorker().?.id;
}

pub export fn tky_fiber_entry(raw_f: *anyopaque) callconv(.c) void {
    const f: *TkyFiber = @ptrCast(@alignCast(raw_f));
    f.ctx.worker_id = currentWorker().?.id;

    if (f.is_main and f.main_fn != null) {
        f.status = f.main_fn.?(&f.ctx, &f.env, &f.outcome);
    } else if (f.native_fn) |nfn| {
        f.status = nfn(&f.ctx, &f.env, f.native_arg, &f.outcome);
    } else {
        const unit_arg = [_]abi.TkyVal{abi.tkyUnit()};
        f.status = rc.tky_closure_call(&f.ctx, &f.env, f.thunk, 1, &unit_arg, &f.outcome);
    }

    // Release fiber's retained thunk and env entries BEFORE parking as DONE
    rc.release(f.thunk);
    f.thunk = abi.tkyUnit();
    envCleanupMask(f);

    // Structured concurrency: zip/all cancels siblings on error; race cancels losers on first completion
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
    fiberYieldToSched(f, .done);
    // Never returns
    std.c.abort();
}

fn workerThreadMain(arg: ?*anyopaque) callconv(.c) ?*anyopaque {
    const w: *TkyWorker = @ptrCast(@alignCast(arg.?));
    _ = std.c.pthread_setspecific(g_worker_key, @ptrCast(w));
    if (builtin.sanitize_thread) {
        w.tsan_sched_fiber = tsan.__tsan_get_current_fiber();
    }

    while (true) {
        mutexLock(&g_sched.run_mu);
        while (g_sched.run_head == null and @atomicLoad(u8, &g_sched.shutdown, .acquire) == 0) {
            condWait(&g_sched.run_cv, &g_sched.run_mu);
        }
        if (@atomicLoad(u8, &g_sched.shutdown, .acquire) != 0 and g_sched.run_head == null) {
            mutexUnlock(&g_sched.run_mu);
            break;
        }
        const f = g_sched.run_head.?;
        g_sched.run_head = f.next;
        if (g_sched.run_head == null) g_sched.run_tail = null;
        f.next = null;
        mutexUnlock(&g_sched.run_mu);

        // Run fiber on its own stack
        w.current = f;
        f.ctx.worker_id = w.id;
        f.ctx.reductions = abi.REDUCTION_BUDGET;
        f.ctx.fuel = if (@atomicLoad(i32, &g_sched.live_fibers, .acquire) <= 1)
            abi.SINGLE_FIBER_FUEL_BUDGET
        else
            abi.FUEL_BUDGET;
        f.park_kind = .none;

        if (builtin.sanitize_thread) {
            tsan.__tsan_switch_to_fiber(f.tsan_fiber, 0);
        }
        tky_ctx_switch(&w.sched_ctx, &f.cpu);

        // CRITICAL M:N SAFETY: Back on worker's scheduler stack!
        // Only NOW is it safe to expose `f` to other worker threads.
        w.current = null;

        switch (f.park_kind) {
            .requeue => schedEnqueue(f),
            .timer => schedParkTimer(f, f.wake_ns),
            .join => {
                const target = f.join_target.?;
                f.join_target = null;
                if (@cmpxchgStrong(usize, &target.join_state, JOIN_NONE, @intFromPtr(f), .acq_rel, .acquire) != null) {
                    schedEnqueue(f);
                }
            },
            .wait => {
                const commit = f.park_commit_fn.?;
                const carg = f.park_commit_arg;
                f.park_commit_fn = null;
                f.park_commit_arg = null;
                commit(f, carg);
            },
            .done => {
                const prev = @atomicRmw(usize, &f.join_state, .Xchg, JOIN_DONE, .acq_rel);
                if (prev != JOIN_NONE and prev != JOIN_DONE) {
                    schedEnqueue(@ptrFromInt(prev));
                }
                if (f.is_main) {
                    mutexLock(&g_sched.run_mu);
                    @atomicStore(u8, &g_sched.shutdown, 1, .release);
                    condBroadcast(&g_sched.run_cv);
                    mutexUnlock(&g_sched.run_mu);

                    mutexLock(&g_sched.timer_mu);
                    condBroadcast(&g_sched.timer_cv);
                    mutexUnlock(&g_sched.timer_mu);
                }
                _ = @atomicRmw(i32, &g_sched.live_fibers, .Sub, 1, .acq_rel);
                fiberUnref(f); // drop scheduler's ref
            },
            .none => {},
        }
    }
    workerDrainStackCache(w);
    workerDrainFiberCache(w);
    rc.tlsCleanupCurrentThread();
    return null;
}

// ============================================================================
// Safepoint & Core Fiber Primitives
// ============================================================================

pub export fn tky_safepoint_slow(ctx: *abi.TkyFiberCtx) callconv(.c) c_int {
    if (abi.isCancelled(ctx)) {
        ctx.fuel = -1;
        return abi.TKY_DONE_CANCELLED;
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
    const f: *TkyFiber = @ptrCast(@alignCast(ctx.fiber.?));
    if (abi.isCancelled(ctx)) return abi.TKY_DONE_CANCELLED;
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
    f.wake_ns = monotonicNowNs() +| delay_ns;
    fiberYieldToSched(f, .timer);
    if (abi.isCancelled(ctx)) return abi.TKY_DONE_CANCELLED;
    return abi.TKY_DONE_OK;
}

fn fiberJoinRaw(ctx: *abi.TkyFiberCtx, target: *TkyFiber) void {
    const self: *TkyFiber = @ptrCast(@alignCast(ctx.fiber.?));
    if (@atomicLoad(usize, &target.join_state, .acquire) == JOIN_DONE) {
        return;
    }
    self.join_target = target;
    fiberYieldToSched(self, .join);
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
        // Matches csrc/tky_rt.c & tests/tsan_stress.c: unjoined detached fibers keep
        // running; outcome.value is released in fiberUnref once both scheduler and handle drop refs.
        fiberUnref(fiber);
        h.fiber = null;
    }
}

pub export fn tky_fiber_fork(
    _: *abi.TkyFiberCtx,
    env: ?*const abi.TkyEnv,
    thunk: abi.TkyVal,
    out: *abi.TkyOutcome,
) callconv(.c) c_int {
    const child = fiberCreate(false, null, thunk, env);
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
    h.joined = true;
    out.value = target.outcome.value;
    target.outcome.value = abi.tkyUnit();
    return target.status;
}

pub export fn tky_fiber_zip(
    ctx: *abi.TkyFiberCtx,
    env: ?*const abi.TkyEnv,
    left_thunk: abi.TkyVal,
    right_thunk: abi.TkyVal,
    out: *abi.TkyOutcome,
) callconv(.c) c_int {
    const left = fiberCreate(false, null, left_thunk, env);
    const right = fiberCreate(false, null, right_thunk, env);

    const group: *TkyZipGroup = @ptrCast(@alignCast(rc.xcalloc(1, @sizeOf(TkyZipGroup), "tky_fiber_zip").?));
    group.* = .{};
    mutexInit(&group.mu);
    @atomicStore(u32, &group.refs, 2, .monotonic);
    group.count = 2;
    const fibers: [*]?*TkyFiber = @ptrCast(@alignCast(rc.xcalloc(2, @sizeOf(?*TkyFiber), "tky_fiber_zip").?));
    fibers[0] = left;
    fibers[1] = right;
    group.fibers = fibers;
    left.zip_group = group;
    right.zip_group = group;

    schedEnqueue(left);
    schedEnqueue(right);

    // Structured concurrency: ALWAYS await BOTH children before returning
    fiberJoinRaw(ctx, left);
    fiberJoinRaw(ctx, right);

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
        out.value = rc.tky_box_new(abi.TKY_OBJ_TUPLE, 0, 2, &pair);
        rc.release(lv);
        rc.release(rv);
        return abi.TKY_DONE_OK;
    }

    if (ls == abi.TKY_DONE_ERR) {
        rc.release(rv);
        out.value = lv;
        return abi.TKY_DONE_ERR;
    }
    if (rs == abi.TKY_DONE_ERR) {
        rc.release(lv);
        out.value = rv;
        return abi.TKY_DONE_ERR;
    }

    rc.release(lv);
    rc.release(rv);
    out.value = abi.tkyUnit();
    return abi.TKY_DONE_CANCELLED;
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

    const n_usize: usize = @intCast(n);
    const group: *TkyZipGroup = @ptrCast(@alignCast(rc.xcalloc(1, @sizeOf(TkyZipGroup), "tky_fiber_all").?));
    group.* = .{};
    mutexInit(&group.mu);
    @atomicStore(u32, &group.refs, n, .monotonic);
    group.count = n;
    const g_fibers: [*]?*TkyFiber = @ptrCast(@alignCast(rc.xcalloc(n_usize, @sizeOf(?*TkyFiber), "tky_fiber_all").?));
    group.fibers = g_fibers;

    const children: [*]*TkyFiber = @ptrCast(@alignCast(rc.xcalloc(n_usize, @sizeOf(*TkyFiber), "tky_fiber_all").?));
    for (0..n_usize) |i| {
        const thunk = rc.tky_box_get(thunk_list, @intCast(i));
        const child = fiberCreate(false, null, thunk, env);
        child.zip_group = group;
        children[i] = child;
        g_fibers[i] = child;
        rc.release(thunk);
    }
    for (0..n_usize) |i| {
        schedEnqueue(children[i]);
    }
    for (0..n_usize) |i| {
        fiberJoinRaw(ctx, children[i]);
    }

    var final_status: c_int = abi.TKY_DONE_OK;
    var err_val = abi.tkyUnit();
    const vals: [*]abi.TkyVal = @ptrCast(@alignCast(rc.xcalloc(n_usize, @sizeOf(abi.TkyVal), "tky_fiber_all").?));
    for (0..n_usize) |i| {
        vals[i] = abi.tkyUnit();
    }

    for (0..n_usize) |i| {
        const cs = children[i].status;
        if (cs == abi.TKY_DONE_ERR and final_status != abi.TKY_DONE_ERR) {
            // Prioritize TKY_DONE_ERR over TKY_DONE_CANCELLED (matches tky_fiber_zip)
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
        out.value = rc.tky_list_new(n, vals);
        for (0..n_usize) |i| rc.release(vals[i]);
        std.c.free(@ptrCast(vals));
        return abi.TKY_DONE_OK;
    }

    for (0..n_usize) |i| rc.release(vals[i]);
    std.c.free(@ptrCast(vals));
    out.value = err_val;
    return final_status;
}

// ============================================================================
// Structured Scope Finalizers
// ============================================================================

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

    // Unconditionally run release_fn(resource) with cancel_mask_depth incremented
    // so concurrent sibling cancellations neither interrupt finalizers nor get lost.
    _ = @atomicRmw(u32, &ctx.cancel_mask_depth, .Add, 1, .acq_rel);
    var rel_out: abi.TkyOutcome = .{};
    _ = rc.tky_closure_call(ctx, env, release_fn, 1, &resource, &rel_out);
    rc.release(rel_out.value);
    _ = @atomicRmw(u32, &ctx.cancel_mask_depth, .Sub, 1, .acq_rel);

    rc.release(resource[0]);
    out.* = use_out;
    return use_st;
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
// Race & Timeout
// ============================================================================

pub export fn tky_fiber_race(
    ctx: *abi.TkyFiberCtx,
    env: ?*const abi.TkyEnv,
    left_thunk: abi.TkyVal,
    right_thunk: abi.TkyVal,
    out: *abi.TkyOutcome,
) callconv(.c) c_int {
    const left = fiberCreate(false, null, left_thunk, env);
    const right = fiberCreate(false, null, right_thunk, env);

    const group: *TkyZipGroup = @ptrCast(@alignCast(rc.xcalloc(1, @sizeOf(TkyZipGroup), "tky_fiber_race").?));
    group.* = .{};
    mutexInit(&group.mu);
    @atomicStore(u32, &group.refs, 3, .monotonic); // left, right, and caller
    group.count = 2;
    const fibers: [*]?*TkyFiber = @ptrCast(@alignCast(rc.xcalloc(2, @sizeOf(?*TkyFiber), "tky_fiber_race").?));
    fibers[0] = left;
    fibers[1] = right;
    group.fibers = fibers;
    group.is_race = true;
    group.winner = -1;
    left.zip_group = group;
    right.zip_group = group;

    schedEnqueue(left);
    schedEnqueue(right);

    // Structured concurrency: ALWAYS await BOTH children so loser finalizers finish
    fiberJoinRaw(ctx, left);
    fiberJoinRaw(ctx, right);

    const winner = group.winner;
    zipGroupUnref(group);

    const ls = left.status;
    const rs = right.status;
    const lv = left.outcome.value;
    const rv = right.outcome.value;
    left.outcome.value = abi.tkyUnit();
    right.outcome.value = abi.tkyUnit();

    fiberUnref(left);
    fiberUnref(right);

    if (winner == 1) {
        rc.release(lv);
        out.value = rv;
        return rs;
    }
    rc.release(rv);
    out.value = lv;
    return ls;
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

pub export fn tky_clock_timeout(
    ctx: *abi.TkyFiberCtx,
    env: ?*const abi.TkyEnv,
    ms: i64,
    thunk: abi.TkyVal,
    out: *abi.TkyOutcome,
) callconv(.c) c_int {
    const ms_val = [_]abi.TkyVal{abi.tkyInt(ms)};
    const timer_thunk = rc.tky_closure_new(timeoutSleepTrampoline, 1, &ms_val);

    const work = fiberCreate(false, null, thunk, env);
    const timer = fiberCreate(false, null, timer_thunk, env);
    rc.release(timer_thunk);

    const group: *TkyZipGroup = @ptrCast(@alignCast(rc.xcalloc(1, @sizeOf(TkyZipGroup), "tky_clock_timeout").?));
    group.* = .{};
    mutexInit(&group.mu);
    @atomicStore(u32, &group.refs, 3, .monotonic);
    group.count = 2;
    const fibers: [*]?*TkyFiber = @ptrCast(@alignCast(rc.xcalloc(2, @sizeOf(?*TkyFiber), "tky_clock_timeout").?));
    fibers[0] = work;
    fibers[1] = timer;
    group.fibers = fibers;
    group.is_race = true;
    group.winner = -1;
    work.zip_group = group;
    timer.zip_group = group;

    schedEnqueue(work);
    schedEnqueue(timer);

    fiberJoinRaw(ctx, work);
    fiberJoinRaw(ctx, timer);

    const winner = group.winner;
    zipGroupUnref(group);

    const ws = work.status;
    const wv = work.outcome.value;
    work.outcome.value = abi.tkyUnit();
    rc.release(timer.outcome.value);
    timer.outcome.value = abi.tkyUnit();

    fiberUnref(work);
    fiberUnref(timer);

    if (winner == 0) {
        out.value = wv;
        return ws;
    }

    rc.release(wv);
    var msg_buf: [128]u8 = undefined;
    const msg_slice = std.fmt.bufPrint(&msg_buf, "operation timed out after {d}ms", .{ms}) catch "operation timed out";
    const msg_arr = [_]abi.TkyVal{rc.makeStr(msg_slice)};
    out.value = rc.tky_box_new(abi.TKY_OBJ_ERROR, abi.BUILTIN_TIMEOUT_ERROR_TAG, 1, &msg_arr);
    rc.release(msg_arr[0]);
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
        // st == TKY_DONE_ERR
        if (s.max_retries >= 0 and attempt >= s.max_retries) {
            out.* = res;
            return abi.TKY_DONE_ERR;
        }
        rc.release(res.value);

        var delay_ms: i64 = 0;
        if (s.delay_kind == 1) {
            delay_ms = s.base_ms;
        } else if (s.delay_kind == 2) {
            const shift: u6 = if (attempt >= 0 and attempt < 30) @intCast(attempt) else 30;
            const max_i64: u64 = @intCast(std.math.maxInt(i64));
            if (s.base_ms <= 0) {
                delay_ms = 0;
            } else if (@as(u64, @intCast(s.base_ms)) > (max_i64 >> shift)) {
                delay_ms = std.math.maxInt(i64);
            } else {
                delay_ms = @intCast(@as(u64, @intCast(s.base_ms)) << shift);
            }
        }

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
// Fiber-Parking Waiter Helpers
// ============================================================================

inline fn fiberIsCancelledUnmasked(f: *const TkyFiber) bool {
    return abi.isCancelled(&f.ctx);
}

fn fiberWaitSet(f: *TkyFiber, wake_fn: WaitWakeFn, obj: *abi.TkyObjHeader) void {
    mutexLock(&f.wait_mu);
    const old = f.wait_wake_obj;
    f.wait_wake_fn = wake_fn;
    f.wait_wake_obj = rc.retain(abi.tkyObj(obj));
    mutexUnlock(&f.wait_mu);
    rc.release(old);
}

fn fiberWaitClear(f: *TkyFiber) void {
    mutexLock(&f.wait_mu);
    const old = f.wait_wake_obj;
    f.wait_wake_fn = null;
    f.wait_wake_obj = abi.tkyUnit();
    mutexUnlock(&f.wait_mu);
    rc.release(old);
}

const TkyWaitList = struct {
    data: ?[*]*TkyFiber = null,
    len: usize = 0,
    cap: usize = 0,
};

fn waitlistPush(wl: *TkyWaitList, f: *TkyFiber) void {
    if (wl.len == wl.cap) {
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
    wl.data.?[wl.len] = f;
    wl.len += 1;
}

fn waitlistPopFront(wl: *TkyWaitList) ?*TkyFiber {
    if (wl.len == 0) return null;
    const data = wl.data.?;
    const f = data[0];
    wl.len -= 1;
    if (wl.len > 0) {
        std.mem.copyForwards(*TkyFiber, data[0..wl.len], data[1 .. wl.len + 1]);
    }
    return f;
}

fn waitlistRemove(wl: *TkyWaitList, f: *TkyFiber) bool {
    const data = wl.data orelse return false;
    for (0..wl.len) |i| {
        if (data[i] == f) {
            wl.len -= 1;
            if (i < wl.len) {
                std.mem.copyForwards(*TkyFiber, data[i..wl.len], data[i + 1 .. wl.len + 1]);
            }
            return true;
        }
    }
    return false;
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
    if (d.completed or fiberIsCancelledUnmasked(f)) {
        mutexUnlock(&d.mu);
        schedEnqueue(f);
        return;
    }
    fiberWaitSet(f, deferredCancelWake, &d.hdr);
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
    const to_wake = d.waiters.data;
    const n = d.waiters.len;
    d.waiters = .{};
    if (to_wake) |tw| {
        for (0..n) |i| {
            fiberWaitClear(tw[i]);
        }
    }
    mutexUnlock(&d.mu);

    if (to_wake) |tw| {
        for (0..n) |i| {
            schedEnqueue(tw[i]);
        }
        std.c.free(@ptrCast(tw));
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
        self.park_commit_arg = @ptrCast(d);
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
    if (!q.bounded or q.len < q.max_cap or fiberIsCancelledUnmasked(f)) {
        mutexUnlock(&q.mu);
        schedEnqueue(f);
        return;
    }
    fiberWaitSet(f, queueOfferCancelWake, &q.hdr);
    waitlistPush(&q.offer_waiters, f);
    mutexUnlock(&q.mu);
}

fn queueTakeParkCommit(f: *TkyFiber, arg: ?*anyopaque) void {
    const q: *TkyQueue = @ptrCast(@alignCast(arg.?));
    mutexLock(&q.mu);
    if (q.len > 0 or fiberIsCancelledUnmasked(f)) {
        mutexUnlock(&q.mu);
        schedEnqueue(f);
        return;
    }
    fiberWaitSet(f, queueTakeCancelWake, &q.hdr);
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
        self.park_commit_arg = @ptrCast(q);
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
        self.park_commit_arg = @ptrCast(q);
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
// Semaphore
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
    if (s.available >= req.need or fiberIsCancelledUnmasked(f)) {
        mutexUnlock(&s.mu);
        schedEnqueue(f);
        return;
    }
    fiberWaitSet(f, semCancelWake, &s.hdr);
    waitlistPush(&s.waiters, f);
    mutexUnlock(&s.mu);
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
        self.park_commit_arg = @ptrCast(&req);
        fiberYieldToSched(self, .wait);
    }

    var body_out: abi.TkyOutcome = .{};
    const body_st = rc.tky_closure_call(ctx, env, thunk, 1, &unit_arg, &body_out);

    _ = @atomicRmw(u32, &ctx.cancel_mask_depth, .Add, 1, .acq_rel);
    mutexLock(&s.mu);
    s.available += permits;
    const to_wake = s.waiters.data;
    const n = s.waiters.len;
    s.waiters = .{};
    if (to_wake) |tw| {
        for (0..n) |i| {
            fiberWaitClear(tw[i]);
        }
    }
    mutexUnlock(&s.mu);
    if (to_wake) |tw| {
        for (0..n) |i| {
            schedEnqueue(tw[i]);
        }
        std.c.free(@ptrCast(tw));
    }
    _ = @atomicRmw(u32, &ctx.cancel_mask_depth, .Sub, 1, .acq_rel);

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
        if (n >= 1 and n <= 128) return @intCast(n);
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
            // Preserve caller stack size for recursive compiler tasks without changing the default stack pool.
            cur.child_stack_total = cur.stack_total_size;
            cur.jobs = if (requested > 0 and requested < limit) @intCast(requested) else @intCast(limit);
        }
    }
}

pub export fn tky_runtime_run(entry: abi.TkyMainFn) callconv(.c) c_int {
    if (builtin.target.os.tag != .windows) {
        _ = signal(@intFromEnum(std.c.SIG.PIPE), SIG_IGN);
    }
    os.resetRuntimeExitState();
    g_worker_key_once.call(initWorkerKey);

    g_sched = .{};
    @atomicStore(u8, &g_sched.shutdown, 0, .monotonic);
    @atomicStore(i32, &g_sched.live_fibers, 0, .monotonic);
    mutexInit(&g_sched.run_mu);
    condInit(&g_sched.run_cv);
    mutexInit(&g_sched.timer_mu);
    condInit(&g_sched.timer_cv);

    g_sched.num_workers = detectWorkerCount();

    var empty_env: abi.TkyEnv = .{};
    const main_fiber = fiberCreate(true, entry, abi.tkyUnit(), &empty_env);
    schedEnqueue(main_fiber);

    var timer_tid: std.c.pthread_t = undefined;
    _ = std.c.pthread_create(&timer_tid, null, timerThreadMain, null);

    const nw: usize = @intCast(g_sched.num_workers);
    const workers: [*]TkyWorker = @ptrCast(@alignCast(rc.xcalloc(nw, @sizeOf(TkyWorker), "tky_runtime_run").?));
    const tids: [*]std.c.pthread_t = @ptrCast(@alignCast(rc.xcalloc(nw, @sizeOf(std.c.pthread_t), "tky_runtime_run").?));

    for (0..nw) |i| {
        workers[i] = .{ .id = @intCast(i + 1) };
        _ = std.c.pthread_create(&tids[i], null, workerThreadMain, @ptrCast(&workers[i]));
    }

    for (0..nw) |i| {
        _ = std.c.pthread_join(tids[i], null);
    }
    _ = std.c.pthread_join(timer_tid, null);

    const main_ok = (main_fiber.status == abi.TKY_DONE_OK or main_fiber.status == abi.TKY_DONE_EXIT);
    os.setMainOk(main_ok);
    const exit_code: c_int = if (main_ok) os.getExitCode() else 1;
    rc.release(main_fiber.outcome.value);
    main_fiber.outcome.value = abi.tkyUnit();
    fiberUnref(main_fiber); // drop caller's ref
    globalDrainStackPool();

    std.c.free(@ptrCast(workers));
    std.c.free(@ptrCast(tids));
    if (g_sched.timers) |timers| std.c.free(@ptrCast(timers));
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
    for (0..num_chunks) |c| {
        const child = fiberCreate(false, null, abi.tkyUnit(), env);
        child.native_fn = native_fn;
        child.native_arg = @ptrCast(tasks_ptr + c * task_stride);
        child.zip_group = group;
        children[c] = child;
        g_fibers[c] = child;
        out_chunks[c] = abi.tkyUnit();
    }

    for (0..num_chunks) |c| {
        schedEnqueue(children[c]);
    }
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
    return fiberCreate(is_main, null, abi.tkyUnit(), null);
}

pub fn fiberUnrefForTest(f: *TkyFiber) void {
    fiberUnref(f);
}

pub fn fiberStackPtr(f: *const TkyFiber) u64 {
    return switch (builtin.target.cpu.arch) {
        .x86_64 => f.cpu.regs[6],
        .aarch64 => f.cpu.regs[12],
        else => 0,
    };
}
