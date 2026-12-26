const std = @import("std");

const TkyGoOwnedErr = extern struct {
    code: ?[*:0]u8 = null,
    message: ?[*:0]u8 = null,
};

const TkyGoOwnedBuf = extern struct {
    ptr: ?[*]u8 = null,
    len: usize = 0,
};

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

extern "c" fn tky_go_reset_counters() void;
extern "c" fn tky_go_alloc_count() u64;
extern "c" fn tky_go_free_count() u64;
extern "c" fn tky_go_live_allocs() i64;
extern "c" fn tky_go_tracked_results() u64;
extern "c" fn tky_go_freed_results() u64;
extern "c" fn tky_go_copy_slab(elems: ?[*]const i64, count: usize, out_byte_len: ?*usize) ?[*]u8;
extern "c" fn tky_go_free_buf(ptr: ?*anyopaque) void;
extern "c" fn tky_go_owned_buf_free(buf: ?*TkyGoOwnedBuf) void;
extern "c" fn tky_go_owned_err_free(err: ?*TkyGoOwnedErr) void;
extern "c" fn tky_go_result_ok_utf8(s: ?[*]const u8, len: usize) TkyGoResult;
extern "c" fn tky_go_result_ok_i64(v: i64) TkyGoResult;
extern "c" fn tky_go_result_free(res: ?*TkyGoResult) void;

extern "c" fn tky_go_call_demo_math_goAdd(a: i64, b: i64, out_val: *i64, out_err: *TkyGoOwnedErr) bool;
extern "c" fn tky_go_call_demo_math_goSafeDiv(a: i64, b: i64, out_val: *i64, out_err: *TkyGoOwnedErr) bool;
extern "c" fn tky_go_call_demo_math_goParallelSum(ptr: ?[*]const u8, len: usize, out_val: *i64, out_err: *TkyGoOwnedErr) bool;
extern "c" fn tky_go_call_demo_math_goScaleFloat(a: f64, b: f64, out_val: *f64, out_err: *TkyGoOwnedErr) bool;
extern "c" fn tky_go_call_demo_math_goIsEven(a: i64, out_val: *bool, out_err: *TkyGoOwnedErr) bool;
extern "c" fn tky_go_call_demo_math_goNoop(out_err: *TkyGoOwnedErr) bool;
extern "c" fn tky_go_call_demo_text_goFormatGreeting(ptr: ?[*]const u8, len: usize, out_buf: *TkyGoOwnedBuf, out_err: *TkyGoOwnedErr) bool;
extern "c" fn tky_go_call_demo_text_goReverseBytes(ptr: ?[*]const u8, len: usize, out_buf: *TkyGoOwnedBuf, out_err: *TkyGoOwnedErr) bool;
extern "c" fn tky_go_call_demo_text_goParallelTransform(ptr: ?[*]const u8, len: usize, out_buf: *TkyGoOwnedBuf, out_err: *TkyGoOwnedErr) bool;

extern "c" fn printf(fmt: [*:0]const u8, ...) c_int;

fn check(cond: bool, msg: []const u8) void {
    if (!cond) {
        std.debug.print("FORWARD_E2E_FAIL: {s}\n", .{msg});
        std.c.exit(1);
    }
}

fn assertZeroLeaks(label: []const u8) void {
    const allocs = tky_go_alloc_count();
    const frees = tky_go_free_count();
    const live = tky_go_live_allocs();
    const tracked = tky_go_tracked_results();
    const freed_res = tky_go_freed_results();
    if (allocs != frees or live != 0 or tracked != freed_res) {
        std.debug.print(
            "LEAK at {s}: allocs={d} frees={d} live={d} tracked={d} freed_res={d}\n",
            .{ label, allocs, frees, live, tracked, freed_res },
        );
        std.c.exit(1);
    }
}

pub fn eqCStr(ptr: ?[*:0]const u8, expected: []const u8) bool {
    const p = ptr orelse return false;
    return std.mem.eql(u8, std.mem.span(p), expected);
}

