// Single-fiber cooperative runtime (sync + O2-B stackless coroutines) for wasm32-freestanding.
// Implements the full fiber.zig C ABI without pthreads/mmap.

const std = @import("std");
const abi = @import("abi.zig");
const rc = @import("rc.zig");
const wasi = @import("wasi.zig");
const lc = @import("libc_wasm32.zig");
const os = @import("os_wasm32.zig");

pub const NativeFiberFn = *const fn (
    ?*abi.TkyFiberCtx,
    ?*const abi.TkyEnv,
    ?*anyopaque,
    ?*abi.TkyOutcome,
) callconv(.c) c_int;

pub var g_main_ok: bool = false;
var g_jobs: i64 = 1;
var g_stackless_spawned: i64 = 0;
var g_stackful_spawned: i64 = 0;
var g_stackful_promotions: i64 = 0;

const ParkKind = enum(u8) {
    none = 0,
    requeue = 1,
    join = 2,
    sleep = 3,
};

const WasmFiber = struct {
    top_frame: ?*abi.TkyCoroFrame = null,
    shared_env: ?*abi.TkySharedEnv = null,
    next_ready: ?*WasmFiber = null,
    next_sleep: ?*WasmFiber = null,
    wake_ms: i64 = 0,
    park_kind: ParkKind = .none,
    join_target: ?*WasmFiber = null,
    finished: bool = false,
    cancelled: u32 = 0,
    status: c_int = abi.TKY_DONE_OK,
    outcome: abi.TkyOutcome = .{},
    resume_status: c_int = abi.TKY_DONE_OK,
    resume_val: abi.TkyVal = .{},
    refs: u32 = 1,
    is_root: bool = false,
};

var g_ready_head: ?*WasmFiber = null;
var g_ready_tail: ?*WasmFiber = null;
var g_sleep_head: ?*WasmFiber = null;
var g_virtual_ms: i64 = 0;

fn sleepPush(f: *WasmFiber) void {
    f.next_sleep = g_sleep_head;
    g_sleep_head = f;
}

fn sleepRemove(target: *WasmFiber) bool {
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
            return true;
        }
        prev = node;
        cur = node.next_sleep;
    }
    return false;
}

fn sleepWakeReady() void {
    var prev: ?*WasmFiber = null;
    var cur = g_sleep_head;
    while (cur) |node| {
        const next = node.next_sleep;
        if (node.wake_ms <= g_virtual_ms or node.cancelled != 0) {
            if (prev) |p| {
                p.next_sleep = next;
            } else {
                g_sleep_head = next;
            }
            node.next_sleep = null;
            node.park_kind = .none;
            readyPush(node);
        } else {
            prev = node;
        }
        cur = next;
    }
}

fn sleepWakeEarliest() bool {
    var cur = g_sleep_head orelse return false;
    var min_wake = cur.wake_ms;
    while (cur.next_sleep) |n| {
        cur = n;
        if (cur.wake_ms < min_wake) min_wake = cur.wake_ms;
    }
    if (min_wake > g_virtual_ms) g_virtual_ms = min_wake;
    sleepWakeReady();
    return true;
}

fn readyPush(f: *WasmFiber) void {
    f.next_ready = null;
    if (g_ready_tail) |t| {
        t.next_ready = f;
        g_ready_tail = f;
    } else {
        g_ready_head = f;
        g_ready_tail = f;
    }
}

fn readyPop() ?*WasmFiber {
    const f = g_ready_head orelse return null;
    g_ready_head = f.next_ready;
    if (g_ready_head == null) g_ready_tail = null;
    f.next_ready = null;
    return f;
}

