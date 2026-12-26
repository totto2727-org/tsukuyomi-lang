const std = @import("std");

const TKY_BUILTIN_IO_ERROR_TAG: u32 = 900002;
const TKY_BUILTIN_KOTLIN_BRIDGE_ERROR_TAG: u32 = 900006;

const TKY_SHARED_LOCAL: u8 = 0;
const TKY_SHARED_ATOMIC: u8 = 1;

const TkyStatus = enum(c_uint) { ok = 0, err = 1, cancelled = 2, exit = 3 };
const TkyTag = enum(u32) { unit = 0, int = 1, bool_ = 2, obj = 3, f64 = 4, f32 = 5, uint = 6 };
const TkyObjKind = enum(u32) { string = 1, slab = 7, err = 8 };

const TkyObjMeta = extern struct {
    shared: u8 = 0,
    pool_class: u8 = 0,
    base_offset: u16 = 0,
    _meta_pad: u32 = 0,
    _meta_pad2: u64 = 0,
};

const TkyObjHeader = extern struct {
    rc: u64 = 0,
    kind: u32 = 0,
    tag: u32 = 0,
    drop_fn: ?*const fn (*TkyObjHeader) callconv(.c) void = null,
};

const TkyValPayload = extern union {
    i64: i64,
    u64: u64,
    f64: f64,
    f32: f32,
    b: bool,
    obj: ?*TkyObjHeader,
};

const TkyVal = extern struct {
    tag: u32 = @intFromEnum(TkyTag.unit),
    _pad: u32 = 0,
    payload: TkyValPayload = .{ .i64 = 0 },
};

const TkySlab = extern struct {
    hdr: TkyObjHeader align(64) = .{},
    magic: [4]u8 = @splat(0),
    version: u32 = 0,
    len: u64 = 0,
    elem_size: u64 = 0,
    _pad: [16]u8 = @splat(0),

    inline fn dataPtr(self: *TkySlab) [*]i64 {
        const base: [*]u8 = @ptrCast(self);
        return @ptrCast(@alignCast(base + 64));
    }
};

const TkyOutcome = extern struct { value: TkyVal = .{} };
const TkyFiberCtx = opaque {};
const TkyEnv = opaque {};
const TkyJniCancelToken = opaque {};
const TkyJniAwaiter = opaque {};
const TkyJniContHandle = opaque {};

const TkyJniContinuation = extern struct {
    user_data: ?*anyopaque = null,
    on_ok: ?*const fn (?*anyopaque, TkyVal) callconv(.c) void = null,
    on_err: ?*const fn (?*anyopaque, u32, TkyVal) callconv(.c) void = null,
    on_cancel: ?*const fn (?*anyopaque) callconv(.c) void = null,
    cancel_token: ?*TkyJniCancelToken = null,
};

const jboolean = u8;
const jint = i32;
const jlong = i64;
const jobject = ?*anyopaque;
const jclass = jobject;
const jstring = jobject;
const jmethodID = ?*anyopaque;
const JNI_FALSE: jboolean = 0;
const JNI_TRUE: jboolean = 1;

const jvalue = extern union {
    z: jboolean,
    i: jint,
    j: jlong,
    l: jobject,
};

const JNIEnv = *const JNINativeInterface_;
const JavaVM = opaque {};

