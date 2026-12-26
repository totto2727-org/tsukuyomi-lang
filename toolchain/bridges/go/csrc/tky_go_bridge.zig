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

pub const TKY_BUILTIN_GO_BRIDGE_ERROR_TAG: u32 = 900008;

pub const TKY_GO_STATUS_OK: u32 = 0;
pub const TKY_GO_STATUS_ERR: u32 = 1;
pub const TKY_GO_STATUS_FREED: u32 = 0xFFFF_FFFF;

pub const TKY_GO_KIND_UNIT: u32 = 0;
pub const TKY_GO_KIND_INT64: u32 = 1;
pub const TKY_GO_KIND_FLOAT64: u32 = 2;
pub const TKY_GO_KIND_BOOL: u32 = 3;
pub const TKY_GO_KIND_UTF8: u32 = 4;
pub const TKY_GO_KIND_BYTES: u32 = 5;
pub const TKY_GO_KIND_SLAB: u32 = 6;

pub const TKY_GO_SLAB_HEADER_BYTES: usize = 64;
pub const TKY_GO_SLAB_VERSION: u32 = 1;
pub const TKY_GO_SLAB_ELEM_SIZE: u64 = 8;
pub const TKY_IBSL_MAX_LEN: u64 = (std.math.maxInt(i64) - TKY_GO_SLAB_HEADER_BYTES) / TKY_GO_SLAB_ELEM_SIZE;

pub const TkyGoResult = extern struct {
    status: u32 = 0,
    payload_kind: u32 = 0,
    i64_val: i64 = 0,
    f64_val: f64 = 0,
    data_ptr: ?[*]u8 = null,
    data_len: usize = 0,
    err_code: ?[*:0]u8 = null,
    err_msg: ?[*:0]u8 = null,
};

pub const TkyGoOwnedErr = extern struct {
    code: ?[*:0]u8 = null,
    message: ?[*:0]u8 = null,
};

pub const TkyGoOwnedBuf = extern struct {
    ptr: ?[*]u8 = null,
    len: usize = 0,
};

pub const TkyGoSlabView = extern struct {
    valid: bool = false,
    data_ptr: ?[*]const i64 = null,
    len: u64 = 0,
    byte_len: u64 = 0,
    version: u32 = 0,
    elem_size: u64 = 0,
};

comptime {
    if (@sizeOf(TkyGoResult) != 56) @compileError("TkyGoResult size mismatch");
    if (@offsetOf(TkyGoResult, "status") != 0) @compileError("TkyGoResult.status offset mismatch");
    if (@offsetOf(TkyGoResult, "payload_kind") != 4) @compileError("TkyGoResult.payload_kind offset mismatch");
    if (@offsetOf(TkyGoResult, "i64_val") != 8) @compileError("TkyGoResult.i64_val offset mismatch");
    if (@offsetOf(TkyGoResult, "f64_val") != 16) @compileError("TkyGoResult.f64_val offset mismatch");
    if (@offsetOf(TkyGoResult, "data_ptr") != 24) @compileError("TkyGoResult.data_ptr offset mismatch");
    if (@offsetOf(TkyGoResult, "data_len") != 32) @compileError("TkyGoResult.data_len offset mismatch");
    if (@offsetOf(TkyGoResult, "err_code") != 40) @compileError("TkyGoResult.err_code offset mismatch");
    if (@offsetOf(TkyGoResult, "err_msg") != 48) @compileError("TkyGoResult.err_msg offset mismatch");

    if (@sizeOf(TkyGoOwnedErr) != 16) @compileError("TkyGoOwnedErr size mismatch");
    if (@offsetOf(TkyGoOwnedErr, "code") != 0) @compileError("TkyGoOwnedErr.code offset mismatch");
    if (@offsetOf(TkyGoOwnedErr, "message") != 8) @compileError("TkyGoOwnedErr.message offset mismatch");

    if (@sizeOf(TkyGoOwnedBuf) != 16) @compileError("TkyGoOwnedBuf size mismatch");
    if (@offsetOf(TkyGoOwnedBuf, "ptr") != 0) @compileError("TkyGoOwnedBuf.ptr offset mismatch");
    if (@offsetOf(TkyGoOwnedBuf, "len") != 8) @compileError("TkyGoOwnedBuf.len offset mismatch");

    if (@sizeOf(TkyGoSlabView) != 48) @compileError("TkyGoSlabView size mismatch");
    if (@offsetOf(TkyGoSlabView, "valid") != 0) @compileError("TkyGoSlabView.valid offset mismatch");
    if (@offsetOf(TkyGoSlabView, "data_ptr") != 8) @compileError("TkyGoSlabView.data_ptr offset mismatch");
    if (@offsetOf(TkyGoSlabView, "len") != 16) @compileError("TkyGoSlabView.len offset mismatch");
    if (@offsetOf(TkyGoSlabView, "byte_len") != 24) @compileError("TkyGoSlabView.byte_len offset mismatch");
    if (@offsetOf(TkyGoSlabView, "version") != 32) @compileError("TkyGoSlabView.version offset mismatch");
    if (@offsetOf(TkyGoSlabView, "elem_size") != 40) @compileError("TkyGoSlabView.elem_size offset mismatch");
}

