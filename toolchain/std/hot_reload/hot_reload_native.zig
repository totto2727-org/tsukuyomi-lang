//! Native host-boundary dynamic module loader (.dylib/.so) and built-in HTTP/WS
//! dev server for `std/hot_reload`. Pure protocol/Schema/lifecycle logic lives in `.tky`.
const std = @import("std");
const builtin = @import("builtin");
const c = std.c;
const mem = std.mem;
const gpa = std.heap.c_allocator;

fn tkyBridgeAbortPanic(msg: []const u8, _: ?usize) noreturn {
    @branchHint(.cold);
    const prefix = "tky hot_reload bridge panic: ";
    _ = std.c.write(2, prefix.ptr, prefix.len);
    _ = std.c.write(2, msg.ptr, msg.len);
    _ = std.c.write(2, "\n", 1);
    std.c.abort();
}
pub const panic = std.debug.FullPanic(tkyBridgeAbortPanic);

const is_darwin = builtin.os.tag.isDarwin();
const msg_nosignal: u32 = if (@hasDecl(c.MSG, "NOSIGNAL")) c.MSG.NOSIGNAL else 0;
const so_rcvtimeo: u32 = if (@hasDecl(c.SO, "RCVTIMEO")) c.SO.RCVTIMEO else c.SO.RCVTIMEO_NEW;
const so_sndtimeo: u32 = if (@hasDecl(c.SO, "SNDTIMEO")) c.SO.SNDTIMEO else c.SO.SNDTIMEO_NEW;
const rtld_now: c_int = 0x2;
const rtld_local: c_int = if (is_darwin) 0x4 else 0x0;

// ---- Runtime ABI mirror matching crates/tky-runtime/csrc/tky_rt.h ----
const TKY_TAG_OBJ: u32 = 3;
const TKY_OBJ_STRING: u32 = 1;
const TKY_SHARED_LOCAL: u8 = 0;
const TKY_SHARED_ATOMIC: u8 = 1;
const TKY_SINGLE_FIBER_FUEL_BUDGET: i32 = 1048576;
const TKY_MAX_CAPS: usize = 256;

const TkyObjMeta = extern struct {
    shared: u8 = 0,
    pool_class: u8 = 0,
    base_offset: u16 = 0,
    _meta_pad: u32 = 0,
    _meta_pad2: u64 = 0,
};

const TkyObjHeader = extern struct {
    rc: u64 = 0,
    kind: u32 = 0,
    tag: u32 = 0,
    drop_fn: ?*const fn (?*TkyObjHeader) callconv(.c) void = null,
};

const TkyValPayload = extern union {
    i64_val: i64,
    u64_val: u64,
    f64_val: f64,
    f32_val: f32,
    b_val: bool,
    obj: ?*TkyObjHeader,
};

const TkyVal = extern struct {
    tag: u32 = 0,
    _pad: u32 = 0,
    payload: TkyValPayload = .{ .i64_val = 0 },
};

const TkyOutcome = extern struct {
    value: TkyVal = .{},
};

const TkyEnv = extern struct {
    caps: [TKY_MAX_CAPS]TkyVal = @splat(.{}),
};

const TkyFiberCtx = extern struct {
    reductions: i32 = 0,
    cancelled: u32 = 0,
    worker_id: i32 = 0,
    cancel_mask_depth: u32 = 0,
    fiber: ?*anyopaque = null,
    fuel: i32 = TKY_SINGLE_FIBER_FUEL_BUDGET,
    _fuel_pad: i32 = 0,
};

const GuestFn1 = *const fn (*TkyFiberCtx, *const TkyEnv, TkyVal, *TkyOutcome) callconv(.c) i32;
const GuestFn2 = *const fn (*TkyFiberCtx, *const TkyEnv, TkyVal, TkyVal, *TkyOutcome) callconv(.c) i32;

extern "c" fn tky_obj_drop_slow(obj: ?*TkyObjHeader) void;
extern "c" fn tky_str_new(data: ?[*]const u8, len: usize) TkyVal;
extern "c" fn tky_str_cstr(v: TkyVal) [*:0]const u8;
extern "c" fn tky_str_len(v: TkyVal) usize;
extern "c" fn tky_live_allocations() i64;
extern "c" fn dlopen(path: ?[*:0]const u8, mode: c_int) ?*anyopaque;
extern "c" fn dlclose(handle: ?*anyopaque) c_int;
extern "c" fn dlsym(handle: ?*anyopaque, symbol: [*:0]const u8) ?*anyopaque;
extern "c" fn dlerror() ?[*:0]const u8;

