// Single-fiber cooperative runtime (sync + O2-B stackless coroutines) for wasm32-freestanding.
// Implements the full fiber.zig C ABI without pthreads/mmap.

const std = @import("std");
const abi = @import("abi.zig");
const rc = @import("rc.zig");
const wasi = @import("wasi.zig");
const lc = @import("libc_wasm32.zig");
const os = @import("os_wasm32.zig");
const collections = @import("collections.zig");

pub const NativeFiberFn = *const fn (
    ?*abi.TkyFiberCtx,
    ?*const abi.TkyEnv,
    ?*anyopaque,
    ?*abi.TkyOutcome,
) callconv(.c) c_int;

pub var g_main_ok: bool = false;
var g_jobs: i64 = 1;
pub var g_stackless_spawned: i64 = 0;

const ParkKind = enum(u8) {
    none = 0,
    requeue = 1,
    join = 2,
    sleep = 3,
    wait = 4,
};

pub const WasmFiber = struct {
    top_frame: ?*abi.TkyCoroFrame = null,
    shared_env: ?*abi.TkySharedEnv = null,
    next_ready: ?*WasmFiber = null,
    next_sleep: ?*WasmFiber = null,
    next_wait: ?*WasmFiber = null,
    wait_head_ptr: ?*?*WasmFiber = null,
    wake_ns: i64 = 0,
    deadline_ns: i64 = 0,
    park_kind: ParkKind = .none,
    join_target: ?*WasmFiber = null,
    finished: bool = false,
    in_ready: bool = false,
    in_sleep: bool = false,
    in_wait: bool = false,
    cancelled: u32 = 0,
    cancel_mask_depth: u32 = 0,
    status: c_int = abi.TKY_DONE_OK,
    outcome: abi.TkyOutcome = .{},
    resume_status: c_int = abi.TKY_DONE_OK,
    resume_val: abi.TkyVal = .{},
    refs: u32 = 1,
    is_root: bool = false,
    id: u64 = 1,
};

var g_next_fiber_id: u64 = 2;
var g_current_fiber_id: u64 = 1;

pub fn allocFiberId() u64 {
    const id = g_next_fiber_id;
    g_next_fiber_id += 1;
    return id;
}

var g_ready_head: ?*WasmFiber = null;
var g_ready_tail: ?*WasmFiber = null;
var g_sleep_head: ?*WasmFiber = null;
/// Host monotonic time already includes real elapsed sleep. This is only the
/// gap a virtual sleep fast-forwarded beyond that, so the two are not added.
var g_skipped_ns: i64 = 0;

var g_sched_cleanup: ?*const fn () void = null;
var g_fiber_cleanup: ?*const fn (*WasmFiber) void = null;

pub fn wasmFiberRetain(f: *WasmFiber) void {
    f.refs += 1;
}

fn setJoinTarget(self: *WasmFiber, target: ?*WasmFiber) void {
    g_fiber_cleanup = wasmFiberUnref;
    if (self.join_target == target) return;
    if (target) |t| wasmFiberRetain(t);
    const old = self.join_target;
    self.join_target = target;
    if (old) |o| wasmFiberUnref(o);
}

pub const DeadlineCheckFn = *const fn (*abi.TkyFiberCtx, *WasmFiber) void;
var g_deadline_check_hook: ?DeadlineCheckFn = null;

pub fn registerDeadlineCheckHook(hook: DeadlineCheckFn) void {
    // Volatile access prevents LLVM GlobalOpt from shrinking this single-writer
    // internal global into a boolean + direct call to checkDeadlineImpl, which
    // would pull wasi_snapshot_preview1.clock_time_get into pure wasm-cm libraries.
    @as(*volatile ?DeadlineCheckFn, &g_deadline_check_hook).* = hook;
}

inline fn checkDeadline(ctx: *abi.TkyFiberCtx, fib: *WasmFiber) void {
    if (@as(*volatile ?DeadlineCheckFn, &g_deadline_check_hook).*) |hook| hook(ctx, fib);
}

pub fn makeTimeoutError(ms: i64) abi.TkyVal {
    var msg_buf: [128]u8 = undefined;
    const msg_slice = std.fmt.bufPrint(&msg_buf, "operation timed out after {d}ms", .{ms}) catch "operation timed out";
    const msg_arr = [_]abi.TkyVal{rc.makeStr(msg_slice)};
    const err_val = rc.tky_box_new(abi.TKY_OBJ_ERROR, abi.BUILTIN_TIMEOUT_ERROR_TAG, 1, &msg_arr);
    rc.release(msg_arr[0]);
    return err_val;
}

fn sleepPush(f: *WasmFiber) void {
    if (f.in_sleep or f.finished) return;
    g_sched_cleanup = clearSchedulerLists;
    g_fiber_cleanup = wasmFiberUnref;
    wasmFiberRetain(f);
    f.in_sleep = true;
    f.next_sleep = g_sleep_head;
    g_sleep_head = f;
}

pub fn sleepRemove(target: *WasmFiber) bool {
    if (!target.in_sleep) return false;
    var prev: ?*WasmFiber = null;
    var cur = g_sleep_head;
    while (cur) |node| {
        if (node == target) {
            if (prev) |p| {
                p.next_sleep = node.next_sleep;
            } else {
                g_sleep_head = node.next_sleep;
            }
            node.next_sleep = null;
            node.in_sleep = false;
            wasmFiberUnref(node);
            return true;
        }
        prev = node;
        cur = node.next_sleep;
    }
    target.in_sleep = false;
    return false;
}

fn logicalNowNs() i64 {
    return monotonicNowNs() +| g_skipped_ns;
}

fn sleepWakeReady() void {
    const now = logicalNowNs();
    var prev: ?*WasmFiber = null;
    var cur = g_sleep_head;
    while (cur) |node| {
        const next = node.next_sleep;
        if (node.wake_ns <= now or node.cancelled != 0) {
            if (prev) |p| {
                p.next_sleep = next;
            } else {
                g_sleep_head = next;
            }
            node.next_sleep = null;
            node.in_sleep = false;
            if (node.park_kind == .sleep) node.park_kind = .none;
            if (!node.in_ready and !node.finished) {
                node.in_ready = true;
                node.next_ready = null;
                if (g_ready_tail) |t| {
                    t.next_ready = node;
                    g_ready_tail = node;
                } else {
                    g_ready_head = node;
                    g_ready_tail = node;
                }
            } else {
                wasmFiberUnref(node);
            }
        } else {
            prev = node;
        }
        cur = next;
    }
}

/// Ready stays non-empty while a sibling yields. A sleeper whose deadline
/// has already passed must still join that queue, without skipping time.
pub fn sleepWakeDue() bool {
    var cur = g_sleep_head orelse return false;
    const now = logicalNowNs();
    var due = false;
    while (true) {
        if (cur.wake_ns <= now or cur.cancelled != 0) {
            due = true;
            break;
        }
        cur = cur.next_sleep orelse break;
    }
    if (!due) return false;
    sleepWakeReady();
    return true;
}

pub fn sleepWakeEarliest() bool {
    var cur = g_sleep_head orelse return false;
    var min_wake = cur.wake_ns;
    while (cur.next_sleep) |n| {
        cur = n;
        if (cur.wake_ns < min_wake) min_wake = cur.wake_ns;
    }
    const now = logicalNowNs();
    if (min_wake > now) g_skipped_ns +|= min_wake -| now;
    sleepWakeReady();
    return true;
}

pub fn readyPush(f: *WasmFiber) void {
    if (f.in_ready or f.finished) return;
    g_sched_cleanup = clearSchedulerLists;
    g_fiber_cleanup = wasmFiberUnref;
    wasmFiberRetain(f);
    f.in_ready = true;
    f.next_ready = null;
    if (g_ready_tail) |t| {
        t.next_ready = f;
        g_ready_tail = f;
    } else {
        g_ready_head = f;
        g_ready_tail = f;
    }
}

fn readyRemove(target: *WasmFiber) bool {
    if (!target.in_ready) return false;
    var prev: ?*WasmFiber = null;
    var cur = g_ready_head;
    while (cur) |node| {
        if (node == target) {
            if (prev) |p| {
                p.next_ready = node.next_ready;
            } else {
                g_ready_head = node.next_ready;
            }
            if (g_ready_tail == node) {
                g_ready_tail = prev;
            }
            node.next_ready = null;
            node.in_ready = false;
            wasmFiberUnref(node);
            return true;
        }
        prev = node;
        cur = node.next_ready;
    }
    target.in_ready = false;
    return false;
}

pub fn readyPop() ?*WasmFiber {
    const f = g_ready_head orelse return null;
    g_ready_head = f.next_ready;
    if (g_ready_head == null) g_ready_tail = null;
    f.next_ready = null;
    f.in_ready = false;
    return f;
}

pub fn readyCount() usize {
    var n: usize = 0;
    var cur = g_ready_head;
    while (cur) |node| : (cur = node.next_ready) {
        n += 1;
    }
    return n;
}

fn waitDetachNoUnref(f: *WasmFiber) void {
    if (f.wait_head_ptr) |head_ptr| {
        var prev: ?*WasmFiber = null;
        var cur = head_ptr.*;
        while (cur) |node| {
            if (node == f) {
                if (prev) |p| {
                    p.next_wait = node.next_wait;
                } else {
                    head_ptr.* = node.next_wait;
                }
                break;
            }
            prev = node;
            cur = node.next_wait;
        }
    }
    f.next_wait = null;
    f.in_wait = false;
    f.wait_head_ptr = null;
    if (f.park_kind == .wait) f.park_kind = .none;
}

pub fn waitUnlink(f: *WasmFiber) void {
    if (!f.in_wait and f.wait_head_ptr == null) {
        if (f.park_kind == .wait) f.park_kind = .none;
        return;
    }
    waitDetachNoUnref(f);
    wasmFiberUnref(f);
}

