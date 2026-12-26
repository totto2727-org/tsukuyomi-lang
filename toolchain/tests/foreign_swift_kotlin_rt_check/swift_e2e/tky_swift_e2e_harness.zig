const std = @import("std");

const TkyStatus = enum(c_uint) { ok = 0, err = 1, cancelled = 2, exit = 3 };
const TkyTag = enum(u32) { unit = 0, int = 1, bool_ = 2, obj = 3, f64 = 4, f32 = 5, uint = 6 };

const TkyVal = extern struct {
    tag: u32 = @intFromEnum(TkyTag.unit),
    _pad: u32 = 0,
    payload: extern union { i64: i64, obj: ?*anyopaque } = .{ .i64 = 0 },
};

const TkyOutcome = extern struct { value: TkyVal = .{} };

const TkyFiberCtx = extern struct {
    reductions: i32 = 0,
    cancelled: u32 = 0,
    worker_id: i32 = 0,
    cancel_mask_depth: u32 = 0,
    fiber: ?*anyopaque = null,
    fuel: i32 = 0,
    _fuel_pad: i32 = 0,
};

const TkySwiftSlabInfo = extern struct {
    valid: bool = false,
    raw_base: ?[*]u8 = null,
    data_ptr: ?[*]i64 = null,
    len: u64 = 0,
    byte_len: u64 = 0,
    elem_size: u64 = 0,
    version: u32 = 0,
    raw_addr: u64 = 0,
    data_addr: u64 = 0,
};

const TkySwiftCancelToken = opaque {};
const TkySwiftAwaiter = opaque {};

const TkySwiftContinuation = extern struct {
    user_data: ?*anyopaque = null,
    on_ok: ?*const fn (?*anyopaque, TkyVal) callconv(.c) void = null,
    on_err: ?*const fn (?*anyopaque, u32, TkyVal) callconv(.c) void = null,
    on_cancel: ?*const fn (?*anyopaque) callconv(.c) void = null,
    cancel_token: ?*TkySwiftCancelToken = null,
};

const TkySwiftE2EHandlerFn = *const fn (i64, i64, TkySwiftContinuation) callconv(.c) void;
const TkySwiftE2EDoneFn = *const fn (?*anyopaque, c_int, *const TkySwiftE2EFiberReport) callconv(.c) void;
const FiberMainFn = *const fn (?*TkyFiberCtx, ?*const anyopaque, *TkyOutcome) callconv(.c) TkyStatus;

pub const TkySwiftE2EFiberReport = extern struct {
    ok: bool = false,
    fiber_ok_passed: bool = false,
    fiber_slab_passed: bool = false,
    fiber_err_passed: bool = false,
    fiber_cancel_passed: bool = false,
    fiber_token_mask_passed: bool = false,
    pthread_awaiter_passed: bool = false,
    dup_callback_passed: bool = false,
    early_free_passed: bool = false,
    worker_id: i32 = 0,
    ok_value: i64 = 0,
    err_tag: u32 = 0,
    slab_first_value: i64 = 0,
    err_msg: [128]u8 = @splat(0),
};

comptime {
    if (@sizeOf(TkySwiftE2EFiberReport) != 168) @compileError("TkySwiftE2EFiberReport size mismatch");
    if (@offsetOf(TkySwiftE2EFiberReport, "worker_id") != 12) @compileError("worker_id offset mismatch");
    if (@offsetOf(TkySwiftE2EFiberReport, "ok_value") != 16) @compileError("ok_value offset mismatch");
    if (@offsetOf(TkySwiftE2EFiberReport, "err_tag") != 24) @compileError("err_tag offset mismatch");
    if (@offsetOf(TkySwiftE2EFiberReport, "slab_first_value") != 32) @compileError("slab_first_value offset mismatch");
    if (@offsetOf(TkySwiftE2EFiberReport, "err_msg") != 40) @compileError("err_msg offset mismatch");
}

