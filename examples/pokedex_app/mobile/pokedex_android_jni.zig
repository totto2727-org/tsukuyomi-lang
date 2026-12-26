const std = @import("std");

pub const TKY_SHARED_LOCAL: u8 = 0;
pub const TKY_SHARED_ATOMIC: u8 = 1;

pub const TkyStatus = enum(c_uint) {
    ok = 0,
    err = 1,
    cancelled = 2,
    exit = 3,
};

pub const TkyTag = enum(u32) {
    unit = 0,
    int = 1,
    bool_ = 2,
    obj = 3,
    f64 = 4,
    f32 = 5,
    uint = 6,
};

pub const TkyObjMeta = extern struct {
    shared: u8 = 0,
    pool_class: u8 = 0,
    base_offset: u16 = 0,
    _meta_pad: u32 = 0,
    _meta_pad2: u64 = 0,
};

pub const TkyObjHeader = extern struct {
    rc: u64 = 0,
    kind: u32 = 0,
    tag: u32 = 0,
    drop_fn: ?*const fn (*TkyObjHeader) callconv(.c) void = null,
};

pub const TkyValPayload = extern union {
    i64: i64,
    u64: u64,
    f64: f64,
    f32: f32,
    b: bool,
    obj: ?*TkyObjHeader,
};

pub const TkyVal = extern struct {
    tag: u32 = @intFromEnum(TkyTag.unit),
    _pad: u32 = 0,
    payload: TkyValPayload = .{ .i64 = 0 },
};

pub const TkyOutcome = extern struct {
    value: TkyVal = .{},
};

pub const TkyFiberCtx = opaque {};
pub const TkyEnv = opaque {};

pub const jboolean = u8;
pub const jint = i32;
pub const jlong = i64;
pub const jsize = jint;
pub const jobject = ?*anyopaque;
pub const jclass = jobject;
pub const jstring = jobject;
pub const jobjectArray = jobject;
pub const jmethodID = ?*anyopaque;

pub const jvalue = extern union {
    z: jboolean,
    i: jint,
    j: jlong,
    l: jobject,
};

pub const JNIEnv = *const JNINativeInterface_;

pub const JNINativeInterface_ = extern struct {
    _pad0: [6]?*const anyopaque = @splat(null),
    FindClass: ?*const fn (*JNIEnv, [*:0]const u8) callconv(.c) jclass = null, // slot 6
    _pad7: [16]?*const anyopaque = @splat(null),
    DeleteLocalRef: ?*const fn (*JNIEnv, jobject) callconv(.c) void = null, // slot 23
    _pad24: [89]?*const anyopaque = @splat(null),
    GetStaticMethodID: ?*const fn (*JNIEnv, jclass, [*:0]const u8, [*:0]const u8) callconv(.c) jmethodID = null, // slot 113
    _pad114: [2]?*const anyopaque = @splat(null),
    CallStaticObjectMethodA: ?*const fn (*JNIEnv, jclass, jmethodID, ?[*]const jvalue) callconv(.c) jobject = null, // slot 116
    _pad117: [50]?*const anyopaque = @splat(null),
    NewStringUTF: ?*const fn (*JNIEnv, [*:0]const u8) callconv(.c) jstring = null, // slot 167
    _pad168: [1]?*const anyopaque = @splat(null),
    GetStringUTFChars: ?*const fn (*JNIEnv, jstring, ?*jboolean) callconv(.c) ?[*:0]const u8 = null, // slot 169
    ReleaseStringUTFChars: ?*const fn (*JNIEnv, jstring, [*:0]const u8) callconv(.c) void = null, // slot 170
    _pad171: [1]?*const anyopaque = @splat(null),
    NewObjectArray: ?*const fn (*JNIEnv, jsize, jclass, jobject) callconv(.c) jobjectArray = null, // slot 172
    _pad173: [1]?*const anyopaque = @splat(null),
    SetObjectArrayElement: ?*const fn (*JNIEnv, jobjectArray, jsize, jobject) callconv(.c) void = null, // slot 174
    _pad175: [60]?*const anyopaque = @splat(null),
};