fn wasmFiberUnref(f: *WasmFiber) void {
    if (f.refs <= 1) {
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
};

const TkyQueue = extern struct {
    hdr: abi.TkyObjHeader = .{},
    cap: usize = 0,
    head: usize = 0,
    len: usize = 0,
    buf_cap: usize = 0,
    items: ?[*]abi.TkyVal = null,
};

const TkySemaphore = extern struct {
    hdr: abi.TkyObjHeader = .{},
    permits: i64 = 0,
};

const TkySchedule = extern struct {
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
            var steps: usize = 0;
            while (!wf.finished and steps < 10_000_000) : (steps += 1) {
                stepFiber(wf);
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
    if (d.resolved) rc.release(d.value);
}

fn queueDrop(obj: ?*abi.TkyObjHeader) callconv(.c) void {
    const o = obj orelse return;
    const q: *TkyQueue = @ptrCast(@alignCast(o));
    if (q.items) |items| {
        for (0..q.len) |i| {
            rc.release(items[(q.head + i) % q.buf_cap]);
        }
        lc.wFree(items);
    }
}

fn monotonicNowNs() i64 {
    return @intCast(wasi.nowNs(wasi.CLOCK_MONOTONIC));
}

pub export fn tky_clock_now_ms() callconv(.c) i64 {
    return @divTrunc(monotonicNowNs(), 1_000_000);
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

pub export fn tky_rt_stackful_fibers_spawned() callconv(.c) i64 {
    return g_stackful_spawned;
}

pub export fn tky_rt_stackful_promotions() callconv(.c) i64 {
    return g_stackful_promotions;
}

// ============================================================================
// Stackless Coroutine Frame Allocation & Cooperative Driver
// ============================================================================

fn allocCoroFrame(comptime T: type, resume_fn: abi.TkyCoroPollFn, drop_fn: abi.TkyCoroDropFn) *T {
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

fn saveAndMaskCancel(ctx: *abi.TkyFiberCtx, fib: *WasmFiber) u32 {
    const saved = fib.cancelled | ctx.cancelled;
    ctx.cancel_mask_depth += 1;
    fib.cancelled = 0;
    ctx.cancelled = 0;
    return saved;
}

fn restoreCancel(ctx: *abi.TkyFiberCtx, fib: *WasmFiber, saved: u32) void {
    if (ctx.cancel_mask_depth > 0) ctx.cancel_mask_depth -= 1;
    fib.cancelled = saved;
    ctx.cancelled = if (ctx.cancel_mask_depth > 0) 0 else saved;
}

fn stepFiber(fib: *WasmFiber) void {
    if (fib.finished) return;
    if (fib.park_kind == .join) {
        if (fib.join_target) |t| {
            if (!t.finished) {
                readyPush(fib);
                return;
            }
        }
        fib.park_kind = .none;
        fib.join_target = null;
    } else if (fib.park_kind == .requeue) {
        fib.park_kind = .none;
    }

    var ctx: abi.TkyFiberCtx = .{
        .reductions = abi.REDUCTION_BUDGET,
        .cancelled = fib.cancelled,
        .worker_id = 0,
        .cancel_mask_depth = 0,
        .fiber = @ptrCast(fib),
        .fuel = abi.FUEL_BUDGET,
        ._fuel_pad = abi.TKY_CTX_FLAG_STACKLESS,
    };
    const base_env = rc.tky_shared_env_ptr(fib.shared_env);
    var budget: usize = 4096;
    var promote_once = false;
    while (fib.top_frame) |top| {
        if (budget == 0) {
            fib.cancelled = ctx.cancelled;
            fib.park_kind = .requeue;
            readyPush(fib);
            return;
        }
        budget -= 1;
        const env = effectiveEnv(top, base_env);
        var out_st: c_int = abi.TKY_DONE_OK;
        var out_val: abi.TkyOutcome = .{};
        const r_st = fib.resume_status;
        const r_val = fib.resume_val;
        fib.resume_status = abi.TKY_DONE_OK;
        fib.resume_val = abi.tkyUnit();
        const was_promoted = promote_once;
        if (promote_once) {
            ctx._fuel_pad &= ~abi.TKY_CTX_FLAG_STACKLESS;
            promote_once = false;
        }
        const poll = top.resume_fn(&ctx, env, top, r_st, r_val, &out_st, &out_val);
        ctx._fuel_pad |= abi.TKY_CTX_FLAG_STACKLESS;
        if (poll == abi.TKY_CORO_TAIL_CALL) {
            rc.release(out_val.value);
            continue;
        }
        if (poll == abi.TKY_CORO_SUSPENDED) {
            rc.release(out_val.value);
            fib.cancelled = ctx.cancelled;
            if (fib.park_kind == .sleep) {
                sleepPush(fib);
            } else {
                if (fib.park_kind == .none) fib.park_kind = .requeue;
                readyPush(fib);
            }
            return;
        }
        if (poll == abi.TKY_CORO_NEED_STACK) {
            if (was_promoted) lc.wAbort();
            rc.release(out_val.value);
            g_stackful_promotions += 1;
            promote_once = true;
            continue;
        }
        // READY: pop current frame and propagate result to parent or finish fiber.
        const parent = top.parent;
        top.drop_fn(top);
        fib.top_frame = parent;
        if (parent != null) {
            fib.resume_status = out_st;
            fib.resume_val = out_val.value;
        } else {
            fib.status = out_st;
            fib.outcome = out_val;
            fib.finished = true;
            return;
        }
    }
    fib.finished = true;
}

fn driveFiberToFrame(ctx: *abi.TkyFiberCtx, env: *const abi.TkyEnv, fib: *WasmFiber, stop_parent: ?*abi.TkyCoroFrame, out: *abi.TkyOutcome) c_int {
    const saved_pad = ctx._fuel_pad;
    ctx._fuel_pad |= abi.TKY_CTX_FLAG_STACKLESS;
    defer ctx._fuel_pad = saved_pad;

    var cur_st: c_int = abi.TKY_DONE_OK;
    var cur_val: abi.TkyVal = abi.tkyUnit();
    var promote_once = false;
    while (fib.top_frame) |top| {
        if (top == stop_parent) break;
        const e = effectiveEnv(top, env);
        var out_st: c_int = abi.TKY_DONE_OK;
        var out_val: abi.TkyOutcome = .{};
        const was_promoted = promote_once;
        if (promote_once) {
            ctx._fuel_pad &= ~abi.TKY_CTX_FLAG_STACKLESS;
            promote_once = false;
        }
        const poll = top.resume_fn(ctx, e, top, cur_st, cur_val, &out_st, &out_val);
        ctx._fuel_pad |= abi.TKY_CTX_FLAG_STACKLESS;
        cur_st = abi.TKY_DONE_OK;
        cur_val = abi.tkyUnit();
        if (poll == abi.TKY_CORO_TAIL_CALL) {
            rc.release(out_val.value);
            continue;
        }
        if (poll == abi.TKY_CORO_SUSPENDED) {
            rc.release(out_val.value);
            if (fib.park_kind == .sleep) {
                const target_wake = fib.wake_ms;
                while (readyPop()) |other| {
                    const saved_fib = ctx.fiber;
                    stepFiber(other);
                    ctx.fiber = saved_fib;
                }
                if (target_wake > g_virtual_ms) g_virtual_ms = target_wake;
                sleepWakeReady();
            } else if (readyPop()) |other| {
                const saved_fib = ctx.fiber;
                stepFiber(other);
                ctx.fiber = saved_fib;
            }
            if (fib.park_kind == .join) {
                if (fib.join_target) |jt| {
                    while (!jt.finished) {
                        if (readyPop()) |next| {
                            const saved_fib = ctx.fiber;
                            stepFiber(next);
                            ctx.fiber = saved_fib;
                        } else if (!sleepWakeEarliest()) {
                            const saved_fib = ctx.fiber;
                            stepFiber(jt);
                            ctx.fiber = saved_fib;
                        }
                    }
                }
                fib.join_target = null;
            }
            fib.park_kind = .none;
            continue;
        }
        if (poll == abi.TKY_CORO_NEED_STACK) {
            if (was_promoted) lc.wAbort();
            rc.release(out_val.value);
            g_stackful_promotions += 1;
            promote_once = true;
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

const TkySyncClosureFrame = extern struct {
    hdr: abi.TkyCoroFrame = undefined,
    closure: abi.TkyVal = .{},
    argc: u32 = 0,
    inline_argv: [4]abi.TkyVal = .{ .{}, .{}, .{}, .{} },
    heap_argv: ?[*]abi.TkyVal = null,
};

fn syncClosureResume(
    ctx: ?*abi.TkyFiberCtx,
    env: ?*const abi.TkyEnv,
    raw: ?*abi.TkyCoroFrame,
    _: c_int,
    resume_val: abi.TkyVal,
    out_status: ?*c_int,
    out_val: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    rc.release(resume_val);
    const f: *TkySyncClosureFrame = @ptrCast(@alignCast(raw.?));
    const argv: ?[*]const abi.TkyVal = if (f.argc == 0) null else if (f.argc <= 4) &f.inline_argv else f.heap_argv;
    var res: abi.TkyOutcome = .{};
    const st = rc.tky_closure_call(ctx, env, f.closure, f.argc, argv, &res);
    out_status.?.* = st;
    out_val.?.* = res;
    return abi.TKY_CORO_READY;
}

fn syncClosureDrop(raw: ?*abi.TkyCoroFrame) callconv(.c) void {
    const f: *TkySyncClosureFrame = @ptrCast(@alignCast(raw.?));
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
    const f: *WasmFiber = @ptrCast(@alignCast(ctx.fiber.?));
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
    f.wake_ms = g_virtual_ms + ms;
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
    if (h.wasm_fiber) |wf| {
        if (wf.finished) {
            out_val.value = rc.retain(wf.outcome.value);
            out_status.* = wf.status;
            return abi.TKY_CORO_READY;
        }
        const self: *WasmFiber = @ptrCast(@alignCast(ctx.fiber.?));
        self.park_kind = .join;
        self.join_target = wf;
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
    if (abi.isCancelled(ctx)) {
        out_val.value = abi.tkyUnit();
        out_status.* = abi.TKY_DONE_CANCELLED;
        return abi.TKY_CORO_READY;
    }
    if (g_ready_head == null) {
        out_val.value = abi.tkyUnit();
        out_status.* = abi.TKY_DONE_CANCELLED;
        return abi.TKY_CORO_READY;
    }
    const self: *WasmFiber = @ptrCast(@alignCast(ctx.fiber.?));
    self.park_kind = .requeue;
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
    if (q.cap == 0 or q.len < q.cap) {
        _ = tky_queue_offer(ctx, qv, v);
        out_val.value = abi.tkyUnit();
        out_status.* = abi.TKY_DONE_OK;
        return abi.TKY_CORO_READY;
    }
    if (abi.isCancelled(ctx) or g_ready_head == null) {
        out_val.value = abi.tkyUnit();
        out_status.* = abi.TKY_DONE_CANCELLED;
        return abi.TKY_CORO_READY;
    }
    const self: *WasmFiber = @ptrCast(@alignCast(ctx.fiber.?));
    self.park_kind = .requeue;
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
    if (abi.isCancelled(ctx) or g_ready_head == null) {
        out_val.value = abi.tkyUnit();
        out_status.* = abi.TKY_DONE_CANCELLED;
        return abi.TKY_CORO_READY;
    }
    const self: *WasmFiber = @ptrCast(@alignCast(ctx.fiber.?));
    self.park_kind = .requeue;
    return abi.TKY_CORO_SUSPENDED;
}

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
    if (f.hdr.state == 0) {
        rc.release(r_val);
        var st: c_int = abi.TKY_DONE_OK;
        var res: abi.TkyOutcome = .{};
        const p = pushThunkOrFallback(ctx, env, f.left_thunk, 0, null, 1, &f.hdr, &st, &res);
        if (p != abi.TKY_CORO_READY) return p;
        if (st != abi.TKY_DONE_OK) {
            out_st.?.* = st;
            out_val.?.* = res;
            return abi.TKY_CORO_READY;
        }
        f.left_val = res.value;
        f.hdr.state = 2;
        const p2 = pushThunkOrFallback(ctx, env, f.right_thunk, 0, null, 2, &f.hdr, &st, &res);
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
        const p2 = pushThunkOrFallback(ctx, env, f.right_thunk, 0, null, 2, &f.hdr, &st, &res);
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

fn fiberAllResume(ctx_o: ?*abi.TkyFiberCtx, env: ?*const abi.TkyEnv, raw: ?*abi.TkyCoroFrame, r_st: c_int, r_val: abi.TkyVal, out_st: ?*c_int, out_val: ?*abi.TkyOutcome) callconv(.c) c_int {
    const ctx = ctx_o.?;
    const f: *TkyFiberAllFrame = @ptrCast(@alignCast(raw.?));
    if (f.hdr.state == 0) {
        rc.release(r_val);
        f.count = rc.tky_box_len(f.thunk_list);
        if (f.count == 0) {
            out_st.?.* = abi.TKY_DONE_OK;
            out_val.?.* = .{ .value = rc.tky_list_new(0, null) };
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
    while (f.idx < f.count) {
        const th = rc.tky_box_get(f.thunk_list, f.idx);
        var st: c_int = abi.TKY_DONE_OK;
        var res: abi.TkyOutcome = .{};
        const p = pushThunkOrFallback(ctx, env, th, 0, null, 1, &f.hdr, &st, &res);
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
    out_val.?.* = .{ .value = rc.tky_list_new(f.count, f.vals) };
    return abi.TKY_CORO_READY;
}

pub export fn tky_coro_new_fiber_all(env: ?*const abi.TkyEnv, thunk_list: abi.TkyVal) callconv(.c) *abi.TkyCoroFrame {
    const f = allocCoroFrame(TkyFiberAllFrame, fiberAllResume, fiberAllDrop);
    f.hdr.owned_env = rc.sharedEnvFromRaw(env);
    f.thunk_list = rc.retain(thunk_list);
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
    if (f.hdr.state == 0) {
        rc.release(r_val);
        var st: c_int = abi.TKY_DONE_OK;
        var res: abi.TkyOutcome = .{};
        const p = pushThunkOrFallback(ctx, env, f.acq_thunk, 0, null, 1, &f.hdr, &st, &res);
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
    if (f.hdr.state == 0) {
        rc.release(r_val);
        var st: c_int = abi.TKY_DONE_OK;
        var res: abi.TkyOutcome = .{};
        const p = pushThunkOrFallback(ctx, env, f.body_thunk, 0, null, 1, &f.hdr, &st, &res);
        if (p != abi.TKY_CORO_READY) return p;
        if (f.only_on_interrupt and st != abi.TKY_DONE_CANCELLED) {
            out_st.?.* = st;
            out_val.?.* = res;
            return abi.TKY_CORO_READY;
        }
        f.saved_status = st;
        f.saved_val = res.value;
        f.saved_cancel = saveAndMaskCancel(ctx, fib);
        const p2 = pushThunkOrFallback(ctx, env, f.hook_thunk, 0, null, 2, &f.hdr, &st, &res);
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
        const p2 = pushThunkOrFallback(ctx, env, f.hook_thunk, 0, null, 2, &f.hdr, &st, &res);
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

const TkyFiberRaceFrame = extern struct {
    hdr: abi.TkyCoroFrame = undefined,
    left_thunk: abi.TkyVal = .{},
    right_thunk: abi.TkyVal = .{},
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
    const frame = tky_coro_from_closure(thunk, 0, null) orelse return null;
    const wf: *WasmFiber = @ptrCast(@alignCast(rc.xcalloc(1, @sizeOf(WasmFiber), "WasmFiber").?));
    wf.* = .{
        .top_frame = frame,
        .shared_env = rc.sharedEnvFromRaw(env),
        .refs = 1,
    };
    g_stackless_spawned += 1;
    return wf;
}

fn runCooperativeRace(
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
    while (!lf.finished and !rf.finished) {
        if (readyPop()) |next| {
            stepFiber(next);
        } else if (!sleepWakeEarliest()) {
            stepFiber(lf);
            if (!lf.finished) stepFiber(rf);
        }
    }
    const winner = if (lf.finished) lf else rf;
    const loser = if (lf.finished) rf else lf;
    loser.cancelled = 1;
    if (sleepRemove(loser)) {
        loser.park_kind = .none;
        readyPush(loser);
    }
    while (!loser.finished) {
        if (readyPop()) |next| {
            stepFiber(next);
        } else if (!sleepWakeEarliest()) {
            stepFiber(loser);
        }
    }
    out_st.* = winner.status;
    out_val.* = .{ .value = rc.retain(winner.outcome.value) };
    wasmFiberUnref(lf);
    wasmFiberUnref(rf);
    return true;
}

fn fiberRaceResume(ctx_o: ?*abi.TkyFiberCtx, env: ?*const abi.TkyEnv, raw: ?*abi.TkyCoroFrame, r_st: c_int, r_val: abi.TkyVal, out_st: ?*c_int, out_val: ?*abi.TkyOutcome) callconv(.c) c_int {
    const f: *TkyFiberRaceFrame = @ptrCast(@alignCast(raw.?));
    if (f.hdr.state == 0) {
        rc.release(r_val);
        if (abi.tkyValAsObj(f.right_thunk, abi.TKY_OBJ_CLOSURE) != null) {
            if (runCooperativeRace(ctx_o.?, env, f.left_thunk, f.right_thunk, out_st.?, out_val.?)) {
                return abi.TKY_CORO_READY;
            }
        }
        return pushThunkOrFallback(ctx_o.?, env, f.left_thunk, 0, null, 1, &f.hdr, out_st.?, out_val.?);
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
    return &f.hdr;
}

pub export fn tky_coro_new_clock_timeout(env: ?*const abi.TkyEnv, _: i64, thunk: abi.TkyVal) callconv(.c) *abi.TkyCoroFrame {
    const f = allocCoroFrame(TkyFiberRaceFrame, fiberRaceResume, fiberRaceDrop);
    f.hdr.owned_env = rc.sharedEnvFromRaw(env);
    f.left_thunk = rc.retain(thunk);
    f.right_thunk = abi.tkyUnit();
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
    while (true) {
        var st: c_int = abi.TKY_DONE_OK;
        var res: abi.TkyOutcome = .{};
        const p = pushThunkOrFallback(ctx_o.?, env, f.thunk, 0, null, 1, &f.hdr, &st, &res);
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

fn freeValSlice(ptr_opt: ?[*]abi.TkyVal, n: usize) void {
    const ptr = ptr_opt orelse return;
    for (0..n) |i| rc.release(ptr[i]);
    rc.tky_coro_free(@ptrCast(ptr), @sizeOf(abi.TkyVal) * n);
}

fn layerProvideDrop(raw: ?*abi.TkyCoroFrame) callconv(.c) void {
    const f: *TkyLayerProvideFrame = @ptrCast(@alignCast(raw.?));
    if (f.masked) {
        if (f.mask_ctx) |mc| {
            if (mc.cancel_mask_depth > 0) mc.cancel_mask_depth -= 1;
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
                    if (abi.isStackless(ctx)) return abi.TKY_CORO_NEED_STACK;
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
                    if (abi.isStackless(ctx)) return abi.TKY_CORO_NEED_STACK;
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
                        ctx.cancel_mask_depth += 1;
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
                    if (ctx.cancel_mask_depth > 0) ctx.cancel_mask_depth -= 1;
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
                    ctx.cancel_mask_depth += 1;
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
                    if (ctx.cancel_mask_depth > 0) ctx.cancel_mask_depth -= 1;
                    f.masked = false;
                    f.mask_ctx = null;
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
};

fn semWithPermitsDrop(raw: ?*abi.TkyCoroFrame) callconv(.c) void {
    const f: *TkySemWithPermitsFrame = @ptrCast(@alignCast(raw.?));
    rc.release(f.sem);
    rc.release(f.thunk);
    rc.tky_shared_env_unref(f.hdr.owned_env);
    rc.tky_coro_free(@ptrCast(f), @sizeOf(TkySemWithPermitsFrame));
}

fn semWithPermitsResume(ctx_o: ?*abi.TkyFiberCtx, env: ?*const abi.TkyEnv, raw: ?*abi.TkyCoroFrame, r_st: c_int, r_val: abi.TkyVal, out_st: ?*c_int, out_val: ?*abi.TkyOutcome) callconv(.c) c_int {
    const f: *TkySemWithPermitsFrame = @ptrCast(@alignCast(raw.?));
    const s_opt: ?*TkySemaphore = if (abi.tkyValAsObj(f.sem, abi.TKY_OBJ_SEMAPHORE)) |o| @ptrCast(@alignCast(o)) else null;
    if (f.hdr.state == 0) {
        rc.release(r_val);
        if (s_opt) |s| s.permits -= f.permits;
        var st: c_int = abi.TKY_DONE_OK;
        var res: abi.TkyOutcome = .{};
        const p = pushThunkOrFallback(ctx_o.?, env, f.thunk, 0, null, 1, &f.hdr, &st, &res);
        if (p != abi.TKY_CORO_READY) return p;
        if (s_opt) |s| s.permits += f.permits;
        out_st.?.* = st;
        out_val.?.* = res;
        return abi.TKY_CORO_READY;
    }
    if (s_opt) |s| s.permits += f.permits;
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

// ============================================================================
// Safepoint & Synchronous / Cooperative Public Fiber API
// ============================================================================

pub export fn tky_safepoint_slow(ctx: *abi.TkyFiberCtx) callconv(.c) c_int {
    if (abi.isCancelled(ctx)) {
        ctx.fuel = -1;
        return abi.TKY_DONE_CANCELLED;
    }
    ctx.fuel = abi.SINGLE_FIBER_FUEL_BUDGET;
    return abi.TKY_DONE_OK;
}

pub export fn tky_yield_from_safepoint(ctx: ?*abi.TkyFiberCtx) callconv(.c) c_int {
    if (ctx) |c| {
        if (abi.isCancelled(c)) return abi.TKY_DONE_CANCELLED;
    }
    return abi.TKY_DONE_OK;
}

pub export fn tky_rt_safepoint(ctx: *abi.TkyFiberCtx) callconv(.c) c_int {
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
            if (tky_coro_from_closure(thunk, 0, null)) |frame| {
                const wf: *WasmFiber = @ptrCast(@alignCast(rc.xcalloc(1, @sizeOf(WasmFiber), "WasmFiber").?));
                wf.* = .{
                    .top_frame = frame,
                    .shared_env = rc.sharedEnvFromRaw(env),
                    .refs = 1,
                };
                g_stackless_spawned += 1;
                readyPush(wf);
                h.wasm_fiber = wf;
                out.value = abi.tkyObj(&h.hdr);
                return abi.TKY_DONE_OK;
            }
        }
    }
    g_stackful_spawned += 1;
    var child_out: abi.TkyOutcome = .{};
    const st = rc.tky_closure_call(ctx, env, thunk, 0, null, &child_out);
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
    const h: *TkyFiberHandle = @ptrCast(@alignCast(fiber_val.payload.obj.?));
    if (h.wasm_fiber) |wf| {
        while (!wf.finished) {
            if (readyPop()) |next| {
                stepFiber(next);
            } else {
                stepFiber(wf);
            }
        }
        out.value = rc.retain(wf.outcome.value);
        return wf.status;
    }
    _ = ctx;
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
    if (abi.isStackless(ctx)) {
        const frame = tky_coro_new_fiber_zip(env, left_thunk, right_thunk);
        return tky_coro_drive_sync(ctx, env, frame, out);
    }
    var l_out: abi.TkyOutcome = .{};
    const ls = rc.tky_closure_call(ctx, env, left_thunk, 0, null, &l_out);
    if (ls != abi.TKY_DONE_OK) {
        out.value = l_out.value;
        return ls;
    }
    var r_out: abi.TkyOutcome = .{};
    const rs = rc.tky_closure_call(ctx, env, right_thunk, 0, null, &r_out);
    if (rs != abi.TKY_DONE_OK) {
        rc.release(l_out.value);
        out.value = r_out.value;
        return rs;
    }
    var pair = [2]abi.TkyVal{ l_out.value, r_out.value };
    out.value = rc.tky_box_new(abi.TKY_OBJ_TUPLE, 0, 2, &pair);
    rc.release(l_out.value);
    rc.release(r_out.value);
    return abi.TKY_DONE_OK;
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
    const raw = rc.xcalloc(n, @sizeOf(abi.TkyVal), "tky_fiber_all").?;
    const vals: [*]abi.TkyVal = @ptrCast(@alignCast(raw));
    defer lc.wFree(raw);
    for (0..n) |i| {
        const th = rc.tky_box_get(thunk_list, @intCast(i));
        var item_out: abi.TkyOutcome = .{};
        const st = rc.tky_closure_call(ctx, env, th, 0, null, &item_out);
        rc.release(th);
        if (st != abi.TKY_DONE_OK) {
            for (0..i) |j| rc.release(vals[j]);
            out.value = item_out.value;
            return st;
        }
        vals[i] = item_out.value;
    }
    out.value = rc.tky_list_new(n, vals);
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
    return rc.tky_closure_call(ctx, env, left_thunk, 0, null, out);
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
    var acq: abi.TkyOutcome = .{};
    const st_a = rc.tky_closure_call(ctx, env, acquire_thunk, 0, null, &acq);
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
    const st = rc.tky_closure_call(ctx, env, body_thunk, 0, null, out);
    const saved = saveAndMaskCancel(ctx, fib);
    var fin_out: abi.TkyOutcome = .{};
    _ = rc.tky_closure_call(ctx, env, finalizer_thunk, 0, null, &fin_out);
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
    const st = rc.tky_closure_call(ctx, env, body_thunk, 0, null, out);
    if (st == abi.TKY_DONE_CANCELLED) {
        const saved = saveAndMaskCancel(ctx, fib);
        var int_out: abi.TkyOutcome = .{};
        _ = rc.tky_closure_call(ctx, env, interrupt_thunk, 0, null, &int_out);
        rc.release(int_out.value);
        restoreCancel(ctx, fib, saved);
    }
    return st;
}

pub export fn tky_clock_timeout(
    ctx: *abi.TkyFiberCtx,
    env: ?*const abi.TkyEnv,
    _: i64,
    thunk: abi.TkyVal,
    out: *abi.TkyOutcome,
) callconv(.c) c_int {
    return rc.tky_closure_call(ctx, env, thunk, 0, null, out);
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
    var attempt: i64 = 0;
    while (true) {
        var res: abi.TkyOutcome = .{};
        const st = rc.tky_closure_call(ctx, env, thunk, 0, null, &res);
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
    const q: *TkyQueue = @ptrCast(@alignCast(rc.allocObj(@sizeOf(TkyQueue), abi.TKY_OBJ_QUEUE, 0, queueDrop)));
    q.cap = if (cap <= 0) 1 else (std.math.cast(usize, cap) orelse rc.tky_oom_abort("Queue.bounded"));
    q.buf_cap = q.cap;
    q.items = @ptrCast(@alignCast(rc.xcalloc(q.buf_cap, @sizeOf(abi.TkyVal), "tky_queue_bounded").?));
    return abi.tkyObj(&q.hdr);
}

pub export fn tky_queue_unbounded() callconv(.c) abi.TkyVal {
    const q: *TkyQueue = @ptrCast(@alignCast(rc.allocObj(@sizeOf(TkyQueue), abi.TKY_OBJ_QUEUE, 0, queueDrop)));
    q.cap = 0;
    q.buf_cap = 16;
    q.items = @ptrCast(@alignCast(rc.xcalloc(q.buf_cap, @sizeOf(abi.TkyVal), "tky_queue_unbounded").?));
    return abi.tkyObj(&q.hdr);
}

pub export fn tky_queue_offer(_: *abi.TkyFiberCtx, qv: abi.TkyVal, v: abi.TkyVal) callconv(.c) c_int {
    const obj = abi.tkyValAsObj(qv, abi.TKY_OBJ_QUEUE) orelse return abi.TKY_DONE_OK;
    const q: *TkyQueue = @ptrCast(@alignCast(obj));
    if (q.len == q.buf_cap) {
        const ncap = q.buf_cap * 2;
        const nitems: [*]abi.TkyVal = @ptrCast(@alignCast(rc.xcalloc(ncap, @sizeOf(abi.TkyVal), "tky_queue_offer").?));
        if (q.items) |old| {
            for (0..q.len) |i| nitems[i] = old[(q.head + i) % q.buf_cap];
            lc.wFree(old);
        }
        q.items = nitems;
        q.head = 0;
        q.buf_cap = ncap;
    }
    _ = rc.retain(v);
    q.items.?[(q.head + q.len) % q.buf_cap] = v;
    q.len += 1;
    return abi.TKY_DONE_OK;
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
    out.value = q.items.?[q.head];
    q.head = (q.head + 1) % q.buf_cap;
    q.len -= 1;
    return abi.TKY_DONE_OK;
}

pub export fn tky_queue_size(qv: abi.TkyVal) callconv(.c) i64 {
    const obj = abi.tkyValAsObj(qv, abi.TKY_OBJ_QUEUE) orelse return 0;
    const q: *const TkyQueue = @ptrCast(@alignCast(obj));
    return @intCast(q.len);
}

pub export fn tky_semaphore_make(permits: i64) callconv(.c) abi.TkyVal {
    const s: *TkySemaphore = @ptrCast(@alignCast(rc.allocObj(@sizeOf(TkySemaphore), abi.TKY_OBJ_SEMAPHORE, 0, null)));
    s.permits = permits;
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
    const s_opt: ?*TkySemaphore = if (abi.tkyValAsObj(sem_val, abi.TKY_OBJ_SEMAPHORE)) |o| @ptrCast(@alignCast(o)) else null;
    if (s_opt) |s| s.permits -= permits;
    const st = rc.tky_closure_call(ctx, env, thunk, 0, null, out);
    if (s_opt) |s| s.permits += permits;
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
    os.initWasiArgsOnce();
    g_stackless_spawned = 0;
    g_stackful_spawned = 0;
    g_stackful_promotions = 0;
    g_ready_head = null;
    g_ready_tail = null;
    const env: *abi.TkyEnv = @ptrCast(@alignCast(rc.xcalloc(1, @sizeOf(abi.TkyEnv), "tky_runtime_run").?));
    defer lc.wFree(env);
    var root_fib: WasmFiber = .{ .is_root = true };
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
    const st = entry(&ctx, env, &out);
    rc.release(out.value);
    const exit_code = os.tky_proc_get_exit_code();
    g_main_ok = (st == abi.TKY_DONE_OK and exit_code == 0);
    if (st == abi.TKY_DONE_EXIT) return exit_code;
    if (st != abi.TKY_DONE_OK) return if (exit_code != 0) exit_code else 1;
    return exit_code;
}

pub export fn tky_runtime_run_coro(entry_create: abi.TkyMainCoroCreateFn) callconv(.c) c_int {
    os.initWasiArgsOnce();
    g_stackless_spawned = 0;
    g_stackful_spawned = 0;
    g_stackful_promotions = 0;
    g_ready_head = null;
    g_ready_tail = null;
    var root_fib: WasmFiber = .{ .is_root = true, .top_frame = entry_create() };
    stepFiber(&root_fib);
    while (!root_fib.finished) {
        if (readyPop()) |rf| {
            stepFiber(rf);
        } else if (sleepWakeEarliest()) {
            continue;
        } else {
            stepFiber(&root_fib);
        }
    }
    const st = root_fib.status;
    rc.release(root_fib.outcome.value);
    root_fib.outcome.value = abi.tkyUnit();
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
        0 => rc.tky_list_map(ctx, env, f.fn_val, f.col_val, out_val.?),
        1 => rc.tky_list_fold(ctx, env, f.fn_val, f.acc, f.col_val, out_val.?),
        2 => collections_wasm.tky_array_map(ctx, env, f.fn_val, f.col_val, out_val),
        3 => collections_wasm.tky_array_fold(ctx, env, f.fn_val, f.acc, f.col_val, out_val),
        4 => collections_wasm.tky_array_filter(ctx, env, f.fn_val, f.col_val, out_val),
        5 => collections_wasm.tky_array_tabulate(ctx, env, f.col_val.payload.i64_val, f.fn_val, out_val),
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