extern "c" fn tky_runtime_run(entry: FiberMainFn) c_int;
extern "c" fn tky_swift_val_unit() TkyVal;
extern "c" fn tky_swift_val_int(x: i64) TkyVal;
extern "c" fn tky_swift_val_as_int(v: TkyVal) i64;
extern "c" fn tky_swift_release(v: TkyVal) void;
extern "c" fn tky_swift_str_from_utf8(data: ?[*]const u8, len: usize) TkyVal;
extern "c" fn tky_swift_str_cstr(v: TkyVal) ?[*:0]const u8;
extern "c" fn tky_swift_error_new(tag: u32, msg: ?[*]const u8, len: usize) TkyVal;
extern "c" fn tky_swift_error_read(err_val: TkyVal, out_tag: ?*u32, out_msg_val: ?*TkyVal) bool;
extern "c" fn tky_swift_slab_from_i64(data: ?[*]const i64, len: u64) TkyVal;
extern "c" fn tky_swift_slab_inspect(slab_val: TkyVal, out_info: *TkySwiftSlabInfo) bool;
extern "c" fn tky_swift_cancel_token_from_fiber(ctx: ?*TkyFiberCtx) ?*TkySwiftCancelToken;
extern "c" fn tky_swift_cancel_token_cancel(tok: ?*TkySwiftCancelToken) void;
extern "c" fn tky_swift_cancel_token_is_cancelled(tok: ?*const TkySwiftCancelToken) bool;
extern "c" fn tky_swift_cancel_token_free(tok: ?*TkySwiftCancelToken) void;
extern "c" fn tky_swift_awaiter_new(ctx: ?*TkyFiberCtx) ?*TkySwiftAwaiter;
extern "c" fn tky_swift_awaiter_continuation(aw: *TkySwiftAwaiter) TkySwiftContinuation;
extern "c" fn tky_swift_awaiter_wait(aw: *TkySwiftAwaiter, out: *TkyOutcome) TkyStatus;
extern "c" fn tky_swift_awaiter_cancel(aw: *TkySwiftAwaiter) void;
extern "c" fn tky_swift_awaiter_free(aw: *TkySwiftAwaiter) void;

var g_swift_handler: ?TkySwiftE2EHandlerFn = null;
var g_swift_cancel_mu: std.c.pthread_mutex_t = std.c.PTHREAD_MUTEX_INITIALIZER;
var g_swift_cancel_cv: std.c.pthread_cond_t = std.c.PTHREAD_COND_INITIALIZER;
var g_swift_cancel_done: bool = false;
var g_c_async_started: std.atomic.Value(bool) = .init(false);
var g_c_async_saw_cancel: std.atomic.Value(bool) = .init(false);
var g_report: TkySwiftE2EFiberReport = .{};

fn sleepMsOs(ms: i64) void {
    var req: std.c.timespec = .{
        .sec = @intCast(@divTrunc(ms, 1000)),
        .nsec = @intCast(@rem(ms, 1000) * 1_000_000),
    };
    while (std.c.nanosleep(&req, &req) == -1) {}
}

pub export fn tky_swift_e2e_register_handler(fn_ptr: ?TkySwiftE2EHandlerFn) callconv(.c) void {
    g_swift_handler = fn_ptr;
}

pub export fn tky_swift_e2e_notify_swift_cancel_done() callconv(.c) void {
    _ = std.c.pthread_mutex_lock(&g_swift_cancel_mu);
    g_swift_cancel_done = true;
    _ = std.c.pthread_cond_broadcast(&g_swift_cancel_cv);
    _ = std.c.pthread_mutex_unlock(&g_swift_cancel_mu);
}

fn resetSwiftCancelDone() void {
    _ = std.c.pthread_mutex_lock(&g_swift_cancel_mu);
    g_swift_cancel_done = false;
    _ = std.c.pthread_mutex_unlock(&g_swift_cancel_mu);
}

fn waitSwiftCancelDone() void {
    _ = std.c.pthread_mutex_lock(&g_swift_cancel_mu);
    while (!g_swift_cancel_done) {
        _ = std.c.pthread_cond_wait(&g_swift_cancel_cv, &g_swift_cancel_mu);
    }
    _ = std.c.pthread_mutex_unlock(&g_swift_cancel_mu);
}