pub fn waitPark(f: *WasmFiber, head: *?*WasmFiber) void {
    if (f.finished or f.in_wait) return;
    if (f.in_ready) _ = readyRemove(f);
    if (f.in_sleep) _ = sleepRemove(f);
    wasmFiberRetain(f);
    f.in_wait = true;
    f.park_kind = .wait;
    f.wait_head_ptr = head;
    f.next_wait = head.*;
    head.* = f;
}

pub fn waitWakeAll(head: *?*WasmFiber) void {
    var cur = head.*;
    head.* = null;
    while (cur) |node| {
        const next = node.next_wait;
        node.next_wait = null;
        node.in_wait = false;
        node.wait_head_ptr = null;
        if (node.park_kind == .wait) node.park_kind = .none;
        if (!node.finished) readyPush(node);
        wasmFiberUnref(node);
        cur = next;
    }
}

fn cancelWaiters(head: *?*WasmFiber) void {
    var cur = head.*;
    head.* = null;
    while (cur) |node| {
        const next = node.next_wait;
        node.next_wait = null;
        node.in_wait = false;
        node.wait_head_ptr = null;
        if (node.park_kind == .wait) node.park_kind = .none;
        node.cancelled = 1;
        if (!node.finished) readyPush(node);
        wasmFiberUnref(node);
        cur = next;
    }
}

pub fn checkParkStall() bool {
    if (g_ready_head != null) return false;
    return !sleepWakeEarliest();
}

fn clearSchedulerLists() void {
    while (readyPop()) |f| {
        wasmFiberUnref(f);
    }
    while (g_sleep_head) |f| {
        g_sleep_head = f.next_sleep;
        f.next_sleep = null;
        f.in_sleep = false;
        wasmFiberUnref(f);
    }
}

pub fn wasmFiberUnref(f: *WasmFiber) void {
    if (f.refs <= 1) {
        waitDetachNoUnref(f);
        setJoinTarget(f, null);
        while (f.top_frame) |top| {
            f.top_frame = top.parent;
            top.drop_fn(top);
        }
        rc.tky_shared_env_unref(f.shared_env);
        f.shared_env = null;
        rc.release(f.outcome.value);
        f.outcome.value = abi.tkyUnit();
        rc.release(f.resume_val);
        f.resume_val = abi.tkyUnit();
        if (!f.is_root) lc.wFree(f);
    } else {
        f.refs -= 1;
    }
}

const TkyFiberHandle = extern struct {
    hdr: abi.TkyObjHeader = .{},
    status: c_int = abi.TKY_DONE_OK,
    joined: bool = false,
    _pad: [2]u8 = .{ 0, 0 },
    value: abi.TkyVal = .{},
    wasm_fiber: ?*WasmFiber = null,
};

const TkyDeferred = extern struct {
    hdr: abi.TkyObjHeader = .{},
    resolved: bool = false,
    _pad: [7]u8 = @splat(0),
    value: abi.TkyVal = .{},
    wait_head: ?*WasmFiber = null,
};

pub const QueueStrategy = enum(u8) {
    bounded = 0,
    sliding = 1,
    dropping = 2,
};

pub const QUEUE_STRATEGY_MAX_CAP: usize = 65536;
pub const QUEUE_OFFER_WOULD_BLOCK: i64 = -2;
pub const QUEUE_OFFER_DROPPED: i64 = -1;
pub const QUEUE_OFFER_CLOSED: i64 = 0;
pub const QUEUE_OFFER_ACCEPTED: i64 = 1;
pub const QUEUE_OFFER_SLID: i64 = 2;

const TkyQueue = extern struct {
    hdr: abi.TkyObjHeader = .{},
    bounded: bool = false,
    strategy: QueueStrategy = .bounded,
    closed: bool = false,
    _pad: [5]u8 = @splat(0),
    cap: usize = 0,
    head: usize = 0,
    len: usize = 0,
    buf_cap: usize = 0,
    dropped_count: u64 = 0,
    items: ?[*]abi.TkyVal = null,
    wait_head: ?*WasmFiber = null,
};

const QueueOfferResultWasm = struct {
    outcome: i64,
    must_wait: bool = false,
};

fn queueNewWasm(bounded: bool, strategy: QueueStrategy, cap: i64, clamp_max: bool) abi.TkyVal {
    const q: *TkyQueue = @ptrCast(@alignCast(rc.allocObj(@sizeOf(TkyQueue), abi.TKY_OBJ_QUEUE, 0, queueDrop)));
    q.bounded = bounded;
    q.strategy = strategy;
    q.closed = false;
    q.cap = if (bounded) blk: {
        if (cap < 1) break :blk 1;
        if (clamp_max and cap > @as(i64, QUEUE_STRATEGY_MAX_CAP)) break :blk QUEUE_STRATEGY_MAX_CAP;
        break :blk std.math.cast(usize, cap) orelse rc.tky_oom_abort("Queue.bounded");
    } else 0;
    q.buf_cap = if (bounded) @min(q.cap, @as(usize, 64)) else 16;
    q.head = 0;
    q.len = 0;
    q.dropped_count = 0;
    q.items = @ptrCast(@alignCast(rc.xcalloc(q.buf_cap, @sizeOf(abi.TkyVal), "tky_queue_new").?));
    return abi.tkyObj(&q.hdr);
}

fn queuePushWasm(q: *TkyQueue, v: abi.TkyVal) void {
    if (q.items == null) {
        const init_cap: usize = if (q.bounded) @min(q.cap, @as(usize, 64)) else 16;
        q.items = @ptrCast(@alignCast(rc.xcalloc(init_cap, @sizeOf(abi.TkyVal), "tky_queue_offer").?));
        q.buf_cap = init_cap;
        q.head = 0;
    } else if (q.len == q.buf_cap and (!q.bounded or q.buf_cap < q.cap)) {
        const doubled = std.math.mul(usize, q.buf_cap, 2) catch rc.tky_oom_abort("tky_queue_offer");
        const ncap = if (q.bounded) @min(doubled, q.cap) else doubled;
        const nitems: [*]abi.TkyVal = @ptrCast(@alignCast(rc.xcalloc(ncap, @sizeOf(abi.TkyVal), "tky_queue_offer").?));
        const old = q.items.?;
        for (0..q.len) |i| nitems[i] = old[(q.head + i) % q.buf_cap];
        lc.wFree(old);
        q.items = nitems;
        q.head = 0;
        q.buf_cap = ncap;
    }
    _ = rc.retain(v);
    q.items.?[(q.head + q.len) % q.buf_cap] = v;
    q.len += 1;
}

fn queueTryOfferWasm(q: *TkyQueue, v: abi.TkyVal) QueueOfferResultWasm {
    if (q.closed) return .{ .outcome = QUEUE_OFFER_CLOSED };
    if (!q.bounded or q.len < q.cap) {
        queuePushWasm(q, v);
        waitWakeAll(&q.wait_head);
        return .{ .outcome = QUEUE_OFFER_ACCEPTED };
    }
    return switch (q.strategy) {
        .sliding => blk: {
            const items = q.items.?;
            const evicted = items[q.head];
            items[q.head] = rc.retain(v);
            q.head = (q.head + 1) % q.buf_cap;
            q.dropped_count += 1;
            rc.release(evicted);
            break :blk .{ .outcome = QUEUE_OFFER_SLID };
        },
        .dropping => blk: {
            q.dropped_count += 1;
            break :blk .{ .outcome = QUEUE_OFFER_DROPPED };
        },
        .bounded => .{ .outcome = QUEUE_OFFER_WOULD_BLOCK, .must_wait = true },
    };
}

pub const TkySemaphore = extern struct {
    hdr: abi.TkyObjHeader = .{},
    permits: i64 = 0,
    wait_head: ?*WasmFiber = null,
};

fn semaphoreDrop(obj: ?*abi.TkyObjHeader) callconv(.c) void {
    const o = obj orelse return;
    const s: *TkySemaphore = @ptrCast(@alignCast(o));
    cancelWaiters(&s.wait_head);
}

pub const TkySchedule = extern struct {
    hdr: abi.TkyObjHeader = .{},
    max_retries: i64 = 0,
    base_ms: i64 = 0,
    kind: i32 = 0,
    _pad: i32 = 0,
};

fn fiberHandleDrop(obj: ?*abi.TkyObjHeader) callconv(.c) void {
    const o = obj orelse return;
    const h: *TkyFiberHandle = @ptrCast(@alignCast(o));
    if (h.wasm_fiber) |wf| {
        if (!wf.finished) {
            wf.cancelled = 1;
            if (wf.in_wait) waitUnlink(wf);
            if (wf.in_sleep) _ = sleepRemove(wf);
            if (wf.in_ready) _ = readyRemove(wf);
            var steps: usize = 0;
            while (!wf.finished and steps < 4096) : (steps += 1) {
                if (wf.park_kind == .join) {
                    if (wf.join_target) |jt| {
                        if (!jt.finished) {
                            setJoinTarget(wf, null);
                            wf.park_kind = .none;
                        }
                    }
                }
                stepFiber(wf);
                if (wf.finished) break;
                if (wf.park_kind == .join and wf.join_target != null) break;
                if (wf.in_sleep) _ = sleepRemove(wf);
                if (wf.in_ready) _ = readyRemove(wf);
            }
        }
        wasmFiberUnref(wf);
        h.wasm_fiber = null;
    } else {
        rc.release(h.value);
        h.value = abi.tkyUnit();
    }
}

fn deferredDrop(obj: ?*abi.TkyObjHeader) callconv(.c) void {
    const o = obj orelse return;
    const d: *TkyDeferred = @ptrCast(@alignCast(o));
    cancelWaiters(&d.wait_head);
    if (d.resolved) rc.release(d.value);
}

fn queueDrop(obj: ?*abi.TkyObjHeader) callconv(.c) void {
    const o = obj orelse return;
    const q: *TkyQueue = @ptrCast(@alignCast(o));
    cancelWaiters(&q.wait_head);
    if (q.items) |items| {
        for (0..q.len) |i| {
            rc.release(items[(q.head + i) % q.buf_cap]);
        }
        lc.wFree(items);
    }
}