fn tkyReleaseObj(obj: ?*TkyObjHeader) void {
    const o = obj orelse return;
    const base: [*]u8 = @as([*]u8, @ptrCast(o)) - @sizeOf(TkyObjMeta);
    const meta: *TkyObjMeta = @ptrCast(@alignCast(base));
    if (meta.shared == TKY_SHARED_LOCAL) {
        o.rc -= 1;
        if (o.rc == 0) tky_obj_drop_slow(o);
    } else if (meta.shared == TKY_SHARED_ATOMIC) {
        if (@atomicRmw(u64, &o.rc, .Sub, 1, .acq_rel) == 1) {
            tky_obj_drop_slow(o);
        }
    }
}

fn tkyReleaseVal(v: TkyVal) void {
    if (v.tag == TKY_TAG_OBJ) tkyReleaseObj(v.payload.obj);
}

// ---- Compile-time ABI guard against translated headers ----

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

pub fn assertCAbi(comptime hdr: type) void {
    if (@hasDecl(hdr, "TkyObjMeta")) {
        if (@sizeOf(hdr.TkyObjMeta) != @sizeOf(TkyObjMeta)) @compileError("TkyObjMeta size drift");
        if (@sizeOf(hdr.TkyObjHeader) != @sizeOf(TkyObjHeader)) @compileError("TkyObjHeader size drift");
        if (@sizeOf(hdr.TkyVal) != @sizeOf(TkyVal)) @compileError("TkyVal size drift");
        if (@sizeOf(hdr.TkyFiberCtx) != @sizeOf(TkyFiberCtx)) @compileError("TkyFiberCtx size drift");
        if (@offsetOf(hdr.TkyFiberCtx, "fuel") != @offsetOf(TkyFiberCtx, "fuel")) @compileError("TkyFiberCtx.fuel offset drift");
    }

    assertFnAbi(@TypeOf(tky_hr_dlopen), @TypeOf(hdr.tky_hr_dlopen));
    assertFnAbi(@TypeOf(tky_hr_dlclose), @TypeOf(hdr.tky_hr_dlclose));
    assertFnAbi(@TypeOf(tky_hr_dlsym_exists), @TypeOf(hdr.tky_hr_dlsym_exists));
    assertFnAbi(@TypeOf(tky_hr_last_error), @TypeOf(hdr.tky_hr_last_error));
    assertFnAbi(@TypeOf(tky_hr_call0_str), @TypeOf(hdr.tky_hr_call0_str));
    assertFnAbi(@TypeOf(tky_hr_call1_str), @TypeOf(hdr.tky_hr_call1_str));
    assertFnAbi(@TypeOf(tky_hr_call2_str), @TypeOf(hdr.tky_hr_call2_str));
    assertFnAbi(@TypeOf(tky_hr_live_allocations), @TypeOf(hdr.tky_hr_live_allocations));
    assertFnAbi(@TypeOf(tky_hr_server_start), @TypeOf(hdr.tky_hr_server_start));
    assertFnAbi(@TypeOf(tky_hr_server_port), @TypeOf(hdr.tky_hr_server_port));
    assertFnAbi(@TypeOf(tky_hr_server_broadcast), @TypeOf(hdr.tky_hr_server_broadcast));
    assertFnAbi(@TypeOf(tky_hr_server_ws_count), @TypeOf(hdr.tky_hr_server_ws_count));
    assertFnAbi(@TypeOf(tky_hr_server_stop), @TypeOf(hdr.tky_hr_server_stop));
}

comptime {
    _ = &tky_hr_dlopen;
    _ = &tky_hr_dlclose;
    _ = &tky_hr_dlsym_exists;
    _ = &tky_hr_last_error;
    _ = &tky_hr_call0_str;
    _ = &tky_hr_call1_str;
    _ = &tky_hr_call2_str;
    _ = &tky_hr_live_allocations;
    _ = &tky_hr_server_start;
    _ = &tky_hr_server_port;
    _ = &tky_hr_server_broadcast;
    _ = &tky_hr_server_ws_count;
    _ = &tky_hr_server_stop;
}

// ---- Growable TLS string return buffer (copied into Fiber on foreign return) ----

const TlsBuf = struct {
    ptr: ?[*]u8 = null,
    cap: usize = 0,
};

