//! Native sandbox guest driver syscall, snapshot, and PTY server boundary.
//! Replaces `guest_sys.c` using Zig `std` (`std.os.linux`, `std.c`, `std.json`,
//! `std.Io.Writer.Allocating`, `std.fmt`, `std.mem`).
const std = @import("std");
const builtin = @import("builtin");
const c = std.c;
const linux = std.os.linux;
const mem = std.mem;
const math = std.math;
const json = std.json;
const Allocator = mem.Allocator;

fn tkyBridgeAbortPanic(msg: []const u8, _: ?usize) noreturn {
    @branchHint(.cold);
    const prefix = "tky bridge panic: ";
    _ = std.c.write(2, prefix.ptr, prefix.len);
    _ = std.c.write(2, msg.ptr, msg.len);
    _ = std.c.write(2, "\n", 1);
    std.c.abort();
}
pub const panic = std.debug.FullPanic(tkyBridgeAbortPanic);

const is_linux = builtin.os.tag == .linux;
const is_darwin = builtin.os.tag.isDarwin();
const gpa = std.heap.c_allocator;

pub const GUEST_MAX_JSON_DEPTH: usize = 32;
pub const GUEST_MAX_LINE_BYTES: usize = 64 * 1024 * 1024;
const guest_dir_prefix = "/tmp/sandbox-pty-";
const post_exit_drain_ns: i64 = 200_000_000;
const ns_per_sec: i64 = 1_000_000_000;
const oom_envelope: [*:0]const u8 = "{\"ok\":false,\"error\":\"out of memory\",\"observation\":null}";
const ok_null_json: [*:0]const u8 = "{\"ok\":true,\"value\":null}";
const path_max: usize = 4096;

pub const GuestTermios = extern struct {
    iflag: u64 = 0,
    oflag: u64 = 0,
    cflag: u64 = 0,
    lflag: u64 = 0,
    ispeed: u64 = 0,
    ospeed: u64 = 0,
    cc: [32]u8 = @splat(0),
};

comptime {
    if (@sizeOf(GuestTermios) != 80) @compileError("GuestTermios must be 80 bytes");
    if (@offsetOf(GuestTermios, "iflag") != 0 or @offsetOf(GuestTermios, "oflag") != 8 or
        @offsetOf(GuestTermios, "cflag") != 16 or @offsetOf(GuestTermios, "lflag") != 24 or
        @offsetOf(GuestTermios, "ispeed") != 32 or @offsetOf(GuestTermios, "ospeed") != 40 or
        @offsetOf(GuestTermios, "cc") != 48)
        @compileError("GuestTermios field offset mismatch");
    _ = &tky_guest_self_exe;
    _ = &tky_guest_lstat_entry;
    _ = &tky_guest_pty_start;
    _ = &tky_guest_pty_serve;
    _ = &tky_guest_pty_request;
    _ = &tky_guest_exit;
}

fn assertAbiType(comptime expected: type, comptime actual: type) void {
    if (expected == actual) return;
    switch (@typeInfo(expected)) {
        .pointer => |ep| switch (@typeInfo(actual)) {
            .pointer => |ap| {
                if (ap.size == .c and ep.attrs.@"const" == ap.attrs.@"const" and ep.child == ap.child) return;
            },
            else => {},
        },
        .optional => |eo| switch (@typeInfo(actual)) {
            .pointer => |ap| {
                if (ap.size == .c) return assertAbiType(eo.child, actual);
            },
            else => {},
        },
        else => {},
    }
    @compileError("C ABI type mismatch: expected " ++ @typeName(expected) ++ ", got " ++ @typeName(actual));
}

fn assertFnAbi(comptime expected: type, comptime actual: type) void {
    const ei = @typeInfo(expected).@"fn";
    const ai = @typeInfo(actual).@"fn";
    if (!ei.attrs.@"callconv".eql(.c) or !ai.attrs.@"callconv".eql(.c))
        @compileError("expected C calling convention");
    if (ei.param_types.len != ai.param_types.len) @compileError("parameter count mismatch");
    inline for (ei.param_types, ai.param_types) |ep, ap| assertAbiType(ep.?, ap.?);
    assertAbiType(ei.return_type.?, ai.return_type.?);
}

/// Compile-time ABI guard against translated `guest_sys.h` and `tky_rt.h`.
pub fn assertCAbi(comptime hdr: type) void {
    if (hdr.GUEST_MAX_JSON_DEPTH != GUEST_MAX_JSON_DEPTH) @compileError("GUEST_MAX_JSON_DEPTH drift");
    if (hdr.GUEST_MAX_LINE_BYTES != GUEST_MAX_LINE_BYTES) @compileError("GUEST_MAX_LINE_BYTES drift");
    if (@sizeOf(hdr.GuestTermios) != @sizeOf(GuestTermios)) @compileError("GuestTermios size drift");
    if (@offsetOf(hdr.GuestTermios, "cc") != @offsetOf(GuestTermios, "cc")) @compileError("GuestTermios.cc drift");

    assertFnAbi(@TypeOf(tky_guest_self_exe), @TypeOf(hdr.tky_guest_self_exe));
    assertFnAbi(@TypeOf(tky_guest_lstat_entry), @TypeOf(hdr.tky_guest_lstat_entry));
    assertFnAbi(@TypeOf(tky_guest_pty_start), @TypeOf(hdr.tky_guest_pty_start));
    assertFnAbi(@TypeOf(tky_guest_pty_serve), @TypeOf(hdr.tky_guest_pty_serve));
    assertFnAbi(@TypeOf(tky_guest_pty_request), @TypeOf(hdr.tky_guest_pty_request));
    assertFnAbi(@TypeOf(tky_guest_exit), @TypeOf(hdr.tky_guest_exit));

    // Shared tky_rt.h runtime ABI layout assertions (flexible array members checked via struct size).
    if (@sizeOf(hdr.TkyObjMeta) != 16) @compileError("TkyObjMeta size drift");
    if (@sizeOf(hdr.TkyObjHeader) != 24) @compileError("TkyObjHeader size drift");
    if (@offsetOf(hdr.TkyObjHeader, "kind") != 8) @compileError("TkyObjHeader.kind offset drift");
    if (@offsetOf(hdr.TkyObjHeader, "tag") != 12) @compileError("TkyObjHeader.tag offset drift");
    if (@offsetOf(hdr.TkyObjHeader, "drop_fn") != 16) @compileError("TkyObjHeader.drop_fn offset drift");
    if (@sizeOf(hdr.TkyVal) != 16) @compileError("TkyVal size drift");
    if (@offsetOf(hdr.TkyBox, "len") != 24 or @sizeOf(hdr.TkyBox) != 32) @compileError("TkyBox ABI drift");
    if (@offsetOf(hdr.TkyString, "len") != 24 or @sizeOf(hdr.TkyString) != 32) @compileError("TkyString ABI drift");
    if (@offsetOf(hdr.TkyVec, "len") != 24 or @offsetOf(hdr.TkyVec, "cap") != 32 or @offsetOf(hdr.TkyVec, "data") != 40)
        @compileError("TkyVec ABI drift");
    if (@offsetOf(hdr.TkyBuf, "len") != 24 or @offsetOf(hdr.TkyBuf, "cap") != 32 or @offsetOf(hdr.TkyBuf, "data") != 40)
        @compileError("TkyBuf ABI drift");
    if (@offsetOf(hdr.TkyFiberCtx, "cancelled") != 4 or @offsetOf(hdr.TkyFiberCtx, "worker_id") != 8 or
        @offsetOf(hdr.TkyFiberCtx, "cancel_mask_depth") != 12 or @offsetOf(hdr.TkyFiberCtx, "fiber") != 16 or
        @offsetOf(hdr.TkyFiberCtx, "fuel") != 24)
        @compileError("TkyFiberCtx ABI drift");
    if (@sizeOf(hdr.TkySlab) != 64 or @offsetOf(hdr.TkySlab, "len") != 32) @compileError("TkySlab ABI drift");
}

// ============================================================================
// 1. Minimal C Externs (for symbols not exposed directly in Zig 0.17.1 std.c)
// ============================================================================

extern "c" fn strerror(errnum: c_int) [*:0]const u8;
extern "c" fn fflush(stream: ?*anyopaque) c_int;
extern "c" fn grantpt(fd: c.fd_t) c_int;
extern "c" fn unlockpt(fd: c.fd_t) c_int;
extern "c" fn ptsname(fd: c.fd_t) ?[*:0]const u8;
extern "c" fn tcsetpgrp(fd: c.fd_t, pgrp: c.pid_t) c_int;
extern "c" fn cfgetispeed(t: *const c.termios) c_ulong;
extern "c" fn cfgetospeed(t: *const c.termios) c_ulong;
extern "c" fn lstat(path: [*:0]const u8, buf: *c.Stat) c_int;
extern "c" fn fstat(fd: c.fd_t, buf: *c.Stat) c_int;
extern "c" fn stat(path: [*:0]const u8, buf: *c.Stat) c_int;
extern "c" fn ioctl(fd: c.fd_t, req: c_ulong, ...) c_int;
extern "c" fn kill(pid: c.pid_t, sig: c_int) c_int;
extern "c" fn sigaction(sig: c_int, act: ?*const c.Sigaction, oact: ?*c.Sigaction) c_int;
extern "c" fn sigemptyset(set: *c.sigset_t) c_int;
extern "c" fn open(path: [*:0]const u8, oflag: c.O, ...) c_int;
extern "c" fn close(fd: c.fd_t) c_int;
extern "c" fn read(fd: c.fd_t, buf: [*]u8, n: usize) isize;
extern "c" fn write(fd: c.fd_t, buf: [*]const u8, n: usize) isize;
extern "c" fn readlink(path: [*:0]const u8, buf: [*]u8, n: usize) isize;
extern "c" fn pipe(fds: *[2]c.fd_t) c_int;
extern "c" fn fcntl(fd: c.fd_t, cmd: c_int, ...) c_int;
extern "c" fn socket(domain: c_int, sock_type: c_int, protocol: c_int) c_int;
extern "c" fn bind(fd: c.fd_t, addr: *const anyopaque, len: c.socklen_t) c_int;
extern "c" fn listen(fd: c.fd_t, backlog: c_int) c_int;
extern "c" fn accept(fd: c.fd_t, addr: ?*anyopaque, len: ?*c.socklen_t) c_int;
extern "c" fn connect(fd: c.fd_t, addr: *const anyopaque, len: c.socklen_t) c_int;
extern "c" fn shutdown(fd: c.fd_t, how: c_int) c_int;
extern "c" fn poll(fds: [*]c.pollfd, nfds: c.nfds_t, timeout: c_int) c_int;
extern "c" fn chmod(path: [*:0]const u8, mode: c.mode_t) c_int;
extern "c" fn mkdir(path: [*:0]const u8, mode: c.mode_t) c_int;
extern "c" fn rmdir(path: [*:0]const u8) c_int;
extern "c" fn unlink(path: [*:0]const u8) c_int;
extern "c" fn access(path: [*:0]const u8, mode: c_int) c_int;
extern "c" fn waitpid(pid: c.pid_t, status: *c_int, options: c_int) c.pid_t;
extern "c" fn clock_gettime(clk: c.clockid_t, ts: *c.timespec) c_int;
extern "c" fn nanosleep(req: *const c.timespec, rem: ?*c.timespec) c_int;
extern "c" fn dup2(old_fd: c.fd_t, new_fd: c.fd_t) c_int;
extern "c" fn execve(path: [*:0]const u8, argv: [*:null]const ?[*:0]const u8, envp: [*:null]const ?[*:0]const u8) c_int;
extern "c" fn fork() c.pid_t;

const sys_eintr: c_int = @intFromEnum(c.E.INTR);
const sys_enoent: c_int = @intFromEnum(c.E.NOENT);
const sys_eagain: c_int = @intFromEnum(c.E.AGAIN);
const sys_ewouldblock: c_int = if (@hasField(c.E, "WOULDBLOCK")) @intFromEnum(c.E.WOULDBLOCK) else sys_eagain;
const sys_eexist: c_int = @intFromEnum(c.E.EXIST);
const sys_esrch: c_int = @intFromEnum(c.E.SRCH);
const sys_eacces: c_int = @intFromEnum(c.E.ACCES);
const sys_eperm: c_int = @intFromEnum(c.E.PERM);
const sys_econnrefused: c_int = @intFromEnum(c.E.CONNREFUSED);
const sys_enomem: c_int = @intFromEnum(c.E.NOMEM);
const sys_eio: c_int = @intFromEnum(c.E.IO);
const sys_enoexec: c_int = @intFromEnum(c.E.NOEXEC);

