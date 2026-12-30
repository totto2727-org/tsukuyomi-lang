// Native runtime implementations for high-resolution clock consumers, structured
// subprocess control (@proc), atomic filesystem helpers (@fs), and process /
// signal / host inspection (@sys).

const std = @import("std");
const builtin = @import("builtin");
const abi = @import("abi.zig");
const rc = @import("rc.zig");
const collections = @import("collections.zig");
const string = @import("string.zig");
const fiber = @import("fiber.zig");
const shared_state = @import("os.zig");

const TkyStatus = abi.TkyStatus;
const TkyVal = abi.TkyVal;
const TkyOutcome = abi.TkyOutcome;

const is_darwin = shared_state.is_darwin;
const is_linux = shared_state.is_linux;
const STDIN_FILENO = shared_state.STDIN_FILENO;
const STDOUT_FILENO = shared_state.STDOUT_FILENO;
const STDERR_FILENO = shared_state.STDERR_FILENO;
const MAX_PROC_CAPTURE_BYTES = shared_state.MAX_PROC_CAPTURE_BYTES;
const SpawnFileActions = shared_state.SpawnFileActions;
const empty_env = shared_state.empty_env;
const makeIoError = shared_state.makeIoError;
const getEnviron = shared_state.getEnviron;
const snprintf = shared_state.snprintf;
const strerror = shared_state.strerror;
const dirfd = shared_state.dirfd;
const openDirCloexec = shared_state.openDirCloexec;
const capturePipe = shared_state.capturePipe;
const moveFdAboveStdio = shared_state.moveFdAboveStdio;
const appendBytesRawCapped = shared_state.appendBytesRawCapped;
const waitExitCode = shared_state.waitExitCode;
const posix_spawn_file_actions_init = shared_state.posix_spawn_file_actions_init;
const posix_spawn_file_actions_destroy = shared_state.posix_spawn_file_actions_destroy;
const posix_spawn_file_actions_addclose = shared_state.posix_spawn_file_actions_addclose;
const posix_spawn_file_actions_adddup2 = shared_state.posix_spawn_file_actions_adddup2;
const posix_spawnp = shared_state.posix_spawnp;

const EEXIST: c_int = @backingInt(std.c.E.EXIST);
const EINTR: c_int = @backingInt(std.c.E.INTR);
const EPERM: c_int = @backingInt(std.c.E.PERM);
const EAGAIN: c_int = @backingInt(std.c.E.AGAIN);
const EPIPE: c_int = @backingInt(std.c.E.PIPE);
const ECONNRESET: c_int = @backingInt(std.c.E.CONNRESET);
const ERANGE: c_int = @backingInt(std.c.E.RANGE);

const SIG_HUP: c_int = @backingInt(std.c.SIG.HUP);
const SIG_INT: c_int = @backingInt(std.c.SIG.INT);
const SIG_TERM: c_int = @backingInt(std.c.SIG.TERM);
const SIG_BIT_HUP: u32 = 1 << 0;
const SIG_BIT_INT: u32 = 1 << 1;
const SIG_BIT_TERM: u32 = 1 << 2;

const O_NONBLOCK_BITS: c_int = @intCast(@as(u32, @bitCast(std.c.O{ .NONBLOCK = true })));

extern "c" fn wait4(pid: std.c.pid_t, status: ?*c_int, options: c_int, ru: ?*std.c.rusage) callconv(.c) std.c.pid_t;
extern "c" fn posix_spawn_file_actions_addchdir_np(actions: *SpawnFileActions, path: [*:0]const u8) callconv(.c) c_int;
extern "c" fn kill(pid: std.c.pid_t, sig: c_int) callconv(.c) c_int;
extern "c" fn sigaction(sig: c_int, act: ?*const std.c.Sigaction, oact: ?*std.c.Sigaction) callconv(.c) c_int;
extern "c" fn sigemptyset(set: *std.c.sigset_t) callconv(.c) c_int;

// ============================================================================
// Signal Trap State (async-signal-safe handler + lazy persistent self-pipe)
// ============================================================================

var g_sig_mu: std.c.pthread_mutex_t = std.c.PTHREAD_MUTEX_INITIALIZER;
var g_sig_installed: u32 = 0;
var g_sig_pending_mask: u32 = 0;
var g_sig_pipe_rd: i32 = -1;
var g_sig_pipe_wr: i32 = -1;
var g_sig_prev_hup: std.c.Sigaction = undefined;
var g_sig_prev_int: std.c.Sigaction = undefined;
var g_sig_prev_term: std.c.Sigaction = undefined;

fn sigNumToBit(sig_num: c_int) u32 {
    if (sig_num == SIG_HUP) return SIG_BIT_HUP;
    if (sig_num == SIG_INT) return SIG_BIT_INT;
    if (sig_num == SIG_TERM) return SIG_BIT_TERM;
    return 0;
}

fn signalTrapHandler(sig: std.c.SIG) callconv(.c) void {
    const sig_num: c_int = @intCast(@backingInt(sig));
    const bit = sigNumToBit(sig_num);
    if (bit == 0) return;
    _ = @atomicRmw(u32, &g_sig_pending_mask, .Or, bit, .release);
    const wr = @atomicLoad(i32, &g_sig_pipe_wr, .acquire);
    if (wr >= 0) {
        const b = [1]u8{@truncate(@as(u32, @intCast(sig_num)))};
        _ = std.c.write(wr, &b, 1);
    }
}

fn setFdNonblock(fd: std.c.fd_t) bool {
    const fl = std.c.fcntl(fd, std.c.F.GETFL, @as(c_int, 0));
    if (fl < 0) return false;
    return std.c.fcntl(fd, std.c.F.SETFL, fl | O_NONBLOCK_BITS) == 0;
}

fn drainFdNonblock(fd: std.c.fd_t) void {
    if (fd < 0) return;
    var buf: [64]u8 = undefined;
    while (true) {
        const n = std.c.read(fd, &buf, buf.len);
        if (n <= 0) {
            if (n < 0 and std.c._errno().* == EINTR) continue;
            break;
        }
    }
}

fn ensureSignalPipeLocked() bool {
    if (@atomicLoad(i32, &g_sig_pipe_rd, .acquire) >= 0) return true;
    var fds: [2]std.c.fd_t = .{ -1, -1 };
    if (capturePipe(&fds) != 0) return false;
    if (!moveFdAboveStdio(&fds[0]) or !moveFdAboveStdio(&fds[1]) or
        !setFdNonblock(fds[0]) or !setFdNonblock(fds[1]))
    {
        _ = std.c.close(fds[0]);
        _ = std.c.close(fds[1]);
        return false;
    }
    @atomicStore(i32, &g_sig_pipe_wr, fds[1], .release);
    @atomicStore(i32, &g_sig_pipe_rd, fds[0], .release);
    return true;
}

fn claimPendingSignal() ?i64 {
    const rd = @atomicLoad(i32, &g_sig_pipe_rd, .acquire);
    while (true) {
        const cur = @atomicLoad(u32, &g_sig_pending_mask, .acquire);
        if (cur == 0) {
            if (rd >= 0) drainFdNonblock(rd);
            return null;
        }
        var bit: u32 = 0;
        var sig_num: i64 = 0;
        if ((cur & SIG_BIT_TERM) != 0) {
            bit = SIG_BIT_TERM;
            sig_num = SIG_TERM;
        } else if ((cur & SIG_BIT_INT) != 0) {
            bit = SIG_BIT_INT;
            sig_num = SIG_INT;
        } else if ((cur & SIG_BIT_HUP) != 0) {
            bit = SIG_BIT_HUP;
            sig_num = SIG_HUP;
        } else {
            return null;
        }
        const next = cur & ~bit;
        if (@cmpxchgWeak(u32, &g_sig_pending_mask, cur, next, .acq_rel, .acquire) == null) {
            if (next == 0 and rd >= 0) drainFdNonblock(rd);
            return sig_num;
        }
    }
}

// ============================================================================
// Spawned PID Start-Time Table (for accurate wallNs in proc.wait)
// ============================================================================

const SpawnedEntry = struct {
    pid: std.c.pid_t = 0,
    start_ns: i64 = 0,
};

var g_spawn_mu: std.c.pthread_mutex_t = std.c.PTHREAD_MUTEX_INITIALIZER;
var g_spawn_entries: [1024]SpawnedEntry = @splat(.{});
var g_spawn_ring_idx: usize = 0;

fn recordSpawnStart(pid: std.c.pid_t, start_ns: i64) void {
    _ = std.c.pthread_mutex_lock(&g_spawn_mu);
    defer _ = std.c.pthread_mutex_unlock(&g_spawn_mu);
    for (&g_spawn_entries) |*ent| {
        if (ent.pid == pid or ent.pid == 0) {
            ent.* = .{ .pid = pid, .start_ns = start_ns };
            return;
        }
    }
    const idx = g_spawn_ring_idx % g_spawn_entries.len;
    g_spawn_entries[idx] = .{ .pid = pid, .start_ns = start_ns };
    g_spawn_ring_idx +%= 1;
}

fn takeSpawnStart(pid: std.c.pid_t) ?i64 {
    _ = std.c.pthread_mutex_lock(&g_spawn_mu);
    defer _ = std.c.pthread_mutex_unlock(&g_spawn_mu);
    for (&g_spawn_entries) |*ent| {
        if (ent.pid == pid) {
            const ns = ent.start_ns;
            ent.* = .{};
            return ns;
        }
    }
    return null;
}

// ============================================================================
// Area 3: Filesystem Helpers (@fs.mkdir, @fs.cwd, @fs.rename)
// ============================================================================

pub export fn tky_fs_mkdir(path: TkyVal, out: *TkyOutcome) callconv(.c) TkyStatus {
    const p = string.strAsCstrNoNul(path) orelse return makeIoError("mkdir path contains embedded NUL byte", out);
    if (p[0] == 0) return makeIoError("mkdir path must not be empty", out);
    if (std.c.mkdir(p, 0o755) == 0) {
        out.value = abi.tkyUnit();
        return .ok;
    }
    const err = std.c._errno().*;
    var msg: [512]u8 = undefined;
    if (err == EEXIST) {
        _ = snprintf(&msg, msg.len, "mkdir '%s' failed (EEXIST): %s", p, strerror(err));
    } else {
        _ = snprintf(&msg, msg.len, "mkdir '%s' failed: %s", p, strerror(err));
    }
    return makeIoError(@ptrCast(&msg), out);
}

pub export fn tky_fs_cwd(out: *TkyOutcome) callconv(.c) TkyStatus {
    var cap: usize = 4096;
    const max_cap: usize = 1024 * 1024;
    while (cap <= max_cap) {
        const raw = std.c.malloc(cap) orelse return makeIoError("out of memory in fs.cwd", out);
        const buf: [*]u8 = @ptrCast(raw);
        if (std.c.getcwd(buf, cap) != null) {
            out.value = string.tky_str_from_cstr(@ptrCast(buf));
            std.c.free(raw);
            return .ok;
        }
        const err = std.c._errno().*;
        std.c.free(raw);
        if (err != ERANGE or cap == max_cap) {
            var msg: [256]u8 = undefined;
            _ = snprintf(&msg, msg.len, "getcwd failed: %s", strerror(err));
            return makeIoError(@ptrCast(&msg), out);
        }
        cap *= 2;
    }
    return makeIoError("getcwd path exceeded maximum buffer size", out);
}

pub export fn tky_fs_rename(src: TkyVal, dst: TkyVal, out: *TkyOutcome) callconv(.c) TkyStatus {
    const s = string.strAsCstrNoNul(src) orelse return makeIoError("rename source path contains embedded NUL byte", out);
    const d = string.strAsCstrNoNul(dst) orelse return makeIoError("rename destination path contains embedded NUL byte", out);
    if (s[0] == 0 or d[0] == 0) return makeIoError("rename paths must not be empty", out);
    if (shared_state.tky_rt_atomic_rename(s, d) == 0) {
        out.value = abi.tkyUnit();
        return .ok;
    }
    const err = std.c._errno().*;
    var msg: [512]u8 = undefined;
    _ = snprintf(&msg, msg.len, "rename '%s' -> '%s' failed: %s", s, d, strerror(err));
    return makeIoError(@ptrCast(&msg), out);
}

// ============================================================================
// Area 4: Process ID, Liveness, Signals & Host Info (@sys)
// ============================================================================

pub export fn tky_sys_pid() callconv(.c) i64 {
    return @intCast(std.c.getpid());
}

pub export fn tky_sys_is_pid_alive(pid: i64) callconv(.c) bool {
    if (pid <= 0 or pid > std.math.maxInt(std.c.pid_t)) return false;
    if (kill(@intCast(pid), 0) == 0) return true;
    return std.c._errno().* == EPERM;
}

pub export fn tky_sys_kill(pid: i64, sig: i64, out: *TkyOutcome) callconv(.c) TkyStatus {
    if (pid <= 0 or pid > std.math.maxInt(std.c.pid_t)) {
        return makeIoError("kill pid must be positive (process group signals are disallowed)", out);
    }
    if (sig < 0 or sig > 64) {
        return makeIoError("kill signal out of valid range", out);
    }
    if (kill(@intCast(pid), @intCast(sig)) == 0) {
        out.value = abi.tkyUnit();
        return .ok;
    }
    const err = std.c._errno().*;
    var msg: [256]u8 = undefined;
    _ = snprintf(&msg, msg.len, "kill(%lld, %lld) failed: %s", @as(c_longlong, pid), @as(c_longlong, sig), strerror(err));
    return makeIoError(@ptrCast(&msg), out);
}

pub export fn tky_sys_trap_signals(out: *TkyOutcome) callconv(.c) TkyStatus {
    _ = std.c.pthread_mutex_lock(&g_sig_mu);
    defer _ = std.c.pthread_mutex_unlock(&g_sig_mu);
    if (!ensureSignalPipeLocked()) {
        return makeIoError("failed to initialize signal self-pipe", out);
    }
    if (@atomicLoad(u32, &g_sig_installed, .acquire) != 0) {
        out.value = abi.tkyUnit();
        return .ok;
    }
    drainFdNonblock(@atomicLoad(i32, &g_sig_pipe_rd, .acquire));
    @atomicStore(u32, &g_sig_pending_mask, 0, .release);

    var mask: std.c.sigset_t = undefined;
    if (sigemptyset(&mask) != 0) {
        return makeIoError("sigemptyset failed", out);
    }
    var sa: std.c.Sigaction = .{
        .handler = .{ .handler = signalTrapHandler },
        .mask = mask,
        .flags = std.c.SA.RESTART,
    };
    if (sigaction(SIG_HUP, &sa, &g_sig_prev_hup) != 0) {
        return makeIoError("failed to install SIGHUP handler", out);
    }
    if (sigaction(SIG_INT, &sa, &g_sig_prev_int) != 0) {
        _ = sigaction(SIG_HUP, &g_sig_prev_hup, null);
        return makeIoError("failed to install SIGINT handler", out);
    }
    if (sigaction(SIG_TERM, &sa, &g_sig_prev_term) != 0) {
        _ = sigaction(SIG_INT, &g_sig_prev_int, null);
        _ = sigaction(SIG_HUP, &g_sig_prev_hup, null);
        return makeIoError("failed to install SIGTERM handler", out);
    }
    @atomicStore(u32, &g_sig_installed, 1, .release);
    out.value = abi.tkyUnit();
    return .ok;
}

