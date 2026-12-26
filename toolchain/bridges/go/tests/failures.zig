const std = @import("std");
const bridge = @import("bridge");

test "go bridge OOM failure injection and internal helpers" {
    bridge.tky_go_reset_counters();
    bridge.test_hooks.fail_alloc = false;
    defer bridge.test_hooks.fail_alloc = false;

    var text = bridge.tky_go_result_ok_utf8("x", 1);
    var bytes = bridge.tky_go_result_ok_bytes("x", 1);
    var slab = bridge.tky_go_result_ok_slab(null, 1);
    var out: bridge.TkyGoOwnedBuf = .{};
    var err: bridge.TkyGoOwnedErr = .{};

    bridge.copyResultErr(null, &err);
    bridge.tky_go_owned_err_free(&err);
    bridge.tky_go_free_buf(bridge.tky_go_alloc_copy(null, 1));
    bridge.tky_go_free_buf(bridge.tky_go_strdup(null));
    try std.testing.expect(bridge.allocUtf8NulCopy(null, 1) == null);
    try std.testing.expect(bridge.allocUtf8NulCopy(bytes.data_ptr, std.math.maxInt(usize)) == null);

    var custom = bridge.tky_go_result_err("TEST", "message");
    bridge.copyResultErr(&custom, &err);
    bridge.tky_go_owned_err_free(&err);
    bridge.tky_go_result_free(&custom);

    var raw: [64]u8 = @splat(0);
    try std.testing.expectEqual(@as(?u64, null), bridge.ibslBytes(null, 64));
    @memcpy(raw[24..28], "IBSL");
    raw[28] = 1;
    try std.testing.expectEqual(@as(?u64, null), bridge.ibslBytes(&raw, 64));
    raw[40] = 8;
    try std.testing.expectEqual(@as(?u64, 0), bridge.ibslBytes(&raw, 64));

    bridge.setOwnedErr(&err, "", null);
    bridge.tky_go_owned_err_free(&err);
    var boolean = bridge.tky_go_result_ok_bool(false);
    bridge.tky_go_result_free(&boolean);

    bridge.test_hooks.fail_alloc = true;
    var no_text = bridge.tky_go_result_ok_utf8("x", 1);
    var no_bytes = bridge.tky_go_result_ok_bytes("x", 1);
    try std.testing.expect(no_text.data_len == 0 and no_bytes.data_len == 0);
    bridge.tky_go_result_free(&no_text);
    bridge.tky_go_result_free(&no_bytes);
    try std.testing.expect(!bridge.tky_go_decode_utf8(&text, &out, null));
    try std.testing.expect(!bridge.tky_go_decode_bytes(&bytes, &out, null));
    try std.testing.expect(!bridge.tky_go_decode_slab(&slab, &out, null));
    try std.testing.expect(bridge.tky_go_strdup("x") == null);
    bridge.test_hooks.fail_alloc = false;

    bridge.tky_go_result_free(&text);
    bridge.tky_go_result_free(&bytes);
    bridge.tky_go_result_free(&slab);
    try std.testing.expectEqual(@as(i64, 0), bridge.tky_go_live_allocs());
}
