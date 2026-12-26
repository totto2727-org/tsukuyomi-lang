const std = @import("std");

const TkyStatus = enum(c_uint) { ok = 0, err = 1, cancelled = 2, exit = 3 };
const TkyVal = extern struct {
    tag: u32 = 0,
    _pad: u32 = 0,
    payload: extern union { i64: i64, obj: ?*anyopaque } = .{ .i64 = 0 },
};
const TkyOutcome = extern struct { value: TkyVal = .{} };
const TkyJniContinuation = extern struct {
    user_data: ?*anyopaque = null,
    on_ok: ?*const fn (?*anyopaque, TkyVal) callconv(.c) void = null,
    on_err: ?*const fn (?*anyopaque, u32, TkyVal) callconv(.c) void = null,
    on_cancel: ?*const fn (?*anyopaque) callconv(.c) void = null,
    cancel_token: ?*anyopaque = null,
};

extern "c" fn tky_live_allocations() i64;
extern "c" fn tky_obj_drop_slow(obj: *anyopaque) void;
extern "c" fn tky_jni_awaiter_new(ctx: ?*anyopaque) ?*anyopaque;
extern "c" fn tky_jni_awaiter_continuation(a: ?*anyopaque) TkyJniContinuation;
extern "c" fn tky_jni_awaiter_wait(a: ?*anyopaque, out: ?*TkyOutcome) TkyStatus;
extern "c" fn tky_jni_awaiter_free(a: ?*anyopaque) void;
extern "c" fn tky_jni_cont_handle_new(cont: TkyJniContinuation) ?*anyopaque;
extern "c" fn tky_jni_cont_handle_free(h: ?*anyopaque) void;
extern "c" fn tky_jni_cancel_token_retain(tok: ?*anyopaque) void;
extern "c" fn tky_jni_cancel_token_detach_fiber(tok: ?*anyopaque) void;
extern "c" fn tky_jni_attach_callback(env: ?*anyopaque, cb: ?*anyopaque, tok: ?*anyopaque) TkyJniContinuation;

extern "c" fn Java_dev_tsukuyomi_bridge_TkyNative_nativeSlabAlloc(env: ?*anyopaque, cls: ?*anyopaque, len: i64) i64;
extern "c" fn Java_dev_tsukuyomi_bridge_TkyNative_nativeSlabFromLongArray(env: ?*anyopaque, cls: ?*anyopaque, values: ?*anyopaque) i64;
extern "c" fn Java_dev_tsukuyomi_bridge_TkyNative_nativeSlabRetain(env: ?*anyopaque, cls: ?*anyopaque, handle: i64) void;
extern "c" fn Java_dev_tsukuyomi_bridge_TkyNative_nativeSlabRelease(env: ?*anyopaque, cls: ?*anyopaque, handle: i64) void;
extern "c" fn Java_dev_tsukuyomi_bridge_TkyNative_nativeSlabRc(env: ?*anyopaque, cls: ?*anyopaque, handle: i64) i64;
extern "c" fn Java_dev_tsukuyomi_bridge_TkyNative_nativeSlabLength(env: ?*anyopaque, cls: ?*anyopaque, handle: i64) i64;
extern "c" fn Java_dev_tsukuyomi_bridge_TkyNative_nativeSlabDataAddress(env: ?*anyopaque, cls: ?*anyopaque, handle: i64) i64;
extern "c" fn Java_dev_tsukuyomi_bridge_TkyNative_nativeSlabDirectBuffer(env: ?*anyopaque, cls: ?*anyopaque, handle: i64) ?*anyopaque;
extern "c" fn Java_dev_tsukuyomi_bridge_TkyNative_nativeSlabHeaderDirectBuffer(env: ?*anyopaque, cls: ?*anyopaque, handle: i64) ?*anyopaque;
extern "c" fn Java_dev_tsukuyomi_bridge_TkyNative_nativeSlabGetElement(env: ?*anyopaque, cls: ?*anyopaque, handle: i64, idx: i64) i64;
extern "c" fn Java_dev_tsukuyomi_bridge_TkyNative_nativeSlabSetElement(env: ?*anyopaque, cls: ?*anyopaque, handle: i64, idx: i64, val: i64) void;
extern "c" fn Java_dev_tsukuyomi_bridge_TkyNative_nativeCancelTokenNew(env: ?*anyopaque, cls: ?*anyopaque) i64;
extern "c" fn Java_dev_tsukuyomi_bridge_TkyNative_nativeCancelTokenCancel(env: ?*anyopaque, cls: ?*anyopaque, handle: i64) void;
extern "c" fn Java_dev_tsukuyomi_bridge_TkyNative_nativeCancelTokenIsCancelled(env: ?*anyopaque, cls: ?*anyopaque, handle: i64) u8;
extern "c" fn Java_dev_tsukuyomi_bridge_TkyNative_nativeCancelTokenFree(env: ?*anyopaque, cls: ?*anyopaque, handle: i64) void;
extern "c" fn Java_dev_tsukuyomi_bridge_TkyNative_nativeIsContinuationCancelled(env: ?*anyopaque, cls: ?*anyopaque, handle: i64) u8;
extern "c" fn Java_dev_tsukuyomi_bridge_TkyNative_nativeCompleteContinuationOkInt(env: ?*anyopaque, cls: ?*anyopaque, handle: i64, val: i64) void;
extern "c" fn Java_dev_tsukuyomi_bridge_TkyNative_nativeCompleteContinuationOkString(env: ?*anyopaque, cls: ?*anyopaque, handle: i64, val: ?*anyopaque) void;
extern "c" fn Java_dev_tsukuyomi_bridge_TkyNative_nativeCompleteContinuationOkSlab(env: ?*anyopaque, cls: ?*anyopaque, handle: i64, slab: i64) void;
extern "c" fn Java_dev_tsukuyomi_bridge_TkyNative_nativeCompleteContinuationErr(env: ?*anyopaque, cls: ?*anyopaque, handle: i64, tag: i32, msg: ?*anyopaque) void;
extern "c" fn Java_dev_tsukuyomi_bridge_TkyNative_nativeCompleteContinuationCancel(env: ?*anyopaque, cls: ?*anyopaque, handle: i64) void;