const JNINativeInterface_ = extern struct {
    _pad0: [16]?*const anyopaque = @splat(null),
    ExceptionDescribe: ?*const fn (*JNIEnv) callconv(.c) void = null, // slot 16
    ExceptionClear: ?*const fn (*JNIEnv) callconv(.c) void = null, // slot 17
    _pad18: [3]?*const anyopaque = @splat(null),
    NewGlobalRef: ?*const fn (*JNIEnv, jobject) callconv(.c) jobject = null, // slot 21
    DeleteGlobalRef: ?*const fn (*JNIEnv, jobject) callconv(.c) void = null, // slot 22
    DeleteLocalRef: ?*const fn (*JNIEnv, jobject) callconv(.c) void = null, // slot 23
    _pad24: [7]?*const anyopaque = @splat(null),
    GetObjectClass: ?*const fn (*JNIEnv, jobject) callconv(.c) jclass = null, // slot 31
    _pad32: [1]?*const anyopaque = @splat(null),
    GetMethodID: ?*const fn (*JNIEnv, jclass, [*:0]const u8, [*:0]const u8) callconv(.c) jmethodID = null, // slot 33
    _pad34: [29]?*const anyopaque = @splat(null),
    CallVoidMethodA: ?*const fn (*JNIEnv, jobject, jmethodID, ?[*]const jvalue) callconv(.c) void = null, // slot 63
    _pad64: [105]?*const anyopaque = @splat(null),
    GetStringUTFChars: ?*const fn (*JNIEnv, jstring, ?*jboolean) callconv(.c) ?[*:0]const u8 = null, // slot 169
    ReleaseStringUTFChars: ?*const fn (*JNIEnv, jstring, [*:0]const u8) callconv(.c) void = null, // slot 170
    _pad171: [57]?*const anyopaque = @splat(null),
    ExceptionCheck: ?*const fn (*JNIEnv) callconv(.c) jboolean = null, // slot 228
    _pad229: [6]?*const anyopaque = @splat(null),
};

comptime {
    if (@sizeOf(JNINativeInterface_) != 1880) @compileError("JNINativeInterface_ size");
    if (@offsetOf(JNINativeInterface_, "CallVoidMethodA") != 504) @compileError("CallVoidMethodA offset");
    if (@offsetOf(JNINativeInterface_, "GetStringUTFChars") != 1352) @compileError("GetStringUTFChars offset");
    if (@offsetOf(JNINativeInterface_, "ExceptionCheck") != 1824) @compileError("ExceptionCheck offset");
    if (@sizeOf(TkySlab) != 64 or @alignOf(TkySlab) != 64) @compileError("TkySlab layout");
}

const FiberMainFn = *const fn (?*TkyFiberCtx, ?*const TkyEnv, *TkyOutcome) callconv(.c) TkyStatus;
const PTHREAD_CREATE_DETACHED: c_int = 2;

extern "c" fn tky_obj_drop_slow(obj: *TkyObjHeader) void;
extern "c" fn tky_str_from_cstr(s: [*:0]const u8) TkyVal;
extern "c" fn tky_str_cstr(v: TkyVal) ?[*:0]const u8;
extern "c" fn tky_box_tag(v: TkyVal) u32;
extern "c" fn tky_box_get(v: TkyVal, idx: u32) TkyVal;
extern "c" fn tky_slab_from_i64_slice(data: ?[*]const i64, len: u64) TkyVal;
extern "c" fn tky_runtime_run(entry: FiberMainFn) c_int;

extern "c" fn tky_jni_cancel_token_is_cancelled(tok: ?*const TkyJniCancelToken) bool;
extern "c" fn tky_jni_attach_callback(env: ?*JNIEnv, cb: jobject, tok: ?*TkyJniCancelToken) TkyJniContinuation;
extern "c" fn tky_jni_validate_slab_handle(handle: jlong) ?*TkySlab;
extern "c" fn tky_jni_get_java_vm() ?*JavaVM;
extern "c" fn tky_jni_attach_current_thread(vm: ?*JavaVM, did_attach: *bool) ?*JNIEnv;
extern "c" fn tky_jni_detach_current_thread(vm: ?*JavaVM, did_attach: bool) void;
extern "c" fn tky_jni_awaiter_new(ctx: ?*TkyFiberCtx) ?*TkyJniAwaiter;
extern "c" fn tky_jni_awaiter_continuation(aw: *TkyJniAwaiter) TkyJniContinuation;
extern "c" fn tky_jni_awaiter_wait(aw: *TkyJniAwaiter, out: *TkyOutcome) TkyStatus;
extern "c" fn tky_jni_awaiter_cancel(aw: *TkyJniAwaiter) void;
extern "c" fn tky_jni_awaiter_free(aw: *TkyJniAwaiter) void;
extern "c" fn tky_jni_cont_handle_new(cont: TkyJniContinuation) ?*TkyJniContHandle;
extern "c" fn tky_jni_cont_handle_free(h: *TkyJniContHandle) void;
extern "c" fn pthread_attr_setdetachstate(attr: *std.c.pthread_attr_t, state: c_int) c_int;