const linux_fionread: c_ulong = if (is_linux) linux.T.FIONREAD else 0;
const linux_tiocswinsz: c_ulong = if (is_linux) linux.T.IOCSWINSZ else 0;
const linux_tiocsctty: c_ulong = if (is_linux) linux.T.IOCSCTTY else 0;
const linux_tiocgptn: c_ulong = if (is_linux) linux.T.IOCGPTN else 0;
const linux_tiocsptlck: c_ulong = if (is_linux) linux.T.IOCSPTLCK else 0;

const req_fionread: c_ulong = if (is_linux) linux_fionread else 0x4004_667f;
const req_tiocswinsz: c_ulong = if (is_linux) linux_tiocswinsz else 0x8008_7467;
const req_tiocsctty: c_ulong = if (is_linux) linux_tiocsctty else 0x2000_7461;

inline fn curErrno() c_int {
    return c._errno().*;
}

fn errnoMsg(e: c_int) []const u8 {
    return mem.span(strerror(e));
}

fn makeO(comptime mode: enum { rdonly, rdwr }, cloexec: bool, nofollow: bool, noctty: bool) c.O {
    var o: c.O = .{};
    o.ACCMODE = if (mode == .rdonly) .RDONLY else .RDWR;
    o.CLOEXEC = cloexec;
    o.NOFOLLOW = nofollow;
    o.NOCTTY = noctty;
    return o;
}

// ============================================================================
// 2. Thread-Local Return Slot & JSON Formatting Helpers
// ============================================================================

threadlocal var tls_ret: std.ArrayList(u8) = .empty;

fn tlsReturnSlice(s: []const u8) [*:0]const u8 {
    tls_ret.clearRetainingCapacity();
    tls_ret.ensureTotalCapacity(gpa, s.len + 1) catch return oom_envelope;
    tls_ret.appendSliceAssumeCapacity(s);
    tls_ret.appendAssumeCapacity(0);
    return @ptrCast(tls_ret.items.ptr);
}

fn tlsReturnErr(msg: []const u8) [*:0]const u8 {
    var w: std.Io.Writer.Allocating = .init(gpa);
    defer w.deinit();
    writeErrEnvelope(&w.writer, msg, false) catch return oom_envelope;
    return tlsReturnSlice(w.written());
}

fn writeJsonStr(w: *std.Io.Writer, s: []const u8) !void {
    try json.Stringify.encodeJsonString(s, .{}, w);
}

fn writeJsonBytes(w: *std.Io.Writer, bytes: []const u8) !void {
    try w.writeByte('[');
    for (bytes, 0..) |b, i| {
        if (i > 0) try w.writeByte(',');
        try w.print("{d}", .{b});
    }
    try w.writeByte(']');
}

fn writeErrEnvelope(w: *std.Io.Writer, msg: []const u8, newline: bool) !void {
    try w.writeAll("{\"ok\":false,\"error\":");
    try writeJsonStr(w, msg);
    try w.writeAll(if (newline) ",\"observation\":null}\n" else ",\"observation\":null}");
}

// ============================================================================
// 3. Strict RFC 8259 JSON Validation & Parsing (via std.json)
// ============================================================================

fn validateJsonDepth(alloc: Allocator, raw: []const u8, max_depth: usize) !void {
    var scanner = json.Scanner.initCompleteInput(alloc, raw);
    defer scanner.deinit();
    var depth: usize = 0;
    while (true) {
        const tok = try scanner.next();
        switch (tok) {
            .object_begin, .array_begin => {
                depth += 1;
                if (depth > max_depth) return error.JsonTooDeep;
            },
            .object_end, .array_end => depth -= 1,
            .end_of_document => return,
            else => {},
        }
    }
}

fn parseStrictJson(alloc: Allocator, raw: []const u8, err_buf: []u8) ?json.Parsed(json.Value) {
    validateJsonDepth(alloc, raw, GUEST_MAX_JSON_DEPTH) catch |e| {
        const msg = switch (e) {
            error.JsonTooDeep => "JSON nesting too deep",
            error.OutOfMemory => "out of memory",
            else => "invalid JSON input",
        };
        _ = writeErrBuf(err_buf, "{s}", .{msg});
        return null;
    };
    return json.parseFromSlice(json.Value, alloc, raw, .{
        .duplicate_field_behavior = .@"error",
        .parse_numbers = false,
    }) catch |e| {
        const msg = switch (e) {
            error.DuplicateField => "duplicate key in JSON object",
            error.OutOfMemory => "out of memory",
            else => "invalid JSON input",
        };
        _ = writeErrBuf(err_buf, "{s}", .{msg});
        return null;
    };
}

fn writeErrBuf(buf: []u8, comptime fmt: []const u8, args: anytype) []const u8 {
    if (buf.len == 0) return buf[0..0];
    const s = std.fmt.bufPrint(buf[0 .. buf.len - 1], fmt, args) catch {
        const fallback = "error message truncated";
        const n = @min(fallback.len, buf.len - 1);
        @memcpy(buf[0..n], fallback[0..n]);
        buf[n] = 0;
        return buf[0..n];
    };
    buf[s.len] = 0;
    return s;
}

fn parseJsonInt(v: json.Value) ?i64 {
    return switch (v) {
        .integer => |i| i,
        .number_string => |s| blk: {
            if (mem.findAny(u8, s, ".eE") != null) break :blk null;
            break :blk std.fmt.parseInt(i64, s, 10) catch null;
        },
        else => null,
    };
}

fn parseJsonFiniteFloat(v: json.Value) ?f64 {
    const f: f64 = switch (v) {
        .integer => |i| @floatFromInt(i),
        .float => |fl| fl,
        .number_string => |s| std.fmt.parseFloat(f64, s) catch return null,
        else => return null,
    };
    return if (math.isFinite(f)) f else null;
}

fn parseJsonByteArray(alloc: Allocator, opt_v: ?json.Value, require_nonempty: bool, err_buf: []u8) ?[]u8 {
    const v = opt_v orelse {
        _ = writeErrBuf(err_buf, "expected byte array", .{});
        return null;
    };
    const arr = switch (v) {
        .array => |a| a,
        else => {
            _ = writeErrBuf(err_buf, "expected byte array", .{});
            return null;
        },
    };
    if (require_nonempty and arr.items.len == 0) {
        _ = writeErrBuf(err_buf, "expected nonempty byte array", .{});
        return null;
    }
    const out = alloc.alloc(u8, arr.items.len) catch {
        _ = writeErrBuf(err_buf, "out of memory", .{});
        return null;
    };
    for (arr.items, 0..) |el, i| {
        const iv = parseJsonInt(el) orelse {
            alloc.free(out);
            _ = writeErrBuf(err_buf, "byte array element must be an integer in 0..255", .{});
            return null;
        };
        if (iv < 0 or iv > 255) {
            alloc.free(out);
            _ = writeErrBuf(err_buf, "byte array element must be an integer in 0..255", .{});
            return null;
        }
        out[i] = @intCast(iv);
    }
    return out;
}

fn parseJsonDim(opt_v: ?json.Value, name: []const u8, err_buf: []u8) ?u16 {
    const v = opt_v orelse {
        _ = writeErrBuf(err_buf, "{s} must be an integer in 1..65535", .{name});
        return null;
    };
    const iv = parseJsonInt(v) orelse {
        _ = writeErrBuf(err_buf, "{s} must be an integer in 1..65535", .{name});
        return null;
    };
    if (iv < 1 or iv > 65535) {
        _ = writeErrBuf(err_buf, "{s} must be an integer in 1..65535", .{name});
        return null;
    }
    return @intCast(iv);
}

fn parseJsonTimeout(opt_v: ?json.Value, name: []const u8, max_sec: f64, enforce_max: bool, err_buf: []u8) ?f64 {
    const v = opt_v orelse {
        _ = writeErrBuf(err_buf, "{s} must be a finite positive number", .{name});
        return null;
    };
    const d = parseJsonFiniteFloat(v) orelse {
        _ = writeErrBuf(err_buf, "{s} must be a finite positive number", .{name});
        return null;
    };
    if (d <= 0.0 or (enforce_max and d > max_sec)) {
        if (enforce_max) {
            _ = writeErrBuf(err_buf, "{s} must be finite in (0, {d}]", .{ name, max_sec });
        } else {
            _ = writeErrBuf(err_buf, "{s} must be finite and > 0", .{name});
        }
        return null;
    }
    return d;
}

fn hasNul(s: []const u8) bool {
    return mem.findScalar(u8, s, 0) != null;
}

// ============================================================================
// 4. Time, FD, Random, Path & Executable Utilities
// ============================================================================

fn nowMonoNs() i64 {
    var ts: c.timespec = undefined;
    if (clock_gettime(c.CLOCK.MONOTONIC, &ts) != 0) return 0;
    return @as(i64, @intCast(ts.sec)) * ns_per_sec + @as(i64, @intCast(ts.nsec));
}

fn secToNsClamped(sec: f64) i64 {
    if (!math.isFinite(sec) or sec <= 0.0) return 0;
    const clamped = @min(sec, 86400.0);
    return @intFromFloat(clamped * @as(f64, ns_per_sec) + 0.5);
}

fn sleepMs(ms: u32) void {
    var req: c.timespec = .{
        .sec = @intCast(ms / 1000),
        .nsec = @intCast(@as(u64, ms % 1000) * 1_000_000),
    };
    while (nanosleep(&req, &req) == -1 and curErrno() == sys_eintr) {}
}

fn fillRandomBytes(buf: []u8) void {
    if (is_linux) {
        var off: usize = 0;
        while (off < buf.len) {
            const rc = linux.getrandom(buf[off..].ptr, buf.len - off, 0);
            if (linux.errno(rc) == .INTR) continue;
            if (linux.errno(rc) != .SUCCESS) {
                const seed: u64 = @bitCast(nowMonoNs());
                var prng = std.Random.DefaultPrng.init(seed);
                prng.random().bytes(buf[off..]);
                return;
            }
            off += rc;
        }
    } else {
        c.arc4random_buf(buf.ptr, buf.len);
    }
}

fn setCloexec(fd: c.fd_t) bool {
    const flags = fcntl(fd, c.F.GETFD);
    if (flags < 0) return false;
    return fcntl(fd, c.F.SETFD, flags | c.FD_CLOEXEC) == 0;
}

fn setNonblock(fd: c.fd_t) bool {
    const flags = fcntl(fd, c.F.GETFL);
    if (flags < 0) return false;
    const nonblock: c_int = @bitCast(c.O{ .NONBLOCK = true });
    return fcntl(fd, c.F.SETFL, flags | nonblock) == 0;
}

fn makePipeCloexec(fds: *[2]c.fd_t) bool {
    if (is_linux) {
        return linux.errno(linux.pipe2(fds, .{ .CLOEXEC = true })) == .SUCCESS;
    }
    if (pipe(fds) != 0) return false;
    if (!setCloexec(fds[0]) or !setCloexec(fds[1])) {
        _ = close(fds[0]);
        _ = close(fds[1]);
        return false;
    }
    return true;
}

fn makeUnixStreamCloexec() c.fd_t {
    if (is_linux) {
        const sock_cloexec: u32 = linux.SOCK.STREAM | linux.SOCK.CLOEXEC;
        const rc = linux.socket(linux.AF.UNIX, sock_cloexec, 0);
        if (linux.errno(rc) != .SUCCESS) {
            c._errno().* = @intFromEnum(linux.errno(rc));
            return -1;
        }
        return @intCast(rc);
    }
    const fd = socket(c.AF.UNIX, c.SOCK.STREAM, 0);
    if (fd < 0) return -1;
    if (!setCloexec(fd)) {
        _ = close(fd);
        return -1;
    }
    return fd;
}

fn writeAllFd(fd: c.fd_t, data: []const u8) bool {
    var off: usize = 0;
    while (off < data.len) {
        const n = write(fd, data[off..].ptr, data.len - off);
        if (n < 0) {
            if (curErrno() == sys_eintr) continue;
            return false;
        }
        off += @intCast(n);
    }
    return true;
}

fn resetSigpipe(ignore: bool) void {
    const handler: c.Sigaction.handler_fn = @ptrFromInt(if (ignore) @as(usize, 1) else @as(usize, 0));
    var sa = mem.zeroes(c.Sigaction);
    sa.handler = .{ .handler = handler };
    _ = sigemptyset(&sa.mask);
    _ = sigaction(@intFromEnum(c.SIG.PIPE), &sa, null);
}