comptime {
    if (@sizeOf(TkyObjMeta) != 16) @compileError("TkyObjMeta size mismatch");
    if (@sizeOf(TkyObjHeader) != 24) @compileError("TkyObjHeader size mismatch");
    if (@sizeOf(TkyVal) != 16) @compileError("TkyVal size mismatch");
    if (@sizeOf(TkyOutcome) != 16) @compileError("TkyOutcome size mismatch");
    if (@sizeOf(jvalue) != 8) @compileError("jvalue size mismatch");
    if (@sizeOf(JNINativeInterface_) != 1880) @compileError("JNINativeInterface_ size mismatch");
    if (@offsetOf(JNINativeInterface_, "FindClass") != 48) @compileError("FindClass offset");
    if (@offsetOf(JNINativeInterface_, "DeleteLocalRef") != 184) @compileError("DeleteLocalRef offset");
    if (@offsetOf(JNINativeInterface_, "GetStaticMethodID") != 904) @compileError("GetStaticMethodID offset");
    if (@offsetOf(JNINativeInterface_, "CallStaticObjectMethodA") != 928) @compileError("CallStaticObjectMethodA offset");
    if (@offsetOf(JNINativeInterface_, "NewStringUTF") != 1336) @compileError("NewStringUTF offset");
    if (@offsetOf(JNINativeInterface_, "GetStringUTFChars") != 1352) @compileError("GetStringUTFChars offset");
    if (@offsetOf(JNINativeInterface_, "ReleaseStringUTFChars") != 1360) @compileError("ReleaseStringUTFChars offset");
    if (@offsetOf(JNINativeInterface_, "NewObjectArray") != 1376) @compileError("NewObjectArray offset");
    if (@offsetOf(JNINativeInterface_, "SetObjectArrayElement") != 1392) @compileError("SetObjectArrayElement offset");
}

const FiberMainFn = *const fn (?*TkyFiberCtx, ?*const TkyEnv, *TkyOutcome) callconv(.c) TkyStatus;

extern "c" fn tky_obj_drop_slow(obj: *TkyObjHeader) void;
extern "c" fn tky_str_from_cstr(s: [*:0]const u8) TkyVal;
extern "c" fn tky_str_cstr(v: TkyVal) ?[*:0]const u8;
extern "c" fn tky_box_len(v: TkyVal) u32;
extern "c" fn tky_box_get(v: TkyVal, idx: u32) TkyVal;
extern "c" fn tky_runtime_run(entry: FiberMainFn) c_int;
extern "c" fn tky_export_buildAndroidSnapshot(ctx: ?*TkyFiberCtx, env: ?*const TkyEnv, mode: TkyVal, out: *TkyOutcome) TkyStatus;

inline fn tkyUnit() TkyVal {
    return .{ .tag = @intFromEnum(TkyTag.unit), .payload = .{ .i64 = 0 } };
}

inline fn tkyObjMeta(obj: *const TkyObjHeader) *TkyObjMeta {
    const base: [*]TkyObjMeta = @ptrFromInt(@intFromPtr(obj));
    return &(base - 1)[0];
}

inline fn tkyRelease(v: TkyVal) void {
    if (v.tag != @intFromEnum(TkyTag.obj)) return;
    const o = v.payload.obj orelse return;
    const sh = tkyObjMeta(o).shared;
    if (sh == TKY_SHARED_LOCAL) {
        o.rc -%= 1;
        if (o.rc == 0) tky_obj_drop_slow(o);
    } else if (sh == TKY_SHARED_ATOMIC) {
        if (@atomicRmw(u64, &o.rc, .Sub, 1, .acq_rel) == 1) {
            tky_obj_drop_slow(o);
        }
    }
}

pub fn pickMode(raw: ?[*:0]const u8) [*:0]const u8 {
    if (raw) |p| {
        if (p[0] != 0) return p;
    }
    return "live";
}

var g_android_mode: [*:0]const u8 = "live";
var g_android_ok: bool = false;
var g_android_json: TkyVal = .{};
var g_android_slab: TkyVal = .{};

