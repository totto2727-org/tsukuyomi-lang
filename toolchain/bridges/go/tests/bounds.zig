const std = @import("std");

const TkyGoResult = extern struct {
    status: u32 = 0,
    payload_kind: u32 = 0,
    i64_val: i64 = 0,
    f64_val: f64 = 0,
    data_ptr: ?[*]u8 = null,
    data_len: usize = 0,
    err_code: ?[*:0]u8 = null,
    err_msg: ?[*:0]u8 = null,
};

const TkyGoOwnedErr = extern struct {
    code: ?[*:0]u8 = null,
    message: ?[*:0]u8 = null,
};

const TkyGoOwnedBuf = extern struct {
    ptr: ?[*]u8 = null,
    len: usize = 0,
};

const TkyGoSlabView = extern struct {
    valid: bool = false,
    data_ptr: ?[*]const i64 = null,
    len: u64 = 0,
    byte_len: u64 = 0,
    version: u32 = 0,
    elem_size: u64 = 0,
};

extern "c" fn tky_go_reset_counters() void;
extern "c" fn tky_go_alloc_copy(src: ?[*]const u8, len: usize) ?[*]u8;
extern "c" fn tky_go_copy_slab(elems: ?[*]const i64, count: usize, out_byte_len: ?*usize) ?[*]u8;
extern "c" fn tky_go_slab_inspect(buf: ?[*]const u8, byte_len: usize, out_view: ?*TkyGoSlabView) bool;
extern "c" fn tky_go_free_buf(ptr: ?*anyopaque) void;
extern "c" fn tky_go_owned_buf_free(buf: ?*TkyGoOwnedBuf) void;
extern "c" fn tky_go_owned_err_free(err: ?*TkyGoOwnedErr) void;
extern "c" fn tky_go_result_track_incoming(res: ?*const TkyGoResult) void;
extern "c" fn tky_go_result_free(res: ?*TkyGoResult) void;
extern "c" fn tky_go_alloc_count() u64;
extern "c" fn tky_go_free_count() u64;
extern "c" fn tky_go_live_allocs() i64;
extern "c" fn tky_go_tracked_results() u64;
extern "c" fn tky_go_freed_results() u64;
extern "c" fn tky_go_result_ok_unit() TkyGoResult;
extern "c" fn tky_go_result_ok_i64(v: i64) TkyGoResult;
extern "c" fn tky_go_result_ok_f64(v: f64) TkyGoResult;
extern "c" fn tky_go_result_ok_bool(v: bool) TkyGoResult;
extern "c" fn tky_go_result_ok_utf8(s: ?[*]const u8, len: usize) TkyGoResult;
extern "c" fn tky_go_result_ok_bytes(data: ?[*]const u8, len: usize) TkyGoResult;
extern "c" fn tky_go_result_ok_slab(elems: ?[*]const i64, count: usize) TkyGoResult;
extern "c" fn tky_go_result_err(code: ?[*:0]const u8, msg: ?[*:0]const u8) TkyGoResult;
extern "c" fn tky_go_decode_unit(res: ?*const TkyGoResult, out_err: ?*TkyGoOwnedErr) bool;
extern "c" fn tky_go_decode_i64(res: ?*const TkyGoResult, out_val: ?*i64, out_err: ?*TkyGoOwnedErr) bool;
extern "c" fn tky_go_decode_f64(res: ?*const TkyGoResult, out_val: ?*f64, out_err: ?*TkyGoOwnedErr) bool;
extern "c" fn tky_go_decode_bool(res: ?*const TkyGoResult, out_val: ?*bool, out_err: ?*TkyGoOwnedErr) bool;
extern "c" fn tky_go_decode_utf8(res: ?*const TkyGoResult, out_buf: ?*TkyGoOwnedBuf, out_err: ?*TkyGoOwnedErr) bool;
extern "c" fn tky_go_decode_bytes(res: ?*const TkyGoResult, out_buf: ?*TkyGoOwnedBuf, out_err: ?*TkyGoOwnedErr) bool;
extern "c" fn tky_go_decode_slab(res: ?*const TkyGoResult, out_buf: ?*TkyGoOwnedBuf, out_err: ?*TkyGoOwnedErr) bool;