pub fn monotonicNowNs() i64 {
    return @intCast(wasi.nowNs(wasi.CLOCK_MONOTONIC));
}

pub export fn tky_clock_now_ms() callconv(.c) i64 {
    return @divTrunc(logicalNowNs(), 1_000_000);
}

pub export fn tky_clock_mono_ns() callconv(.c) i64 {
    return logicalNowNs();
}

pub export var g_tky_ffi_monitor: u32 = 0;

pub export fn tky_rt_ffi_handoffs() callconv(.c) i64 {
    return 0;
}

pub export fn tky_rt_enter_ffi_slow(_: ?*abi.TkyFiberCtx) callconv(.c) void {}

pub export fn tky_rt_exit_ffi_slow(_: ?*abi.TkyFiberCtx) callconv(.c) void {}

pub export fn tky_rt_stackless_fibers_spawned() callconv(.c) i64 {
    return g_stackless_spawned;
}

// ============================================================================
// Stackless Coroutine Frame Allocation & Cooperative Driver
// ============================================================================

pub fn allocCoroFrame(comptime T: type, resume_fn: abi.TkyCoroPollFn, drop_fn: abi.TkyCoroDropFn) *T {
    comptime {
        if (@offsetOf(T, "hdr") != 0) @compileError("coro frame must have hdr at offset 0");
    }
    const p: *T = @ptrCast(@alignCast(rc.tky_coro_alloc(@sizeOf(T)).?));
    p.* = .{
        .hdr = .{
            .resume_fn = resume_fn,
            .drop_fn = drop_fn,
            .parent = null,
            .owned_env = null,
            .state = 0,
            .flags = 0,
        },
    };
    return p;
}

fn effectiveEnv(cur: *abi.TkyCoroFrame, base: *const abi.TkyEnv) *const abi.TkyEnv {
    var p: ?*abi.TkyCoroFrame = cur;
    while (p) |fr| : (p = fr.parent) {
        if (fr.owned_env) |oe| return rc.tky_shared_env_ptr(oe);
    }
    return base;
}

pub fn saveAndMaskCancel(ctx: *abi.TkyFiberCtx, fib: *WasmFiber) u32 {
    const saved = fib.cancelled | ctx.cancelled;
    fib.cancel_mask_depth += 1;
    ctx.cancel_mask_depth = fib.cancel_mask_depth;
    fib.cancelled = 0;
    ctx.cancelled = 0;
    return saved;
}

pub fn restoreCancel(ctx: *abi.TkyFiberCtx, fib: *WasmFiber, saved: u32) void {
    if (fib.cancel_mask_depth > 0) fib.cancel_mask_depth -= 1;
    ctx.cancel_mask_depth = fib.cancel_mask_depth;
    fib.cancelled |= saved;
    ctx.cancelled = if (fib.cancel_mask_depth > 0) 0 else fib.cancelled;
}

fn joinTargetCreatesCycle(self: *WasmFiber, target: *WasmFiber) bool {
    var cur: ?*WasmFiber = target;
    var depth: usize = 0;
    while (cur) |node| : (depth += 1) {
        if (node == self) return true;
        if (depth >= 1024) return true;
        cur = node.join_target;
    }
    return false;
}

pub fn stepFiber(fib: *WasmFiber) void {
    if (fib.finished) return;
    if (fib.in_wait and fib.cancelled == 0 and fib.park_kind == .wait) return;
    const prev_id = g_current_fiber_id;
    g_current_fiber_id = fib.id;
    defer g_current_fiber_id = prev_id;
    wasmFiberRetain(fib);
    defer wasmFiberUnref(fib);
    if (fib.in_wait) waitUnlink(fib);
    if (fib.in_ready) _ = readyRemove(fib);
    if (fib.in_sleep) _ = sleepRemove(fib);
    if (fib.park_kind == .join) {
        if (fib.join_target) |t| {
            if (!t.finished) {
                if (fib.cancelled != 0 and fib.cancel_mask_depth == 0) {
                    setJoinTarget(fib, null);
                    fib.park_kind = .none;
                } else if (joinTargetCreatesCycle(fib, t) or (g_ready_head == null and g_sleep_head == null and !t.in_ready and !t.in_sleep and !t.in_wait)) {
                    setJoinTarget(fib, null);
                    fib.park_kind = .none;
                } else {
                    readyPush(fib);
                    return;
                }
            } else {
                setJoinTarget(fib, null);
                fib.park_kind = .none;
            }
        } else {
            fib.park_kind = .none;
        }
    } else if (fib.park_kind == .requeue) {
        fib.park_kind = .none;
    }

    var ctx: abi.TkyFiberCtx = .{
        .reductions = abi.REDUCTION_BUDGET,
        .cancelled = if (fib.cancel_mask_depth > 0) 0 else fib.cancelled,
        .worker_id = 0,
        .cancel_mask_depth = fib.cancel_mask_depth,
        .fiber = @ptrCast(fib),
        .fuel = abi.FUEL_BUDGET,
        ._fuel_pad = 0,
    };
    checkDeadline(&ctx, fib);
    const base_env = rc.tky_shared_env_ptr(fib.shared_env);
    var budget: usize = 4096;
    while (fib.top_frame) |top| {
        if (budget == 0) {
            fib.cancelled |= ctx.cancelled;
            fib.cancel_mask_depth = ctx.cancel_mask_depth;
            if (fib.park_kind == .sleep) {
                sleepPush(fib);
            } else if (fib.park_kind != .wait) {
                fib.park_kind = .requeue;
                readyPush(fib);
            }
            return;
        }
        budget -= 1;
        checkDeadline(&ctx, fib);
        const env = effectiveEnv(top, base_env);
        var out_st: c_int = abi.TKY_DONE_OK;
        var out_val: abi.TkyOutcome = .{};
        const r_st = fib.resume_status;
        const r_val = fib.resume_val;
        fib.resume_status = abi.TKY_DONE_OK;
        fib.resume_val = abi.tkyUnit();
        const poll = top.resume_fn(&ctx, env, top, r_st, r_val, &out_st, &out_val);
        if (poll == abi.TKY_CORO_TAIL_CALL) {
            rc.release(out_val.value);
            continue;
        }
        if (poll == abi.TKY_CORO_SUSPENDED) {
            rc.release(out_val.value);
            fib.cancelled |= ctx.cancelled;
            fib.cancel_mask_depth = ctx.cancel_mask_depth;
            if (fib.park_kind == .sleep) {
                sleepPush(fib);
            } else if (fib.park_kind != .wait) {
                if (fib.park_kind == .none) fib.park_kind = .requeue;
                readyPush(fib);
            }
            return;
        }
        // READY: pop current frame and propagate result to parent or finish fiber.
        const parent = top.parent;
        top.drop_fn(top);
        fib.top_frame = parent;
        if (parent != null) {
            fib.resume_status = out_st;
            fib.resume_val = out_val.value;
        } else {
            fib.cancelled |= ctx.cancelled;
            fib.cancel_mask_depth = ctx.cancel_mask_depth;
            setJoinTarget(fib, null);
            fib.status = out_st;
            fib.outcome = out_val;
            fib.finished = true;
            return;
        }
    }
    setJoinTarget(fib, null);
    fib.finished = true;
}

