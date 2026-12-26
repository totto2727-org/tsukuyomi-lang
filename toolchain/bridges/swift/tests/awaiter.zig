const std = @import("std");

const TkyStatus = enum(c_uint) { ok = 0, err = 1, cancelled = 2, exit = 3 };
const TkyVal = extern struct {
    tag: u32 = 0,
    _pad: u32 = 0,
    payload: extern union { i64: i64, obj: ?*anyopaque } = .{ .i64 = 0 },
};
const TkyOutcome = extern struct { value: TkyVal = .{} };
const TkySwiftCancelToken = opaque {};
const TkySwiftAwaiter = opaque {};
const TkySwiftContinuation = extern struct {
    user_data: ?*anyopaque = null,
    on_ok: ?*const fn (?*anyopaque, TkyVal) callconv(.c) void = null,
    on_err: ?*const fn (?*anyopaque, u32, TkyVal) callconv(.c) void = null,
    on_cancel: ?*const fn (?*anyopaque) callconv(.c) void = null,
    cancel_token: ?*TkySwiftCancelToken = null,
};

extern "c" fn tky_live_allocations() i64;
extern "c" fn tky_str_from_cstr(s: [*:0]const u8) TkyVal;
extern "c" fn tky_swift_release(v: TkyVal) void;
extern "c" fn tky_swift_val_int(x: i64) TkyVal;
extern "c" fn tky_swift_awaiter_new(ctx: ?*anyopaque) ?*TkySwiftAwaiter;
extern "c" fn tky_swift_awaiter_continuation(awaiter: ?*TkySwiftAwaiter) TkySwiftContinuation;
extern "c" fn tky_swift_awaiter_cancel(awaiter: ?*TkySwiftAwaiter) void;
extern "c" fn tky_swift_awaiter_wait(awaiter: ?*TkySwiftAwaiter, out: ?*TkyOutcome) TkyStatus;
extern "c" fn tky_swift_awaiter_free(awaiter: ?*TkySwiftAwaiter) void;
extern "c" fn tky_swift_cancel_token_is_cancelled(token: ?*const TkySwiftCancelToken) bool;

fn finish(data: ?*anyopaque) callconv(.c) ?*anyopaque {
    const c: *TkySwiftContinuation = @ptrCast(@alignCast(data.?));
    c.on_ok.?(c.user_data, tky_swift_val_int(42));
    return null;
}

test "swift awaiter late callbacks and concurrent completion race" {
    const baseline = tky_live_allocations();
    var i: usize = 0;
    while (i < 3) : (i += 1) {
        const waiter = tky_swift_awaiter_new(null) orelse return error.OutOfMemory;
        const task = tky_swift_awaiter_continuation(waiter);
        tky_swift_awaiter_cancel(waiter);
        var out: TkyOutcome = .{};
        try std.testing.expectEqual(TkyStatus.cancelled, tky_swift_awaiter_wait(waiter, &out));
        tky_swift_awaiter_free(waiter);
        try std.testing.expect(tky_swift_cancel_token_is_cancelled(task.cancel_token));
        if (i == 0) task.on_cancel.?(task.user_data);
        if (i == 1) task.on_ok.?(task.user_data, tky_str_from_cstr("late"));
        if (i == 2) task.on_err.?(task.user_data, 1, tky_str_from_cstr("late"));
        try std.testing.expectEqual(baseline, tky_live_allocations());
    }

    i = 0;
    while (i < 256) : (i += 1) {
        const a = tky_swift_awaiter_new(null) orelse return error.OutOfMemory;
        var c = tky_swift_awaiter_continuation(a);
        var thread: std.c.pthread_t = undefined;
        try std.testing.expectEqual(std.c.E.SUCCESS, std.c.pthread_create(&thread, null, finish, &c));
        if (i % 2 != 0) tky_swift_awaiter_cancel(a);
        var out: TkyOutcome = .{};
        const st = tky_swift_awaiter_wait(a, &out);
        if (st == .ok) {
            try std.testing.expectEqual(@as(i64, 42), out.value.payload.i64);
        } else {
            try std.testing.expect(i % 2 != 0 and st == .cancelled);
        }
        tky_swift_release(out.value);
        try std.testing.expectEqual(TkyStatus.cancelled, tky_swift_awaiter_wait(a, null));
        tky_swift_awaiter_free(a);
        try std.testing.expectEqual(std.c.E.SUCCESS, std.c.pthread_join(thread, null));
        try std.testing.expectEqual(baseline, tky_live_allocations());
    }
}
