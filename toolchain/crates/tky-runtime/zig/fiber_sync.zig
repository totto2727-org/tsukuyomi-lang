const std = @import("std");
const abi = @import("abi.zig");
const rc = @import("rc.zig");
const collections = @import("collections.zig");
const fiber_module = @import("fiber.zig");
const mutexInit = fiber_module.mutexInit;
const mutexDestroy = fiber_module.mutexDestroy;
const mutexLock = fiber_module.mutexLock;
const mutexUnlock = fiber_module.mutexUnlock;
const WaitWakeFn = fiber_module.WaitWakeFn;
const TkyFiber = fiber_module.TkyFiber;
const waitLock = fiber_module.waitLock;
const fiberRetain = fiber_module.fiberRetain;
const releaseWakeHook = fiber_module.releaseWakeHook;
const schedEnqueueBatch = fiber_module.schedEnqueueBatch;
const schedEnqueue = fiber_module.schedEnqueue;
const appendBatch = fiber_module.appendBatch;
const fiber_driver = @import("fiber_driver.zig");
const fiberParkBlocking = fiber_driver.fiberParkBlocking;
const allocCoroFrame = fiber_driver.allocCoroFrame;
const tky_coro_from_closure = fiber_driver.tky_coro_from_closure;
const tky_coro_push_frame = fiber_driver.tky_coro_push_frame;
const tky_coro_replace_frame = fiber_driver.tky_coro_replace_frame;
const fiber_blocking = @import("fiber_blocking.zig");
const TkyBlockingTask = fiber_blocking.TkyBlockingTask;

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
    const old_kind = f.wait_wake_kind;
    const old_ptr = f.wait_wake_ptr;
    f.wait_wake_fn = wake_fn;
    f.wait_wake_kind = .obj;
    f.wait_wake_ptr = @ptrCast(rc.retainObj(obj));
    mutexUnlock(wl);
    releaseWakeHook(old_kind, old_ptr);
    return true;
}

pub fn fiberWaitSetTaskIfNotCancelled(f: *TkyFiber, wake_fn: WaitWakeFn, task: *TkyBlockingTask) bool {
    const wl = waitLock(f);
    mutexLock(wl);
    if (fiberIsCancelledUnmasked(f)) {
        mutexUnlock(wl);
        return false;
    }
    const old_kind = f.wait_wake_kind;
    const old_ptr = f.wait_wake_ptr;
    f.wait_wake_fn = wake_fn;
    f.wait_wake_kind = .task;
    _ = @atomicRmw(u32, &task.refs, .Add, 1, .monotonic);
    f.wait_wake_ptr = @ptrCast(task);
    mutexUnlock(wl);
    releaseWakeHook(old_kind, old_ptr);
    return true;
}

pub fn fiberWaitSetFiberIfNotCancelled(f: *TkyFiber, wake_fn: WaitWakeFn, target: *TkyFiber) bool {
    const wl = waitLock(f);
    mutexLock(wl);
    if (fiberIsCancelledUnmasked(f)) {
        mutexUnlock(wl);
        return false;
    }
    const old_kind = f.wait_wake_kind;
    const old_ptr = f.wait_wake_ptr;
    f.wait_wake_fn = wake_fn;
    f.wait_wake_kind = .fiber;
    f.wait_wake_ptr = @ptrCast(fiberRetain(target));
    mutexUnlock(wl);
    releaseWakeHook(old_kind, old_ptr);
    return true;
}

