//! Native CLI socket boundary for `tky doc --serve`.
//! The compiler owns HTTP request parsing and static response generation.
const std = @import("std");
const c = std.c;
const mem = std.mem;

fn tkyBridgeAbortPanic(msg: []const u8, _: ?usize) noreturn {
    @branchHint(.cold);
    const prefix = "tky bridge panic: ";
    _ = std.c.write(2, prefix.ptr, prefix.len);
    _ = std.c.write(2, msg.ptr, msg.len);
    _ = std.c.write(2, "\n", 1);
    std.c.abort();
}
pub const panic = std.debug.FullPanic(tkyBridgeAbortPanic);

const so_rcvtimeo: u32 = if (@hasDecl(c.SO, "RCVTIMEO")) c.SO.RCVTIMEO else c.SO.RCVTIMEO_NEW;
const so_sndtimeo: u32 = if (@hasDecl(c.SO, "SNDTIMEO")) c.SO.SNDTIMEO else c.SO.SNDTIMEO_NEW;
const msg_nosignal: u32 = if (@hasDecl(c.MSG, "NOSIGNAL")) c.MSG.NOSIGNAL else 0;

/// Matches a C pointer/integer ABI type translated by `zig translate-c`.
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
    if (!ei.attrs.@"callconv".eql(.c) or !ai.attrs.@"callconv".eql(.c)) {
        @compileError("expected C calling convention");
    }
    if (ei.param_types.len != ai.param_types.len) @compileError("parameter count mismatch");
    inline for (ei.param_types, ai.param_types) |ep, ap| {
        assertAbiType(ep.?, ap.?);
    }
    assertAbiType(ei.return_type.?, ai.return_type.?);
}

/// Compile-time ABI guard against `zig translate-c` output of `preview.h`.
pub fn assertCAbi(comptime hdr: type) void {
    assertFnAbi(@TypeOf(tky_doc_listen), @TypeOf(hdr.tky_doc_listen));
    assertFnAbi(@TypeOf(tky_doc_accept), @TypeOf(hdr.tky_doc_accept));
    assertFnAbi(@TypeOf(tky_doc_request_line), @TypeOf(hdr.tky_doc_request_line));
    assertFnAbi(@TypeOf(tky_doc_send), @TypeOf(hdr.tky_doc_send));
    assertFnAbi(@TypeOf(tky_doc_close), @TypeOf(hdr.tky_doc_close));
}

comptime {
    if (@sizeOf(i64) != 8) @compileError("i64 must be 8 bytes");
    if (@sizeOf(c.timeval) < 8) @compileError("unexpected timeval layout");
    _ = &tky_doc_listen;
    _ = &tky_doc_accept;
    _ = &tky_doc_request_line;
    _ = &tky_doc_send;
    _ = &tky_doc_close;
}

const IO_DEADLINE_MS: i64 = 30_000;
const MAX_TRACKED_FDS: usize = 512;
const MAX_HOST_LEN: usize = 256;

const BindInfo = struct {
    in_use: bool = false,
    fd: c.fd_t = -1,
    port: u16 = 0,
    is_loopback: bool = false,
    host_len: usize = 0,
    host: [MAX_HOST_LEN]u8 = undefined,
};

var bind_mu: c.pthread_mutex_t = c.PTHREAD_MUTEX_INITIALIZER;
var listeners: [64]BindInfo = @splat(.{});
var clients: [MAX_TRACKED_FDS]BindInfo = @splat(.{});

fn copyHostLower(dst: *[MAX_HOST_LEN]u8, src: []const u8) ?usize {
    if (src.len == 0 or src.len > MAX_HOST_LEN) return null;
    for (src, 0..) |b, i| {
        dst[i] = std.ascii.toLower(b);
    }
    return src.len;
}

fn stripIpv6Brackets(h: []const u8) []const u8 {
    if (h.len >= 2 and h[0] == '[' and h[h.len - 1] == ']') {
        return h[1 .. h.len - 1];
    }
    return h;
}

fn isLoopbackHost(h: []const u8) bool {
    const bare = stripIpv6Brackets(h);
    return std.ascii.eqlIgnoreCase(bare, "127.0.0.1") or
        std.ascii.eqlIgnoreCase(bare, "localhost") or
        std.ascii.eqlIgnoreCase(bare, "::1");
}