inline fn tkyUnit() TkyVal {
    return .{ .tag = @intFromEnum(TkyTag.unit), .payload = .{ .i64 = 0 } };
}

inline fn tkyInt(x: i64) TkyVal {
    return .{ .tag = @intFromEnum(TkyTag.int), .payload = .{ .i64 = x } };
}

inline fn tkyRelease(v: TkyVal) void {
    if (v.tag != @intFromEnum(TkyTag.obj)) return;
    const o = v.payload.obj orelse return;
    const base: [*]TkyObjMeta = @ptrFromInt(@intFromPtr(o));
    const sh = (base - 1)[0].shared;
    if (sh == TKY_SHARED_LOCAL) {
        o.rc -%= 1;
        if (o.rc == 0) tky_obj_drop_slow(o);
    } else if (sh == TKY_SHARED_ATOMIC) {
        if (@atomicRmw(u64, &o.rc, .Sub, 1, .acq_rel) == 1) tky_obj_drop_slow(o);
    }
}

pub fn sleepMs(ms: i64) void {
    if (ms <= 0) return;
    const ts: std.c.timespec = .{
        .sec = @intCast(@divTrunc(ms, 1000)),
        .nsec = @intCast(@rem(ms, 1000) * 1_000_000),
    };
    _ = std.c.nanosleep(&ts, null);
}

const E2EAsyncJob = extern struct {
    cont: TkyJniContinuation = .{},
    kind: c_int = 0,
    a: i64 = 0,
    b: i64 = 0,
    error_tag: u32 = 0,
    error_msg: ?[*:0]u8 = null,
    sleep_ms: i64 = 0,
};

fn e2eAsyncWorker(arg: ?*anyopaque) callconv(.c) ?*anyopaque {
    const job: *E2EAsyncJob = @ptrCast(@alignCast(arg.?));
    if (job.kind == 0) {
        sleepMs(10);
        if (tky_jni_cancel_token_is_cancelled(job.cont.cancel_token)) {
            job.cont.on_cancel.?(job.cont.user_data);
        } else {
            job.cont.on_ok.?(job.cont.user_data, tkyInt(job.a +% job.b));
        }
    } else if (job.kind == 1) {
        sleepMs(10);
        if (tky_jni_cancel_token_is_cancelled(job.cont.cancel_token)) {
            job.cont.on_cancel.?(job.cont.user_data);
        } else {
            const count: u64 = if (job.b > 0) @intCast(job.b) else 0;
            const slab_val = tky_slab_from_i64_slice(null, count);
            const slab: *TkySlab = @ptrCast(@alignCast(slab_val.payload.obj.?));
            var i: u64 = 0;
            while (i < count) : (i += 1) {
                slab.dataPtr()[@intCast(i)] = job.a +% @as(i64, @intCast(i * 10));
            }
            job.cont.on_ok.?(job.cont.user_data, slab_val);
        }
    } else if (job.kind == 2) {
        sleepMs(10);
        const msg = tky_str_from_cstr(job.error_msg orelse "e2e error");
        job.cont.on_err.?(job.cont.user_data, job.error_tag, msg);
    } else if (job.kind == 3) {
        var elapsed: i64 = 0;
        var cancelled = false;
        while (elapsed < job.sleep_ms) : (elapsed += 5) {
            if (tky_jni_cancel_token_is_cancelled(job.cont.cancel_token)) {
                cancelled = true;
                break;
            }
            sleepMs(5);
        }
        if (cancelled or tky_jni_cancel_token_is_cancelled(job.cont.cancel_token)) {
            job.cont.on_cancel.?(job.cont.user_data);
        } else {
            job.cont.on_ok.?(job.cont.user_data, tkyInt(1));
        }
    }
    std.c.free(job.error_msg);
    std.c.free(job);
    return null;
}