var tls_key_mu: c.pthread_mutex_t = c.PTHREAD_MUTEX_INITIALIZER;
var tls_key_ready: bool = false;
var tls_key: c.pthread_key_t = undefined;

fn freeTlsBuf(raw: *anyopaque) callconv(.c) void {
    const b: *TlsBuf = @ptrCast(@alignCast(raw));
    if (b.ptr) |p| c.free(p);
    c.free(b);
}

fn getTlsBuf() ?*TlsBuf {
    _ = c.pthread_mutex_lock(&tls_key_mu);
    if (!tls_key_ready) {
        if (c.pthread_key_create(&tls_key, freeTlsBuf) != .SUCCESS) {
            _ = c.pthread_mutex_unlock(&tls_key_mu);
            return null;
        }
        tls_key_ready = true;
    }
    const key = tls_key;
    _ = c.pthread_mutex_unlock(&tls_key_mu);
    if (c.pthread_getspecific(key)) |existing| {
        return @ptrCast(@alignCast(existing));
    }
    const raw = c.calloc(1, @sizeOf(TlsBuf)) orelse return null;
    if (c.pthread_setspecific(key, raw) != 0) {
        c.free(raw);
        return null;
    }
    return @ptrCast(@alignCast(raw));
}

fn tlsCopyPrefixed(prefix: []const u8, body: []const u8) [*:0]const u8 {
    const b = getTlsBuf() orelse return "1:out of memory";
    const need = prefix.len + body.len + 1;
    if (need > b.cap) {
        const new_cap = @max(need, @max(b.cap * 2, 256));
        const next_raw = if (b.ptr) |p| c.realloc(p, new_cap) else c.malloc(new_cap);
        const next_ptr: [*]u8 = @ptrCast(next_raw orelse return "1:out of memory");
        b.ptr = next_ptr;
        b.cap = new_cap;
    }
    const dst = b.ptr.?;
    @memcpy(dst[0..prefix.len], prefix);
    if (body.len > 0) @memcpy(dst[prefix.len .. prefix.len + body.len], body);
    dst[prefix.len + body.len] = 0;
    return @ptrCast(dst);
}

fn storeLastError(msg: []const u8) void {
    _ = tlsCopyPrefixed("", msg);
}

// ---- Dynamic library (.dylib / .so) helpers ----

pub export fn tky_hr_dlopen(path: ?[*:0]const u8) callconv(.c) i64 {
    const p = path orelse {
        storeLastError("null module path");
        return 0;
    };
    _ = dlerror();
    const h = dlopen(p, rtld_now | rtld_local) orelse {
        if (dlerror()) |e| storeLastError(mem.span(e)) else storeLastError("dlopen failed");
        return 0;
    };
    return @intCast(@intFromPtr(h));
}

pub export fn tky_hr_dlclose(handle: i64) callconv(.c) void {
    if (handle == 0) return;
    const h: *anyopaque = @ptrFromInt(@as(usize, @intCast(handle)));
    _ = dlclose(h);
}

pub export fn tky_hr_dlsym_exists(handle: i64, symbol: ?[*:0]const u8) callconv(.c) i64 {
    if (handle == 0) return 0;
    const sym = symbol orelse return 0;
    const h: *anyopaque = @ptrFromInt(@as(usize, @intCast(handle)));
    return if (dlsym(h, sym) != null) 1 else 0;
}

pub export fn tky_hr_last_error() callconv(.c) [*:0]const u8 {
    const b = getTlsBuf() orelse return "";
    if (b.ptr) |p| return @ptrCast(p);
    return "";
}

fn finishGuestCall(st: i32, out: *TkyOutcome) [*:0]const u8 {
    defer tkyReleaseVal(out.value);
    if (st != 0) {
        return tlsCopyPrefixed("1:", "guest function returned error status");
    }
    if (out.value.tag != TKY_TAG_OBJ) {
        return tlsCopyPrefixed("1:", "guest function did not return a String");
    }
    const obj = out.value.payload.obj orelse return tlsCopyPrefixed("1:", "guest returned null object");
    if (obj.kind != TKY_OBJ_STRING) {
        return tlsCopyPrefixed("1:", "guest function did not return a String object");
    }
    const cstr = tky_str_cstr(out.value);
    const len = tky_str_len(out.value);
    return tlsCopyPrefixed("0:", cstr[0..len]);
}

