const std = @import("std");

const TkyStatus = enum(c_uint) { ok = 0, err = 1, cancelled = 2, exit = 3 };
const TkyVal = extern struct {
    tag: u32 = 0,
    _pad: u32 = 0,
    payload: extern union { i64: i64, obj: ?*anyopaque } = .{ .i64 = 0 },
};
const TkySwiftContinuation = extern struct {
    user_data: ?*anyopaque = null,
    on_ok: ?*const fn (?*anyopaque, TkyVal) callconv(.c) void = null,
    on_err: ?*const fn (?*anyopaque, u32, TkyVal) callconv(.c) void = null,
    on_cancel: ?*const fn (?*anyopaque) callconv(.c) void = null,
    cancel_token: ?*anyopaque = null,
};

extern "c" fn tky_str_from_cstr(s: [*:0]const u8) TkyVal;
extern "c" fn tky_swift_release(v: TkyVal) void;
extern "c" fn tky_swift_is_unique(v: TkyVal) bool;
extern "c" fn tky_swift_slab_rc(v: TkyVal) u64;
extern "c" fn tky_swift_val_unit() TkyVal;
extern "c" fn tky_swift_val_bool(b: bool) TkyVal;
extern "c" fn tky_swift_val_as_int(v: TkyVal) i64;
extern "c" fn tky_swift_val_as_bool(v: TkyVal) bool;
extern "c" fn tky_swift_str_from_utf8(data: ?[*]const u8, len: usize) TkyVal;
extern "c" fn tky_swift_str_len(v: TkyVal) usize;
extern "c" fn tky_swift_error_read(v: TkyVal, out_tag: ?*u32, out_msg: ?*TkyVal) bool;
extern "c" fn tky_swift_slab_alloc(len: u64) TkyVal;
extern "c" fn tky_swift_slab_inspect(v: TkyVal, out_info: ?*anyopaque) bool;
extern "c" fn tky_swift_cancel_token_free(token: ?*anyopaque) void;
extern "c" fn tky_swift_cancel_token_cancel(token: ?*anyopaque) void;
extern "c" fn tky_swift_awaiter_free(awaiter: ?*anyopaque) void;
extern "c" fn tky_swift_awaiter_cancel(awaiter: ?*anyopaque) void;
extern "c" fn tky_swift_awaiter_wait(awaiter: ?*anyopaque, out: ?*anyopaque) TkyStatus;
extern "c" fn tky_swift_awaiter_continuation(awaiter: ?*anyopaque) TkySwiftContinuation;

test "swift bridge bounds and null guards" {
    const u = tky_swift_val_unit();
    try std.testing.expectEqual(@as(u64, 0), tky_swift_slab_rc(u));
    try std.testing.expectEqual(@as(i64, 0), tky_swift_val_as_int(u));
    try std.testing.expect(!tky_swift_val_as_bool(u));
    try std.testing.expect(tky_swift_val_as_bool(tky_swift_val_bool(true)));
    const s = tky_swift_str_from_utf8(null, 0);
    try std.testing.expectEqual(@as(usize, 0), tky_swift_str_len(s));
    tky_swift_release(s);
    try std.testing.expect(!tky_swift_error_read(u, null, null));
    const slab = tky_swift_slab_alloc(1);
    try std.testing.expect(tky_swift_is_unique(slab));
    try std.testing.expect(!tky_swift_slab_inspect(slab, null));
    tky_swift_release(slab);
    tky_swift_cancel_token_free(null);
    tky_swift_cancel_token_cancel(null);
    tky_swift_awaiter_free(null);
    tky_swift_awaiter_cancel(null);
    try std.testing.expectEqual(TkyStatus.cancelled, tky_swift_awaiter_wait(null, null));
    const c = tky_swift_awaiter_continuation(null);
    c.on_ok.?(null, tky_str_from_cstr("discard"));
}
