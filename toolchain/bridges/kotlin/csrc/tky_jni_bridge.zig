const std = @import("std");
const builtin = @import("builtin");

fn tkyBridgeAbortPanic(msg: []const u8, _: ?usize) noreturn {
    @branchHint(.cold);
    const prefix = "tky bridge panic: ";
    _ = std.c.write(2, prefix.ptr, prefix.len);
    _ = std.c.write(2, msg.ptr, msg.len);
    _ = std.c.write(2, "\n", 1);
    std.c.abort();
}
pub const panic = std.debug.FullPanic(tkyBridgeAbortPanic);

pub const TKY_BUILTIN_KOTLIN_BRIDGE_ERROR_TAG: u32 = 900006;

pub const TKY_IBSL_HEADER_BYTES: usize = 64;
pub const TKY_IBSL_MAX_LEN: u64 = (std.math.maxInt(i64) - TKY_IBSL_HEADER_BYTES) / 8;

pub const TKY_SHARED_LOCAL: u8 = 0;
pub const TKY_SHARED_ATOMIC: u8 = 1;
pub const TKY_SHARED_IMMORTAL: u8 = 2;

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

pub const TkyObjKind = enum(u32) {
    string = 1,
    record = 2,
    adt = 3,
    tuple = 4,
    list = 5,
    closure = 6,
    slab = 7,
    err = 8,
    fiber = 9,
    layer = 10,
    ref = 11,
    deferred = 15,
    queue = 16,
    semaphore = 17,
    schedule = 18,
    array = 19,
    imap = 20,
    set = 21,
    mut_array = 22,
    mut_map = 23,
    mut_set = 24,
    mut_buf = 25,
    simd = 26,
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

pub const TkySlab = extern struct {
    hdr: TkyObjHeader align(64) = .{},
    magic: [4]u8 = @splat(0),
    version: u32 = 0,
    len: u64 = 0,
    elem_size: u64 = 0,
    _pad: [16]u8 = @splat(0),

    pub inline fn dataPtr(self: *TkySlab) [*]i64 {
        const base: [*]u8 = @ptrCast(self);
        return @ptrCast(@alignCast(base + TKY_IBSL_HEADER_BYTES));
    }
};

pub const TkyOutcome = extern struct {
    value: TkyVal = .{},
};

pub const TkyFiberCtx = extern struct {
    reductions: i32 = 0,
    cancelled: u32 = 0,
    worker_id: i32 = 0,
    cancel_mask_depth: u32 = 0,
    fiber: ?*anyopaque = null,
    fuel: i32 = 0,
    _fuel_pad: i32 = 0,
};

// ---- JNI ABI types (OpenJDK 21 / Android NDK compatible on LP64) ----

pub const jboolean = u8;
pub const jbyte = i8;
pub const jchar = u16;
pub const jshort = i16;
pub const jint = i32;
pub const jlong = i64;
pub const jfloat = f32;
pub const jdouble = f64;
pub const jsize = jint;

pub const jobject = ?*anyopaque;
pub const jclass = jobject;
pub const jthrowable = jobject;
pub const jstring = jobject;
pub const jarray = jobject;
pub const jbyteArray = jobject;
pub const jlongArray = jobject;
pub const jobjectArray = jobject;
pub const jfieldID = ?*anyopaque;
pub const jmethodID = ?*anyopaque;

pub const JNI_FALSE: jboolean = 0;
pub const JNI_TRUE: jboolean = 1;
pub const JNI_OK: jint = 0;
pub const JNI_EDETACHED: jint = -2;
pub const JNI_EVERSION: jint = -3;
pub const JNI_ABORT: jint = 2;
pub const JNI_VERSION_1_6: jint = 0x0001_0006;
pub const JNI_VERSION_1_8: jint = 0x0001_0008;

pub const jvalue = extern union {
    z: jboolean,
    b: jbyte,
    c: jchar,
    s: jshort,
    i: jint,
    j: jlong,
    f: jfloat,
    d: jdouble,
    l: jobject,
};

pub const JNIEnv = *const JNINativeInterface_;
pub const JavaVM = *const JNIInvokeInterface_;

pub const JNINativeInterface_ = extern struct {
    _pad0: [6]?*const anyopaque = @splat(null), // slots 0..5
    FindClass: ?*const fn (*JNIEnv, [*:0]const u8) callconv(.c) jclass = null, // slot 6
    _pad7: [7]?*const anyopaque = @splat(null), // slots 7..13
    ThrowNew: ?*const fn (*JNIEnv, jclass, [*:0]const u8) callconv(.c) jint = null, // slot 14
    _pad15: [1]?*const anyopaque = @splat(null), // slot 15
    ExceptionDescribe: ?*const fn (*JNIEnv) callconv(.c) void = null, // slot 16
    ExceptionClear: ?*const fn (*JNIEnv) callconv(.c) void = null, // slot 17
    _pad18: [1]?*const anyopaque = @splat(null), // slot 18
    PushLocalFrame: ?*const fn (*JNIEnv, jint) callconv(.c) jint = null, // slot 19
    PopLocalFrame: ?*const fn (*JNIEnv, jobject) callconv(.c) jobject = null, // slot 20
    NewGlobalRef: ?*const fn (*JNIEnv, jobject) callconv(.c) jobject = null, // slot 21
    DeleteGlobalRef: ?*const fn (*JNIEnv, jobject) callconv(.c) void = null, // slot 22
    DeleteLocalRef: ?*const fn (*JNIEnv, jobject) callconv(.c) void = null, // slot 23
    _pad24: [6]?*const anyopaque = @splat(null), // slots 24..29
    NewObjectA: ?*const fn (*JNIEnv, jclass, jmethodID, ?[*]const jvalue) callconv(.c) jobject = null, // slot 30
    GetObjectClass: ?*const fn (*JNIEnv, jobject) callconv(.c) jclass = null, // slot 31
    _pad32: [1]?*const anyopaque = @splat(null), // slot 32
    GetMethodID: ?*const fn (*JNIEnv, jclass, [*:0]const u8, [*:0]const u8) callconv(.c) jmethodID = null, // slot 33
    _pad34: [2]?*const anyopaque = @splat(null), // slots 34..35
    CallObjectMethodA: ?*const fn (*JNIEnv, jobject, jmethodID, ?[*]const jvalue) callconv(.c) jobject = null, // slot 36
    _pad37: [26]?*const anyopaque = @splat(null), // slots 37..62
    CallVoidMethodA: ?*const fn (*JNIEnv, jobject, jmethodID, ?[*]const jvalue) callconv(.c) void = null, // slot 63
    _pad64: [30]?*const anyopaque = @splat(null), // slots 64..93
    GetFieldID: ?*const fn (*JNIEnv, jclass, [*:0]const u8, [*:0]const u8) callconv(.c) jfieldID = null, // slot 94
    _pad95: [5]?*const anyopaque = @splat(null), // slots 95..99
    GetIntField: ?*const fn (*JNIEnv, jobject, jfieldID) callconv(.c) jint = null, // slot 100
    GetLongField: ?*const fn (*JNIEnv, jobject, jfieldID) callconv(.c) jlong = null, // slot 101
    _pad102: [3]?*const anyopaque = @splat(null), // slots 102..104
    SetBooleanField: ?*const fn (*JNIEnv, jobject, jfieldID, jboolean) callconv(.c) void = null, // slot 105
    _pad106: [7]?*const anyopaque = @splat(null), // slots 106..112
    GetStaticMethodID: ?*const fn (*JNIEnv, jclass, [*:0]const u8, [*:0]const u8) callconv(.c) jmethodID = null, // slot 113
    _pad114: [2]?*const anyopaque = @splat(null), // slots 114..115
    CallStaticObjectMethodA: ?*const fn (*JNIEnv, jclass, jmethodID, ?[*]const jvalue) callconv(.c) jobject = null, // slot 116
    _pad117: [47]?*const anyopaque = @splat(null), // slots 117..163
    GetStringLength: ?*const fn (*JNIEnv, jstring) callconv(.c) jsize = null, // slot 164
    _pad165: [2]?*const anyopaque = @splat(null), // slots 165..166
    NewStringUTF: ?*const fn (*JNIEnv, [*:0]const u8) callconv(.c) jstring = null, // slot 167
    _pad168: [1]?*const anyopaque = @splat(null), // slot 168
    GetStringUTFChars: ?*const fn (*JNIEnv, jstring, ?*jboolean) callconv(.c) ?[*:0]const u8 = null, // slot 169
    ReleaseStringUTFChars: ?*const fn (*JNIEnv, jstring, [*:0]const u8) callconv(.c) void = null, // slot 170
    GetArrayLength: ?*const fn (*JNIEnv, jarray) callconv(.c) jsize = null, // slot 171
    NewObjectArray: ?*const fn (*JNIEnv, jsize, jclass, jobject) callconv(.c) jobjectArray = null, // slot 172
    _pad173: [1]?*const anyopaque = @splat(null), // slot 173
    SetObjectArrayElement: ?*const fn (*JNIEnv, jobjectArray, jsize, jobject) callconv(.c) void = null, // slot 174
    _pad175: [1]?*const anyopaque = @splat(null), // slot 175
    NewByteArray: ?*const fn (*JNIEnv, jsize) callconv(.c) jbyteArray = null, // slot 176
    _pad177: [7]?*const anyopaque = @splat(null), // slots 177..183
    GetByteArrayElements: ?*const fn (*JNIEnv, jbyteArray, ?*jboolean) callconv(.c) ?[*]jbyte = null, // slot 184
    _pad185: [7]?*const anyopaque = @splat(null), // slots 185..191
    ReleaseByteArrayElements: ?*const fn (*JNIEnv, jbyteArray, [*]jbyte, jint) callconv(.c) void = null, // slot 192
    _pad193: [11]?*const anyopaque = @splat(null), // slots 193..203
    GetLongArrayRegion: ?*const fn (*JNIEnv, jlongArray, jsize, jsize, [*]jlong) callconv(.c) void = null, // slot 204
    _pad205: [3]?*const anyopaque = @splat(null), // slots 205..207
    SetByteArrayRegion: ?*const fn (*JNIEnv, jbyteArray, jsize, jsize, [*]const jbyte) callconv(.c) void = null, // slot 208
    _pad209: [10]?*const anyopaque = @splat(null), // slots 209..218
    GetJavaVM: ?*const fn (*JNIEnv, *?*JavaVM) callconv(.c) jint = null, // slot 219
    _pad220: [8]?*const anyopaque = @splat(null), // slots 220..227
    ExceptionCheck: ?*const fn (*JNIEnv) callconv(.c) jboolean = null, // slot 228
    NewDirectByteBuffer: ?*const fn (*JNIEnv, ?*anyopaque, jlong) callconv(.c) jobject = null, // slot 229
    _pad230: [5]?*const anyopaque = @splat(null), // slots 230..234
};

pub const JNIInvokeInterface_ = extern struct {
    reserved0: ?*anyopaque = null,
    reserved1: ?*anyopaque = null,
    reserved2: ?*anyopaque = null,
    DestroyJavaVM: ?*const fn (*JavaVM) callconv(.c) jint = null,
    AttachCurrentThread: ?*const fn (*JavaVM, *?*anyopaque, ?*anyopaque) callconv(.c) jint = null,
    DetachCurrentThread: ?*const fn (*JavaVM) callconv(.c) jint = null,
    GetEnv: ?*const fn (*JavaVM, *?*anyopaque, jint) callconv(.c) jint = null,
    AttachCurrentThreadAsDaemon: ?*const fn (*JavaVM, *?*anyopaque, ?*anyopaque) callconv(.c) jint = null,
};

pub const JavaVMOption = extern struct {
    optionString: ?[*:0]const u8 = null,
    extraInfo: ?*anyopaque = null,
};

pub const JavaVMInitArgs = extern struct {
    version: jint = JNI_VERSION_1_8,
    nOptions: jint = 0,
    options: ?[*]JavaVMOption = null,
    ignoreUnrecognized: jboolean = JNI_FALSE,
};

// ---- Bridge public/internal structs ----

pub const TkyJniOnOkFn = *const fn (?*anyopaque, TkyVal) callconv(.c) void;
pub const TkyJniOnErrFn = *const fn (?*anyopaque, u32, TkyVal) callconv(.c) void;
pub const TkyJniOnCancelFn = *const fn (?*anyopaque) callconv(.c) void;

pub const TkyJniContinuation = extern struct {
    user_data: ?*anyopaque = null,
    on_ok: ?TkyJniOnOkFn = null,
    on_err: ?TkyJniOnErrFn = null,
    on_cancel: ?TkyJniOnCancelFn = null,
    cancel_token: ?*TkyForeignCancelToken = null,
};

pub const TkyForeignCancelToken = extern struct {
    refs: std.atomic.Value(c_uint) = .init(0),
    cancelled: std.atomic.Value(bool) = .init(false),
    mu: std.c.pthread_mutex_t = std.c.PTHREAD_MUTEX_INITIALIZER,
    fiber_ctx: ?*TkyFiberCtx = null,
};

pub const TkyForeignAwaiter = extern struct {
    fiber_ctx: ?*TkyFiberCtx = null,
    use_deferred: bool = false,
    deferred: TkyVal = .{},
    cancel_token: ?*TkyForeignCancelToken = null,
    refs: std.atomic.Value(c_uint) = .init(0),
    callback_pending: std.atomic.Value(bool) = .init(false),
    mu: std.c.pthread_mutex_t = std.c.PTHREAD_MUTEX_INITIALIZER,
    cv: std.c.pthread_cond_t = std.c.PTHREAD_COND_INITIALIZER,
    has_result: bool = false,
    consumed: bool = false,
    status: TkyStatus = .cancelled,
    error_tag: u32 = 0,
    result_val: TkyVal = .{},
};

pub const TkyJniContHandle = extern struct {
    cont: TkyJniContinuation = .{},
    completed: std.atomic.Value(bool) = .init(false),
};

pub const TkyJniCbBox = extern struct {
    vm: ?*JavaVM = null,
    callback_global: jobject = null,
    cancel_token: ?*TkyForeignCancelToken = null,
    completed: std.atomic.Value(bool) = .init(false),
};

comptime {
    if (@sizeOf(TkyObjMeta) != 16) @compileError("TkyObjMeta size mismatch");
    if (@sizeOf(TkyObjHeader) != 24) @compileError("TkyObjHeader size mismatch");
    if (@offsetOf(TkyObjHeader, "kind") != 8) @compileError("TkyObjHeader.kind offset mismatch");
    if (@offsetOf(TkyObjHeader, "tag") != 12) @compileError("TkyObjHeader.tag offset mismatch");
    if (@offsetOf(TkyObjHeader, "drop_fn") != 16) @compileError("TkyObjHeader.drop_fn offset mismatch");
    if (@sizeOf(TkyVal) != 16) @compileError("TkyVal size mismatch");
    if (@sizeOf(TkySlab) != 64) @compileError("TkySlab size mismatch");
    if (@alignOf(TkySlab) != 64) @compileError("TkySlab align mismatch");
    if (@offsetOf(TkySlab, "len") != 32) @compileError("TkySlab.len offset mismatch");
    if (@sizeOf(TkyOutcome) != 16) @compileError("TkyOutcome size mismatch");
    if (@sizeOf(TkyFiberCtx) != 32) @compileError("TkyFiberCtx size mismatch");
    if (@offsetOf(TkyFiberCtx, "cancelled") != 4) @compileError("TkyFiberCtx.cancelled offset mismatch");
    if (@offsetOf(TkyFiberCtx, "cancel_mask_depth") != 12) @compileError("TkyFiberCtx.cancel_mask_depth offset mismatch");
    if (@offsetOf(TkyFiberCtx, "fiber") != 16) @compileError("TkyFiberCtx.fiber offset mismatch");
    if (@sizeOf(TkyJniContinuation) != 40) @compileError("TkyJniContinuation size mismatch");
    if (@sizeOf(jvalue) != 8) @compileError("jvalue size mismatch");
    if (@sizeOf(JavaVMOption) != 16) @compileError("JavaVMOption size mismatch");
    if (@sizeOf(JavaVMInitArgs) != 24) @compileError("JavaVMInitArgs size mismatch");

    if (@sizeOf(JNINativeInterface_) != 1880) @compileError("JNINativeInterface_ size mismatch");
    if (@offsetOf(JNINativeInterface_, "FindClass") != 48) @compileError("FindClass offset");
    if (@offsetOf(JNINativeInterface_, "ThrowNew") != 112) @compileError("ThrowNew offset");
    if (@offsetOf(JNINativeInterface_, "ExceptionDescribe") != 128) @compileError("ExceptionDescribe offset");
    if (@offsetOf(JNINativeInterface_, "ExceptionClear") != 136) @compileError("ExceptionClear offset");
    if (@offsetOf(JNINativeInterface_, "PushLocalFrame") != 152) @compileError("PushLocalFrame offset");
    if (@offsetOf(JNINativeInterface_, "PopLocalFrame") != 160) @compileError("PopLocalFrame offset");
    if (@offsetOf(JNINativeInterface_, "NewGlobalRef") != 168) @compileError("NewGlobalRef offset");
    if (@offsetOf(JNINativeInterface_, "DeleteGlobalRef") != 176) @compileError("DeleteGlobalRef offset");
    if (@offsetOf(JNINativeInterface_, "DeleteLocalRef") != 184) @compileError("DeleteLocalRef offset");
    if (@offsetOf(JNINativeInterface_, "NewObjectA") != 240) @compileError("NewObjectA offset");
    if (@offsetOf(JNINativeInterface_, "GetObjectClass") != 248) @compileError("GetObjectClass offset");
    if (@offsetOf(JNINativeInterface_, "GetMethodID") != 264) @compileError("GetMethodID offset");
    if (@offsetOf(JNINativeInterface_, "CallObjectMethodA") != 288) @compileError("CallObjectMethodA offset");
    if (@offsetOf(JNINativeInterface_, "CallVoidMethodA") != 504) @compileError("CallVoidMethodA offset");
    if (@offsetOf(JNINativeInterface_, "GetFieldID") != 752) @compileError("GetFieldID offset");
    if (@offsetOf(JNINativeInterface_, "GetIntField") != 800) @compileError("GetIntField offset");
    if (@offsetOf(JNINativeInterface_, "GetLongField") != 808) @compileError("GetLongField offset");
    if (@offsetOf(JNINativeInterface_, "SetBooleanField") != 840) @compileError("SetBooleanField offset");
    if (@offsetOf(JNINativeInterface_, "GetStaticMethodID") != 904) @compileError("GetStaticMethodID offset");
    if (@offsetOf(JNINativeInterface_, "CallStaticObjectMethodA") != 928) @compileError("CallStaticObjectMethodA offset");
    if (@offsetOf(JNINativeInterface_, "GetStringLength") != 1312) @compileError("GetStringLength offset");
    if (@offsetOf(JNINativeInterface_, "NewStringUTF") != 1336) @compileError("NewStringUTF offset");
    if (@offsetOf(JNINativeInterface_, "GetStringUTFChars") != 1352) @compileError("GetStringUTFChars offset");
    if (@offsetOf(JNINativeInterface_, "ReleaseStringUTFChars") != 1360) @compileError("ReleaseStringUTFChars offset");
    if (@offsetOf(JNINativeInterface_, "GetArrayLength") != 1368) @compileError("GetArrayLength offset");
    if (@offsetOf(JNINativeInterface_, "NewObjectArray") != 1376) @compileError("NewObjectArray offset");
    if (@offsetOf(JNINativeInterface_, "SetObjectArrayElement") != 1392) @compileError("SetObjectArrayElement offset");
    if (@offsetOf(JNINativeInterface_, "NewByteArray") != 1408) @compileError("NewByteArray offset");
    if (@offsetOf(JNINativeInterface_, "GetByteArrayElements") != 1472) @compileError("GetByteArrayElements offset");
    if (@offsetOf(JNINativeInterface_, "ReleaseByteArrayElements") != 1536) @compileError("ReleaseByteArrayElements offset");
    if (@offsetOf(JNINativeInterface_, "GetLongArrayRegion") != 1632) @compileError("GetLongArrayRegion offset");
    if (@offsetOf(JNINativeInterface_, "SetByteArrayRegion") != 1664) @compileError("SetByteArrayRegion offset");
    if (@offsetOf(JNINativeInterface_, "GetJavaVM") != 1752) @compileError("GetJavaVM offset");
    if (@offsetOf(JNINativeInterface_, "ExceptionCheck") != 1824) @compileError("ExceptionCheck offset");
    if (@offsetOf(JNINativeInterface_, "NewDirectByteBuffer") != 1832) @compileError("NewDirectByteBuffer offset");

    if (@sizeOf(JNIInvokeInterface_) != 64) @compileError("JNIInvokeInterface_ size mismatch");
    if (@offsetOf(JNIInvokeInterface_, "DestroyJavaVM") != 24) @compileError("DestroyJavaVM offset");
    if (@offsetOf(JNIInvokeInterface_, "AttachCurrentThread") != 32) @compileError("AttachCurrentThread offset");
    if (@offsetOf(JNIInvokeInterface_, "DetachCurrentThread") != 40) @compileError("DetachCurrentThread offset");
    if (@offsetOf(JNIInvokeInterface_, "GetEnv") != 48) @compileError("GetEnv offset");
}

// External symbols from libtky_rt.a
extern "c" fn tky_obj_drop_slow(obj: *TkyObjHeader) void;
extern "c" fn tky_live_allocations() i64;
extern "c" fn tky_str_new(data: [*]const u8, len: usize) TkyVal;
extern "c" fn tky_str_from_cstr(s: [*:0]const u8) TkyVal;
extern "c" fn tky_str_cstr(v: TkyVal) ?[*:0]const u8;
extern "c" fn tky_str_len(v: TkyVal) usize;
extern "c" fn tky_box_new(kind: u32, tag: u32, nfields: u32, fields: ?[*]const TkyVal) TkyVal;
extern "c" fn tky_box_len(v: TkyVal) u32;
extern "c" fn tky_box_get(v: TkyVal, idx: u32) TkyVal;
extern "c" fn tky_slab_from_i64_slice(data: ?[*]const i64, len: u64) TkyVal;
extern "c" fn tky_deferred_make() TkyVal;
extern "c" fn tky_deferred_succeed(deferred: TkyVal, val: TkyVal) bool;
extern "c" fn tky_deferred_await(ctx: ?*TkyFiberCtx, deferred: TkyVal, out: *TkyOutcome) TkyStatus;
extern "c" fn tky_promote_shared_val(v: TkyVal) void;

extern "c" fn pthread_mutex_init(mu: *std.c.pthread_mutex_t, attr: ?*const anyopaque) c_int;
extern "c" fn pthread_cond_init(cv: *std.c.pthread_cond_t, attr: ?*const anyopaque) c_int;

pub const test_hooks = if (builtin.is_test) struct {
    pub var fail_alloc: bool = false;
} else struct {};

inline fn cMalloc(size: usize) ?*anyopaque {
    if (comptime builtin.is_test) {
        if (test_hooks.fail_alloc) return null;
    }
    return std.c.malloc(size);
}

inline fn cCalloc(n: usize, size: usize) ?*anyopaque {
    if (comptime builtin.is_test) {
        if (test_hooks.fail_alloc) return null;
    }
    return std.c.calloc(n, size);
}

inline fn tkyUnit() TkyVal {
    return .{ .tag = @intFromEnum(TkyTag.unit), .payload = .{ .i64 = 0 } };
}

inline fn tkyInt(x: i64) TkyVal {
    return .{ .tag = @intFromEnum(TkyTag.int), .payload = .{ .i64 = x } };
}

inline fn tkyObj(obj: ?*TkyObjHeader) TkyVal {
    return .{ .tag = @intFromEnum(TkyTag.obj), .payload = .{ .obj = obj } };
}

inline fn tkyObjMeta(obj: *const TkyObjHeader) *TkyObjMeta {
    const base: [*]TkyObjMeta = @ptrFromInt(@intFromPtr(obj));
    return &(base - 1)[0];
}

inline fn tkyRetainObj(obj: ?*TkyObjHeader) ?*TkyObjHeader {
    const o = obj orelse return null;
    const sh = tkyObjMeta(o).shared;
    if (sh == TKY_SHARED_LOCAL) {
        o.rc +%= 1;
    } else if (sh == TKY_SHARED_ATOMIC) {
        _ = @atomicRmw(u64, &o.rc, .Add, 1, .monotonic);
    }
    return o;
}

inline fn tkyReleaseObj(obj: ?*TkyObjHeader) void {
    const o = obj orelse return;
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

inline fn tkyRetain(v: TkyVal) TkyVal {
    if (v.tag == @intFromEnum(TkyTag.obj)) {
        _ = tkyRetainObj(v.payload.obj);
    }
    return v;
}

inline fn tkyRelease(v: TkyVal) void {
    if (v.tag == @intFromEnum(TkyTag.obj)) {
        tkyReleaseObj(v.payload.obj);
    }
}

pub fn ibslFieldsValid(magic: *const [4]u8, version: u32, count: u64, width: u64) bool {
    const max_usize_elems = (std.math.maxInt(usize) - TKY_IBSL_HEADER_BYTES) / 8;
    return std.mem.eql(u8, magic, "IBSL") and
        version == 1 and
        width == 8 and
        count <= TKY_IBSL_MAX_LEN and
        count <= max_usize_elems;
}

fn foreignSlab(ptr: ?*anyopaque) ?*TkySlab {
    const p = ptr orelse return null;
    if (@intFromPtr(p) % 64 != 0) return null;
    const s: *TkySlab = @ptrCast(@alignCast(p));
    if (s.hdr.kind != @intFromEnum(TkyObjKind.slab)) return null;
    if (@atomicLoad(u64, &s.hdr.rc, .acquire) == 0) return null;
    if (@intFromPtr(s.dataPtr()) % 64 != 0) return null;
    if (!ibslFieldsValid(&s.magic, s.version, s.len, s.elem_size)) return null;
    return s;
}

// ---- Global JavaVM and Cached Callback Method IDs ----

var g_java_vm_addr: std.atomic.Value(usize) = .init(0);
var g_cb_cache_mu: std.c.pthread_mutex_t = std.c.PTHREAD_MUTEX_INITIALIZER;
var g_cb_cache_ready: bool = false;
var g_cb_class: jclass = null;
var g_cb_on_ok_int: jmethodID = null;
var g_cb_on_ok_string: jmethodID = null;
var g_cb_on_ok_slab: jmethodID = null;
var g_cb_on_error: jmethodID = null;
var g_cb_on_cancel: jmethodID = null;

pub fn throwException(env: ?*JNIEnv, class_name: [*:0]const u8, message: [*:0]const u8) void {
    const e = env orelse return;
    if (e.*.ExceptionCheck.?(e) != JNI_FALSE) return;
    const ex_cls = e.*.FindClass.?(e, class_name);
    if (ex_cls != null) {
        _ = e.*.ThrowNew.?(e, ex_cls, message);
        e.*.DeleteLocalRef.?(e, ex_cls);
    }
}

fn cacheVm(env: ?*JNIEnv) void {
    const e = env orelse return;
    if (g_java_vm_addr.load(.acquire) != 0) return;
    var vm: ?*JavaVM = null;
    if (e.*.GetJavaVM.?(e, &vm) == JNI_OK) {
        if (vm) |v| {
            g_java_vm_addr.store(@intFromPtr(v), .release);
        }
    }
}

pub fn ensureCallbackIds(env: ?*JNIEnv) bool {
    const e = env orelse return false;
    _ = std.c.pthread_mutex_lock(&g_cb_cache_mu);
    defer _ = std.c.pthread_mutex_unlock(&g_cb_cache_mu);
    if (g_cb_cache_ready) return true;

    const local_cls = e.*.FindClass.?(e, "dev/tsukuyomi/bridge/TkyJniCallback");
    if (local_cls == null) {
        e.*.ExceptionClear.?(e);
        return false;
    }

    const on_ok_int = e.*.GetMethodID.?(e, local_cls, "onOkInt", "(J)V");
    const on_ok_string = e.*.GetMethodID.?(e, local_cls, "onOkString", "(Ljava/lang/String;)V");
    const on_ok_slab = e.*.GetMethodID.?(e, local_cls, "onOkSlab", "(J)V");
    const on_error = e.*.GetMethodID.?(e, local_cls, "onError", "(ILjava/lang/String;)V");
    const on_cancel = e.*.GetMethodID.?(e, local_cls, "onCancel", "()V");

    if (on_ok_int == null or on_ok_string == null or on_ok_slab == null or
        on_error == null or on_cancel == null)
    {
        e.*.ExceptionClear.?(e);
        e.*.DeleteLocalRef.?(e, local_cls);
        return false;
    }

    const global_cls = e.*.NewGlobalRef.?(e, local_cls);
    e.*.DeleteLocalRef.?(e, local_cls);
    if (global_cls == null) {
        e.*.ExceptionClear.?(e);
        return false;
    }

    g_cb_class = global_cls;
    g_cb_on_ok_int = on_ok_int;
    g_cb_on_ok_string = on_ok_string;
    g_cb_on_ok_slab = on_ok_slab;
    g_cb_on_error = on_error;
    g_cb_on_cancel = on_cancel;
    g_cb_cache_ready = true;
    return true;
}

pub export fn tky_jni_get_java_vm() callconv(.c) ?*JavaVM {
    const addr = g_java_vm_addr.load(.acquire);
    return if (addr == 0) null else @ptrFromInt(addr);
}

pub export fn tky_jni_attach_current_thread(vm: ?*JavaVM, did_attach: ?*bool) callconv(.c) ?*JNIEnv {
    if (did_attach) |da| da.* = false;
    const v = vm orelse return null;
    var env_raw: ?*anyopaque = null;
    const status = v.*.GetEnv.?(v, &env_raw, JNI_VERSION_1_6);
    if (status == JNI_OK and env_raw != null) {
        return @ptrCast(@alignCast(env_raw));
    }
    if (status == JNI_EDETACHED) {
        const rc = v.*.AttachCurrentThread.?(v, &env_raw, null);
        if (rc == JNI_OK and env_raw != null) {
            if (did_attach) |da| da.* = true;
            return @ptrCast(@alignCast(env_raw));
        }
    }
    return null;
}

pub export fn tky_jni_detach_current_thread(vm: ?*JavaVM, did_attach: bool) callconv(.c) void {
    if (did_attach) {
        if (vm) |v| {
            _ = v.*.DetachCurrentThread.?(v);
        }
    }
}

pub export fn JNI_OnLoad(vm: ?*JavaVM, reserved: ?*anyopaque) callconv(.c) jint {
    _ = reserved;
    g_java_vm_addr.store(if (vm) |v| @intFromPtr(v) else 0, .release);
    if (vm) |v| {
        var env_raw: ?*anyopaque = null;
        if (v.*.GetEnv.?(v, &env_raw, JNI_VERSION_1_6) == JNI_OK and env_raw != null) {
            const env: *JNIEnv = @ptrCast(@alignCast(env_raw));
            _ = ensureCallbackIds(env);
        }
    }
    return JNI_VERSION_1_6;
}

// ---- IBSL v1 Slab Validation ----

pub export fn tky_jni_validate_slab_handle(handle: jlong) callconv(.c) ?*TkySlab {
    const addr: usize = @intCast(@as(u64, @bitCast(handle)));
    return if (addr == 0) null else foreignSlab(@ptrFromInt(addr));
}

pub fn stringToVal(env: ?*JNIEnv, jstr: jstring) TkyVal {
    const e = env orelse return tky_str_new("", 0);
    if (jstr == null) return tky_str_new("", 0);
    if (e.*.PushLocalFrame.?(e, 4) < 0) {
        e.*.ExceptionClear.?(e);
        return tky_str_new("", 0);
    }
    const cls = e.*.GetObjectClass.?(e, jstr);
    const encode = if (cls != null) e.*.GetMethodID.?(e, cls, "getBytes", "(Ljava/lang/String;)[B") else null;
    const charset = if (encode != null) e.*.NewStringUTF.?(e, "UTF-8") else null;
    var bytes: jbyteArray = null;
    if (charset != null) {
        const args = [_]jvalue{.{ .l = charset }};
        bytes = e.*.CallObjectMethodA.?(e, jstr, encode, &args);
    }
    if (e.*.ExceptionCheck.?(e) != JNI_FALSE) {
        e.*.ExceptionClear.?(e);
        bytes = null;
    }
    const len: jsize = if (bytes != null) e.*.GetArrayLength.?(e, bytes) else 0;
    const data: ?[*]jbyte = if (len > 0) e.*.GetByteArrayElements.?(e, bytes, null) else null;
    const val = if (data) |d| tky_str_new(@ptrCast(d), @intCast(len)) else tky_str_new("", 0);
    if (data) |d| {
        e.*.ReleaseByteArrayElements.?(e, bytes, d, JNI_ABORT);
    } else if (len > 0) {
        e.*.ExceptionClear.?(e);
    }
    _ = e.*.PopLocalFrame.?(e, null);
    return val;
}

pub fn utf8String(env: ?*JNIEnv, data: ?[*]const u8, len: usize) jstring {
    const e = env orelse return null;
    if (len > std.math.maxInt(c_int)) {
        throwException(e, "java/lang/IllegalArgumentException", "string exceeds JNI array limit");
        return null;
    }
    if (len > std.math.maxInt(jsize)) return null;
    if (e.*.PushLocalFrame.?(e, 4) < 0) return null;
    const cls = e.*.FindClass.?(e, "java/lang/String");
    const init = if (cls != null) e.*.GetMethodID.?(e, cls, "<init>", "([BLjava/lang/String;)V") else null;
    const charset = if (init != null) e.*.NewStringUTF.?(e, "UTF-8") else null;
    const bytes = if (charset != null) e.*.NewByteArray.?(e, @intCast(len)) else null;
    if (bytes != null and len > 0) {
        if (data) |d| {
            e.*.SetByteArrayRegion.?(e, bytes, 0, @intCast(len), @ptrCast(d));
        }
    }
    var result: jstring = null;
    if (bytes != null and e.*.ExceptionCheck.?(e) == JNI_FALSE) {
        const args = [_]jvalue{ .{ .l = bytes }, .{ .l = charset } };
        result = e.*.NewObjectA.?(e, cls, init, &args);
    }
    return e.*.PopLocalFrame.?(e, result);
}

pub fn wrapErrorVal(error_tag: u32, error_val: TkyVal) TkyVal {
    if (error_val.tag == @intFromEnum(TkyTag.obj)) {
        if (error_val.payload.obj) |obj| {
            if (obj.kind == @intFromEnum(TkyObjKind.err)) return error_val;
        }
    }
    const err_box = tky_box_new(@intFromEnum(TkyObjKind.err), error_tag, 1, @ptrCast(&error_val));
    tkyRelease(error_val);
    return err_box;
}

// ---- Cancel Token & Awaiter helpers ----

fn cancelTokenInit(ctx: ?*TkyFiberCtx) ?*TkyForeignCancelToken {
    const raw = cCalloc(1, @sizeOf(TkyForeignCancelToken)) orelse return null;
    const tok: *TkyForeignCancelToken = @ptrCast(@alignCast(raw));
    tok.refs = .init(1);
    tok.cancelled = .init(false);
    if (pthread_mutex_init(&tok.mu, null) != 0) {
        std.c.free(tok);
        return null;
    }
    tok.fiber_ctx = ctx;
    return tok;
}

fn cancelTokenDetachFiber(token: ?*TkyForeignCancelToken, mark_cancelled: bool) void {
    const tok = token orelse return;
    _ = std.c.pthread_mutex_lock(&tok.mu);
    if (mark_cancelled) {
        tok.cancelled.store(true, .release);
    }
    tok.fiber_ctx = null;
    _ = std.c.pthread_mutex_unlock(&tok.mu);
}

fn awaiterFinish(awaiter: ?*TkyForeignAwaiter, status: TkyStatus, error_tag: u32, value: TkyVal) void {
    const aw = awaiter orelse {
        tkyRelease(value);
        return;
    };
    _ = aw.refs.fetchAdd(1, .monotonic);
    defer awaiterRelease(aw);

    tky_promote_shared_val(value);

    _ = std.c.pthread_mutex_lock(&aw.mu);
    if (aw.has_result) {
        _ = std.c.pthread_mutex_unlock(&aw.mu);
        tkyRelease(value);
        return;
    }
    if (status == .cancelled) {
        tky_jni_cancel_token_cancel(aw.cancel_token);
    }
    aw.status = status;
    aw.error_tag = error_tag;
    aw.result_val = value;
    aw.has_result = true;
    const use_deferred = aw.use_deferred;
    if (use_deferred) {
        const deferred = tkyRetain(aw.deferred);
        _ = std.c.pthread_mutex_unlock(&aw.mu);
        _ = tky_deferred_succeed(deferred, tkyUnit());
        tkyRelease(deferred);
    } else {
        _ = std.c.pthread_cond_broadcast(&aw.cv);
        _ = std.c.pthread_mutex_unlock(&aw.mu);
    }
}

fn awaiterRelease(awaiter: ?*TkyForeignAwaiter) void {
    const aw = awaiter orelse return;
    if (aw.refs.fetchSub(1, .acq_rel) != 1) return;

    _ = std.c.pthread_mutex_lock(&aw.mu);
    const unconsumed = aw.result_val;
    aw.result_val = tkyUnit();
    aw.consumed = true;
    const deferred = aw.deferred;
    aw.deferred = tkyUnit();
    aw.use_deferred = false;
    _ = std.c.pthread_mutex_unlock(&aw.mu);

    tkyRelease(unconsumed);
    tkyRelease(deferred);

    tky_jni_cancel_token_free(aw.cancel_token);
    _ = std.c.pthread_cond_destroy(&aw.cv);
    _ = std.c.pthread_mutex_destroy(&aw.mu);
    std.c.free(aw);
}

fn awaiterCallbackDone(awaiter: ?*TkyForeignAwaiter) void {
    const aw = awaiter orelse return;
    if (aw.callback_pending.swap(false, .seq_cst)) {
        awaiterRelease(aw);
    }
}

fn foreignAwaiterOnOk(user_data: ?*anyopaque, value: TkyVal) callconv(.c) void {
    const aw: ?*TkyForeignAwaiter = if (user_data) |p| @ptrCast(@alignCast(p)) else null;
    awaiterFinish(aw, .ok, 0, value);
    awaiterCallbackDone(aw);
}

fn jniAwaiterOnErr(user_data: ?*anyopaque, error_tag: u32, error_val: TkyVal) callconv(.c) void {
    const aw: ?*TkyForeignAwaiter = if (user_data) |p| @ptrCast(@alignCast(p)) else null;
    awaiterFinish(aw, .err, error_tag, wrapErrorVal(error_tag, error_val));
    awaiterCallbackDone(aw);
}

fn foreignAwaiterOnCancel(user_data: ?*anyopaque) callconv(.c) void {
    const aw: ?*TkyForeignAwaiter = if (user_data) |p| @ptrCast(@alignCast(p)) else null;
    awaiterFinish(aw, .cancelled, 0, tkyUnit());
    awaiterCallbackDone(aw);
}

// ---- Boxed Continuation Handle ----

pub export fn tky_jni_cont_handle_new(cont: TkyJniContinuation) callconv(.c) ?*TkyJniContHandle {
    const raw = cMalloc(@sizeOf(TkyJniContHandle)) orelse return null;
    const h: *TkyJniContHandle = @ptrCast(@alignCast(raw));
    h.cont = cont;
    if (h.cont.cancel_token) |tok| {
        tky_jni_cancel_token_retain(tok);
    }
    h.completed = .init(false);
    return h;
}

pub export fn tky_jni_cont_handle_free(handle: ?*TkyJniContHandle) callconv(.c) void {
    const h = handle orelse return;
    if (h.cont.cancel_token) |tok| {
        tky_jni_cancel_token_free(tok);
        h.cont.cancel_token = null;
    }
    std.c.free(h);
}

pub fn claimContHandle(cont_handle: jlong) ?*TkyJniContHandle {
    if (cont_handle == 0) return null;
    const addr: usize = @intCast(@as(u64, @bitCast(cont_handle)));
    const h: *TkyJniContHandle = @ptrFromInt(addr);
    if (h.completed.cmpxchgStrong(false, true, .acq_rel, .acquire) != null) {
        return null;
    }
    return h;
}

pub export fn tky_jni_cancel_token_retain(token: ?*TkyForeignCancelToken) callconv(.c) void {
    const tok = token orelse return;
    _ = tok.refs.fetchAdd(1, .seq_cst);
}

pub export fn tky_jni_cancel_token_detach_fiber(token: ?*TkyForeignCancelToken) callconv(.c) void {
    cancelTokenDetachFiber(token, false);
}

pub export fn tky_jni_cancel_token_new() callconv(.c) ?*TkyForeignCancelToken {
    return cancelTokenInit(null);
}

pub export fn tky_jni_cancel_token_from_fiber(ctx: ?*TkyFiberCtx) callconv(.c) ?*TkyForeignCancelToken {
    return cancelTokenInit(ctx);
}

pub export fn tky_jni_cancel_token_cancel(token: ?*TkyForeignCancelToken) callconv(.c) void {
    const tok = token orelse return;
    tok.cancelled.store(true, .release);
}

pub export fn tky_jni_cancel_token_is_cancelled(token: ?*const TkyForeignCancelToken) callconv(.c) bool {
    const tok = token orelse return false;
    if (tok.cancelled.load(.acquire)) return true;
    const mut_tok: *TkyForeignCancelToken = @constCast(tok);
    _ = std.c.pthread_mutex_lock(&mut_tok.mu);
    if (mut_tok.cancelled.load(.acquire)) {
        _ = std.c.pthread_mutex_unlock(&mut_tok.mu);
        return true;
    }
    const ctx = mut_tok.fiber_ctx;
    var fiber_cancelled = false;
    if (ctx) |c| {
        const mask_depth = @atomicLoad(u32, &c.cancel_mask_depth, .acquire);
        const cancelled = @atomicLoad(u32, &c.cancelled, .acquire);
        fiber_cancelled = (mask_depth == 0 and cancelled != 0);
    }
    _ = std.c.pthread_mutex_unlock(&mut_tok.mu);
    return fiber_cancelled;
}

pub export fn tky_jni_cancel_token_free(token: ?*TkyForeignCancelToken) callconv(.c) void {
    const tok = token orelse return;
    if (tok.refs.fetchSub(1, .seq_cst) != 1) return;
    _ = std.c.pthread_mutex_destroy(&tok.mu);
    std.c.free(tok);
}

pub export fn tky_jni_awaiter_new(ctx: ?*TkyFiberCtx) callconv(.c) ?*TkyForeignAwaiter {
    const raw = cCalloc(1, @sizeOf(TkyForeignAwaiter)) orelse return null;
    const aw: *TkyForeignAwaiter = @ptrCast(@alignCast(raw));
    const tok = cancelTokenInit(ctx) orelse {
        std.c.free(aw);
        return null;
    };
    if (pthread_mutex_init(&aw.mu, null) != 0) {
        tky_jni_cancel_token_free(tok);
        std.c.free(aw);
        return null;
    }
    if (pthread_cond_init(&aw.cv, null) != 0) {
        _ = std.c.pthread_mutex_destroy(&aw.mu);
        tky_jni_cancel_token_free(tok);
        std.c.free(aw);
        return null;
    }
    aw.cancel_token = tok;
    aw.refs = .init(1);
    aw.callback_pending = .init(false);
    aw.fiber_ctx = ctx;
    const use_deferred = if (ctx) |c| c.fiber != null else false;
    aw.use_deferred = use_deferred;
    if (use_deferred) {
        const d = tky_deferred_make();
        tky_promote_shared_val(d);
        aw.deferred = d;
    } else {
        aw.deferred = tkyUnit();
    }
    aw.has_result = false;
    aw.consumed = false;
    aw.status = .cancelled;
    aw.error_tag = 0;
    aw.result_val = tkyUnit();
    return aw;
}

pub export fn tky_jni_awaiter_wait(awaiter: ?*TkyForeignAwaiter, out: ?*TkyOutcome) callconv(.c) TkyStatus {
    if (out) |o| o.value = tkyUnit();
    const aw = awaiter orelse return .cancelled;

    if (aw.use_deferred) {
        var wake_out: TkyOutcome = .{ .value = tkyUnit() };
        const wait_status = tky_deferred_await(aw.fiber_ctx, aw.deferred, &wake_out);
        tkyRelease(wake_out.value);
        if (wait_status == .cancelled) {
            cancelTokenDetachFiber(aw.cancel_token, true);
            awaiterFinish(aw, .cancelled, 0, tkyUnit());
        }
    } else {
        _ = std.c.pthread_mutex_lock(&aw.mu);
        while (!aw.has_result) {
            _ = std.c.pthread_cond_wait(&aw.cv, &aw.mu);
        }
        _ = std.c.pthread_mutex_unlock(&aw.mu);
    }

    cancelTokenDetachFiber(aw.cancel_token, false);

    _ = std.c.pthread_mutex_lock(&aw.mu);
    if (!aw.has_result or aw.consumed) {
        _ = std.c.pthread_mutex_unlock(&aw.mu);
        return .cancelled;
    }
    const status = aw.status;
    const result_val = aw.result_val;
    aw.result_val = tkyUnit();
    aw.consumed = true;
    _ = std.c.pthread_mutex_unlock(&aw.mu);

    if (out) |o| {
        o.value = result_val;
    } else {
        tkyRelease(result_val);
    }
    return status;
}

pub export fn tky_jni_awaiter_cancel(awaiter: ?*TkyForeignAwaiter) callconv(.c) void {
    const aw = awaiter orelse return;
    _ = aw.refs.fetchAdd(1, .monotonic);
    defer awaiterRelease(aw);
    tky_jni_cancel_token_cancel(aw.cancel_token);
    awaiterFinish(aw, .cancelled, 0, tkyUnit());
}

pub export fn tky_jni_awaiter_free(awaiter: ?*TkyForeignAwaiter) callconv(.c) void {
    const aw = awaiter orelse return;
    cancelTokenDetachFiber(aw.cancel_token, true);
    awaiterRelease(aw);
}

pub export fn tky_jni_awaiter_continuation(awaiter: ?*TkyForeignAwaiter) callconv(.c) TkyJniContinuation {
    const aw = awaiter orelse return .{};
    if (!aw.callback_pending.swap(true, .seq_cst)) {
        _ = aw.refs.fetchAdd(1, .monotonic);
    }
    return .{
        .user_data = aw,
        .on_ok = foreignAwaiterOnOk,
        .on_err = jniAwaiterOnErr,
        .on_cancel = foreignAwaiterOnCancel,
        .cancel_token = aw.cancel_token,
    };
}

// ---- C -> Kotlin Callback Adapter ----

const CbRegistryNode = struct {
    token: usize,
    box: *TkyJniCbBox,
    next: ?*CbRegistryNode,
};

var g_cb_reg_mu: std.c.pthread_mutex_t = std.c.PTHREAD_MUTEX_INITIALIZER;
var g_cb_reg_head: ?*CbRegistryNode = null;
var g_cb_next_id: usize = 1;

fn cbRegister(box: *TkyJniCbBox) ?usize {
    const raw = cMalloc(@sizeOf(CbRegistryNode)) orelse return null;
    const node: *CbRegistryNode = @ptrCast(@alignCast(raw));
    _ = std.c.pthread_mutex_lock(&g_cb_reg_mu);
    var id = g_cb_next_id;
    g_cb_next_id +%= 1;
    if (g_cb_next_id == 0) g_cb_next_id = 1;
    if (id == 0) id = 1;
    const token = (id << 1) | 1;
    node.* = .{
        .token = token,
        .box = box,
        .next = g_cb_reg_head,
    };
    g_cb_reg_head = node;
    _ = std.c.pthread_mutex_unlock(&g_cb_reg_mu);
    return token;
}

pub fn cbBoxDispose(box: ?*TkyJniCbBox, env: ?*JNIEnv) void {
    const b = box orelse return;
    if (env) |e| {
        if (b.callback_global != null) {
            e.*.DeleteGlobalRef.?(e, b.callback_global);
            b.callback_global = null;
        }
    }
    if (b.cancel_token) |tok| {
        tky_jni_cancel_token_free(tok);
        b.cancel_token = null;
    }
    std.c.free(b);
}

pub fn cbClaim(user_data: ?*anyopaque) ?*TkyJniCbBox {
    const p = user_data orelse return null;
    const addr = @intFromPtr(p);
    if ((addr & 1) == 1) {
        _ = std.c.pthread_mutex_lock(&g_cb_reg_mu);
        var prev: ?*CbRegistryNode = null;
        var cur = g_cb_reg_head;
        while (cur) |node| {
            if (node.token == addr) {
                if (prev) |pr| {
                    pr.next = node.next;
                } else {
                    g_cb_reg_head = node.next;
                }
                const box = node.box;
                _ = std.c.pthread_mutex_unlock(&g_cb_reg_mu);
                std.c.free(node);
                return box;
            }
            prev = node;
            cur = node.next;
        }
        _ = std.c.pthread_mutex_unlock(&g_cb_reg_mu);
        return null;
    }
    const box: *TkyJniCbBox = @ptrCast(@alignCast(p));
    if (box.completed.cmpxchgStrong(false, true, .acq_rel, .acquire) != null) {
        return null;
    }
    return box;
}

fn callVoidError(env: *JNIEnv, cb: jobject, tag: u32, msg_cstr: [*:0]const u8) void {
    const msg = env.*.NewStringUTF.?(env, msg_cstr);
    if (msg != null) {
        const args = [_]jvalue{ .{ .i = @bitCast(tag) }, .{ .l = msg } };
        env.*.CallVoidMethodA.?(env, cb, g_cb_on_error, &args);
        env.*.DeleteLocalRef.?(env, msg);
    }
}

pub fn cbOnOk(user_data: ?*anyopaque, value: TkyVal) callconv(.c) void {
    const box = cbClaim(user_data) orelse {
        tkyRelease(value);
        return;
    };
    var did_attach = false;
    const vm = box.vm orelse tky_jni_get_java_vm();
    const env = tky_jni_attach_current_thread(vm, &did_attach) orelse {
        tkyRelease(value);
        cbBoxDispose(box, null);
        tky_jni_detach_current_thread(vm, did_attach);
        return;
    };
    if (!ensureCallbackIds(env)) {
        tkyRelease(value);
        cbBoxDispose(box, env);
        tky_jni_detach_current_thread(vm, did_attach);
        return;
    }

    switch (value.tag) {
        @intFromEnum(TkyTag.unit) => {
            const args = [_]jvalue{.{ .j = 0 }};
            env.*.CallVoidMethodA.?(env, box.callback_global, g_cb_on_ok_int, &args);
        },
        @intFromEnum(TkyTag.int) => {
            const args = [_]jvalue{.{ .j = value.payload.i64 }};
            env.*.CallVoidMethodA.?(env, box.callback_global, g_cb_on_ok_int, &args);
        },
        @intFromEnum(TkyTag.bool_) => {
            const args = [_]jvalue{.{ .j = if (value.payload.b) 1 else 0 }};
            env.*.CallVoidMethodA.?(env, box.callback_global, g_cb_on_ok_int, &args);
        },
        @intFromEnum(TkyTag.obj) => {
            if (value.payload.obj) |obj| {
                if (obj.kind == @intFromEnum(TkyObjKind.string)) {
                    const cstr = tky_str_cstr(value);
                    const jstr = utf8String(env, @ptrCast(cstr), tky_str_len(value));
                    if (jstr != null) {
                        const args = [_]jvalue{.{ .l = jstr }};
                        env.*.CallVoidMethodA.?(env, box.callback_global, g_cb_on_ok_string, &args);
                        env.*.DeleteLocalRef.?(env, jstr);
                    } else {
                        if (env.*.ExceptionCheck.?(env) != JNI_FALSE) {
                            env.*.ExceptionClear.?(env);
                        }
                        callVoidError(env, box.callback_global, TKY_BUILTIN_KOTLIN_BRIDGE_ERROR_TAG, "failed to convert UTF-8 string");
                    }
                    tkyRelease(value);
                } else if (obj.kind == @intFromEnum(TkyObjKind.slab)) {
                    const slab_handle: jlong = @bitCast(@as(u64, @intFromPtr(obj)));
                    if (tky_jni_validate_slab_handle(slab_handle) != null) {
                        const args = [_]jvalue{.{ .j = slab_handle }};
                        env.*.CallVoidMethodA.?(env, box.callback_global, g_cb_on_ok_slab, &args);
                    } else {
                        tkyRelease(value);
                        callVoidError(env, box.callback_global, TKY_BUILTIN_KOTLIN_BRIDGE_ERROR_TAG, "invalid IBSL v1 slab handle");
                    }
                } else {
                    tkyRelease(value);
                    callVoidError(env, box.callback_global, TKY_BUILTIN_KOTLIN_BRIDGE_ERROR_TAG, "unsupported TkyVal object kind in callback");
                }
            } else {
                tkyRelease(value);
                callVoidError(env, box.callback_global, TKY_BUILTIN_KOTLIN_BRIDGE_ERROR_TAG, "unsupported TkyVal object kind in callback");
            }
        },
        else => {
            callVoidError(env, box.callback_global, TKY_BUILTIN_KOTLIN_BRIDGE_ERROR_TAG, "unknown TkyVal tag in callback");
        },
    }

    if (env.*.ExceptionCheck.?(env) != JNI_FALSE) {
        env.*.ExceptionClear.?(env);
    }
    cbBoxDispose(box, env);
    tky_jni_detach_current_thread(vm, did_attach);
}

pub fn cbOnErr(user_data: ?*anyopaque, error_tag: u32, error_val: TkyVal) callconv(.c) void {
    const box = cbClaim(user_data) orelse {
        tkyRelease(error_val);
        return;
    };
    var did_attach = false;
    const vm = box.vm orelse tky_jni_get_java_vm();
    const env = tky_jni_attach_current_thread(vm, &did_attach) orelse {
        tkyRelease(error_val);
        cbBoxDispose(box, null);
        tky_jni_detach_current_thread(vm, did_attach);
        return;
    };
    if (!ensureCallbackIds(env)) {
        tkyRelease(error_val);
        cbBoxDispose(box, env);
        tky_jni_detach_current_thread(vm, did_attach);
        return;
    }

    var msg_ptr: [*]const u8 = "";
    var msg_len: usize = 0;
    var extracted = tkyUnit();
    if (error_val.tag == @intFromEnum(TkyTag.obj)) {
        if (error_val.payload.obj) |obj| {
            if (obj.kind == @intFromEnum(TkyObjKind.string)) {
                if (tky_str_cstr(error_val)) |s| {
                    msg_ptr = @ptrCast(s);
                    msg_len = tky_str_len(error_val);
                }
            } else if (obj.kind == @intFromEnum(TkyObjKind.err) and tky_box_len(error_val) > 0) {
                extracted = tky_box_get(error_val, 0);
                if (extracted.tag == @intFromEnum(TkyTag.obj)) {
                    if (extracted.payload.obj) |ex_obj| {
                        if (ex_obj.kind == @intFromEnum(TkyObjKind.string)) {
                            if (tky_str_cstr(extracted)) |s| {
                                msg_ptr = @ptrCast(s);
                                msg_len = tky_str_len(extracted);
                            }
                        }
                    }
                }
            }
        }
    }

    const jmsg = utf8String(env, msg_ptr, msg_len);
    if (jmsg != null) {
        const args = [_]jvalue{ .{ .i = @bitCast(error_tag) }, .{ .l = jmsg } };
        env.*.CallVoidMethodA.?(env, box.callback_global, g_cb_on_error, &args);
        env.*.DeleteLocalRef.?(env, jmsg);
    } else {
        if (env.*.ExceptionCheck.?(env) != JNI_FALSE) {
            env.*.ExceptionClear.?(env);
        }
        const resolved_tag = if (error_tag != 0) error_tag else TKY_BUILTIN_KOTLIN_BRIDGE_ERROR_TAG;
        callVoidError(env, box.callback_global, resolved_tag, "failed to convert UTF-8 error string");
    }
    if (env.*.ExceptionCheck.?(env) != JNI_FALSE) {
        env.*.ExceptionClear.?(env);
    }

    tkyRelease(extracted);
    tkyRelease(error_val);
    cbBoxDispose(box, env);
    tky_jni_detach_current_thread(vm, did_attach);
}

pub fn cbOnCancel(user_data: ?*anyopaque) callconv(.c) void {
    const box = cbClaim(user_data) orelse return;
    var did_attach = false;
    const vm = box.vm orelse tky_jni_get_java_vm();
    const env = tky_jni_attach_current_thread(vm, &did_attach) orelse {
        cbBoxDispose(box, null);
        tky_jni_detach_current_thread(vm, did_attach);
        return;
    };
    if (!ensureCallbackIds(env)) {
        cbBoxDispose(box, env);
        tky_jni_detach_current_thread(vm, did_attach);
        return;
    }

    env.*.CallVoidMethodA.?(env, box.callback_global, g_cb_on_cancel, null);
    if (env.*.ExceptionCheck.?(env) != JNI_FALSE) {
        env.*.ExceptionClear.?(env);
    }
    cbBoxDispose(box, env);
    tky_jni_detach_current_thread(vm, did_attach);
}

pub export fn tky_jni_attach_callback(
    env: ?*JNIEnv,
    callback_obj: jobject,
    cancel_token: ?*TkyForeignCancelToken,
) callconv(.c) TkyJniContinuation {
    const e = env orelse return .{};
    if (callback_obj == null) return .{};
    cacheVm(e);
    if (!ensureCallbackIds(e)) {
        throwException(e, "java/lang/IllegalStateException", "failed to resolve TkyJniCallback methods");
        return .{};
    }
    const global_ref = e.*.NewGlobalRef.?(e, callback_obj);
    if (global_ref == null) {
        throwException(e, "java/lang/OutOfMemoryError", "failed to allocate global ref for TkyJniCallback");
        return .{};
    }
    const raw = cMalloc(@sizeOf(TkyJniCbBox)) orelse {
        e.*.DeleteGlobalRef.?(e, global_ref);
        throwException(e, "java/lang/OutOfMemoryError", "failed to allocate TkyJniCbBox");
        return .{};
    };
    const box: *TkyJniCbBox = @ptrCast(@alignCast(raw));
    box.* = .{
        .vm = tky_jni_get_java_vm(),
        .callback_global = global_ref,
        .cancel_token = cancel_token,
        .completed = .init(false),
    };
    if (cancel_token) |tok| {
        tky_jni_cancel_token_retain(tok);
    }
    const token = cbRegister(box) orelse {
        if (cancel_token) |tok| {
            tky_jni_cancel_token_free(tok);
        }
        e.*.DeleteGlobalRef.?(e, global_ref);
        std.c.free(box);
        throwException(e, "java/lang/OutOfMemoryError", "failed to register TkyJniCbBox");
        return .{};
    };
    return .{
        .user_data = @ptrFromInt(token),
        .on_ok = cbOnOk,
        .on_err = cbOnErr,
        .on_cancel = cbOnCancel,
        .cancel_token = cancel_token,
    };
}

// ---- JNI Slab Functions ----

pub export fn Java_dev_tsukuyomi_bridge_TkyNative_nativeSlabAlloc(
    env: ?*JNIEnv,
    cls: jclass,
    len: jlong,
) callconv(.c) jlong {
    _ = cls;
    cacheVm(env);
    if (len < 0 or @as(u64, @bitCast(len)) > TKY_IBSL_MAX_LEN) {
        throwException(env, "java/lang/IllegalArgumentException", "invalid IBSL v1 slab length");
        return 0;
    }
    const sv = tky_slab_from_i64_slice(null, @bitCast(len));
    return @bitCast(@as(u64, @intFromPtr(sv.payload.obj)));
}

pub export fn Java_dev_tsukuyomi_bridge_TkyNative_nativeSlabFromLongArray(
    env: ?*JNIEnv,
    cls: jclass,
    values: jlongArray,
) callconv(.c) jlong {
    _ = cls;
    cacheVm(env);
    const e = env orelse return 0;
    if (values == null) {
        throwException(e, "java/lang/IllegalArgumentException", "values array must not be null");
        return 0;
    }
    const len = e.*.GetArrayLength.?(e, values);
    if (len < 0 or @as(u64, @intCast(len)) > TKY_IBSL_MAX_LEN) {
        throwException(e, "java/lang/IllegalArgumentException", "invalid IBSL v1 slab length");
        return 0;
    }
    const sv = tky_slab_from_i64_slice(null, @intCast(len));
    if (len > 0) {
        const slab: *TkySlab = @ptrCast(@alignCast(sv.payload.obj.?));
        e.*.GetLongArrayRegion.?(e, values, 0, len, @ptrCast(slab.dataPtr()));
        if (e.*.ExceptionCheck.?(e) != JNI_FALSE) {
            tkyRelease(sv);
            return 0;
        }
    }
    return @bitCast(@as(u64, @intFromPtr(sv.payload.obj)));
}

pub export fn Java_dev_tsukuyomi_bridge_TkyNative_nativeSlabRetain(
    env: ?*JNIEnv,
    cls: jclass,
    handle: jlong,
) callconv(.c) void {
    _ = cls;
    const slab = tky_jni_validate_slab_handle(handle) orelse {
        throwException(env, "java/lang/IllegalArgumentException", "invalid IBSL v1 slab handle");
        return;
    };
    _ = tkyRetain(tkyObj(&slab.hdr));
}

pub export fn Java_dev_tsukuyomi_bridge_TkyNative_nativeSlabRelease(
    env: ?*JNIEnv,
    cls: jclass,
    handle: jlong,
) callconv(.c) void {
    _ = cls;
    const slab = tky_jni_validate_slab_handle(handle) orelse {
        throwException(env, "java/lang/IllegalArgumentException", "invalid IBSL v1 slab handle");
        return;
    };
    tkyRelease(tkyObj(&slab.hdr));
}

pub export fn Java_dev_tsukuyomi_bridge_TkyNative_nativeSlabRc(
    env: ?*JNIEnv,
    cls: jclass,
    handle: jlong,
) callconv(.c) jlong {
    _ = cls;
    const slab = tky_jni_validate_slab_handle(handle) orelse {
        throwException(env, "java/lang/IllegalArgumentException", "invalid IBSL v1 slab handle");
        return 0;
    };
    return @bitCast(@atomicLoad(u64, &slab.hdr.rc, .acquire));
}

pub export fn Java_dev_tsukuyomi_bridge_TkyNative_nativeSlabLength(
    env: ?*JNIEnv,
    cls: jclass,
    handle: jlong,
) callconv(.c) jlong {
    _ = cls;
    const slab = tky_jni_validate_slab_handle(handle) orelse {
        throwException(env, "java/lang/IllegalArgumentException", "invalid IBSL v1 slab handle");
        return 0;
    };
    return @bitCast(slab.len);
}

pub export fn Java_dev_tsukuyomi_bridge_TkyNative_nativeSlabDataAddress(
    env: ?*JNIEnv,
    cls: jclass,
    handle: jlong,
) callconv(.c) jlong {
    _ = cls;
    const slab = tky_jni_validate_slab_handle(handle) orelse {
        throwException(env, "java/lang/IllegalArgumentException", "invalid IBSL v1 slab handle");
        return 0;
    };
    return @bitCast(@as(u64, @intFromPtr(slab.dataPtr())));
}

pub export fn Java_dev_tsukuyomi_bridge_TkyNative_nativeSlabDirectBuffer(
    env: ?*JNIEnv,
    cls: jclass,
    handle: jlong,
) callconv(.c) jobject {
    _ = cls;
    const slab = tky_jni_validate_slab_handle(handle) orelse {
        throwException(env, "java/lang/IllegalArgumentException", "invalid IBSL v1 slab handle");
        return null;
    };
    const e = env orelse return null;
    const payload_bytes: jlong = @bitCast(slab.len * @sizeOf(i64));
    return e.*.NewDirectByteBuffer.?(e, @ptrCast(slab.dataPtr()), payload_bytes);
}

pub export fn Java_dev_tsukuyomi_bridge_TkyNative_nativeSlabHeaderDirectBuffer(
    env: ?*JNIEnv,
    cls: jclass,
    handle: jlong,
) callconv(.c) jobject {
    _ = cls;
    const slab = tky_jni_validate_slab_handle(handle) orelse {
        throwException(env, "java/lang/IllegalArgumentException", "invalid IBSL v1 slab handle");
        return null;
    };
    const e = env orelse return null;
    const total_bytes: jlong = @bitCast(@as(u64, TKY_IBSL_HEADER_BYTES) + slab.len * @sizeOf(i64));
    return e.*.NewDirectByteBuffer.?(e, @ptrCast(slab), total_bytes);
}

pub export fn Java_dev_tsukuyomi_bridge_TkyNative_nativeSlabGetElement(
    env: ?*JNIEnv,
    cls: jclass,
    handle: jlong,
    idx: jlong,
) callconv(.c) jlong {
    _ = cls;
    const slab = tky_jni_validate_slab_handle(handle) orelse {
        throwException(env, "java/lang/IllegalArgumentException", "invalid IBSL v1 slab handle");
        return 0;
    };
    if (idx < 0 or @as(u64, @bitCast(idx)) >= slab.len) {
        throwException(env, "java/lang/IndexOutOfBoundsException", "IBSL v1 slab index out of bounds");
        return 0;
    }
    return slab.dataPtr()[@intCast(idx)];
}

pub export fn Java_dev_tsukuyomi_bridge_TkyNative_nativeSlabSetElement(
    env: ?*JNIEnv,
    cls: jclass,
    handle: jlong,
    idx: jlong,
    val: jlong,
) callconv(.c) void {
    _ = cls;
    const slab = tky_jni_validate_slab_handle(handle) orelse {
        throwException(env, "java/lang/IllegalArgumentException", "invalid IBSL v1 slab handle");
        return;
    };
    if (idx < 0 or @as(u64, @bitCast(idx)) >= slab.len) {
        throwException(env, "java/lang/IndexOutOfBoundsException", "IBSL v1 slab index out of bounds");
        return;
    }
    slab.dataPtr()[@intCast(idx)] = val;
}

pub export fn Java_dev_tsukuyomi_bridge_TkyNative_nativeLiveAllocations(
    env: ?*JNIEnv,
    cls: jclass,
) callconv(.c) jlong {
    _ = env;
    _ = cls;
    return tky_live_allocations();
}

// ---- JNI Cancel Token Functions ----

pub export fn Java_dev_tsukuyomi_bridge_TkyNative_nativeCancelTokenNew(
    env: ?*JNIEnv,
    cls: jclass,
) callconv(.c) jlong {
    _ = cls;
    cacheVm(env);
    const tok = tky_jni_cancel_token_new() orelse {
        throwException(env, "java/lang/OutOfMemoryError", "failed to allocate TkyJniCancelToken");
        return 0;
    };
    return @bitCast(@as(u64, @intFromPtr(tok)));
}

pub export fn Java_dev_tsukuyomi_bridge_TkyNative_nativeCancelTokenCancel(
    env: ?*JNIEnv,
    cls: jclass,
    handle: jlong,
) callconv(.c) void {
    _ = env;
    _ = cls;
    if (handle == 0) return;
    const tok: *TkyForeignCancelToken = @ptrFromInt(@as(usize, @intCast(@as(u64, @bitCast(handle)))));
    tky_jni_cancel_token_cancel(tok);
}

pub export fn Java_dev_tsukuyomi_bridge_TkyNative_nativeCancelTokenIsCancelled(
    env: ?*JNIEnv,
    cls: jclass,
    handle: jlong,
) callconv(.c) jboolean {
    _ = env;
    _ = cls;
    if (handle == 0) return JNI_FALSE;
    const tok: *const TkyForeignCancelToken = @ptrFromInt(@as(usize, @intCast(@as(u64, @bitCast(handle)))));
    return if (tky_jni_cancel_token_is_cancelled(tok)) JNI_TRUE else JNI_FALSE;
}

pub export fn Java_dev_tsukuyomi_bridge_TkyNative_nativeCancelTokenFree(
    env: ?*JNIEnv,
    cls: jclass,
    handle: jlong,
) callconv(.c) void {
    _ = env;
    _ = cls;
    if (handle == 0) return;
    const tok: *TkyForeignCancelToken = @ptrFromInt(@as(usize, @intCast(@as(u64, @bitCast(handle)))));
    tky_jni_cancel_token_free(tok);
}

// ---- JNI Continuation Completion Functions ----

pub export fn Java_dev_tsukuyomi_bridge_TkyNative_nativeCompleteContinuationOkInt(
    env: ?*JNIEnv,
    cls: jclass,
    cont_handle: jlong,
    value: jlong,
) callconv(.c) void {
    _ = env;
    _ = cls;
    const h = claimContHandle(cont_handle) orelse return;
    if (h.cont.on_ok) |cb| cb(h.cont.user_data, tkyInt(value));
    tky_jni_cont_handle_free(h);
}

pub export fn Java_dev_tsukuyomi_bridge_TkyNative_nativeCompleteContinuationOkString(
    env: ?*JNIEnv,
    cls: jclass,
    cont_handle: jlong,
    value: jstring,
) callconv(.c) void {
    _ = cls;
    const h = claimContHandle(cont_handle) orelse return;
    const str_val = stringToVal(env, value);
    if (h.cont.on_ok) |cb| {
        cb(h.cont.user_data, str_val);
    } else {
        tkyRelease(str_val);
    }
    tky_jni_cont_handle_free(h);
}

pub export fn Java_dev_tsukuyomi_bridge_TkyNative_nativeCompleteContinuationOkSlab(
    env: ?*JNIEnv,
    cls: jclass,
    cont_handle: jlong,
    slab_handle: jlong,
) callconv(.c) void {
    _ = cls;
    const slab = tky_jni_validate_slab_handle(slab_handle);
    const h = claimContHandle(cont_handle) orelse return;
    const s = slab orelse {
        throwException(env, "java/lang/IllegalArgumentException", "invalid IBSL v1 slab handle");
        if (h.cont.on_err) |cb| {
            const msg = tky_str_from_cstr("invalid IBSL v1 slab handle");
            cb(h.cont.user_data, TKY_BUILTIN_KOTLIN_BRIDGE_ERROR_TAG, msg);
        }
        tky_jni_cont_handle_free(h);
        return;
    };
    const retained = tkyRetain(tkyObj(&s.hdr));
    if (h.cont.on_ok) |cb| {
        cb(h.cont.user_data, retained);
    } else {
        tkyRelease(retained);
    }
    tky_jni_cont_handle_free(h);
}

pub export fn Java_dev_tsukuyomi_bridge_TkyNative_nativeCompleteContinuationErr(
    env: ?*JNIEnv,
    cls: jclass,
    cont_handle: jlong,
    error_tag: jint,
    message: jstring,
) callconv(.c) void {
    _ = cls;
    const h = claimContHandle(cont_handle) orelse return;
    const msg_val = stringToVal(env, message);
    if (h.cont.on_err) |cb| {
        cb(h.cont.user_data, @bitCast(error_tag), msg_val);
    } else {
        tkyRelease(msg_val);
    }
    tky_jni_cont_handle_free(h);
}

pub export fn Java_dev_tsukuyomi_bridge_TkyNative_nativeCompleteContinuationCancel(
    env: ?*JNIEnv,
    cls: jclass,
    cont_handle: jlong,
) callconv(.c) void {
    _ = env;
    _ = cls;
    const h = claimContHandle(cont_handle) orelse return;
    if (h.cont.on_cancel) |cb| cb(h.cont.user_data);
    tky_jni_cont_handle_free(h);
}

pub export fn Java_dev_tsukuyomi_bridge_TkyNative_nativeIsContinuationCancelled(
    env: ?*JNIEnv,
    cls: jclass,
    cont_handle: jlong,
) callconv(.c) jboolean {
    _ = env;
    _ = cls;
    if (cont_handle == 0) return JNI_FALSE;
    const h: *const TkyJniContHandle = @ptrFromInt(@as(usize, @intCast(@as(u64, @bitCast(cont_handle)))));
    if (h.completed.load(.acquire)) return JNI_TRUE;
    return if (tky_jni_cancel_token_is_cancelled(h.cont.cancel_token)) JNI_TRUE else JNI_FALSE;
}

test "TkyJni ABI layouts, JNI vtable offsets, tokens, and cont handle" {
    try std.testing.expectEqual(@as(usize, 1880), @sizeOf(JNINativeInterface_));
    try std.testing.expectEqual(@as(usize, 64), @sizeOf(JNIInvokeInterface_));
    try std.testing.expectEqual(@as(usize, 8), @sizeOf(jvalue));
    try std.testing.expectEqual(@as(usize, 64), @sizeOf(TkySlab));
    try std.testing.expectEqual(@as(usize, 40), @sizeOf(TkyJniContinuation));

    try std.testing.expect(ibslFieldsValid("IBSL", 1, 4, 8));
    try std.testing.expect(!ibslFieldsValid("BAD!", 1, 4, 8));
    try std.testing.expectEqual(@as(?*TkySlab, null), tky_jni_validate_slab_handle(0));
    try std.testing.expectEqual(@as(?*TkySlab, null), tky_jni_validate_slab_handle(1));

    var ctx: TkyFiberCtx = .{};
    const tok = tky_jni_cancel_token_from_fiber(&ctx) orelse return error.OutOfMemory;
    defer tky_jni_cancel_token_free(tok);
    try std.testing.expect(!tky_jni_cancel_token_is_cancelled(tok));
    @atomicStore(u32, &ctx.cancelled, 1, .release);
    try std.testing.expect(tky_jni_cancel_token_is_cancelled(tok));
    tky_jni_cancel_token_detach_fiber(tok);
    try std.testing.expect(!tky_jni_cancel_token_is_cancelled(tok));
    tky_jni_cancel_token_cancel(tok);
    try std.testing.expect(tky_jni_cancel_token_is_cancelled(tok));

    const h = tky_jni_cont_handle_new(.{}) orelse return error.OutOfMemory;
    defer tky_jni_cont_handle_free(h);
    const id: jlong = @bitCast(@as(u64, @intFromPtr(h)));
    try std.testing.expectEqual(@as(?*TkyJniContHandle, h), claimContHandle(id));
    try std.testing.expectEqual(@as(?*TkyJniContHandle, null), claimContHandle(id));
    try std.testing.expectEqual(JNI_TRUE, Java_dev_tsukuyomi_bridge_TkyNative_nativeIsContinuationCancelled(null, null, id));
    try std.testing.expect(tky_jni_awaiter_continuation(null).user_data == null);
}

test "TkyJni cbClaim token registry prevents UAF on duplicate claim and detach sets cancelled" {
    const raw = std.c.calloc(1, @sizeOf(TkyJniCbBox)) orelse return error.OutOfMemory;
    const box: *TkyJniCbBox = @ptrCast(@alignCast(raw));
    box.* = .{ .completed = .init(false) };
    const token = cbRegister(box) orelse {
        std.c.free(box);
        return error.OutOfMemory;
    };
    const claimed = cbClaim(@ptrFromInt(token));
    try std.testing.expectEqual(@as(?*TkyJniCbBox, box), claimed);
    cbBoxDispose(claimed, null);
    try std.testing.expectEqual(@as(?*TkyJniCbBox, null), cbClaim(@ptrFromInt(token)));

    var ctx: TkyFiberCtx = .{};
    const tok = tky_jni_cancel_token_from_fiber(&ctx) orelse return error.OutOfMemory;
    defer tky_jni_cancel_token_free(tok);
    try std.testing.expect(!tky_jni_cancel_token_is_cancelled(tok));
    cancelTokenDetachFiber(tok, true);
    try std.testing.expect(tky_jni_cancel_token_is_cancelled(tok));
}

fn jniAwaiterCancelWorker(arg: ?*anyopaque) callconv(.c) ?*anyopaque {
    const aw: *TkyForeignAwaiter = @ptrCast(@alignCast(arg.?));
    tky_jni_awaiter_cancel(aw);
    return null;
}

test "TkyJni awaiter cancel race with wait and free stays valid" {
    var i: usize = 0;
    while (i < 128) : (i += 1) {
        const aw = tky_jni_awaiter_new(null) orelse return error.OutOfMemory;
        var thread: std.c.pthread_t = undefined;
        try std.testing.expectEqual(std.c.E.SUCCESS, std.c.pthread_create(&thread, null, jniAwaiterCancelWorker, aw));
        var out: TkyOutcome = .{};
        try std.testing.expectEqual(TkyStatus.cancelled, tky_jni_awaiter_wait(aw, &out));
        tkyRelease(out.value);
        try std.testing.expectEqual(std.c.E.SUCCESS, std.c.pthread_join(thread, null));
        tky_jni_awaiter_free(aw);
    }
}