pub fn fiberWaitClear(f: *TkyFiber) void {
    const wl = waitLock(f);
    mutexLock(wl);
    const old_kind = f.wait_wake_kind;
    const old_ptr = f.wait_wake_ptr;
    f.wait_wake_fn = null;
    f.wait_wake_kind = .none;
    f.wait_wake_ptr = null;
    mutexUnlock(wl);
    releaseWakeHook(old_kind, old_ptr);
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

pub fn waitlistPopFront(wl: *TkyWaitList) ?*TkyFiber {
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

pub const TkyDeferred = struct {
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
    rc.tky_promote_shared_obj(&d.hdr);
    return abi.tkyObj(&d.hdr);
}

fn deferredCancelWake(f: *TkyFiber, arg: ?*anyopaque) void {
    const d: *TkyDeferred = @ptrCast(@alignCast(arg.?));
    mutexLock(&d.mu);
    const removed = waitlistRemove(&d.waiters, f);
    mutexUnlock(&d.mu);
    if (removed) schedEnqueue(f);
}

pub fn deferredParkCommit(f: *TkyFiber, arg: ?*anyopaque) void {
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
        fiberParkBlocking(self, .wait);
    }
}

// ============================================================================
// Queue a (Strategy-Aware Bounded Ring + Legacy Unbounded)
// ============================================================================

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

pub const QueueLock = struct {
    state: u32 = 0,

    pub inline fn lock(self: *QueueLock) void {
        if (@cmpxchgWeak(u32, &self.state, 0, 1, .acquire, .monotonic) == null) return;
        self.lockSlow();
    }

    noinline fn lockSlow(self: *QueueLock) void {
        @branchHint(.cold);
        var spins: u32 = 0;
        while (true) {
            while (@atomicLoad(u32, &self.state, .monotonic) != 0) {
                spins += 1;
                if (spins >= 64) {
                    spins = 0;
                    _ = std.c.sched_yield();
                } else {
                    std.atomic.spinLoopHint();
                }
            }
            if (@cmpxchgWeak(u32, &self.state, 0, 1, .acquire, .monotonic) == null) return;
        }
    }

    pub inline fn unlock(self: *QueueLock) void {
        @atomicStore(u32, &self.state, 0, .release);
    }
};

pub inline fn incWrap(idx: usize, cap: usize) usize {
    const next = idx + 1;
    return if (next >= cap) 0 else next;
}

pub inline fn wrapAdd(idx: usize, offset: usize, cap: usize) usize {
    const rem = cap - idx;
    return if (offset >= rem) offset - rem else idx + offset;
}

pub const TkyQueue = struct {
    hdr: abi.TkyObjHeader = .{},
    mu: QueueLock = .{},
    bounded: bool = false,
    strategy: QueueStrategy = .bounded,
    closed: bool = false,
    max_cap: usize = 0,
    items: ?[*]abi.TkyVal = null,
    buf_cap: usize = 0,
    head: usize = 0,
    len: usize = 0,
    dropped_count: u64 = 0,
    take_waiters: TkyWaitList = .{},
    offer_waiters: TkyWaitList = .{},
};

pub const QueueOfferResult = struct {
    outcome: i64,
    wake_taker: ?*TkyFiber = null,
    evicted: abi.TkyVal = .{},
    must_wait: bool = false,
};

fn queueDrop(obj: ?*abi.TkyObjHeader) callconv(.c) void {
    const hdr = obj orelse return;
    const q: *TkyQueue = @ptrCast(@alignCast(hdr));
    if (q.items) |items| {
        for (0..q.len) |i| {
            const idx = wrapAdd(q.head, i, q.buf_cap);
            rc.release(items[idx]);
        }
        std.c.free(@ptrCast(items));
    }
    if (q.take_waiters.data) |data| std.c.free(@ptrCast(data));
    if (q.offer_waiters.data) |data| std.c.free(@ptrCast(data));
}

fn queueNewStrategy(bounded: bool, strategy: QueueStrategy, cap: i64, clamp_max: bool) abi.TkyVal {
    const q: *TkyQueue = @ptrCast(@alignCast(rc.allocObj(
        @sizeOf(TkyQueue),
        abi.TKY_OBJ_QUEUE,
        0,
        queueDrop,
    )));
    q.mu = .{};
    q.bounded = bounded;
    q.strategy = strategy;
    q.closed = false;
    q.max_cap = if (bounded) blk: {
        if (cap < 1) break :blk 1;
        if (clamp_max and cap > @as(i64, QUEUE_STRATEGY_MAX_CAP)) break :blk QUEUE_STRATEGY_MAX_CAP;
        break :blk @intCast(cap);
    } else 0;
    q.buf_cap = if (bounded) @min(q.max_cap, @as(usize, 64)) else 8;
    const items_bytes = std.math.mul(usize, q.buf_cap, @sizeOf(abi.TkyVal)) catch rc.tky_oom_abort("tky_queue_new");
    const items: [*]abi.TkyVal = @ptrCast(@alignCast(rc.xmalloc(items_bytes, "tky_queue_new")));
    q.items = items;
    q.head = 0;
    q.len = 0;
    q.dropped_count = 0;
    q.take_waiters = .{};
    q.offer_waiters = .{};
    rc.tky_promote_shared_obj(&q.hdr);
    return abi.tkyObj(&q.hdr);
}

fn queueNew(bounded: bool, cap: i64) abi.TkyVal {
    return queueNewStrategy(bounded, .bounded, cap, false);
}

pub export fn tky_queue_bounded(cap: i64) callconv(.c) abi.TkyVal {
    return queueNew(true, cap);
}

pub export fn tky_queue_unbounded() callconv(.c) abi.TkyVal {
    return queueNew(false, 0);
}

pub export fn tky_queue_with_strategy(strategy: i64, cap: i64) callconv(.c) abi.TkyVal {
    const strat: QueueStrategy = switch (strategy) {
        1 => .sliding,
        2 => .dropping,
        else => .bounded,
    };
    return queueNewStrategy(true, strat, cap, true);
}

pub fn queuePushLocked(q: *TkyQueue, v: abi.TkyVal) void {
    if (q.items == null) {
        const init_cap: usize = if (q.bounded) @min(q.max_cap, @as(usize, 64)) else 8;
        const init_bytes = std.math.mul(usize, init_cap, @sizeOf(abi.TkyVal)) catch rc.tky_oom_abort("tky_queue_offer");
        q.items = @ptrCast(@alignCast(rc.xmalloc(init_bytes, "tky_queue_offer")));
        q.buf_cap = init_cap;
        q.head = 0;
    } else if (q.len == q.buf_cap and (!q.bounded or q.buf_cap < q.max_cap)) {
        const doubled = q.buf_cap * 2;
        const new_cap = if (q.bounded) @min(doubled, q.max_cap) else doubled;
        const new_bytes = std.math.mul(usize, new_cap, @sizeOf(abi.TkyVal)) catch rc.tky_oom_abort("tky_queue_offer");
        const next: [*]abi.TkyVal = @ptrCast(@alignCast(rc.xmalloc(new_bytes, "tky_queue_offer")));
        const old_items = q.items.?;
        for (0..q.len) |i| {
            next[i] = old_items[wrapAdd(q.head, i, q.buf_cap)];
        }
        std.c.free(@ptrCast(old_items));
        q.items = next;
        q.head = 0;
        q.buf_cap = new_cap;
    }
    const tail = wrapAdd(q.head, q.len, q.buf_cap);
    q.items.?[tail] = if (v.tag == abi.TKY_TAG_OBJ) rc.retain(v) else v;
    q.len += 1;
}

pub fn queueTryOfferLocked(q: *TkyQueue, v: abi.TkyVal) QueueOfferResult {
    if (q.closed) {
        return .{ .outcome = QUEUE_OFFER_CLOSED, .evicted = abi.tkyUnit() };
    }
    if (!q.bounded or q.len < q.max_cap) {
        queuePushLocked(q, v);
        const taker = if (q.take_waiters.head < q.take_waiters.len) waitlistPopFront(&q.take_waiters) else null;
        if (taker) |tf| fiberWaitClear(tf);
        return .{ .outcome = QUEUE_OFFER_ACCEPTED, .wake_taker = taker, .evicted = abi.tkyUnit() };
    }
    switch (q.strategy) {
        .sliding => {
            const items = q.items.?;
            const evicted = items[q.head];
            items[q.head] = if (v.tag == abi.TKY_TAG_OBJ) rc.retain(v) else v;
            q.head = incWrap(q.head, q.buf_cap);
            q.dropped_count += 1;
            const taker = if (q.take_waiters.head < q.take_waiters.len) waitlistPopFront(&q.take_waiters) else null;
            if (taker) |tf| fiberWaitClear(tf);
            return .{ .outcome = QUEUE_OFFER_SLID, .wake_taker = taker, .evicted = evicted };
        },
        .dropping => {
            q.dropped_count += 1;
            return .{ .outcome = QUEUE_OFFER_DROPPED, .evicted = abi.tkyUnit() };
        },
        .bounded => {
            return .{ .outcome = QUEUE_OFFER_WOULD_BLOCK, .evicted = abi.tkyUnit(), .must_wait = true };
        },
    }
}

fn queueOfferCancelWake(f: *TkyFiber, arg: ?*anyopaque) void {
    const q: *TkyQueue = @ptrCast(@alignCast(arg.?));
    q.mu.lock();
    const removed = waitlistRemove(&q.offer_waiters, f);
    q.mu.unlock();
    if (removed) schedEnqueue(f);
}

fn queueTakeCancelWake(f: *TkyFiber, arg: ?*anyopaque) void {
    const q: *TkyQueue = @ptrCast(@alignCast(arg.?));
    q.mu.lock();
    const removed = waitlistRemove(&q.take_waiters, f);
    q.mu.unlock();
    if (removed) schedEnqueue(f);
}

pub fn queueOfferParkCommit(f: *TkyFiber, arg: ?*anyopaque) void {
    const q: *TkyQueue = @ptrCast(@alignCast(arg.?));
    q.mu.lock();
    if (q.closed or !q.bounded or q.strategy != .bounded or q.len < q.max_cap or !fiberWaitSetIfNotCancelled(f, queueOfferCancelWake, &q.hdr)) {
        q.mu.unlock();
        schedEnqueue(f);
        return;
    }
    waitlistPush(&q.offer_waiters, f);
    q.mu.unlock();
}

pub fn queueTakeParkCommit(f: *TkyFiber, arg: ?*anyopaque) void {
    const q: *TkyQueue = @ptrCast(@alignCast(arg.?));
    q.mu.lock();
    if (q.len > 0 or !fiberWaitSetIfNotCancelled(f, queueTakeCancelWake, &q.hdr)) {
        q.mu.unlock();
        schedEnqueue(f);
        return;
    }
    waitlistPush(&q.take_waiters, f);
    q.mu.unlock();
}

pub fn queueTakeOptParkCommit(f: *TkyFiber, arg: ?*anyopaque) void {
    const q: *TkyQueue = @ptrCast(@alignCast(arg.?));
    q.mu.lock();
    if (q.closed or q.len > 0 or !fiberWaitSetIfNotCancelled(f, queueTakeCancelWake, &q.hdr)) {
        q.mu.unlock();
        schedEnqueue(f);
        return;
    }
    waitlistPush(&q.take_waiters, f);
    q.mu.unlock();
}

pub export fn tky_queue_offer(ctx: *abi.TkyFiberCtx, qv: abi.TkyVal, v: abi.TkyVal) callconv(.c) c_int {
    if (v.tag == abi.TKY_TAG_OBJ) rc.tky_promote_shared_val(v);
    const q: *TkyQueue = @ptrCast(@alignCast(qv.payload.obj.?));
    const self: *TkyFiber = @ptrCast(@alignCast(ctx.fiber.?));
    while (true) {
        q.mu.lock();
        const res = queueTryOfferLocked(q, v);
        const cancelled = if (res.must_wait) fiberIsCancelledUnmasked(self) else false;
        q.mu.unlock();
        if (res.evicted.tag == abi.TKY_TAG_OBJ) rc.release(res.evicted);
        if (res.wake_taker) |tf| schedEnqueue(tf);
        if (!res.must_wait) return abi.TKY_DONE_OK;
        if (cancelled) return abi.TKY_DONE_CANCELLED;
        self.park_commit_fn = queueOfferParkCommit;
        self.park_arg = .{ .commit_arg = @ptrCast(q) };
        fiberParkBlocking(self, .wait);
    }
}

pub export fn tky_queue_offer_ex(
    ctx: *abi.TkyFiberCtx,
    qv: abi.TkyVal,
    v: abi.TkyVal,
    out: *abi.TkyOutcome,
) callconv(.c) c_int {
    if (v.tag == abi.TKY_TAG_OBJ) rc.tky_promote_shared_val(v);
    const q: *TkyQueue = @ptrCast(@alignCast(qv.payload.obj.?));
    const self: *TkyFiber = @ptrCast(@alignCast(ctx.fiber.?));
    while (true) {
        q.mu.lock();
        const res = queueTryOfferLocked(q, v);
        const cancelled = if (res.must_wait) fiberIsCancelledUnmasked(self) else false;
        q.mu.unlock();
        if (res.evicted.tag == abi.TKY_TAG_OBJ) rc.release(res.evicted);
        if (res.wake_taker) |tf| schedEnqueue(tf);
        if (!res.must_wait) {
            out.value = abi.tkyInt(res.outcome);
            return abi.TKY_DONE_OK;
        }
        if (cancelled) {
            out.value = abi.tkyUnit();
            return abi.TKY_DONE_CANCELLED;
        }
        self.park_commit_fn = queueOfferParkCommit;
        self.park_arg = .{ .commit_arg = @ptrCast(q) };
        fiberParkBlocking(self, .wait);
    }
}

pub export fn tky_queue_try_offer(qv: abi.TkyVal, v: abi.TkyVal) callconv(.c) i64 {
    if (v.tag == abi.TKY_TAG_OBJ) rc.tky_promote_shared_val(v);
    const q: *TkyQueue = @ptrCast(@alignCast(qv.payload.obj.?));
    q.mu.lock();
    const res = queueTryOfferLocked(q, v);
    q.mu.unlock();
    if (res.evicted.tag == abi.TKY_TAG_OBJ) rc.release(res.evicted);
    if (res.wake_taker) |tf| schedEnqueue(tf);
    return res.outcome;
}

pub export fn tky_queue_take(
    ctx: *abi.TkyFiberCtx,
    qv: abi.TkyVal,
    out: *abi.TkyOutcome,
) callconv(.c) c_int {
    const q: *TkyQueue = @ptrCast(@alignCast(qv.payload.obj.?));
    const self: *TkyFiber = @ptrCast(@alignCast(ctx.fiber.?));
    while (true) {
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
            out.value = item;
            return abi.TKY_DONE_OK;
        }
        const cancelled = fiberIsCancelledUnmasked(self);
        q.mu.unlock();
        if (cancelled) {
            out.value = abi.tkyUnit();
            return abi.TKY_DONE_CANCELLED;
        }
        self.park_commit_fn = queueTakeParkCommit;
        self.park_arg = .{ .commit_arg = @ptrCast(q) };
        fiberParkBlocking(self, .wait);
    }
}