pub const test_hooks = if (builtin.is_test) struct {
    pub var fail_alloc: bool = false;
} else struct {};

inline fn cMalloc(size: usize) ?*anyopaque {
    if (comptime builtin.is_test) {
        if (test_hooks.fail_alloc) return null;
    }
    return std.c.malloc(size);
}

inline fn cPosixMemalign(out: *?*anyopaque, alignment: usize, size: usize) c_int {
    if (comptime builtin.is_test) {
        if (test_hooks.fail_alloc) return 1;
    }
    return std.c.posix_memalign(out, alignment, size);
}

var g_alloc_count: std.atomic.Value(u64) = .init(0);
var g_free_count: std.atomic.Value(u64) = .init(0);
var g_tracked_results: std.atomic.Value(u64) = .init(0);
var g_freed_results: std.atomic.Value(u64) = .init(0);

pub fn ibslFieldsValid(magic: *const [4]u8, version: u32, count: u64, width: u64) bool {
    const max_usize_elems = (std.math.maxInt(usize) - TKY_GO_SLAB_HEADER_BYTES) / TKY_GO_SLAB_ELEM_SIZE;
    return std.mem.eql(u8, magic, "IBSL") and
        version == TKY_GO_SLAB_VERSION and
        width == TKY_GO_SLAB_ELEM_SIZE and
        count <= TKY_IBSL_MAX_LEN and
        count <= max_usize_elems;
}

pub fn ibslBytes(buf: ?[*]const u8, size: usize) ?u64 {
    const ptr = buf orelse return null;
    if (size < TKY_GO_SLAB_HEADER_BYTES) return null;
    const magic: *const [4]u8 = ptr[24..28];
    const version = std.mem.readInt(u32, ptr[28..32], .little);
    const count = std.mem.readInt(u64, ptr[32..40], .little);
    const width = std.mem.readInt(u64, ptr[40..48], .little);
    if (!ibslFieldsValid(magic, version, count, width)) return null;
    if (size != TKY_GO_SLAB_HEADER_BYTES + TKY_GO_SLAB_ELEM_SIZE * @as(usize, @intCast(count))) {
        return null;
    }
    return count;
}

pub fn allocUtf8NulCopy(src: ?[*]const u8, len: usize) ?[*]u8 {
    if (len == 0 or len == std.math.maxInt(usize)) return null;
    const src_ptr = src orelse return null;
    const raw = cMalloc(len + 1) orelse return null;
    const buf: [*]u8 = @ptrCast(raw);
    @memcpy(buf[0..len], src_ptr[0..len]);
    buf[len] = 0;
    _ = g_alloc_count.fetchAdd(1, .acq_rel);
    return buf;
}