fn driveFiberToFrame(ctx: *abi.TkyFiberCtx, env: *const abi.TkyEnv, fib: *WasmFiber, stop_parent: ?*abi.TkyCoroFrame, out: *abi.TkyOutcome) c_int {
    const prev_id = g_current_fiber_id;
    g_current_fiber_id = fib.id;
    defer g_current_fiber_id = prev_id;
    wasmFiberRetain(fib);
    defer wasmFiberUnref(fib);
    var cur_st: c_int = abi.TKY_DONE_OK;
    var cur_val: abi.TkyVal = abi.tkyUnit();
    fib.cancel_mask_depth = ctx.cancel_mask_depth;
    while (fib.top_frame) |top| {
        if (top == stop_parent) break;
        checkDeadline(ctx, fib);
        const e = effectiveEnv(top, env);
        var out_st: c_int = abi.TKY_DONE_OK;
        var out_val: abi.TkyOutcome = .{};
        const poll = top.resume_fn(ctx, e, top, cur_st, cur_val, &out_st, &out_val);
        cur_st = abi.TKY_DONE_OK;
        cur_val = abi.tkyUnit();
        if (poll == abi.TKY_CORO_TAIL_CALL) {
            rc.release(out_val.value);
            continue;
        }
        if (poll == abi.TKY_CORO_SUSPENDED) {
            rc.release(out_val.value);
            fib.cancelled |= ctx.cancelled;
            fib.cancel_mask_depth = ctx.cancel_mask_depth;
            if (fib.park_kind == .sleep) {
                const target_wake = fib.wake_ns;
                _ = sleepWakeDue();
                const snap = readyCount();
                var i: usize = 0;
                while (i < snap) : (i += 1) {
                    const other = readyPop() orelse break;
                    const saved_fib = ctx.fiber;
                    stepFiber(other);
                    wasmFiberUnref(other);
                    ctx.fiber = saved_fib;
                }
                const now = logicalNowNs();
                if (target_wake > now) g_skipped_ns +|= target_wake -| now;
                sleepWakeReady();
            } else if (fib.park_kind == .wait or fib.in_wait) {
                var stall_steps: usize = 0;
                while (fib.in_wait and !fib.finished) {
                    if (abi.isCancelled(ctx)) {
                        waitUnlink(fib);
                        if (ctx.cancel_mask_depth == 0) {
                            fib.cancelled = 1;
                            ctx.cancelled = 1;
                        }
                        break;
                    }
                    _ = sleepWakeDue();
                    if (readyPop()) |next| {
                        if (next == fib) {
                            wasmFiberUnref(next);
                            break;
                        }
                        const saved_fib = ctx.fiber;
                        stepFiber(next);
                        wasmFiberUnref(next);
                        ctx.fiber = saved_fib;
                        stall_steps = 0;
                    } else if (!sleepWakeEarliest()) {
                        stall_steps += 1;
                        if (stall_steps > 4096) {
                            waitUnlink(fib);
                            if (ctx.cancel_mask_depth == 0) {
                                fib.cancelled = 1;
                                ctx.cancelled = 1;
                            }
                            break;
                        }
                    }
                }
                if (fib.in_ready) _ = readyRemove(fib);
            } else {
                _ = sleepWakeDue();
                if (readyPop()) |other| {
                    const saved_fib = ctx.fiber;
                    stepFiber(other);
                    wasmFiberUnref(other);
                    ctx.fiber = saved_fib;
                }
            }
            if (fib.park_kind == .join) {
                var join_stalled = false;
                if (fib.join_target) |jt| {
                    wasmFiberRetain(jt);
                    defer wasmFiberUnref(jt);
                    var stall_steps: usize = 0;
                    while (!jt.finished) {
                        if (abi.isCancelled(ctx) or joinTargetCreatesCycle(fib, jt)) {
                            join_stalled = true;
                            break;
                        }
                        _ = sleepWakeDue();
                        if (readyPop()) |next| {
                            const saved_fib = ctx.fiber;
                            stepFiber(next);
                            wasmFiberUnref(next);
                            ctx.fiber = saved_fib;
                        } else if (!sleepWakeEarliest()) {
                            stall_steps += 1;
                            if (stall_steps > 4096) {
                                join_stalled = true;
                                break;
                            }
                            const saved_fib = ctx.fiber;
                            stepFiber(jt);
                            ctx.fiber = saved_fib;
                            if (!jt.finished and !jt.in_ready and !jt.in_sleep and !jt.in_wait) {
                                join_stalled = true;
                                break;
                            }
                        }
                    }
                }
                setJoinTarget(fib, null);
                if (join_stalled) {
                    if (ctx.cancel_mask_depth == 0) {
                        fib.cancelled = 1;
                        ctx.cancelled = 1;
                    } else {
                        while (fib.top_frame) |fr| {
                            if (fr == stop_parent) break;
                            const parent = fr.parent;
                            fr.drop_fn(fr);
                            fib.top_frame = parent;
                        }
                        fib.park_kind = .none;
                        out.value = abi.tkyUnit();
                        return abi.TKY_DONE_CANCELLED;
                    }
                }
            }
            fib.park_kind = .none;
            ctx.cancel_mask_depth = fib.cancel_mask_depth;
            ctx.cancelled = if (fib.cancel_mask_depth > 0) 0 else fib.cancelled;
            continue;
        }
        const parent = top.parent;
        top.drop_fn(top);
        fib.top_frame = parent;
        if (parent == stop_parent) {
            out.* = out_val;
            return out_st;
        }
        cur_st = out_st;
        cur_val = out_val.value;
    }
    out.value = cur_val;
    return cur_st;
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
    g_fiber_cleanup = wasmFiberUnref;
    parent.state = resume_state;
    child.parent = parent;
    const f: *WasmFiber = @ptrCast(@alignCast(ctx.fiber.?));
    f.top_frame = child;
    return abi.TKY_CORO_TAIL_CALL;
}

pub export fn tky_coro_replace_frame(
    ctx: *abi.TkyFiberCtx,
    next: *abi.TkyCoroFrame,
    current: *abi.TkyCoroFrame,
) callconv(.c) c_int {
    g_fiber_cleanup = wasmFiberUnref;
    next.parent = current.parent;
    if (next.owned_env == null and current.owned_env != null) {
        next.owned_env = current.owned_env;
        current.owned_env = null;
    }
    const f: *WasmFiber = @ptrCast(@alignCast(ctx.fiber.?));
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
    g_fiber_cleanup = wasmFiberUnref;
    const f: *WasmFiber = @ptrCast(@alignCast(ctx.fiber.?));
    const saved_top = f.top_frame;
    root.parent = saved_top;
    f.top_frame = root;
    const base_env = env orelse rc.tky_shared_env_ptr(f.shared_env);
    const st = driveFiberToFrame(ctx, base_env, f, saved_top, out);
    f.top_frame = saved_top;
    return st;
}

pub export fn tky_coro_park_yield(
    ctx: *abi.TkyFiberCtx,
    resume_state: i32,
    frame: *abi.TkyCoroFrame,
) callconv(.c) c_int {
    const f: *WasmFiber = @ptrCast(@alignCast(ctx.fiber.?));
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
    const f: *WasmFiber = @ptrCast(@alignCast(ctx.fiber.?));
    frame.state = resume_state;
    f.park_kind = .sleep;
    const span_ns = std.math.mul(i64, ms, 1_000_000) catch std.math.maxInt(i64);
    f.wake_ns = logicalNowNs() +| span_ns;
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
    if (abi.isCancelled(ctx)) {
        out_val.value = abi.tkyUnit();
        out_status.* = abi.TKY_DONE_CANCELLED;
        return abi.TKY_CORO_READY;
    }
    const fobj = abi.tkyValAsObj(fiber_val, abi.TKY_OBJ_FIBER) orelse {
        out_val.value = abi.tkyUnit();
        out_status.* = abi.TKY_DONE_CANCELLED;
        return abi.TKY_CORO_READY;
    };
    const h: *TkyFiberHandle = @ptrCast(@alignCast(fobj));
    if (h.wasm_fiber) |wf| {
        if (wf.finished) {
            out_val.value = rc.retain(wf.outcome.value);
            out_status.* = wf.status;
            return abi.TKY_CORO_READY;
        }
        const self: *WasmFiber = @ptrCast(@alignCast(ctx.fiber.?));
        if (joinTargetCreatesCycle(self, wf) or (!wf.in_ready and !wf.in_sleep and !wf.in_wait and g_ready_head == null and g_sleep_head == null)) {
            out_val.value = abi.tkyUnit();
            out_status.* = abi.TKY_DONE_CANCELLED;
            return abi.TKY_CORO_READY;
        }
        self.park_kind = .join;
        setJoinTarget(self, wf);
        return abi.TKY_CORO_SUSPENDED;
    }
    out_val.value = rc.retain(h.value);
    out_status.* = h.status;
    return abi.TKY_CORO_READY;
}

pub export fn tky_coro_park_deferred_await(
    ctx: *abi.TkyFiberCtx,
    dv: abi.TkyVal,
    _: i32,
    _: *abi.TkyCoroFrame,
    out_status: *c_int,
    out_val: *abi.TkyOutcome,
) callconv(.c) c_int {
    const obj = abi.tkyValAsObj(dv, abi.TKY_OBJ_DEFERRED) orelse {
        out_val.value = abi.tkyUnit();
        out_status.* = abi.TKY_DONE_OK;
        return abi.TKY_CORO_READY;
    };
    const d: *TkyDeferred = @ptrCast(@alignCast(obj));
    if (d.resolved) {
        out_val.value = rc.retain(d.value);
        out_status.* = abi.TKY_DONE_OK;
        return abi.TKY_CORO_READY;
    }
    if (abi.isCancelled(ctx) or checkParkStall()) {
        out_val.value = abi.tkyUnit();
        out_status.* = abi.TKY_DONE_CANCELLED;
        return abi.TKY_CORO_READY;
    }
    const self: *WasmFiber = @ptrCast(@alignCast(ctx.fiber.?));
    waitPark(self, &d.wait_head);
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
    const obj = abi.tkyValAsObj(qv, abi.TKY_OBJ_QUEUE) orelse {
        out_val.value = abi.tkyUnit();
        out_status.* = abi.TKY_DONE_OK;
        return abi.TKY_CORO_READY;
    };
    const q: *TkyQueue = @ptrCast(@alignCast(obj));
    const res = queueTryOfferWasm(q, v);
    if (!res.must_wait) {
        out_status.* = abi.TKY_DONE_OK;
        out_val.value = abi.tkyUnit();
        return abi.TKY_CORO_READY;
    }
    if (abi.isCancelled(ctx) or checkParkStall()) {
        out_val.value = abi.tkyUnit();
        out_status.* = abi.TKY_DONE_CANCELLED;
        return abi.TKY_CORO_READY;
    }
    const self: *WasmFiber = @ptrCast(@alignCast(ctx.fiber.?));
    waitPark(self, &q.wait_head);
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
    const obj = abi.tkyValAsObj(qv, abi.TKY_OBJ_QUEUE) orelse {
        out_val.value = abi.tkyInt(QUEUE_OFFER_CLOSED);
        out_status.* = abi.TKY_DONE_OK;
        return abi.TKY_CORO_READY;
    };
    const q: *TkyQueue = @ptrCast(@alignCast(obj));
    const res = queueTryOfferWasm(q, v);
    if (!res.must_wait) {
        out_status.* = abi.TKY_DONE_OK;
        out_val.value = abi.tkyInt(res.outcome);
        return abi.TKY_CORO_READY;
    }
    if (abi.isCancelled(ctx) or checkParkStall()) {
        out_val.value = abi.tkyUnit();
        out_status.* = abi.TKY_DONE_CANCELLED;
        return abi.TKY_CORO_READY;
    }
    const self: *WasmFiber = @ptrCast(@alignCast(ctx.fiber.?));
    waitPark(self, &q.wait_head);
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
    const obj = abi.tkyValAsObj(qv, abi.TKY_OBJ_QUEUE) orelse {
        out_val.value = abi.tkyUnit();
        out_status.* = abi.TKY_DONE_OK;
        return abi.TKY_CORO_READY;
    };
    const q: *TkyQueue = @ptrCast(@alignCast(obj));
    if (q.len > 0) {
        out_status.* = tky_queue_take(ctx, qv, out_val);
        return abi.TKY_CORO_READY;
    }
    if (abi.isCancelled(ctx) or checkParkStall()) {
        out_val.value = abi.tkyUnit();
        out_status.* = abi.TKY_DONE_CANCELLED;
        return abi.TKY_CORO_READY;
    }
    const self: *WasmFiber = @ptrCast(@alignCast(ctx.fiber.?));
    waitPark(self, &q.wait_head);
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
    const obj = abi.tkyValAsObj(qv, abi.TKY_OBJ_QUEUE) orelse {
        out_val.value = rc.tky_option_none();
        out_status.* = abi.TKY_DONE_OK;
        return abi.TKY_CORO_READY;
    };
    const q: *TkyQueue = @ptrCast(@alignCast(obj));
    if (q.len > 0 or q.closed) {
        out_status.* = tky_queue_take_opt(ctx, qv, out_val);
        return abi.TKY_CORO_READY;
    }
    if (abi.isCancelled(ctx) or checkParkStall()) {
        out_val.value = abi.tkyUnit();
        out_status.* = abi.TKY_DONE_CANCELLED;
        return abi.TKY_CORO_READY;
    }
    const self: *WasmFiber = @ptrCast(@alignCast(ctx.fiber.?));
    waitPark(self, &q.wait_head);
    return abi.TKY_CORO_SUSPENDED;
}