pub export fn tky_queue_take_opt(
    ctx: *abi.TkyFiberCtx,
    qv: abi.TkyVal,
    out: *abi.TkyOutcome,
) callconv(.c) c_int {
    const q: *TkyQueue = @ptrCast(@alignCast(qv.payload.obj.?));
    const self: *TkyFiber = @ptrCast(@alignCast(ctx.fiber.?));
    while (true) {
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
            out.value = rc.tky_option_some(item);
            rc.release(item);
            return abi.TKY_DONE_OK;
        }
        if (q.closed) {
            q.mu.unlock();
            out.value = rc.tky_option_none();
            return abi.TKY_DONE_OK;
        }
        const cancelled = fiberIsCancelledUnmasked(self);
        q.mu.unlock();
        if (cancelled) {
            out.value = abi.tkyUnit();
            return abi.TKY_DONE_CANCELLED;
        }
        self.park_commit_fn = queueTakeOptParkCommit;
        self.park_arg = .{ .commit_arg = @ptrCast(q) };
        fiberParkBlocking(self, .wait);
    }
}

pub export fn tky_queue_poll(qv: abi.TkyVal) callconv(.c) abi.TkyVal {
    const q: *TkyQueue = @ptrCast(@alignCast(qv.payload.obj.?));
    q.mu.lock();
    if (q.closed or q.len == 0) {
        q.mu.unlock();
        return rc.tky_option_none();
    }
    const items = q.items.?;
    const item = items[q.head];
    q.head = incWrap(q.head, q.buf_cap);
    q.len -= 1;
    const offerer = if (q.offer_waiters.head < q.offer_waiters.len) waitlistPopFront(&q.offer_waiters) else null;
    if (offerer) |of| fiberWaitClear(of);
    q.mu.unlock();
    if (offerer) |of| schedEnqueue(of);
    const opt = rc.tky_option_some(item);
    rc.release(item);
    return opt;
}