fn readSelfExe(alloc: Allocator) ![]u8 {
    if (is_linux) {
        var cap: usize = 256;
        while (cap <= (1 << 20)) : (cap *= 2) {
            const buf = try alloc.alloc(u8, cap);
            errdefer alloc.free(buf);
            const rc = linux.readlink("/proc/self/exe", buf.ptr, cap);
            if (linux.errno(rc) != .SUCCESS) return error.SelfExeFailed;
            if (rc < cap) return try alloc.realloc(buf, rc);
            alloc.free(buf);
        }
        return error.SelfExeFailed;
    } else if (is_darwin) {
        var sz: u32 = 0;
        var dummy: [1]u8 = undefined;
        _ = c._NSGetExecutablePath(&dummy, &sz);
        if (sz == 0) return error.SelfExeFailed;
        const buf = try alloc.alloc(u8, sz + 1);
        errdefer alloc.free(buf);
        if (c._NSGetExecutablePath(buf.ptr, &sz) != 0) return error.SelfExeFailed;
        const len = mem.findScalar(u8, buf, 0) orelse return error.SelfExeFailed;
        return try alloc.realloc(buf, len);
    } else {
        return error.SelfExeFailed;
    }
}

const FileMeta = struct {
    mode: u32,
    uid: u32,
};

fn lstatMeta(path_z: [*:0]const u8) ?FileMeta {
    if (is_linux) {
        var sx = mem.zeroes(linux.Statx);
        const mask: linux.STATX = .{ .TYPE = true, .MODE = true, .UID = true };
        const rc = linux.statx(linux.AT.FDCWD, path_z, linux.AT.SYMLINK_NOFOLLOW, mask, &sx);
        if (linux.errno(rc) != .SUCCESS) {
            c._errno().* = @intFromEnum(linux.errno(rc));
            return null;
        }
        return .{ .mode = sx.mode, .uid = sx.uid };
    } else {
        var st: c.Stat = undefined;
        if (lstat(path_z, &st) != 0) return null;
        return .{ .mode = st.mode, .uid = st.uid };
    }
}

fn statIsNonDir(path_z: [*:0]const u8) bool {
    if (is_linux) {
        var sx = mem.zeroes(linux.Statx);
        const rc = linux.statx(linux.AT.FDCWD, path_z, 0, .{ .TYPE = true }, &sx);
        if (linux.errno(rc) != .SUCCESS) {
            c._errno().* = @intFromEnum(linux.errno(rc));
            return false;
        }
        return (sx.mode & linux.S.IFMT) != linux.S.IFDIR;
    } else {
        var st: c.Stat = undefined;
        if (stat(path_z, &st) != 0) return false;
        return (st.mode & c.S.IFMT) != c.S.IFDIR;
    }
}

fn fstatIsReg(fd: c.fd_t) bool {
    if (is_linux) {
        var sx = mem.zeroes(linux.Statx);
        const rc = linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .TYPE = true }, &sx);
        if (linux.errno(rc) != .SUCCESS) {
            c._errno().* = @intFromEnum(linux.errno(rc));
            return false;
        }
        return (sx.mode & linux.S.IFMT) == linux.S.IFREG;
    } else {
        var st: c.Stat = undefined;
        if (fstat(fd, &st) != 0) return false;
        return (st.mode & c.S.IFMT) == c.S.IFREG;
    }
}

fn validatePrivateDirPath(dir: []const u8) bool {
    if (!mem.startsWith(u8, dir, guest_dir_prefix)) return false;
    const suffix = dir[guest_dir_prefix.len..];
    return suffix.len > 0 and mem.findScalar(u8, suffix, '/') == null;
}

fn validateOwnedPrivateDir(dir_z: [:0]const u8, err_buf: []u8) bool {
    if (!validatePrivateDirPath(dir_z)) {
        _ = writeErrBuf(err_buf, "invalid session directory path", .{});
        return false;
    }
    const meta = lstatMeta(dir_z.ptr) orelse {
        _ = writeErrBuf(err_buf, "lstat session directory: {s}", .{errnoMsg(curErrno())});
        return false;
    };
    if ((meta.mode & c.S.IFMT) != c.S.IFDIR) {
        _ = writeErrBuf(err_buf, "session directory is not a directory", .{});
        return false;
    }
    if (meta.uid != c.geteuid()) {
        _ = writeErrBuf(err_buf, "session directory is not owned by current user", .{});
        return false;
    }
    if ((meta.mode & 0o777) != 0o700) {
        _ = writeErrBuf(err_buf, "session directory must have mode 0700", .{});
        return false;
    }
    return true;
}

fn cleanupPrivateDir(dir: []const u8) void {
    if (!validatePrivateDirPath(dir)) return;
    var sock_buf: [path_max]u8 = undefined;
    if (std.fmt.bufPrintSentinel(&sock_buf, "{s}/socket", .{dir}, 0)) |sp| {
        _ = unlink(sp.ptr);
    } else |_| {}
    var dir_buf: [path_max]u8 = undefined;
    if (std.fmt.bufPrintSentinel(&dir_buf, "{s}", .{dir}, 0)) |dp| {
        _ = rmdir(dp.ptr);
    } else |_| {}
}

fn createPrivateSessionDir(out: *[guest_dir_prefix.len + 6:0]u8, err_buf: []u8) bool {
    const alphabet = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz";
    for (0..64) |_| {
        var rnd: [6]u8 = undefined;
        fillRandomBytes(&rnd);
        @memcpy(out[0..guest_dir_prefix.len], guest_dir_prefix);
        for (0..6) |i| out[guest_dir_prefix.len + i] = alphabet[rnd[i] % alphabet.len];
        out[guest_dir_prefix.len + 6] = 0;
        if (mkdir(out.ptr, 0o700) == 0) {
            if (chmod(out.ptr, 0o700) != 0) {
                _ = writeErrBuf(err_buf, "chmod session directory: {s}", .{errnoMsg(curErrno())});
                cleanupPrivateDir(out[0..]);
                return false;
            }
            return true;
        }
        if (curErrno() != sys_eexist) {
            _ = writeErrBuf(err_buf, "mkdir session directory: {s}", .{errnoMsg(curErrno())});
            return false;
        }
    }
    _ = writeErrBuf(err_buf, "failed to create unique session directory", .{});
    return false;
}

fn resolveExecutable(alloc: Allocator, prog: [:0]const u8, err_out: *c_int) ?[:0]u8 {
    err_out.* = sys_enoent;
    if (prog.len == 0) return null;
    if (mem.findScalar(u8, prog, '/') != null) {
        err_out.* = 0;
        return alloc.dupeSentinel(u8, prog, 0) catch {
            err_out.* = sys_enomem;
            return null;
        };
    }
    const path_env = if (c.getenv("PATH")) |p| mem.span(p) else "/bin:/usr/bin";
    if (path_env.len == 0) return null;
    var saved_err: c_int = sys_enoent;
    var it = mem.splitScalar(u8, path_env, ':');
    while (it.next()) |raw_dir| {
        const dir = if (raw_dir.len == 0) "." else raw_dir;
        const sep = if (dir[dir.len - 1] == '/') "" else "/";
        const cand = std.fmt.allocPrintSentinel(alloc, "{s}{s}{s}", .{ dir, sep, prog }, 0) catch {
            err_out.* = sys_enomem;
            return null;
        };
        if (statIsNonDir(cand.ptr)) {
            if (access(cand.ptr, 1) == 0) {
                err_out.* = 0;
                return cand;
            }
            const e = curErrno();
            if (e == sys_eacces or e == sys_eperm) saved_err = e;
        } else {
            const e = curErrno();
            if (e == sys_eacces or e == sys_eperm) saved_err = e;
        }
        alloc.free(cand);
    }
    err_out.* = saved_err;
    return null;
}

// ============================================================================
// 5. Normalized Termios Snapshot & JSON Encoding
// ============================================================================

fn captureTermios(fd: c.fd_t, out: *GuestTermios) bool {
    out.* = .{};
    if (is_linux) {
        var t = mem.zeroes(linux.termios);
        if (linux.errno(linux.tcgetattr(fd, &t)) != .SUCCESS) return false;
        const iflag: u32 = @bitCast(t.iflag);
        const oflag: u32 = @bitCast(t.oflag);
        var cflag: u32 = @bitCast(t.cflag);
        var lflag_s = t.lflag;
        lflag_s.PENDIN = false;
        const lflag: u32 = @bitCast(lflag_s);
        const cbaud: u32 = 0o010017;
        const bother: u32 = 0o010000;
        const ibshift: u5 = 16;
        const cibaud: u32 = cbaud << ibshift;
        const out_baud = cflag & cbaud;
        const in_baud = (cflag & cibaud) >> ibshift;
        if (in_baud == out_baud and out_baud != bother) cflag &= ~cibaud;
        out.iflag = iflag;
        out.oflag = oflag;
        out.cflag = cflag;
        out.lflag = lflag;
        out.ispeed = if (in_baud == 0 and out_baud != bother) out_baud else in_baud;
        out.ospeed = out_baud;
        const n = @min(t.cc.len, 32);
        @memcpy(out.cc[0..n], t.cc[0..n]);
        return true;
    } else {
        var t = mem.zeroes(c.termios);
        if (c.tcgetattr(fd, &t) != 0) return false;
        var lflag_s = t.lflag;
        if (@hasField(@TypeOf(lflag_s), "PENDIN")) lflag_s.PENDIN = false;
        out.iflag = @as(u64, @intCast(@as(u64, @bitCast(t.iflag))));
        out.oflag = @as(u64, @intCast(@as(u64, @bitCast(t.oflag))));
        out.cflag = @as(u64, @intCast(@as(u64, @bitCast(t.cflag))));
        out.lflag = @as(u64, @intCast(@as(u64, @bitCast(lflag_s))));
        out.ispeed = cfgetispeed(&t);
        out.ospeed = cfgetospeed(&t);
        const n = @min(t.cc.len, 32);
        @memcpy(out.cc[0..n], t.cc[0..n]);
        return true;
    }
}

fn termiosEq(a: *const GuestTermios, b: *const GuestTermios) bool {
    return a.iflag == b.iflag and a.oflag == b.oflag and a.cflag == b.cflag and
        a.lflag == b.lflag and a.ispeed == b.ispeed and a.ospeed == b.ospeed and
        mem.eql(u8, &a.cc, &b.cc);
}

fn writeTermiosJson(w: *std.Io.Writer, t: *const GuestTermios) !void {
    try w.print("[{d},{d},{d},{d},{d},{d},", .{ t.iflag, t.oflag, t.cflag, t.lflag, t.ispeed, t.ospeed });
    try writeJsonBytes(w, &t.cc);
    try w.writeByte(']');
}

// ============================================================================
// 6. Start / Serve Request Parsing & Serialization
// ============================================================================

const StartReq = struct {
    dir: ?[:0]u8 = null,
    argv: [][:0]u8 = &.{},
    argv_filled: usize = 0,
    argv_ptrs: [*:null]?[*:0]const u8 = undefined,
    argv_store: []?[*:0]const u8 = &.{},
    rows: u16 = 0,
    cols: u16 = 0,
    has_input: bool = false,
    input: []u8 = &.{},
    timeout_sec: f64 = 0,

    fn deinit(self: *StartReq, alloc: Allocator) void {
        if (self.dir) |d| alloc.free(d);
        for (self.argv[0..self.argv_filled]) |a| alloc.free(a);
        if (self.argv.len > 0) alloc.free(self.argv);
        if (self.argv_store.len > 0) alloc.free(self.argv_store);
        if (self.input.len > 0) alloc.free(self.input);
        self.* = .{};
    }
};