test "go bridge bounds and decode matrix" {
    tky_go_reset_counters();
    var i: i64 = 42;
    var d: f64 = 0;
    var b: bool = false;
    var buf: TkyGoOwnedBuf = .{};
    var err: TkyGoOwnedErr = .{};
    var rows = [_]TkyGoResult{
        tky_go_result_ok_unit(),
        tky_go_result_ok_i64(i),
        tky_go_result_ok_f64(1),
        tky_go_result_ok_bool(true),
        tky_go_result_ok_utf8("a", 1),
        tky_go_result_ok_bytes("a", 1),
        tky_go_result_ok_slab(@ptrCast(&i), 1),
        tky_go_result_err(null, null),
        tky_go_result_ok_bytes(null, 0),
        tky_go_result_ok_utf8(null, 0),
        tky_go_result_ok_slab(null, std.math.maxInt(usize)),
    };

    var k: isize = -1;
    while (k < @as(isize, @intCast(rows.len))) : (k += 1) {
        const r: ?*TkyGoResult = if (k < 0) null else &rows[@intCast(k)];
        try std.testing.expectEqual(k == 0, tky_go_decode_unit(r, &err));
        tky_go_owned_err_free(&err);

        try std.testing.expectEqual(k == 1, tky_go_decode_i64(r, &i, &err));
        tky_go_owned_err_free(&err);
        try std.testing.expectEqual(k == 1, tky_go_decode_i64(r, null, null));

        try std.testing.expectEqual(k == 2, tky_go_decode_f64(r, &d, &err));
        tky_go_owned_err_free(&err);
        try std.testing.expectEqual(k == 2, tky_go_decode_f64(r, null, null));

        try std.testing.expectEqual(k == 3, tky_go_decode_bool(r, &b, &err));
        tky_go_owned_err_free(&err);
        try std.testing.expectEqual(k == 3, tky_go_decode_bool(r, null, null));

        try std.testing.expectEqual(k == 4 or k == 9, tky_go_decode_utf8(r, &buf, &err));
        tky_go_owned_err_free(&err);
        tky_go_owned_buf_free(&buf);
        try std.testing.expectEqual(k == 4 or k == 9, tky_go_decode_utf8(r, null, null));

        try std.testing.expectEqual(k == 5 or k == 8, tky_go_decode_bytes(r, &buf, &err));
        tky_go_owned_err_free(&err);
        tky_go_owned_buf_free(&buf);
        try std.testing.expectEqual(k == 5 or k == 8, tky_go_decode_bytes(r, null, null));

        try std.testing.expectEqual(k == 6, tky_go_decode_slab(r, &buf, &err));
        tky_go_owned_err_free(&err);
        tky_go_owned_buf_free(&buf);
        try std.testing.expectEqual(k == 6, tky_go_decode_slab(r, null, null));

        if (k == 6) {
            r.?.data_ptr.?[24] = 0;
            try std.testing.expect(!tky_go_decode_slab(r, &buf, &err));
            tky_go_owned_err_free(&err);
            tky_go_owned_buf_free(&buf);
            try std.testing.expect(!tky_go_decode_slab(r, null, null));
        }

        tky_go_result_free(r);
        tky_go_result_free(r);
        tky_go_result_track_incoming(r);
    }

    var incoming: TkyGoResult = .{
        .data_ptr = @ptrCast(std.c.malloc(1).?),
        .err_code = @ptrCast(std.c.malloc(1).?),
        .err_msg = @ptrCast(std.c.malloc(1).?),
    };
    tky_go_result_track_incoming(&incoming);
    tky_go_result_free(&incoming);
    tky_go_owned_err_free(null);
    tky_go_owned_buf_free(null);
    tky_go_free_buf(null);
    tky_go_free_buf(tky_go_copy_slab(null, 1, null));
    try std.testing.expect(!tky_go_slab_inspect(null, 0, null));
    try std.testing.expect(tky_go_alloc_copy(null, 0) == null);
    try std.testing.expectEqual(@as(i64, 0), tky_go_live_allocs());
    try std.testing.expectEqual(tky_go_alloc_count(), tky_go_free_count());
    try std.testing.expectEqual(tky_go_tracked_results(), tky_go_freed_results());
}
