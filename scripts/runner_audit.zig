// macOS only. Observe native runner calls separately from compiler subprocesses.
const std = @import("std");
const builtin = @import("builtin");

const O_WRONLY: c_int = 0x0001;
const O_APPEND: c_int = 0x0008;
const O_CREAT: c_int = 0x0200;
const O_CLOEXEC: c_int = 0x1000000;

extern "c" fn getprogname() ?[*:0]const u8;
extern "c" fn getenv(name: [*:0]const u8) ?[*:0]const u8;
extern "c" fn open(path: [*:0]const u8, oflag: c_int, ...) c_int;
extern "c" fn write(fd: c_int, buf: [*]const u8, nbyte: usize) isize;
extern "c" fn getpid() c_int;
extern "c" fn _exit(status: c_int) noreturn;

extern "c" fn posix_spawnp(
    pid: ?*c_int,
    file: ?[*:0]const u8,
    file_actions: ?*const anyopaque,
    attrp: ?*const anyopaque,
    argv: ?*const ?[*:0]u8,
    envp: ?*const ?[*:0]u8,
) c_int;
extern "c" fn posix_spawn(
    pid: ?*c_int,
    file: ?[*:0]const u8,
    file_actions: ?*const anyopaque,
    attrp: ?*const anyopaque,
    argv: ?*const ?[*:0]u8,
    envp: ?*const ?[*:0]u8,
) c_int;
extern "c" fn execve(file: ?[*:0]const u8, argv: ?*const ?[*:0]u8, envp: ?*const ?[*:0]u8) c_int;
extern "c" fn system(cmd: ?[*:0]const u8) c_int;
extern "c" fn socket(domain: c_int, sock_type: c_int, protocol: c_int) c_int;
extern "c" fn connect(fd: c_int, address: ?*const anyopaque, address_len: u32) c_int;
extern "c" fn getaddrinfo(
    node: ?[*:0]const u8,
    service: ?[*:0]const u8,
    hints: ?*const anyopaque,
    res: ?*?*anyopaque,
) c_int;

var g_audit_fd: c_int = -1;

pub fn isRunnerProcessName(name: ?[]const u8) bool {
    const n = name orelse return false;
    return std.mem.startsWith(u8, n, "tky_test_runner");
}

pub fn formatAuditLine(buf: []u8, pid: c_int, event: []const u8) ?[]const u8 {
    return std.fmt.bufPrint(buf, "{d} {s}\n", .{ pid, event }) catch null;
}

fn record(event: []const u8) void {
    const fd = g_audit_fd;
    if (fd < 0) return;
    const saved = std.c._errno().*;
    var buf: [128]u8 = undefined;
    const line = formatAuditLine(&buf, getpid(), event) orelse _exit(125);
    const written = write(fd, line.ptr, line.len);
    if (written != @as(isize, @intCast(line.len))) _exit(125);
    std.c._errno().* = saved;
}

fn auditStart() callconv(.c) void {
    const name_c = getprogname() orelse return;
    if (!isRunnerProcessName(std.mem.span(name_c))) return;
    const path = getenv("TKY_RUNNER_AUDIT") orelse _exit(125);
    const fd = open(path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, @as(c_uint, 0o600));
    if (fd < 0) _exit(125);
    g_audit_fd = fd;
    record("start");
}

const InterposeEntry = extern struct {
    hook: *const anyopaque,
    original: *const anyopaque,
};

fn auditPosixSpawnp(
    pid: ?*c_int,
    file: ?[*:0]const u8,
    file_actions: ?*const anyopaque,
    attrp: ?*const anyopaque,
    argv: ?*const ?[*:0]u8,
    envp: ?*const ?[*:0]u8,
) callconv(.c) c_int {
    record("posix_spawnp");
    return posix_spawnp(pid, file, file_actions, attrp, argv, envp);
}

fn auditPosixSpawn(
    pid: ?*c_int,
    file: ?[*:0]const u8,
    file_actions: ?*const anyopaque,
    attrp: ?*const anyopaque,
    argv: ?*const ?[*:0]u8,
    envp: ?*const ?[*:0]u8,
) callconv(.c) c_int {
    record("posix_spawn");
    return posix_spawn(pid, file, file_actions, attrp, argv, envp);
}

fn auditExecve(file: ?[*:0]const u8, argv: ?*const ?[*:0]u8, envp: ?*const ?[*:0]u8) callconv(.c) c_int {
    record("execve");
    return execve(file, argv, envp);
}

fn auditSystem(cmd: ?[*:0]const u8) callconv(.c) c_int {
    record("system");
    return system(cmd);
}

fn auditSocket(domain: c_int, sock_type: c_int, protocol: c_int) callconv(.c) c_int {
    record("socket");
    return socket(domain, sock_type, protocol);
}

fn auditConnect(fd: c_int, address: ?*const anyopaque, address_len: u32) callconv(.c) c_int {
    record("connect");
    return connect(fd, address, address_len);
}

fn auditGetaddrinfo(
    node: ?[*:0]const u8,
    service: ?[*:0]const u8,
    hints: ?*const anyopaque,
    res: ?*?*anyopaque,
) callconv(.c) c_int {
    record("getaddrinfo");
    return getaddrinfo(node, service, hints, res);
}

comptime {
    if (builtin.os.tag == .macos and !builtin.is_test) {
        const init_fn: *const fn () callconv(.c) void = &auditStart;
        @export(&init_fn, .{ .name = "tky_runner_audit_init_ptr", .section = "__DATA,__mod_init_func" });
        const entries = [_]InterposeEntry{
            .{ .hook = &auditPosixSpawnp, .original = &posix_spawnp },
            .{ .hook = &auditPosixSpawn, .original = &posix_spawn },
            .{ .hook = &auditExecve, .original = &execve },
            .{ .hook = &auditSystem, .original = &system },
            .{ .hook = &auditSocket, .original = &socket },
            .{ .hook = &auditConnect, .original = &connect },
            .{ .hook = &auditGetaddrinfo, .original = &getaddrinfo },
        };
        @export(&entries, .{ .name = "tky_runner_audit_interpose", .section = "__DATA,__interpose" });
    }
}

test "runner_audit pure helpers" {
    try std.testing.expect(isRunnerProcessName("tky_test_runner"));
    try std.testing.expect(isRunnerProcessName("tky_test_runner_1234"));
    try std.testing.expect(!isRunnerProcessName("tky"));
    try std.testing.expect(!isRunnerProcessName(null));

    var buf: [128]u8 = undefined;
    const line = formatAuditLine(&buf, 42, "start") orelse return error.FormatFailed;
    try std.testing.expectEqualStrings("42 start\n", line);

    var tiny: [4]u8 = undefined;
    try std.testing.expect(formatAuditLine(&tiny, 42, "posix_spawnp") == null);
}