fn storeEntry(table: []BindInfo, info: BindInfo) void {
    for (table) |*slot| {
        if (slot.in_use and slot.fd == info.fd) {
            slot.* = info;
            return;
        }
    }
    for (table) |*slot| {
        if (!slot.in_use) {
            slot.* = info;
            return;
        }
    }
}

fn lookupEntry(table: []const BindInfo, fd: c.fd_t) ?BindInfo {
    for (table) |slot| {
        if (slot.in_use and slot.fd == fd) return slot;
    }
    return null;
}

fn removeEntry(table: []BindInfo, fd: c.fd_t) void {
    for (table) |*slot| {
        if (slot.in_use and slot.fd == fd) {
            slot.* = .{};
            return;
        }
    }
}

fn boundPortOf(fd: c.fd_t, fallback: u16) u16 {
    var storage: c.sockaddr.storage = mem.zeroes(c.sockaddr.storage);
    var slen: c.socklen_t = @sizeOf(c.sockaddr.storage);
    if (c.getsockname(fd, @ptrCast(&storage), &slen) != 0) return fallback;
    if (storage.family == c.AF.INET and slen >= @sizeOf(c.sockaddr.in)) {
        const sin: *const c.sockaddr.in = @ptrCast(@alignCast(&storage));
        return std.mem.bigToNative(u16, sin.port);
    }
    if (storage.family == c.AF.INET6 and slen >= @sizeOf(c.sockaddr.in6)) {
        const sin6: *const c.sockaddr.in6 = @ptrCast(@alignCast(&storage));
        return std.mem.bigToNative(u16, sin6.port);
    }
    return fallback;
}

fn isOws(b: u8) bool {
    return b == ' ' or b == '\t';
}

fn trimOws(s: []const u8) []const u8 {
    var start: usize = 0;
    var end: usize = s.len;
    while (start < end and isOws(s[start])) start += 1;
    while (end > start and isOws(s[end - 1])) end -= 1;
    return s[start..end];
}

fn validateHostValue(raw_val: []const u8, expected: BindInfo) bool {
    const val = trimOws(raw_val);
    if (val.len == 0) return false;
    for (val) |b| {
        if (b <= 0x20 or b >= 0x7f or b == '@' or b == '/' or b == '\\' or b == '?' or b == '#') {
            return false;
        }
    }
    var host_part: []const u8 = val;
    var port_part: ?[]const u8 = null;
    if (val[0] == '[') {
        const close_idx = mem.findScalar(u8, val, ']') orelse return false;
        host_part = val[0 .. close_idx + 1];
        if (close_idx + 1 < val.len) {
            if (val[close_idx + 1] != ':') return false;
            port_part = val[close_idx + 2 ..];
        }
    } else if (mem.findScalar(u8, val, ':')) |colon_idx| {
        if (mem.findScalar(u8, val[colon_idx + 1 ..], ':') != null) return false;
        host_part = val[0..colon_idx];
        port_part = val[colon_idx + 1 ..];
    }
    if (host_part.len == 0) return false;
    if (port_part) |ps| {
        if (ps.len == 0 or ps.len > 5) return false;
        var parsed: u32 = 0;
        for (ps) |b| {
            if (b < '0' or b > '9') return false;
            parsed = parsed * 10 + @as(u32, b - '0');
        }
        if (parsed == 0 or parsed > 65535 or parsed != @as(u32, expected.port)) return false;
    } else if (expected.port != 80) {
        return false;
    }
    if (expected.is_loopback) {
        return std.ascii.eqlIgnoreCase(host_part, "127.0.0.1") or
            std.ascii.eqlIgnoreCase(host_part, "localhost") or
            std.ascii.eqlIgnoreCase(host_part, "[::1]");
    }
    const exp_host = expected.host[0..expected.host_len];
    if (std.ascii.eqlIgnoreCase(host_part, exp_host)) return true;
    const bare_val = stripIpv6Brackets(host_part);
    const bare_exp = stripIpv6Brackets(exp_host);
    return mem.findScalar(u8, bare_exp, ':') != null and host_part[0] == '[' and std.ascii.eqlIgnoreCase(bare_val, bare_exp);
}

