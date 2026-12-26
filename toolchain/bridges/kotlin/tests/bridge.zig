const std = @import("std");
const bridge = @import("bridge");

extern "c" fn JNI_CreateJavaVM(pvm: *?*bridge.JavaVM, penv: *?*anyopaque, args: *anyopaque) bridge.jint;
extern "c" fn tky_live_allocations() i64;
extern "c" fn tky_slab_from_i64_slice(data: ?[*]const i64, len: u64) bridge.TkyVal;
extern "c" fn tky_str_from_cstr(s: [*:0]const u8) bridge.TkyVal;
extern "c" fn tky_str_len(v: bridge.TkyVal) usize;
extern "c" fn tky_str_cstr(v: bridge.TkyVal) ?[*:0]const u8;
extern "c" fn tky_box_new(kind: u32, tag: u32, nfields: u32, fields: ?[*]const bridge.TkyVal) bridge.TkyVal;
extern "c" fn tky_obj_drop_slow(obj: *bridge.TkyObjHeader) void;

inline fn releaseVal(v: bridge.TkyVal) void {
    if (v.tag != @intFromEnum(bridge.TkyTag.obj)) return;
    const o = v.payload.obj orelse return;
    const base: [*]bridge.TkyObjMeta = @ptrFromInt(@intFromPtr(o));
    const sh = (base - 1)[0].shared;
    if (sh == bridge.TKY_SHARED_LOCAL) {
        o.rc -%= 1;
        if (o.rc == 0) tky_obj_drop_slow(o);
    } else if (sh == bridge.TKY_SHARED_ATOMIC) {
        if (@atomicRmw(u64, &o.rc, .Sub, 1, .acq_rel) == 1) tky_obj_drop_slow(o);
    }
}

fn complete(data: ?*anyopaque) callconv(.c) ?*anyopaque {
    const cont: *bridge.TkyJniContinuation = @ptrCast(@alignCast(data.?));
    cont.on_ok.?(cont.user_data, .{ .tag = @intFromEnum(bridge.TkyTag.int), .payload = .{ .i64 = 42 } });
    return null;
}

