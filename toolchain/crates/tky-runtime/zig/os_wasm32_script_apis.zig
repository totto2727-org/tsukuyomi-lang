// Wasm32/WASI stubs and implementations for script APIs (@fs, @sys, @proc).

const std = @import("std");
const builtin = @import("builtin");
const abi = @import("abi.zig");
const rc = @import("rc.zig");
const string = @import("string.zig");
const wasi = @import("wasi.zig");
const os_w = @import("os_wasm32.zig");

const TkyStatus = abi.TkyStatus;
const TkyVal = abi.TkyVal;
const TkyOutcome = abi.TkyOutcome;

pub export fn tky_fs_mkdir(path: TkyVal, out: *TkyOutcome) callconv(.c) TkyStatus {
    const p = string.strAsCstrNoNul(path) orelse return os_w.setIoErr(out, "mkdir path contains embedded NUL byte");
    const span = std.mem.span(p);
    if (span.len == 0) return os_w.setIoErr(out, "mkdir path must not be empty");
    var path_buf: [4096]u8 = undefined;
    const rp = os_w.resolveWasiPath(span, &path_buf) orelse return os_w.setIoErr(out, "no WASI preopen for mkdir");
    if (std.mem.eql(u8, rp.rel, ".")) return os_w.setIoErr(out, "mkdir failed (EEXIST)");
    const err = wasi.path_create_directory(rp.dir_fd, rp.rel.ptr, rp.rel.len);
    if (err == wasi.ERRNO_SUCCESS) {
        out.value = abi.tkyUnit();
        return .ok;
    }
    if (err == wasi.ERRNO_EXIST) return os_w.setIoErr(out, "mkdir failed (EEXIST)");
    return os_w.setIoErr(out, "mkdir failed");
}

pub export fn tky_fs_cwd(out: *TkyOutcome) callconv(.c) TkyStatus {
    return os_w.setIoErr(out, "fs.cwd is unsupported on wasm32");
}

pub export fn tky_fs_rename(src: TkyVal, dst: TkyVal, out: *TkyOutcome) callconv(.c) TkyStatus {
    const s = string.strAsCstrNoNul(src) orelse return os_w.setIoErr(out, "rename source path contains embedded NUL byte");
    const d = string.strAsCstrNoNul(dst) orelse return os_w.setIoErr(out, "rename destination path contains embedded NUL byte");
    if (s[0] == 0 or d[0] == 0) return os_w.setIoErr(out, "rename paths must not be empty");
    if (os_w.tky_rt_atomic_rename(s, d) == 0) {
        out.value = abi.tkyUnit();
        return .ok;
    }
    return os_w.setIoErr(out, "rename failed");
}

pub export fn tky_sys_pid() callconv(.c) i64 {
    return 0;
}

pub export fn tky_sys_is_pid_alive(_: i64) callconv(.c) bool {
    return false;
}

pub export fn tky_sys_kill(_: i64, _: i64, out: *TkyOutcome) callconv(.c) TkyStatus {
    return os_w.setIoErr(out, "sys.kill is unsupported on wasm32");
}

pub export fn tky_sys_trap_signals(out: *TkyOutcome) callconv(.c) TkyStatus {
    return os_w.setIoErr(out, "sys.trapSignals is unsupported on wasm32");
}

pub export fn tky_sys_untrap_signals() callconv(.c) void {}

pub export fn tky_sys_take_signal() callconv(.c) TkyVal {
    return rc.tky_option_none();
}

pub export fn tky_sys_wait_signal(_: i64, out: *TkyOutcome) callconv(.c) TkyStatus {
    return os_w.setIoErr(out, "sys.waitSignal is unsupported on wasm32");
}

pub export fn tky_sys_os() callconv(.c) TkyVal {
    const name: [*:0]const u8 = if (builtin.target.os.tag == .wasi) "wasi" else "wasm32";
    return string.tky_str_from_cstr(name);
}

pub export fn tky_sys_arch() callconv(.c) TkyVal {
    return string.tky_str_from_cstr("wasm32");
}

pub export fn tky_sys_hostname(out: *TkyOutcome) callconv(.c) TkyStatus {
    return os_w.setIoErr(out, "sys.hostname is unsupported on wasm32");
}

pub export fn tky_proc_exec(_: TkyVal, _: TkyVal, _: TkyVal, out: *TkyOutcome) callconv(.c) TkyStatus {
    return os_w.setIoErr(out, "subprocess control is unsupported on wasm32");
}

pub export fn tky_proc_spawn(_: TkyVal, _: TkyVal, _: TkyVal, out: *TkyOutcome) callconv(.c) TkyStatus {
    return os_w.setIoErr(out, "subprocess control is unsupported on wasm32");
}

pub export fn tky_proc_wait(_: i64, out: *TkyOutcome) callconv(.c) TkyStatus {
    return os_w.setIoErr(out, "subprocess control is unsupported on wasm32");
}

pub export fn tky_proc_kill(_: i64, _: i64, out: *TkyOutcome) callconv(.c) TkyStatus {
    return os_w.setIoErr(out, "subprocess control is unsupported on wasm32");
}

pub export fn tky_proc_pipe(_: TkyVal, _: TkyVal, out: *TkyOutcome) callconv(.c) TkyStatus {
    return os_w.setIoErr(out, "subprocess control is unsupported on wasm32");
}