pub export fn tky_sys_untrap_signals() callconv(.c) void {
    _ = std.c.pthread_mutex_lock(&g_sig_mu);
    defer _ = std.c.pthread_mutex_unlock(&g_sig_mu);
    if (@atomicLoad(u32, &g_sig_installed, .acquire) == 0) return;
    _ = sigaction(SIG_HUP, &g_sig_prev_hup, null);
    _ = sigaction(SIG_INT, &g_sig_prev_int, null);
    _ = sigaction(SIG_TERM, &g_sig_prev_term, null);
    @atomicStore(u32, &g_sig_installed, 0, .release);
    @atomicStore(u32, &g_sig_pending_mask, 0, .release);
    const wr = @atomicLoad(i32, &g_sig_pipe_wr, .acquire);
    if (wr >= 0) {
        const wake = [1]u8{0};
        _ = std.c.write(wr, &wake, 1);
    }
}

pub export fn tky_sys_take_signal() callconv(.c) TkyVal {
    if (claimPendingSignal()) |sig| {
        return rc.tky_option_some(abi.tkyInt(sig));
    }
    return rc.tky_option_none();
}

pub export fn tky_sys_wait_signal(timeout_ms: i64, out: *TkyOutcome) callconv(.c) TkyStatus {
    if (@atomicLoad(u32, &g_sig_installed, .acquire) == 0) {
        return makeIoError("signal trap not installed; call @sys.trapSignals () first", out);
    }
    if (claimPendingSignal()) |sig| {
        out.value = rc.tky_option_some(abi.tkyInt(sig));
        return .ok;
    }
    if (timeout_ms == 0) {
        out.value = rc.tky_option_none();
        return .ok;
    }
    const rd = @atomicLoad(i32, &g_sig_pipe_rd, .acquire);
    if (rd < 0) return makeIoError("signal trap self-pipe not initialized", out);

    fiber.enterFfiCurrent();
    defer fiber.exitFfiCurrent();

    const has_deadline = timeout_ms > 0;
    const start_ns = fiber.monotonicNowNs();
    const budget_ns: i64 = if (has_deadline)
        std.math.mul(i64, timeout_ms, 1_000_000) catch std.math.maxInt(i64)
    else
        0;
    const deadline_ns: i64 = if (has_deadline) start_ns +| budget_ns else 0;

    while (true) {
        if (claimPendingSignal()) |sig| {
            out.value = rc.tky_option_some(abi.tkyInt(sig));
            return .ok;
        }
        if (@atomicLoad(u32, &g_sig_installed, .acquire) == 0) {
            drainFdNonblock(rd);
            out.value = rc.tky_option_none();
            return .ok;
        }
        var wait_ms: c_int = -1;
        if (has_deadline) {
            const now_ns = fiber.monotonicNowNs();
            if (now_ns >= deadline_ns) {
                out.value = rc.tky_option_none();
                return .ok;
            }
            const rem_ns = deadline_ns - now_ns;
            const rem_ms = @divTrunc(rem_ns + 999_999, 1_000_000);
            wait_ms = if (rem_ms > std.math.maxInt(c_int)) std.math.maxInt(c_int) else @intCast(rem_ms);
        }
        var pfd = [1]std.c.pollfd{.{ .fd = rd, .events = std.c.POLL.IN, .revents = 0 }};
        const prc = std.c.poll(&pfd, 1, wait_ms);
        if (prc < 0) {
            if (std.c._errno().* == EINTR) continue;
            return makeIoError("poll failed while waiting for signal", out);
        }
        if (claimPendingSignal()) |sig| {
            out.value = rc.tky_option_some(abi.tkyInt(sig));
            return .ok;
        }
        if (@atomicLoad(u32, &g_sig_installed, .acquire) == 0) {
            drainFdNonblock(rd);
            out.value = rc.tky_option_none();
            return .ok;
        }
        if (prc > 0 and (pfd[0].revents & std.c.POLL.IN) != 0) {
            drainFdNonblock(rd);
        }
    }
}

pub export fn tky_sys_os() callconv(.c) TkyVal {
    const name: [*:0]const u8 = switch (builtin.target.os.tag) {
        .linux => "linux",
        .macos => "macos",
        .windows => "windows",
        .freebsd => "freebsd",
        .wasi => "wasi",
        else => @tagName(builtin.target.os.tag),
    };
    return string.tky_str_from_cstr(name);
}

pub export fn tky_sys_arch() callconv(.c) TkyVal {
    const name: [*:0]const u8 = switch (builtin.target.cpu.arch) {
        .x86_64 => "x86_64",
        .aarch64 => "aarch64",
        .wasm32 => "wasm32",
        .wasm64 => "wasm64",
        .riscv64 => "riscv64",
        else => @tagName(builtin.target.cpu.arch),
    };
    return string.tky_str_from_cstr(name);
}

pub export fn tky_sys_hostname(out: *TkyOutcome) callconv(.c) TkyStatus {
    var buf: [256]u8 = @splat(0);
    if (std.c.gethostname(&buf, buf.len - 1) == 0) {
        buf[buf.len - 1] = 0;
        out.value = string.tky_str_from_cstr(@ptrCast(&buf));
        return .ok;
    }
    const err = std.c._errno().*;
    var msg: [256]u8 = undefined;
    _ = snprintf(&msg, msg.len, "gethostname failed: %s", strerror(err));
    return makeIoError(@ptrCast(&msg), out);
}

// ============================================================================
// Area 2: Structured Subprocess Control (@proc.exec, spawn, wait, kill, pipe)
// ============================================================================

fn normalizeMaxRss(ru: std.c.rusage) TkyVal {
    if (ru.maxrss <= 0) return rc.tky_option_none();
    const raw: i64 = @intCast(ru.maxrss);
    const bytes: i64 = if (comptime is_darwin)
        raw
    else
        std.math.mul(i64, raw, 1024) catch std.math.maxInt(i64);
    return rc.tky_option_some(abi.tkyInt(bytes));
}

fn recordField(rec: TkyVal, idx: u32) ?TkyVal {
    if (rec.tag != abi.TKY_TAG_OBJ) return null;
    const obj = rec.payload.obj orelse return null;
    if (obj.kind != abi.TKY_OBJ_RECORD) return null;
    const box: *const abi.TkyBox = @ptrCast(@alignCast(obj));
    if (idx >= box.len) return null;
    return rc.retain(box.fieldsConstPtr()[idx]);
}

fn optionStringBorrow(opt: TkyVal, out_val: *TkyVal) bool {
    out_val.* = abi.tkyUnit();
    if (rc.tky_box_tag(opt) == 1) {
        out_val.* = rc.tky_box_get(opt, 0);
        return true;
    }
    return false;
}

const OwnedArgv = struct {
    argv: [*:null]?[*:0]const u8,
    retained: ?[*]TkyVal,
    extra_n: usize,

    fn deinit(self: *OwnedArgv) void {
        if (self.retained) |ret| {
            for (0..self.extra_n) |i| rc.release(ret[i]);
            std.c.free(ret);
        }
        std.c.free(@ptrCast(self.argv));
    }
};

fn buildArgv(prog_z: [*:0]const u8, args_list: TkyVal, out: *TkyOutcome) ?OwnedArgv {
    var argc_extra = collections.tky_array_len(args_list);
    if (argc_extra < 0) argc_extra = 0;
    const extra_n: usize = @intCast(argc_extra);
    if (extra_n > std.math.maxInt(usize) - 2) rc.tky_oom_abort("buildArgv");
    const total = extra_n + 2;
    const argv: [*:null]?[*:0]const u8 = @ptrCast(@alignCast(rc.xcalloc(total, @sizeOf(?[*:0]const u8), "buildArgv").?));
    const retained: ?[*]TkyVal = if (extra_n > 0)
        @ptrCast(@alignCast(rc.xcalloc(extra_n, @sizeOf(TkyVal), "buildArgv")))
    else
        null;
    argv[0] = prog_z;
    for (0..extra_n) |i| {
        const val = collections.tky_array_get(args_list, @intCast(i));
        retained.?[i] = val;
        argv[i + 1] = string.strAsCstrNoNul(val) orelse {
            for (0..i + 1) |j| rc.release(retained.?[j]);
            std.c.free(retained);
            std.c.free(@ptrCast(argv));
            _ = makeIoError("process argument contains embedded NUL byte", out);
            return null;
        };
    }
    argv[extra_n + 1] = null;
    return .{ .argv = argv, .retained = retained, .extra_n = extra_n };
}

const EnvEntry = struct {
    key: []const u8,
    entry_z: [*:0]u8,
};

const OwnedEnv = struct {
    envp: [*:null]?[*:0]const u8,
    allocated: ?[*][*:0]u8,
    alloc_len: usize,

    fn deinit(self: *OwnedEnv) void {
        if (self.allocated) |items| {
            for (0..self.alloc_len) |i| std.c.free(items[i]);
            std.c.free(@ptrCast(items));
        }
        std.c.free(@ptrCast(self.envp));
    }
};

fn keyMatchesEnvEntry(entry: [*:0]const u8, key: []const u8) bool {
    const span = std.mem.span(entry);
    return span.len > key.len and span[key.len] == '=' and std.mem.eql(u8, span[0..key.len], key);
}

fn buildOverlayEnv(env_arr: TkyVal, out: *TkyOutcome) ?OwnedEnv {
    const raw_len = collections.tky_array_len(env_arr);
    const n_over: usize = if (raw_len > 0) @intCast(raw_len) else 0;

    var over_items: ?[*]EnvEntry = null;
    var over_len: usize = 0;
    defer {
        if (over_items) |items| {
            for (0..over_len) |i| std.c.free(items[i].entry_z);
            std.c.free(@ptrCast(items));
        }
    }

    if (n_over > 0) {
        over_items = @ptrCast(@alignCast(rc.xcalloc(n_over, @sizeOf(EnvEntry), "buildOverlayEnv").?));
        for (0..n_over) |i| {
            const pair = collections.tky_array_get(env_arr, @intCast(i));
            defer rc.release(pair);
            const k_val = rc.tky_box_get(pair, 0);
            defer rc.release(k_val);
            const v_val = rc.tky_box_get(pair, 1);
            defer rc.release(v_val);
            const k_z = string.strAsCstrNoNul(k_val) orelse {
                _ = makeIoError("env key contains embedded NUL byte", out);
                return null;
            };
            const v_z = string.strAsCstrNoNul(v_val) orelse {
                _ = makeIoError("env value contains embedded NUL byte", out);
                return null;
            };
            const k_slice = std.mem.span(k_z);
            const v_slice = std.mem.span(v_z);
            if (k_slice.len == 0) {
                _ = makeIoError("env key must not be empty", out);
                return null;
            }
            if (std.mem.indexOfScalar(u8, k_slice, '=') != null) {
                _ = makeIoError("env key must not contain '='", out);
                return null;
            }
            const total_len = k_slice.len + 1 + v_slice.len + 1;
            const entry_raw = std.c.malloc(total_len) orelse rc.tky_oom_abort("buildOverlayEnv");
            const entry_buf: [*]u8 = @ptrCast(entry_raw);
            @memcpy(entry_buf[0..k_slice.len], k_slice);
            entry_buf[k_slice.len] = '=';
            @memcpy(entry_buf[k_slice.len + 1 .. k_slice.len + 1 + v_slice.len], v_slice);
            entry_buf[total_len - 1] = 0;
            const entry_z: [*:0]u8 = @ptrCast(entry_buf);
            var replaced = false;
            for (0..over_len) |j| {
                if (std.mem.eql(u8, over_items.?[j].key, k_slice)) {
                    std.c.free(over_items.?[j].entry_z);
                    over_items.?[j] = .{ .key = entry_buf[0..k_slice.len], .entry_z = entry_z };
                    replaced = true;
                    break;
                }
            }
            if (!replaced) {
                over_items.?[over_len] = .{ .key = entry_buf[0..k_slice.len], .entry_z = entry_z };
                over_len += 1;
            }
        }
    }

    var parent_count: usize = 0;
    const parent = getEnviron();
    if (parent) |ep| {
        while (ep[parent_count] != null) : (parent_count += 1) {}
    }
    const max_total = parent_count + over_len + 1;
    const envp: [*:null]?[*:0]const u8 = @ptrCast(@alignCast(rc.xcalloc(max_total, @sizeOf(?[*:0]const u8), "buildOverlayEnv").?));
    const transferred = over_len;
    const allocated: ?[*][*:0]u8 = if (transferred > 0)
        @ptrCast(@alignCast(rc.xcalloc(transferred, @sizeOf([*:0]u8), "buildOverlayEnv")))
    else
        null;

    var pos: usize = 0;
    if (parent) |ep| {
        for (0..parent_count) |i| {
            const ent = ep[i] orelse continue;
            var shadowed = false;
            for (0..transferred) |j| {
                if (keyMatchesEnvEntry(ent, over_items.?[j].key)) {
                    shadowed = true;
                    break;
                }
            }
            if (!shadowed) {
                envp[pos] = ent;
                pos += 1;
            }
        }
    }
    for (0..transferred) |j| {
        envp[pos] = over_items.?[j].entry_z;
        allocated.?[j] = over_items.?[j].entry_z;
        pos += 1;
    }
    envp[pos] = null;
    if (over_items) |items| {
        std.c.free(@ptrCast(items));
        over_items = null;
        over_len = 0;
    }
    return .{ .envp = envp, .allocated = allocated, .alloc_len = transferred };
}

fn addLinuxCloseExcept(actions: *SpawnFileActions, keep0: std.c.fd_t, keep1: std.c.fd_t, keep2: std.c.fd_t) void {
    if (comptime !is_linux) return;
    if (openDirCloexec("/proc/self/fd", false)) |d| {
        const self_dfd = dirfd(d);
        defer _ = std.c.closedir(d);
        while (std.c.readdir(d)) |ent| {
            const name = std.mem.sliceTo(&ent.name, 0);
            const fd = std.fmt.parseInt(std.c.fd_t, name, 10) catch continue;
            if (fd < 3 or fd == self_dfd or fd == keep0 or fd == keep1 or fd == keep2) continue;
            _ = posix_spawn_file_actions_addclose(actions, fd);
        }
        return;
    }
    var fd: std.c.fd_t = 3;
    while (fd < 1024) : (fd += 1) {
        if (fd == keep0 or fd == keep1 or fd == keep2) continue;
        _ = posix_spawn_file_actions_addclose(actions, fd);
    }
}