pub fn setOwnedErr(out_err: ?*TkyGoOwnedErr, code: ?[*:0]const u8, msg: ?[*:0]const u8) void {
    const dst = out_err orelse return;
    const eff_code: [*:0]const u8 = blk: {
        if (code) |c| {
            if (c[0] != 0) break :blk c;
        }
        break :blk "GO_ERROR";
    };
    const eff_msg: [*:0]const u8 = msg orelse "";
    dst.code = tky_go_strdup(eff_code);
    dst.message = tky_go_strdup(eff_msg);
}

pub fn copyResultErr(res: ?*const TkyGoResult, out_err: ?*TkyGoOwnedErr) void {
    const r = res orelse {
        setOwnedErr(out_err, "NULL_RESULT", "TkyGoResult pointer is NULL");
        return;
    };
    setOwnedErr(out_err, r.err_code, r.err_msg);
}

inline fn zeroResult(status: u32, kind: u32) TkyGoResult {
    _ = g_tracked_results.fetchAdd(1, .acq_rel);
    return .{
        .status = status,
        .payload_kind = kind,
    };
}

// ---- C-heap allocation, copy, and IBSL v1 slab helpers ----

pub export fn tky_go_alloc_copy(src: ?[*]const u8, len: usize) callconv(.c) ?[*]u8 {
    if (len == 0) return null;
    const raw = cMalloc(len) orelse return null;
    const buf: [*]u8 = @ptrCast(raw);
    if (src) |s| {
        @memcpy(buf[0..len], s[0..len]);
    } else {
        @memset(buf[0..len], 0);
    }
    _ = g_alloc_count.fetchAdd(1, .acq_rel);
    return buf;
}

pub export fn tky_go_strdup(s: ?[*:0]const u8) callconv(.c) ?[*:0]u8 {
    const src: [*:0]const u8 = s orelse "";
    const len = std.mem.len(src);
    const raw = cMalloc(len + 1) orelse return null;
    const copy: [*]u8 = @ptrCast(raw);
    @memcpy(copy[0 .. len + 1], src[0 .. len + 1]);
    _ = g_alloc_count.fetchAdd(1, .acq_rel);
    return @ptrCast(copy);
}

pub export fn tky_go_copy_slab(elems: ?[*]const i64, count: usize, out_byte_len: ?*usize) callconv(.c) ?[*]u8 {
    if (out_byte_len) |obl| obl.* = 0;
    const max_elems = (std.math.maxInt(usize) - TKY_GO_SLAB_HEADER_BYTES) / TKY_GO_SLAB_ELEM_SIZE;
    if (count > max_elems) return null;
    const data_bytes = count * TKY_GO_SLAB_ELEM_SIZE;
    const total = TKY_GO_SLAB_HEADER_BYTES + data_bytes;
    var raw: ?*anyopaque = null;
    if (cPosixMemalign(&raw, TKY_GO_SLAB_HEADER_BYTES, total) != 0) return null;
    const raw_non_null = raw orelse return null;
    const buf: [*]u8 = @ptrCast(raw_non_null);
    @memset(buf[0..TKY_GO_SLAB_HEADER_BYTES], 0);
    @memcpy(buf[24..28], "IBSL");
    std.mem.writeInt(u32, buf[28..32], TKY_GO_SLAB_VERSION, .little);
    std.mem.writeInt(u64, buf[32..40], @as(u64, count), .little);
    std.mem.writeInt(u64, buf[40..48], TKY_GO_SLAB_ELEM_SIZE, .little);
    if (data_bytes > 0) {
        if (elems) |e| {
            const src_bytes: [*]const u8 = @ptrCast(e);
            @memcpy(buf[TKY_GO_SLAB_HEADER_BYTES..total], src_bytes[0..data_bytes]);
        } else {
            @memset(buf[TKY_GO_SLAB_HEADER_BYTES..total], 0);
        }
    }
    _ = g_alloc_count.fetchAdd(1, .acq_rel);
    if (out_byte_len) |obl| obl.* = total;
    return buf;
}