// ---- Zero-copy slab helpers ----

pub export fn tky_swift_e2e_make_slab(
    data: ?[*]const i64,
    len: u64,
    out_raw_addr: ?*u64,
    out_data_addr: ?*u64,
) callconv(.c) TkyVal {
    const slab = tky_swift_slab_from_i64(data, len);
    var info: TkySwiftSlabInfo = .{};
    if (tky_swift_slab_inspect(slab, &info)) {
        if (out_raw_addr) |p| p.* = info.raw_addr;
        if (out_data_addr) |p| p.* = info.data_addr;
    } else {
        if (out_raw_addr) |p| p.* = 0;
        if (out_data_addr) |p| p.* = 0;
    }
    return slab;
}

pub export fn tky_swift_e2e_slab_read(slab_val: TkyVal, idx: u64, out_data_addr: ?*u64) callconv(.c) i64 {
    var info: TkySwiftSlabInfo = .{};
    if (!tky_swift_slab_inspect(slab_val, &info)) {
        if (out_data_addr) |p| p.* = 0;
        return -1;
    }
    if (out_data_addr) |p| p.* = info.data_addr;
    if (idx >= info.len) return -1;
    return info.data_ptr.?[@intCast(idx)];
}

pub export fn tky_swift_e2e_slab_write(slab_val: TkyVal, idx: u64, value: i64) callconv(.c) void {
    var info: TkySwiftSlabInfo = .{};
    if (!tky_swift_slab_inspect(slab_val, &info) or idx >= info.len) return;
    info.data_ptr.?[@intCast(idx)] = value;
}

pub export fn tky_swift_e2e_make_non_slab_obj() callconv(.c) TkyVal {
    const msg = "not-a-slab";
    return tky_swift_str_from_utf8(msg.ptr, msg.len);
}

// ---- C async pthread operations ----

const IntAsyncArgs = struct { input: i64, cont: TkySwiftContinuation };
fn cAsyncIntThread(arg: ?*anyopaque) callconv(.c) ?*anyopaque {
    const args: *IntAsyncArgs = @ptrCast(@alignCast(arg.?));
    defer std.c.free(args);
    sleepMsOs(5);
    args.cont.on_ok.?(args.cont.user_data, tky_swift_val_int(args.input * 10));
    return null;
}

pub export fn tky_swift_e2e_c_async_int(input: i64, cont: TkySwiftContinuation) callconv(.c) void {
    const args: *IntAsyncArgs = @ptrCast(@alignCast(std.c.malloc(@sizeOf(IntAsyncArgs)).?));
    args.* = .{ .input = input, .cont = cont };
    var tid: std.c.pthread_t = undefined;
    _ = std.c.pthread_create(&tid, null, cAsyncIntThread, args);
    _ = std.c.pthread_detach(tid);
}

const SlabAsyncArgs = struct {
    values: [3]i64,
    out_raw_addr: ?*u64,
    out_data_addr: ?*u64,
    cont: TkySwiftContinuation,
};
fn cAsyncSlabThread(arg: ?*anyopaque) callconv(.c) ?*anyopaque {
    const args: *SlabAsyncArgs = @ptrCast(@alignCast(arg.?));
    defer std.c.free(args);
    sleepMsOs(5);
    var raw_addr: u64 = 0;
    var data_addr: u64 = 0;
    const slab = tky_swift_e2e_make_slab(&args.values, 3, &raw_addr, &data_addr);
    if (args.out_raw_addr) |p| p.* = raw_addr;
    if (args.out_data_addr) |p| p.* = data_addr;
    args.cont.on_ok.?(args.cont.user_data, slab);
    return null;
}