pub export fn tky_hr_call0_str(handle: i64, symbol: ?[*:0]const u8) callconv(.c) [*:0]const u8 {
    if (handle == 0 or symbol == null) return tlsCopyPrefixed("1:", "invalid module handle or symbol");
    const h: *anyopaque = @ptrFromInt(@as(usize, @intCast(handle)));
    const ptr = dlsym(h, symbol.?) orelse return tlsCopyPrefixed("1:", "symbol not found");
    // Tsukuyomi `fn : Unit -> String` lowers with an explicit Unit TkyVal parameter.
    const func: GuestFn1 = @ptrCast(@alignCast(ptr));
    var ctx: TkyFiberCtx = .{};
    var env: TkyEnv = .{};
    var out: TkyOutcome = .{};
    const unit_arg: TkyVal = .{};
    const st = func(&ctx, &env, unit_arg, &out);
    return finishGuestCall(st, &out);
}

pub export fn tky_hr_call1_str(handle: i64, symbol: ?[*:0]const u8, arg0: ?[*:0]const u8) callconv(.c) [*:0]const u8 {
    if (handle == 0 or symbol == null) return tlsCopyPrefixed("1:", "invalid module handle or symbol");
    const h: *anyopaque = @ptrFromInt(@as(usize, @intCast(handle)));
    const ptr = dlsym(h, symbol.?) orelse return tlsCopyPrefixed("1:", "symbol not found");
    const func: GuestFn1 = @ptrCast(@alignCast(ptr));
    const s0 = if (arg0) |p| mem.span(p) else "";
    const v0 = tky_str_new(s0.ptr, s0.len);
    defer tkyReleaseVal(v0);
    var ctx: TkyFiberCtx = .{};
    var env: TkyEnv = .{};
    var out: TkyOutcome = .{};
    const st = func(&ctx, &env, v0, &out);
    return finishGuestCall(st, &out);
}

pub export fn tky_hr_call2_str(handle: i64, symbol: ?[*:0]const u8, arg0: ?[*:0]const u8, arg1: ?[*:0]const u8) callconv(.c) [*:0]const u8 {
    if (handle == 0 or symbol == null) return tlsCopyPrefixed("1:", "invalid module handle or symbol");
    const h: *anyopaque = @ptrFromInt(@as(usize, @intCast(handle)));
    const ptr = dlsym(h, symbol.?) orelse return tlsCopyPrefixed("1:", "symbol not found");
    const func: GuestFn2 = @ptrCast(@alignCast(ptr));
    const s0 = if (arg0) |p| mem.span(p) else "";
    const s1 = if (arg1) |p| mem.span(p) else "";
    const v0 = tky_str_new(s0.ptr, s0.len);
    defer tkyReleaseVal(v0);
    const v1 = tky_str_new(s1.ptr, s1.len);
    defer tkyReleaseVal(v1);
    var ctx: TkyFiberCtx = .{};
    var env: TkyEnv = .{};
    var out: TkyOutcome = .{};
    const st = func(&ctx, &env, v0, v1, &out);
    return finishGuestCall(st, &out);
}

pub export fn tky_hr_live_allocations() callconv(.c) i64 {
    return tky_live_allocations();
}

// ---- Built-in loopback HTTP + RFC 6455 WebSocket dev server ----

const DevServer = struct {
    listener_fd: c.fd_t,
    port: u16,
    root_dir: []u8,
    hello_json: []u8,
    mu: c.pthread_mutex_t = c.PTHREAD_MUTEX_INITIALIZER,
    ws_fds: std.ArrayListUnmanaged(c.fd_t) = .empty,
    stopping: bool = false,
    thread: ?std.Thread = null,
};

fn sendAll(fd: c.fd_t, data: []const u8) bool {
    var off: usize = 0;
    while (off < data.len) {
        const n = c.send(fd, data[off..].ptr, data.len - off, msg_nosignal);
        if (n < 0 and c.errno(n) == .INTR) continue;
        if (n <= 0) return false;
        off += @intCast(n);
    }
    return true;
}

