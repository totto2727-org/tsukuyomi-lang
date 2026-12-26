const std = @import("std");

const TkyStatus = enum(c_uint) { ok = 0, err = 1, cancelled = 2, exit = 3 };
const TkyVal = extern struct {
    tag: u32 = 0,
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
const TkySwiftCancelToken = opaque {};
const TkySwiftAwaiter = opaque {};
const TkySwiftContinuation = extern struct {
    user_data: ?*anyopaque = null,
    on_ok: ?*const fn (?*anyopaque, TkyVal) callconv(.c) void = null,
    on_err: ?*const fn (?*anyopaque, u32, TkyVal) callconv(.c) void = null,
    on_cancel: ?*const fn (?*anyopaque) callconv(.c) void = null,
    cancel_token: ?*TkySwiftCancelToken = null,
};

const FiberMainFn = *const fn (?*TkyFiberCtx, ?*const anyopaque, *TkyOutcome) callconv(.c) TkyStatus;
extern "c" fn tky_runtime_run(entry: FiberMainFn) c_int;
extern "c" fn tky_swift_val_unit() TkyVal;
extern "c" fn tky_swift_val_int(x: i64) TkyVal;
extern "c" fn tky_swift_release(v: TkyVal) void;
extern "c" fn tky_swift_awaiter_new(ctx: ?*TkyFiberCtx) ?*TkySwiftAwaiter;
extern "c" fn tky_swift_awaiter_continuation(awaiter: ?*TkySwiftAwaiter) TkySwiftContinuation;
extern "c" fn tky_swift_awaiter_cancel(awaiter: ?*TkySwiftAwaiter) void;
extern "c" fn tky_swift_awaiter_wait(awaiter: ?*TkySwiftAwaiter, out: ?*TkyOutcome) TkyStatus;
extern "c" fn tky_swift_awaiter_free(awaiter: ?*TkySwiftAwaiter) void;
extern "c" fn tky_swift_cancel_token_is_cancelled(token: ?*const TkySwiftCancelToken) bool;

fn publish(arg: ?*anyopaque) callconv(.c) ?*anyopaque {
    const c: *TkySwiftContinuation = @ptrCast(@alignCast(arg.?));
    c.on_ok.?(c.user_data, tky_swift_val_int(42));
    return null;
}

fn runFiber(ctx_opt: ?*TkyFiberCtx, env: ?*const anyopaque, out: *TkyOutcome) callconv(.c) TkyStatus {
    _ = env;
    out.value = tky_swift_val_unit();
    const ctx = ctx_opt orelse return .err;
    if (ctx.fiber == null) return .err;

    var i: u32 = 0;
    while (i < 128) : (i += 1) {
        const a = tky_swift_awaiter_new(ctx) orelse return .err;
        var c = tky_swift_awaiter_continuation(a);
        var thread: std.c.pthread_t = undefined;
        if (std.c.pthread_create(&thread, null, publish, &c) != .SUCCESS) {
            tky_swift_awaiter_free(a);
            return .err;
        }
        if ((i & 1) != 0) tky_swift_awaiter_cancel(a);
        var result: TkyOutcome = .{};
        const status = tky_swift_awaiter_wait(a, &result);
        const ok = if (status == .ok)
            result.value.payload.i64 == 42
        else
            ((i & 1) != 0 and status == .cancelled);
        tky_swift_release(result.value);
        tky_swift_awaiter_free(a);
        if (std.c.pthread_join(thread, null) != .SUCCESS or !ok) return .err;
    }

    const a = tky_swift_awaiter_new(ctx) orelse return .err;
    const c = tky_swift_awaiter_continuation(a);
    @atomicStore(u32, &ctx.cancelled, 1, .seq_cst);
    const cancelled_ok = tky_swift_awaiter_wait(a, null) == .cancelled;
    @atomicStore(u32, &ctx.cancelled, 0, .seq_cst);
    const tok_ok = tky_swift_cancel_token_is_cancelled(c.cancel_token);
    tky_swift_awaiter_free(a);
    c.on_cancel.?(c.user_data);
    return if (cancelled_ok and tok_ok) .ok else .err;
}

test "swift deferred fiber awaiter race and cancellation" {
    try std.testing.expectEqual(@as(c_int, 0), tky_runtime_run(runFiber));
}