// ============================================================================
// Safepoint & Synchronous / Cooperative Public Fiber API
// ============================================================================

pub export fn tky_safepoint_slow(ctx: *abi.TkyFiberCtx) callconv(.c) c_int {
    if (ctx.fiber) |fp| {
        checkDeadline(ctx, @ptrCast(@alignCast(fp)));
    }
    if (abi.isCancelled(ctx)) {
        ctx.fuel = -1;
        return abi.TKY_DONE_CANCELLED;
    }
    ctx.fuel = abi.SINGLE_FIBER_FUEL_BUDGET;
    return abi.TKY_DONE_OK;
}

pub export fn tky_yield_from_safepoint(ctx: ?*abi.TkyFiberCtx) callconv(.c) c_int {
    if (ctx) |c| {
        if (c.fiber) |fp| {
            checkDeadline(c, @ptrCast(@alignCast(fp)));
        }
        if (abi.isCancelled(c)) return abi.TKY_DONE_CANCELLED;
    }
    return abi.TKY_DONE_OK;
}

pub export fn tky_rt_safepoint(ctx: *abi.TkyFiberCtx) callconv(.c) c_int {
    if (ctx.fiber) |fp| {
        checkDeadline(ctx, @ptrCast(@alignCast(fp)));
    }
    if (abi.isCancelled(ctx)) return abi.TKY_DONE_CANCELLED;
    ctx.reductions -= 1;
    if (ctx.reductions <= 0) ctx.reductions = abi.REDUCTION_BUDGET;
    return abi.TKY_DONE_OK;
}

pub export fn tky_fiber_yield_now(ctx: *abi.TkyFiberCtx) callconv(.c) c_int {
    return tky_yield_from_safepoint(ctx);
}

pub export fn tky_fiber_worker_id(_: *abi.TkyFiberCtx) callconv(.c) i64 {
    return 0;
}

pub export fn tky_rt_current_fiber_id() callconv(.c) i64 {
    return @bitCast(g_current_fiber_id);
}

pub export fn tky_fiber_current_id(ctx: ?*abi.TkyFiberCtx) callconv(.c) i64 {
    if (ctx) |c| {
        if (c.fiber) |raw| {
            const f: *const WasmFiber = @ptrCast(@alignCast(raw));
            if (f.id != 0) return @bitCast(f.id);
        }
    }
    return @bitCast(g_current_fiber_id);
}

pub export fn tky_clock_sleep_ms(ctx: *abi.TkyFiberCtx, _: i64) callconv(.c) c_int {
    return tky_yield_from_safepoint(ctx);
}

pub export fn tky_fiber_fork(
    ctx: *abi.TkyFiberCtx,
    env: ?*const abi.TkyEnv,
    thunk: abi.TkyVal,
    out: *abi.TkyOutcome,
) callconv(.c) c_int {
    const h: *TkyFiberHandle = @ptrCast(@alignCast(rc.allocObj(@sizeOf(TkyFiberHandle), abi.TKY_OBJ_FIBER, 0, fiberHandleDrop)));
    if (abi.tkyValAsObj(thunk, abi.TKY_OBJ_CLOSURE)) |obj| {
        const c: *const abi.TkyClosure = @ptrCast(@alignCast(obj));
        if (c.coro_create_fn != null) {
            const unit_arg = [_]abi.TkyVal{abi.tkyUnit()};
            if (tky_coro_from_closure(thunk, 1, &unit_arg)) |frame| {
                const wf: *WasmFiber = @ptrCast(@alignCast(rc.xcalloc(1, @sizeOf(WasmFiber), "WasmFiber").?));
                wf.* = .{
                    .top_frame = frame,
                    .shared_env = rc.sharedEnvFromRaw(env),
                    .refs = 1,
                    .id = allocFiberId(),
                };
                g_stackless_spawned += 1;
                readyPush(wf);
                h.wasm_fiber = wf;
                out.value = abi.tkyObj(&h.hdr);
                return abi.TKY_DONE_OK;
            }
        }
    }
    const unit_arg = [_]abi.TkyVal{abi.tkyUnit()};
    var child_out: abi.TkyOutcome = .{};
    const st = rc.tky_closure_call(ctx, env, thunk, 1, &unit_arg, &child_out);
    h.status = st;
    h.joined = false;
    h.value = child_out.value;
    h.wasm_fiber = null;
    out.value = abi.tkyObj(&h.hdr);
    return abi.TKY_DONE_OK;
}

pub export fn tky_fiber_join(
    ctx: *abi.TkyFiberCtx,
    fiber_val: abi.TkyVal,
    out: *abi.TkyOutcome,
) callconv(.c) c_int {
    if (abi.isCancelled(ctx)) {
        out.value = abi.tkyUnit();
        return abi.TKY_DONE_CANCELLED;
    }
    const fobj = abi.tkyValAsObj(fiber_val, abi.TKY_OBJ_FIBER) orelse {
        out.value = abi.tkyUnit();
        return abi.TKY_DONE_CANCELLED;
    };
    const h: *TkyFiberHandle = @ptrCast(@alignCast(fobj));
    if (h.wasm_fiber) |wf| {
        wasmFiberRetain(wf);
        defer wasmFiberUnref(wf);
        var stall: usize = 0;
        while (!wf.finished) {
            if (abi.isCancelled(ctx)) {
                out.value = abi.tkyUnit();
                return abi.TKY_DONE_CANCELLED;
            }
            _ = sleepWakeDue();
            if (readyPop()) |next| {
                const saved_fib = ctx.fiber;
                stepFiber(next);
                wasmFiberUnref(next);
                ctx.fiber = saved_fib;
                stall = 0;
            } else if (!sleepWakeEarliest()) {
                stall += 1;
                if (stall > 4096) {
                    out.value = abi.tkyUnit();
                    return abi.TKY_DONE_CANCELLED;
                }
                const saved_fib = ctx.fiber;
                stepFiber(wf);
                ctx.fiber = saved_fib;
                if (wf.in_wait or (!wf.finished and !wf.in_ready and !wf.in_sleep)) {
                    out.value = abi.tkyUnit();
                    return abi.TKY_DONE_CANCELLED;
                }
            }
        }
        out.value = rc.retain(wf.outcome.value);
        return wf.status;
    }
    out.value = rc.retain(h.value);
    return h.status;
}

pub export fn tky_fiber_zip(
    ctx: *abi.TkyFiberCtx,
    env: ?*const abi.TkyEnv,
    left_thunk: abi.TkyVal,
    right_thunk: abi.TkyVal,
    out: *abi.TkyOutcome,
) callconv(.c) c_int {
    const frame = tky_coro_new_fiber_zip(env, left_thunk, right_thunk);
    return tky_coro_drive_sync(ctx, env, frame, out);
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
    var coop_st: c_int = abi.TKY_DONE_OK;
    if (runCooperativeAll(ctx, env, thunk_arr, n, &coop_st, out)) return coop_st;
    const raw = rc.xcalloc(n, @sizeOf(abi.TkyVal), "tky_fiber_all_array").?;
    const vals: [*]abi.TkyVal = @ptrCast(@alignCast(raw));
    defer lc.wFree(raw);
    const unit_arg = [_]abi.TkyVal{abi.tkyUnit()};
    for (0..n) |i| {
        const th = collections.tky_array_get(thunk_arr, @intCast(i));
        var item_out: abi.TkyOutcome = .{};
        const st = rc.tky_closure_call(ctx, env, th, 1, &unit_arg, &item_out);
        rc.release(th);
        if (st != abi.TKY_DONE_OK) {
            for (0..i) |j| rc.release(vals[j]);
            out.value = item_out.value;
            return st;
        }
        vals[i] = item_out.value;
    }
    out.value = collections.tky_array_new(n, vals);
    for (0..n) |j| rc.release(vals[j]);
    return abi.TKY_DONE_OK;
}

pub export fn tky_fiber_race(
    ctx: *abi.TkyFiberCtx,
    env: ?*const abi.TkyEnv,
    left_thunk: abi.TkyVal,
    right_thunk: abi.TkyVal,
    out: *abi.TkyOutcome,
) callconv(.c) c_int {
    var st: c_int = abi.TKY_DONE_OK;
    if (runCooperativeRace(ctx, env, left_thunk, right_thunk, &st, out)) {
        return st;
    }
    const unit_arg = [_]abi.TkyVal{abi.tkyUnit()};
    return rc.tky_closure_call(ctx, env, left_thunk, 1, &unit_arg, out);
}

