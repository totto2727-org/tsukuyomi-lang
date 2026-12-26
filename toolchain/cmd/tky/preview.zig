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

/// Extract the first line once the header terminator (`\r\n\r\n`) is present.
/// Rejects embedded NUL bytes to keep the returned C string unambiguous.
fn parseRequestLine(buf: []const u8) ?[]const u8 {
    if (mem.findScalar(u8, buf, 0) != null) return null;
    if (mem.find(u8, buf, "\r\n\r\n") == null) return null;
    const end = mem.find(u8, buf, "\r\n") orelse return null;
    return buf[0..end];
}

pub export fn tky_doc_listen(host: ?[*:0]const u8, port: i64) callconv(.c) i64 {
    if (host == null or port < 0 or port > 65535) return -1;
    var service_buf: [16]u8 = undefined;
    const service = std.fmt.bufPrintSentinel(&service_buf, "{d}", .{port}, 0) catch return -1;

    var hints: c.addrinfo = mem.zeroes(c.addrinfo);
    hints.family = c.AF.UNSPEC;
    hints.socktype = c.SOCK.STREAM;

    var addrs: ?*c.addrinfo = null;
    if (@intFromEnum(c.getaddrinfo(host, service.ptr, &hints, &addrs)) != 0) return -1;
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
/// The foreign string ABI copies the line into the calling Fiber on return.
pub export fn tky_doc_request_line(client: i64) callconv(.c) [*:0]const u8 {
    const fd: c.fd_t = std.math.cast(c.fd_t, client) orelse return "";
    const req_buf = getReqBuf() orelse return "";
    var len: usize = 0;
    while (len < req_buf.len - 1) {
        const n = c.recv(fd, req_buf[len..].ptr, req_buf.len - 1 - len, 0);
        if (n < 0 and c.errno(n) == .INTR) continue;
        if (n <= 0) return "";
        const got: usize = @intCast(n);
        if (mem.findScalar(u8, req_buf[len .. len + got], 0) != null) return "";
        const scan = if (len > 3) len - 3 else 0;
        len += got;
        if (mem.find(u8, req_buf[scan..len], "\r\n\r\n") != null) {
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
    while (remaining > 0) {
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
    if (sys_fd >= 0) _ = c.close(sys_fd);
}

test "parseRequestLine handles normal, split, NUL, and incomplete headers" {
    try std.testing.expectEqualStrings("GET /index.html HTTP/1.1", parseRequestLine("GET /index.html HTTP/1.1\r\nHost: localhost\r\n\r\n").?);
    try std.testing.expectEqualStrings("HEAD /a HTTP/1.0", parseRequestLine("HEAD /a HTTP/1.0\r\n\r\n").?);
    try std.testing.expect(parseRequestLine("GET / HTTP/1.1\r\nHost: a\r\n") == null);
    try std.testing.expect(parseRequestLine("GET /a\x00b HTTP/1.1\r\n\r\n") == null);
    try std.testing.expect(parseRequestLine("") == null);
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

    const Client = struct {
        addr: c.sockaddr.in,
        ok: bool = false,
        fn run(self: *@This()) void {
            const sock = c.socket(c.AF.INET, c.SOCK.STREAM, 0);
            if (sock < 0) return;
            defer _ = c.close(sock);
            if (c.connect(sock, @ptrCast(&self.addr), @sizeOf(c.sockaddr.in)) != 0) return;
            const part1 = "GET /docs HTTP/1.1\r\nHost: local\r";
            const part2 = "\n\r\n";
            if (c.send(sock, part1.ptr, part1.len, msg_nosignal) != @as(isize, part1.len)) return;
            _ = c.nanosleep(&.{ .sec = 0, .nsec = 5_000_000 }, null);
            if (c.send(sock, part2.ptr, part2.len, msg_nosignal) != @as(isize, part2.len)) return;
            var resp: [64]u8 = undefined;
            const n = c.recv(sock, &resp, resp.len, 0);
            if (n > 0 and mem.eql(u8, resp[0..@intCast(n)], "HTTP/1.1 200 OK\r\n\r\nok")) {
                self.ok = true;
            }
        }
    };

    var ctx = Client{ .addr = sa };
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