fn validateRequestHost(buf: []const u8, expected: BindInfo) bool {
    const hdr_end = mem.find(u8, buf, "\r\n\r\n") orelse return false;
    const first_crlf = mem.find(u8, buf[0..hdr_end], "\r\n") orelse return false;
    var rest = buf[first_crlf + 2 .. hdr_end];
    var host_value: ?[]const u8 = null;
    while (rest.len > 0) {
        const line_end = mem.find(u8, rest, "\r\n") orelse rest.len;
        const line = rest[0..line_end];
        rest = if (line_end + 2 <= rest.len) rest[line_end + 2 ..] else rest[rest.len..];
        const colon = mem.findScalar(u8, line, ':') orelse continue;
        const name = line[0..colon];
        if (std.ascii.eqlIgnoreCase(name, "host")) {
            if (host_value != null) return false;
            host_value = line[colon + 1 ..];
        }
    }
    const hv = host_value orelse return false;
    return validateHostValue(hv, expected);
}

fn monotonicNowMs() ?i64 {
    var ts: c.timespec = undefined;
    if (c.clock_gettime(c.CLOCK.MONOTONIC, &ts) != 0) return null;
    const sec_ms = std.math.mul(i64, @intCast(ts.sec), 1000) catch return null;
    const nsec_ms: i64 = @intCast(@divTrunc(ts.nsec, 1_000_000));
    return std.math.add(i64, sec_ms, nsec_ms) catch null;
}

fn waitFdReady(fd: c.fd_t, events: i16, deadline_ms: i64) bool {
    while (true) {
        const now = monotonicNowMs() orelse return false;
        const rem = deadline_ms - now;
        if (rem <= 0) return false;
        const wait_ms: c_int = if (rem > std.math.maxInt(c_int)) std.math.maxInt(c_int) else @intCast(rem);
        var pfd = [_]c.pollfd{.{ .fd = fd, .events = events, .revents = 0 }};
        const rc = c.poll(&pfd, 1, wait_ms);
        if (rc < 0) {
            if (c.errno(rc) == .INTR) continue;
            return false;
        }
        if (rc == 0) return false;
        if ((pfd[0].revents & (c.POLL.ERR | c.POLL.NVAL)) != 0) return false;
        if ((pfd[0].revents & events) != 0) return true;
        if ((pfd[0].revents & c.POLL.HUP) != 0) return (events & c.POLL.IN) != 0;
        return false;
    }
}

/// Extract the first line once the header terminator (`\r\n\r\n`) is present.
/// Rejects embedded NUL bytes to keep the returned C string unambiguous.
fn parseRequestLine(buf: []const u8) ?[]const u8 {
    if (mem.findScalar(u8, buf, 0) != null) return null;
    if (mem.find(u8, buf, "\r\n\r\n") == null) return null;
    const end = mem.find(u8, buf, "\r\n") orelse return null;
    return buf[0..end];
}

pub export fn tky_doc_listen(host: ?[*:0]const u8, port: i64) callconv(.c) i64 {
    const host_c = host orelse return -1;
    if (port < 0 or port > 65535) return -1;
    const host_slice = mem.span(host_c);
    var host_copy: [MAX_HOST_LEN]u8 = undefined;
    const host_len = copyHostLower(&host_copy, host_slice) orelse return -1;

    var service_buf: [16]u8 = undefined;
    const service = std.fmt.bufPrintSentinel(&service_buf, "{d}", .{port}, 0) catch return -1;

    var hints: c.addrinfo = mem.zeroes(c.addrinfo);
    hints.family = c.AF.UNSPEC;
    hints.socktype = c.SOCK.STREAM;

    var addrs: ?*c.addrinfo = null;
    if (@intFromEnum(c.getaddrinfo(host_c, service.ptr, &hints, &addrs)) != 0) return -1;
    const head = addrs orelse return -1;
    defer c.freeaddrinfo(head);

    var cur: ?*c.addrinfo = head;
    while (cur) |a| : (cur = a.next) {
        const sock_addr = a.addr orelse continue;
        const fd = c.socket(@intCast(a.family), @intCast(a.socktype), @intCast(a.protocol));
        if (fd < 0) continue;
        const on: c_int = 1;
        _ = c.setsockopt(fd, c.SOL.SOCKET, c.SO.REUSEADDR, &on, @sizeOf(c_int));
        if (c.bind(fd, sock_addr, a.addrlen) == 0 and c.listen(fd, 64) == 0) {
            const actual_port = boundPortOf(fd, @intCast(port));
            const info: BindInfo = .{
                .in_use = true,
                .fd = fd,
                .port = actual_port,
                .is_loopback = isLoopbackHost(host_copy[0..host_len]),
                .host_len = host_len,
                .host = host_copy,
            };
            _ = c.pthread_mutex_lock(&bind_mu);
            storeEntry(&listeners, info);
            _ = c.pthread_mutex_unlock(&bind_mu);
            return fd;
        }
        _ = c.close(fd);
    }
    return -1;
}

