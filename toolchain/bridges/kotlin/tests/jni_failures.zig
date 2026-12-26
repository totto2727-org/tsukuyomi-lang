const std = @import("std");
const bridge = @import("bridge");

extern "c" fn tky_live_allocations() i64;
extern "c" fn tky_str_len(v: bridge.TkyVal) usize;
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

var g_mode: c_int = 0;

fn pending(env: *bridge.JNIEnv) callconv(.c) bridge.jboolean {
    _ = env;
    return if (g_mode == 4) bridge.JNI_FALSE else bridge.JNI_TRUE;
}
fn clear(env: *bridge.JNIEnv) callconv(.c) void {
    _ = env;
}
fn push(env: *bridge.JNIEnv, n: bridge.jint) callconv(.c) bridge.jint {
    _ = env;
    _ = n;
    return if (g_mode >= 3) 0 else -1;
}
fn typeOf(env: *bridge.JNIEnv, value: bridge.jobject) callconv(.c) bridge.jclass {
    _ = value;
    return @ptrCast(@constCast(env));
}
fn pop(env: *bridge.JNIEnv, value: bridge.jobject) callconv(.c) bridge.jobject {
    _ = env;
    return value;
}
fn makeString(env: *bridge.JNIEnv, s: [*:0]const u8) callconv(.c) bridge.jstring {
    _ = s;
    return @ptrCast(@constCast(env));
}
fn callObjA(env: *bridge.JNIEnv, obj: bridge.jobject, method: bridge.jmethodID, args: ?[*]const bridge.jvalue) callconv(.c) bridge.jobject {
    _ = obj;
    _ = method;
    _ = args;
    return @ptrCast(@constCast(env));
}
fn elements(env: *bridge.JNIEnv, bytes: bridge.jbyteArray, copy: ?*bridge.jboolean) callconv(.c) ?[*]bridge.jbyte {
    _ = env;
    _ = bytes;
    _ = copy;
    return null;
}
fn arrayLen(env: *bridge.JNIEnv, values: bridge.jarray) callconv(.c) bridge.jsize {
    _ = env;
    _ = values;
    return g_mode;
}
fn getRegion(env: *bridge.JNIEnv, a: bridge.jlongArray, start: bridge.jsize, n: bridge.jsize, dst: [*]bridge.jlong) callconv(.c) void {
    _ = env;
    _ = a;
    _ = start;
    _ = n;
    _ = dst;
}
fn findCls(env: *bridge.JNIEnv, name: [*:0]const u8) callconv(.c) bridge.jclass {
    _ = name;
    return @ptrCast(@constCast(env));
}
fn lookup(env: *bridge.JNIEnv, cls: bridge.jclass, name: [*:0]const u8, sig: [*:0]const u8) callconv(.c) bridge.jmethodID {
    _ = cls;
    _ = name;
    _ = sig;
    return if (g_mode != 0) @ptrCast(@constCast(env)) else null;
}
fn makeGlobal(env: *bridge.JNIEnv, obj: bridge.jobject) callconv(.c) bridge.jobject {
    _ = env;
    return if (g_mode == 2) obj else null;
}
fn dropRef(env: *bridge.JNIEnv, obj: bridge.jobject) callconv(.c) void {
    _ = env;
    _ = obj;
}
fn getEnvFn(vm: *bridge.JavaVM, out: *?*anyopaque, version: bridge.jint) callconv(.c) bridge.jint {
    _ = vm;
    _ = out;
    _ = version;
    return bridge.JNI_EVERSION;
}

test "kotlin JNI injected failure matrix" {
    bridge.test_hooks.fail_alloc = true;
    defer bridge.test_hooks.fail_alloc = false;
    g_mode = 0;

    const table: bridge.JNINativeInterface_ = .{
        .GetObjectClass = typeOf,
        .PopLocalFrame = pop,
        .NewStringUTF = makeString,
        .CallObjectMethodA = callObjA,
        .GetByteArrayElements = elements,
        .ExceptionCheck = pending,
        .ExceptionClear = clear,
        .PushLocalFrame = push,
        .GetArrayLength = arrayLen,
        .GetLongArrayRegion = getRegion,
        .FindClass = findCls,
        .GetMethodID = lookup,
        .NewGlobalRef = makeGlobal,
        .DeleteGlobalRef = dropRef,
        .DeleteLocalRef = dropRef,
    };
    var env: bridge.JNIEnv = &table;
    const invokes: bridge.JNIInvokeInterface_ = .{ .GetEnv = getEnvFn };
    var vm: bridge.JavaVM = &invokes;

    _ = bridge.JNI_OnLoad(&vm, null);
    try std.testing.expect(bridge.tky_jni_attach_current_thread(&vm, null) == null);
    try std.testing.expect(bridge.tky_jni_cont_handle_new(.{}) == null);
    try std.testing.expect(!bridge.ensureCallbackIds(&env));
    g_mode = 1;
    try std.testing.expect(!bridge.ensureCallbackIds(&env));
    try std.testing.expect(bridge.utf8String(&env, "", 0) == null);
    const v = bridge.stringToVal(&env, @ptrCast(@constCast(&table)));
    try std.testing.expectEqual(@as(usize, 0), tky_str_len(v));
    releaseVal(v);

    const live = tky_live_allocations();
    for ([_]c_int{ -1, 1 }) |m| {
        g_mode = m;
        try std.testing.expectEqual(@as(bridge.jlong, 0), bridge.Java_dev_tsukuyomi_bridge_TkyNative_nativeSlabFromLongArray(&env, null, @ptrCast(@constCast(&table))));
    }
    try std.testing.expectEqual(live, tky_live_allocations());
    try std.testing.expectEqual(@as(bridge.jlong, 0), bridge.Java_dev_tsukuyomi_bridge_TkyNative_nativeCancelTokenNew(&env, null));

    for ([_]c_int{ 3, 4 }) |m| {
        g_mode = m;
        const empty = bridge.stringToVal(&env, @ptrCast(@constCast(&table)));
        try std.testing.expectEqual(@as(usize, 0), tky_str_len(empty));
        releaseVal(empty);
    }

    g_mode = 2;
    try std.testing.expect(bridge.tky_jni_attach_callback(&env, @ptrCast(@constCast(&table)), null).user_data == null);
    g_mode = 1;
    try std.testing.expect(bridge.tky_jni_attach_callback(&env, @ptrCast(@constCast(&table)), null).user_data == null);
}