pub export fn tky_go_slab_inspect(buf: ?[*]const u8, byte_len: usize, out_view: ?*TkyGoSlabView) callconv(.c) bool {
    const view = out_view orelse return false;
    view.* = .{};
    const count = ibslBytes(buf, byte_len) orelse return false;
    const ptr = buf orelse return false;
    if (@intFromPtr(ptr) % @alignOf(i64) != 0) return false;
    view.* = .{
        .valid = true,
        .data_ptr = @ptrCast(@alignCast(ptr + TKY_GO_SLAB_HEADER_BYTES)),
        .len = count,
        .byte_len = @as(u64, byte_len),
        .version = TKY_GO_SLAB_VERSION,
        .elem_size = TKY_GO_SLAB_ELEM_SIZE,
    };
    return true;
}

pub export fn tky_go_free_buf(ptr: ?*anyopaque) callconv(.c) void {
    const p = ptr orelse return;
    std.c.free(p);
    _ = g_free_count.fetchAdd(1, .acq_rel);
}

pub export fn tky_go_owned_buf_free(buf: ?*TkyGoOwnedBuf) callconv(.c) void {
    const b = buf orelse return;
    if (b.ptr) |p| {
        tky_go_free_buf(p);
        b.ptr = null;
    }
    b.len = 0;
}

pub export fn tky_go_owned_err_free(err: ?*TkyGoOwnedErr) callconv(.c) void {
    const e = err orelse return;
    if (e.code) |c| {
        tky_go_free_buf(c);
        e.code = null;
    }
    if (e.message) |m| {
        tky_go_free_buf(m);
        e.message = null;
    }
}

// ---- Deterministic exact-once release & atomic accounting ----

pub export fn tky_go_result_track_incoming(res: ?*const TkyGoResult) callconv(.c) void {
    const r = res orelse return;
    if (r.status == TKY_GO_STATUS_FREED) return;
    var ptrs: u64 = 0;
    if (r.data_ptr != null) ptrs += 1;
    if (r.err_code != null) ptrs += 1;
    if (r.err_msg != null) ptrs += 1;
    if (ptrs > 0) {
        _ = g_alloc_count.fetchAdd(ptrs, .acq_rel);
    }
    _ = g_tracked_results.fetchAdd(1, .acq_rel);
}

pub export fn tky_go_result_free(res: ?*TkyGoResult) callconv(.c) void {
    const r = res orelse return;
    if (r.status == TKY_GO_STATUS_FREED) return;
    if (r.data_ptr) |p| {
        tky_go_free_buf(p);
        r.data_ptr = null;
    }
    r.data_len = 0;
    if (r.err_code) |c| {
        tky_go_free_buf(c);
        r.err_code = null;
    }
    if (r.err_msg) |m| {
        tky_go_free_buf(m);
        r.err_msg = null;
    }
    r.i64_val = 0;
    r.f64_val = 0.0;
    r.status = TKY_GO_STATUS_FREED;
    _ = g_freed_results.fetchAdd(1, .acq_rel);
}

pub export fn tky_go_alloc_count() callconv(.c) u64 {
    return g_alloc_count.load(.acquire);
}

pub export fn tky_go_free_count() callconv(.c) u64 {
    return g_free_count.load(.acquire);
}

pub export fn tky_go_live_allocs() callconv(.c) i64 {
    const allocs: i64 = @bitCast(g_alloc_count.load(.acquire));
    const frees: i64 = @bitCast(g_free_count.load(.acquire));
    return allocs -% frees;
}

pub export fn tky_go_tracked_results() callconv(.c) u64 {
    return g_tracked_results.load(.acquire);
}

pub export fn tky_go_freed_results() callconv(.c) u64 {
    return g_freed_results.load(.acquire);
}

pub export fn tky_go_reset_counters() callconv(.c) void {
    g_alloc_count.store(0, .release);
    g_free_count.store(0, .release);
    g_tracked_results.store(0, .release);
    g_freed_results.store(0, .release);
}

// ---- C-side envelope constructors ----

pub export fn tky_go_result_ok_unit() callconv(.c) TkyGoResult {
    return zeroResult(TKY_GO_STATUS_OK, TKY_GO_KIND_UNIT);
}