fn sendWsTextFrame(fd: c.fd_t, text: []const u8) bool {
    var hdr: [10]u8 = undefined;
    hdr[0] = 0x81;
    var hdr_len: usize = 0;
    if (text.len <= 125) {
        hdr[1] = @intCast(text.len);
        hdr_len = 2;
    } else if (text.len <= 65535) {
        hdr[1] = 126;
        hdr[2] = @intCast((text.len >> 8) & 0xff);
        hdr[3] = @intCast(text.len & 0xff);
        hdr_len = 4;
    } else {
        hdr[1] = 127;
        const len64: u64 = @intCast(text.len);
        inline for (0..8) |i| {
            hdr[2 + i] = @intCast((len64 >> @intCast(56 - i * 8)) & 0xff);
        }
        hdr_len = 10;
    }
    return sendAll(fd, hdr[0..hdr_len]) and sendAll(fd, text);
}

fn getHeaderValue(raw: []const u8, target_lower: []const u8) ?[]const u8 {
    var lines = mem.splitSequence(u8, raw, "\r\n");
    _ = lines.next();
    while (lines.next()) |line| {
        if (line.len == 0) break;
        const colon = mem.findScalar(u8, line, ':') orelse continue;
        const key = mem.trim(u8, line[0..colon], " \t");
        if (std.ascii.eqlIgnoreCase(key, target_lower)) {
            return mem.trim(u8, line[colon + 1 ..], " \t");
        }
    }
    return null;
}

