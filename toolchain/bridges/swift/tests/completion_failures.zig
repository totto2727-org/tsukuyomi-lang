const std = @import("std");
const bridge = @import("bridge");

test "swift completion cell resource failure injection" {
    defer bridge.test_hooks.fail_countdown = 0;

    var i: i32 = 1;
    while (i <= 5) : (i += 1) {
        bridge.test_hooks.fail_countdown = i;
        try std.testing.expect(bridge.tky_swift_awaiter_new(null) == null);
        try std.testing.expectEqual(@as(i32, 0), bridge.test_hooks.fail_countdown);
    }

    bridge.test_hooks.fail_countdown = 6;
    const a = bridge.tky_swift_awaiter_new(null) orelse return error.OutOfMemory;
    bridge.tky_swift_awaiter_cancel(a);
    try std.testing.expectEqual(bridge.TkyStatus.cancelled, bridge.tky_swift_awaiter_wait(a, null));
    try std.testing.expectEqual(bridge.TkyStatus.cancelled, bridge.tky_swift_awaiter_wait(a, null));
    bridge.tky_swift_awaiter_free(a);
}