fn androidFiberMain(ctx: ?*TkyFiberCtx, env: ?*const TkyEnv, out: *TkyOutcome) callconv(.c) TkyStatus {
    const mode_val = tky_str_from_cstr(g_android_mode);
    var tup_out: TkyOutcome = .{ .value = tkyUnit() };
    const st = tky_export_buildAndroidSnapshot(ctx, env, mode_val, &tup_out);
    tkyRelease(mode_val);

    if (st != .ok or tup_out.value.tag != @intFromEnum(TkyTag.obj) or tky_box_len(tup_out.value) < 2) {
        tkyRelease(tup_out.value);
        out.value = tkyUnit();
        g_android_ok = false;
        return if (st != .ok) st else .err;
    }

    g_android_json = tky_box_get(tup_out.value, 0);
    g_android_slab = tky_box_get(tup_out.value, 1);
    tkyRelease(tup_out.value);
    g_android_ok = true;
    out.value = tkyUnit();
    return .ok;
}

fn Java_dev_tsukuyomi_pokedex_PokedexAndroidNative_nativeRunPokedex(
    env: ?*JNIEnv,
    cls: jclass,
    mode_str: jstring,
) callconv(.c) jobjectArray {
    _ = cls;
    const e = env orelse return null;
    const mode_utf: ?[*:0]const u8 = if (mode_str != null) e.*.GetStringUTFChars.?(e, mode_str, null) else null;
    g_android_mode = pickMode(mode_utf);
    g_android_ok = false;
    g_android_json = tkyUnit();
    g_android_slab = tkyUnit();

    const rc = tky_runtime_run(androidFiberMain);

    if (mode_str != null) {
        if (mode_utf) |u| e.*.ReleaseStringUTFChars.?(e, mode_str, u);
    }
    g_android_mode = "live";

    if (rc != 0 or !g_android_ok or
        g_android_json.tag != @intFromEnum(TkyTag.obj) or
        g_android_slab.tag != @intFromEnum(TkyTag.obj))
    {
        tkyRelease(g_android_json);
        tkyRelease(g_android_slab);
        g_android_json = tkyUnit();
        g_android_slab = tkyUnit();
        return null;
    }

    const obj_cls = e.*.FindClass.?(e, "java/lang/Object");
    const long_cls = e.*.FindClass.?(e, "java/lang/Long");
    if (obj_cls == null or long_cls == null) {
        if (obj_cls != null) e.*.DeleteLocalRef.?(e, obj_cls);
        if (long_cls != null) e.*.DeleteLocalRef.?(e, long_cls);
        tkyRelease(g_android_json);
        tkyRelease(g_android_slab);
        return null;
    }

    const long_value_of = e.*.GetStaticMethodID.?(e, long_cls, "valueOf", "(J)Ljava/lang/Long;");
    const result = e.*.NewObjectArray.?(e, 2, obj_cls, null);
    const json_cstr = tky_str_cstr(g_android_json) orelse "{}";
    const json_jstr = e.*.NewStringUTF.?(e, json_cstr);
    tkyRelease(g_android_json);
    g_android_json = tkyUnit();

    const slab_handle: jlong = @bitCast(@as(u64, @intFromPtr(g_android_slab.payload.obj)));
    g_android_slab = tkyUnit();
    const box_args = [_]jvalue{.{ .j = slab_handle }};
    const slab_box = e.*.CallStaticObjectMethodA.?(e, long_cls, long_value_of, &box_args);

    e.*.SetObjectArrayElement.?(e, result, 0, json_jstr);
    e.*.SetObjectArrayElement.?(e, result, 1, slab_box);

    e.*.DeleteLocalRef.?(e, json_jstr);
    e.*.DeleteLocalRef.?(e, slab_box);
    e.*.DeleteLocalRef.?(e, obj_cls);
    e.*.DeleteLocalRef.?(e, long_cls);
    return result;
}

comptime {
    if (!@import("builtin").is_test) {
        @export(&Java_dev_tsukuyomi_pokedex_PokedexAndroidNative_nativeRunPokedex, .{
            .name = "Java_dev_tsukuyomi_pokedex_PokedexAndroidNative_nativeRunPokedex",
        });
    }
}

test "pokedex_android_jni ABI layout and mode helper" {
    try std.testing.expectEqual(@as(usize, 1880), @sizeOf(JNINativeInterface_));
    try std.testing.expectEqualStrings("live", std.mem.span(pickMode(null)));
    try std.testing.expectEqualStrings("live", std.mem.span(pickMode("")));
    try std.testing.expectEqualStrings("offline", std.mem.span(pickMode("offline")));
}
