const std = @import("std");

const TkyStatus = enum(c_uint) { ok = 0, err = 1, cancelled = 2, exit = 3 };
const TkyObjHeader = extern struct {
    rc: u64 = 0,
    kind: u32 = 0,
    tag: u32 = 0,
    drop_fn: ?*const anyopaque = null,
};
const TkyVal = extern struct {
    tag: u32 = 0,
    _pad: u32 = 0,
    payload: extern union { i64: i64, obj: ?*TkyObjHeader } = .{ .i64 = 0 },
};
const TkySlab = extern struct {
    hdr: TkyObjHeader align(64) = .{},
    magic: [4]u8 = @splat(0),
    version: u32 = 0,
    len: u64 = 0,
    elem_size: u64 = 0,
    _pad: [16]u8 = @splat(0),
};
const TkyOutcome = extern struct { value: TkyVal = .{} };
const TkyGoSlabView = extern struct {
    valid: bool = false,
    data_ptr: ?[*]const i64 = null,
    len: u64 = 0,
    byte_len: u64 = 0,
    version: u32 = 0,
    elem_size: u64 = 0,
};
const TkySwiftSlabInfo = extern struct {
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
const TkyContinuation = extern struct {
    user_data: ?*anyopaque = null,
    on_ok: ?*const fn (?*anyopaque, TkyVal) callconv(.c) void = null,
    on_err: ?*const fn (?*anyopaque, u32, TkyVal) callconv(.c) void = null,
    on_cancel: ?*const fn (?*anyopaque) callconv(.c) void = null,
    cancel_token: ?*anyopaque = null,
};

extern "c" fn tky_live_allocations() i64;
extern "c" fn tky_str_from_cstr(s: [*:0]const u8) TkyVal;
extern "c" fn tky_swift_val_int(x: i64) TkyVal;
extern "c" fn tky_swift_release(v: TkyVal) void;
extern "c" fn tky_swift_slab_from_i64(data: ?[*]const i64, len: u64) TkyVal;
extern "c" fn tky_swift_slab_inspect(v: TkyVal, out: *TkySwiftSlabInfo) bool;
extern "c" fn tky_swift_awaiter_new(ctx: ?*anyopaque) ?*anyopaque;
extern "c" fn tky_swift_awaiter_continuation(a: ?*anyopaque) TkyContinuation;
extern "c" fn tky_swift_awaiter_cancel(a: ?*anyopaque) void;
extern "c" fn tky_swift_awaiter_wait(a: ?*anyopaque, out: ?*TkyOutcome) TkyStatus;
extern "c" fn tky_swift_awaiter_free(a: ?*anyopaque) void;
extern "c" fn tky_jni_awaiter_new(ctx: ?*anyopaque) ?*anyopaque;
extern "c" fn tky_jni_awaiter_continuation(a: ?*anyopaque) TkyContinuation;
extern "c" fn tky_jni_awaiter_cancel(a: ?*anyopaque) void;
extern "c" fn tky_jni_awaiter_wait(a: ?*anyopaque, out: ?*TkyOutcome) TkyStatus;
extern "c" fn tky_jni_awaiter_free(a: ?*anyopaque) void;
extern "c" fn tky_jni_validate_slab_handle(handle: i64) ?*TkySlab;
extern "c" fn tky_go_copy_slab(elems: ?[*]const i64, count: usize, out_byte_len: *usize) ?[*]u8;
extern "c" fn tky_go_slab_inspect(buf: ?[*]const u8, byte_len: usize, out: *TkyGoSlabView) bool;
extern "c" fn tky_go_free_buf(ptr: ?*anyopaque) void;
extern "c" fn scanf(fmt: [*:0]const u8, ...) c_int;

fn replay(trace: []const u8, winner: c_int, jni: bool) !void {
    const baseline = tky_live_allocations();
    const a = (if (jni) tky_jni_awaiter_new(null) else tky_swift_awaiter_new(null)) orelse return error.OutOfMemory;
    const c = if (jni) tky_jni_awaiter_continuation(a) else tky_swift_awaiter_continuation(a);
    for (trace) |ch| {
        if (ch == 's') c.on_ok.?(a, tky_swift_val_int(42));
        if (ch == 'f') c.on_err.?(a, 123, tky_str_from_cstr("failed"));
        if (ch == 'c') {
            if (jni) tky_jni_awaiter_cancel(a) else tky_swift_awaiter_cancel(a);
        }
        if (ch == 'w') {
            var out: TkyOutcome = .{};
            const st = if (jni) tky_jni_awaiter_wait(a, &out) else tky_swift_awaiter_wait(a, &out);
            try std.testing.expectEqual(@as(c_int, winner - 1), @as(c_int, @intCast(@intFromEnum(st))));
            if (winner == 1) try std.testing.expectEqual(@as(i64, 42), out.value.payload.i64);
            if (winner == 2 and jni) try std.testing.expectEqual(@as(u32, 123), out.value.payload.obj.?.tag);
            tky_swift_release(out.value);
        }
    }
    if (std.mem.indexOfScalar(u8, trace, 'w') == null) {
        const st = if (jni) tky_jni_awaiter_wait(a, null) else tky_swift_awaiter_wait(a, null);
        try std.testing.expectEqual(@as(c_int, winner - 1), @as(c_int, @intCast(@intFromEnum(st))));
    }
    if (jni) tky_jni_awaiter_free(a) else tky_swift_awaiter_free(a);
    if (std.mem.indexOfAny(u8, trace, "sf") == null) c.on_cancel.?(a);
    try std.testing.expectEqual(baseline, tky_live_allocations());
}

fn checkSlabs() !void {
    const x: i64 = -17;
    var size: usize = 0;
    const bytes = tky_go_copy_slab(@ptrCast(&x), 1, &size) orelse return error.OutOfMemory;
    defer tky_go_free_buf(bytes);
    var view: TkyGoSlabView = .{};
    try std.testing.expect(tky_go_slab_inspect(bytes, size, &view));
    try std.testing.expectEqual(@as(u64, 1), view.len);
    try std.testing.expectEqual(x, view.data_ptr.?[0]);
    try std.testing.expect(!tky_go_slab_inspect(bytes, size - 1, &view));
    try std.testing.expect(!tky_go_slab_inspect(bytes, 63, &view));
    bytes[39] = 255;
    try std.testing.expect(!tky_go_slab_inspect(bytes, size, &view));

    const v = tky_swift_slab_from_i64(@ptrCast(&x), 1);
    defer tky_swift_release(v);
    var info: TkySwiftSlabInfo = .{};
    const handle: i64 = @bitCast(@as(u64, @intFromPtr(v.payload.obj)));
    try std.testing.expect(tky_swift_slab_inspect(v, &info));
    const slab: *TkySlab = @ptrCast(@alignCast(v.payload.obj.?));
    try std.testing.expectEqual(@as(?*TkySlab, slab), tky_jni_validate_slab_handle(handle));
    try std.testing.expectEqual(@as(?*TkySlab, null), tky_jni_validate_slab_handle(handle + 1));
    try std.testing.expect(!tky_swift_slab_inspect(.{}, &info));
    slab.version += 1;
    try std.testing.expect(!tky_swift_slab_inspect(v, &info));
    try std.testing.expectEqual(@as(?*TkySlab, null), tky_jni_validate_slab_handle(handle));
    slab.version -= 1;
}

pub fn main() callconv(.c) c_int {
    checkSlabs() catch return 1;
    var trace_buf: [16]u8 = undefined;
    var winner: c_int = 0;
    while (scanf("%15s %d", &trace_buf, &winner) == 2) {
        const trace = std.mem.sliceTo(&trace_buf, 0);
        replay(trace, winner, false) catch return 1;
        replay(trace, winner, true) catch return 1;
    }
    return 0;
}

comptime {
    if (!@import("builtin").is_test) {
        @export(&main, .{ .name = "main" });
    }
}

test "cross-bridge slab validation and representative replay" {
    try checkSlabs();
    try replay("sw", 1, false);
    try replay("sw", 1, true);
    try replay("fw", 2, false);
    try replay("fw", 2, true);
    try replay("cw", 3, false);
    try replay("cw", 3, true);
}