fn spawnChildLinuxCleanRss(
    prog_z: [*:0]const u8,
    argv: [*:null]const ?[*:0]const u8,
    envp: [*:null]const ?[*:0]const u8,
    cwd_z: ?[*:0]const u8,
    stdin_fd: std.c.fd_t,
    stdout_fd: std.c.fd_t,
    stderr_fd: std.c.fd_t,
    out: *TkyOutcome,
) ?std.c.pid_t {
    if (comptime !is_linux) unreachable;
    const linux = std.os.linux;

    const sc_page = std.c.sysconf(@backingInt(std.c._SC.PAGESIZE));
    const page_size: usize = if (sc_page > 0) @intCast(sc_page) else 4096;

    const prog_slice = std.mem.span(prog_z);
    const has_slash = std.mem.indexOfScalar(u8, prog_slice, '/') != null;
    const path_slice: []const u8 = if (has_slash) "" else blk: {
        if (getEnviron()) |ep| {
            var i: usize = 0;
            while (ep[i]) |ent| : (i += 1) {
                const span = std.mem.span(ent);
                if (span.len >= 5 and std.mem.eql(u8, span[0..5], "PATH=")) {
                    break :blk span[5..];
                }
            }
        }
        break :blk "/usr/local/bin:/usr/bin:/bin";
    };

    var argc: usize = 0;
    while (argv[argc] != null) : (argc += 1) {}
    var envc: usize = 0;
    while (envp[envc] != null) : (envc += 1) {}

    // Single page-aligned anonymous keep buffer holds all execve inputs so child
    // madvise(MADV_DONTNEED) never discards argv/envp/prog/cwd/PATH even after VMA merging.
    var total: usize = 0;
    const argv_ptrs_bytes = std.math.mul(usize, argc + 1, @sizeOf(?[*:0]const u8)) catch return makeIoErrorNull("process argv size overflow", out);
    const envp_ptrs_bytes = std.math.mul(usize, envc + 1, @sizeOf(?[*:0]const u8)) catch return makeIoErrorNull("process envp size overflow", out);
    total = std.math.add(usize, total, argv_ptrs_bytes) catch return makeIoErrorNull("process spawn buffer overflow", out);
    total = std.math.add(usize, total, envp_ptrs_bytes) catch return makeIoErrorNull("process spawn buffer overflow", out);
    total = std.math.add(usize, total, prog_slice.len + 1) catch return makeIoErrorNull("process spawn buffer overflow", out);
    if (cwd_z) |cz| {
        total = std.math.add(usize, total, std.mem.len(cz) + 1) catch return makeIoErrorNull("process spawn buffer overflow", out);
    }
    total = std.math.add(usize, total, path_slice.len) catch return makeIoErrorNull("process spawn buffer overflow", out);
    for (0..argc) |i| {
        total = std.math.add(usize, total, std.mem.len(argv[i].?) + 1) catch return makeIoErrorNull("process spawn buffer overflow", out);
    }
    for (0..envc) |i| {
        total = std.math.add(usize, total, std.mem.len(envp[i].?) + 1) catch return makeIoErrorNull("process spawn buffer overflow", out);
    }
    const map_len = std.mem.alignForward(usize, if (total == 0) page_size else total, page_size);
    const map_rc = linux.mmap(
        null,
        map_len,
        .{ .READ = true, .WRITE = true },
        .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
        -1,
        0,
    );
    if (linux.errno(map_rc) != .SUCCESS) {
        return makeIoErrorNull("failed to allocate child exec buffer", out);
    }
    const keep_ptr: [*]u8 = @ptrFromInt(map_rc);
    const keep_lo: usize = map_rc;
    const keep_hi: usize = map_rc + map_len;
    defer _ = linux.munmap(@ptrCast(keep_ptr), map_len);

    var off: usize = 0;
    const k_argv: [*:null]?[*:0]const u8 = @ptrCast(@alignCast(keep_ptr + off));
    off += argv_ptrs_bytes;
    const k_envp: [*:null]?[*:0]const u8 = @ptrCast(@alignCast(keep_ptr + off));
    off += envp_ptrs_bytes;
    const k_prog_z: [*:0]const u8 = copyZIntoKeep(keep_ptr, &off, prog_slice);
    const k_cwd_z: ?[*:0]const u8 = if (cwd_z) |cz| copyZIntoKeep(keep_ptr, &off, std.mem.span(cz)) else null;
    const k_path: []const u8 = if (path_slice.len > 0) blk: {
        const dst = keep_ptr[off .. off + path_slice.len];
        @memcpy(dst, path_slice);
        off += path_slice.len;
        break :blk dst;
    } else "";
    for (0..argc) |i| {
        k_argv[i] = copyZIntoKeep(keep_ptr, &off, std.mem.span(argv[i].?));
    }
    k_argv[argc] = null;
    for (0..envc) |i| {
        k_envp[i] = copyZIntoKeep(keep_ptr, &off, std.mem.span(envp[i].?));
    }
    k_envp[envc] = null;

    var err_pipe: [2]std.c.fd_t = .{ -1, -1 };
    if (capturePipe(&err_pipe) != 0 or !moveFdAboveStdio(&err_pipe[0]) or !moveFdAboveStdio(&err_pipe[1])) {
        closeFd(&err_pipe[0]);
        closeFd(&err_pipe[1]);
        return makeIoErrorNull("failed to create exec error pipe", out);
    }

    const pid = std.c.fork();
    if (pid < 0) {
        const err = std.c._errno().*;
        closeFd(&err_pipe[0]);
        closeFd(&err_pipe[1]);
        var msg: [512]u8 = undefined;
        _ = snprintf(&msg, msg.len, "failed to fork '%s': %s", prog_z, strerror(err));
        _ = makeIoError(@ptrCast(&msg), out);
        return null;
    }
    if (pid == 0) {
        linuxChildExec(
            k_prog_z,
            k_argv,
            k_envp,
            k_cwd_z,
            k_path,
            stdin_fd,
            stdout_fd,
            stderr_fd,
            err_pipe[0],
            err_pipe[1],
            keep_lo,
            keep_hi,
            page_size,
        );
    }

    closeFd(&err_pipe[1]);
    var child_errno: i32 = 0;
    var read_bytes: usize = 0;
    const dst_bytes: [*]u8 = @ptrCast(&child_errno);
    while (read_bytes < @sizeOf(i32)) {
        const n = std.c.read(err_pipe[0], dst_bytes + read_bytes, @sizeOf(i32) - read_bytes);
        if (n > 0) {
            read_bytes += @intCast(n);
            continue;
        }
        if (n < 0 and std.c._errno().* == EINTR) continue;
        break;
    }
    closeFd(&err_pipe[0]);

    if (read_bytes == @sizeOf(i32)) {
        var st: c_int = 0;
        var ru: std.c.rusage = undefined;
        _ = waitPidRusage(pid, &st, &ru);
        var msg: [512]u8 = undefined;
        _ = snprintf(&msg, msg.len, "failed to spawn '%s': %s", prog_z, strerror(child_errno));
        _ = makeIoError(@ptrCast(&msg), out);
        return null;
    }
    return pid;
}

fn makeIoErrorNull(msg: [*:0]const u8, out: *TkyOutcome) ?std.c.pid_t {
    _ = makeIoError(msg, out);
    return null;
}

fn copyZIntoKeep(base: [*]u8, off: *usize, slice: []const u8) [*:0]const u8 {
    const start = off.*;
    if (slice.len > 0) {
        @memcpy(base[start .. start + slice.len], slice);
    }
    base[start + slice.len] = 0;
    off.* = start + slice.len + 1;
    return @ptrCast(base + start);
}

fn linuxWriteErrno(fd: std.os.linux.fd_t, err_code: i32) void {
    const linux = std.os.linux;
    const bytes = std.mem.asBytes(&err_code);
    var sent: usize = 0;
    while (sent < bytes.len) {
        const rc_w = linux.write(fd, bytes.ptr + sent, bytes.len - sent);
        const e = linux.errno(rc_w);
        if (e == .INTR) continue;
        if (e != .SUCCESS or rc_w == 0) break;
        sent += rc_w;
    }
}

const AddrRange = struct {
    lo: usize,
    hi: usize,
};

fn linuxAlignForwardSafe(addr: usize, page_size: usize) usize {
    const max_aligned = std.math.maxInt(usize) - (page_size - 1);
    const clamped = @min(addr, max_aligned);
    return std.mem.alignForward(usize, clamped, page_size);
}

fn linuxMadviseExcluding(lo: usize, hi: usize, excludes: []const AddrRange) void {
    if (lo == 0 or hi <= lo) return;
    if (excludes.len == 0) {
        _ = std.os.linux.madvise(@ptrFromInt(lo), hi - lo, std.os.linux.MADV.DONTNEED);
        return;
    }
    const ex = excludes[0];
    const rest = excludes[1..];
    if (ex.hi <= ex.lo or hi <= ex.lo or lo >= ex.hi) {
        linuxMadviseExcluding(lo, hi, rest);
        return;
    }
    if (lo < ex.lo) {
        linuxMadviseExcluding(lo, ex.lo, rest);
    }
    if (hi > ex.hi) {
        linuxMadviseExcluding(ex.hi, hi, rest);
    }
}

fn linuxParseHex(s: []const u8, pos: *usize) ?usize {
    var val: usize = 0;
    var saw = false;
    while (pos.* < s.len) {
        const ch = s[pos.*];
        const d: usize = if (ch >= '0' and ch <= '9')
            ch - '0'
        else if (ch >= 'a' and ch <= 'f')
            ch - 'a' + 10
        else if (ch >= 'A' and ch <= 'F')
            ch - 'A' + 10
        else
            break;
        val = (val << 4) | d;
        pos.* += 1;
        saw = true;
    }
    return if (saw) val else null;
}

fn linuxGetThreadPointer() usize {
    return switch (builtin.cpu.arch) {
        .x86_64 => switch (@sizeOf(usize)) {
            8 => asm volatile ("movq %%fs:0, %[ret]"
                : [ret] "=r" (-> usize),
            ),
            4 => asm volatile ("movl %%fs:0, %[ret]"
                : [ret] "=r" (-> usize),
            ),
            else => 0,
        },
        .aarch64, .aarch64_be => asm volatile ("mrs %[ret], tpidr_el0"
            : [ret] "=r" (-> usize),
        ),
        .riscv32, .riscv64 => asm volatile ("mv %[ret], tp"
            : [ret] "=r" (-> usize),
        ),
        .x86 => asm volatile ("movl %%gs:0, %[ret]"
            : [ret] "=r" (-> usize),
        ),
        else => 0,
    };
}

fn linuxClearInheritedRss(keep_lo: usize, keep_hi: usize, page_size: usize) void {
    if (comptime !is_linux or builtin.sanitize_thread) return;
    const linux = std.os.linux;

    var stack_anchor: u8 = 0;
    const sp: usize = @intFromPtr(&stack_anchor);
    const guard: usize = 128 * 1024;
    const stack_lo = std.mem.alignBackward(usize, sp -| guard, page_size);
    const stack_hi = linuxAlignForwardSafe(sp +| guard, page_size);

    const tp = linuxGetThreadPointer();
    const tls_guard: usize = 64 * 1024;
    const tls_range: AddrRange = if (tp != 0) .{
        .lo = std.mem.alignBackward(usize, tp -| tls_guard, page_size),
        .hi = linuxAlignForwardSafe(tp +| tls_guard, page_size),
    } else .{ .lo = 0, .hi = 0 };
    const excludes = [3]AddrRange{
        .{ .lo = stack_lo, .hi = stack_hi },
        .{ .lo = keep_lo, .hi = keep_hi },
        tls_range,
    };
    var prev_file_rw_hi: usize = 0;

    const maps_rc = linux.openat(linux.AT.FDCWD, "/proc/self/maps", .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(maps_rc) == .SUCCESS) {
        const maps_fd: linux.fd_t = @intCast(maps_rc);
        var buf: [4096]u8 = undefined;
        var used: usize = 0;
        var skip_line = false;
        while (true) {
            const nr = linux.read(maps_fd, buf[used..].ptr, buf.len - used);
            const re = linux.errno(nr);
            if (re == .INTR) continue;
            if (re != .SUCCESS) break;
            if (nr == 0) break;
            used += nr;

            var start: usize = 0;
            while (start < used) {
                var nl = start;
                while (nl < used and buf[nl] != '\n') : (nl += 1) {}
                if (nl == used) break;
                const line = buf[start..nl];
                start = nl + 1;
                if (skip_line) {
                    skip_line = false;
                    prev_file_rw_hi = 0;
                    continue;
                }
                linuxProcessMapsLine(line, &excludes, &prev_file_rw_hi);
            }
            if (start == 0 and used == buf.len) {
                skip_line = true;
                prev_file_rw_hi = 0;
                used = 0;
            } else if (start > 0) {
                const rem = used - start;
                if (rem > 0) {
                    for (0..rem) |k| buf[k] = buf[start + k];
                }
                used = rem;
            }
        }
        _ = linux.close(maps_fd);
    }

    const cr_rc = linux.openat(linux.AT.FDCWD, "/proc/self/clear_refs", .{ .ACCMODE = .WRONLY, .CLOEXEC = true }, 0);
    if (linux.errno(cr_rc) == .SUCCESS) {
        const cr_fd: linux.fd_t = @intCast(cr_rc);
        const five = "5";
        _ = linux.write(cr_fd, five.ptr, 1);
        _ = linux.close(cr_fd);
    }
}

fn linuxProcessMapsLine(line: []const u8, excludes: []const AddrRange, prev_file_rw_hi: *usize) void {
    var pos: usize = 0;
    const lo = linuxParseHex(line, &pos) orelse {
        prev_file_rw_hi.* = 0;
        return;
    };
    if (pos >= line.len or line[pos] != '-') {
        prev_file_rw_hi.* = 0;
        return;
    }
    pos += 1;
    const hi = linuxParseHex(line, &pos) orelse {
        prev_file_rw_hi.* = 0;
        return;
    };
    if (hi <= lo or (hi - lo) > (@as(usize, 64) << 30)) {
        prev_file_rw_hi.* = 0;
        return;
    }
    if (pos >= line.len or line[pos] != ' ') {
        prev_file_rw_hi.* = 0;
        return;
    }
    pos += 1;
    if (pos + 4 > line.len) {
        prev_file_rw_hi.* = 0;
        return;
    }
    const perms = line[pos .. pos + 4];
    pos += 4;

    // Skip offset, dev, inode fields (3 whitespace-separated tokens).
    var fields_left: usize = 3;
    while (fields_left > 0) : (fields_left -= 1) {
        while (pos < line.len and (line[pos] == ' ' or line[pos] == '\t')) : (pos += 1) {}
        while (pos < line.len and line[pos] != ' ' and line[pos] != '\t') : (pos += 1) {}
    }
    while (pos < line.len and (line[pos] == ' ' or line[pos] == '\t')) : (pos += 1) {}
    var end = line.len;
    while (end > pos and (line[end - 1] == '\r' or line[end - 1] == ' ' or line[end - 1] == '\t')) : (end -= 1) {}
    const path = line[pos..end];
    if (path.len > 0) {
        if (path[0] == '/' and perms[1] == 'w' and perms[3] == 'p') {
            prev_file_rw_hi.* = hi;
            return;
        }
        prev_file_rw_hi.* = 0;
        if (std.mem.eql(u8, path, "[heap]") and perms[1] == 'w' and perms[2] == '-' and perms[3] == 'p') {
            linuxMadviseExcluding(lo, hi, excludes);
        }
        return;
    }

    const file_bss_hi = prev_file_rw_hi.*;
    prev_file_rw_hi.* = 0;
    if (perms[1] != 'w' or perms[2] != '-' or perms[3] != 'p') return;
    var madv_lo = lo;
    if (lo == file_bss_hi) {
        const bss_keep: usize = 256 * 1024;
        if (hi - lo <= bss_keep) return;
        madv_lo = lo + bss_keep;
    }
    linuxMadviseExcluding(madv_lo, hi, excludes);
}