pub export fn tky_doc_accept(listener: i64) callconv(.c) i64 {
    const lfd: c.fd_t = std.math.cast(c.fd_t, listener) orelse return -1;
    var fd: c.fd_t = -1;
    while (true) {
        fd = c.accept(lfd, null, null);
        if (fd >= 0) break;
        const err = c.errno(fd);
        if (err != .INTR and err != .CONNABORTED) {
            // Wake peer acceptors before the parent closes the listener.
            _ = c.shutdown(lfd, c.SHUT.RDWR);
            return -1;
        }
    }
    const timeout: c.timeval = .{ .sec = 30, .usec = 0 };
    _ = c.setsockopt(fd, c.SOL.SOCKET, so_rcvtimeo, &timeout, @sizeOf(c.timeval));
    _ = c.setsockopt(fd, c.SOL.SOCKET, so_sndtimeo, &timeout, @sizeOf(c.timeval));
    if (@hasDecl(c.SO, "NOSIGPIPE")) {
        const on: c_int = 1;
        _ = c.setsockopt(fd, c.SOL.SOCKET, c.SO.NOSIGPIPE, &on, @sizeOf(c_int));
    }
    _ = c.pthread_mutex_lock(&bind_mu);
    if (lookupEntry(&listeners, lfd)) |linfo| {
        var cinfo = linfo;
        cinfo.fd = fd;
        storeEntry(&clients, cinfo);
    }
    _ = c.pthread_mutex_unlock(&bind_mu);
    return fd;
}

const REQ_BUF_LEN: usize = 16385;
var req_key_mu: c.pthread_mutex_t = c.PTHREAD_MUTEX_INITIALIZER;
var req_key_ready: bool = false;
var req_key: c.pthread_key_t = undefined;

fn freeReqBuf(ptr: *anyopaque) callconv(.c) void {
    c.free(ptr);
}

fn getReqBuf() ?*[REQ_BUF_LEN]u8 {
    _ = c.pthread_mutex_lock(&req_key_mu);
    if (!req_key_ready) {
        if (c.pthread_key_create(&req_key, freeReqBuf) != .SUCCESS) {
            _ = c.pthread_mutex_unlock(&req_key_mu);
            return null;
        }
        req_key_ready = true;
    }
    const key = req_key;
    _ = c.pthread_mutex_unlock(&req_key_mu);

    if (c.pthread_getspecific(key)) |existing| {
        return @ptrCast(@alignCast(existing));
    }
    const raw = c.malloc(REQ_BUF_LEN) orelse return null;
    if (c.pthread_setspecific(key, raw) != 0) {
        c.free(raw);
        return null;
    }
    return @ptrCast(@alignCast(raw));
}

/// Read through `\r\n\r\n`, including when it spans TCP segments.
/// Validates the Host header and enforces a total monotonic wall-clock deadline.
/// The foreign string ABI copies the line into the calling Fiber on return.
pub export fn tky_doc_request_line(client: i64) callconv(.c) [*:0]const u8 {
    const fd: c.fd_t = std.math.cast(c.fd_t, client) orelse return "";
    const req_buf = getReqBuf() orelse return "";
    const start_ms = monotonicNowMs() orelse return "";
    const deadline_ms = std.math.add(i64, start_ms, IO_DEADLINE_MS) catch return "";

    _ = c.pthread_mutex_lock(&bind_mu);
    const expected = lookupEntry(&clients, fd);
    _ = c.pthread_mutex_unlock(&bind_mu);
    const bind_info = expected orelse return "";

    var len: usize = 0;
    while (len < req_buf.len - 1) {
        if (!waitFdReady(fd, c.POLL.IN, deadline_ms)) return "";
        const n = c.recv(fd, req_buf[len..].ptr, req_buf.len - 1 - len, 0);
        if (n < 0 and c.errno(n) == .INTR) continue;
        if (n <= 0) return "";
        const got: usize = @intCast(n);
        if (mem.findScalar(u8, req_buf[len .. len + got], 0) != null) return "";
        const scan = if (len > 3) len - 3 else 0;
        len += got;
        if (mem.find(u8, req_buf[scan..len], "\r\n\r\n") != null) {
            if (!validateRequestHost(req_buf[0..len], bind_info)) return "";
            const line = parseRequestLine(req_buf[0..len]) orelse return "";
            req_buf[line.len] = 0;
            return @ptrCast(req_buf);
        }
    }
    return "";
}

