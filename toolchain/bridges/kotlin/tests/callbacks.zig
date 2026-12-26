const std = @import("std");
const bridge = @import("bridge");

extern "c" fn JNI_CreateJavaVM(pvm: *?*bridge.JavaVM, penv: *?*anyopaque, args: *anyopaque) bridge.jint;
extern "c" fn tky_live_allocations() i64;
extern "c" fn tky_str_from_cstr(s: [*:0]const u8) bridge.TkyVal;
extern "c" fn tky_slab_from_i64_slice(data: ?[*]const i64, len: u64) bridge.TkyVal;
extern "c" fn tky_box_new(kind: u32, tag: u32, nfields: u32, fields: ?[*]const bridge.TkyVal) bridge.TkyVal;
extern "c" fn tky_obj_drop_slow(obj: *bridge.TkyObjHeader) void;

inline fn releaseVal(v: bridge.TkyVal) void {
    if (v.tag != @intFromEnum(bridge.TkyTag.obj)) return;
    const o = v.payload.obj orelse return;
    const base: [*]bridge.TkyObjMeta = @ptrFromInt(@intFromPtr(o));
    const sh = (base - 1)[0].shared;
    if (sh == bridge.TKY_SHARED_LOCAL) {
        o.rc -%= 1;
        if (o.rc == 0) tky_obj_drop_slow(o);
    } else if (sh == bridge.TKY_SHARED_ATOMIC) {
        if (@atomicRmw(u64, &o.rc, .Sub, 1, .acq_rel) == 1) tky_obj_drop_slow(o);
    }
}

fn runCallbacks(classpath_opt: [*:0]u8) !void {
    var vm: ?*bridge.JavaVM = null;
    var env_raw: ?*anyopaque = null;
    var opt: bridge.JavaVMOption = .{ .optionString = classpath_opt };
    var args: bridge.JavaVMInitArgs = .{
        .version = bridge.JNI_VERSION_1_8,
        .nOptions = 1,
        .options = @ptrCast(&opt),
    };
    try std.testing.expectEqual(bridge.JNI_OK, JNI_CreateJavaVM(&vm, &env_raw, &args));
    const env: *bridge.JNIEnv = @ptrCast(@alignCast(env_raw.?));

    const cls = env.*.FindClass.?(env, "CallbackProbe");
    try std.testing.expect(cls != null);
    const ctor = env.*.GetMethodID.?(env, cls, "<init>", "()V");
    const probe = env.*.NewObjectA.?(env, cls, ctor, null);
    const calls = env.*.GetFieldID.?(env, cls, "calls", "I");
    const handle = env.*.GetFieldID.?(env, cls, "slab", "J");
    const token = bridge.tky_jni_cancel_token_from_fiber(null);
    const before = tky_live_allocations();

    var i: usize = 0;
    while (i < 12) : (i += 1) {
        const c = bridge.tky_jni_attach_callback(env, probe, token);
        try std.testing.expect(c.user_data != null);
        var v: bridge.TkyVal = .{};
        switch (i) {
            0 => {},
            1 => v = .{ .tag = @intFromEnum(bridge.TkyTag.bool_), .payload = .{ .i64 = 1 } },
            2 => v = .{ .tag = @intFromEnum(bridge.TkyTag.bool_), .payload = .{ .i64 = 0 } },
            3 => v = tky_str_from_cstr("text"),
            4 => v = .{ .tag = @intFromEnum(bridge.TkyTag.f32), .payload = .{ .f32 = 1.0 } },
            5 => v = tky_slab_from_i64_slice(null, 1),
            6 => {
                v = tky_slab_from_i64_slice(null, 1);
                const s: *bridge.TkySlab = @ptrCast(@alignCast(v.payload.obj.?));
                s.version += 1;
            },
            7 => v = tky_box_new(@intFromEnum(bridge.TkyObjKind.err), 123, 0, null),
            8 => c.on_err.?(c.user_data, 123, tky_str_from_cstr("error")),
            9 => {
                v = tky_str_from_cstr("wrapped");
                c.on_err.?(c.user_data, 123, tky_box_new(@intFromEnum(bridge.TkyObjKind.err), 123, 1, @ptrCast(&v)));
                releaseVal(v);
            },
            10 => c.on_err.?(c.user_data, 123, .{}),
            11 => c.on_cancel.?(c.user_data),
            else => unreachable,
        }
        if (i < 8) c.on_ok.?(c.user_data, v);
        if (i == 5) {
            try std.testing.expectEqual(@as(bridge.jlong, @bitCast(@as(u64, @intFromPtr(v.payload.obj)))), env.*.GetLongField.?(env, probe, handle));
            releaseVal(v);
        }
        try std.testing.expectEqual(@as(bridge.jint, @intCast(i + 1)), env.*.GetIntField.?(env, probe, calls));
        try std.testing.expectEqual(before, tky_live_allocations());
    }

    const fail_field = env.*.GetFieldID.?(env, cls, "fail", "Z");
    env.*.SetBooleanField.?(env, probe, fail_field, bridge.JNI_TRUE);
    i = 0;
    while (i < 3) : (i += 1) {
        const c = bridge.tky_jni_attach_callback(env, probe, null);
        if (i == 0) c.on_ok.?(c.user_data, .{ .tag = @intFromEnum(bridge.TkyTag.int), .payload = .{ .i64 = 42 } });
        if (i == 1) c.on_err.?(c.user_data, 42, .{});
        if (i == 2) c.on_cancel.?(c.user_data);
        try std.testing.expectEqual(bridge.JNI_FALSE, env.*.ExceptionCheck.?(env));
    }
    try std.testing.expectEqual(@as(bridge.jint, 15), env.*.GetIntField.?(env, probe, calls));
    bridge.tky_jni_cancel_token_free(token);
    try std.testing.expectEqual(bridge.JNI_OK, vm.?.*.DestroyJavaVM.?(vm.?));
}

pub fn main(argc: c_int, argv: [*]const [*:0]u8) callconv(.c) c_int {
    if (argc != 2) return 2;
    runCallbacks(argv[1]) catch return 1;
    return 0;
}

comptime {
    if (!@import("builtin").is_test) {
        @export(&main, .{ .name = "main" });
    }
}

test "callbacks classpath entry guard" {
    try std.testing.expectEqual(@as(usize, 40), @sizeOf(bridge.TkyJniContinuation));
}