pub export fn tky_queue_take_all(qv: abi.TkyVal) callconv(.c) abi.TkyVal {
    const q: *TkyQueue = @ptrCast(@alignCast(qv.payload.obj.?));
    q.mu.lock();
    if (q.closed or q.len == 0) {
        q.mu.unlock();
        return collections.tky_array_empty();
    }
    const n = q.len;
    const arr = collections.arrAlloc(abi.TKY_OBJ_ARRAY, n);
    const dst = arr.data.?;
    const items = q.items.?;
    for (0..n) |i| {
        dst[i] = items[wrapAdd(q.head, i, q.buf_cap)];
    }
    arr.len = n;
    q.head = 0;
    q.len = 0;
    const batch = waitlistDrainLocked(&q.offer_waiters);
    q.mu.unlock();
    if (batch.head) |h| schedEnqueueBatch(h, batch.tail.?, batch.count);
    return abi.tkyObj(&arr.hdr);
}

pub export fn tky_queue_clear(qv: abi.TkyVal) callconv(.c) i64 {
    const q: *TkyQueue = @ptrCast(@alignCast(qv.payload.obj.?));
    var stack_tmp: [64]abi.TkyVal = undefined;
    var stack_len: usize = 0;
    var old_items: ?[*]abi.TkyVal = null;
    var old_head: usize = 0;
    var old_len: usize = 0;
    var old_cap: usize = 0;

    q.mu.lock();
    if (q.closed or q.len == 0) {
        q.mu.unlock();
        return 0;
    }
    const cleared = q.len;
    if (cleared <= stack_tmp.len) {
        const items = q.items.?;
        for (0..cleared) |i| {
            stack_tmp[i] = items[wrapAdd(q.head, i, q.buf_cap)];
        }
        stack_len = cleared;
        q.head = 0;
        q.len = 0;
    } else {
        old_items = q.items;
        old_head = q.head;
        old_len = q.len;
        old_cap = q.buf_cap;
        q.items = null;
        q.head = 0;
        q.len = 0;
        q.buf_cap = 0;
    }
    const batch = waitlistDrainLocked(&q.offer_waiters);
    q.mu.unlock();

    for (0..stack_len) |i| rc.release(stack_tmp[i]);
    if (old_items) |items| {
        for (0..old_len) |i| {
            rc.release(items[wrapAdd(old_head, i, old_cap)]);
        }
        std.c.free(@ptrCast(items));
    }
    if (batch.head) |h| schedEnqueueBatch(h, batch.tail.?, batch.count);
    return @intCast(cleared);
}

