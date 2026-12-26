// Tsukuyomi native runtime root module (Zig 0.17.1).
// Exports the complete C11 ABI declared in csrc/tky_rt.h.

const std = @import("std");

pub const abi = @import("abi.zig");
pub const rc = @import("rc.zig");
pub const ctx_switch = @import("ctx_switch.zig");
pub const fiber = @import("fiber.zig");
pub const buffer = @import("buffer.zig");
pub const collections = @import("collections.zig");
pub const string = @import("string.zig");
pub const os = @import("os.zig");

fn tkyAbortPanic(msg: []const u8, _: ?usize) noreturn {
    @branchHint(.cold);
    rc.stderrWrite("tky_rt panic: ");
    rc.stderrWrite(msg);
    rc.stderrWrite("\n");
    std.c.abort();
}

pub const panic = std.debug.FullPanic(tkyAbortPanic);

comptime {
    _ = abi;
    _ = rc;
    _ = ctx_switch;
    _ = fiber;
    _ = buffer;
    _ = collections;
    _ = string;
    _ = os;
}

test {
    _ = abi;
    _ = rc;
    _ = ctx_switch;
    _ = fiber;
    _ = buffer;
    _ = collections;
    _ = string;
    _ = os;
    _ = @import("tests_runtime.zig");
    _ = @import("tests_conformance.zig");
    _ = @import("tests_tsan.zig");
}
