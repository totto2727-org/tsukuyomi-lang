const std = @import("std");

const TKY_BUILTIN_KOTLIN_BRIDGE_ERROR_TAG: u32 = 900006;

const TkyVal = extern struct {
    tag: u32 = 0,
    _pad: u32 = 0,
    payload: extern union { i64: i64, obj: ?*anyopaque } = .{ .i64 = 0 },
};

const TkyJniContinuation = extern struct {
    user_data: ?*anyopaque = null,
    on_ok: ?*const fn (?*anyopaque, TkyVal) callconv(.c) void = null,
    on_err: ?*const fn (?*anyopaque, u32, TkyVal) callconv(.c) void = null,
    on_cancel: ?*const fn (?*anyopaque) callconv(.c) void = null,
    cancel_token: ?*anyopaque = null,
};

extern "c" fn tky_str_len(v: TkyVal) usize;
extern "c" fn tky_obj_drop_slow(obj: *anyopaque) void;
extern "c" fn tky_jni_cont_handle_new(cont: TkyJniContinuation) ?*anyopaque;

var g_errors: std.atomic.Value(i32) = .init(0);

fn recordError(data: ?*anyopaque, tag: u32, value: TkyVal) callconv(.c) void {
    _ = data;
    std.debug.assert(tag == TKY_BUILTIN_KOTLIN_BRIDGE_ERROR_TAG);
    std.debug.assert(tky_str_len(value) > 0);
    if (value.tag == 3) {
        if (value.payload.obj) |ptr| {
            const rc_ptr: *u64 = @ptrCast(@alignCast(ptr));
            if (@atomicRmw(u64, rc_ptr, .Sub, 1, .acq_rel) == 1) tky_obj_drop_slow(ptr);
        }
    }
    _ = g_errors.fetchAdd(1, .seq_cst);
}

pub export fn Java_HostReplayKt_errorHandle(env: ?*anyopaque, cls: ?*anyopaque) callconv(.c) i64 {
    _ = env;
    _ = cls;
    const cont: TkyJniContinuation = .{ .on_err = recordError };
    return @bitCast(@as(u64, @intFromPtr(tky_jni_cont_handle_new(cont))));
}

pub export fn Java_HostReplayKt_errorCount(env: ?*anyopaque, cls: ?*anyopaque) callconv(.c) i32 {
    _ = env;
    _ = cls;
    return g_errors.load(.seq_cst);
}

test "dispatch continuation layout" {
    try std.testing.expectEqual(@as(usize, 40), @sizeOf(TkyJniContinuation));
    try std.testing.expectEqual(@as(i32, 0), g_errors.load(.seq_cst));
}