pub export fn tky_scope_acquire_release(
    ctx: *abi.TkyFiberCtx,
    env: ?*const abi.TkyEnv,
    acquire_thunk: abi.TkyVal,
    release_fn: abi.TkyVal,
    use_fn: abi.TkyVal,
    out: *abi.TkyOutcome,
) callconv(.c) c_int {
    const fib: *WasmFiber = @ptrCast(@alignCast(ctx.fiber.?));
    const unit_arg = [_]abi.TkyVal{abi.tkyUnit()};
    var acq: abi.TkyOutcome = .{};
    const st_a = rc.tky_closure_call(ctx, env, acquire_thunk, 1, &unit_arg, &acq);
    if (st_a != abi.TKY_DONE_OK) {
        out.value = acq.value;
        return st_a;
    }
    var arg = [1]abi.TkyVal{acq.value};
    const st_u = rc.tky_closure_call(ctx, env, use_fn, 1, &arg, out);
    const saved = saveAndMaskCancel(ctx, fib);
    var rel_out: abi.TkyOutcome = .{};
    _ = rc.tky_closure_call(ctx, env, release_fn, 1, &arg, &rel_out);
    rc.release(rel_out.value);
    restoreCancel(ctx, fib, saved);
    rc.release(acq.value);
    return st_u;
}

pub export fn tky_scope_ensuring(
    ctx: *abi.TkyFiberCtx,
    env: ?*const abi.TkyEnv,
    body_thunk: abi.TkyVal,
    finalizer_thunk: abi.TkyVal,
    out: *abi.TkyOutcome,
) callconv(.c) c_int {
    const fib: *WasmFiber = @ptrCast(@alignCast(ctx.fiber.?));
    const unit_arg = [_]abi.TkyVal{abi.tkyUnit()};
    const st = rc.tky_closure_call(ctx, env, body_thunk, 1, &unit_arg, out);
    const saved = saveAndMaskCancel(ctx, fib);
    var fin_out: abi.TkyOutcome = .{};
    _ = rc.tky_closure_call(ctx, env, finalizer_thunk, 1, &unit_arg, &fin_out);
    rc.release(fin_out.value);
    restoreCancel(ctx, fib, saved);
    return st;
}

pub export fn tky_scope_on_interrupt(
    ctx: *abi.TkyFiberCtx,
    env: ?*const abi.TkyEnv,
    body_thunk: abi.TkyVal,
    interrupt_thunk: abi.TkyVal,
    out: *abi.TkyOutcome,
) callconv(.c) c_int {
    const fib: *WasmFiber = @ptrCast(@alignCast(ctx.fiber.?));
    const unit_arg = [_]abi.TkyVal{abi.tkyUnit()};
    const st = rc.tky_closure_call(ctx, env, body_thunk, 1, &unit_arg, out);
    if (st == abi.TKY_DONE_CANCELLED) {
        const saved = saveAndMaskCancel(ctx, fib);
        var int_out: abi.TkyOutcome = .{};
        _ = rc.tky_closure_call(ctx, env, interrupt_thunk, 1, &unit_arg, &int_out);
        rc.release(int_out.value);
        restoreCancel(ctx, fib, saved);
    }
    return st;
}

pub export fn tky_clock_timeout(
    ctx: *abi.TkyFiberCtx,
    env: ?*const abi.TkyEnv,
    ms: i64,
    thunk: abi.TkyVal,
    out: *abi.TkyOutcome,
) callconv(.c) c_int {
    var st: c_int = abi.TKY_DONE_OK;
    runTimeoutRace(ctx, env, ms, thunk, &st, out);
    return st;
}

pub export fn tky_schedule_recurs(n: i64) callconv(.c) abi.TkyVal {
    const s: *TkySchedule = @ptrCast(@alignCast(rc.allocObj(@sizeOf(TkySchedule), abi.TKY_OBJ_SCHEDULE, 0, null)));
    s.max_retries = if (n < 0) 0 else n;
    s.kind = 0;
    return abi.tkyObj(&s.hdr);
}

pub export fn tky_schedule_spaced(ms: i64) callconv(.c) abi.TkyVal {
    const s: *TkySchedule = @ptrCast(@alignCast(rc.allocObj(@sizeOf(TkySchedule), abi.TKY_OBJ_SCHEDULE, 0, null)));
    s.base_ms = ms;
    s.kind = 1;
    return abi.tkyObj(&s.hdr);
}

pub export fn tky_schedule_exponential(base_ms: i64) callconv(.c) abi.TkyVal {
    const s: *TkySchedule = @ptrCast(@alignCast(rc.allocObj(@sizeOf(TkySchedule), abi.TKY_OBJ_SCHEDULE, 0, null)));
    s.base_ms = base_ms;
    s.kind = 2;
    return abi.tkyObj(&s.hdr);
}

pub export fn tky_schedule_max_retries(n: i64, sched: abi.TkyVal) callconv(.c) abi.TkyVal {
    const s: *TkySchedule = @ptrCast(@alignCast(rc.allocObj(@sizeOf(TkySchedule), abi.TKY_OBJ_SCHEDULE, 0, null)));
    if (abi.tkyValAsObj(sched, abi.TKY_OBJ_SCHEDULE)) |obj| {
        const old: *const TkySchedule = @ptrCast(@alignCast(obj));
        s.kind = old.kind;
        s.base_ms = old.base_ms;
    }
    s.max_retries = if (n < 0) 0 else n;
    return abi.tkyObj(&s.hdr);
}

pub export fn tky_schedule_retry(
    ctx: *abi.TkyFiberCtx,
    env: ?*const abi.TkyEnv,
    sched: abi.TkyVal,
    thunk: abi.TkyVal,
    out: *abi.TkyOutcome,
) callconv(.c) c_int {
    var max_r: i64 = 0;
    if (abi.tkyValAsObj(sched, abi.TKY_OBJ_SCHEDULE)) |obj| {
        const s: *const TkySchedule = @ptrCast(@alignCast(obj));
        max_r = s.max_retries;
    }
    const unit_arg = [_]abi.TkyVal{abi.tkyUnit()};
    var attempt: i64 = 0;
    while (true) {
        var res: abi.TkyOutcome = .{};
        const st = rc.tky_closure_call(ctx, env, thunk, 1, &unit_arg, &res);
        if (st == abi.TKY_DONE_OK or attempt >= max_r or st == abi.TKY_DONE_CANCELLED) {
            out.value = res.value;
            return st;
        }
        rc.release(res.value);
        attempt += 1;
    }
}

pub export fn tky_deferred_make() callconv(.c) abi.TkyVal {
    const d: *TkyDeferred = @ptrCast(@alignCast(rc.allocObj(@sizeOf(TkyDeferred), abi.TKY_OBJ_DEFERRED, 0, deferredDrop)));
    d.resolved = false;
    return abi.tkyObj(&d.hdr);
}

pub export fn tky_deferred_succeed(dv: abi.TkyVal, v: abi.TkyVal) callconv(.c) bool {
    const obj = abi.tkyValAsObj(dv, abi.TKY_OBJ_DEFERRED) orelse return false;
    const d: *TkyDeferred = @ptrCast(@alignCast(obj));
    if (d.resolved) return false;
    _ = rc.retain(v);
    d.value = v;
    d.resolved = true;
    waitWakeAll(&d.wait_head);
    return true;
}

pub export fn tky_deferred_await(_: *abi.TkyFiberCtx, dv: abi.TkyVal, out: *abi.TkyOutcome) callconv(.c) c_int {
    const obj = abi.tkyValAsObj(dv, abi.TKY_OBJ_DEFERRED) orelse {
        out.value = abi.tkyUnit();
        return abi.TKY_DONE_OK;
    };
    const d: *TkyDeferred = @ptrCast(@alignCast(obj));
    if (!d.resolved) {
        out.value = abi.tkyUnit();
        return abi.TKY_DONE_CANCELLED;
    }
    _ = rc.retain(d.value);
    out.value = d.value;
    return abi.TKY_DONE_OK;
}

pub export fn tky_queue_bounded(cap: i64) callconv(.c) abi.TkyVal {
    return queueNewWasm(true, .bounded, cap, false);
}

pub export fn tky_queue_unbounded() callconv(.c) abi.TkyVal {
    return queueNewWasm(false, .bounded, 0, false);
}

pub export fn tky_queue_with_strategy(strategy: i64, cap: i64) callconv(.c) abi.TkyVal {
    const strat: QueueStrategy = switch (strategy) {
        1 => .sliding,
        2 => .dropping,
        else => .bounded,
    };
    return queueNewWasm(true, strat, cap, true);
}

pub export fn tky_queue_offer(_: *abi.TkyFiberCtx, qv: abi.TkyVal, v: abi.TkyVal) callconv(.c) c_int {
    const obj = abi.tkyValAsObj(qv, abi.TKY_OBJ_QUEUE) orelse return abi.TKY_DONE_OK;
    const q: *TkyQueue = @ptrCast(@alignCast(obj));
    const res = queueTryOfferWasm(q, v);
    return if (res.must_wait) abi.TKY_DONE_CANCELLED else abi.TKY_DONE_OK;
}

pub export fn tky_queue_offer_ex(_: *abi.TkyFiberCtx, qv: abi.TkyVal, v: abi.TkyVal, out: *abi.TkyOutcome) callconv(.c) c_int {
    const obj = abi.tkyValAsObj(qv, abi.TKY_OBJ_QUEUE) orelse {
        out.value = abi.tkyInt(QUEUE_OFFER_CLOSED);
        return abi.TKY_DONE_OK;
    };
    const q: *TkyQueue = @ptrCast(@alignCast(obj));
    const res = queueTryOfferWasm(q, v);
    if (res.must_wait) {
        out.value = abi.tkyUnit();
        return abi.TKY_DONE_CANCELLED;
    }
    out.value = abi.tkyInt(res.outcome);
    return abi.TKY_DONE_OK;
}

pub export fn tky_queue_try_offer(qv: abi.TkyVal, v: abi.TkyVal) callconv(.c) i64 {
    const obj = abi.tkyValAsObj(qv, abi.TKY_OBJ_QUEUE) orelse return QUEUE_OFFER_CLOSED;
    const q: *TkyQueue = @ptrCast(@alignCast(obj));
    return queueTryOfferWasm(q, v).outcome;
}

