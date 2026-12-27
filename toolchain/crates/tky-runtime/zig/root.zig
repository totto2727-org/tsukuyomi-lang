// Tsukuyomi unified native and wasm32 runtime root module (Zig 0.17.1).
// Exports the complete C11 ABI declared in csrc/tky_rt.h.

const std = @import("std");
const builtin = @import("builtin");

pub const is_wasm = builtin.target.cpu.arch.isWasm();
pub const is_wasi = builtin.target.os.tag == .wasi;

pub const abi = @import("abi.zig");
pub const wasi = if (is_wasm) @import("wasi.zig") else struct {};
pub const lc = if (is_wasm) @import("libc_wasm32.zig") else struct {};
pub const rc = @import("rc.zig");
pub const ctx_switch = if (is_wasm) struct {} else @import("ctx_switch.zig");
pub const fiber = if (is_wasm) @import("fiber_wasm32.zig") else @import("fiber.zig");
pub const buffer = @import("buffer.zig");
pub const collections = @import("collections.zig");
pub const string = @import("string.zig");
pub const os = if (is_wasm) @import("os_wasm32.zig") else @import("os.zig");
pub const fast = @import("fast.zig").Make(@This());

const wasm_entry = if (is_wasm) struct {
    extern fn tky_wasm_run() callconv(.c) c_int;

    pub export fn _start() callconv(.c) noreturn {
        const code = tky_wasm_run();
        wasi.proc_exit(@bitCast(code));
    }
} else struct {};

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
        _ = wasm_entry._start;
    } else {
        _ = ctx_switch;
    }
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
}