fn parseStartReq(alloc: Allocator, raw: []const u8, expect_dir: bool, err_buf: []u8) ?StartReq {
    var parsed = parseStrictJson(alloc, raw, err_buf) orelse return null;
    defer parsed.deinit();
    const obj = switch (parsed.value) {
        .object => |o| o,
        else => {
            _ = writeErrBuf(err_buf, "expected JSON object", .{});
            return null;
        },
    };
    var it = obj.iterator();
    while (it.next()) |entry| {
        const k = entry.key_ptr.*;
        const known = mem.eql(u8, k, "argv") or mem.eql(u8, k, "rows") or
            mem.eql(u8, k, "columns") or mem.eql(u8, k, "input") or
            mem.eql(u8, k, "timeout") or (expect_dir and mem.eql(u8, k, "dir"));
        if (!known) {
            _ = writeErrBuf(err_buf, "unknown request field: {s}", .{k});
            return null;
        }
    }
    var req: StartReq = .{};
    var committed = false;
    defer if (!committed) req.deinit(alloc);

    if (expect_dir) {
        const dv = obj.get("dir") orelse {
            _ = writeErrBuf(err_buf, "dir must be a nonempty NUL-free string", .{});
            return null;
        };
        const ds = switch (dv) {
            .string => |s| s,
            else => {
                _ = writeErrBuf(err_buf, "dir must be a nonempty NUL-free string", .{});
                return null;
            },
        };
        if (ds.len == 0 or hasNul(ds)) {
            _ = writeErrBuf(err_buf, "dir must be a nonempty NUL-free string", .{});
            return null;
        }
        req.dir = alloc.dupeSentinel(u8, ds, 0) catch {
            _ = writeErrBuf(err_buf, "out of memory", .{});
            return null;
        };
    }

    const av = switch (obj.get("argv") orelse {
        _ = writeErrBuf(err_buf, "argv must be a nonempty array of strings", .{});
        return null;
    }) {
        .array => |a| a,
        else => {
            _ = writeErrBuf(err_buf, "argv must be a nonempty array of strings", .{});
            return null;
        },
    };
    if (av.items.len == 0) {
        _ = writeErrBuf(err_buf, "argv must be a nonempty array of strings", .{});
        return null;
    }
    req.argv = alloc.alloc([:0]u8, av.items.len) catch {
        _ = writeErrBuf(err_buf, "out of memory", .{});
        return null;
    };
    req.argv_store = alloc.alloc(?[*:0]const u8, av.items.len + 1) catch {
        _ = writeErrBuf(err_buf, "out of memory", .{});
        return null;
    };
    for (av.items, 0..) |el, i| {
        const s = switch (el) {
            .string => |str| str,
            else => {
                _ = writeErrBuf(err_buf, "argv entries must be NUL-free strings", .{});
                return null;
            },
        };
        if (hasNul(s)) {
            _ = writeErrBuf(err_buf, "argv entries must be NUL-free strings", .{});
            return null;
        }
        if (i == 0 and s.len == 0) {
            _ = writeErrBuf(err_buf, "argv[0] must not be empty", .{});
            return null;
        }
        const dup = alloc.dupeSentinel(u8, s, 0) catch {
            _ = writeErrBuf(err_buf, "out of memory", .{});
            return null;
        };
        req.argv[i] = dup;
        req.argv_store[i] = dup.ptr;
        req.argv_filled = i + 1;
    }
    req.argv_store[av.items.len] = null;
    req.argv_ptrs = @ptrCast(req.argv_store.ptr);

    req.rows = parseJsonDim(obj.get("rows"), "rows", err_buf) orelse return null;
    req.cols = parseJsonDim(obj.get("columns"), "columns", err_buf) orelse return null;
    req.timeout_sec = parseJsonTimeout(obj.get("timeout"), "timeout", 60.0, true, err_buf) orelse return null;

    if (obj.get("input")) |iv| {
        if (iv != .null) {
            req.has_input = true;
            req.input = parseJsonByteArray(alloc, iv, false, err_buf) orelse return null;
        }
    }
    committed = true;
    return req;
}

fn serializeServeReq(w: *std.Io.Writer, req: *const StartReq, dir: []const u8) !void {
    try w.writeAll("{\"dir\":");
    try writeJsonStr(w, dir);
    try w.writeAll(",\"argv\":[");
    for (req.argv, 0..) |a, i| {
        if (i > 0) try w.writeByte(',');
        try writeJsonStr(w, a);
    }
    try w.print("],\"rows\":{d},\"columns\":{d},\"input\":", .{ req.rows, req.cols });
    if (req.has_input) try writeJsonBytes(w, req.input) else try w.writeAll("null");
    try w.print(",\"timeout\":{d}}}", .{req.timeout_sec});
}

// ============================================================================
// 7. Exported: Self Exe & Physical lstat Snapshot Entry
// ============================================================================

pub export fn tky_guest_self_exe() callconv(.c) [*:0]const u8 {
    const exe = readSelfExe(gpa) catch return tlsReturnSlice("");
    defer gpa.free(exe);
    return tlsReturnSlice(exe);
}

pub export fn tky_guest_lstat_entry(raw_path: ?[*:0]const u8) callconv(.c) [*:0]const u8 {
    const path_z = raw_path orelse return tlsReturnSlice("ERR:snapshot path must not be empty");
    const path = mem.span(path_z);
    if (path.len == 0) return tlsReturnSlice("ERR:snapshot path must not be empty");

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var msg_buf: [path_max + 128]u8 = undefined;

    const meta = lstatMeta(path_z) orelse {
        const e = curErrno();
        if (e == sys_enoent) {
            out.writer.writeAll("OK:{\"path\":") catch return tlsReturnSlice("ERR:out of memory");
            writeJsonStr(&out.writer, path) catch return tlsReturnSlice("ERR:out of memory");
            out.writer.writeAll(",\"kind\":\"missing\",\"data\":[],\"target\":[]}") catch return tlsReturnSlice("ERR:out of memory");
            return tlsReturnSlice(out.written());
        }
        return tlsReturnSlice(writeErrBuf(&msg_buf, "ERR:lstat {s}: {s}", .{ path, errnoMsg(e) }));
    };

    const ftype = meta.mode & c.S.IFMT;
    if (ftype == c.S.IFREG) {
        const fd = open(path_z, makeO(.rdonly, true, true, false));
        if (fd < 0) return tlsReturnSlice(writeErrBuf(&msg_buf, "ERR:open {s}: {s}", .{ path, errnoMsg(curErrno()) }));
        defer _ = close(fd);
        c._errno().* = 0;
        if (!fstatIsReg(fd)) {
            const e = curErrno();
            const reason = if (e != 0) errnoMsg(e) else "not a regular file";
            return tlsReturnSlice(writeErrBuf(&msg_buf, "ERR:file changed or unsupported during read {s}: {s}", .{ path, reason }));
        }
        var data: std.ArrayList(u8) = .empty;
        defer data.deinit(gpa);
        var chunk: [16384]u8 = undefined;
        while (true) {
            const n = read(fd, &chunk, chunk.len);
            if (n < 0) {
                if (curErrno() == sys_eintr) continue;
                return tlsReturnSlice(writeErrBuf(&msg_buf, "ERR:read {s}: {s}", .{ path, errnoMsg(curErrno()) }));
            }
            if (n == 0) break;
            data.appendSlice(gpa, chunk[0..@intCast(n)]) catch return tlsReturnSlice("ERR:out of memory reading file");
        }
        out.writer.writeAll("OK:{\"path\":") catch return tlsReturnSlice("ERR:out of memory");
        writeJsonStr(&out.writer, path) catch return tlsReturnSlice("ERR:out of memory");
        out.writer.writeAll(",\"kind\":\"file\",\"data\":") catch return tlsReturnSlice("ERR:out of memory");
        writeJsonBytes(&out.writer, data.items) catch return tlsReturnSlice("ERR:out of memory");
        out.writer.writeAll(",\"target\":[]}") catch return tlsReturnSlice("ERR:out of memory");
        return tlsReturnSlice(out.written());
    }
    if (ftype == c.S.IFDIR) {
        out.writer.writeAll("OK:{\"path\":") catch return tlsReturnSlice("ERR:out of memory");
        writeJsonStr(&out.writer, path) catch return tlsReturnSlice("ERR:out of memory");
        out.writer.writeAll(",\"kind\":\"directory\",\"data\":[],\"target\":[]}") catch return tlsReturnSlice("ERR:out of memory");
        return tlsReturnSlice(out.written());
    }
    if (ftype == c.S.IFLNK) {
        var cap: usize = 256;
        while (cap <= (1 << 20)) : (cap *= 2) {
            const target = gpa.alloc(u8, cap) catch return tlsReturnSlice("ERR:out of memory");
            defer gpa.free(target);
            const n = readlink(path_z, target.ptr, cap);
            if (n < 0) return tlsReturnSlice(writeErrBuf(&msg_buf, "ERR:readlink {s}: {s}", .{ path, errnoMsg(curErrno()) }));
            const got: usize = @intCast(n);
            if (got < cap) {
                out.writer.writeAll("OK:{\"path\":") catch return tlsReturnSlice("ERR:out of memory");
                writeJsonStr(&out.writer, path) catch return tlsReturnSlice("ERR:out of memory");
                out.writer.writeAll(",\"kind\":\"symlink\",\"data\":[],\"target\":") catch return tlsReturnSlice("ERR:out of memory");
                writeJsonBytes(&out.writer, target[0..got]) catch return tlsReturnSlice("ERR:out of memory");
                out.writer.writeByte('}') catch return tlsReturnSlice("ERR:out of memory");
                return tlsReturnSlice(out.written());
            }
        }
        return tlsReturnSlice("ERR:symlink target too large");
    }
    return tlsReturnSlice(writeErrBuf(&msg_buf, "ERR:unsupported special file type for {s}", .{path}));
}

// ============================================================================
// 8. Exported: PTY Start (spawn `self serve <json>` with readiness pipe fd 3)
// ============================================================================

fn spawnServeProcess(self_exe: [:0]const u8, serve_json: [:0]const u8, devnull: c.fd_t, write_fd: c.fd_t, err_buf: []u8) ?c.pid_t {
    var argv_buf = [_]?[*:0]const u8{ self_exe.ptr, "serve", serve_json.ptr, null };
    if (is_darwin) {
        var fa: c.posix_spawn_file_actions_t = undefined;
        _ = c.posix_spawn_file_actions_init(&fa);
        defer _ = c.posix_spawn_file_actions_destroy(&fa);
        _ = c.posix_spawn_file_actions_adddup2(&fa, devnull, 0);
        _ = c.posix_spawn_file_actions_adddup2(&fa, devnull, 1);
        _ = c.posix_spawn_file_actions_adddup2(&fa, devnull, 2);
        _ = c.posix_spawn_file_actions_adddup2(&fa, write_fd, 3);
        var attr: c.posix_spawnattr_t = undefined;
        _ = c.posix_spawnattr_init(&attr);
        defer _ = c.posix_spawnattr_destroy(&attr);
        if (@hasField(c.POSIX_SPAWN, "SETSID")) {
            _ = c.posix_spawnattr_setflags(&attr, .{ .SETSID = true });
        }
        var pid: c.pid_t = -1;
        const rc = c.posix_spawn(&pid, self_exe.ptr, &fa, &attr, @ptrCast(&argv_buf), @ptrCast(c.environ));
        if (rc != 0) {
            _ = writeErrBuf(err_buf, "posix_spawn serve: {s}", .{errnoMsg(rc)});
            return null;
        }
        return pid;
    } else if (is_linux) {
        const rc = linux.fork();
        const err = linux.errno(rc);
        if (err != .SUCCESS) {
            _ = writeErrBuf(err_buf, "fork serve: {s}", .{errnoMsg(@intFromEnum(err))});
            return null;
        }
        if (rc == 0) {
            _ = linux.setsid();
            _ = linux.dup2(devnull, 0);
            _ = linux.dup2(devnull, 1);
            _ = linux.dup2(devnull, 2);
            _ = linux.dup2(write_fd, 3);
            if (devnull > 3) _ = linux.close(devnull);
            if (write_fd > 3) _ = linux.close(write_fd);
            _ = linux.execve(self_exe.ptr, @ptrCast(&argv_buf), @ptrCast(c.environ));
            linux.exit_group(127);
        }
        return @intCast(rc);
    } else {
        _ = writeErrBuf(err_buf, "unsupported platform for pty_start", .{});
        return null;
    }
}