pub export fn tky_queue_take(_: *abi.TkyFiberCtx, qv: abi.TkyVal, out: *abi.TkyOutcome) callconv(.c) c_int {
    const obj = abi.tkyValAsObj(qv, abi.TKY_OBJ_QUEUE) orelse {
        out.value = abi.tkyUnit();
        return abi.TKY_DONE_OK;
    };
    const q: *TkyQueue = @ptrCast(@alignCast(obj));
    if (q.len == 0) {
        out.value = abi.tkyUnit();
        return abi.TKY_DONE_CANCELLED;
    }
    const items = q.items.?;
    out.value = items[q.head];
    items[q.head] = abi.tkyUnit();
    q.head = (q.head + 1) % q.buf_cap;
    q.len -= 1;
    waitWakeAll(&q.wait_head);
    return abi.TKY_DONE_OK;
}

pub export fn tky_queue_take_opt(_: *abi.TkyFiberCtx, qv: abi.TkyVal, out: *abi.TkyOutcome) callconv(.c) c_int {
    const obj = abi.tkyValAsObj(qv, abi.TKY_OBJ_QUEUE) orelse {
        out.value = rc.tky_option_none();
        return abi.TKY_DONE_OK;
    };
    const q: *TkyQueue = @ptrCast(@alignCast(obj));
    if (q.len > 0) {
        const items = q.items.?;
        const item = items[q.head];
        items[q.head] = abi.tkyUnit();
        q.head = (q.head + 1) % q.buf_cap;
        q.len -= 1;
        out.value = rc.tky_option_some(item);
        rc.release(item);
        waitWakeAll(&q.wait_head);
        return abi.TKY_DONE_OK;
    }
    if (q.closed) {
        out.value = rc.tky_option_none();
        return abi.TKY_DONE_OK;
    }
    out.value = abi.tkyUnit();
    return abi.TKY_DONE_CANCELLED;
}

pub export fn tky_queue_poll(qv: abi.TkyVal) callconv(.c) abi.TkyVal {
    const obj = abi.tkyValAsObj(qv, abi.TKY_OBJ_QUEUE) orelse return rc.tky_option_none();
    const q: *TkyQueue = @ptrCast(@alignCast(obj));
    if (q.closed or q.len == 0) return rc.tky_option_none();
    const items = q.items.?;
    const item = items[q.head];
    items[q.head] = abi.tkyUnit();
    q.head = (q.head + 1) % q.buf_cap;
    q.len -= 1;
    const opt = rc.tky_option_some(item);
    rc.release(item);
    waitWakeAll(&q.wait_head);
    return opt;
}

pub export fn tky_queue_take_all(qv: abi.TkyVal) callconv(.c) abi.TkyVal {
    const obj = abi.tkyValAsObj(qv, abi.TKY_OBJ_QUEUE) orelse return collections.tky_array_empty();
    const q: *TkyQueue = @ptrCast(@alignCast(obj));
    if (q.closed or q.len == 0) return collections.tky_array_empty();
    const n = q.len;
    const arr = collections.arrAlloc(abi.TKY_OBJ_ARRAY, n);
    const dst = arr.data.?;
    const items = q.items.?;
    for (0..n) |i| {
        const idx = (q.head + i) % q.buf_cap;
        dst[i] = items[idx];
        items[idx] = abi.tkyUnit();
    }
    arr.len = n;
    q.head = 0;
    q.len = 0;
    waitWakeAll(&q.wait_head);
    return abi.tkyObj(&arr.hdr);
}

pub export fn tky_queue_clear(qv: abi.TkyVal) callconv(.c) i64 {
    const obj = abi.tkyValAsObj(qv, abi.TKY_OBJ_QUEUE) orelse return 0;
    const q: *TkyQueue = @ptrCast(@alignCast(obj));
    if (q.closed or q.len == 0) return 0;
    const cleared = q.len;
    const items = q.items.?;
    for (0..cleared) |i| {
        const idx = (q.head + i) % q.buf_cap;
        rc.release(items[idx]);
        items[idx] = abi.tkyUnit();
    }
    q.head = 0;
    q.len = 0;
    waitWakeAll(&q.wait_head);
    return @intCast(cleared);
}

pub export fn tky_queue_close(qv: abi.TkyVal) callconv(.c) void {
    const obj = abi.tkyValAsObj(qv, abi.TKY_OBJ_QUEUE) orelse return;
    const q: *TkyQueue = @ptrCast(@alignCast(obj));
    q.closed = true;
    if (q.items) |items| {
        for (0..q.len) |i| {
            rc.release(items[(q.head + i) % q.buf_cap]);
        }
        lc.wFree(items);
        q.items = null;
    }
    q.head = 0;
    q.len = 0;
    q.buf_cap = 0;
    waitWakeAll(&q.wait_head);
}

pub export fn tky_queue_is_closed(qv: abi.TkyVal) callconv(.c) bool {
    const obj = abi.tkyValAsObj(qv, abi.TKY_OBJ_QUEUE) orelse return true;
    const q: *const TkyQueue = @ptrCast(@alignCast(obj));
    return q.closed;
}

pub export fn tky_queue_capacity(qv: abi.TkyVal) callconv(.c) i64 {
    const obj = abi.tkyValAsObj(qv, abi.TKY_OBJ_QUEUE) orelse return 0;
    const q: *const TkyQueue = @ptrCast(@alignCast(obj));
    return @intCast(q.cap);
}

pub export fn tky_queue_strategy(qv: abi.TkyVal) callconv(.c) i64 {
    const obj = abi.tkyValAsObj(qv, abi.TKY_OBJ_QUEUE) orelse return -1;
    const q: *const TkyQueue = @ptrCast(@alignCast(obj));
    if (!q.bounded) return -1;
    return @intCast(@backingInt(q.strategy));
}

pub export fn tky_queue_dropped_count(qv: abi.TkyVal) callconv(.c) i64 {
    const obj = abi.tkyValAsObj(qv, abi.TKY_OBJ_QUEUE) orelse return 0;
    const q: *const TkyQueue = @ptrCast(@alignCast(obj));
    return @intCast(q.dropped_count);
}

pub export fn tky_queue_size(qv: abi.TkyVal) callconv(.c) i64 {
    const obj = abi.tkyValAsObj(qv, abi.TKY_OBJ_QUEUE) orelse return 0;
    const q: *const TkyQueue = @ptrCast(@alignCast(obj));
    return @intCast(q.len);
}

pub export fn tky_semaphore_make(permits: i64) callconv(.c) abi.TkyVal {
    const s: *TkySemaphore = @ptrCast(@alignCast(rc.allocObj(@sizeOf(TkySemaphore), abi.TKY_OBJ_SEMAPHORE, 0, semaphoreDrop)));
    s.permits = if (permits < 0) 0 else permits;
    return abi.tkyObj(&s.hdr);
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
    const s_opt: ?*TkySemaphore = if (abi.tkyValAsObj(sem_val, abi.TKY_OBJ_SEMAPHORE)) |o| @ptrCast(@alignCast(o)) else null;
    if (s_opt) |s| {
        if (s.permits < permits) {
            out.value = abi.tkyUnit();
            return abi.TKY_DONE_CANCELLED;
        }
        s.permits -= permits;
    }
    const st = rc.tky_closure_call(ctx, env, thunk, 1, &unit_arg, out);
    if (s_opt) |s| {
        s.permits = s.permits +| permits;
        waitWakeAll(&s.wait_head);
    }
    return st;
}

pub export fn tky_rt_worker_count() callconv(.c) i64 {
    return 1;
}

pub export fn tky_sys_jobs() callconv(.c) i64 {
    return g_jobs;
}

pub export fn tky_proc_set_jobs(requested: i64) callconv(.c) void {
    g_jobs = if (requested <= 0) 1 else requested;
}

pub fn promoteDeferred(_: *abi.TkyObjHeader) void {}
pub fn promoteQueue(_: *abi.TkyObjHeader) void {}

pub fn runParallelChunks(
    ctx: ?*abi.TkyFiberCtx,
    env: ?*const abi.TkyEnv,
    num_chunks: usize,
    worker: *const fn (?*abi.TkyFiberCtx, ?*const abi.TkyEnv, ?*anyopaque, ?*abi.TkyOutcome) callconv(.c) c_int,
    tasks: [*]u8,
    task_stride: usize,
    out_chunks: [*]abi.TkyVal,
    err_out: *abi.TkyVal,
) c_int {
    for (0..num_chunks) |i| {
        var res: abi.TkyOutcome = .{};
        const st = worker(ctx, env, @ptrCast(tasks + i * task_stride), &res);
        if (st != abi.TKY_DONE_OK) {
            err_out.* = res.value;
            return st;
        }
        out_chunks[i] = res.value;
    }
    return abi.TKY_DONE_OK;
}

pub export fn tky_runtime_run(entry: abi.TkyMainFn) callconv(.c) c_int {
    g_stackless_spawned = 0;
    if (g_sched_cleanup) |fn_ptr| fn_ptr();
    var env: abi.TkyEnv = undefined;
    @memset(std.mem.asBytes(&env), 0);
    var root_fib: WasmFiber = .{ .is_root = true };
    defer if (g_fiber_cleanup) |fn_ptr| fn_ptr(&root_fib);
    var ctx: abi.TkyFiberCtx = .{
        .reductions = abi.REDUCTION_BUDGET,
        .cancelled = 0,
        .worker_id = 0,
        .cancel_mask_depth = 0,
        .fiber = @ptrCast(&root_fib),
        .fuel = abi.SINGLE_FIBER_FUEL_BUDGET,
        ._fuel_pad = 0,
    };
    var out: abi.TkyOutcome = .{};
    const st = entry(&ctx, &env, &out);
    rc.release(out.value);
    if (g_sched_cleanup) |fn_ptr| fn_ptr();
    const exit_code = os.tky_proc_get_exit_code();
    g_main_ok = (st == abi.TKY_DONE_OK and exit_code == 0);
    if (st == abi.TKY_DONE_EXIT) return exit_code;
    if (st != abi.TKY_DONE_OK) return if (exit_code != 0) exit_code else 1;
    return exit_code;
}