test "kotlin JNI bridge internals, awaiter race, and JVM UTF-8 roundtrip" {
    const baseline = tky_live_allocations();
    const element: i64 = 1;
    const slab = tky_slab_from_i64_slice(@ptrCast(&element), 1);
    const handle: bridge.jlong = @bitCast(@as(u64, @intFromPtr(slab.payload.obj)));
    bridge.Java_dev_tsukuyomi_bridge_TkyNative_nativeSlabRetain(null, null, handle);
    const meta_base: [*]bridge.TkyObjMeta = @ptrFromInt(@intFromPtr(slab.payload.obj.?));
    try std.testing.expectEqual(bridge.TKY_SHARED_ATOMIC, (meta_base - 1)[0].shared);
    bridge.Java_dev_tsukuyomi_bridge_TkyNative_nativeSlabRelease(null, null, handle);
    releaseVal(slab);

    var i: usize = 0;
    while (i < 256) : (i += 1) {
        const waiter = bridge.tky_jni_awaiter_new(null) orelse return error.OutOfMemory;
        var cont = bridge.tky_jni_awaiter_continuation(waiter);
        var thread: std.c.pthread_t = undefined;
        try std.testing.expectEqual(std.c.E.SUCCESS, std.c.pthread_create(&thread, null, complete, &cont));
        var out: bridge.TkyOutcome = .{};
        try std.testing.expectEqual(bridge.TkyStatus.ok, bridge.tky_jni_awaiter_wait(waiter, &out));
        try std.testing.expectEqual(@as(u32, @intFromEnum(bridge.TkyTag.int)), out.value.tag);
        try std.testing.expectEqual(@as(i64, 42), out.value.payload.i64);
        bridge.tky_jni_awaiter_free(waiter);
        try std.testing.expectEqual(std.c.E.SUCCESS, std.c.pthread_join(thread, null));
    }

    try std.testing.expect(!bridge.ensureCallbackIds(null));
    try std.testing.expect(bridge.tky_jni_attach_current_thread(null, null) == null);
    bridge.cbBoxDispose(null, null);
    bridge.cbOnOk(null, tky_str_from_cstr("ignored"));
    bridge.cbOnErr(null, 1, tky_str_from_cstr("ignored"));
    bridge.cbOnCancel(null);
    var claimed: bridge.TkyJniCbBox = .{ .completed = .init(true) };
    try std.testing.expect(bridge.cbClaim(&claimed) == null);

    const h = bridge.tky_jni_cont_handle_new(.{}) orelse return error.OutOfMemory;
    const id: bridge.jlong = @bitCast(@as(u64, @intFromPtr(h)));
    try std.testing.expectEqual(@as(?*bridge.TkyJniContHandle, h), bridge.claimContHandle(id));
    try std.testing.expectEqual(@as(?*bridge.TkyJniContHandle, null), bridge.claimContHandle(id));
    try std.testing.expectEqual(bridge.JNI_TRUE, bridge.Java_dev_tsukuyomi_bridge_TkyNative_nativeIsContinuationCancelled(null, null, id));
    bridge.tky_jni_cont_handle_free(h);

    const boxed = tky_box_new(@intFromEnum(bridge.TkyObjKind.err), 1, 0, null);
    try std.testing.expectEqual(boxed.payload.obj, bridge.wrapErrorVal(2, boxed).payload.obj);
    releaseVal(boxed);

    i = 0;
    while (i < 3) : (i += 1) {
        const box: *bridge.TkyJniCbBox = @ptrCast(@alignCast(std.c.calloc(1, @sizeOf(bridge.TkyJniCbBox)).?));
        box.completed = .init(false);
        if (i == 0) bridge.cbOnOk(box, .{});
        if (i == 1) bridge.cbOnErr(box, 42, .{});
        if (i == 2) bridge.cbOnCancel(box);
    }

    var vm: ?*bridge.JavaVM = null;
    var env_raw: ?*anyopaque = null;
    var args: bridge.JavaVMInitArgs = .{ .version = bridge.JNI_VERSION_1_8 };
    try std.testing.expectEqual(bridge.JNI_OK, JNI_CreateJavaVM(&vm, &env_raw, &args));
    const env: *bridge.JNIEnv = @ptrCast(@alignCast(env_raw.?));

    try std.testing.expect(bridge.utf8String(env, "", @as(usize, std.math.maxInt(c_int)) + 1) == null);
    try std.testing.expect(env.*.ExceptionCheck.?(env) != bridge.JNI_FALSE);
    bridge.throwException(env, "java/lang/IllegalArgumentException", "pending");
    env.*.ExceptionClear.?(env);
    try std.testing.expect(!bridge.ensureCallbackIds(env));
    try std.testing.expect(bridge.tky_jni_attach_callback(env, env.*.FindClass.?(env, "java/lang/String"), null).user_data == null);
    try std.testing.expect(env.*.ExceptionCheck.?(env) != bridge.JNI_FALSE);
    env.*.ExceptionClear.?(env);

    const raw = [_]u8{ 'A', 0, 0xF0, 0x9F, 0x98, 0x80 };
    const jstr = bridge.utf8String(env, &raw, raw.len);
    try std.testing.expect(jstr != null and env.*.GetStringLength.?(env, jstr) == 4);
    const val = bridge.stringToVal(env, jstr);
    try std.testing.expectEqual(raw.len, tky_str_len(val));
    try std.testing.expectEqualSlices(u8, &raw, tky_str_cstr(val).?[0..raw.len]);
    releaseVal(val);
    env.*.DeleteLocalRef.?(env, jstr);

    try std.testing.expectEqual(bridge.JNI_OK, vm.?.*.DestroyJavaVM.?(vm.?));
    try std.testing.expectEqual(baseline, tky_live_allocations());
}