pub export fn tky_guest_pty_start(req_ptr: ?[*:0]const u8) callconv(.c) [*:0]const u8 {
    const raw_z = req_ptr orelse return tlsReturnErr("missing start request JSON");
    var err_buf: [256]u8 = undefined;
    var req = parseStartReq(gpa, mem.span(raw_z), false, &err_buf) orelse return tlsReturnErr(mem.sliceTo(&err_buf, 0));
    defer req.deinit(gpa);

    const self_exe = readSelfExe(gpa) catch return tlsReturnErr("unable to resolve self executable path");
    defer gpa.free(self_exe);
    const self_exe_z = gpa.dupeSentinel(u8, self_exe, 0) catch return tlsReturnErr("out of memory");
    defer gpa.free(self_exe_z);

    var dir_buf: [guest_dir_prefix.len + 6:0]u8 = undefined;
    if (!createPrivateSessionDir(&dir_buf, &err_buf)) return tlsReturnErr(mem.sliceTo(&err_buf, 0));
    const dir_slice: []const u8 = dir_buf[0..];
    var keep_dir = false;
    defer if (!keep_dir) cleanupPrivateDir(dir_slice);

    const check_addr: c.sockaddr.un = undefined;
    if (dir_slice.len + "/socket".len >= check_addr.path.len) return tlsReturnErr("socket path exceeds sun_path limit");

    var serve_w: std.Io.Writer.Allocating = .init(gpa);
    defer serve_w.deinit();
    serializeServeReq(&serve_w.writer, &req, dir_slice) catch return tlsReturnErr("out of memory building serve request");
    serve_w.writer.writeByte(0) catch return tlsReturnErr("out of memory building serve request");
    const serve_z: [:0]const u8 = serve_w.written()[0 .. serve_w.written().len - 1 :0];

    var ready_pipe: [2]c.fd_t = .{ -1, -1 };
    if (!makePipeCloexec(&ready_pipe)) return tlsReturnErr(writeErrBuf(&err_buf, "pipe: {s}", .{errnoMsg(curErrno())}));
    var write_fd = ready_pipe[1];
    if (write_fd <= 3) {
        const dupfd = fcntl(write_fd, c.F.DUPFD_CLOEXEC, @as(c_int, 4));
        if (dupfd < 0) {
            _ = close(ready_pipe[0]);
            _ = close(write_fd);
            return tlsReturnErr(writeErrBuf(&err_buf, "fcntl F_DUPFD_CLOEXEC: {s}", .{errnoMsg(curErrno())}));
        }
        _ = close(write_fd);
        write_fd = dupfd;
    }
    const devnull = open("/dev/null", makeO(.rdwr, true, false, false));
    if (devnull < 0) {
        _ = close(ready_pipe[0]);
        _ = close(write_fd);
        return tlsReturnErr(writeErrBuf(&err_buf, "open /dev/null: {s}", .{errnoMsg(curErrno())}));
    }

    const pid = spawnServeProcess(self_exe_z, serve_z, devnull, write_fd, &err_buf) orelse {
        _ = close(devnull);
        _ = close(write_fd);
        _ = close(ready_pipe[0]);
        return tlsReturnErr(mem.sliceTo(&err_buf, 0));
    };
    _ = close(devnull);
    _ = close(write_fd);

    const deadline_ns = nowMonoNs() + secToNsClamped(@min(req.timeout_sec + 5.0, 65.0));
    var reply: std.ArrayList(u8) = .empty;
    defer reply.deinit(gpa);
    var got_line = false;
    var timed_out = false;
    while (true) {
        const rem_ns = deadline_ns - nowMonoNs();
        if (rem_ns <= 0) {
            timed_out = true;
            break;
        }
        const timeout_ms: c_int = @max(1, @as(c_int, @intCast(@divTrunc(rem_ns + 999_999, 1_000_000))));
        var pfd = [1]c.pollfd{.{ .fd = ready_pipe[0], .events = c.POLL.IN, .revents = 0 }};
        const prc = poll(&pfd, 1, timeout_ms);
        if (prc < 0) {
            if (curErrno() == sys_eintr) continue;
            break;
        }
        if (prc == 0) {
            timed_out = true;
            break;
        }
        var chunk: [4096]u8 = undefined;
        const n = read(ready_pipe[0], &chunk, chunk.len);
        if (n < 0) {
            if (curErrno() == sys_eintr) continue;
            break;
        }
        if (n == 0) break;
        const got: usize = @intCast(n);
        const nl = mem.findScalar(u8, chunk[0..got], '\n');
        const take = nl orelse got;
        if (reply.items.len + take > GUEST_MAX_LINE_BYTES) break;
        reply.appendSlice(gpa, chunk[0..take]) catch break;
        if (nl != null) {
            got_line = true;
            break;
        }
    }
    _ = close(ready_pipe[0]);

    if (timed_out) {
        _ = kill(-pid, @intFromEnum(c.SIG.KILL));
        _ = kill(pid, @intFromEnum(c.SIG.KILL));
        var st: c_int = 0;
        while (waitpid(pid, &st, 0) < 0 and curErrno() == sys_eintr) {}
        return tlsReturnErr("timed out waiting for PTY session server readiness");
    }

    if (got_line and reply.items.len > 0 and reply.items[0] == '{') {
        var jerr: [128]u8 = undefined;
        if (parseStrictJson(gpa, reply.items, &jerr)) |parsed_val| {
            var parsed = parsed_val;
            defer parsed.deinit();
            if (parsed.value == .object) {
                if (parsed.value.object.get("ok")) |okv| {
                    if (okv == .bool) {
                        if (okv.bool) {
                            keep_dir = true;
                            return tlsReturnSlice(reply.items);
                        }
                        var st: c_int = 0;
                        while (waitpid(pid, &st, 0) < 0 and curErrno() == sys_eintr) {}
                        return tlsReturnSlice(reply.items);
                    }
                }
            }
        }
    }
    var st: c_int = 0;
    while (waitpid(pid, &st, 0) < 0 and curErrno() == sys_eintr) {}
    return tlsReturnErr("PTY session server failed before becoming ready");
}

// ============================================================================
// 9. Exported: PTY Session Server (single-threaded poll loop)
// ============================================================================

const ActiveReqKind = enum { none, expect, wait, send };

const ServeState = struct {
    master_fd: c.fd_t = -1,
    stdout_fd: c.fd_t = -1,
    stdin_fd: c.fd_t = -1,
    listen_fd: c.fd_t = -1,
    client_fd: c.fd_t = -1,
    child_pid: c.pid_t = -1,
    child_exited: bool = false,
    exit_code: i32 = 0,
    signaled: bool = false,
    term_signal: i32 = 0,
    watchdog_fired: bool = false,
    watchdog_ns: i64 = 0,
    drain_timer_set: bool = false,
    drain_deadline_ns: i64 = 0,
    io_drained: bool = false,

    stdout_buf: std.ArrayList(u8) = .empty,
    stdout_cursor: usize = 0,
    term_buf: std.ArrayList(u8) = .empty,
    term_cursor: usize = 0,

    has_input: bool = false,
    input_bytes: []const u8 = &.{},
    input_off: usize = 0,
    unread_captured: bool = false,
    unread_buf: std.ArrayList(u8) = .empty,

    initial_termios: GuestTermios = .{},
    current_termios: GuestTermios = .{},

    req_line: std.ArrayList(u8) = .empty,
    reply_buf: std.ArrayList(u8) = .empty,
    reply_off: usize = 0,
    has_reply: bool = false,
    closing_after_reply: bool = false,

    active_req: ActiveReqKind = .none,
    req_deadline_ns: i64 = 0,
    expect_stdout: bool = false,
    expect_bytes: []u8 = &.{},
    send_bytes: []u8 = &.{},
    send_off: usize = 0,

    fn clearActive(self: *ServeState) void {
        if (self.expect_bytes.len > 0) gpa.free(self.expect_bytes);
        self.expect_bytes = &.{};
        if (self.send_bytes.len > 0) gpa.free(self.send_bytes);
        self.send_bytes = &.{};
        self.send_off = 0;
        self.active_req = .none;
        self.req_deadline_ns = 0;
    }

    fn deinit(self: *ServeState) void {
        if (self.client_fd >= 0) _ = close(self.client_fd);
        if (self.listen_fd >= 0) _ = close(self.listen_fd);
        if (self.master_fd >= 0) _ = close(self.master_fd);
        if (self.stdout_fd >= 0) _ = close(self.stdout_fd);
        if (self.stdin_fd >= 0) _ = close(self.stdin_fd);
        self.clearActive();
        self.stdout_buf.deinit(gpa);
        self.term_buf.deinit(gpa);
        self.unread_buf.deinit(gpa);
        self.req_line.deinit(gpa);
        self.reply_buf.deinit(gpa);
    }

    fn refreshTermios(self: *ServeState) void {
        if (self.master_fd < 0) return;
        var cur: GuestTermios = .{};
        if (captureTermios(self.master_fd, &cur)) self.current_termios = cur;
    }

    fn captureUnread(self: *ServeState) void {
        if (!self.has_input or self.unread_captured) return;
        self.unread_captured = true;
        self.unread_buf.clearRetainingCapacity();
        var pending: usize = 0;
        if (self.stdin_fd >= 0) {
            var q: c_int = 0;
            if (ioctl(self.stdin_fd, req_fionread, &q) == 0 and q > 0) {
                pending = @min(@as(usize, @intCast(q)), self.input_off);
            }
            _ = close(self.stdin_fd);
            self.stdin_fd = -1;
        }
        const start = self.input_off - pending;
        if (start < self.input_bytes.len) {
            self.unread_buf.appendSlice(gpa, self.input_bytes[start..]) catch {};
        }
    }

    fn reapChild(self: *ServeState) void {
        if (self.child_exited or self.child_pid <= 0) return;
        var wst: c_int = 0;
        if (waitpid(self.child_pid, &wst, c.W.NOHANG) == self.child_pid) {
            self.child_exited = true;
            const uw: u32 = @bitCast(wst);
            if (c.W.IFEXITED(uw)) {
                self.signaled = false;
                self.exit_code = c.W.EXITSTATUS(uw);
            } else if (c.W.IFSIGNALED(uw)) {
                self.signaled = true;
                self.term_signal = @intCast(@intFromEnum(c.W.TERMSIG(uw)));
            } else {
                self.signaled = false;
                self.exit_code = 0;
            }
            self.captureUnread();
            if (!self.drain_timer_set) {
                self.drain_timer_set = true;
                self.drain_deadline_ns = nowMonoNs() + post_exit_drain_ns;
            }
        }
    }

    fn writeObservation(self: *ServeState, w: *std.Io.Writer) !void {
        self.refreshTermios();
        const restored = termiosEq(&self.initial_termios, &self.current_termios);
        try w.writeAll("{\"stdout\":");
        try writeJsonBytes(w, self.stdout_buf.items);
        try w.writeAll(",\"terminal\":");
        try writeJsonBytes(w, self.term_buf.items);
        try w.writeAll(",\"unreadInput\":");
        try writeJsonBytes(w, if (self.child_exited and self.has_input) self.unread_buf.items else &.{});
        try w.writeAll(",\"status\":");
        if (!self.child_exited) {
            try w.writeAll("{\"kind\":\"running\"}");
        } else if (self.signaled) {
            try w.print("{{\"kind\":\"signaled\",\"signal\":{d}}}", .{self.term_signal});
        } else {
            try w.print("{{\"kind\":\"exited\",\"code\":{d}}}", .{self.exit_code});
        }
        try w.print(",\"termiosRestored\":{s},\"initialTermios\":", .{if (restored) "true" else "false"});
        try writeTermiosJson(w, &self.initial_termios);
        try w.writeAll(",\"currentTermios\":");
        try writeTermiosJson(w, &self.current_termios);
        try w.writeByte('}');
    }

    fn setReply(self: *ServeState, ok: bool, with_obs: bool, err_msg: ?[]const u8) void {
        var w: std.Io.Writer.Allocating = .init(gpa);
        defer w.deinit();
        if (ok) {
            w.writer.writeAll("{\"ok\":true,\"value\":") catch {};
            if (with_obs) self.writeObservation(&w.writer) catch {} else w.writer.writeAll("null") catch {};
            w.writer.writeAll("}\n") catch {};
        } else {
            w.writer.writeAll("{\"ok\":false,\"error\":") catch {};
            writeJsonStr(&w.writer, err_msg orelse "error") catch {};
            w.writer.writeAll(",\"observation\":") catch {};
            if (with_obs) self.writeObservation(&w.writer) catch {} else w.writer.writeAll("null") catch {};
            w.writer.writeAll("}\n") catch {};
        }
        self.reply_buf.clearRetainingCapacity();
        self.reply_buf.appendSlice(gpa, w.written()) catch {};
        self.reply_off = 0;
        self.has_reply = true;
    }

    fn checkExpectMatch(self: *ServeState) bool {
        const ch = if (self.expect_stdout) self.stdout_buf.items else self.term_buf.items;
        const cur = if (self.expect_stdout) &self.stdout_cursor else &self.term_cursor;
        if (cur.* > ch.len) return false;
        const pos = mem.find(u8, ch[cur.*..], self.expect_bytes) orelse return false;
        cur.* += pos + self.expect_bytes.len;
        return true;
    }

    fn queueExpectErr(self: *ServeState, reason: []const u8) void {
        var w: std.Io.Writer.Allocating = .init(gpa);
        defer w.deinit();
        const chan = if (self.expect_stdout) "stdout" else "terminal";
        const show = @min(self.expect_bytes.len, 1024);
        w.writer.print("{s} waiting for {s} bytes ", .{ reason, chan }) catch {};
        writeJsonBytes(&w.writer, self.expect_bytes[0..show]) catch {};
        if (self.expect_bytes.len > show) {
            w.writer.print(" (total {d} bytes)", .{self.expect_bytes.len}) catch {};
        }
        self.clearActive();
        self.setReply(false, true, w.written());
    }

    fn terminateAndReap(self: *ServeState) void {
        if (self.child_exited or self.child_pid <= 0) return;
        if (kill(-self.child_pid, @intFromEnum(c.SIG.TERM)) == 0 or curErrno() != sys_esrch) {
            for (0..50) |_| {
                self.reapChild();
                if (self.child_exited) return;
                sleepMs(10);
            }
        }
        self.reapChild();
        if (self.child_exited) return;
        _ = kill(-self.child_pid, @intFromEnum(c.SIG.KILL));
        for (0..100) |_| {
            self.reapChild();
            if (self.child_exited) return;
            sleepMs(10);
        }
    }

    fn pumpSend(self: *ServeState) void {
        if (self.active_req != .send) return;
        if (self.send_off >= self.send_bytes.len) {
            self.clearActive();
            self.setReply(true, true, null);
            return;
        }
        if (self.master_fd < 0) {
            self.clearActive();
            self.setReply(false, true, "send failed: PTY master is closed");
            return;
        }
        while (self.send_off < self.send_bytes.len) {
            const n = write(self.master_fd, self.send_bytes[self.send_off..].ptr, self.send_bytes.len - self.send_off);
            if (n > 0) {
                self.send_off += @intCast(n);
                continue;
            }
            const e = curErrno();
            if (n < 0 and e == sys_eintr) continue;
            if (n < 0 and (e == sys_eagain or e == sys_ewouldblock)) return;
            var msg_buf: [128]u8 = undefined;
            self.clearActive();
            self.setReply(false, true, writeErrBuf(&msg_buf, "send failed writing to PTY: {s}", .{errnoMsg(e)}));
            return;
        }
        self.clearActive();
        self.setReply(true, true, null);
    }

    fn pumpStdin(self: *ServeState) void {
        if (!self.has_input or self.stdin_fd < 0) return;
        while (self.input_off < self.input_bytes.len) {
            const n = write(self.stdin_fd, self.input_bytes[self.input_off..].ptr, self.input_bytes.len - self.input_off);
            if (n > 0) {
                self.input_off += @intCast(n);
                continue;
            }
            const e = curErrno();
            if (n < 0 and e == sys_eintr) continue;
            if (n < 0 and (e == sys_eagain or e == sys_ewouldblock)) return;
            self.captureUnread();
            return;
        }
        _ = close(self.stdin_fd);
        self.stdin_fd = -1;
    }

    fn handleRequest(self: *ServeState) void {
        var err_buf: [256]u8 = undefined;
        var parsed = parseStrictJson(gpa, self.req_line.items, &err_buf) orelse {
            self.setReply(false, false, mem.sliceTo(&err_buf, 0));
            return;
        };
        defer parsed.deinit();
        const obj = switch (parsed.value) {
            .object => |o| o,
            else => {
                self.setReply(false, false, "request must be a JSON object");
                return;
            },
        };
        const op_val = obj.get("operation") orelse {
            self.setReply(false, false, "operation must be a nonempty string");
            return;
        };
        const op = switch (op_val) {
            .string => |s| s,
            else => {
                self.setReply(false, false, "operation must be a nonempty string");
                return;
            },
        };
        if (op.len == 0 or hasNul(op)) {
            self.setReply(false, false, "operation must be a nonempty string");
            return;
        }

        if (mem.eql(u8, op, "observe")) {
            self.setReply(true, true, null);
        } else if (mem.eql(u8, op, "expect")) {
            const ch_val = obj.get("channel") orelse {
                self.setReply(false, true, "expect channel must be 'stdout' or 'terminal'");
                return;
            };
            const ch = if (ch_val == .string) ch_val.string else "";
            const is_stdout = mem.eql(u8, ch, "stdout");
            if (!is_stdout and !mem.eql(u8, ch, "terminal")) {
                self.setReply(false, true, "expect channel must be 'stdout' or 'terminal'");
                return;
            }
            const data = parseJsonByteArray(gpa, obj.get("data"), true, &err_buf) orelse {
                self.setReply(false, true, mem.sliceTo(&err_buf, 0));
                return;
            };
            const req_timeout = parseJsonTimeout(obj.get("timeout"), "timeout", 0.0, false, &err_buf) orelse {
                gpa.free(data);
                self.setReply(false, true, mem.sliceTo(&err_buf, 0));
                return;
            };
            self.active_req = .expect;
            self.expect_stdout = is_stdout;
            self.expect_bytes = data;
            self.req_deadline_ns = @min(nowMonoNs() + secToNsClamped(req_timeout), self.watchdog_ns);
            if (self.checkExpectMatch()) {
                self.clearActive();
                self.setReply(true, true, null);
            } else if (self.io_drained) {
                self.queueExpectErr("expect failed: process exited before matching");
            }
        } else if (mem.eql(u8, op, "send")) {
            if (self.has_input) {
                self.setReply(false, true, "send is rejected when finite pipe input was selected");
                return;
            }
            const data = parseJsonByteArray(gpa, obj.get("data"), false, &err_buf) orelse {
                self.setReply(false, true, mem.sliceTo(&err_buf, 0));
                return;
            };
            if (data.len == 0) {
                gpa.free(data);
                self.setReply(true, true, null);
                return;
            }
            self.active_req = .send;
            self.send_bytes = data;
            self.send_off = 0;
            self.req_deadline_ns = self.watchdog_ns;
            self.pumpSend();
        } else if (mem.eql(u8, op, "resize")) {
            const rows = parseJsonDim(obj.get("rows"), "rows", &err_buf) orelse {
                self.setReply(false, true, mem.sliceTo(&err_buf, 0));
                return;
            };
            const cols = parseJsonDim(obj.get("columns"), "columns", &err_buf) orelse {
                self.setReply(false, true, mem.sliceTo(&err_buf, 0));
                return;
            };
            if (self.master_fd < 0) {
                self.setReply(false, true, "resize failed: PTY master is closed");
                return;
            }
            var ws = mem.zeroes(c.winsize);
            ws.row = rows;
            ws.col = cols;
            if (ioctl(self.master_fd, req_tiocswinsz, &ws) != 0) {
                self.setReply(false, true, writeErrBuf(&err_buf, "resize TIOCSWINSZ: {s}", .{errnoMsg(curErrno())}));
                return;
            }
            if (!self.child_exited and kill(-self.child_pid, @intFromEnum(c.SIG.WINCH)) != 0 and curErrno() != sys_esrch) {
                self.setReply(false, true, writeErrBuf(&err_buf, "resize SIGWINCH: {s}", .{errnoMsg(curErrno())}));
                return;
            }
            self.setReply(true, true, null);
        } else if (mem.eql(u8, op, "signal")) {
            const nv = obj.get("name") orelse {
                self.setReply(false, true, "signal name must be a string");
                return;
            };
            if (nv != .string or hasNul(nv.string)) {
                self.setReply(false, true, "signal name must be a string");
                return;
            }
            const sig = parseSignalName(nv.string) orelse {
                self.setReply(false, true, writeErrBuf(&err_buf, "unsupported signal name: {s}", .{nv.string}));
                return;
            };
            if (!self.child_exited and kill(-self.child_pid, sig) != 0 and curErrno() != sys_esrch) {
                self.setReply(false, true, writeErrBuf(&err_buf, "kill: {s}", .{errnoMsg(curErrno())}));
                return;
            }
            self.reapChild();
            self.setReply(true, true, null);
        } else if (mem.eql(u8, op, "wait")) {
            var dl = self.watchdog_ns;
            if (obj.get("timeout")) |tv| {
                if (tv != .null) {
                    const req_timeout = parseJsonTimeout(tv, "timeout", 0.0, false, &err_buf) orelse {
                        self.setReply(false, true, mem.sliceTo(&err_buf, 0));
                        return;
                    };
                    dl = @min(dl, nowMonoNs() + secToNsClamped(req_timeout));
                }
            }
            if (self.io_drained) {
                self.setReply(true, true, null);
            } else {
                self.active_req = .wait;
                self.req_deadline_ns = dl;
            }
        } else if (mem.eql(u8, op, "close")) {
            self.terminateAndReap();
            self.closing_after_reply = true;
            self.setReply(true, false, null);
        } else {
            self.setReply(false, true, writeErrBuf(&err_buf, "unknown operation: {s}", .{op}));
        }
    }
};