pub fn main() callconv(.c) c_int {
    tky_go_reset_counters();

    var err: TkyGoOwnedErr = .{};
    var iv: i64 = 0;
    var fv: f64 = 0.0;
    var bv: bool = false;
    var buf: TkyGoOwnedBuf = .{};

    // 1. OkInt64 (pkg_math.Add)
    check(tky_go_call_demo_math_goAdd(19, 23, &iv, &err), "goAdd");
    check(iv == 42, "goAdd == 42");
    tky_go_owned_err_free(&err);

    // 2. OkInt64 with (T, error) + Err path (pkg_math.SafeDiv)
    check(tky_go_call_demo_math_goSafeDiv(100, 4, &iv, &err), "goSafeDiv ok");
    check(iv == 25, "goSafeDiv == 25");
    tky_go_owned_err_free(&err);

    check(!tky_go_call_demo_math_goSafeDiv(10, 0, &iv, &err), "goSafeDiv zero");
    check(eqCStr(err.code, "DIV_ZERO"), "DIV_ZERO code");
    check(eqCStr(err.message, "denominator is zero"), "DIV_ZERO msg");
    tky_go_owned_err_free(&err);

    // 3. GoSlab + real goroutines (pkg_math.ParallelSum)
    const elems = [_]i64{ 10, 20, 30, 40, -5, 5, 100, 200 };
    var slab_bytes: usize = 0;
    const slab_ptr = tky_go_copy_slab(&elems, elems.len, &slab_bytes);
    check(slab_ptr != null and slab_bytes == 64 + 8 * 8, "copy_slab");
    check(tky_go_call_demo_math_goParallelSum(slab_ptr, slab_bytes, &iv, &err), "goParallelSum");
    check(iv == 400, "goParallelSum == 400");
    tky_go_free_buf(slab_ptr);
    tky_go_owned_err_free(&err);

    const bad_slab: [16]u8 = @splat(0);
    check(!tky_go_call_demo_math_goParallelSum(&bad_slab, bad_slab.len, &iv, &err), "bad slab rejected");
    check(eqCStr(err.code, "INVALID_SLAB"), "INVALID_SLAB code");
    tky_go_owned_err_free(&err);

    // 4. Float64, Bool, Unit
    check(tky_go_call_demo_math_goScaleFloat(2.5, 4.0, &fv, &err), "goScaleFloat");
    check(@abs(fv - 10.0) < 1e-9, "goScaleFloat == 10.0");
    tky_go_owned_err_free(&err);

    check(tky_go_call_demo_math_goIsEven(42, &bv, &err) and bv, "goIsEven(42)");
    check(tky_go_call_demo_math_goIsEven(43, &bv, &err) and !bv, "goIsEven(43)");
    tky_go_owned_err_free(&err);

    check(tky_go_call_demo_math_goNoop(&err), "goNoop");
    tky_go_owned_err_free(&err);

    // 5. UTF-8 string + error path (pkg_text.FormatGreeting)
    const name = "ヤッチョ";
    check(tky_go_call_demo_text_goFormatGreeting(name.ptr, name.len, &buf, &err), "goFormatGreeting");
    check(buf.ptr != null and std.mem.eql(u8, buf.ptr.?[0..buf.len], "こんにちは, ヤッチョ!"), "greeting match");
    tky_go_owned_buf_free(&buf);
    tky_go_owned_err_free(&err);

    check(!tky_go_call_demo_text_goFormatGreeting("   ", 3, &buf, &err), "goFormatGreeting empty");
    check(eqCStr(err.code, "EMPTY_NAME"), "EMPTY_NAME code");
    tky_go_owned_buf_free(&buf);
    tky_go_owned_err_free(&err);

    // 6. Raw bytes with embedded NUL (pkg_text.ReverseBytes)
    const raw_in = [_]u8{ 0x00, 0x01, 0x42, 0x00, 0xFF };
    const raw_exp = [_]u8{ 0xFF, 0x00, 0x42, 0x01, 0x00 };
    check(tky_go_call_demo_text_goReverseBytes(&raw_in, raw_in.len, &buf, &err), "goReverseBytes");
    check(buf.ptr != null and buf.len == raw_exp.len and std.mem.eql(u8, buf.ptr.?[0..buf.len], &raw_exp), "reverse match");
    tky_go_owned_buf_free(&buf);
    tky_go_owned_err_free(&err);

    check(tky_go_call_demo_text_goReverseBytes(null, 0, &buf, &err), "goReverseBytes empty");
    check(buf.len == 0 and buf.ptr == null, "reverse empty match");
    tky_go_owned_buf_free(&buf);
    tky_go_owned_err_free(&err);

    // 7. Goroutine fan-out string transform (pkg_text.ParallelTransform)
    const src_txt = "tsukuyomi-foreign-go";
    check(tky_go_call_demo_text_goParallelTransform(src_txt.ptr, src_txt.len, &buf, &err), "goParallelTransform");
    check(buf.ptr != null and std.mem.eql(u8, buf.ptr.?[0..buf.len], "TSUKUYOMI-FOREIGN-GO"), "transform match");
    tky_go_owned_buf_free(&buf);
    tky_go_owned_err_free(&err);

    check(!tky_go_call_demo_text_goParallelTransform("", 0, &buf, &err), "goParallelTransform empty");
    check(eqCStr(err.code, "EMPTY_INPUT"), "EMPTY_INPUT code");
    tky_go_owned_buf_free(&buf);
    tky_go_owned_err_free(&err);

    // 8. Direct idempotent double-free test
    var r = tky_go_result_ok_utf8("double-free-safe", 16);
    tky_go_result_free(&r);
    tky_go_result_free(&r);
    var ri = tky_go_result_ok_i64(77);
    tky_go_result_free(&ri);
    tky_go_result_free(&ri);

    assertZeroLeaks("forward_e2e_end");
    _ = printf(
        "FORWARD_E2E_OK allocs=%llu frees=%llu live=%lld tracked=%llu freed_res=%llu\n",
        tky_go_alloc_count(),
        tky_go_free_count(),
        tky_go_live_allocs(),
        tky_go_tracked_results(),
        tky_go_freed_results(),
    );
    return 0;
}

comptime {
    if (!@import("builtin").is_test) {
        @export(&main, .{ .name = "main" });
    }
}

test "forward_e2e_driver eqCStr helper" {
    try std.testing.expect(eqCStr("DIV_ZERO", "DIV_ZERO"));
    try std.testing.expect(!eqCStr("DIV_ZERO", "OOM"));
    try std.testing.expect(!eqCStr(null, ""));
}
