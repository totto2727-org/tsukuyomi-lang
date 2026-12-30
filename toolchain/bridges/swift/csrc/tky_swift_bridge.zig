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

pub const TKY_BUILTIN_SWIFT_BRIDGE_ERROR_TAG: u32 = 900005;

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

pub const TkySwiftSlabInfo = extern struct {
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

pub const TkySwiftOnOkFn = *const fn (?*anyopaque, TkyVal) callconv(.c) void;
pub const TkySwiftOnErrFn = *const fn (?*anyopaque, u32, TkyVal) callconv(.c) void;
pub const TkySwiftOnCancelFn = *const fn (?*anyopaque) callconv(.c) void;

pub const TkySwiftContinuation = extern struct {
    user_data: ?*anyopaque = null,
    on_ok: ?TkySwiftOnOkFn = null,
    on_err: ?TkySwiftOnErrFn = null,
    on_cancel: ?TkySwiftOnCancelFn = null,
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

comptime {
    if (@sizeOf(TkyObjMeta) != 16) @compileError("TkyObjMeta size mismatch");
    if (@sizeOf(TkyObjHeader) != 24) @compileError("TkyObjHeader size mismatch");
    if (@offsetOf(TkyObjHeader, "kind") != 8) @compileError("TkyObjHeader.kind offset mismatch");
    if (@offsetOf(TkyObjHeader, "tag") != 12) @compileError("TkyObjHeader.tag offset mismatch");
    if (@offsetOf(TkyObjHeader, "drop_fn") != 16) @compileError("TkyObjHeader.drop_fn offset mismatch");
    if (@sizeOf(TkyVal) != 16) @compileError("TkyVal size mismatch");
    if (@offsetOf(TkyVal, "payload") != 8) @compileError("TkyVal.payload offset mismatch");
    if (@sizeOf(TkySlab) != 64) @compileError("TkySlab size mismatch");
    if (@alignOf(TkySlab) != 64) @compileError("TkySlab align mismatch");
    if (@offsetOf(TkySlab, "magic") != 24) @compileError("TkySlab.magic offset mismatch");
    if (@offsetOf(TkySlab, "version") != 28) @compileError("TkySlab.version offset mismatch");
    if (@offsetOf(TkySlab, "len") != 32) @compileError("TkySlab.len offset mismatch");
    if (@offsetOf(TkySlab, "elem_size") != 40) @compileError("TkySlab.elem_size offset mismatch");
    if (@sizeOf(TkyOutcome) != 16) @compileError("TkyOutcome size mismatch");
    if (@sizeOf(TkyFiberCtx) != 32) @compileError("TkyFiberCtx size mismatch");
    if (@offsetOf(TkyFiberCtx, "cancelled") != 4) @compileError("TkyFiberCtx.cancelled offset mismatch");
    if (@offsetOf(TkyFiberCtx, "worker_id") != 8) @compileError("TkyFiberCtx.worker_id offset mismatch");
    if (@offsetOf(TkyFiberCtx, "cancel_mask_depth") != 12) @compileError("TkyFiberCtx.cancel_mask_depth offset mismatch");
    if (@offsetOf(TkyFiberCtx, "fiber") != 16) @compileError("TkyFiberCtx.fiber offset mismatch");
    if (@offsetOf(TkyFiberCtx, "fuel") != 24) @compileError("TkyFiberCtx.fuel offset mismatch");
    if (@sizeOf(TkySwiftSlabInfo) != 72) @compileError("TkySwiftSlabInfo size mismatch");
    if (@offsetOf(TkySwiftSlabInfo, "raw_base") != 8) @compileError("TkySwiftSlabInfo.raw_base offset mismatch");
    if (@offsetOf(TkySwiftSlabInfo, "data_ptr") != 16) @compileError("TkySwiftSlabInfo.data_ptr offset mismatch");
    if (@offsetOf(TkySwiftSlabInfo, "len") != 24) @compileError("TkySwiftSlabInfo.len offset mismatch");
    if (@offsetOf(TkySwiftSlabInfo, "byte_len") != 32) @compileError("TkySwiftSlabInfo.byte_len offset mismatch");
    if (@offsetOf(TkySwiftSlabInfo, "elem_size") != 40) @compileError("TkySwiftSlabInfo.elem_size offset mismatch");
    if (@offsetOf(TkySwiftSlabInfo, "version") != 48) @compileError("TkySwiftSlabInfo.version offset mismatch");
    if (@offsetOf(TkySwiftSlabInfo, "raw_addr") != 56) @compileError("TkySwiftSlabInfo.raw_addr offset mismatch");
    if (@offsetOf(TkySwiftSlabInfo, "data_addr") != 64) @compileError("TkySwiftSlabInfo.data_addr offset mismatch");
    if (@sizeOf(TkySwiftContinuation) != 40) @compileError("TkySwiftContinuation size mismatch");
    if (@offsetOf(TkySwiftContinuation, "on_ok") != 8) @compileError("TkySwiftContinuation.on_ok offset mismatch");
    if (@offsetOf(TkySwiftContinuation, "on_err") != 16) @compileError("TkySwiftContinuation.on_err offset mismatch");
    if (@offsetOf(TkySwiftContinuation, "on_cancel") != 24) @compileError("TkySwiftContinuation.on_cancel offset mismatch");
    if (@offsetOf(TkySwiftContinuation, "cancel_token") != 32) @compileError("TkySwiftContinuation.cancel_token offset mismatch");
}

// External symbols from libtky_rt.a
extern "c" fn tky_obj_drop_slow(obj: *TkyObjHeader) void;
extern "c" fn tky_live_allocations() i64;
extern "c" fn tky_str_new(data: [*]const u8, len: usize) TkyVal;
extern "c" fn tky_str_cstr(v: TkyVal) ?[*:0]const u8;
extern "c" fn tky_str_len(v: TkyVal) usize;
extern "c" fn tky_box_new(kind: u32, tag: u32, nfields: u32, fields: ?[*]const TkyVal) TkyVal;
extern "c" fn tky_box_tag(v: TkyVal) u32;
extern "c" fn tky_box_len(v: TkyVal) u32;
extern "c" fn tky_box_get(v: TkyVal, idx: u32) TkyVal;
extern "c" fn tky_slab_from_i64_slice(data: ?[*]const i64, len: u64) TkyVal;
extern "c" fn tky_deferred_make() TkyVal;
extern "c" fn tky_deferred_succeed(deferred: TkyVal, val: TkyVal) bool;
extern "c" fn tky_deferred_await(ctx: ?*TkyFiberCtx, deferred: TkyVal, out: *TkyOutcome) TkyStatus;
extern "c" fn tky_promote_shared_val(v: TkyVal) void;
pub const TkySwiftMainThreadFn = *const fn (?*anyopaque) callconv(.c) void;
extern "c" fn tky_rt_run_on_main_thread(func: ?TkySwiftMainThreadFn, arg: ?*anyopaque) c_int;
extern "c" fn tky_rt_is_os_main_thread() bool;

extern "c" fn pthread_mutex_init(mu: *std.c.pthread_mutex_t, attr: ?*const anyopaque) c_int;
extern "c" fn pthread_cond_init(cv: *std.c.pthread_cond_t, attr: ?*const anyopaque) c_int;

pub const test_hooks = if (builtin.is_test) struct {
    pub var fail_countdown: i32 = 0;

    pub fn consumeFailure() bool {
        if (fail_countdown <= 0) return false;
        fail_countdown -= 1;
        return fail_countdown == 0;
    }
} else struct {};

inline fn cCalloc(n: usize, size: usize) ?*anyopaque {
    if (comptime builtin.is_test) {
        if (test_hooks.consumeFailure()) return null;
    }
    return std.c.calloc(n, size);
}

inline fn cMutexInit(mu: *std.c.pthread_mutex_t) c_int {
    if (comptime builtin.is_test) {
        if (test_hooks.consumeFailure()) return 1;
    }
    return pthread_mutex_init(mu, null);
}

inline fn cCondInit(cv: *std.c.pthread_cond_t) c_int {
    if (comptime builtin.is_test) {
        if (test_hooks.consumeFailure()) return 1;
    }
    return pthread_cond_init(cv, null);
}

inline fn tkyUnit() TkyVal {
    return .{ .tag = @intFromEnum(TkyTag.unit), .payload = .{ .i64 = 0 } };
}

inline fn tkyInt(x: i64) TkyVal {
    return .{ .tag = @intFromEnum(TkyTag.int), .payload = .{ .i64 = x } };
}

inline fn tkyBool(b: bool) TkyVal {
    return .{ .tag = @intFromEnum(TkyTag.bool_), .payload = .{ .i64 = @intFromBool(b) } };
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

inline fn tkyIsUniqueObj(obj: ?*const TkyObjHeader) bool {
    const o = obj orelse return false;
    const sh = tkyObjMeta(o).shared;
    if (sh == TKY_SHARED_LOCAL) return o.rc == 1;
    if (sh == TKY_SHARED_ATOMIC) {
        return @atomicLoad(u64, &o.rc, .acquire) == 1;
    }
    return false;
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

inline fn tkyIsUnique(v: TkyVal) bool {
    if (v.tag == @intFromEnum(TkyTag.obj)) {
        return tkyIsUniqueObj(v.payload.obj);
    }
    return false;
}

pub fn ibslFieldsValid(magic: *const [4]u8, version: u32, count: u64, width: u64) bool {
    const max_usize_elems = (std.math.maxInt(usize) - TKY_IBSL_HEADER_BYTES) / 8;
    return std.mem.eql(u8, magic, "IBSL") and
        version == 1 and
        width == 8 and
        count <= TKY_IBSL_MAX_LEN and
        count <= max_usize_elems;
}

pub fn foreignSlab(ptr: ?*anyopaque) ?*TkySlab {
    const p = ptr orelse return null;
    if (@intFromPtr(p) % 64 != 0) return null;
    const s: *TkySlab = @ptrCast(@alignCast(p));
    if (s.hdr.kind != @intFromEnum(TkyObjKind.slab)) return null;
    if (@atomicLoad(u64, &s.hdr.rc, .acquire) == 0) return null;
    if (@intFromPtr(s.dataPtr()) % 64 != 0) return null;
    if (!ibslFieldsValid(&s.magic, s.version, s.len, s.elem_size)) return null;
    return s;
}

pub fn cancelTokenInit(ctx: ?*TkyFiberCtx) ?*TkyForeignCancelToken {
    const raw = cCalloc(1, @sizeOf(TkyForeignCancelToken)) orelse return null;
    const token: *TkyForeignCancelToken = @ptrCast(@alignCast(raw));
    token.refs = .init(1);
    token.cancelled = .init(false);
    if (cMutexInit(&token.mu) != 0) {
        std.c.free(token);
        return null;
    }
    token.fiber_ctx = ctx;
    return token;
}

pub fn cancelTokenDetachFiber(token: ?*TkyForeignCancelToken, mark_cancelled: bool) void {
    const tok = token orelse return;
    _ = std.c.pthread_mutex_lock(&tok.mu);
    if (mark_cancelled) {
        tok.cancelled.store(true, .release);
    }
    tok.fiber_ctx = null;
    _ = std.c.pthread_mutex_unlock(&tok.mu);
}

pub fn awaiterFinish(awaiter: ?*TkyForeignAwaiter, status: TkyStatus, error_tag: u32, value: TkyVal) void {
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
        tky_swift_cancel_token_cancel(aw.cancel_token);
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

    tky_swift_cancel_token_free(aw.cancel_token);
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

fn foreignAwaiterOnErr(user_data: ?*anyopaque, error_tag: u32, error_val: TkyVal) callconv(.c) void {
    const aw: ?*TkyForeignAwaiter = if (user_data) |p| @ptrCast(@alignCast(p)) else null;
    awaiterFinish(aw, .err, error_tag, error_val);
    awaiterCallbackDone(aw);
}

fn foreignAwaiterOnCancel(user_data: ?*anyopaque) callconv(.c) void {
    const aw: ?*TkyForeignAwaiter = if (user_data) |p| @ptrCast(@alignCast(p)) else null;
    awaiterFinish(aw, .cancelled, 0, tkyUnit());
    awaiterCallbackDone(aw);
}

// ---- Perceus RC & Allocation Tracking ----

pub export fn tky_swift_retain(v: TkyVal) callconv(.c) TkyVal {
    tky_promote_shared_val(v);
    return tkyRetain(v);
}

pub export fn tky_swift_release(v: TkyVal) callconv(.c) void {
    tkyRelease(v);
}

pub export fn tky_swift_is_unique(v: TkyVal) callconv(.c) bool {
    return tkyIsUnique(v);
}

pub export fn tky_swift_live_allocations() callconv(.c) i64 {
    return tky_live_allocations();
}

pub export fn tky_swift_slab_rc(slab_val: TkyVal) callconv(.c) u64 {
    if (slab_val.tag == @intFromEnum(TkyTag.obj)) {
        if (slab_val.payload.obj) |obj| {
            if (obj.kind == @intFromEnum(TkyObjKind.slab)) {
                return @atomicLoad(u64, &obj.rc, .acquire);
            }
        }
    }
    return 0;
}

// ---- Values / Strings / Errors ----

pub export fn tky_swift_val_unit() callconv(.c) TkyVal {
    return tkyUnit();
}

pub export fn tky_swift_val_int(x: i64) callconv(.c) TkyVal {
    return tkyInt(x);
}

pub export fn tky_swift_val_bool(b: bool) callconv(.c) TkyVal {
    return tkyBool(b);
}

pub export fn tky_swift_val_as_int(v: TkyVal) callconv(.c) i64 {
    if (v.tag == @intFromEnum(TkyTag.int)) return v.payload.i64;
    return 0;
}

pub export fn tky_swift_val_as_bool(v: TkyVal) callconv(.c) bool {
    if (v.tag == @intFromEnum(TkyTag.bool_)) return v.payload.b;
    return false;
}

pub export fn tky_swift_str_from_utf8(data: ?[*]const u8, len: usize) callconv(.c) TkyVal {
    const s = if (data) |ptr| (if (len == 0) tky_str_new("", 0) else tky_str_new(ptr, len)) else tky_str_new("", 0);
    tky_promote_shared_val(s);
    return s;
}

pub export fn tky_swift_str_cstr(v: TkyVal) callconv(.c) ?[*:0]const u8 {
    return tky_str_cstr(v);
}

pub export fn tky_swift_str_len(v: TkyVal) callconv(.c) usize {
    return tky_str_len(v);
}

pub export fn tky_swift_error_new(tag: u32, msg: ?[*]const u8, len: usize) callconv(.c) TkyVal {
    const msg_val = tky_swift_str_from_utf8(msg, len);
    const err = tky_box_new(@intFromEnum(TkyObjKind.err), tag, 1, @ptrCast(&msg_val));
    tkyRelease(msg_val);
    tky_promote_shared_val(err);
    return err;
}

pub export fn tky_swift_error_read(err_val: TkyVal, out_tag: ?*u32, out_msg_val: ?*TkyVal) callconv(.c) bool {
    if (out_tag) |t| t.* = 0;
    if (out_msg_val) |m| m.* = tkyUnit();
    if (err_val.tag != @intFromEnum(TkyTag.obj)) return false;
    const obj = err_val.payload.obj orelse return false;
    if (obj.kind != @intFromEnum(TkyObjKind.err)) return false;
    if (out_tag) |t| t.* = tky_box_tag(err_val);
    if (out_msg_val) |m| {
        if (tky_box_len(err_val) >= 1) {
            const msg = tky_box_get(err_val, 0);
            tky_promote_shared_val(msg);
            m.* = msg;
        }
    }
    return true;
}

// ---- Zero-Copy IBSL v1 Slab ----

pub export fn tky_swift_slab_alloc(len: u64) callconv(.c) TkyVal {
    const s = tky_slab_from_i64_slice(null, len);
    tky_promote_shared_val(s);
    return s;
}

pub export fn tky_swift_slab_from_i64(data: ?[*]const i64, len: u64) callconv(.c) TkyVal {
    const s = tky_slab_from_i64_slice(data, len);
    tky_promote_shared_val(s);
    return s;
}

pub export fn tky_swift_slab_inspect(slab_val: TkyVal, out_info: ?*TkySwiftSlabInfo) callconv(.c) bool {
    const info = out_info orelse return false;
    info.* = .{};
    const slab = if (slab_val.tag == @intFromEnum(TkyTag.obj)) foreignSlab(slab_val.payload.obj) else null;
    const s = slab orelse return false;
    const raw_addr = @intFromPtr(s);
    const data_ptr = s.dataPtr();
    info.* = .{
        .valid = true,
        .raw_base = @ptrCast(s),
        .data_ptr = data_ptr,
        .len = s.len,
        .byte_len = s.len * @sizeOf(i64),
        .elem_size = s.elem_size,
        .version = s.version,
        .raw_addr = raw_addr,
        .data_addr = @intFromPtr(data_ptr),
    };
    return true;
}

// ---- Bidirectional Continuation & Cancellation C-ABI ----

pub export fn tky_swift_cancel_token_new() callconv(.c) ?*TkyForeignCancelToken {
    return cancelTokenInit(null);
}

pub export fn tky_swift_cancel_token_from_fiber(ctx: ?*TkyFiberCtx) callconv(.c) ?*TkyForeignCancelToken {
    return cancelTokenInit(ctx);
}

pub export fn tky_swift_cancel_token_cancel(token: ?*TkyForeignCancelToken) callconv(.c) void {
    const tok = token orelse return;
    tok.cancelled.store(true, .release);
}

pub export fn tky_swift_cancel_token_is_cancelled(token: ?*const TkyForeignCancelToken) callconv(.c) bool {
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

pub export fn tky_swift_cancel_token_free(token: ?*TkyForeignCancelToken) callconv(.c) void {
    const tok = token orelse return;
    if (tok.refs.fetchSub(1, .seq_cst) != 1) return;
    _ = std.c.pthread_mutex_destroy(&tok.mu);
    std.c.free(tok);
}

pub export fn tky_swift_awaiter_new(ctx: ?*TkyFiberCtx) callconv(.c) ?*TkyForeignAwaiter {
    const raw = cCalloc(1, @sizeOf(TkyForeignAwaiter)) orelse return null;
    const aw: *TkyForeignAwaiter = @ptrCast(@alignCast(raw));
    const tok = cancelTokenInit(ctx) orelse {
        std.c.free(aw);
        return null;
    };
    if (cMutexInit(&aw.mu) != 0) {
        tky_swift_cancel_token_free(tok);
        std.c.free(aw);
        return null;
    }
    if (cCondInit(&aw.cv) != 0) {
        _ = std.c.pthread_mutex_destroy(&aw.mu);
        tky_swift_cancel_token_free(tok);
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

pub export fn tky_swift_awaiter_wait(awaiter: ?*TkyForeignAwaiter, out: ?*TkyOutcome) callconv(.c) TkyStatus {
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

pub export fn tky_swift_awaiter_cancel(awaiter: ?*TkyForeignAwaiter) callconv(.c) void {
    const aw = awaiter orelse return;
    _ = aw.refs.fetchAdd(1, .monotonic);
    defer awaiterRelease(aw);
    tky_swift_cancel_token_cancel(aw.cancel_token);
    awaiterFinish(aw, .cancelled, 0, tkyUnit());
}

pub export fn tky_swift_awaiter_free(awaiter: ?*TkyForeignAwaiter) callconv(.c) void {
    const aw = awaiter orelse return;
    cancelTokenDetachFiber(aw.cancel_token, true);
    awaiterRelease(aw);
}

pub export fn tky_swift_awaiter_continuation(awaiter: ?*TkyForeignAwaiter) callconv(.c) TkySwiftContinuation {
    if (awaiter) |aw| {
        if (!aw.callback_pending.swap(true, .seq_cst)) {
            _ = aw.refs.fetchAdd(1, .monotonic);
        }
    }
    return .{
        .user_data = awaiter,
        .on_ok = foreignAwaiterOnOk,
        .on_err = foreignAwaiterOnErr,
        .on_cancel = foreignAwaiterOnCancel,
        .cancel_token = if (awaiter) |aw| aw.cancel_token else null,
    };
}

// ---- OS Thread-0 Main-Thread Trampoline ----

pub export fn tky_swift_run_on_main_thread(func: ?TkySwiftMainThreadFn, arg: ?*anyopaque) callconv(.c) c_int {
    return tky_rt_run_on_main_thread(func, arg);
}

pub export fn tky_swift_is_main_thread() callconv(.c) bool {
    return tky_rt_is_os_main_thread();
}

test "TkySwift ABI layouts, values, cancel token, and IBSL helpers" {
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(TkyObjMeta));
    try std.testing.expectEqual(@as(usize, 24), @sizeOf(TkyObjHeader));
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(TkyVal));
    try std.testing.expectEqual(@as(usize, 64), @sizeOf(TkySlab));
    try std.testing.expectEqual(@as(usize, 64), @alignOf(TkySlab));
    try std.testing.expectEqual(@as(usize, 32), @sizeOf(TkyFiberCtx));
    try std.testing.expectEqual(@as(usize, 72), @sizeOf(TkySwiftSlabInfo));
    try std.testing.expectEqual(@as(usize, 40), @sizeOf(TkySwiftContinuation));

    const u = tky_swift_val_unit();
    try std.testing.expectEqual(@as(i64, 0), tky_swift_val_as_int(u));
    try std.testing.expect(!tky_swift_val_as_bool(u));
    try std.testing.expectEqual(@as(i64, -123), tky_swift_val_as_int(tky_swift_val_int(-123)));
    try std.testing.expect(tky_swift_val_as_bool(tky_swift_val_bool(true)));

    try std.testing.expect(ibslFieldsValid("IBSL", 1, 0, 8));
    try std.testing.expect(!ibslFieldsValid("XXXX", 1, 0, 8));
    try std.testing.expect(!ibslFieldsValid("IBSL", 2, 0, 8));
    try std.testing.expect(!ibslFieldsValid("IBSL", 1, 0, 4));

    var ctx: TkyFiberCtx = .{};
    const tok = tky_swift_cancel_token_from_fiber(&ctx) orelse return error.OutOfMemory;
    defer tky_swift_cancel_token_free(tok);
    try std.testing.expect(!tky_swift_cancel_token_is_cancelled(tok));
    @atomicStore(u32, &ctx.cancelled, 1, .release);
    try std.testing.expect(tky_swift_cancel_token_is_cancelled(tok));
    @atomicStore(u32, &ctx.cancel_mask_depth, 1, .release);
    try std.testing.expect(!tky_swift_cancel_token_is_cancelled(tok));
    tky_swift_cancel_token_cancel(tok);
    try std.testing.expect(tky_swift_cancel_token_is_cancelled(tok));

    try std.testing.expectEqual(TkyStatus.cancelled, tky_swift_awaiter_wait(null, null));
    const cont = tky_swift_awaiter_continuation(null);
    try std.testing.expect(cont.user_data == null);
    try std.testing.expect(cont.on_ok != null);
}

fn swiftRetainReleaseWorker(arg: ?*anyopaque) callconv(.c) ?*anyopaque {
    const val_ptr: *const TkyVal = @ptrCast(@alignCast(arg.?));
    const v = val_ptr.*;
    var i: usize = 0;
    while (i < 10_000) : (i += 1) {
        const copy = tky_swift_retain(v);
        tky_swift_release(copy);
    }
    return null;
}

test "TkySwift promotes local objects to atomic RC before cross-thread sharing" {
    const base = tky_live_allocations();

    const local_str = tky_str_new("local", 5);
    try std.testing.expectEqual(TKY_SHARED_LOCAL, tkyObjMeta(local_str.payload.obj.?).shared);
    const retained = tky_swift_retain(local_str);
    try std.testing.expectEqual(TKY_SHARED_ATOMIC, tkyObjMeta(local_str.payload.obj.?).shared);

    var threads: [4]std.c.pthread_t = undefined;
    for (&threads) |*t| {
        try std.testing.expectEqual(std.c.E.SUCCESS, std.c.pthread_create(t, null, swiftRetainReleaseWorker, @constCast(&local_str)));
    }
    for (threads) |t| {
        try std.testing.expectEqual(std.c.E.SUCCESS, std.c.pthread_join(t, null));
    }
    tky_swift_release(retained);
    tky_swift_release(local_str);

    const bridge_str = tky_swift_str_from_utf8("bridge", 6);
    try std.testing.expectEqual(TKY_SHARED_ATOMIC, tkyObjMeta(bridge_str.payload.obj.?).shared);
    tky_swift_release(bridge_str);

    const err_val = tky_swift_error_new(123, "boom", 4);
    try std.testing.expectEqual(TKY_SHARED_ATOMIC, tkyObjMeta(err_val.payload.obj.?).shared);
    var out_tag: u32 = 0;
    var out_msg = tkyUnit();
    try std.testing.expect(tky_swift_error_read(err_val, &out_tag, &out_msg));
    try std.testing.expectEqual(TKY_SHARED_ATOMIC, tkyObjMeta(out_msg.payload.obj.?).shared);
    tky_swift_release(out_msg);
    tky_swift_release(err_val);

    const aw = tky_swift_awaiter_new(null) orelse return error.OutOfMemory;
    const aw_res = tky_str_new("done", 4);
    try std.testing.expectEqual(TKY_SHARED_LOCAL, tkyObjMeta(aw_res.payload.obj.?).shared);
    awaiterFinish(aw, .ok, 0, aw_res);
    try std.testing.expectEqual(TKY_SHARED_ATOMIC, tkyObjMeta(aw_res.payload.obj.?).shared);
    var outcome: TkyOutcome = .{};
    try std.testing.expectEqual(TkyStatus.ok, tky_swift_awaiter_wait(aw, &outcome));
    tky_swift_release(outcome.value);
    tky_swift_awaiter_free(aw);

    try std.testing.expectEqual(base, tky_live_allocations());
}

test "TkySwift cancel token detach marks cancelled under mutex" {
    var ctx: TkyFiberCtx = .{};
    const tok = tky_swift_cancel_token_from_fiber(&ctx) orelse return error.OutOfMemory;
    defer tky_swift_cancel_token_free(tok);
    try std.testing.expect(!tky_swift_cancel_token_is_cancelled(tok));
    cancelTokenDetachFiber(tok, true);
    try std.testing.expect(tky_swift_cancel_token_is_cancelled(tok));
}
