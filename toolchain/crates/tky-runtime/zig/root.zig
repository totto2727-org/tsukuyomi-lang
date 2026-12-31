// Tsukuyomi unified native and wasm32 runtime root module (Zig 0.17.1).
// Exports the complete C11 ABI declared in csrc/tky_rt.h.

const std = @import("std");
const builtin = @import("builtin");

pub const is_wasm = builtin.target.cpu.arch.isWasm();
pub const is_wasi = builtin.target.os.tag == .wasi;

pub const abi = @import("abi.zig");
pub const wasi = if (is_wasm) @import("wasi.zig") else struct {};
pub const lc = if (is_wasm) @import("libc_wasm32.zig") else struct {};
pub const slab_arena = @import("slab_arena.zig");
pub const rc = @import("rc.zig");
pub const fiber = if (is_wasm) @import("fiber_wasm32.zig") else @import("fiber.zig");
pub const buffer = @import("buffer.zig");
pub const collections = @import("collections.zig");
pub const string = @import("string.zig");
pub const os = if (is_wasm) @import("os_wasm32.zig") else @import("os.zig");

fn tkyAbortPanic(msg: []const u8, _: ?usize) noreturn {
    @branchHint(.cold);
    rc.stderrWrite("tky_rt panic: ");
    rc.stderrWrite(msg);
    rc.stderrWrite("\n");
    if (comptime is_wasm) {
        lc.wAbort();
    } else {
        std.c.abort();
    }
}

pub const panic = std.debug.FullPanic(tkyAbortPanic);

comptime {
    _ = abi;
    if (is_wasm) {
        _ = wasi;
        _ = lc;
    }
    _ = slab_arena;
    _ = rc;
    _ = fiber;
    _ = buffer;
    _ = collections;
    _ = string;
    _ = os;
}

test {
    if (!is_wasm) {
        _ = abi;
        _ = slab_arena;
        _ = rc;
        _ = fiber;
        _ = buffer;
        _ = collections;
        _ = string;
        _ = os;
        _ = @import("tests_runtime.zig");
        _ = @import("tests_script_apis.zig");
        _ = @import("tests_conformance.zig");
        _ = @import("tests_tsan.zig");
    }
}