fn spawnJob(job: *E2EAsyncJob) void {
    var tid: std.c.pthread_t = undefined;
    var attr: std.c.pthread_attr_t = undefined;
    _ = std.c.pthread_attr_init(&attr);
    _ = pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
    const rc = std.c.pthread_create(&tid, &attr, e2eAsyncWorker, job);
    _ = std.c.pthread_attr_destroy(&attr);
    if (rc != .SUCCESS) {
        const msg = tky_str_from_cstr("pthread_create failed in E2E async op");
        if (job.cont.on_err) |cb| {
            cb(job.cont.user_data, TKY_BUILTIN_KOTLIN_BRIDGE_ERROR_TAG, msg);
        } else {
            tkyRelease(msg);
        }
        std.c.free(job.error_msg);
        std.c.free(job);
    }
}

fn dupJString(env: *JNIEnv, jstr: jstring) ?[*:0]u8 {
    var src: [*:0]const u8 = "";
    var utf: ?[*:0]const u8 = null;
    if (jstr != null) {
        utf = env.*.GetStringUTFChars.?(env, jstr, null);
        if (utf) |u| src = u;
    }
    const len = std.mem.len(src);
    const copy_raw = std.c.malloc(len + 1);
    if (copy_raw) |raw| {
        const copy: [*]u8 = @ptrCast(raw);
        @memcpy(copy[0 .. len + 1], src[0 .. len + 1]);
    }
    if (utf) |u| env.*.ReleaseStringUTFChars.?(env, jstr, u);
    return if (copy_raw) |raw| @ptrCast(raw) else null;
}

fn allocJob(cont: TkyJniContinuation) ?*E2EAsyncJob {
    const raw = std.c.calloc(1, @sizeOf(E2EAsyncJob)) orelse {
        const msg = tky_str_from_cstr("oom");
        cont.on_err.?(cont.user_data, TKY_BUILTIN_KOTLIN_BRIDGE_ERROR_TAG, msg);
        return null;
    };
    const job: *E2EAsyncJob = @ptrCast(@alignCast(raw));
    job.cont = cont;
    return job;
}

fn tokenFromHandle(handle: jlong) ?*TkyJniCancelToken {
    const addr: usize = @intCast(@as(u64, @bitCast(handle)));
    return if (addr == 0) null else @ptrFromInt(addr);
}

pub export fn Java_dev_tsukuyomi_e2e_E2ENative_nativeE2EAsyncAdd(
    env: ?*JNIEnv,
    cls: jclass,
    a: jlong,
    b: jlong,
    callback: jobject,
    cancel_token_handle: jlong,
) callconv(.c) void {
    _ = cls;
    const cont = tky_jni_attach_callback(env, callback, tokenFromHandle(cancel_token_handle));
    if (cont.user_data == null) return;
    const job = allocJob(cont) orelse return;
    job.kind = 0;
    job.a = a;
    job.b = b;
    spawnJob(job);
}

pub export fn Java_dev_tsukuyomi_e2e_E2ENative_nativeE2EAsyncMakeSlab(
    env: ?*JNIEnv,
    cls: jclass,
    base: jlong,
    count: jlong,
    callback: jobject,
    cancel_token_handle: jlong,
) callconv(.c) void {
    _ = cls;
    const cont = tky_jni_attach_callback(env, callback, tokenFromHandle(cancel_token_handle));
    if (cont.user_data == null) return;
    const job = allocJob(cont) orelse return;
    job.kind = 1;
    job.a = base;
    job.b = count;
    spawnJob(job);
}