pub export fn tky_doc_send(client: i64, data: ?[*]const u8, len: i64) callconv(.c) void {
    const fd: c.fd_t = std.math.cast(c.fd_t, client) orelse return;
    var ptr = data orelse return;
    var remaining = len;
    const start_ms = monotonicNowMs() orelse return;
    const deadline_ms = std.math.add(i64, start_ms, IO_DEADLINE_MS) catch return;
    while (remaining > 0) {
        if (!waitFdReady(fd, c.POLL.OUT, deadline_ms)) break;
        const chunk: usize = @intCast(remaining);
        const n = c.send(fd, ptr, chunk, msg_nosignal);
        if (n < 0 and c.errno(n) == .INTR) continue;
        if (n <= 0) break;
        const sent: usize = @intCast(n);
        ptr += sent;
        remaining -= @intCast(sent);
    }
}

pub export fn tky_doc_close(fd: i64) callconv(.c) void {
    const sys_fd: c.fd_t = std.math.cast(c.fd_t, fd) orelse return;
    if (sys_fd >= 0) {
        _ = c.pthread_mutex_lock(&bind_mu);
        removeEntry(&clients, sys_fd);
        removeEntry(&listeners, sys_fd);
        _ = c.pthread_mutex_unlock(&bind_mu);
        _ = c.close(sys_fd);
    }
}

test "parseRequestLine handles normal, split, NUL, and incomplete headers" {
    try std.testing.expectEqualStrings("GET /index.html HTTP/1.1", parseRequestLine("GET /index.html HTTP/1.1\r\nHost: localhost\r\n\r\n").?);
    try std.testing.expectEqualStrings("HEAD /a HTTP/1.0", parseRequestLine("HEAD /a HTTP/1.0\r\n\r\n").?);
    try std.testing.expect(parseRequestLine("GET / HTTP/1.1\r\nHost: a\r\n") == null);
    try std.testing.expect(parseRequestLine("GET /a\x00b HTTP/1.1\r\n\r\n") == null);
    try std.testing.expect(parseRequestLine("") == null);
}

test "validateRequestHost enforces allowlist, port, and single Host header" {
    var lb: BindInfo = .{ .in_use = true, .fd = 3, .port = 3000, .is_loopback = true };
    lb.host_len = copyHostLower(&lb.host, "127.0.0.1").?;
    try std.testing.expect(validateRequestHost("GET / HTTP/1.1\r\nHost: 127.0.0.1:3000\r\n\r\n", lb));
    try std.testing.expect(validateRequestHost("GET / HTTP/1.1\r\nhOsT: localhost:3000\r\n\r\n", lb));
    try std.testing.expect(validateRequestHost("GET / HTTP/1.1\r\nHost: [::1]:3000\r\n\r\n", lb));
    try std.testing.expect(!validateRequestHost("GET / HTTP/1.1\r\n\r\n", lb));
    try std.testing.expect(!validateRequestHost("GET / HTTP/1.1\r\nHost: evil.example:3000\r\n\r\n", lb));
    try std.testing.expect(!validateRequestHost("GET / HTTP/1.1\r\nHost: 127.0.0.1:9999\r\n\r\n", lb));
    try std.testing.expect(!validateRequestHost("GET / HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", lb));
    try std.testing.expect(!validateRequestHost("GET / HTTP/1.1\r\nHost: 127.0.0.1:3000\r\nHOST: localhost:3000\r\n\r\n", lb));

    var non_lb: BindInfo = .{ .in_use = true, .fd = 4, .port = 8080, .is_loopback = false };
    non_lb.host_len = copyHostLower(&non_lb.host, "docs.internal").?;
    try std.testing.expect(validateRequestHost("GET / HTTP/1.1\r\nHost: docs.internal:8080\r\n\r\n", non_lb));
    try std.testing.expect(!validateRequestHost("GET / HTTP/1.1\r\nHost: localhost:8080\r\n\r\n", non_lb));
}