pub export fn tky_swift_e2e_c_async_slab(
    v0: i64,
    v1: i64,
    v2: i64,
    out_raw_addr: ?*u64,
    out_data_addr: ?*u64,
    cont: TkySwiftContinuation,
) callconv(.c) void {
    const args: *SlabAsyncArgs = @ptrCast(@alignCast(std.c.malloc(@sizeOf(SlabAsyncArgs)).?));
    args.* = .{
        .values = .{ v0, v1, v2 },
        .out_raw_addr = out_raw_addr,
        .out_data_addr = out_data_addr,
        .cont = cont,
    };
    var tid: std.c.pthread_t = undefined;
    _ = std.c.pthread_create(&tid, null, cAsyncSlabThread, args);
    _ = std.c.pthread_detach(tid);
}

const ErrAsyncArgs = struct {
    tag: u32,
    msg: [128]u8 = @splat(0),
    cont: TkySwiftContinuation,
};
fn cAsyncErrThread(arg: ?*anyopaque) callconv(.c) ?*anyopaque {
    const args: *ErrAsyncArgs = @ptrCast(@alignCast(arg.?));
    defer std.c.free(args);
    sleepMsOs(5);
    const msg_slice = std.mem.sliceTo(&args.msg, 0);
    const err = tky_swift_error_new(args.tag, msg_slice.ptr, msg_slice.len);
    args.cont.on_err.?(args.cont.user_data, args.tag, err);
    return null;
}

pub export fn tky_swift_e2e_c_async_error(tag: u32, msg: ?[*:0]const u8, cont: TkySwiftContinuation) callconv(.c) void {
    const args: *ErrAsyncArgs = @ptrCast(@alignCast(std.c.calloc(1, @sizeOf(ErrAsyncArgs)).?));
    args.tag = tag;
    args.cont = cont;
    if (msg) |m| {
        const s = std.mem.span(m);
        const n = @min(s.len, args.msg.len - 1);
        @memcpy(args.msg[0..n], s[0..n]);
    }
    var tid: std.c.pthread_t = undefined;
    _ = std.c.pthread_create(&tid, null, cAsyncErrThread, args);
    _ = std.c.pthread_detach(tid);
}

const CancelAsyncArgs = struct { cont: TkySwiftContinuation };
fn cAsyncCancelThread(arg: ?*anyopaque) callconv(.c) ?*anyopaque {
    const args: *CancelAsyncArgs = @ptrCast(@alignCast(arg.?));
    defer std.c.free(args);
    g_c_async_started.store(true, .release);
    var i: usize = 0;
    while (i < 500) : (i += 1) {
        if (tky_swift_cancel_token_is_cancelled(args.cont.cancel_token)) {
            g_c_async_saw_cancel.store(true, .release);
            args.cont.on_cancel.?(args.cont.user_data);
            return null;
        }
        sleepMsOs(2);
    }
    args.cont.on_ok.?(args.cont.user_data, tky_swift_val_int(-1));
    return null;
}

pub export fn tky_swift_e2e_c_async_cancellable(cont: TkySwiftContinuation) callconv(.c) void {
    const args: *CancelAsyncArgs = @ptrCast(@alignCast(std.c.malloc(@sizeOf(CancelAsyncArgs)).?));
    args.* = .{ .cont = cont };
    var tid: std.c.pthread_t = undefined;
    _ = std.c.pthread_create(&tid, null, cAsyncCancelThread, args);
    _ = std.c.pthread_detach(tid);
}

pub export fn tky_swift_e2e_c_async_worker_started() callconv(.c) bool {
    return g_c_async_started.load(.acquire);
}

pub export fn tky_swift_e2e_c_async_saw_cancel() callconv(.c) bool {
    return g_c_async_saw_cancel.load(.acquire);
}

pub export fn tky_swift_e2e_c_async_reset_flags() callconv(.c) void {
    g_c_async_started.store(false, .release);
    g_c_async_saw_cancel.store(false, .release);
}

// ---- Tsukuyomi M:N fiber suite ----

fn cancelAfterDelayThread(arg: ?*anyopaque) callconv(.c) ?*anyopaque {
    const aw: *TkySwiftAwaiter = @ptrCast(@alignCast(arg.?));
    sleepMsOs(15);
    tky_swift_awaiter_cancel(aw);
    return null;
}