pub export fn Java_dev_tsukuyomi_e2e_E2ENative_nativeE2EAsyncFail(
    env: ?*JNIEnv,
    cls: jclass,
    error_tag: jint,
    message: jstring,
    callback: jobject,
    cancel_token_handle: jlong,
) callconv(.c) void {
    _ = cls;
    const cont = tky_jni_attach_callback(env, callback, tokenFromHandle(cancel_token_handle));
    if (cont.user_data == null) return;
    const job = allocJob(cont) orelse return;
    job.kind = 2;
    job.error_tag = @bitCast(error_tag);
    job.error_msg = dupJString(env.?, message);
    spawnJob(job);
}

pub export fn Java_dev_tsukuyomi_e2e_E2ENative_nativeE2EAsyncCancellable(
    env: ?*JNIEnv,
    cls: jclass,
    sleep_ms: jlong,
    callback: jobject,
    cancel_token_handle: jlong,
) callconv(.c) void {
    _ = cls;
    const cont = tky_jni_attach_callback(env, callback, tokenFromHandle(cancel_token_handle));
    if (cont.user_data == null) return;
    const job = allocJob(cont) orelse return;
    job.kind = 3;
    job.sleep_ms = sleep_ms;
    spawnJob(job);
}

pub export fn Java_dev_tsukuyomi_e2e_E2ENative_nativeE2ECVerifyAndMutateSlab(
    env: ?*JNIEnv,
    cls: jclass,
    handle: jlong,
    idx: jlong,
    expected: jlong,
    replacement: jlong,
) callconv(.c) jboolean {
    _ = env;
    _ = cls;
    const slab = tky_jni_validate_slab_handle(handle) orelse return JNI_FALSE;
    if (idx < 0 or @as(u64, @bitCast(idx)) >= slab.len) return JNI_FALSE;
    if (slab.dataPtr()[@intCast(idx)] != expected) return JNI_FALSE;
    slab.dataPtr()[@intCast(idx)] = replacement;
    return JNI_TRUE;
}

// ---- C tky_runtime_run M:N fiber -> Kotlin suspend roundtrip ----

const FiberRoundtripCtx = struct {
    dispatcher_global: jobject = null,
    invoke_suspend_mid: jmethodID = null,
    error_code: i64 = 0,
};

var g_rt_ctx: FiberRoundtripCtx = .{};

const CancelWatchArgs = extern struct {
    awaiter: *TkyJniAwaiter,
    delay_ms: i64,
};

fn e2eCancelWatcher(arg: ?*anyopaque) callconv(.c) ?*anyopaque {
    const w: *CancelWatchArgs = @ptrCast(@alignCast(arg.?));
    sleepMs(w.delay_ms);
    tky_jni_awaiter_cancel(w.awaiter);
    std.c.free(w);
    return null;
}

const JniDispatchArgs = struct {
    handle: *TkyJniContHandle,
    mode: jint,
    ok: bool = false,
};

fn e2eJniDispatchThread(arg: ?*anyopaque) callconv(.c) ?*anyopaque {
    const d: *JniDispatchArgs = @ptrCast(@alignCast(arg.?));
    var did_attach = false;
    const vm = tky_jni_get_java_vm();
    const env = tky_jni_attach_current_thread(vm, &did_attach) orelse {
        std.debug.print("kotlin_e2e: attach_current_thread failed on dispatch pthread\n", .{});
        d.ok = false;
        return null;
    };

    const call_args = [_]jvalue{
        .{ .j = @bitCast(@as(u64, @intFromPtr(d.handle))) },
        .{ .i = d.mode },
    };
    env.*.CallVoidMethodA.?(env, g_rt_ctx.dispatcher_global, g_rt_ctx.invoke_suspend_mid, &call_args);
    const had_ex = env.*.ExceptionCheck.?(env) != JNI_FALSE;
    if (had_ex) {
        std.debug.print("kotlin_e2e: invokeSuspend threw JNI exception\n", .{});
        env.*.ExceptionDescribe.?(env);
        env.*.ExceptionClear.?(env);
    }
    tky_jni_detach_current_thread(vm, did_attach);
    d.ok = !had_ex;
    return null;
}