test "loopback listen, split-segment request line, send, close, and invalid inputs" {
    try std.testing.expectEqual(@as(i64, -1), tky_doc_listen(null, 0));
    try std.testing.expectEqual(@as(i64, -1), tky_doc_listen("127.0.0.1", -1));
    try std.testing.expectEqual(@as(i64, -1), tky_doc_listen("127.0.0.1", 70000));

    const listener = tky_doc_listen("127.0.0.1", 0);
    try std.testing.expect(listener >= 0);
    defer tky_doc_close(listener);

    var sa: c.sockaddr.in = mem.zeroes(c.sockaddr.in);
    var slen: c.socklen_t = @sizeOf(c.sockaddr.in);
    try std.testing.expectEqual(@as(c_int, 0), c.getsockname(@intCast(listener), @ptrCast(&sa), &slen));
    const port = std.mem.bigToNative(u16, sa.port);

    const Client = struct {
        addr: c.sockaddr.in,
        port: u16,
        ok: bool = false,
        fn run(self: *@This()) void {
            const sock = c.socket(c.AF.INET, c.SOCK.STREAM, 0);
            if (sock < 0) return;
            defer _ = c.close(sock);
            if (c.connect(sock, @ptrCast(&self.addr), @sizeOf(c.sockaddr.in)) != 0) return;
            var req_buf: [128]u8 = undefined;
            const part1 = std.fmt.bufPrint(&req_buf, "GET /docs HTTP/1.1\r\nHost: 127.0.0.1:{d}\r", .{self.port}) catch return;
            const part2 = "\n\r\n";
            if (c.send(sock, part1.ptr, part1.len, msg_nosignal) != @as(isize, @intCast(part1.len))) return;
            _ = c.nanosleep(&.{ .sec = 0, .nsec = 5_000_000 }, null);
            if (c.send(sock, part2.ptr, part2.len, msg_nosignal) != @as(isize, part2.len)) return;
            var resp: [64]u8 = undefined;
            const n = c.recv(sock, &resp, resp.len, 0);
            if (n > 0 and mem.eql(u8, resp[0..@intCast(n)], "HTTP/1.1 200 OK\r\n\r\nok")) {
                self.ok = true;
            }
        }
    };

    var ctx = Client{ .addr = sa, .port = port };
    const th = try std.Thread.spawn(.{}, Client.run, .{&ctx});
    const client = tky_doc_accept(listener);
    try std.testing.expect(client >= 0);
    const line = mem.span(tky_doc_request_line(client));
    try std.testing.expectEqualStrings("GET /docs HTTP/1.1", line);
    const body = "HTTP/1.1 200 OK\r\n\r\nok";
    tky_doc_send(client, body.ptr, body.len);
    tky_doc_close(client);
    th.join();
    try std.testing.expect(ctx.ok);
}

test "loopback rejects DNS rebinding Host header" {
    const listener = tky_doc_listen("127.0.0.1", 0);
    try std.testing.expect(listener >= 0);
    defer tky_doc_close(listener);

    var sa: c.sockaddr.in = mem.zeroes(c.sockaddr.in);
    var slen: c.socklen_t = @sizeOf(c.sockaddr.in);
    try std.testing.expectEqual(@as(c_int, 0), c.getsockname(@intCast(listener), @ptrCast(&sa), &slen));
    const port = std.mem.bigToNative(u16, sa.port);

    const Client = struct {
        addr: c.sockaddr.in,
        port: u16,
        fn run(self: *@This()) void {
            const sock = c.socket(c.AF.INET, c.SOCK.STREAM, 0);
            if (sock < 0) return;
            defer _ = c.close(sock);
            if (c.connect(sock, @ptrCast(&self.addr), @sizeOf(c.sockaddr.in)) != 0) return;
            var req_buf: [128]u8 = undefined;
            const req = std.fmt.bufPrint(&req_buf, "GET /docs HTTP/1.1\r\nHost: rebind.example:{d}\r\n\r\n", .{self.port}) catch return;
            _ = c.send(sock, req.ptr, req.len, msg_nosignal);
        }
    };

    var ctx = Client{ .addr = sa, .port = port };
    const th = try std.Thread.spawn(.{}, Client.run, .{&ctx});
    const client = tky_doc_accept(listener);
    try std.testing.expect(client >= 0);
    const line = mem.span(tky_doc_request_line(client));
    try std.testing.expectEqualStrings("", line);
    tky_doc_close(client);
    th.join();
}