noinline fn linuxChildExec(
    prog_z: [*:0]const u8,
    argv: [*:null]const ?[*:0]const u8,
    envp: [*:null]const ?[*:0]const u8,
    cwd_z: ?[*:0]const u8,
    path_slice: []const u8,
    stdin_fd: std.c.fd_t,
    stdout_fd: std.c.fd_t,
    stderr_fd: std.c.fd_t,
    err_rd: std.c.fd_t,
    err_wr: std.c.fd_t,
    keep_lo: usize,
    keep_hi: usize,
    page_size: usize,
) noreturn {
    if (comptime !is_linux) unreachable;
    const linux = std.os.linux;

    _ = linux.close(err_rd);

    var report_fd: linux.fd_t = err_wr;
    if (stdin_fd >= 0) {
        const r = linux.dup3(stdin_fd, STDIN_FILENO, 0);
        if (linux.errno(r) != .SUCCESS) {
            linuxWriteErrno(report_fd, @backingInt(linux.errno(r)));
            linux.exit_group(127);
        }
    }
    if (stdout_fd >= 0) {
        const r = linux.dup3(stdout_fd, STDOUT_FILENO, 0);
        if (linux.errno(r) != .SUCCESS) {
            linuxWriteErrno(report_fd, @backingInt(linux.errno(r)));
            linux.exit_group(127);
        }
    }
    if (stderr_fd >= 0) {
        const r = linux.dup3(stderr_fd, STDERR_FILENO, 0);
        if (linux.errno(r) != .SUCCESS) {
            linuxWriteErrno(report_fd, @backingInt(linux.errno(r)));
            linux.exit_group(127);
        }
    }
    if (err_wr != 3) {
        const r = linux.dup3(err_wr, 3, @bitCast(linux.O{ .CLOEXEC = true }));
        if (linux.errno(r) != .SUCCESS) {
            linuxWriteErrno(report_fd, @backingInt(linux.errno(r)));
            linux.exit_group(127);
        }
        report_fd = 3;
    } else {
        _ = linux.fcntl(3, linux.F.SETFD, linux.FD_CLOEXEC);
    }

    const cr = linux.close_range(4, std.math.maxInt(linux.fd_t), .{ .UNSHARE = false, .CLOEXEC = false });
    if (linux.errno(cr) != .SUCCESS) {
        if (stdin_fd >= 4) _ = linux.close(stdin_fd);
        if (stdout_fd >= 4) _ = linux.close(stdout_fd);
        if (stderr_fd >= 4) _ = linux.close(stderr_fd);
        if (err_wr >= 4) _ = linux.close(err_wr);
        var fd: linux.fd_t = 4;
        while (fd < 1024) : (fd += 1) {
            _ = linux.close(fd);
        }
    }

    if (cwd_z) |cz| {
        const ch = linux.chdir(cz);
        const ce = linux.errno(ch);
        if (ce != .SUCCESS) {
            linuxWriteErrno(report_fd, @backingInt(ce));
            linux.exit_group(127);
        }
    }

    linuxClearInheritedRss(keep_lo, keep_hi, page_size);

    const prog_slice = std.mem.span(prog_z);
    if (std.mem.indexOfScalar(u8, prog_slice, '/') != null) {
        const ex = linux.execve(prog_z, argv, envp);
        linuxWriteErrno(report_fd, @backingInt(linux.errno(ex)));
        linux.exit_group(127);
    }

    var cand: [4096]u8 = undefined;
    var saved_errno: i32 = @backingInt(linux.E.NOENT);
    var p_start: usize = 0;
    while (p_start <= path_slice.len) {
        var p_end = p_start;
        while (p_end < path_slice.len and path_slice[p_end] != ':') : (p_end += 1) {}
        const seg = if (p_end == p_start) "." else path_slice[p_start..p_end];
        const need_slash = seg.len == 0 or seg[seg.len - 1] != '/';
        const full_len = seg.len + @as(usize, @intFromBool(need_slash)) + prog_slice.len;
        if (full_len + 1 <= cand.len) {
            @memcpy(cand[0..seg.len], seg);
            var idx = seg.len;
            if (need_slash) {
                cand[idx] = '/';
                idx += 1;
            }
            @memcpy(cand[idx .. idx + prog_slice.len], prog_slice);
            cand[idx + prog_slice.len] = 0;
            const ex = linux.execve(@ptrCast(&cand), argv, envp);
            const e = linux.errno(ex);
            if (e == .NOENT or e == .NOTDIR) {
                // Keep searching remaining PATH entries.
            } else if (e == .ACCES or e == .ISDIR or e == .PERM) {
                saved_errno = @backingInt(linux.E.ACCES);
            } else {
                linuxWriteErrno(report_fd, @backingInt(e));
                linux.exit_group(127);
            }
        } else {
            if (saved_errno == @backingInt(linux.E.NOENT)) {
                saved_errno = @backingInt(linux.E.NAMETOOLONG);
            }
        }
        if (p_end == path_slice.len) break;
        p_start = p_end + 1;
    }

    linuxWriteErrno(report_fd, saved_errno);
    linux.exit_group(127);
}

fn spawnChild(
    prog_z: [*:0]const u8,
    argv: [*:null]const ?[*:0]const u8,
    envp: [*:null]const ?[*:0]const u8,
    cwd_z: ?[*:0]const u8,
    stdin_fd: std.c.fd_t,
    stdout_fd: std.c.fd_t,
    stderr_fd: std.c.fd_t,
    clean_rss: bool,
    out: *TkyOutcome,
) ?std.c.pid_t {
    if (is_linux and clean_rss) {
        return spawnChildLinuxCleanRss(prog_z, argv, envp, cwd_z, stdin_fd, stdout_fd, stderr_fd, out);
    }
    var pid: std.c.pid_t = 0;
    var spawn_rc: c_int = 0;
    if (comptime is_darwin) {
        var attr: std.c.posix_spawnattr_t = undefined;
        const attr_rc = std.c.posix_spawnattr_init(&attr);
        defer if (attr_rc == 0) {
            _ = std.c.posix_spawnattr_destroy(&attr);
        };
        if (attr_rc == 0) {
            _ = std.c.posix_spawnattr_setflags(&attr, .{ .CLOEXEC_DEFAULT = true });
        }
        var actions: SpawnFileActions = undefined;
        const act_rc = posix_spawn_file_actions_init(&actions);
        defer if (act_rc == 0) {
            _ = posix_spawn_file_actions_destroy(&actions);
        };
        if (attr_rc == 0 and act_rc == 0) {
            if (stdin_fd >= 0) {
                spawn_rc = posix_spawn_file_actions_adddup2(&actions, stdin_fd, STDIN_FILENO);
            } else if (std.c.fcntl(STDIN_FILENO, std.c.F.GETFD, @as(c_int, 0)) != -1) {
                spawn_rc = std.c.posix_spawn_file_actions_addinherit_np(&actions, STDIN_FILENO);
            }
            if (spawn_rc == 0) {
                if (stdout_fd >= 0) {
                    spawn_rc = posix_spawn_file_actions_adddup2(&actions, stdout_fd, STDOUT_FILENO);
                } else if (std.c.fcntl(STDOUT_FILENO, std.c.F.GETFD, @as(c_int, 0)) != -1) {
                    spawn_rc = std.c.posix_spawn_file_actions_addinherit_np(&actions, STDOUT_FILENO);
                }
            }
            if (spawn_rc == 0) {
                if (stderr_fd >= 0) {
                    spawn_rc = posix_spawn_file_actions_adddup2(&actions, stderr_fd, STDERR_FILENO);
                } else if (std.c.fcntl(STDERR_FILENO, std.c.F.GETFD, @as(c_int, 0)) != -1) {
                    spawn_rc = std.c.posix_spawn_file_actions_addinherit_np(&actions, STDERR_FILENO);
                }
            }
            if (spawn_rc == 0) {
                if (cwd_z) |c| spawn_rc = posix_spawn_file_actions_addchdir_np(&actions, c);
            }
            if (spawn_rc == 0) {
                spawn_rc = posix_spawnp(&pid, prog_z, &actions, @ptrCast(&attr), argv, envp);
            }
        } else {
            spawn_rc = if (attr_rc != 0) attr_rc else act_rc;
        }
    } else {
        var actions: SpawnFileActions = .{};
        const act_rc = posix_spawn_file_actions_init(&actions);
        defer if (act_rc == 0) {
            _ = posix_spawn_file_actions_destroy(&actions);
        };
        if (act_rc == 0) {
            addLinuxCloseExcept(&actions, stdin_fd, stdout_fd, stderr_fd);
            if (stdin_fd >= 0) spawn_rc = posix_spawn_file_actions_adddup2(&actions, stdin_fd, STDIN_FILENO);
            if (spawn_rc == 0 and stdout_fd >= 0) spawn_rc = posix_spawn_file_actions_adddup2(&actions, stdout_fd, STDOUT_FILENO);
            if (spawn_rc == 0 and stderr_fd >= 0) spawn_rc = posix_spawn_file_actions_adddup2(&actions, stderr_fd, STDERR_FILENO);
            if (spawn_rc == 0) {
                if (stdin_fd >= 3 and stdin_fd != stdout_fd and stdin_fd != stderr_fd) {
                    _ = posix_spawn_file_actions_addclose(&actions, stdin_fd);
                }
                if (stdout_fd >= 3 and stdout_fd != stderr_fd) {
                    _ = posix_spawn_file_actions_addclose(&actions, stdout_fd);
                }
                if (stderr_fd >= 3) {
                    _ = posix_spawn_file_actions_addclose(&actions, stderr_fd);
                }
            }
            if (spawn_rc == 0) {
                if (cwd_z) |c| spawn_rc = posix_spawn_file_actions_addchdir_np(&actions, c);
            }
            if (spawn_rc == 0) {
                spawn_rc = posix_spawnp(&pid, prog_z, &actions, null, argv, envp);
            }
        } else {
            spawn_rc = act_rc;
        }
    }
    if (spawn_rc != 0) {
        var msg: [512]u8 = undefined;
        _ = snprintf(&msg, msg.len, "failed to spawn '%s': %s", prog_z, strerror(spawn_rc));
        _ = makeIoError(@ptrCast(&msg), out);
        return null;
    }
    return pid;
}

const CapBuf = struct {
    ptr: ?[*]u8 = null,
    len: usize = 0,
    cap: usize = 0,

    fn deinit(self: *CapBuf) void {
        if (self.ptr) |p| std.c.free(p);
        self.* = .{};
    }

    fn toVal(self: *CapBuf) TkyVal {
        if (self.ptr) |p| return string.tky_str_new(p, self.len);
        return string.tky_str_new("", 0);
    }
};

fn closeFd(fd: *std.c.fd_t) void {
    if (fd.* >= 0) {
        _ = std.c.close(fd.*);
        fd.* = -1;
    }
}