fn e2eFiberMain(ctx_opt: ?*TkyFiberCtx, env: ?*const anyopaque, out: *TkyOutcome) callconv(.c) TkyStatus {
    _ = env;
    out.value = tky_swift_val_unit();
    const ctx = ctx_opt orelse return .err;
    g_report.worker_id = ctx.worker_id;
    const handler = g_swift_handler orelse return .err;

    // 1. Fiber awaits Swift async success (int)
    {
        const aw = tky_swift_awaiter_new(ctx).?;
        handler(0, 42, tky_swift_awaiter_continuation(aw));
        var res: TkyOutcome = .{ .value = tky_swift_val_unit() };
        const st = tky_swift_awaiter_wait(aw, &res);
        if (st == .ok and res.value.tag == @intFromEnum(TkyTag.int) and tky_swift_val_as_int(res.value) == 127) {
            g_report.fiber_ok_passed = true;
            g_report.ok_value = tky_swift_val_as_int(res.value);
        }
        tky_swift_release(res.value);
        tky_swift_awaiter_free(aw);
    }

    // 2. Fiber awaits Swift async returning zero-copy IBSL v1 slab
    {
        const aw = tky_swift_awaiter_new(ctx).?;
        handler(3, 314, tky_swift_awaiter_continuation(aw));
        var res: TkyOutcome = .{ .value = tky_swift_val_unit() };
        const st = tky_swift_awaiter_wait(aw, &res);
        var info: TkySwiftSlabInfo = .{};
        if (st == .ok and tky_swift_slab_inspect(res.value, &info) and
            info.len == 3 and info.data_ptr.?[0] == 314 and info.data_ptr.?[1] == 315 and info.data_ptr.?[2] == 316)
        {
            g_report.fiber_slab_passed = true;
            g_report.slab_first_value = info.data_ptr.?[0];
        }
        tky_swift_release(res.value);
        tky_swift_awaiter_free(aw);
    }

    // 3. Fiber awaits Swift async typed error
    {
        const aw = tky_swift_awaiter_new(ctx).?;
        handler(1, 0, tky_swift_awaiter_continuation(aw));
        var res: TkyOutcome = .{ .value = tky_swift_val_unit() };
        const st = tky_swift_awaiter_wait(aw, &res);
        var tag: u32 = 0;
        var msg_val = tky_swift_val_unit();
        if (st == .err and tky_swift_error_read(res.value, &tag, &msg_val)) {
            if (tky_swift_str_cstr(msg_val)) |cstr| {
                const s = std.mem.span(cstr);
                if (tag == 900123 and std.mem.eql(u8, s, "swift-typed-boom")) {
                    g_report.fiber_err_passed = true;
                }
                const n = @min(s.len, g_report.err_msg.len - 1);
                @memcpy(g_report.err_msg[0..n], s[0..n]);
            }
            g_report.err_tag = tag;
        }
        tky_swift_release(msg_val);
        tky_swift_release(res.value);
        tky_swift_awaiter_free(aw);
    }

    // 4. Fiber cancellation propagation into Swift async throws
    {
        resetSwiftCancelDone();
        const aw = tky_swift_awaiter_new(ctx).?;
        handler(2, 0, tky_swift_awaiter_continuation(aw));
        var cancel_tid: std.c.pthread_t = undefined;
        _ = std.c.pthread_create(&cancel_tid, null, cancelAfterDelayThread, aw);
        var res: TkyOutcome = .{ .value = tky_swift_val_unit() };
        const st = tky_swift_awaiter_wait(aw, &res);
        _ = std.c.pthread_join(cancel_tid, null);
        waitSwiftCancelDone();
        if (st == .cancelled) g_report.fiber_cancel_passed = true;
        tky_swift_release(res.value);
        tky_swift_awaiter_free(aw);
    }

    // 5. Cancel token honors TkyFiberCtx->cancelled and cancel_mask_depth
    {
        var fake_ctx: TkyFiberCtx = .{};
        const tok = tky_swift_cancel_token_from_fiber(&fake_ctx).?;
        const init_clear = !tky_swift_cancel_token_is_cancelled(tok);
        @atomicStore(u32, &fake_ctx.cancelled, 1, .release);
        const seen_unmasked = tky_swift_cancel_token_is_cancelled(tok);
        @atomicStore(u32, &fake_ctx.cancel_mask_depth, 1, .release);
        const ignored_masked = !tky_swift_cancel_token_is_cancelled(tok);
        tky_swift_cancel_token_cancel(tok);
        const explicit_overrides = tky_swift_cancel_token_is_cancelled(tok);
        tky_swift_cancel_token_free(tok);
        g_report.fiber_token_mask_passed = init_clear and seen_unmasked and ignored_masked and explicit_overrides;
    }

    // 6. Pthread-mode awaiter (ctx == NULL)
    {
        const aw = tky_swift_awaiter_new(null).?;
        tky_swift_e2e_c_async_int(9, tky_swift_awaiter_continuation(aw));
        var res: TkyOutcome = .{ .value = tky_swift_val_unit() };
        const st = tky_swift_awaiter_wait(aw, &res);
        if (st == .ok and tky_swift_val_as_int(res.value) == 90) g_report.pthread_awaiter_passed = true;
        tky_swift_release(res.value);
        tky_swift_awaiter_free(aw);
    }

    // 7. Duplicate completion releases extra heap value without leak
    {
        const aw = tky_swift_awaiter_new(null).?;
        const cont = tky_swift_awaiter_continuation(aw);
        cont.on_ok.?(cont.user_data, tky_swift_val_int(11));
        cont.on_ok.?(cont.user_data, tky_swift_str_from_utf8("dup-drop", 8));
        var res: TkyOutcome = .{ .value = tky_swift_val_unit() };
        const st = tky_swift_awaiter_wait(aw, &res);
        if (st == .ok and tky_swift_val_as_int(res.value) == 11) g_report.dup_callback_passed = true;
        tky_swift_release(res.value);
        tky_swift_awaiter_free(aw);
    }

    // 8. Early free without completion releases deferred cleanly
    {
        const aw = tky_swift_awaiter_new(ctx).?;
        tky_swift_awaiter_free(aw);
        g_report.early_free_passed = true;
    }

    g_report.ok =
        g_report.fiber_ok_passed and
        g_report.fiber_slab_passed and
        g_report.fiber_err_passed and
        g_report.fiber_cancel_passed and
        g_report.fiber_token_mask_passed and
        g_report.pthread_awaiter_passed and
        g_report.dup_callback_passed and
        g_report.early_free_passed;

    return if (g_report.ok) .ok else .err;
}