pub export fn tky_go_result_ok_i64(v: i64) callconv(.c) TkyGoResult {
    var r = zeroResult(TKY_GO_STATUS_OK, TKY_GO_KIND_INT64);
    r.i64_val = v;
    return r;
}

pub export fn tky_go_result_ok_f64(v: f64) callconv(.c) TkyGoResult {
    var r = zeroResult(TKY_GO_STATUS_OK, TKY_GO_KIND_FLOAT64);
    r.f64_val = v;
    return r;
}

pub export fn tky_go_result_ok_bool(v: bool) callconv(.c) TkyGoResult {
    var r = zeroResult(TKY_GO_STATUS_OK, TKY_GO_KIND_BOOL);
    r.i64_val = if (v) 1 else 0;
    return r;
}

pub export fn tky_go_result_ok_utf8(s: ?[*]const u8, len: usize) callconv(.c) TkyGoResult {
    var r = zeroResult(TKY_GO_STATUS_OK, TKY_GO_KIND_UTF8);
    if (s != null and len > 0) {
        r.data_ptr = tky_go_alloc_copy(s, len);
        r.data_len = if (r.data_ptr != null) len else 0;
    }
    return r;
}

pub export fn tky_go_result_ok_bytes(data: ?[*]const u8, len: usize) callconv(.c) TkyGoResult {
    var r = zeroResult(TKY_GO_STATUS_OK, TKY_GO_KIND_BYTES);
    if (data != null and len > 0) {
        r.data_ptr = tky_go_alloc_copy(data, len);
        r.data_len = if (r.data_ptr != null) len else 0;
    }
    return r;
}

pub export fn tky_go_result_ok_slab(elems: ?[*]const i64, count: usize) callconv(.c) TkyGoResult {
    var r = zeroResult(TKY_GO_STATUS_OK, TKY_GO_KIND_SLAB);
    var byte_len: usize = 0;
    const buf = tky_go_copy_slab(elems, count, &byte_len);
    r.data_ptr = buf;
    r.data_len = byte_len;
    return r;
}

pub export fn tky_go_result_err(code: ?[*:0]const u8, msg: ?[*:0]const u8) callconv(.c) TkyGoResult {
    var r = zeroResult(TKY_GO_STATUS_ERR, TKY_GO_KIND_UNIT);
    const eff_code: [*:0]const u8 = blk: {
        if (code) |c| {
            if (c[0] != 0) break :blk c;
        }
        break :blk "GO_ERROR";
    };
    const eff_msg: [*:0]const u8 = msg orelse "";
    r.err_code = tky_go_strdup(eff_code);
    r.err_msg = tky_go_strdup(eff_msg);
    return r;
}

// ---- C-shim decode helpers (copy to caller-owned outputs) ----

fn validateDecode(
    res: ?*const TkyGoResult,
    expected_kind: u32,
    mismatch_msg: [*:0]const u8,
    out_err: ?*TkyGoOwnedErr,
) ?*const TkyGoResult {
    if (out_err) |e| e.* = .{};
    const r = res orelse {
        setOwnedErr(out_err, "NULL_RESULT", "TkyGoResult pointer is NULL");
        return null;
    };
    if (r.status != TKY_GO_STATUS_OK) {
        copyResultErr(r, out_err);
        return null;
    }
    if (r.payload_kind != expected_kind) {
        setOwnedErr(out_err, "TYPE_MISMATCH", mismatch_msg);
        return null;
    }
    return r;
}

pub export fn tky_go_decode_unit(res: ?*const TkyGoResult, out_err: ?*TkyGoOwnedErr) callconv(.c) bool {
    return validateDecode(res, TKY_GO_KIND_UNIT, "expected Go UNIT payload", out_err) != null;
}

pub export fn tky_go_decode_i64(res: ?*const TkyGoResult, out_val: ?*i64, out_err: ?*TkyGoOwnedErr) callconv(.c) bool {
    const r = validateDecode(res, TKY_GO_KIND_INT64, "expected Go INT64 payload", out_err) orelse return false;
    if (out_val) |v| v.* = r.i64_val;
    return true;
}