fn openDevNullRead() std.c.fd_t {
    var fd = std.c.open("/dev/null", .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
    if (fd >= 0 and !moveFdAboveStdio(&fd)) {
        _ = std.c.close(fd);
        return -1;
    }
    return fd;
}

fn waitPidRusage(pid: std.c.pid_t, status: *c_int, ru: *std.c.rusage) bool {
    ru.* = std.mem.zeroes(std.c.rusage);
    while (wait4(pid, status, 0, ru) < 0) {
        if (std.c._errno().* != EINTR) return false;
    }
    return true;
}

fn forwardSignalsToChildren(forwarded: *u32, pid_a: std.c.pid_t, pid_b: std.c.pid_t) void {
    if (@atomicLoad(u32, &g_sig_installed, .acquire) == 0) return;
    const pending = @atomicLoad(u32, &g_sig_pending_mask, .acquire);
    const unforwarded = pending & ~forwarded.*;
    if (unforwarded == 0) return;
    if ((unforwarded & SIG_BIT_TERM) != 0) {
        if (pid_a > 0) _ = kill(pid_a, SIG_TERM);
        if (pid_b > 0) _ = kill(pid_b, SIG_TERM);
    }
    if ((unforwarded & SIG_BIT_INT) != 0) {
        if (pid_a > 0) _ = kill(pid_a, SIG_INT);
        if (pid_b > 0) _ = kill(pid_b, SIG_INT);
    }
    if ((unforwarded & SIG_BIT_HUP) != 0) {
        if (pid_a > 0) _ = kill(pid_a, SIG_HUP);
        if (pid_b > 0) _ = kill(pid_b, SIG_HUP);
    }
    forwarded.* |= unforwarded;
}

pub export fn tky_proc_exec(prog: TkyVal, args_list: TkyVal, opts: TkyVal, out: *TkyOutcome) callconv(.c) TkyStatus {
    const prog_z = string.strAsCstrNoNul(prog) orelse return makeIoError("program path contains embedded NUL byte", out);
    if (prog_z[0] == 0) return makeIoError("program path must not be empty", out);

    // Sorted fields of opts: [0] cwd, [1] env, [2] stdinBytes, [3] stdinFile.
    const f_cwd = recordField(opts, 0) orelse return makeIoError("invalid proc.exec options record", out);
    defer rc.release(f_cwd);
    const f_env = recordField(opts, 1) orelse return makeIoError("invalid proc.exec options record", out);
    defer rc.release(f_env);
    const f_stdin_bytes = recordField(opts, 2) orelse return makeIoError("invalid proc.exec options record", out);
    defer rc.release(f_stdin_bytes);
    const f_stdin_file = recordField(opts, 3) orelse return makeIoError("invalid proc.exec options record", out);
    defer rc.release(f_stdin_file);

    var cwd_val: TkyVal = abi.tkyUnit();
    const has_cwd = optionStringBorrow(f_cwd, &cwd_val);
    defer rc.release(cwd_val);
    const cwd_z: ?[*:0]const u8 = if (has_cwd)
        (string.strAsCstrNoNul(cwd_val) orelse return makeIoError("cwd contains embedded NUL byte", out))
    else
        null;

    var stdin_bytes_val: TkyVal = abi.tkyUnit();
    const has_stdin_bytes = optionStringBorrow(f_stdin_bytes, &stdin_bytes_val);
    defer rc.release(stdin_bytes_val);
    var stdin_file_val: TkyVal = abi.tkyUnit();
    const has_stdin_file = optionStringBorrow(f_stdin_file, &stdin_file_val);
    defer rc.release(stdin_file_val);
    if (has_stdin_bytes and has_stdin_file) {
        return makeIoError("cannot specify both stdinBytes and stdinFile", out);
    }
    const stdin_file_z: ?[*:0]const u8 = if (has_stdin_file)
        (string.strAsCstrNoNul(stdin_file_val) orelse return makeIoError("stdinFile path contains embedded NUL byte", out))
    else
        null;
    const stdin_slice: []const u8 = if (has_stdin_bytes)
        (if (abi.tkyValAsString(stdin_bytes_val)) |s| s.slice() else "")
    else
        "";

    var argv = buildArgv(prog_z, args_list, out) orelse return .err;
    defer argv.deinit();
    var env = buildOverlayEnv(f_env, out) orelse return .err;
    defer env.deinit();

    fiber.enterFfiCurrent();
    defer fiber.exitFfiCurrent();

    var stdin_pipe: [2]std.c.fd_t = .{ -1, -1 };
    var stdout_pipe: [2]std.c.fd_t = .{ -1, -1 };
    var stderr_pipe: [2]std.c.fd_t = .{ -1, -1 };
    var stdin_file_fd: std.c.fd_t = -1;
    defer {
        closeFd(&stdin_pipe[0]);
        closeFd(&stdin_pipe[1]);
        closeFd(&stdout_pipe[0]);
        closeFd(&stdout_pipe[1]);
        closeFd(&stderr_pipe[0]);
        closeFd(&stderr_pipe[1]);
        closeFd(&stdin_file_fd);
    }

    var child_stdin: std.c.fd_t = -1;
    if (has_stdin_bytes) {
        if (capturePipe(&stdin_pipe) != 0 or !moveFdAboveStdio(&stdin_pipe[0]) or !moveFdAboveStdio(&stdin_pipe[1]) or !setFdNonblock(stdin_pipe[1])) {
            return makeIoError("failed to create stdin pipe", out);
        }
        child_stdin = stdin_pipe[0];
    } else if (stdin_file_z) |sf| {
        stdin_file_fd = std.c.open(sf, .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
        if (stdin_file_fd < 0) {
            var msg: [512]u8 = undefined;
            _ = snprintf(&msg, msg.len, "failed to open stdinFile '%s': %s", sf, strerror(std.c._errno().*));
            return makeIoError(@ptrCast(&msg), out);
        }
        if (!moveFdAboveStdio(&stdin_file_fd)) return makeIoError("failed to dup stdinFile fd", out);
        child_stdin = stdin_file_fd;
    } else {
        stdin_file_fd = openDevNullRead();
        if (stdin_file_fd < 0) return makeIoError("failed to open /dev/null", out);
        child_stdin = stdin_file_fd;
    }

    if (capturePipe(&stdout_pipe) != 0 or capturePipe(&stderr_pipe) != 0 or
        !moveFdAboveStdio(&stdout_pipe[0]) or !moveFdAboveStdio(&stdout_pipe[1]) or
        !moveFdAboveStdio(&stderr_pipe[0]) or !moveFdAboveStdio(&stderr_pipe[1]) or
        !setFdNonblock(stdout_pipe[0]) or !setFdNonblock(stderr_pipe[0]))
    {
        return makeIoError("failed to create output pipes", out);
    }

    const start_ns = fiber.monotonicNowNs();
    const pid = spawnChild(prog_z, argv.argv, env.envp, cwd_z, child_stdin, stdout_pipe[1], stderr_pipe[1], true, out) orelse return .err;

    closeFd(&stdin_pipe[0]);
    closeFd(&stdin_file_fd);
    closeFd(&stdout_pipe[1]);
    closeFd(&stderr_pipe[1]);

    var out_cap: CapBuf = .{};
    defer out_cap.deinit();
    var err_cap: CapBuf = .{};
    defer err_cap.deinit();
    var stdin_off: usize = 0;
    if (has_stdin_bytes and stdin_slice.len == 0) closeFd(&stdin_pipe[1]);

    var chunk: [16384]u8 = undefined;
    while (stdin_pipe[1] >= 0 or stdout_pipe[0] >= 0 or stderr_pipe[0] >= 0) {
        var pfds: [3]std.c.pollfd = undefined;
        var kinds: [3]u8 = undefined;
        var nfds: usize = 0;
        if (stdin_pipe[1] >= 0) {
            pfds[nfds] = .{ .fd = stdin_pipe[1], .events = std.c.POLL.OUT, .revents = 0 };
            kinds[nfds] = 0;
            nfds += 1;
        }
        if (stdout_pipe[0] >= 0) {
            pfds[nfds] = .{ .fd = stdout_pipe[0], .events = std.c.POLL.IN, .revents = 0 };
            kinds[nfds] = 1;
            nfds += 1;
        }
        if (stderr_pipe[0] >= 0) {
            pfds[nfds] = .{ .fd = stderr_pipe[0], .events = std.c.POLL.IN, .revents = 0 };
            kinds[nfds] = 2;
            nfds += 1;
        }
        const prc = std.c.poll(&pfds, @intCast(nfds), -1);
        if (prc < 0) {
            if (std.c._errno().* == EINTR) continue;
            _ = kill(pid, SIG_TERM);
            var st: c_int = 0;
            var ru: std.c.rusage = undefined;
            _ = waitPidRusage(pid, &st, &ru);
            return makeIoError("poll failed during proc.exec", out);
        }
        for (0..nfds) |i| {
            const rev = pfds[i].revents;
            if (rev == 0) continue;
            if (kinds[i] == 0) {
                const rem = stdin_slice[stdin_off..];
                const nw = std.c.write(stdin_pipe[1], rem.ptr, rem.len);
                if (nw > 0) {
                    stdin_off += @intCast(nw);
                    if (stdin_off >= stdin_slice.len) closeFd(&stdin_pipe[1]);
                } else if (nw < 0) {
                    const e = std.c._errno().*;
                    if (e == EINTR or e == EAGAIN) continue;
                    closeFd(&stdin_pipe[1]);
                } else if ((rev & (std.c.POLL.ERR | std.c.POLL.HUP | std.c.POLL.NVAL)) != 0) {
                    closeFd(&stdin_pipe[1]);
                }
            } else {
                const is_out = kinds[i] == 1;
                const fd_ptr = if (is_out) &stdout_pipe[0] else &stderr_pipe[0];
                const dst = if (is_out) &out_cap else &err_cap;
                const nr = std.c.read(fd_ptr.*, &chunk, chunk.len);
                if (nr > 0) {
                    const rc_app = appendBytesRawCapped(&dst.ptr, &dst.len, &dst.cap, &chunk, @intCast(nr), MAX_PROC_CAPTURE_BYTES);
                    if (rc_app != 0) {
                        _ = kill(pid, SIG_TERM);
                        var st: c_int = 0;
                        var ru: std.c.rusage = undefined;
                        _ = waitPidRusage(pid, &st, &ru);
                        return makeIoError(if (rc_app == -2) "process output exceeded capture limit" else "out of memory capturing process output", out);
                    }
                } else if (nr == 0) {
                    closeFd(fd_ptr);
                } else {
                    const e = std.c._errno().*;
                    if (e == EINTR or e == EAGAIN) continue;
                    closeFd(fd_ptr);
                }
            }
        }
    }

    var status: c_int = 0;
    var ru: std.c.rusage = undefined;
    if (!waitPidRusage(pid, &status, &ru)) return makeIoError("wait4 failed", out);
    const end_ns = fiber.monotonicNowNs();
    const wall_ns: i64 = if (end_ns >= start_ns) end_ns - start_ns else 0;

    // Sorted fields: [0] exitCode, [1] maxRssBytes, [2] stderr, [3] stdout, [4] wallNs.
    const rss_v = normalizeMaxRss(ru);
    const err_v = err_cap.toVal();
    const out_v = out_cap.toVal();
    const fields = [5]TkyVal{ abi.tkyInt(@intCast(waitExitCode(status))), rss_v, err_v, out_v, abi.tkyInt(wall_ns) };
    out.value = rc.tky_box_new(abi.TKY_OBJ_RECORD, 0, 5, &fields);
    rc.release(rss_v);
    rc.release(err_v);
    rc.release(out_v);
    return .ok;
}

pub export fn tky_proc_spawn(prog: TkyVal, args_list: TkyVal, opts: TkyVal, out: *TkyOutcome) callconv(.c) TkyStatus {
    const prog_z = string.strAsCstrNoNul(prog) orelse return makeIoError("program path contains embedded NUL byte", out);
    if (prog_z[0] == 0) return makeIoError("program path must not be empty", out);

    // Sorted fields of opts: [0] cwd, [1] env, [2] stdinFile.
    const f_cwd = recordField(opts, 0) orelse return makeIoError("invalid proc.spawn options record", out);
    defer rc.release(f_cwd);
    const f_env = recordField(opts, 1) orelse return makeIoError("invalid proc.spawn options record", out);
    defer rc.release(f_env);
    const f_stdin_file = recordField(opts, 2) orelse return makeIoError("invalid proc.spawn options record", out);
    defer rc.release(f_stdin_file);

    var cwd_val: TkyVal = abi.tkyUnit();
    const has_cwd = optionStringBorrow(f_cwd, &cwd_val);
    defer rc.release(cwd_val);
    const cwd_z: ?[*:0]const u8 = if (has_cwd)
        (string.strAsCstrNoNul(cwd_val) orelse return makeIoError("cwd contains embedded NUL byte", out))
    else
        null;

    var stdin_file_val: TkyVal = abi.tkyUnit();
    const has_stdin_file = optionStringBorrow(f_stdin_file, &stdin_file_val);
    defer rc.release(stdin_file_val);
    const stdin_file_z: ?[*:0]const u8 = if (has_stdin_file)
        (string.strAsCstrNoNul(stdin_file_val) orelse return makeIoError("stdinFile path contains embedded NUL byte", out))
    else
        null;

    var argv = buildArgv(prog_z, args_list, out) orelse return .err;
    defer argv.deinit();
    var env = buildOverlayEnv(f_env, out) orelse return .err;
    defer env.deinit();

    fiber.enterFfiCurrent();
    defer fiber.exitFfiCurrent();

    var stdin_file_fd: std.c.fd_t = -1;
    defer closeFd(&stdin_file_fd);
    if (stdin_file_z) |sf| {
        stdin_file_fd = std.c.open(sf, .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
        if (stdin_file_fd < 0) {
            var msg: [512]u8 = undefined;
            _ = snprintf(&msg, msg.len, "failed to open stdinFile '%s': %s", sf, strerror(std.c._errno().*));
            return makeIoError(@ptrCast(&msg), out);
        }
        if (!moveFdAboveStdio(&stdin_file_fd)) return makeIoError("failed to dup stdinFile fd", out);
    }

    const start_ns = fiber.monotonicNowNs();
    const pid = spawnChild(prog_z, argv.argv, env.envp, cwd_z, stdin_file_fd, -1, -1, true, out) orelse return .err;
    recordSpawnStart(pid, start_ns);
    out.value = abi.tkyInt(@intCast(pid));
    return .ok;
}

pub export fn tky_proc_wait(pid_i64: i64, out: *TkyOutcome) callconv(.c) TkyStatus {
    if (pid_i64 <= 0 or pid_i64 > std.math.maxInt(std.c.pid_t)) {
        return makeIoError("wait pid must be positive", out);
    }
    const pid: std.c.pid_t = @intCast(pid_i64);
    fiber.enterFfiCurrent();
    defer fiber.exitFfiCurrent();

    const wait_start = fiber.monotonicNowNs();
    var status: c_int = 0;
    var ru: std.c.rusage = undefined;
    if (!waitPidRusage(pid, &status, &ru)) {
        var msg: [256]u8 = undefined;
        _ = snprintf(&msg, msg.len, "wait4(%lld) failed: %s", @as(c_longlong, pid_i64), strerror(std.c._errno().*));
        return makeIoError(@ptrCast(&msg), out);
    }
    const end_ns = fiber.monotonicNowNs();
    const start_ns = takeSpawnStart(pid) orelse wait_start;
    const wall_ns: i64 = if (end_ns >= start_ns) end_ns - start_ns else 0;

    // Sorted fields: [0] exitCode, [1] maxRssBytes, [2] wallNs.
    const rss_v = normalizeMaxRss(ru);
    const fields = [3]TkyVal{ abi.tkyInt(@intCast(waitExitCode(status))), rss_v, abi.tkyInt(wall_ns) };
    out.value = rc.tky_box_new(abi.TKY_OBJ_RECORD, 0, 3, &fields);
    rc.release(rss_v);
    return .ok;
}

pub export fn tky_proc_kill(pid: i64, sig: i64, out: *TkyOutcome) callconv(.c) TkyStatus {
    return tky_sys_kill(pid, sig, out);
}

pub export fn tky_proc_pipe(lhs: TkyVal, rhs: TkyVal, out: *TkyOutcome) callconv(.c) TkyStatus {
    // Sorted fields of lhs: [0] args, [1] cwd, [2] env, [3] prog, [4] stdinBytes, [5] stdinFile.
    const l_args = recordField(lhs, 0) orelse return makeIoError("invalid proc.pipe lhs record", out);
    defer rc.release(l_args);
    const l_cwd_opt = recordField(lhs, 1) orelse return makeIoError("invalid proc.pipe lhs record", out);
    defer rc.release(l_cwd_opt);
    const l_env = recordField(lhs, 2) orelse return makeIoError("invalid proc.pipe lhs record", out);
    defer rc.release(l_env);
    const l_prog = recordField(lhs, 3) orelse return makeIoError("invalid proc.pipe lhs record", out);
    defer rc.release(l_prog);
    const l_stdin_bytes_opt = recordField(lhs, 4) orelse return makeIoError("invalid proc.pipe lhs record", out);
    defer rc.release(l_stdin_bytes_opt);
    const l_stdin_file_opt = recordField(lhs, 5) orelse return makeIoError("invalid proc.pipe lhs record", out);
    defer rc.release(l_stdin_file_opt);

    // Sorted fields of rhs: [0] args, [1] cwd, [2] env, [3] prog.
    const r_args = recordField(rhs, 0) orelse return makeIoError("invalid proc.pipe rhs record", out);
    defer rc.release(r_args);
    const r_cwd_opt = recordField(rhs, 1) orelse return makeIoError("invalid proc.pipe rhs record", out);
    defer rc.release(r_cwd_opt);
    const r_env = recordField(rhs, 2) orelse return makeIoError("invalid proc.pipe rhs record", out);
    defer rc.release(r_env);
    const r_prog = recordField(rhs, 3) orelse return makeIoError("invalid proc.pipe rhs record", out);
    defer rc.release(r_prog);

    const l_prog_z = string.strAsCstrNoNul(l_prog) orelse return makeIoError("lhs program path contains embedded NUL byte", out);
    const r_prog_z = string.strAsCstrNoNul(r_prog) orelse return makeIoError("rhs program path contains embedded NUL byte", out);
    if (l_prog_z[0] == 0 or r_prog_z[0] == 0) return makeIoError("pipeline program paths must not be empty", out);

    var l_cwd_val: TkyVal = abi.tkyUnit();
    const has_l_cwd = optionStringBorrow(l_cwd_opt, &l_cwd_val);
    defer rc.release(l_cwd_val);
    const l_cwd_z: ?[*:0]const u8 = if (has_l_cwd)
        (string.strAsCstrNoNul(l_cwd_val) orelse return makeIoError("lhs cwd contains embedded NUL byte", out))
    else
        null;

    var r_cwd_val: TkyVal = abi.tkyUnit();
    const has_r_cwd = optionStringBorrow(r_cwd_opt, &r_cwd_val);
    defer rc.release(r_cwd_val);
    const r_cwd_z: ?[*:0]const u8 = if (has_r_cwd)
        (string.strAsCstrNoNul(r_cwd_val) orelse return makeIoError("rhs cwd contains embedded NUL byte", out))
    else
        null;

    var l_stdin_bytes_val: TkyVal = abi.tkyUnit();
    const has_stdin_bytes = optionStringBorrow(l_stdin_bytes_opt, &l_stdin_bytes_val);
    defer rc.release(l_stdin_bytes_val);
    var l_stdin_file_val: TkyVal = abi.tkyUnit();
    const has_stdin_file = optionStringBorrow(l_stdin_file_opt, &l_stdin_file_val);
    defer rc.release(l_stdin_file_val);
    if (has_stdin_bytes and has_stdin_file) {
        return makeIoError("cannot specify both stdinBytes and stdinFile", out);
    }
    const stdin_file_z: ?[*:0]const u8 = if (has_stdin_file)
        (string.strAsCstrNoNul(l_stdin_file_val) orelse return makeIoError("lhs stdinFile contains embedded NUL byte", out))
    else
        null;
    const stdin_slice: []const u8 = if (has_stdin_bytes)
        (if (abi.tkyValAsString(l_stdin_bytes_val)) |s| s.slice() else "")
    else
        "";

    var l_argv = buildArgv(l_prog_z, l_args, out) orelse return .err;
    defer l_argv.deinit();
    var r_argv = buildArgv(r_prog_z, r_args, out) orelse return .err;
    defer r_argv.deinit();
    var l_env_owned = buildOverlayEnv(l_env, out) orelse return .err;
    defer l_env_owned.deinit();
    var r_env_owned = buildOverlayEnv(r_env, out) orelse return .err;
    defer r_env_owned.deinit();

    fiber.enterFfiCurrent();
    defer fiber.exitFfiCurrent();

    var mid_pipe: [2]std.c.fd_t = .{ -1, -1 };
    var l_in_pipe: [2]std.c.fd_t = .{ -1, -1 };
    var l_err_pipe: [2]std.c.fd_t = .{ -1, -1 };
    var r_out_pipe: [2]std.c.fd_t = .{ -1, -1 };
    var r_err_pipe: [2]std.c.fd_t = .{ -1, -1 };
    var stdin_file_fd: std.c.fd_t = -1;
    defer {
        closeFd(&mid_pipe[0]);
        closeFd(&mid_pipe[1]);
        closeFd(&l_in_pipe[0]);
        closeFd(&l_in_pipe[1]);
        closeFd(&l_err_pipe[0]);
        closeFd(&l_err_pipe[1]);
        closeFd(&r_out_pipe[0]);
        closeFd(&r_out_pipe[1]);
        closeFd(&r_err_pipe[0]);
        closeFd(&r_err_pipe[1]);
        closeFd(&stdin_file_fd);
    }

    var child_stdin: std.c.fd_t = -1;
    if (has_stdin_bytes) {
        if (capturePipe(&l_in_pipe) != 0 or !moveFdAboveStdio(&l_in_pipe[0]) or !moveFdAboveStdio(&l_in_pipe[1]) or !setFdNonblock(l_in_pipe[1])) {
            return makeIoError("failed to create pipeline stdin pipe", out);
        }
        child_stdin = l_in_pipe[0];
    } else if (stdin_file_z) |sf| {
        stdin_file_fd = std.c.open(sf, .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
        if (stdin_file_fd < 0) {
            var msg: [512]u8 = undefined;
            _ = snprintf(&msg, msg.len, "failed to open stdinFile '%s': %s", sf, strerror(std.c._errno().*));
            return makeIoError(@ptrCast(&msg), out);
        }
        if (!moveFdAboveStdio(&stdin_file_fd)) return makeIoError("failed to dup stdinFile fd", out);
        child_stdin = stdin_file_fd;
    } else {
        stdin_file_fd = openDevNullRead();
        if (stdin_file_fd < 0) return makeIoError("failed to open /dev/null", out);
        child_stdin = stdin_file_fd;
    }

    if (capturePipe(&mid_pipe) != 0 or capturePipe(&l_err_pipe) != 0 or
        capturePipe(&r_out_pipe) != 0 or capturePipe(&r_err_pipe) != 0 or
        !moveFdAboveStdio(&mid_pipe[0]) or !moveFdAboveStdio(&mid_pipe[1]) or
        !moveFdAboveStdio(&l_err_pipe[0]) or !moveFdAboveStdio(&l_err_pipe[1]) or
        !moveFdAboveStdio(&r_out_pipe[0]) or !moveFdAboveStdio(&r_out_pipe[1]) or
        !moveFdAboveStdio(&r_err_pipe[0]) or !moveFdAboveStdio(&r_err_pipe[1]) or
        !setFdNonblock(l_err_pipe[0]) or !setFdNonblock(r_out_pipe[0]) or !setFdNonblock(r_err_pipe[0]))
    {
        return makeIoError("failed to create pipeline pipes", out);
    }

    const start_ns = fiber.monotonicNowNs();
    const l_pid = spawnChild(l_prog_z, l_argv.argv, l_env_owned.envp, l_cwd_z, child_stdin, mid_pipe[1], l_err_pipe[1], false, out) orelse return .err;
    const r_pid = spawnChild(r_prog_z, r_argv.argv, r_env_owned.envp, r_cwd_z, mid_pipe[0], r_out_pipe[1], r_err_pipe[1], false, out) orelse {
        closeFd(&mid_pipe[0]);
        closeFd(&mid_pipe[1]);
        _ = kill(l_pid, SIG_TERM);
        var st_l: c_int = 0;
        var ru_l: std.c.rusage = undefined;
        _ = waitPidRusage(l_pid, &st_l, &ru_l);
        return .err;
    };

    closeFd(&mid_pipe[0]);
    closeFd(&mid_pipe[1]);
    closeFd(&l_in_pipe[0]);
    closeFd(&stdin_file_fd);
    closeFd(&l_err_pipe[1]);
    closeFd(&r_out_pipe[1]);
    closeFd(&r_err_pipe[1]);

    var l_err_cap: CapBuf = .{};
    defer l_err_cap.deinit();
    var r_out_cap: CapBuf = .{};
    defer r_out_cap.deinit();
    var r_err_cap: CapBuf = .{};
    defer r_err_cap.deinit();
    var stdin_off: usize = 0;
    if (has_stdin_bytes and stdin_slice.len == 0) closeFd(&l_in_pipe[1]);

    var forwarded_mask: u32 = 0;
    var chunk: [16384]u8 = undefined;
    while (l_in_pipe[1] >= 0 or l_err_pipe[0] >= 0 or r_out_pipe[0] >= 0 or r_err_pipe[0] >= 0) {
        forwardSignalsToChildren(&forwarded_mask, l_pid, r_pid);

        var pfds: [5]std.c.pollfd = undefined;
        var kinds: [5]u8 = undefined;
        var nfds: usize = 0;
        if (l_in_pipe[1] >= 0) {
            pfds[nfds] = .{ .fd = l_in_pipe[1], .events = std.c.POLL.OUT, .revents = 0 };
            kinds[nfds] = 0;
            nfds += 1;
        }
        if (l_err_pipe[0] >= 0) {
            pfds[nfds] = .{ .fd = l_err_pipe[0], .events = std.c.POLL.IN, .revents = 0 };
            kinds[nfds] = 1;
            nfds += 1;
        }
        if (r_out_pipe[0] >= 0) {
            pfds[nfds] = .{ .fd = r_out_pipe[0], .events = std.c.POLL.IN, .revents = 0 };
            kinds[nfds] = 2;
            nfds += 1;
        }
        if (r_err_pipe[0] >= 0) {
            pfds[nfds] = .{ .fd = r_err_pipe[0], .events = std.c.POLL.IN, .revents = 0 };
            kinds[nfds] = 3;
            nfds += 1;
        }
        const sig_rd = @atomicLoad(i32, &g_sig_pipe_rd, .acquire);
        if (@atomicLoad(u32, &g_sig_installed, .acquire) != 0 and sig_rd >= 0 and
            @atomicLoad(u32, &g_sig_pending_mask, .acquire) == 0)
        {
            pfds[nfds] = .{ .fd = sig_rd, .events = std.c.POLL.IN, .revents = 0 };
            kinds[nfds] = 4;
            nfds += 1;
        }

        const prc = std.c.poll(&pfds, @intCast(nfds), -1);
        if (prc < 0) {
            if (std.c._errno().* == EINTR) continue;
            _ = kill(l_pid, SIG_TERM);
            _ = kill(r_pid, SIG_TERM);
            var st1: c_int = 0;
            var st2: c_int = 0;
            var ru1: std.c.rusage = undefined;
            var ru2: std.c.rusage = undefined;
            _ = waitPidRusage(l_pid, &st1, &ru1);
            _ = waitPidRusage(r_pid, &st2, &ru2);
            return makeIoError("poll failed during proc.pipe", out);
        }
        for (0..nfds) |i| {
            const rev = pfds[i].revents;
            if (rev == 0) continue;
            if (kinds[i] == 4) {
                forwardSignalsToChildren(&forwarded_mask, l_pid, r_pid);
            } else if (kinds[i] == 0) {
                const rem = stdin_slice[stdin_off..];
                const nw = std.c.write(l_in_pipe[1], rem.ptr, rem.len);
                if (nw > 0) {
                    stdin_off += @intCast(nw);
                    if (stdin_off >= stdin_slice.len) closeFd(&l_in_pipe[1]);
                } else if (nw < 0) {
                    const e = std.c._errno().*;
                    if (e == EINTR or e == EAGAIN) continue;
                    closeFd(&l_in_pipe[1]);
                } else if ((rev & (std.c.POLL.ERR | std.c.POLL.HUP | std.c.POLL.NVAL)) != 0) {
                    closeFd(&l_in_pipe[1]);
                }
            } else {
                const fd_ptr = switch (kinds[i]) {
                    1 => &l_err_pipe[0],
                    2 => &r_out_pipe[0],
                    else => &r_err_pipe[0],
                };
                const dst = switch (kinds[i]) {
                    1 => &l_err_cap,
                    2 => &r_out_cap,
                    else => &r_err_cap,
                };
                const nr = std.c.read(fd_ptr.*, &chunk, chunk.len);
                if (nr > 0) {
                    const rc_app = appendBytesRawCapped(&dst.ptr, &dst.len, &dst.cap, &chunk, @intCast(nr), MAX_PROC_CAPTURE_BYTES);
                    if (rc_app != 0) {
                        _ = kill(l_pid, SIG_TERM);
                        _ = kill(r_pid, SIG_TERM);
                        var st1: c_int = 0;
                        var st2: c_int = 0;
                        var ru1: std.c.rusage = undefined;
                        var ru2: std.c.rusage = undefined;
                        _ = waitPidRusage(l_pid, &st1, &ru1);
                        _ = waitPidRusage(r_pid, &st2, &ru2);
                        return makeIoError(if (rc_app == -2) "pipeline output exceeded capture limit" else "out of memory capturing pipeline output", out);
                    }
                } else if (nr == 0) {
                    closeFd(fd_ptr);
                } else {
                    const e = std.c._errno().*;
                    if (e == EINTR or e == EAGAIN) continue;
                    closeFd(fd_ptr);
                }
            }
        }
    }

    var l_status: c_int = 0;
    var r_status: c_int = 0;
    var l_ru: std.c.rusage = undefined;
    var r_ru: std.c.rusage = undefined;
    const l_ok = waitPidRusage(l_pid, &l_status, &l_ru);
    const r_ok = waitPidRusage(r_pid, &r_status, &r_ru);
    if (!l_ok or !r_ok) return makeIoError("wait4 failed during proc.pipe", out);
    const end_ns = fiber.monotonicNowNs();
    const wall_ns: i64 = if (end_ns >= start_ns) end_ns - start_ns else 0;

    // Sorted fields: [0] leftExitCode, [1] leftStderr, [2] rightExitCode, [3] rightStderr, [4] rightStdout, [5] wallNs.
    const l_err_v = l_err_cap.toVal();
    const r_err_v = r_err_cap.toVal();
    const r_out_v = r_out_cap.toVal();
    const fields = [6]TkyVal{
        abi.tkyInt(@intCast(waitExitCode(l_status))),
        l_err_v,
        abi.tkyInt(@intCast(waitExitCode(r_status))),
        r_err_v,
        r_out_v,
        abi.tkyInt(wall_ns),
    };
    out.value = rc.tky_box_new(abi.TKY_OBJ_RECORD, 0, 6, &fields);
    rc.release(l_err_v);
    rc.release(r_err_v);
    rc.release(r_out_v);
    return .ok;
}

// ============================================================================
// Additive Piped Long-Lived Child Process Support (GAP-09)
// Canonical error codes:
//   0 = Ok
//   1 = NotFound (ENOENT)
//   2 = AlreadyExists (EEXIST)
//   3 = PermissionDenied (EACCES / EPERM)
//   4 = IsDir (EISDIR)
//   5 = NotDir (ENOTDIR)
//   7 = InvalidInput
//   8 = ExecutionFailed
// ProcessStatus codes:
//   0 = Running
//   1 = Exited(exitCode)
//   2 = Signaled(signal)
// ============================================================================

const SIG_KILL: c_int = @backingInt(std.c.SIG.KILL);
const ECHILD: c_int = @backingInt(std.c.E.CHILD);
const ESRCH: c_int = @backingInt(std.c.E.SRCH);

fn procErrnoCode(err: c_int) i64 {
    if (err == @backingInt(std.c.E.NOENT)) return 1;
    if (err == @backingInt(std.c.E.EXIST)) return 2;
    if (err == @backingInt(std.c.E.ACCES) or err == @backingInt(std.c.E.PERM)) return 3;
    if (err == @backingInt(std.c.E.ISDIR)) return 4;
    if (err == @backingInt(std.c.E.NOTDIR)) return 5;
    if (err == @backingInt(std.c.E.INVAL) or err == @backingInt(std.c.E.NAMETOOLONG) or err == @backingInt(std.c.E.LOOP)) return 7;
    return 8;
}

fn fmtProcSlice(buf: *[512]u8, raw_len: c_int, fallback: []const u8) []const u8 {
    if (raw_len <= 0) return fallback;
    const n: usize = @min(@as(usize, @intCast(raw_len)), buf.len - 1);
    return buf[0..n];
}

fn makeTuple2(a: i64, b: TkyVal) TkyVal {
    const fields = [_]TkyVal{ abi.tkyInt(a), b };
    const tup = rc.tky_box_new(abi.TKY_OBJ_TUPLE, 0, 2, &fields);
    rc.release(b);
    return tup;
}

fn makeTuple2Str(a: i64, msg: []const u8) TkyVal {
    const s = string.tky_str_new(if (msg.len > 0) msg.ptr else "", msg.len);
    return makeTuple2(a, s);
}

fn makeTuple3Int(a: i64, b: i64, c: i64) TkyVal {
    const fields = [_]TkyVal{ abi.tkyInt(a), abi.tkyInt(b), abi.tkyInt(c) };
    return rc.tky_box_new(abi.TKY_OBJ_TUPLE, 0, 3, &fields);
}

fn makeTuple4Spawn(code: i64, handle: i64, pid: i64, msg: []const u8) TkyVal {
    const s = string.tky_str_new(if (msg.len > 0) msg.ptr else "", msg.len);
    const fields = [_]TkyVal{ abi.tkyInt(code), abi.tkyInt(handle), abi.tkyInt(pid), s };
    const tup = rc.tky_box_new(abi.TKY_OBJ_TUPLE, 0, 4, &fields);
    rc.release(s);
    return tup;
}

fn decodeWaitStatus(status: c_int) struct { kind: i64, val: i64 } {
    const raw: u32 = @bitCast(status);
    if (std.c.W.IFEXITED(raw)) {
        return .{ .kind = 1, .val = @intCast(std.c.W.EXITSTATUS(raw)) };
    }
    if (std.c.W.IFSIGNALED(raw)) {
        return .{ .kind = 2, .val = @intCast(@backingInt(std.c.W.TERMSIG(raw))) };
    }
    return .{ .kind = 1, .val = @intCast(waitExitCode(status)) };
}

fn buildPipedArgv(prog_z: [*:0]const u8, args_list: TkyVal, err_code: *i64, err_buf: *[512]u8) ?OwnedArgv {
    var argc_extra = collections.tky_array_len(args_list);
    if (argc_extra < 0) argc_extra = 0;
    const extra_n: usize = @intCast(argc_extra);
    if (extra_n > std.math.maxInt(usize) - 2) rc.tky_oom_abort("buildPipedArgv");
    const total = extra_n + 2;
    const argv: [*:null]?[*:0]const u8 = @ptrCast(@alignCast(rc.xcalloc(total, @sizeOf(?[*:0]const u8), "buildPipedArgv").?));
    const retained: ?[*]TkyVal = if (extra_n > 0)
        @ptrCast(@alignCast(rc.xcalloc(extra_n, @sizeOf(TkyVal), "buildPipedArgv")))
    else
        null;
    argv[0] = prog_z;
    for (0..extra_n) |i| {
        const val = collections.tky_array_get(args_list, @intCast(i));
        retained.?[i] = val;
        argv[i + 1] = string.strAsCstrNoNul(val) orelse {
            for (0..i + 1) |j| rc.release(retained.?[j]);
            std.c.free(retained);
            std.c.free(@ptrCast(argv));
            err_code.* = 7;
            _ = snprintf(err_buf, err_buf.len, "process argument contains embedded NUL byte");
            return null;
        };
    }
    argv[extra_n + 1] = null;
    return .{ .argv = argv, .retained = retained, .extra_n = extra_n };
}

fn buildPipedEnv(env_arr: TkyVal, inherit_env: bool, err_code: *i64, err_buf: *[512]u8) ?OwnedEnv {
    const raw_len = collections.tky_array_len(env_arr);
    const n_over: usize = if (raw_len > 0) @intCast(raw_len) else 0;

    var over_items: ?[*]EnvEntry = null;
    var over_len: usize = 0;
    defer {
        if (over_items) |items| {
            for (0..over_len) |i| std.c.free(items[i].entry_z);
            std.c.free(@ptrCast(items));
        }
    }

    if (n_over > 0) {
        over_items = @ptrCast(@alignCast(rc.xcalloc(n_over, @sizeOf(EnvEntry), "buildPipedEnv").?));
        for (0..n_over) |i| {
            const pair = collections.tky_array_get(env_arr, @intCast(i));
            defer rc.release(pair);
            const k_val = rc.tky_box_get(pair, 0);
            defer rc.release(k_val);
            const v_val = rc.tky_box_get(pair, 1);
            defer rc.release(v_val);
            const k_z = string.strAsCstrNoNul(k_val) orelse {
                err_code.* = 7;
                _ = snprintf(err_buf, err_buf.len, "env key contains embedded NUL byte");
                return null;
            };
            const v_z = string.strAsCstrNoNul(v_val) orelse {
                err_code.* = 7;
                _ = snprintf(err_buf, err_buf.len, "env value contains embedded NUL byte");
                return null;
            };
            const k_slice = std.mem.span(k_z);
            const v_slice = std.mem.span(v_z);
            if (k_slice.len == 0) {
                err_code.* = 7;
                _ = snprintf(err_buf, err_buf.len, "env key must not be empty");
                return null;
            }
            if (std.mem.indexOfScalar(u8, k_slice, '=') != null) {
                err_code.* = 7;
                _ = snprintf(err_buf, err_buf.len, "env key must not contain '='");
                return null;
            }
            const total_len = k_slice.len + 1 + v_slice.len + 1;
            const entry_raw = std.c.malloc(total_len) orelse rc.tky_oom_abort("buildPipedEnv");
            const entry_buf: [*]u8 = @ptrCast(entry_raw);
            @memcpy(entry_buf[0..k_slice.len], k_slice);
            entry_buf[k_slice.len] = '=';
            @memcpy(entry_buf[k_slice.len + 1 .. k_slice.len + 1 + v_slice.len], v_slice);
            entry_buf[total_len - 1] = 0;
            const entry_z: [*:0]u8 = @ptrCast(entry_buf);
            var replaced = false;
            for (0..over_len) |j| {
                if (std.mem.eql(u8, over_items.?[j].key, k_slice)) {
                    std.c.free(over_items.?[j].entry_z);
                    over_items.?[j] = .{ .key = entry_buf[0..k_slice.len], .entry_z = entry_z };
                    replaced = true;
                    break;
                }
            }
            if (!replaced) {
                over_items.?[over_len] = .{ .key = entry_buf[0..k_slice.len], .entry_z = entry_z };
                over_len += 1;
            }
        }
    }

    var parent_count: usize = 0;
    const parent = if (inherit_env) getEnviron() else null;
    if (parent) |ep| {
        while (ep[parent_count] != null) : (parent_count += 1) {}
    }
    const max_total = parent_count + over_len + 1;
    const envp: [*:null]?[*:0]const u8 = @ptrCast(@alignCast(rc.xcalloc(max_total, @sizeOf(?[*:0]const u8), "buildPipedEnv").?));
    const transferred = over_len;
    const allocated: ?[*][*:0]u8 = if (transferred > 0)
        @ptrCast(@alignCast(rc.xcalloc(transferred, @sizeOf([*:0]u8), "buildPipedEnv")))
    else
        null;

    var pos: usize = 0;
    if (parent) |ep| {
        for (0..parent_count) |i| {
            const ent = ep[i] orelse continue;
            var shadowed = false;
            for (0..transferred) |j| {
                if (keyMatchesEnvEntry(ent, over_items.?[j].key)) {
                    shadowed = true;
                    break;
                }
            }
            if (!shadowed) {
                envp[pos] = ent;
                pos += 1;
            }
        }
    }
    for (0..transferred) |j| {
        envp[pos] = over_items.?[j].entry_z;
        allocated.?[j] = over_items.?[j].entry_z;
        pos += 1;
    }
    envp[pos] = null;
    if (over_items) |items| {
        std.c.free(@ptrCast(items));
        over_items = null;
        over_len = 0;
    }
    return .{ .envp = envp, .allocated = allocated, .alloc_len = transferred };
}

fn spawnPipedChildPosix(
    prog_z: [*:0]const u8,
    argv: [*:null]const ?[*:0]const u8,
    envp: [*:null]const ?[*:0]const u8,
    cwd_z: ?[*:0]const u8,
    stdin_fd: std.c.fd_t,
    stdout_fd: std.c.fd_t,
    stderr_fd: std.c.fd_t,
) struct { pid: std.c.pid_t, err: c_int } {
    var pid: std.c.pid_t = 0;
    var spawn_rc: c_int = 0;
    if (comptime is_darwin) {
        var attr: std.c.posix_spawnattr_t = undefined;
        const attr_rc = std.c.posix_spawnattr_init(&attr);
        defer if (attr_rc == 0) {
            _ = std.c.posix_spawnattr_destroy(&attr);
        };
        if (attr_rc == 0) {
            _ = std.c.posix_spawnattr_setflags(&attr, .{ .CLOEXEC_DEFAULT = true });
        }
        var actions: SpawnFileActions = undefined;
        const act_rc = posix_spawn_file_actions_init(&actions);
        defer if (act_rc == 0) {
            _ = posix_spawn_file_actions_destroy(&actions);
        };
        if (attr_rc == 0 and act_rc == 0) {
            spawn_rc = posix_spawn_file_actions_adddup2(&actions, stdin_fd, STDIN_FILENO);
            if (spawn_rc == 0) spawn_rc = posix_spawn_file_actions_adddup2(&actions, stdout_fd, STDOUT_FILENO);
            if (spawn_rc == 0) spawn_rc = posix_spawn_file_actions_adddup2(&actions, stderr_fd, STDERR_FILENO);
            if (spawn_rc == 0) {
                if (cwd_z) |c| spawn_rc = posix_spawn_file_actions_addchdir_np(&actions, c);
            }
            if (spawn_rc == 0) {
                spawn_rc = posix_spawnp(&pid, prog_z, &actions, @ptrCast(&attr), argv, envp);
            }
        } else {
            spawn_rc = if (attr_rc != 0) attr_rc else act_rc;
        }
    } else {
        var actions: SpawnFileActions = .{};
        const act_rc = posix_spawn_file_actions_init(&actions);
        defer if (act_rc == 0) {
            _ = posix_spawn_file_actions_destroy(&actions);
        };
        if (act_rc == 0) {
            addLinuxCloseExcept(&actions, stdin_fd, stdout_fd, stderr_fd);
            spawn_rc = posix_spawn_file_actions_adddup2(&actions, stdin_fd, STDIN_FILENO);
            if (spawn_rc == 0) spawn_rc = posix_spawn_file_actions_adddup2(&actions, stdout_fd, STDOUT_FILENO);
            if (spawn_rc == 0) spawn_rc = posix_spawn_file_actions_adddup2(&actions, stderr_fd, STDERR_FILENO);
            if (spawn_rc == 0) {
                if (stdin_fd >= 3 and stdin_fd != stdout_fd and stdin_fd != stderr_fd) {
                    _ = posix_spawn_file_actions_addclose(&actions, stdin_fd);
                }
                if (stdout_fd >= 3 and stdout_fd != stderr_fd) {
                    _ = posix_spawn_file_actions_addclose(&actions, stdout_fd);
                }
                if (stderr_fd >= 3) {
                    _ = posix_spawn_file_actions_addclose(&actions, stderr_fd);
                }
            }
            if (spawn_rc == 0) {
                if (cwd_z) |c| spawn_rc = posix_spawn_file_actions_addchdir_np(&actions, c);
            }
            if (spawn_rc == 0) {
                spawn_rc = posix_spawnp(&pid, prog_z, &actions, null, argv, envp);
            }
        } else {
            spawn_rc = act_rc;
        }
    }
    return .{ .pid = pid, .err = spawn_rc };
}

const PipedProc = struct {
    handle_id: i64 = 0,
    refs: u32 = 1,
    closed: bool = false,
    pid: std.c.pid_t = 0,
    mu: std.c.pthread_mutex_t = std.c.PTHREAD_MUTEX_INITIALIZER,
    stdout_read_mu: std.c.pthread_mutex_t = std.c.PTHREAD_MUTEX_INITIALIZER,
    stderr_read_mu: std.c.pthread_mutex_t = std.c.PTHREAD_MUTEX_INITIALIZER,
    stdout_fd: std.c.fd_t = -1,
    stderr_fd: std.c.fd_t = -1,
    stdout_eof: bool = false,
    stderr_eof: bool = false,
    reaped: bool = false,
    exit_kind: i64 = 0,
    exit_val: i64 = 0,
};

const PipedDoneEntry = struct {
    handle_id: i64 = 0,
    exit_kind: i64 = 0,
    exit_val: i64 = 0,
};

var g_piped_mu: std.c.pthread_mutex_t = std.c.PTHREAD_MUTEX_INITIALIZER;
var g_piped_next_id: i64 = 1;
var g_piped_table: [512]?*PipedProc = @splat(null);
var g_piped_done: [128]PipedDoneEntry = @splat(.{});
var g_piped_done_idx: usize = 0;

fn pipedAcquire(handle: i64) ?*PipedProc {
    _ = std.c.pthread_mutex_lock(&g_piped_mu);
    defer _ = std.c.pthread_mutex_unlock(&g_piped_mu);
    for (g_piped_table) |slot| {
        if (slot) |p| {
            if (p.handle_id == handle) {
                _ = @atomicRmw(u32, &p.refs, .Add, 1, .monotonic);
                return p;
            }
        }
    }
    return null;
}

fn pipedDetach(handle: i64) ?*PipedProc {
    _ = std.c.pthread_mutex_lock(&g_piped_mu);
    defer _ = std.c.pthread_mutex_unlock(&g_piped_mu);
    for (&g_piped_table) |*slot| {
        if (slot.*) |p| {
            if (p.handle_id == handle) {
                slot.* = null;
                return p;
            }
        }
    }
    return null;
}

fn pipedRelease(p: *PipedProc) void {
    const prev = @atomicRmw(u32, &p.refs, .Sub, 1, .acq_rel);
    if (prev == 1) {
        closeFd(&p.stdout_fd);
        closeFd(&p.stderr_fd);
        std.c.free(@ptrCast(p));
    }
}

fn pipedRecordDone(handle_id: i64, exit_kind: i64, exit_val: i64) void {
    _ = std.c.pthread_mutex_lock(&g_piped_mu);
    defer _ = std.c.pthread_mutex_unlock(&g_piped_mu);
    const idx = g_piped_done_idx % g_piped_done.len;
    g_piped_done[idx] = .{
        .handle_id = handle_id,
        .exit_kind = exit_kind,
        .exit_val = exit_val,
    };
    g_piped_done_idx +%= 1;
}

fn pipedLookupDone(handle_id: i64) ?PipedDoneEntry {
    _ = std.c.pthread_mutex_lock(&g_piped_mu);
    defer _ = std.c.pthread_mutex_unlock(&g_piped_mu);
    for (g_piped_done) |ent| {
        if (ent.handle_id == handle_id) return ent;
    }
    return null;
}

pub export fn tky_proc_spawn_piped(
    prog: ?[*:0]const u8,
    cwd: ?[*:0]const u8,
    args_list: TkyVal,
    env_arr: TkyVal,
    inherit_env: bool,
) callconv(.c) TkyVal {
    const prog_z = prog orelse return makeTuple4Spawn(7, 0, 0, "program path must not be empty");
    if (prog_z[0] == 0) return makeTuple4Spawn(7, 0, 0, "program path must not be empty");
    const cwd_z: ?[*:0]const u8 = if (cwd) |c| (if (c[0] != 0) c else null) else null;

    var err_code: i64 = 7;
    var err_buf: [512]u8 = @splat(0);

    var argv = buildPipedArgv(prog_z, args_list, &err_code, &err_buf) orelse {
        return makeTuple4Spawn(err_code, 0, 0, std.mem.sliceTo(&err_buf, 0));
    };
    defer argv.deinit();

    var env = buildPipedEnv(env_arr, inherit_env, &err_code, &err_buf) orelse {
        return makeTuple4Spawn(err_code, 0, 0, std.mem.sliceTo(&err_buf, 0));
    };
    defer env.deinit();

    fiber.enterFfiCurrent();
    defer fiber.exitFfiCurrent();

    var devnull_fd: std.c.fd_t = -1;
    var stdout_pipe: [2]std.c.fd_t = .{ -1, -1 };
    var stderr_pipe: [2]std.c.fd_t = .{ -1, -1 };
    defer {
        closeFd(&devnull_fd);
        closeFd(&stdout_pipe[1]);
        closeFd(&stderr_pipe[1]);
    }

    devnull_fd = openDevNullRead();
    if (devnull_fd < 0) {
        return makeTuple4Spawn(8, 0, 0, "failed to open /dev/null");
    }
    if (capturePipe(&stdout_pipe) != 0) {
        return makeTuple4Spawn(8, 0, 0, "failed to create stdout pipe");
    }
    if (capturePipe(&stderr_pipe) != 0) {
        closeFd(&stdout_pipe[0]);
        return makeTuple4Spawn(8, 0, 0, "failed to create stderr pipe");
    }
    if (!moveFdAboveStdio(&stdout_pipe[0]) or
        !moveFdAboveStdio(&stdout_pipe[1]) or
        !moveFdAboveStdio(&stderr_pipe[0]) or
        !moveFdAboveStdio(&stderr_pipe[1]))
    {
        closeFd(&stdout_pipe[0]);
        closeFd(&stderr_pipe[0]);
        return makeTuple4Spawn(8, 0, 0, "failed to relocate pipe descriptors");
    }

    const res = spawnPipedChildPosix(
        prog_z,
        argv.argv,
        env.envp,
        cwd_z,
        devnull_fd,
        stdout_pipe[1],
        stderr_pipe[1],
    );
    closeFd(&devnull_fd);
    closeFd(&stdout_pipe[1]);
    closeFd(&stderr_pipe[1]);

    if (res.err != 0) {
        closeFd(&stdout_pipe[0]);
        closeFd(&stderr_pipe[0]);
        var msg: [512]u8 = undefined;
        const n = snprintf(&msg, msg.len, "failed to spawn '%s': %s", prog_z, strerror(res.err));
        return makeTuple4Spawn(procErrnoCode(res.err), 0, 0, fmtProcSlice(&msg, n, "failed to spawn process"));
    }

    const raw_proc = std.c.calloc(1, @sizeOf(PipedProc)) orelse {
        _ = kill(res.pid, SIG_KILL);
        var st: c_int = 0;
        while (std.c.waitpid(res.pid, &st, 0) < 0 and std.c._errno().* == EINTR) {}
        closeFd(&stdout_pipe[0]);
        closeFd(&stderr_pipe[0]);
        return makeTuple4Spawn(8, 0, 0, "out of memory allocating process handle");
    };
    const proc: *PipedProc = @ptrCast(@alignCast(raw_proc));
    proc.* = .{
        .pid = res.pid,
        .stdout_fd = stdout_pipe[0],
        .stderr_fd = stderr_pipe[0],
    };

    var assigned_id: i64 = 0;
    {
        _ = std.c.pthread_mutex_lock(&g_piped_mu);
        defer _ = std.c.pthread_mutex_unlock(&g_piped_mu);
        for (&g_piped_table) |*slot| {
            if (slot.* == null) {
                assigned_id = g_piped_next_id;
                g_piped_next_id +%= 1;
                if (g_piped_next_id <= 0) g_piped_next_id = 1;
                proc.handle_id = assigned_id;
                slot.* = proc;
                break;
            }
        }
    }
    if (assigned_id == 0) {
        _ = kill(res.pid, SIG_KILL);
        var st: c_int = 0;
        while (std.c.waitpid(res.pid, &st, 0) < 0 and std.c._errno().* == EINTR) {}
        closeFd(&proc.stdout_fd);
        closeFd(&proc.stderr_fd);
        std.c.free(@ptrCast(proc));
        return makeTuple4Spawn(8, 0, 0, "too many active piped processes");
    }

    return makeTuple4Spawn(0, assigned_id, @intCast(res.pid), "");
}

fn readPipedStream(handle: i64, max_bytes: i64, is_stderr: bool) TkyVal {
    if (handle <= 0) return makeTuple2Str(7, "invalid process handle");
    if (max_bytes <= 0) return makeTuple2Str(7, "maxBytes must be positive");
    const cap: usize = @min(@as(usize, @intCast(max_bytes)), 1024 * 1024);

    const p = pipedAcquire(handle) orelse {
        if (pipedLookupDone(handle) != null) return makeTuple2Str(0, "");
        return makeTuple2Str(7, "invalid process handle");
    };
    defer pipedRelease(p);

    fiber.enterFfiCurrent();
    defer fiber.exitFfiCurrent();

    const read_mu = if (is_stderr) &p.stderr_read_mu else &p.stdout_read_mu;
    _ = std.c.pthread_mutex_lock(read_mu);
    defer _ = std.c.pthread_mutex_unlock(read_mu);

    var fd: std.c.fd_t = -1;
    {
        _ = std.c.pthread_mutex_lock(&p.mu);
        defer _ = std.c.pthread_mutex_unlock(&p.mu);
        const eof = if (is_stderr) p.stderr_eof else p.stdout_eof;
        fd = if (is_stderr) p.stderr_fd else p.stdout_fd;
        if (eof or fd < 0) return makeTuple2Str(0, "");
    }

    var stack_buf: [16384]u8 = undefined;
    var heap_buf: ?[*]u8 = null;
    defer if (heap_buf) |hb| std.c.free(hb);
    const buf_ptr: [*]u8 = if (cap <= stack_buf.len)
        &stack_buf
    else blk: {
        const raw = std.c.malloc(cap) orelse return makeTuple2Str(8, "out of memory allocating read buffer");
        heap_buf = @ptrCast(raw);
        break :blk heap_buf.?;
    };

    const ready_mask: i16 = std.c.POLL.IN | std.c.POLL.HUP | std.c.POLL.ERR | std.c.POLL.NVAL;
    while (true) {
        if (@atomicLoad(bool, &p.closed, .acquire)) return makeTuple2Str(0, "");
        var pfd = [1]std.c.pollfd{.{ .fd = fd, .events = std.c.POLL.IN, .revents = 0 }};
        const prc = std.c.poll(&pfd, 1, 50);
        if (prc == 0) continue;
        if (prc < 0) {
            const err = std.c._errno().*;
            if (err == EINTR) continue;
            var msg: [512]u8 = undefined;
            const n = snprintf(&msg, msg.len, "poll failed reading child pipe: %s", strerror(err));
            return makeTuple2Str(8, fmtProcSlice(&msg, n, "poll failed"));
        }
        if ((pfd[0].revents & ready_mask) == 0) continue;
        if ((pfd[0].revents & std.c.POLL.NVAL) != 0) {
            return makeTuple2Str(0, "");
        }
        const nr = std.c.read(fd, buf_ptr, cap);
        if (nr > 0) {
            return makeTuple2Str(0, buf_ptr[0..@intCast(nr)]);
        }
        if (nr == 0) {
            _ = std.c.pthread_mutex_lock(&p.mu);
            if (is_stderr) {
                p.stderr_eof = true;
            } else {
                p.stdout_eof = true;
            }
            _ = std.c.pthread_mutex_unlock(&p.mu);
            return makeTuple2Str(0, "");
        }
        const err = std.c._errno().*;
        if (err == EINTR or err == EAGAIN) continue;
        var msg: [512]u8 = undefined;
        const n = snprintf(&msg, msg.len, "read failed on child pipe: %s", strerror(err));
        return makeTuple2Str(8, fmtProcSlice(&msg, n, "read failed"));
    }
}

pub export fn tky_proc_read_stdout(handle: i64, max_bytes: i64) callconv(.c) TkyVal {
    return readPipedStream(handle, max_bytes, false);
}

pub export fn tky_proc_read_stderr(handle: i64, max_bytes: i64) callconv(.c) TkyVal {
    return readPipedStream(handle, max_bytes, true);
}

pub export fn tky_proc_try_wait(handle: i64) callconv(.c) TkyVal {
    if (handle <= 0) return makeTuple3Int(7, 0, 0);
    const p = pipedAcquire(handle) orelse {
        if (pipedLookupDone(handle)) |d| return makeTuple3Int(0, d.exit_kind, d.exit_val);
        return makeTuple3Int(7, 0, 0);
    };
    defer pipedRelease(p);

    _ = std.c.pthread_mutex_lock(&p.mu);
    defer _ = std.c.pthread_mutex_unlock(&p.mu);
    if (p.reaped) return makeTuple3Int(0, p.exit_kind, p.exit_val);

    var status: c_int = 0;
    while (true) {
        const w = std.c.waitpid(p.pid, &status, std.c.W.NOHANG);
        if (w == 0) return makeTuple3Int(0, 0, 0);
        if (w == p.pid) {
            const dec = decodeWaitStatus(status);
            p.reaped = true;
            p.exit_kind = dec.kind;
            p.exit_val = dec.val;
            return makeTuple3Int(0, dec.kind, dec.val);
        }
        const err = std.c._errno().*;
        if (err == EINTR) continue;
        if (err == ECHILD) {
            p.reaped = true;
            p.exit_kind = 1;
            p.exit_val = -1;
            return makeTuple3Int(0, 1, -1);
        }
        return makeTuple3Int(8, 0, 0);
    }
}

pub export fn tky_proc_terminate(handle: i64, grace_ms: i64) callconv(.c) TkyVal {
    if (handle <= 0) return makeTuple3Int(7, 0, 0);
    const p = pipedDetach(handle) orelse {
        if (pipedLookupDone(handle)) |d| return makeTuple3Int(0, d.exit_kind, d.exit_val);
        return makeTuple3Int(7, 0, 0);
    };
    defer pipedRelease(p);

    @atomicStore(bool, &p.closed, true, .release);

    fiber.enterFfiCurrent();
    defer fiber.exitFfiCurrent();

    var reaped = false;
    var exit_kind: i64 = 0;
    var exit_val: i64 = 0;

    {
        _ = std.c.pthread_mutex_lock(&p.mu);
        defer _ = std.c.pthread_mutex_unlock(&p.mu);
        if (p.reaped) {
            reaped = true;
            exit_kind = p.exit_kind;
            exit_val = p.exit_val;
        } else {
            var status: c_int = 0;
            while (true) {
                const w = std.c.waitpid(p.pid, &status, std.c.W.NOHANG);
                if (w == p.pid) {
                    const dec = decodeWaitStatus(status);
                    p.reaped = true;
                    p.exit_kind = dec.kind;
                    p.exit_val = dec.val;
                    reaped = true;
                    exit_kind = dec.kind;
                    exit_val = dec.val;
                    break;
                }
                if (w == 0) break;
                const err = std.c._errno().*;
                if (err == EINTR) continue;
                if (err == ECHILD) {
                    p.reaped = true;
                    p.exit_kind = 1;
                    p.exit_val = -1;
                    reaped = true;
                    exit_kind = 1;
                    exit_val = -1;
                }
                break;
            }
        }
    }

    if (!reaped) {
        const krc = kill(p.pid, SIG_TERM);
        if (krc != 0 and std.c._errno().* == ESRCH) {
            var status: c_int = 0;
            while (true) {
                const w = std.c.waitpid(p.pid, &status, std.c.W.NOHANG);
                if (w == p.pid) {
                    const dec = decodeWaitStatus(status);
                    exit_kind = dec.kind;
                    exit_val = dec.val;
                    break;
                }
                if (w < 0 and std.c._errno().* == EINTR) continue;
                exit_kind = 2;
                exit_val = @intCast(SIG_TERM);
                break;
            }
            reaped = true;
            _ = std.c.pthread_mutex_lock(&p.mu);
            p.reaped = true;
            p.exit_kind = exit_kind;
            p.exit_val = exit_val;
            _ = std.c.pthread_mutex_unlock(&p.mu);
        } else {
            const clamped_grace: i64 = if (grace_ms < 0) 0 else @min(grace_ms, 60_000);
            const deadline_ns = fiber.monotonicNowNs() + clamped_grace * 1_000_000;
            while (!reaped) {
                {
                    _ = std.c.pthread_mutex_lock(&p.mu);
                    defer _ = std.c.pthread_mutex_unlock(&p.mu);
                    var status: c_int = 0;
                    while (true) {
                        const w = std.c.waitpid(p.pid, &status, std.c.W.NOHANG);
                        if (w == p.pid) {
                            const dec = decodeWaitStatus(status);
                            p.reaped = true;
                            p.exit_kind = dec.kind;
                            p.exit_val = dec.val;
                            reaped = true;
                            exit_kind = dec.kind;
                            exit_val = dec.val;
                            break;
                        }
                        if (w == 0) break;
                        const err = std.c._errno().*;
                        if (err == EINTR) continue;
                        if (err == ECHILD) {
                            p.reaped = true;
                            p.exit_kind = 1;
                            p.exit_val = -1;
                            reaped = true;
                            exit_kind = 1;
                            exit_val = -1;
                        }
                        break;
                    }
                }
                if (reaped or fiber.monotonicNowNs() >= deadline_ns) break;
                const req: std.c.timespec = .{ .sec = 0, .nsec = 10_000_000 };
                _ = std.c.nanosleep(&req, null);
            }

            if (!reaped) {
                _ = kill(p.pid, SIG_KILL);
                var status: c_int = 0;
                while (true) {
                    const w = std.c.waitpid(p.pid, &status, 0);
                    if (w == p.pid) {
                        const dec = decodeWaitStatus(status);
                        exit_kind = dec.kind;
                        exit_val = dec.val;
                        break;
                    }
                    const err = std.c._errno().*;
                    if (err == EINTR) continue;
                    exit_kind = 2;
                    exit_val = @intCast(SIG_KILL);
                    break;
                }
                _ = std.c.pthread_mutex_lock(&p.mu);
                p.reaped = true;
                p.exit_kind = exit_kind;
                p.exit_val = exit_val;
                _ = std.c.pthread_mutex_unlock(&p.mu);
            }
        }
    }

    pipedRecordDone(p.handle_id, exit_kind, exit_val);
    return makeTuple3Int(0, exit_kind, exit_val);
}

comptime {
    _ = &tky_proc_spawn_piped;
    _ = &tky_proc_read_stdout;
    _ = &tky_proc_read_stderr;
    _ = &tky_proc_try_wait;
    _ = &tky_proc_terminate;
}