fn parseSignalName(name: []const u8) ?c_int {
    if (mem.eql(u8, name, "SIGINT")) return @intFromEnum(c.SIG.INT);
    if (mem.eql(u8, name, "SIGTERM")) return @intFromEnum(c.SIG.TERM);
    if (mem.eql(u8, name, "SIGHUP")) return @intFromEnum(c.SIG.HUP);
    if (mem.eql(u8, name, "SIGQUIT")) return @intFromEnum(c.SIG.QUIT);
    if (mem.eql(u8, name, "SIGKILL")) return @intFromEnum(c.SIG.KILL);
    if (mem.eql(u8, name, "SIGUSR1")) return @intFromEnum(c.SIG.USR1);
    if (mem.eql(u8, name, "SIGUSR2")) return @intFromEnum(c.SIG.USR2);
    return null;
}

fn drainFd(fd_ptr: *c.fd_t, dst: *std.ArrayList(u8)) void {
    if (fd_ptr.* < 0) return;
    var chunk: [16384]u8 = undefined;
    while (true) {
        const n = read(fd_ptr.*, &chunk, chunk.len);
        if (n > 0) {
            dst.appendSlice(gpa, chunk[0..@intCast(n)]) catch {};
            continue;
        }
        if (n == 0) {
            _ = close(fd_ptr.*);
            fd_ptr.* = -1;
            return;
        }
        const e = curErrno();
        if (e == sys_eintr) continue;
        if (e == sys_eagain or e == sys_ewouldblock) return;
        _ = close(fd_ptr.*);
        fd_ptr.* = -1;
        return;
    }
}

fn failReadyPipe(ready_fd: c.fd_t, msg: []const u8) void {
    var w: std.Io.Writer.Allocating = .init(gpa);
    defer w.deinit();
    if (writeErrEnvelope(&w.writer, msg, true)) |_| {
        _ = writeAllFd(ready_fd, w.written());
    } else |_| {}
    _ = close(ready_fd);
}

fn openPtySlave(master_fd: c.fd_t, out: *[128]u8) ?[:0]const u8 {
    if (is_linux) {
        var unlock: c_int = 0;
        if (ioctl(master_fd, linux_tiocsptlck, &unlock) != 0) return null;
        var ptn: c_uint = 0;
        if (ioctl(master_fd, linux_tiocgptn, &ptn) != 0) return null;
        return std.fmt.bufPrintSentinel(out, "/dev/pts/{d}", .{ptn}, 0) catch null;
    } else {
        if (grantpt(master_fd) != 0 or unlockpt(master_fd) != 0) return null;
        const name = ptsname(master_fd) orelse return null;
        const span = mem.span(name);
        if (span.len + 1 > out.len) return null;
        @memcpy(out[0..span.len], span);
        out[span.len] = 0;
        return out[0..span.len :0];
    }
}

fn fillSockaddrUn(addr: *c.sockaddr.un, path: []const u8) bool {
    if (path.len >= addr.path.len) return false;
    addr.* = mem.zeroes(c.sockaddr.un);
    if (@hasField(c.sockaddr.un, "len")) addr.len = @sizeOf(c.sockaddr.un);
    addr.family = c.AF.UNIX;
    @memcpy(addr.path[0..path.len], path);
    return true;
}