const RunnerArgs = struct { ctx: ?*anyopaque, on_done: TkySwiftE2EDoneFn };

fn runtimeRunnerThread(arg: ?*anyopaque) callconv(.c) ?*anyopaque {
    const args: *RunnerArgs = @ptrCast(@alignCast(arg.?));
    defer std.c.free(args);
    g_report = .{};
    const rc = tky_runtime_run(e2eFiberMain);
    args.on_done(args.ctx, rc, &g_report);
    return null;
}

pub export fn tky_swift_e2e_start_fiber_suite(ctx: ?*anyopaque, on_done: TkySwiftE2EDoneFn) callconv(.c) bool {
    const raw = std.c.malloc(@sizeOf(RunnerArgs)) orelse return false;
    const args: *RunnerArgs = @ptrCast(@alignCast(raw));
    args.* = .{ .ctx = ctx, .on_done = on_done };
    var tid: std.c.pthread_t = undefined;
    if (std.c.pthread_create(&tid, null, runtimeRunnerThread, args) != .SUCCESS) {
        std.c.free(args);
        return false;
    }
    _ = std.c.pthread_detach(tid);
    return true;
}

test "TkySwiftE2EFiberReport ABI layout and async flags" {
    try std.testing.expectEqual(@as(usize, 168), @sizeOf(TkySwiftE2EFiberReport));
    tky_swift_e2e_c_async_reset_flags();
    try std.testing.expect(!tky_swift_e2e_c_async_worker_started());
    try std.testing.expect(!tky_swift_e2e_c_async_saw_cancel());
}