pub export fn tky_go_decode_f64(res: ?*const TkyGoResult, out_val: ?*f64, out_err: ?*TkyGoOwnedErr) callconv(.c) bool {
    const r = validateDecode(res, TKY_GO_KIND_FLOAT64, "expected Go FLOAT64 payload", out_err) orelse return false;
    if (out_val) |v| v.* = r.f64_val;
    return true;
}

pub export fn tky_go_decode_bool(res: ?*const TkyGoResult, out_val: ?*bool, out_err: ?*TkyGoOwnedErr) callconv(.c) bool {
    const r = validateDecode(res, TKY_GO_KIND_BOOL, "expected Go BOOL payload", out_err) orelse return false;
    if (out_val) |v| v.* = r.i64_val != 0;
    return true;
}

pub export fn tky_go_decode_utf8(res: ?*const TkyGoResult, out_buf: ?*TkyGoOwnedBuf, out_err: ?*TkyGoOwnedErr) callconv(.c) bool {
    if (out_buf) |b| b.* = .{};
    const r = validateDecode(res, TKY_GO_KIND_UTF8, "expected Go UTF8 payload", out_err) orelse return false;
    if (out_buf) |b| {
        if (r.data_len > 0 and r.data_ptr != null) {
            const copy = allocUtf8NulCopy(r.data_ptr, r.data_len);
            b.ptr = copy;
            b.len = if (copy != null) r.data_len else 0;
            if (copy == null) {
                setOwnedErr(out_err, "OOM", "failed to allocate UTF-8 copy buffer");
                return false;
            }
        }
    }
    return true;
}

pub export fn tky_go_decode_bytes(res: ?*const TkyGoResult, out_buf: ?*TkyGoOwnedBuf, out_err: ?*TkyGoOwnedErr) callconv(.c) bool {
    if (out_buf) |b| b.* = .{};
    const r = validateDecode(res, TKY_GO_KIND_BYTES, "expected Go BYTES payload", out_err) orelse return false;
    if (out_buf) |b| {
        if (r.data_len > 0 and r.data_ptr != null) {
            const copy = tky_go_alloc_copy(r.data_ptr, r.data_len);
            b.ptr = copy;
            b.len = if (copy != null) r.data_len else 0;
            if (copy == null) {
                setOwnedErr(out_err, "OOM", "failed to allocate bytes copy buffer");
                return false;
            }
        }
    }
    return true;
}

pub export fn tky_go_decode_slab(res: ?*const TkyGoResult, out_buf: ?*TkyGoOwnedBuf, out_err: ?*TkyGoOwnedErr) callconv(.c) bool {
    if (out_buf) |b| b.* = .{};
    const r = validateDecode(res, TKY_GO_KIND_SLAB, "expected Go SLAB payload", out_err) orelse return false;
    var view: TkyGoSlabView = .{};
    if (!tky_go_slab_inspect(r.data_ptr, r.data_len, &view)) {
        setOwnedErr(out_err, "INVALID_SLAB", "invalid IBSL v1 slab header");
        return false;
    }
    if (out_buf) |b| {
        var copied_len: usize = 0;
        const copy = tky_go_copy_slab(@ptrCast(view.data_ptr), @intCast(view.len), &copied_len) orelse {
            setOwnedErr(out_err, "OOM", "failed to allocate IBSL slab copy");
            return false;
        };
        b.ptr = copy;
        b.len = copied_len;
    }
    return true;
}

test "TkyGo ABI layouts and IBSL helpers" {
    try std.testing.expectEqual(@as(usize, 56), @sizeOf(TkyGoResult));
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(TkyGoOwnedErr));
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(TkyGoOwnedBuf));
    try std.testing.expectEqual(@as(usize, 48), @sizeOf(TkyGoSlabView));

    var raw: [64]u8 = @splat(0);
    try std.testing.expectEqual(@as(?u64, null), ibslBytes(null, 64));
    try std.testing.expectEqual(@as(?u64, null), ibslBytes(&raw, 63));
    @memcpy(raw[24..28], "IBSL");
    std.mem.writeInt(u32, raw[28..32], 1, .little);
    try std.testing.expectEqual(@as(?u64, null), ibslBytes(&raw, 64));
    std.mem.writeInt(u64, raw[40..48], 8, .little);
    try std.testing.expectEqual(@as(?u64, 0), ibslBytes(&raw, 64));
}