pub export fn tky_guest_pty_serve(req_ptr: ?[*:0]const u8) callconv(.c) [*:0]const u8 {
    const ready_fd: c.fd_t = 3;
    _ = c.setsid();
    resetSigpipe(true);

    const raw_z = req_ptr orelse {
        failReadyPipe(ready_fd, "missing serve request JSON");
        return tlsReturnErr("missing serve request JSON");
    };
    var err_buf: [256]u8 = undefined;
    var req = parseStartReq(gpa, mem.span(raw_z), true, &err_buf) orelse {
        const msg = mem.sliceTo(&err_buf, 0);
        failReadyPipe(ready_fd, msg);
        return tlsReturnErr(msg);
    };
    defer req.deinit(gpa);
    const dir_z = req.dir.?;
    if (!validateOwnedPrivateDir(dir_z, &err_buf)) {
        const msg = mem.sliceTo(&err_buf, 0);
        failReadyPipe(ready_fd, msg);
        return tlsReturnErr(msg);
    }
    defer cleanupPrivateDir(dir_z);

    var sock_buf: [path_max]u8 = undefined;
    const sock_path = std.fmt.bufPrintSentinel(&sock_buf, "{s}/socket", .{dir_z}, 0) catch {
        failReadyPipe(ready_fd, "socket path exceeds sun_path limit");
        return tlsReturnErr("socket path exceeds sun_path limit");
    };
    var addr: c.sockaddr.un = undefined;
    if (!fillSockaddrUn(&addr, sock_path)) {
        failReadyPipe(ready_fd, "socket path exceeds sun_path limit");
        return tlsReturnErr("socket path exceeds sun_path limit");
    }

    var resolve_err: c_int = 0;
    const resolved_exe = resolveExecutable(gpa, req.argv[0], &resolve_err) orelse {
        const msg = writeErrBuf(&err_buf, "resolve executable {s}: {s}", .{ req.argv[0], errnoMsg(resolve_err) });
        failReadyPipe(ready_fd, msg);
        return tlsReturnErr(msg);
    };
    defer gpa.free(resolved_exe);

    const master_fd = open("/dev/ptmx", makeO(.rdwr, true, false, true));
    if (master_fd < 0) {
        const msg = writeErrBuf(&err_buf, "open /dev/ptmx: {s}", .{errnoMsg(curErrno())});
        failReadyPipe(ready_fd, msg);
        return tlsReturnErr(msg);
    }
    var slave_name_buf: [128]u8 = undefined;
    const slave_name = openPtySlave(master_fd, &slave_name_buf) orelse {
        _ = close(master_fd);
        const msg = writeErrBuf(&err_buf, "open slave PTY name: {s}", .{errnoMsg(curErrno())});
        failReadyPipe(ready_fd, msg);
        return tlsReturnErr(msg);
    };
    const slave_fd = open(slave_name.ptr, makeO(.rdwr, true, false, true));
    if (slave_fd < 0) {
        _ = close(master_fd);
        const msg = writeErrBuf(&err_buf, "open slave PTY {s}: {s}", .{ slave_name, errnoMsg(curErrno()) });
        failReadyPipe(ready_fd, msg);
        return tlsReturnErr(msg);
    }
    var ws = mem.zeroes(c.winsize);
    ws.row = req.rows;
    ws.col = req.cols;
    if (ioctl(slave_fd, req_tiocswinsz, &ws) != 0) {
        _ = close(slave_fd);
        _ = close(master_fd);
        const msg = writeErrBuf(&err_buf, "TIOCSWINSZ: {s}", .{errnoMsg(curErrno())});
        failReadyPipe(ready_fd, msg);
        return tlsReturnErr(msg);
    }

    var st: ServeState = .{ .master_fd = master_fd, .has_input = req.has_input, .input_bytes = req.input };
    defer st.deinit();
    if (!captureTermios(slave_fd, &st.initial_termios)) {
        _ = close(slave_fd);
        const msg = writeErrBuf(&err_buf, "capture initial termios: {s}", .{errnoMsg(curErrno())});
        failReadyPipe(ready_fd, msg);
        return tlsReturnErr(msg);
    }
    st.current_termios = st.initial_termios;

    var stdout_pipe = [2]c.fd_t{ -1, -1 };
    var stdin_pipe = [2]c.fd_t{ -1, -1 };
    var exec_err_pipe = [2]c.fd_t{ -1, -1 };
    if (!makePipeCloexec(&stdout_pipe) or (st.has_input and !makePipeCloexec(&stdin_pipe)) or !makePipeCloexec(&exec_err_pipe)) {
        inline for (.{ stdout_pipe, stdin_pipe, exec_err_pipe }) |p| {
            if (p[0] >= 0) {
                _ = close(p[0]);
                _ = close(p[1]);
            }
        }
        _ = close(slave_fd);
        const msg = writeErrBuf(&err_buf, "pipe: {s}", .{errnoMsg(curErrno())});
        failReadyPipe(ready_fd, msg);
        return tlsReturnErr(msg);
    }

    st.watchdog_ns = nowMonoNs() + secToNsClamped(req.timeout_sec);
    const child_pid = fork();
    if (child_pid < 0) {
        inline for (.{ stdout_pipe, stdin_pipe, exec_err_pipe }) |p| {
            if (p[0] >= 0) {
                _ = close(p[0]);
                _ = close(p[1]);
            }
        }
        _ = close(slave_fd);
        const msg = writeErrBuf(&err_buf, "fork: {s}", .{errnoMsg(curErrno())});
        failReadyPipe(ready_fd, msg);
        return tlsReturnErr(msg);
    }

    if (child_pid == 0) {
        // Async-signal-safe path only.
        resetSigpipe(false);
        _ = close(master_fd);
        _ = close(ready_fd);
        _ = close(stdout_pipe[0]);
        if (stdin_pipe[1] >= 0) _ = close(stdin_pipe[1]);
        _ = close(exec_err_pipe[0]);

        const reportErrAndExit = struct {
            fn go(fd: c.fd_t, err_val: c_int) noreturn {
                const ce: c_int = if (err_val != 0) err_val else sys_eio;
                _ = write(fd, @ptrCast(&ce), @sizeOf(c_int));
                c._exit(127);
            }
        }.go;

        if (c.setsid() < 0 or ioctl(slave_fd, req_tiocsctty, @as(c_int, 0)) != 0) {
            reportErrAndExit(exec_err_pipe[1], curErrno());
        }
        _ = tcsetpgrp(slave_fd, c.getpid());
        const in_fd = if (st.has_input) stdin_pipe[0] else slave_fd;
        if (dup2(in_fd, 0) < 0 or dup2(stdout_pipe[1], 1) < 0 or dup2(slave_fd, 2) < 0) {
            reportErrAndExit(exec_err_pipe[1], curErrno());
        }
        if (slave_fd > 2) _ = close(slave_fd);
        if (stdout_pipe[1] > 2) _ = close(stdout_pipe[1]);
        if (stdin_pipe[0] > 2) _ = close(stdin_pipe[0]);
        _ = execve(resolved_exe.ptr, req.argv_ptrs, @ptrCast(c.environ));
        const ce = curErrno();
        reportErrAndExit(exec_err_pipe[1], if (ce != 0) ce else sys_enoexec);
    }

    _ = close(slave_fd);
    _ = close(stdout_pipe[1]);
    if (stdin_pipe[0] >= 0) _ = close(stdin_pipe[0]);
    _ = close(exec_err_pipe[1]);

    var exec_err: c_int = 0;
    var got: usize = 0;
    while (got < @sizeOf(c_int)) {
        const ptr: [*]u8 = @ptrCast(&exec_err);
        const n = read(exec_err_pipe[0], ptr + got, @sizeOf(c_int) - got);
        if (n < 0) {
            if (curErrno() == sys_eintr) continue;
            break;
        }
        if (n == 0) break;
        got += @intCast(n);
    }
    _ = close(exec_err_pipe[0]);
    if (got == @sizeOf(c_int) and exec_err != 0) {
        var wst: c_int = 0;
        while (waitpid(child_pid, &wst, 0) < 0 and curErrno() == sys_eintr) {}
        _ = close(stdout_pipe[0]);
        if (stdin_pipe[1] >= 0) _ = close(stdin_pipe[1]);
        const msg = writeErrBuf(&err_buf, "exec {s}: {s}", .{ req.argv[0], errnoMsg(exec_err) });
        failReadyPipe(ready_fd, msg);
        return tlsReturnErr(msg);
    }

    st.child_pid = child_pid;
    st.stdout_fd = stdout_pipe[0];
    st.stdin_fd = stdin_pipe[1];
    _ = setNonblock(st.master_fd);
    _ = setNonblock(st.stdout_fd);
    if (st.stdin_fd >= 0) {
        if (st.input_bytes.len == 0) {
            _ = close(st.stdin_fd);
            st.stdin_fd = -1;
        } else {
            _ = setNonblock(st.stdin_fd);
        }
    }

    st.listen_fd = makeUnixStreamCloexec();
    if (st.listen_fd < 0) {
        st.terminateAndReap();
        const msg = writeErrBuf(&err_buf, "socket: {s}", .{errnoMsg(curErrno())});
        failReadyPipe(ready_fd, msg);
        return tlsReturnErr(msg);
    }
    _ = unlink(sock_path.ptr);
    if (bind(st.listen_fd, &addr, @sizeOf(c.sockaddr.un)) != 0 or
        chmod(sock_path.ptr, 0o600) != 0 or
        listen(st.listen_fd, 16) != 0 or
        !setNonblock(st.listen_fd))
    {
        st.terminateAndReap();
        const msg = writeErrBuf(&err_buf, "bind/listen socket: {s}", .{errnoMsg(curErrno())});
        failReadyPipe(ready_fd, msg);
        return tlsReturnErr(msg);
    }

    {
        var ready_w: std.Io.Writer.Allocating = .init(gpa);
        defer ready_w.deinit();
        ready_w.writer.writeAll("{\"ok\":true,\"value\":{\"path\":") catch {};
        writeJsonStr(&ready_w.writer, sock_path) catch {};
        ready_w.writer.writeAll("}}\n") catch {};
        _ = writeAllFd(ready_fd, ready_w.written());
        _ = close(ready_fd);
    }

    while (true) {
        st.reapChild();
        const now = nowMonoNs();
        if (!st.child_exited and !st.watchdog_fired and now >= st.watchdog_ns) {
            st.watchdog_fired = true;
            _ = kill(-st.child_pid, @intFromEnum(c.SIG.KILL));
        }
        if (st.child_exited and !st.io_drained) {
            if ((st.stdout_fd < 0 and st.master_fd < 0) or (st.drain_timer_set and now >= st.drain_deadline_ns)) {
                st.refreshTermios();
                st.io_drained = true;
            }
        }
        switch (st.active_req) {
            .expect => {
                if (st.checkExpectMatch()) {
                    st.clearActive();
                    st.setReply(true, true, null);
                } else if (st.io_drained) {
                    st.queueExpectErr("expect failed: process exited before matching");
                } else if (now >= st.req_deadline_ns) {
                    st.queueExpectErr("expect timed out");
                }
            },
            .wait => {
                if (st.io_drained) {
                    st.clearActive();
                    st.setReply(true, true, null);
                } else if (now >= st.req_deadline_ns) {
                    st.clearActive();
                    st.setReply(false, true, "wait timed out");
                }
            },
            .send => {
                if (st.master_fd < 0) {
                    st.clearActive();
                    st.setReply(false, true, "send failed: PTY master is closed");
                } else if (now >= st.req_deadline_ns) {
                    st.clearActive();
                    st.setReply(false, true, "send timed out");
                }
            },
            .none => {},
        }

        if (st.has_reply and st.client_fd >= 0) {
            while (st.reply_off < st.reply_buf.items.len) {
                const n = write(st.client_fd, st.reply_buf.items[st.reply_off..].ptr, st.reply_buf.items.len - st.reply_off);
                if (n > 0) {
                    st.reply_off += @intCast(n);
                    continue;
                }
                const e = curErrno();
                if (n < 0 and e == sys_eintr) continue;
                if (n < 0 and (e == sys_eagain or e == sys_ewouldblock)) break;
                st.reply_off = st.reply_buf.items.len;
                break;
            }
            if (st.reply_off >= st.reply_buf.items.len) {
                _ = close(st.client_fd);
                st.client_fd = -1;
                st.has_reply = false;
                st.reply_off = 0;
                st.reply_buf.clearRetainingCapacity();
                st.req_line.clearRetainingCapacity();
                if (st.closing_after_reply) break;
            }
        } else if (st.has_reply and st.closing_after_reply) {
            break;
        }

        var pfds: [5]c.pollfd = undefined;
        var tags: [5]u8 = undefined;
        var nfds: usize = 0;
        if (!st.closing_after_reply and st.listen_fd >= 0 and st.client_fd < 0) {
            pfds[nfds] = .{ .fd = st.listen_fd, .events = c.POLL.IN, .revents = 0 };
            tags[nfds] = 0;
            nfds += 1;
        }
        if (st.stdout_fd >= 0 and !st.io_drained) {
            pfds[nfds] = .{ .fd = st.stdout_fd, .events = c.POLL.IN, .revents = 0 };
            tags[nfds] = 1;
            nfds += 1;
        }
        if (st.master_fd >= 0 and (!st.io_drained or st.active_req == .send)) {
            const ev: i16 = (if (!st.io_drained) @as(i16, c.POLL.IN) else 0) | (if (st.active_req == .send) @as(i16, c.POLL.OUT) else 0);
            pfds[nfds] = .{ .fd = st.master_fd, .events = ev, .revents = 0 };
            tags[nfds] = 2;
            nfds += 1;
        }
        if (st.stdin_fd >= 0 and st.has_input and st.input_off < st.input_bytes.len) {
            pfds[nfds] = .{ .fd = st.stdin_fd, .events = c.POLL.OUT, .revents = 0 };
            tags[nfds] = 3;
            nfds += 1;
        }
        if (st.client_fd >= 0 and (st.has_reply or st.active_req == .none)) {
            pfds[nfds] = .{ .fd = st.client_fd, .events = if (st.has_reply) c.POLL.OUT else c.POLL.IN, .revents = 0 };
            tags[nfds] = 4;
            nfds += 1;
        }

        var next_ns: i64 = math.maxInt(i64);
        if (!st.child_exited and !st.watchdog_fired) next_ns = @min(next_ns, st.watchdog_ns);
        if (!st.child_exited and st.watchdog_fired) next_ns = @min(next_ns, now + 10_000_000);
        if (st.child_exited and !st.io_drained and st.drain_timer_set) next_ns = @min(next_ns, st.drain_deadline_ns);
        if (st.active_req != .none) next_ns = @min(next_ns, st.req_deadline_ns);
        if (!st.child_exited) next_ns = @min(next_ns, now + 20_000_000);

        const timeout_ms: c_int = if (next_ns == math.maxInt(i64))
            -1
        else if (next_ns <= now)
            0
        else
            @intCast(@min(@divTrunc(next_ns - now + 999_999, 1_000_000), 5000));

        const prc = poll(&pfds, @intCast(nfds), timeout_ms);
        if (prc < 0) {
            if (curErrno() == sys_eintr) continue;
            break;
        }
        for (0..nfds) |i| {
            const re = pfds[i].revents;
            if (re == 0) continue;
            switch (tags[i]) {
                0 => if ((re & c.POLL.IN) != 0) {
                    const cfd = accept(st.listen_fd, null, null);
                    if (cfd >= 0) {
                        _ = setCloexec(cfd);
                        _ = setNonblock(cfd);
                        st.client_fd = cfd;
                        st.req_line.clearRetainingCapacity();
                    }
                },
                1 => if ((re & (c.POLL.IN | c.POLL.HUP | c.POLL.ERR)) != 0) drainFd(&st.stdout_fd, &st.stdout_buf),
                2 => {
                    if ((re & (c.POLL.IN | c.POLL.HUP | c.POLL.ERR)) != 0) drainFd(&st.master_fd, &st.term_buf);
                    if ((re & c.POLL.OUT) != 0 and st.active_req == .send) st.pumpSend();
                },
                3 => if ((re & (c.POLL.OUT | c.POLL.HUP | c.POLL.ERR)) != 0) st.pumpStdin(),
                4 => if (!st.has_reply and st.active_req == .none and (re & (c.POLL.IN | c.POLL.HUP | c.POLL.ERR)) != 0) {
                    var chunk: [8192]u8 = undefined;
                    while (true) {
                        const n = read(st.client_fd, &chunk, chunk.len);
                        if (n > 0) {
                            const got_n: usize = @intCast(n);
                            const nl = mem.findScalar(u8, chunk[0..got_n], '\n');
                            const take = nl orelse got_n;
                            if (st.req_line.items.len + take > GUEST_MAX_LINE_BYTES) {
                                st.setReply(false, false, "request line too large");
                                break;
                            }
                            st.req_line.appendSlice(gpa, chunk[0..take]) catch {};
                            if (nl != null) {
                                st.handleRequest();
                                break;
                            }
                            continue;
                        }
                        if (n == 0) {
                            _ = close(st.client_fd);
                            st.client_fd = -1;
                            st.req_line.clearRetainingCapacity();
                            break;
                        }
                        const e = curErrno();
                        if (e == sys_eintr) continue;
                        if (e == sys_eagain or e == sys_ewouldblock) break;
                        _ = close(st.client_fd);
                        st.client_fd = -1;
                        st.req_line.clearRetainingCapacity();
                        break;
                    }
                },
                else => {},
            }
        }
    }
    return ok_null_json;
}