fn callKotlinSuspend(
    ctx: ?*TkyFiberCtx,
    mode: jint,
    cancel_after_delay: bool,
    out_status: *TkyStatus,
    out_outcome: *TkyOutcome,
) bool {
    const awaiter = tky_jni_awaiter_new(ctx) orelse return false;
    const cont = tky_jni_awaiter_continuation(awaiter);
    const handle = tky_jni_cont_handle_new(cont) orelse {
        cont.on_cancel.?(cont.user_data);
        tky_jni_awaiter_free(awaiter);
        return false;
    };

    var watcher_tid: std.c.pthread_t = undefined;
    var watcher_started = false;
    if (cancel_after_delay) {
        if (std.c.malloc(@sizeOf(CancelWatchArgs))) |raw| {
            const w: *CancelWatchArgs = @ptrCast(@alignCast(raw));
            w.* = .{ .awaiter = awaiter, .delay_ms = 25 };
            if (std.c.pthread_create(&watcher_tid, null, e2eCancelWatcher, w) == .SUCCESS) {
                watcher_started = true;
            } else {
                std.c.free(w);
            }
        }
    }

    var dispatch_args: JniDispatchArgs = .{ .handle = handle, .mode = mode };
    var dispatch_tid: std.c.pthread_t = undefined;
    if (std.c.pthread_create(&dispatch_tid, null, e2eJniDispatchThread, &dispatch_args) != .SUCCESS) {
        if (watcher_started) _ = std.c.pthread_join(watcher_tid, null);
        cont.on_cancel.?(cont.user_data);
        tky_jni_cont_handle_free(handle);
        tky_jni_awaiter_free(awaiter);
        return false;
    }
    _ = std.c.pthread_join(dispatch_tid, null);

    if (!dispatch_args.ok) {
        if (watcher_started) _ = std.c.pthread_join(watcher_tid, null);
        tky_jni_awaiter_cancel(awaiter);
        tky_jni_awaiter_free(awaiter);
        return false;
    }

    const st = tky_jni_awaiter_wait(awaiter, out_outcome);
    if (watcher_started) _ = std.c.pthread_join(watcher_tid, null);
    tky_jni_awaiter_free(awaiter);
    out_status.* = st;
    return true;
}