pub export fn tky_queue_close(qv: abi.TkyVal) callconv(.c) void {
    const q: *TkyQueue = @ptrCast(@alignCast(qv.payload.obj.?));
    q.mu.lock();
    q.closed = true;
    const old_items = q.items;
    const old_head = q.head;
    const old_len = q.len;
    const old_cap = q.buf_cap;
    q.items = null;
    q.head = 0;
    q.len = 0;
    q.buf_cap = 0;
    const take_batch = waitlistDrainLocked(&q.take_waiters);
    const offer_batch = waitlistDrainLocked(&q.offer_waiters);
    q.mu.unlock();

    if (old_items) |items| {
        for (0..old_len) |i| {
            rc.release(items[wrapAdd(old_head, i, old_cap)]);
        }
        std.c.free(@ptrCast(items));
    }
    if (take_batch.head) |h| schedEnqueueBatch(h, take_batch.tail.?, take_batch.count);
    if (offer_batch.head) |h| schedEnqueueBatch(h, offer_batch.tail.?, offer_batch.count);
}

pub export fn tky_queue_is_closed(qv: abi.TkyVal) callconv(.c) bool {
    const q: *TkyQueue = @ptrCast(@alignCast(qv.payload.obj.?));
    q.mu.lock();
    const closed = q.closed;
    q.mu.unlock();
    return closed;
}