// ============================================================================
// 10. Exported: PTY Request Client & Exit Helper
// ============================================================================

pub export fn tky_guest_pty_request(req_ptr: ?[*:0]const u8) callconv(.c) [*:0]const u8 {
    resetSigpipe(true);
    const raw_z = req_ptr orelse return tlsReturnErr("missing request JSON");
    var err_buf: [256]u8 = undefined;
    var parsed = parseStrictJson(gpa, mem.span(raw_z), &err_buf) orelse return tlsReturnErr(mem.sliceTo(&err_buf, 0));
    defer parsed.deinit();
    const obj = switch (parsed.value) {
        .object => |o| o,
        else => return tlsReturnErr("request must be a JSON object"),
    };
    const pv = obj.get("path") orelse return tlsReturnErr("request path must be a nonempty NUL-free string");
    const opv = obj.get("operation") orelse return tlsReturnErr("request operation must be a nonempty string");
    const path = if (pv == .string) pv.string else "";
    const op = if (opv == .string) opv.string else "";
    if (path.len == 0 or hasNul(path)) return tlsReturnErr("request path must be a nonempty NUL-free string");
    if (op.len == 0 or hasNul(op)) return tlsReturnErr("request operation must be a nonempty string");
    const is_close = mem.eql(u8, op, "close");

    var addr: c.sockaddr.un = undefined;
    if (!fillSockaddrUn(&addr, path)) return tlsReturnErr("socket path exceeds sun_path limit");

    var wire: std.Io.Writer.Allocating = .init(gpa);
    defer wire.deinit();
    json.Stringify.value(parsed.value, .{}, &wire.writer) catch return tlsReturnErr("out of memory serializing request");
    wire.writer.writeByte('\n') catch return tlsReturnErr("out of memory serializing request");

    const fd = makeUnixStreamCloexec();
    if (fd < 0) return tlsReturnErr(writeErrBuf(&err_buf, "socket: {s}", .{errnoMsg(curErrno())}));
    defer _ = close(fd);
    if (connect(fd, &addr, @sizeOf(c.sockaddr.un)) != 0) {
        const e = curErrno();
        if (is_close and (e == sys_enoent or e == sys_econnrefused)) return ok_null_json;
        return tlsReturnErr(writeErrBuf(&err_buf, "connect {s}: {s}", .{ path, errnoMsg(e) }));
    }
    if (!writeAllFd(fd, wire.written())) {
        return tlsReturnErr(writeErrBuf(&err_buf, "write request: {s}", .{errnoMsg(curErrno())}));
    }
    _ = shutdown(fd, c.SHUT.WR);

    var reply: std.ArrayList(u8) = .empty;
    defer reply.deinit(gpa);
    var chunk: [16384]u8 = undefined;
    while (true) {
        const n = read(fd, &chunk, chunk.len);
        if (n < 0) {
            if (curErrno() == sys_eintr) continue;
            return tlsReturnErr(writeErrBuf(&err_buf, "read reply: {s}", .{errnoMsg(curErrno())}));
        }
        if (n == 0) break;
        const got_n: usize = @intCast(n);
        const nl = mem.findScalar(u8, chunk[0..got_n], '\n');
        const take = nl orelse got_n;
        if (reply.items.len + take > GUEST_MAX_LINE_BYTES) return tlsReturnErr("reply line exceeds maximum size");
        reply.appendSlice(gpa, chunk[0..take]) catch return tlsReturnErr("out of memory reading reply");
        if (nl != null) break;
    }
    const trimmed = mem.trimEnd(u8, reply.items, "\r\n");
    if (trimmed.len == 0) return tlsReturnErr("empty reply from session server");
    var check = parseStrictJson(gpa, trimmed, &err_buf) orelse return tlsReturnErr("malformed reply from session server");
    defer check.deinit();
    if (check.value != .object) return tlsReturnErr("malformed reply from session server");
    return tlsReturnSlice(trimmed);
}

pub export fn tky_guest_exit(code: i64) callconv(.c) void {
    _ = fflush(null);
    c.exit(@truncate(code));
}

// ============================================================================
// 11. Unit Tests
// ============================================================================

test "JSON strictness, depth cap 32, duplicate keys, and start request validation" {
    const a = std.testing.allocator;
    var err_buf: [256]u8 = undefined;

    var ok32: [65]u8 = undefined;
    @memset(ok32[0..32], '[');
    ok32[32] = '1';
    @memset(ok32[33..65], ']');
    try validateJsonDepth(a, &ok32, GUEST_MAX_JSON_DEPTH);
    var bad33: [67]u8 = undefined;
    @memset(bad33[0..33], '[');
    bad33[33] = '1';
    @memset(bad33[34..67], ']');
    try std.testing.expectError(error.JsonTooDeep, validateJsonDepth(a, &bad33, GUEST_MAX_JSON_DEPTH));

    try std.testing.expect(parseStrictJson(a, "{\"a\":1,\"a\":2}", &err_buf) == null);
    try std.testing.expect(parseStrictJson(a, "{\"a\":1} trailing", &err_buf) == null);
    try std.testing.expect(parseStrictJson(a, "\"\\uD800\"", &err_buf) == null);

    var req = parseStartReq(a, "{\"argv\":[\"echo\",\"hi\"],\"rows\":24,\"columns\":80,\"input\":[0,255],\"timeout\":1.5}", false, &err_buf).?;
    defer req.deinit(a);
    try std.testing.expectEqual(@as(u16, 24), req.rows);
    try std.testing.expectEqual(@as(u16, 80), req.cols);
    try std.testing.expect(req.has_input);
    try std.testing.expectEqualSlices(u8, &.{ 0, 255 }, req.input);

    // Float rejected for integer dims and bytes; unknown field rejected; timeout > 60 rejected.
    try std.testing.expect(parseStartReq(a, "{\"argv\":[\"echo\"],\"rows\":24.0,\"columns\":80,\"timeout\":1}", false, &err_buf) == null);
    try std.testing.expect(parseStartReq(a, "{\"argv\":[\"echo\"],\"rows\":24,\"columns\":80,\"timeout\":1,\"extra\":true}", false, &err_buf) == null);
    try std.testing.expect(parseStartReq(a, "{\"argv\":[\"echo\"],\"rows\":24,\"columns\":80,\"timeout\":61}", false, &err_buf) == null);
    try std.testing.expect(parseStartReq(a, "{\"argv\":[\"echo\"],\"rows\":24,\"columns\":80,\"input\":[256],\"timeout\":1}", false, &err_buf) == null);
    try std.testing.expect(parseStartReq(a, "{\"argv\":[\"echo\"],\"rows\":24,\"columns\":80,\"timeout\":1}", true, &err_buf) == null);
}

test "private directory validation, termios equality, self exe, lstat, and request client" {
    try std.testing.expect(validatePrivateDirPath("/tmp/sandbox-pty-abc123"));
    try std.testing.expect(!validatePrivateDirPath("/tmp/sandbox-pty-"));
    try std.testing.expect(!validatePrivateDirPath("/tmp/sandbox-pty-a/b"));
    try std.testing.expect(!validatePrivateDirPath("/var/tmp/sandbox-pty-abc"));

    var t1: GuestTermios = .{ .iflag = 1, .oflag = 2, .cflag = 3, .lflag = 4, .ispeed = 9600, .ospeed = 9600 };
    var t2 = t1;
    try std.testing.expect(termiosEq(&t1, &t2));
    t2.cc[0] = 7;
    try std.testing.expect(!termiosEq(&t1, &t2));

    var w: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer w.deinit();
    try writeTermiosJson(&w.writer, &t1);
    try std.testing.expect(mem.startsWith(u8, w.written(), "[1,2,3,4,9600,9600,[0,"));

    try std.testing.expect(mem.span(tky_guest_self_exe()).len > 0);
    try std.testing.expect(mem.startsWith(u8, mem.span(tky_guest_lstat_entry("")), "ERR:"));
    try std.testing.expect(mem.startsWith(u8, mem.span(tky_guest_lstat_entry("/")), "OK:"));
    try std.testing.expect(mem.containsAtLeast(u8, mem.span(tky_guest_lstat_entry("/")), 1, "\"kind\":\"directory\""));
    if (is_darwin) {
        try std.testing.expect(mem.containsAtLeast(u8, mem.span(tky_guest_lstat_entry("/tmp")), 1, "\"kind\":\"symlink\""));
    }
    try std.testing.expect(mem.containsAtLeast(u8, mem.span(tky_guest_lstat_entry("/nonexistent-tky-guest-zig-test")), 1, "\"kind\":\"missing\""));

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.txt", .data = "hi" });
    const file_path = try tmp.dir.realPathFileAlloc(std.testing.io, "a.txt", std.testing.allocator);
    defer std.testing.allocator.free(file_path);
    const snap = mem.span(tky_guest_lstat_entry(file_path.ptr));
    try std.testing.expect(mem.containsAtLeast(u8, snap, 1, "\"kind\":\"file\""));
    try std.testing.expect(mem.containsAtLeast(u8, snap, 1, "\"data\":[104,105]"));

    try std.testing.expectEqualStrings("{\"ok\":true,\"value\":null}", mem.span(tky_guest_pty_request("{\"path\":\"/tmp/no-such-tky-sock\",\"operation\":\"close\"}")));
    try std.testing.expect(mem.startsWith(u8, mem.span(tky_guest_pty_request("{\"path\":\"/tmp/no-such-tky-sock\",\"operation\":\"observe\"}")), "{\"ok\":false,"));
    try std.testing.expect(mem.startsWith(u8, mem.span(tky_guest_pty_request("{bad")), "{\"ok\":false,"));
}