fn e2eFiberMain(ctx: ?*TkyFiberCtx, env: ?*const TkyEnv, out: *TkyOutcome) callconv(.c) TkyStatus {
    _ = env;
    var st: TkyStatus = .err;
    var res: TkyOutcome = .{ .value = tkyUnit() };

    // Mode 0: IntVal(1234)
    if (!callKotlinSuspend(ctx, 0, false, &st, &res) or st != .ok or
        res.value.tag != @intFromEnum(TkyTag.int) or res.value.payload.i64 != 1234)
    {
        tkyRelease(res.value);
        g_rt_ctx.error_code = 1;
        out.value = tkyInt(1);
        return .err;
    }
    tkyRelease(res.value);

    // Mode 1: StringVal("hello-from-kotlin-suspend")
    res.value = tkyUnit();
    const str_ok = callKotlinSuspend(ctx, 1, false, &st, &res) and st == .ok and
        res.value.tag == @intFromEnum(TkyTag.obj) and
        res.value.payload.obj != null and
        res.value.payload.obj.?.kind == @intFromEnum(TkyObjKind.string) and
        blk: {
            const s = tky_str_cstr(res.value) orelse break :blk false;
            break :blk std.mem.eql(u8, std.mem.span(s), "hello-from-kotlin-suspend");
        };
    tkyRelease(res.value);
    if (!str_ok) {
        g_rt_ctx.error_code = 2;
        out.value = tkyInt(2);
        return .err;
    }

    // Mode 2: SlabVal([100, 200, 300])
    res.value = tkyUnit();
    if (!callKotlinSuspend(ctx, 2, false, &st, &res) or st != .ok or
        res.value.tag != @intFromEnum(TkyTag.obj) or
        res.value.payload.obj == null or
        res.value.payload.obj.?.kind != @intFromEnum(TkyObjKind.slab))
    {
        tkyRelease(res.value);
        g_rt_ctx.error_code = 3;
        out.value = tkyInt(3);
        return .err;
    }
    const slab = tky_jni_validate_slab_handle(@bitCast(@as(u64, @intFromPtr(res.value.payload.obj))));
    const sum: i64 = if (slab) |s| (if (s.len == 3) s.dataPtr()[0] + s.dataPtr()[1] + s.dataPtr()[2] else 0) else 0;
    tkyRelease(res.value);
    if (sum != 600) {
        g_rt_ctx.error_code = 4;
        out.value = tkyInt(4);
        return .err;
    }

    // Mode 3: TkyTypedException(IO_ERROR, "disk-offline")
    res.value = tkyUnit();
    if (!callKotlinSuspend(ctx, 3, false, &st, &res) or st != .err or
        res.value.tag != @intFromEnum(TkyTag.obj) or
        res.value.payload.obj == null or
        res.value.payload.obj.?.kind != @intFromEnum(TkyObjKind.err) or
        tky_box_tag(res.value) != TKY_BUILTIN_IO_ERROR_TAG)
    {
        tkyRelease(res.value);
        g_rt_ctx.error_code = 5;
        out.value = tkyInt(5);
        return .err;
    }
    const err_msg = tky_box_get(res.value, 0);
    const msg_ok = err_msg.tag == @intFromEnum(TkyTag.obj) and
        err_msg.payload.obj != null and
        err_msg.payload.obj.?.kind == @intFromEnum(TkyObjKind.string) and
        blk: {
            const s = tky_str_cstr(err_msg) orelse break :blk false;
            break :blk std.mem.eql(u8, std.mem.span(s), "disk-offline");
        };
    tkyRelease(err_msg);
    tkyRelease(res.value);
    if (!msg_ok) {
        g_rt_ctx.error_code = 6;
        out.value = tkyInt(6);
        return .err;
    }

    // Mode 4: Cancellation from C watcher while fiber is parked
    res.value = tkyUnit();
    if (!callKotlinSuspend(ctx, 4, true, &st, &res) or st != .cancelled) {
        tkyRelease(res.value);
        g_rt_ctx.error_code = 7;
        out.value = tkyInt(7);
        return .err;
    }
    tkyRelease(res.value);

    g_rt_ctx.error_code = 0;
    out.value = tkyInt(sum);
    return .ok;
}

pub export fn Java_dev_tsukuyomi_e2e_E2ENative_nativeE2ERunFiberRoundtrip(
    env: ?*JNIEnv,
    cls: jclass,
    dispatcher: jobject,
) callconv(.c) jlong {
    _ = cls;
    const e = env orelse return -1;
    if (dispatcher == null) return -1;
    const d_cls = e.*.GetObjectClass.?(e, dispatcher);
    if (d_cls == null) return -2;
    const mid = e.*.GetMethodID.?(e, d_cls, "invokeSuspend", "(JI)V");
    e.*.DeleteLocalRef.?(e, d_cls);
    if (mid == null) return -3;
    const g_disp = e.*.NewGlobalRef.?(e, dispatcher);
    if (g_disp == null) return -4;

    g_rt_ctx = .{
        .dispatcher_global = g_disp,
        .invoke_suspend_mid = mid,
        .error_code = -5,
    };

    const rc = tky_runtime_run(e2eFiberMain);

    e.*.DeleteGlobalRef.?(e, g_disp);
    g_rt_ctx.dispatcher_global = null;
    g_rt_ctx.invoke_suspend_mid = null;

    if (rc != 0 or g_rt_ctx.error_code != 0) {
        return if (g_rt_ctx.error_code != 0) -g_rt_ctx.error_code else -100;
    }
    return 0;
}

test "tky_kotlin_e2e_ops JNI vtable layout" {
    try std.testing.expectEqual(@as(usize, 1880), @sizeOf(JNINativeInterface_));
    try std.testing.expectEqual(@as(usize, 8), @sizeOf(jvalue));
    try std.testing.expectEqual(@as(?*TkyJniCancelToken, null), tokenFromHandle(0));
}