fn containsAsciiInsensitive(hay: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > hay.len) return false;
    var i: usize = 0;
    while (i + needle.len <= hay.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(hay[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn mimeTypeForPath(path: []const u8) []const u8 {
    if (mem.endsWith(u8, path, ".html") or mem.endsWith(u8, path, ".htm")) return "text/html; charset=utf-8";
    if (mem.endsWith(u8, path, ".mjs") or mem.endsWith(u8, path, ".js")) return "text/javascript; charset=utf-8";
    if (mem.endsWith(u8, path, ".wasm")) return "application/wasm";
    if (mem.endsWith(u8, path, ".css")) return "text/css; charset=utf-8";
    if (mem.endsWith(u8, path, ".json")) return "application/json; charset=utf-8";
    if (mem.endsWith(u8, path, ".svg")) return "image/svg+xml";
    if (mem.endsWith(u8, path, ".png")) return "image/png";
    if (mem.endsWith(u8, path, ".ico")) return "image/x-icon";
    if (mem.endsWith(u8, path, ".txt")) return "text/plain; charset=utf-8";
    return "application/octet-stream";
}

fn isSafeRelUrlPath(p: []const u8) bool {
    if (p.len == 0 or mem.findScalar(u8, p, 0) != null or mem.findScalar(u8, p, '\\') != null) return false;
    if (containsAsciiInsensitive(p, "%2e") or containsAsciiInsensitive(p, "%2f") or containsAsciiInsensitive(p, "%5c")) return false;
    var it = mem.splitScalar(u8, p, '/');
    while (it.next()) |seg| {
        if (mem.eql(u8, seg, "..")) return false;
    }
    return true;
}

fn sendSimpleHttp(fd: c.fd_t, status: []const u8, content_type: []const u8, body: []const u8, is_head: bool) void {
    var hdr_buf: [512]u8 = undefined;
    const hdr = std.fmt.bufPrint(&hdr_buf, "HTTP/1.1 {s}\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n", .{ status, content_type, body.len }) catch return;
    if (!sendAll(fd, hdr)) return;
    if (!is_head and body.len > 0) _ = sendAll(fd, body);
}

const HrFileStat = struct {
    mode: u32,
    size: usize,
};

fn statOpenFile(file_fd: c.fd_t) ?HrFileStat {
    if (comptime is_darwin) {
        var st: c.Stat = mem.zeroes(c.Stat);
        if (c.fstat(file_fd, &st) != 0) return null;
        return .{ .mode = @intCast(st.mode), .size = @intCast(@max(@as(i64, 0), st.size)) };
    } else {
        var sx: std.os.linux.Statx = undefined;
        const mask: std.os.linux.STATX = .{ .TYPE = true, .MODE = true, .SIZE = true };
        if (c.statx(file_fd, "", c.AT.EMPTY_PATH, mask, &sx) != 0) return null;
        return .{ .mode = @intCast(sx.mode), .size = @intCast(sx.size) };
    }
}

fn serveStaticFile(srv: *DevServer, fd: c.fd_t, url_path: []const u8, is_head: bool) void {
    const clean = if (mem.eql(u8, url_path, "/")) "index.html" else if (url_path.len > 0 and url_path[0] == '/') url_path[1..] else url_path;
    if (!isSafeRelUrlPath(clean)) {
        sendSimpleHttp(fd, "400 Bad Request", "text/plain; charset=utf-8", "bad path", is_head);
        return;
    }
    const full = std.fmt.allocPrintSentinel(gpa, "{s}/{s}", .{ srv.root_dir, clean }, 0) catch {
        sendSimpleHttp(fd, "500 Internal Server Error", "text/plain; charset=utf-8", "oom", is_head);
        return;
    };
    defer gpa.free(full);

    const file_fd = c.open(full.ptr, .{ .ACCMODE = .RDONLY }, @as(c.mode_t, 0));
    if (file_fd < 0) {
        sendSimpleHttp(fd, "404 Not Found", "text/plain; charset=utf-8", "not found", is_head);
        return;
    }
    defer _ = c.close(file_fd);

    const st = statOpenFile(file_fd) orelse {
        sendSimpleHttp(fd, "404 Not Found", "text/plain; charset=utf-8", "not found", is_head);
        return;
    };
    if ((st.mode & c.S.IFMT) != c.S.IFREG) {
        sendSimpleHttp(fd, "403 Forbidden", "text/plain; charset=utf-8", "forbidden", is_head);
        return;
    }
    const file_len = st.size;
    const mime = mimeTypeForPath(clean);
    var hdr_buf: [512]u8 = undefined;
    const hdr = std.fmt.bufPrint(&hdr_buf, "HTTP/1.1 200 OK\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n", .{ mime, file_len }) catch return;
    if (!sendAll(fd, hdr) or is_head) return;

    var buf: [16384]u8 = undefined;
    var remaining = file_len;
    while (remaining > 0) {
        const want = @min(buf.len, remaining);
        const n = c.read(file_fd, &buf, want);
        if (n < 0 and c.errno(n) == .INTR) continue;
        if (n <= 0) break;
        const got: usize = @intCast(n);
        if (!sendAll(fd, buf[0..got])) break;
        remaining -= got;
    }
}

fn handleWsUpgrade(srv: *DevServer, fd: c.fd_t, raw: []const u8) bool {
    const upgrade = getHeaderValue(raw, "upgrade") orelse {
        sendSimpleHttp(fd, "400 Bad Request", "text/plain; charset=utf-8", "missing Upgrade", false);
        return false;
    };
    const conn = getHeaderValue(raw, "connection") orelse {
        sendSimpleHttp(fd, "400 Bad Request", "text/plain; charset=utf-8", "missing Connection", false);
        return false;
    };
    const ver = getHeaderValue(raw, "sec-websocket-version") orelse {
        sendSimpleHttp(fd, "426 Upgrade Required", "text/plain; charset=utf-8", "need Sec-WebSocket-Version: 13", false);
        return false;
    };
    const key = getHeaderValue(raw, "sec-websocket-key") orelse {
        sendSimpleHttp(fd, "400 Bad Request", "text/plain; charset=utf-8", "missing Sec-WebSocket-Key", false);
        return false;
    };
    if (!std.ascii.eqlIgnoreCase(upgrade, "websocket") or !containsAsciiInsensitive(conn, "upgrade") or !mem.eql(u8, ver, "13")) {
        sendSimpleHttp(fd, "400 Bad Request", "text/plain; charset=utf-8", "invalid WebSocket upgrade", false);
        return false;
    }
    var sha = std.crypto.hash.Sha1.init(.{});
    sha.update(key);
    sha.update("258EAFA5-E914-47DA-95CA-C5AB0DC85B11");
    var digest: [20]u8 = undefined;
    sha.final(&digest);
    var accept_buf: [32]u8 = undefined;
    const accept = std.base64.standard.Encoder.encode(&accept_buf, &digest);

    var resp_buf: [256]u8 = undefined;
    const resp = std.fmt.bufPrint(&resp_buf, "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {s}\r\n\r\n", .{accept}) catch return false;
    if (!sendAll(fd, resp)) return false;

    _ = c.pthread_mutex_lock(&srv.mu);
    defer _ = c.pthread_mutex_unlock(&srv.mu);
    if (srv.stopping) return false;
    if (srv.hello_json.len > 0) {
        if (!sendWsTextFrame(fd, srv.hello_json)) return false;
    }
    srv.ws_fds.append(gpa, fd) catch return false;
    return true;
}

fn serverLoop(srv: *DevServer) void {
    while (true) {
        const client = c.accept(srv.listener_fd, null, null);
        if (client < 0) {
            const err = c.errno(client);
            _ = c.pthread_mutex_lock(&srv.mu);
            const stop = srv.stopping;
            _ = c.pthread_mutex_unlock(&srv.mu);
            if (stop or err == .BADF or err == .INVAL) break;
            if (err == .INTR or err == .CONNABORTED) continue;
            break;
        }
        const timeout: c.timeval = .{ .sec = 5, .usec = 0 };
        _ = c.setsockopt(client, c.SOL.SOCKET, so_rcvtimeo, &timeout, @sizeOf(c.timeval));
        _ = c.setsockopt(client, c.SOL.SOCKET, so_sndtimeo, &timeout, @sizeOf(c.timeval));
        if (@hasDecl(c.SO, "NOSIGPIPE")) {
            const on: c_int = 1;
            _ = c.setsockopt(client, c.SOL.SOCKET, c.SO.NOSIGPIPE, &on, @sizeOf(c_int));
        }

        var req_buf: [16384]u8 = undefined;
        var len: usize = 0;
        var header_done = false;
        while (len < req_buf.len - 1) {
            const n = c.recv(client, req_buf[len..].ptr, req_buf.len - 1 - len, 0);
            if (n < 0 and c.errno(n) == .INTR) continue;
            if (n <= 0) break;
            const got: usize = @intCast(n);
            if (mem.findScalar(u8, req_buf[len .. len + got], 0) != null) break;
            const scan = if (len > 3) len - 3 else 0;
            len += got;
            if (mem.find(u8, req_buf[scan..len], "\r\n\r\n") != null) {
                header_done = true;
                break;
            }
        }
        if (!header_done) {
            _ = c.close(client);
            continue;
        }
        const raw = req_buf[0..len];
        const line_end = mem.find(u8, raw, "\r\n") orelse {
            _ = c.close(client);
            continue;
        };
        var parts = mem.splitScalar(u8, raw[0..line_end], ' ');
        const method = parts.next() orelse "";
        const target = parts.next() orelse "/";
        const q_pos = mem.findScalar(u8, target, '?') orelse target.len;
        const url_path = target[0..q_pos];

        if (mem.eql(u8, url_path, "/__tky_hmr")) {
            if (!handleWsUpgrade(srv, client, raw)) {
                _ = c.close(client);
            }
            continue;
        }
        if (mem.eql(u8, method, "GET")) {
            serveStaticFile(srv, client, url_path, false);
        } else if (mem.eql(u8, method, "HEAD")) {
            serveStaticFile(srv, client, url_path, true);
        } else {
            sendSimpleHttp(client, "405 Method Not Allowed", "text/plain; charset=utf-8", "method not allowed", false);
        }
        _ = c.close(client);
    }
}

fn listenLoopback(host: [*:0]const u8, port: i64) struct { fd: c.fd_t, port: u16 } {
    var svc_buf: [16]u8 = undefined;
    const svc = std.fmt.bufPrintSentinel(&svc_buf, "{d}", .{port}, 0) catch return .{ .fd = -1, .port = 0 };
    var hints: c.addrinfo = mem.zeroes(c.addrinfo);
    hints.family = c.AF.UNSPEC;
    hints.socktype = c.SOCK.STREAM;
    var addrs: ?*c.addrinfo = null;
    if (@intFromEnum(c.getaddrinfo(host, svc.ptr, &hints, &addrs)) != 0) return .{ .fd = -1, .port = 0 };
    const head = addrs orelse return .{ .fd = -1, .port = 0 };
    defer c.freeaddrinfo(head);

    var cur: ?*c.addrinfo = head;
    while (cur) |a| : (cur = a.next) {
        const sa = a.addr orelse continue;
        const fd = c.socket(@intCast(a.family), @intCast(a.socktype), @intCast(a.protocol));
        if (fd < 0) continue;
        const on: c_int = 1;
        _ = c.setsockopt(fd, c.SOL.SOCKET, c.SO.REUSEADDR, &on, @sizeOf(c_int));
        if (c.bind(fd, sa, a.addrlen) == 0 and c.listen(fd, 64) == 0) {
            var bound: c.sockaddr.storage = mem.zeroes(c.sockaddr.storage);
            var blen: c.socklen_t = @sizeOf(c.sockaddr.storage);
            var bound_port: u16 = 0;
            if (c.getsockname(fd, @ptrCast(&bound), &blen) == 0) {
                if (bound.family == c.AF.INET) {
                    const sin: *const c.sockaddr.in = @ptrCast(@alignCast(&bound));
                    bound_port = mem.bigToNative(u16, sin.port);
                } else if (bound.family == c.AF.INET6) {
                    const sin6: *const c.sockaddr.in6 = @ptrCast(@alignCast(&bound));
                    bound_port = mem.bigToNative(u16, sin6.port);
                }
            }
            return .{ .fd = fd, .port = bound_port };
        }
        _ = c.close(fd);
    }
    return .{ .fd = -1, .port = 0 };
}

pub export fn tky_hr_server_start(host: ?[*:0]const u8, port: i64, root_dir: ?[*:0]const u8, hello_json: ?[*:0]const u8) callconv(.c) i64 {
    if (host == null or root_dir == null or port < 0 or port > 65535) return 0;
    const bound = listenLoopback(host.?, port);
    if (bound.fd < 0) return 0;
    const root_copy = gpa.dupe(u8, mem.span(root_dir.?)) catch {
        _ = c.close(bound.fd);
        return 0;
    };
    const hello_slice = if (hello_json) |h| mem.span(h) else "";
    const hello_copy = gpa.dupe(u8, hello_slice) catch {
        gpa.free(root_copy);
        _ = c.close(bound.fd);
        return 0;
    };
    const srv = gpa.create(DevServer) catch {
        gpa.free(hello_copy);
        gpa.free(root_copy);
        _ = c.close(bound.fd);
        return 0;
    };
    srv.* = .{
        .listener_fd = bound.fd,
        .port = bound.port,
        .root_dir = root_copy,
        .hello_json = hello_copy,
    };
    srv.thread = std.Thread.spawn(.{}, serverLoop, .{srv}) catch {
        _ = c.close(bound.fd);
        gpa.free(hello_copy);
        gpa.free(root_copy);
        gpa.destroy(srv);
        return 0;
    };
    return @intCast(@intFromPtr(srv));
}

pub export fn tky_hr_server_port(handle: i64) callconv(.c) i64 {
    if (handle == 0) return -1;
    const srv: *DevServer = @ptrFromInt(@as(usize, @intCast(handle)));
    return srv.port;
}

pub export fn tky_hr_server_broadcast(handle: i64, text_json: ?[*:0]const u8) callconv(.c) i64 {
    if (handle == 0 or text_json == null) return 0;
    const srv: *DevServer = @ptrFromInt(@as(usize, @intCast(handle)));
    const payload = mem.span(text_json.?);
    _ = c.pthread_mutex_lock(&srv.mu);
    defer _ = c.pthread_mutex_unlock(&srv.mu);
    var sent: i64 = 0;
    var i: usize = 0;
    while (i < srv.ws_fds.items.len) {
        const fd = srv.ws_fds.items[i];
        if (sendWsTextFrame(fd, payload)) {
            sent += 1;
            i += 1;
        } else {
            _ = c.close(fd);
            _ = srv.ws_fds.swapRemove(i);
        }
    }
    return sent;
}

pub export fn tky_hr_server_ws_count(handle: i64) callconv(.c) i64 {
    if (handle == 0) return 0;
    const srv: *DevServer = @ptrFromInt(@as(usize, @intCast(handle)));
    _ = c.pthread_mutex_lock(&srv.mu);
    defer _ = c.pthread_mutex_unlock(&srv.mu);
    return @intCast(srv.ws_fds.items.len);
}

pub export fn tky_hr_server_stop(handle: i64) callconv(.c) void {
    if (handle == 0) return;
    const srv: *DevServer = @ptrFromInt(@as(usize, @intCast(handle)));
    _ = c.pthread_mutex_lock(&srv.mu);
    srv.stopping = true;
    const lfd = srv.listener_fd;
    srv.listener_fd = -1;
    for (srv.ws_fds.items) |fd| {
        _ = c.shutdown(fd, c.SHUT.RDWR);
        _ = c.close(fd);
    }
    srv.ws_fds.deinit(gpa);
    srv.ws_fds = .empty;
    _ = c.pthread_mutex_unlock(&srv.mu);
    if (lfd >= 0) {
        _ = c.shutdown(lfd, c.SHUT.RDWR);
        _ = c.close(lfd);
    }
    if (srv.thread) |th| {
        th.join();
        srv.thread = null;
    }
    gpa.free(srv.hello_json);
    gpa.free(srv.root_dir);
    gpa.destroy(srv);
}
