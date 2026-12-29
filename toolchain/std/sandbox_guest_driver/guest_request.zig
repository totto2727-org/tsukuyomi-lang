const std = @import("std");
const guest_sys = @import("guest_sys.zig");
const c = guest_sys.c;
const linux = guest_sys.linux;
const mem = guest_sys.mem;
const math = guest_sys.math;
const json = guest_sys.json;
const Allocator = guest_sys.Allocator;
const is_linux = guest_sys.is_linux;
const GUEST_MAX_JSON_DEPTH = guest_sys.GUEST_MAX_JSON_DEPTH;
const GuestTermios = guest_sys.GuestTermios;
const cfgetispeed = guest_sys.cfgetispeed;
const cfgetospeed = guest_sys.cfgetospeed;
const writeJsonStr = guest_sys.writeJsonStr;
const writeJsonBytes = guest_sys.writeJsonBytes;

// ============================================================================
// 3. Strict RFC 8259 JSON Validation & Parsing (via std.json)
// ============================================================================

pub fn validateJsonDepth(alloc: Allocator, raw: []const u8, max_depth: usize) !void {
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

pub fn parseStrictJson(alloc: Allocator, raw: []const u8, err_buf: []u8) ?json.Parsed(json.Value) {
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

pub fn writeErrBuf(buf: []u8, comptime fmt: []const u8, args: anytype) []const u8 {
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

pub fn parseJsonByteArray(alloc: Allocator, opt_v: ?json.Value, require_nonempty: bool, err_buf: []u8) ?[]u8 {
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

pub fn parseJsonDim(opt_v: ?json.Value, name: []const u8, err_buf: []u8) ?u16 {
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

pub fn parseJsonTimeout(opt_v: ?json.Value, name: []const u8, max_sec: f64, enforce_max: bool, err_buf: []u8) ?f64 {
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

pub fn hasNul(s: []const u8) bool {
    return mem.findScalar(u8, s, 0) != null;
}

// ============================================================================
// 5. Normalized Termios Snapshot & JSON Encoding
// ============================================================================

pub fn captureTermios(fd: c.fd_t, out: *GuestTermios) bool {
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

pub fn termiosEq(a: *const GuestTermios, b: *const GuestTermios) bool {
    return a.iflag == b.iflag and a.oflag == b.oflag and a.cflag == b.cflag and
        a.lflag == b.lflag and a.ispeed == b.ispeed and a.ospeed == b.ospeed and
        mem.eql(u8, &a.cc, &b.cc);
}

pub fn writeTermiosJson(w: *std.Io.Writer, t: *const GuestTermios) !void {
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

    pub fn deinit(self: *StartReq, alloc: Allocator) void {
        if (self.dir) |d| alloc.free(d);
        for (self.argv[0..self.argv_filled]) |a| alloc.free(a);
        if (self.argv.len > 0) alloc.free(self.argv);
        if (self.argv_store.len > 0) alloc.free(self.argv_store);
        if (self.input.len > 0) alloc.free(self.input);
        self.* = .{};
    }
};

pub fn parseStartReq(alloc: Allocator, raw: []const u8, expect_dir: bool, err_buf: []u8) ?StartReq {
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

pub fn serializeServeReq(w: *std.Io.Writer, req: *const StartReq, dir: []const u8) !void {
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