test "TkyGo constructors, decode round-trip, double-free, and zero leaks" {
    tky_go_reset_counters();
    var r_unit = tky_go_result_ok_unit();
    var r_i64 = tky_go_result_ok_i64(42);
    var r_f64 = tky_go_result_ok_f64(3.5);
    var r_bool = tky_go_result_ok_bool(true);
    var r_utf8 = tky_go_result_ok_utf8("hello", 5);
    const bytes = [_]u8{ 0, 1, 0x7f, 0xff };
    var r_bytes = tky_go_result_ok_bytes(&bytes, bytes.len);
    const elems = [_]i64{ -7, 0, 42 };
    var r_slab = tky_go_result_ok_slab(&elems, elems.len);
    var r_err = tky_go_result_err("", "boom");

    var iv: i64 = 0;
    var fv: f64 = 0;
    var bv: bool = false;
    var buf: TkyGoOwnedBuf = .{};
    var err: TkyGoOwnedErr = .{};

    try std.testing.expect(tky_go_decode_unit(&r_unit, &err));
    try std.testing.expect(tky_go_decode_i64(&r_i64, &iv, &err) and iv == 42);
    try std.testing.expect(tky_go_decode_f64(&r_f64, &fv, &err) and fv == 3.5);
    try std.testing.expect(tky_go_decode_bool(&r_bool, &bv, &err) and bv);

    try std.testing.expect(tky_go_decode_utf8(&r_utf8, &buf, &err));
    try std.testing.expectEqual(@as(usize, 5), buf.len);
    try std.testing.expectEqual(@as(u8, 0), buf.ptr.?[5]);
    try std.testing.expectEqualStrings("hello", buf.ptr.?[0..5]);
    tky_go_owned_buf_free(&buf);

    try std.testing.expect(tky_go_decode_bytes(&r_bytes, &buf, &err));
    try std.testing.expectEqualSlices(u8, &bytes, buf.ptr.?[0..buf.len]);
    tky_go_owned_buf_free(&buf);

    try std.testing.expect(tky_go_decode_slab(&r_slab, &buf, &err));
    var view: TkyGoSlabView = .{};
    try std.testing.expect(tky_go_slab_inspect(buf.ptr, buf.len, &view));
    try std.testing.expectEqual(@as(u64, 3), view.len);
    try std.testing.expectEqual(@as(i64, -7), view.data_ptr.?[0]);
    try std.testing.expectEqual(@as(i64, 42), view.data_ptr.?[2]);
    tky_go_owned_buf_free(&buf);

    try std.testing.expect(!tky_go_decode_i64(&r_err, &iv, &err));
    try std.testing.expectEqualStrings("GO_ERROR", std.mem.span(err.code.?));
    try std.testing.expectEqualStrings("boom", std.mem.span(err.message.?));
    tky_go_owned_err_free(&err);

    // Idempotent double-free
    tky_go_result_free(&r_unit);
    tky_go_result_free(&r_unit);
    tky_go_result_free(&r_i64);
    tky_go_result_free(&r_f64);
    tky_go_result_free(&r_bool);
    tky_go_result_free(&r_utf8);
    tky_go_result_free(&r_utf8);
    tky_go_result_free(&r_bytes);
    tky_go_result_free(&r_slab);
    tky_go_result_free(&r_err);

    try std.testing.expectEqual(@as(i64, 0), tky_go_live_allocs());
    try std.testing.expectEqual(tky_go_alloc_count(), tky_go_free_count());
    try std.testing.expectEqual(tky_go_tracked_results(), tky_go_freed_results());
}