pub export fn tky_queue_capacity(qv: abi.TkyVal) callconv(.c) i64 {
    const q: *TkyQueue = @ptrCast(@alignCast(qv.payload.obj.?));
    return @intCast(q.max_cap);
}

pub export fn tky_queue_strategy(qv: abi.TkyVal) callconv(.c) i64 {
    const q: *TkyQueue = @ptrCast(@alignCast(qv.payload.obj.?));
    if (!q.bounded) return -1;
    return @intCast(@backingInt(q.strategy));
}

pub export fn tky_queue_dropped_count(qv: abi.TkyVal) callconv(.c) i64 {
    const q: *TkyQueue = @ptrCast(@alignCast(qv.payload.obj.?));
    q.mu.lock();
    const dropped: i64 = @intCast(q.dropped_count);
    q.mu.unlock();
    return dropped;
}

pub export fn tky_queue_size(qv: abi.TkyVal) callconv(.c) i64 {
    const q: *TkyQueue = @ptrCast(@alignCast(qv.payload.obj.?));
    q.mu.lock();
    const n: i64 = @intCast(q.len);
    q.mu.unlock();
    return n;
}

// ============================================================================
// Semaphore (stackless + legacy stackful)
// ============================================================================

const TkySemaphore = struct {
    hdr: abi.TkyObjHeader = .{},
    mu: std.c.pthread_mutex_t = std.c.PTHREAD_MUTEX_INITIALIZER,
    available: i64 = 0,
    waiter_count: u32 = 0,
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
    @atomicStore(i64, &s.available, if (permits < 0) 0 else permits, .monotonic);
    @atomicStore(u32, &s.waiter_count, 0, .monotonic);
    s.waiters = .{};
    rc.tky_promote_shared_obj(&s.hdr);
    return abi.tkyObj(&s.hdr);
}