pub export fn tky_runtime_run_coro(entry_create: abi.TkyMainCoroCreateFn) callconv(.c) c_int {
    g_stackless_spawned = 0;
    g_sched_cleanup = clearSchedulerLists;
    g_fiber_cleanup = wasmFiberUnref;
    clearSchedulerLists();
    var root_fib: WasmFiber = .{ .is_root = true, .top_frame = entry_create() };
    defer wasmFiberUnref(&root_fib);
    stepFiber(&root_fib);
    var stall: usize = 0;
    while (!root_fib.finished) {
        _ = sleepWakeDue();
        if (readyPop()) |rf| {
            stepFiber(rf);
            wasmFiberUnref(rf);
            stall = 0;
        } else if (sleepWakeEarliest()) {
            stall = 0;
            continue;
        } else {
            stall += 1;
            if (stall > 4096) break;
            if (root_fib.in_wait) break;
            stepFiber(&root_fib);
            if (!root_fib.finished and !root_fib.in_ready and !root_fib.in_sleep and !root_fib.in_wait) break;
        }
    }
    const st = root_fib.status;
    rc.release(root_fib.outcome.value);
    root_fib.outcome.value = abi.tkyUnit();
    clearSchedulerLists();
    const exit_code = os.tky_proc_get_exit_code();
    g_main_ok = (st == abi.TKY_DONE_OK and exit_code == 0);
    if (st == abi.TKY_DONE_EXIT) return exit_code;
    if (st != abi.TKY_DONE_OK) return if (exit_code != 0) exit_code else 1;
    return exit_code;
}

const TkyFiberBlockingFrameWasm = extern struct {
    hdr: abi.TkyCoroFrame = undefined,
    thunk: abi.TkyVal = .{},
};

fn fiberBlockingResumeWasm(
    ctx: ?*abi.TkyFiberCtx,
    env: ?*const abi.TkyEnv,
    raw: ?*abi.TkyCoroFrame,
    resume_status: c_int,
    resume_val: abi.TkyVal,
    out_status: ?*c_int,
    out_val: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    const f: *TkyFiberBlockingFrameWasm = @ptrCast(@alignCast(raw.?));
    if (f.hdr.state == 0) {
        if (abi.isCancelled(ctx.?)) {
            out_status.?.* = abi.TKY_DONE_CANCELLED;
            out_val.?.value = abi.tkyUnit();
            return abi.TKY_CORO_READY;
        }
        const unit_arg = [_]abi.TkyVal{abi.tkyUnit()};
        if (tky_coro_from_closure(f.thunk, 1, &unit_arg)) |child| {
            f.hdr.state = 1;
            child.parent = &f.hdr;
            const fib: *WasmFiber = @ptrCast(@alignCast(ctx.?.fiber.?));
            fib.top_frame = child;
            return abi.TKY_CORO_TAIL_CALL;
        }
        out_status.?.* = rc.tky_closure_call(ctx, env, f.thunk, 1, &unit_arg, out_val);
        return abi.TKY_CORO_READY;
    }
    out_status.?.* = resume_status;
    out_val.?.value = resume_val;
    return abi.TKY_CORO_READY;
}

fn fiberBlockingDropWasm(raw: ?*abi.TkyCoroFrame) callconv(.c) void {
    const f: *TkyFiberBlockingFrameWasm = @ptrCast(@alignCast(raw.?));
    rc.release(f.thunk);
    rc.tky_shared_env_unref(f.hdr.owned_env);
    rc.tky_coro_free(@ptrCast(f), @sizeOf(TkyFiberBlockingFrameWasm));
}

pub export fn tky_coro_new_fiber_blocking(
    env: ?*const abi.TkyEnv,
    thunk: abi.TkyVal,
) callconv(.c) *abi.TkyCoroFrame {
    const frame = allocCoroFrame(TkyFiberBlockingFrameWasm, fiberBlockingResumeWasm, fiberBlockingDropWasm);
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
    const unit_arg = [_]abi.TkyVal{abi.tkyUnit()};
    return rc.tky_closure_call(ctx, env, thunk, 1, &unit_arg, out);
}

const collections_wasm = @import("collections.zig");

const TkyArrayParallelFrameWasm = extern struct {
    hdr: abi.TkyCoroFrame = undefined,
    mode: i32 = 0,
    _pad: i32 = 0,
    count_arg: i64 = 0,
    fn_val: abi.TkyVal = .{},
    src_arr: abi.TkyVal = .{},
};

fn arrayParallelResumeWasm(
    ctx: ?*abi.TkyFiberCtx,
    env: ?*const abi.TkyEnv,
    raw: ?*abi.TkyCoroFrame,
    _: c_int,
    _: abi.TkyVal,
    out_status: ?*c_int,
    out_val: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    const f: *TkyArrayParallelFrameWasm = @ptrCast(@alignCast(raw.?));
    out_status.?.* = collections_wasm.runParallelSequential(ctx, env, f.mode, f.count_arg, f.fn_val, f.src_arr, out_val.?);
    return abi.TKY_CORO_READY;
}

fn arrayParallelDropWasm(raw: ?*abi.TkyCoroFrame) callconv(.c) void {
    const f: *TkyArrayParallelFrameWasm = @ptrCast(@alignCast(raw.?));
    rc.release(f.fn_val);
    rc.release(f.src_arr);
    rc.tky_shared_env_unref(f.hdr.owned_env);
    rc.tky_coro_free(@ptrCast(f), @sizeOf(TkyArrayParallelFrameWasm));
}

pub export fn tky_coro_new_array_parallel(
    env: ?*const abi.TkyEnv,
    mode: i32,
    _: i64,
    count_arg: i64,
    fn_val: abi.TkyVal,
    src_arr: abi.TkyVal,
) callconv(.c) *abi.TkyCoroFrame {
    const frame = allocCoroFrame(TkyArrayParallelFrameWasm, arrayParallelResumeWasm, arrayParallelDropWasm);
    frame.hdr.owned_env = rc.sharedEnvFromRaw(env);
    frame.mode = mode;
    frame.count_arg = count_arg;
    frame.fn_val = rc.retain(fn_val);
    frame.src_arr = rc.retain(src_arr);
    return &frame.hdr;
}

const TkyHofFrameWasm = extern struct {
    hdr: abi.TkyCoroFrame = undefined,
    op: i32 = 0,
    _pad: i32 = 0,
    fn_val: abi.TkyVal = .{},
    acc: abi.TkyVal = .{},
    col_val: abi.TkyVal = .{},
};

fn hofResumeWasm(
    ctx: ?*abi.TkyFiberCtx,
    env: ?*const abi.TkyEnv,
    raw: ?*abi.TkyCoroFrame,
    _: c_int,
    _: abi.TkyVal,
    out_status: ?*c_int,
    out_val: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    const f: *TkyHofFrameWasm = @ptrCast(@alignCast(raw.?));
    out_status.?.* = switch (f.op) {
        0 => collections_wasm.tky_array_map(ctx, env, f.fn_val, f.col_val, out_val),
        1 => collections_wasm.tky_array_fold(ctx, env, f.fn_val, f.acc, f.col_val, out_val),
        2 => collections_wasm.tky_array_filter(ctx, env, f.fn_val, f.col_val, out_val),
        3 => collections_wasm.tky_array_tabulate(ctx, env, f.col_val.payload.i64_val, f.fn_val, out_val),
        else => collections_wasm.tky_array_map_with_index(ctx, env, f.fn_val, f.col_val, out_val),
    };
    return abi.TKY_CORO_READY;
}

fn hofDropWasm(raw: ?*abi.TkyCoroFrame) callconv(.c) void {
    const f: *TkyHofFrameWasm = @ptrCast(@alignCast(raw.?));
    rc.release(f.fn_val);
    rc.release(f.acc);
    rc.release(f.col_val);
    rc.tky_shared_env_unref(f.hdr.owned_env);
    rc.tky_coro_free(@ptrCast(f), @sizeOf(TkyHofFrameWasm));
}

pub export fn tky_coro_new_hof(
    env: ?*const abi.TkyEnv,
    op: i32,
    argc: u32,
    argv: ?[*]const abi.TkyVal,
) callconv(.c) *abi.TkyCoroFrame {
    const frame = allocCoroFrame(TkyHofFrameWasm, hofResumeWasm, hofDropWasm);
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

const fiber_wasm_combinators = @import("fiber_wasm_combinators.zig");
pub const tky_coro_new_fiber_zip = fiber_wasm_combinators.tky_coro_new_fiber_zip;
pub const tky_coro_new_fiber_all_array = fiber_wasm_combinators.tky_coro_new_fiber_all_array;
pub const tky_coro_new_scope_acquire_release = fiber_wasm_combinators.tky_coro_new_scope_acquire_release;
pub const tky_coro_new_scope_ensuring = fiber_wasm_combinators.tky_coro_new_scope_ensuring;
pub const tky_coro_new_scope_on_interrupt = fiber_wasm_combinators.tky_coro_new_scope_on_interrupt;
const runCooperativeRace = fiber_wasm_combinators.runCooperativeRace;
const runCooperativeAll = fiber_wasm_combinators.runCooperativeAll;
const runTimeoutRace = fiber_wasm_combinators.runTimeoutRace;
pub const tky_coro_new_fiber_race = fiber_wasm_combinators.tky_coro_new_fiber_race;
pub const tky_coro_new_clock_timeout = fiber_wasm_combinators.tky_coro_new_clock_timeout;
pub const tky_coro_new_schedule_retry = fiber_wasm_combinators.tky_coro_new_schedule_retry;
pub const tky_coro_new_layer_provide = fiber_wasm_combinators.tky_coro_new_layer_provide;
pub const tky_coro_new_sem_with_permits = fiber_wasm_combinators.tky_coro_new_sem_with_permits;
comptime {
    _ = @import("fiber_wasm_combinators.zig");
}
