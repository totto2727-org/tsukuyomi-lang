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

const TkyGoSlabView = extern struct {
    valid: bool = false,
    data_ptr: ?[*]const i64 = null,
    len: u64 = 0,
    byte_len: u64 = 0,
    version: u32 = 0,
    elem_size: u64 = 0,
};

extern "c" fn tky_go_result_ok_i64(v: i64) TkyGoResult;
extern "c" fn tky_go_result_ok_utf8(s: ?[*]const u8, len: usize) TkyGoResult;
extern "c" fn tky_go_result_ok_bytes(data: ?[*]const u8, len: usize) TkyGoResult;
extern "c" fn tky_go_result_err(code: ?[*:0]const u8, msg: ?[*:0]const u8) TkyGoResult;
extern "c" fn tky_go_slab_inspect(buf: ?[*]const u8, byte_len: usize, out_view: ?*TkyGoSlabView) bool;
extern "c" fn tky_go_live_allocs() i64;
extern "c" fn tky_go_alloc_count() u64;
extern "c" fn tky_go_free_count() u64;
extern "c" fn tky_go_reset_counters() void;
extern "c" fn tky_go_result_free(res: ?*TkyGoResult) void;

pub export fn tky_mock_add(a: i64, b: i64) callconv(.c) TkyGoResult {
    return tky_go_result_ok_i64(a +% b);
}

pub export fn tky_mock_greet(name_ptr: ?[*]const u8, name_len: usize) callconv(.c) TkyGoResult {
    const np = name_ptr orelse return tky_go_result_err("EMPTY_NAME", "name must not be empty");
    if (name_len == 0) return tky_go_result_err("EMPTY_NAME", "name must not be empty");
    const prefix = "hello from tsukuyomi, ";
    const suffix = "!";
    const total = prefix.len + name_len + suffix.len;
    const raw = std.c.malloc(total) orelse return tky_go_result_err("OOM", "allocation failed");
    const tmp: [*]u8 = @ptrCast(raw);
    defer std.c.free(tmp);
    @memcpy(tmp[0..prefix.len], prefix);
    @memcpy(tmp[prefix.len .. prefix.len + name_len], np[0..name_len]);
    @memcpy(tmp[prefix.len + name_len .. total], suffix);
    return tky_go_result_ok_utf8(tmp, total);
}

pub export fn tky_mock_echo_bytes(data_ptr: ?[*]const u8, data_len: usize) callconv(.c) TkyGoResult {
    if (data_ptr == null or data_len == 0) return tky_go_result_ok_bytes(null, 0);
    return tky_go_result_ok_bytes(data_ptr, data_len);
}

pub export fn tky_mock_div(a: i64, b: i64) callconv(.c) TkyGoResult {
    if (b == 0) return tky_go_result_err("DIV_ZERO", "cannot divide by zero");
    return tky_go_result_ok_i64(@divTrunc(a, b));
}

pub export fn tky_mock_sum_slab(slab_ptr: ?[*]const u8, slab_len: usize) callconv(.c) TkyGoResult {
    var view: TkyGoSlabView = .{};
    if (!tky_go_slab_inspect(slab_ptr, slab_len, &view)) {
        return tky_go_result_err("INVALID_SLAB", "expected valid IBSL v1 slab");
    }
    var total: i64 = 0;
    const data = view.data_ptr.?;
    var i: usize = 0;
    while (i < @as(usize, @intCast(view.len))) : (i += 1) {
        total +%= data[i];
    }
    return tky_go_result_ok_i64(total);
}

pub export fn tky_mock_live_allocs() callconv(.c) i64 {
    return tky_go_live_allocs();
}

pub export fn tky_mock_alloc_count() callconv(.c) u64 {
    return tky_go_alloc_count();
}

pub export fn tky_mock_free_count() callconv(.c) u64 {
    return tky_go_free_count();
}

pub export fn tky_mock_reset_counters() callconv(.c) void {
    tky_go_reset_counters();
}

test "mock_tky_server operations and zero leaks" {
    tky_mock_reset_counters();
    var r_add = tky_mock_add(19, 23);
    try std.testing.expectEqual(@as(i64, 42), r_add.i64_val);
    tky_go_result_free(&r_add);

    var r_greet = tky_mock_greet("zig", 3);
    try std.testing.expectEqualStrings("hello from tsukuyomi, zig!", r_greet.data_ptr.?[0..r_greet.data_len]);
    tky_go_result_free(&r_greet);

    var r_div_err = tky_mock_div(10, 0);
    try std.testing.expectEqual(@as(u32, 1), r_div_err.status);
    tky_go_result_free(&r_div_err);

    var r_bad = tky_mock_sum_slab(null, 0);
    try std.testing.expectEqual(@as(u32, 1), r_bad.status);
    tky_go_result_free(&r_bad);

    try std.testing.expectEqual(@as(i64, 0), tky_mock_live_allocs());
}