fn releaseVal(v: TkyVal) void {
    if (v.tag != 3) return;
    const ptr = v.payload.obj orelse return;
    const rc_ptr: *u64 = @ptrCast(@alignCast(ptr));
    if (@atomicRmw(u64, rc_ptr, .Sub, 1, .acq_rel) == 1) {
        tky_obj_drop_slow(ptr);
    }
}

test "kotlin JNI bounds and null guards" {
    const live = tky_live_allocations();
    try std.testing.expectEqual(@as(i64, 0), Java_dev_tsukuyomi_bridge_TkyNative_nativeSlabAlloc(null, null, -1));
    try std.testing.expectEqual(@as(i64, 0), Java_dev_tsukuyomi_bridge_TkyNative_nativeSlabFromLongArray(null, null, null));
    Java_dev_tsukuyomi_bridge_TkyNative_nativeSlabRetain(null, null, 0);
    Java_dev_tsukuyomi_bridge_TkyNative_nativeSlabRelease(null, null, 0);
    try std.testing.expectEqual(@as(i64, 0), Java_dev_tsukuyomi_bridge_TkyNative_nativeSlabRc(null, null, 0));
    try std.testing.expectEqual(@as(i64, 0), Java_dev_tsukuyomi_bridge_TkyNative_nativeSlabLength(null, null, 0));
    try std.testing.expectEqual(@as(i64, 0), Java_dev_tsukuyomi_bridge_TkyNative_nativeSlabDataAddress(null, null, 0));
    try std.testing.expect(Java_dev_tsukuyomi_bridge_TkyNative_nativeSlabDirectBuffer(null, null, 0) == null);
    try std.testing.expect(Java_dev_tsukuyomi_bridge_TkyNative_nativeSlabHeaderDirectBuffer(null, null, 0) == null);
    try std.testing.expectEqual(@as(i64, 0), Java_dev_tsukuyomi_bridge_TkyNative_nativeSlabGetElement(null, null, 0, 0));
    Java_dev_tsukuyomi_bridge_TkyNative_nativeSlabSetElement(null, null, 0, 0, 1);

    const slab = Java_dev_tsukuyomi_bridge_TkyNative_nativeSlabAlloc(null, null, 1);
    try std.testing.expect(slab != 0);
    Java_dev_tsukuyomi_bridge_TkyNative_nativeSlabSetElement(null, null, slab, 0, 42);
    try std.testing.expectEqual(@as(i64, 42), Java_dev_tsukuyomi_bridge_TkyNative_nativeSlabGetElement(null, null, slab, 0));
    for ([_]i64{ -1, 1 }) |idx| {
        Java_dev_tsukuyomi_bridge_TkyNative_nativeSlabSetElement(null, null, slab, idx, 0);
        try std.testing.expectEqual(@as(i64, 0), Java_dev_tsukuyomi_bridge_TkyNative_nativeSlabGetElement(null, null, slab, idx));
    }

    Java_dev_tsukuyomi_bridge_TkyNative_nativeCancelTokenCancel(null, null, 0);
    Java_dev_tsukuyomi_bridge_TkyNative_nativeCancelTokenFree(null, null, 0);
    try std.testing.expectEqual(@as(u8, 0), Java_dev_tsukuyomi_bridge_TkyNative_nativeCancelTokenIsCancelled(null, null, 0));
    try std.testing.expectEqual(@as(u8, 0), Java_dev_tsukuyomi_bridge_TkyNative_nativeIsContinuationCancelled(null, null, 0));
    Java_dev_tsukuyomi_bridge_TkyNative_nativeCompleteContinuationOkInt(null, null, 0, 1);
    Java_dev_tsukuyomi_bridge_TkyNative_nativeCompleteContinuationOkString(null, null, 0, null);
    Java_dev_tsukuyomi_bridge_TkyNative_nativeCompleteContinuationOkSlab(null, null, 0, 0);
    Java_dev_tsukuyomi_bridge_TkyNative_nativeCompleteContinuationErr(null, null, 0, 1, null);
    Java_dev_tsukuyomi_bridge_TkyNative_nativeCompleteContinuationCancel(null, null, 0);

    var i: usize = 0;
    while (i < 6) : (i += 1) {
        const a = tky_jni_awaiter_new(null) orelse return error.OutOfMemory;
        const c = tky_jni_awaiter_continuation(a);
        const h: i64 = @bitCast(@as(u64, @intFromPtr(tky_jni_cont_handle_new(c))));
        try std.testing.expect(h != 0 and Java_dev_tsukuyomi_bridge_TkyNative_nativeIsContinuationCancelled(null, null, h) == 0);
        switch (i) {
            0 => Java_dev_tsukuyomi_bridge_TkyNative_nativeCompleteContinuationOkInt(null, null, h, 7),
            1 => Java_dev_tsukuyomi_bridge_TkyNative_nativeCompleteContinuationOkString(null, null, h, null),
            2 => Java_dev_tsukuyomi_bridge_TkyNative_nativeCompleteContinuationOkSlab(null, null, h, slab),
            3 => Java_dev_tsukuyomi_bridge_TkyNative_nativeCompleteContinuationOkSlab(null, null, h, 0),
            4 => Java_dev_tsukuyomi_bridge_TkyNative_nativeCompleteContinuationErr(null, null, h, 2, null),
            5 => Java_dev_tsukuyomi_bridge_TkyNative_nativeCompleteContinuationCancel(null, null, h),
            else => unreachable,
        }
        var out: TkyOutcome = .{};
        const expected: TkyStatus = if (i < 3) .ok else if (i == 5) .cancelled else .err;
        try std.testing.expectEqual(expected, tky_jni_awaiter_wait(a, &out));
        releaseVal(out.value);
        tky_jni_awaiter_free(a);
    }

    const empty: TkyJniContinuation = .{};
    Java_dev_tsukuyomi_bridge_TkyNative_nativeCompleteContinuationOkString(null, null, @bitCast(@as(u64, @intFromPtr(tky_jni_cont_handle_new(empty)))), null);
    Java_dev_tsukuyomi_bridge_TkyNative_nativeCompleteContinuationOkSlab(null, null, @bitCast(@as(u64, @intFromPtr(tky_jni_cont_handle_new(empty)))), slab);
    Java_dev_tsukuyomi_bridge_TkyNative_nativeCompleteContinuationErr(null, null, @bitCast(@as(u64, @intFromPtr(tky_jni_cont_handle_new(empty)))), 1, null);
    Java_dev_tsukuyomi_bridge_TkyNative_nativeCompleteContinuationCancel(null, null, @bitCast(@as(u64, @intFromPtr(tky_jni_cont_handle_new(empty)))));

    const token = Java_dev_tsukuyomi_bridge_TkyNative_nativeCancelTokenNew(null, null);
    Java_dev_tsukuyomi_bridge_TkyNative_nativeCancelTokenCancel(null, null, token);
    try std.testing.expectEqual(@as(u8, 1), Java_dev_tsukuyomi_bridge_TkyNative_nativeCancelTokenIsCancelled(null, null, token));
    Java_dev_tsukuyomi_bridge_TkyNative_nativeCancelTokenFree(null, null, token);
    Java_dev_tsukuyomi_bridge_TkyNative_nativeSlabRelease(null, null, slab);

    tky_jni_cont_handle_free(null);
    tky_jni_cancel_token_retain(null);
    tky_jni_cancel_token_detach_fiber(null);
    try std.testing.expect(tky_jni_awaiter_continuation(null).user_data == null);
    try std.testing.expect(tky_jni_attach_callback(null, null, null).user_data == null);
    try std.testing.expectEqual(live, tky_live_allocations());
}