inline fn semTryAcquireFast(s: *TkySemaphore, permits: i64) bool {
    var cur = @atomicLoad(i64, &s.available, .acquire);
    while (cur >= permits) {
        if (@cmpxchgWeak(i64, &s.available, cur, cur - permits, .acq_rel, .acquire)) |observed| {
            cur = observed;
        } else {
            return true;
        }
    }
    return false;
}

fn semCancelWake(f: *TkyFiber, arg: ?*anyopaque) void {
    const s: *TkySemaphore = @ptrCast(@alignCast(arg.?));
    mutexLock(&s.mu);
    const removed = waitlistRemove(&s.waiters, f);
    if (removed) {
        _ = @atomicRmw(u32, &s.waiter_count, .Sub, 1, .release);
    }
    mutexUnlock(&s.mu);
    if (removed) schedEnqueue(f);
}

fn semParkCommit(f: *TkyFiber, arg: ?*anyopaque) void {
    const req: *TkySemWaitReq = @ptrCast(@alignCast(arg.?));
    const s = req.sem;
    mutexLock(&s.mu);
    _ = @atomicRmw(u32, &s.waiter_count, .Add, 1, .seq_cst);
    if (@atomicLoad(i64, &s.available, .seq_cst) >= req.need or !fiberWaitSetIfNotCancelled(f, semCancelWake, &s.hdr)) {
        _ = @atomicRmw(u32, &s.waiter_count, .Sub, 1, .release);
        mutexUnlock(&s.mu);
        schedEnqueue(f);
        return;
    }
    waitlistPush(&s.waiters, f);
    mutexUnlock(&s.mu);
}

fn semReleasePermits(ctx: *abi.TkyFiberCtx, s: *TkySemaphore, permits: i64) void {
    _ = @atomicRmw(i64, &s.available, .Add, permits, .seq_cst);
    if (@atomicLoad(u32, &s.waiter_count, .seq_cst) == 0) return;
    _ = @atomicRmw(u32, &ctx.cancel_mask_depth, .Add, 1, .acq_rel);
    mutexLock(&s.mu);
    const batch = waitlistDrainLocked(&s.waiters);
    if (batch.count > 0) {
        _ = @atomicRmw(u32, &s.waiter_count, .Sub, batch.count, .release);
    }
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
            out_status.?.* = rc.tky_closure_call(ctx, env, f.thunk, 1, &unit_arg, out_val);
            return abi.TKY_CORO_READY;
        }
        const s: *TkySemaphore = @ptrCast(@alignCast(f.sem.payload.obj.?));
        if (semTryAcquireFast(s, f.permits)) {
            f.held = true;
            f.held_ctx = ctx;
            f.hdr.state = 1;
        } else {
            if (abi.isCancelled(ctx)) {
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
        if (semTryAcquireFast(s, permits)) {
            break;
        }
        if (fiberIsCancelledUnmasked(self)) {
            out.value = abi.tkyUnit();
            return abi.TKY_DONE_CANCELLED;
        }
        var req: TkySemWaitReq = .{ .sem = s, .need = permits };
        self.park_commit_fn = semParkCommit;
        self.park_arg = .{ .commit_arg = @ptrCast(&req) };
        fiberParkBlocking(self, .wait);
    }

    var body_out: abi.TkyOutcome = .{};
    const body_st = rc.tky_closure_call(ctx, env, thunk, 1, &unit_arg, &body_out);
    semReleasePermits(ctx, s, permits);
    out.* = body_out;
    return body_st;
}
