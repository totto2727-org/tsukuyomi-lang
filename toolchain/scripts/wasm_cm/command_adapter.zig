//! Freestanding wasm32 WASI Preview 2 command adapter.
//! Canonical ABI result areas are aligned for their largest payload.
//! Every list returned by WASI belongs to the caller and is released via `freeRaw`.
const std = @import("std");
const builtin = @import("builtin");
const mem = std.mem;

const is_wasm32 = builtin.cpu.arch == .wasm32;

// Keep the freestanding wasm32 binary free of std.debug panic formatting.
pub const panic = if (builtin.is_test)
    std.debug.FullPanic(std.debug.defaultPanic)
else
    std.debug.no_panic;

// Use a 4-byte slot on both wasm32 and 64-bit test hosts so every Canonical ABI
// extern struct keeps its exact wasm32 layout under `zig test`.
const WasmPtr = if (is_wasm32) ?[*]u8 else u32;

pub const Slice = extern struct {
    p: WasmPtr,
    n: u32,
};

pub const Val = extern struct {
    tag: u32,
    value: u64,
};

pub const Obj = extern struct {
    rc: i64,
    kind: u32,
    tag: u32,
    len: u32,
    cap: u32,
    data: WasmPtr,
};

pub const StreamErr = extern struct {
    code: u8,
    err: u32,
};

pub const Result = extern struct {
    tag: u32,
    payload: extern union {
        handle: u32,
        str: Slice,
        stream: StreamErr,
    },
};

pub const MkdirResult = extern struct {
    tag: u8,
    err_code: u8,
};

pub const Pair = extern struct {
    key: Slice,
    value: Slice,
};

pub const Mount = extern struct {
    fd: u32,
    name: Slice,
};

pub const Stat = extern struct {
    tag: u64,
    file_type: u64,
    links: u64,
    length: u64,
    access: [3]u64,
    modified: u64,
    sec: u64,
    nsec: u64,
    change: [3]u64,
};

pub const Entry = extern struct {
    tag: u32,
    present: u32,
    file_type: u32,
    name: Slice,
};

comptime {
    if (@sizeOf(Slice) != 8 or @offsetOf(Slice, "p") != 0 or @offsetOf(Slice, "n") != 4)
        @compileError("Slice ABI mismatch");
    if (@sizeOf(Val) != 16 or @offsetOf(Val, "tag") != 0 or @offsetOf(Val, "value") != 8)
        @compileError("Val ABI mismatch");
    if (@sizeOf(Obj) != 32 or @offsetOf(Obj, "rc") != 0 or @offsetOf(Obj, "kind") != 8 or
        @offsetOf(Obj, "tag") != 12 or @offsetOf(Obj, "len") != 16 or
        @offsetOf(Obj, "cap") != 20 or @offsetOf(Obj, "data") != 24)
        @compileError("Obj ABI mismatch");
    if (@sizeOf(StreamErr) != 8 or @offsetOf(StreamErr, "code") != 0 or @offsetOf(StreamErr, "err") != 4)
        @compileError("StreamErr ABI mismatch");
    if (@sizeOf(Result) != 12 or @offsetOf(Result, "tag") != 0 or @offsetOf(Result, "payload") != 4)
        @compileError("Result ABI mismatch");
    if (@offsetOf(Result, "payload") + @offsetOf(StreamErr, "err") != 8)
        @compileError("Result.stream.error offset mismatch");
    if (@sizeOf(MkdirResult) != 2 or @offsetOf(MkdirResult, "tag") != 0 or @offsetOf(MkdirResult, "err_code") != 1)
        @compileError("MkdirResult ABI mismatch");
    if (@sizeOf(Pair) != 16 or @offsetOf(Pair, "key") != 0 or @offsetOf(Pair, "value") != 8)
        @compileError("Pair ABI mismatch");
    if (@sizeOf(Mount) != 12 or @offsetOf(Mount, "fd") != 0 or @offsetOf(Mount, "name") != 4)
        @compileError("Mount ABI mismatch");
    if (@sizeOf(Stat) != 104 or @offsetOf(Stat, "file_type") != 8 or @offsetOf(Stat, "links") != 16 or
        @offsetOf(Stat, "length") != 24 or @offsetOf(Stat, "modified") != 56 or
        @offsetOf(Stat, "sec") != 64 or @offsetOf(Stat, "nsec") != 72)
        @compileError("Stat ABI mismatch");
    if (@sizeOf(Entry) != 20 or @offsetOf(Entry, "present") != 4 or @offsetOf(Entry, "file_type") != 8 or
        @offsetOf(Entry, "name") != 12)
        @compileError("Entry ABI mismatch");
}

/// Cross-check translated `command_adapter.h` layouts against our wasm32 ABI.
pub fn assertCAbi(comptime hdr: type) void {
    const checks = .{
        .{ Slice, hdr.WasmSlice },
        .{ Val, hdr.WasmVal },
        .{ Obj, hdr.WasmObj },
        .{ StreamErr, hdr.WasmStreamErr },
        .{ Result, hdr.WasmResult },
        .{ Pair, hdr.WasmPair },
        .{ Mount, hdr.WasmMount },
        .{ Stat, hdr.WasmStat },
        .{ Entry, hdr.WasmEntry },
    };
    inline for (checks) |pair| {
        if (@sizeOf(pair[0]) != @sizeOf(pair[1])) {
            @compileError("C ABI size mismatch for " ++ @typeName(pair[0]));
        }
    }
    if (@offsetOf(hdr.WasmObj, "data") != 24) @compileError("WasmObj.data offset mismatch");
    if (@offsetOf(hdr.WasmStat, "sec") != 64) @compileError("WasmStat.sec offset mismatch");
    if (@offsetOf(hdr.WasmEntry, "name") != 12) @compileError("WasmEntry.name offset mismatch");
    if (@offsetOf(hdr.WasmMount, "name") != 4) @compileError("WasmMount.name offset mismatch");
    if (@offsetOf(hdr.WasmPair, "value") != 8) @compileError("WasmPair.value offset mismatch");
}

const io_error_tag: u32 = 900002;
const obj_kind_string: u32 = 1;
const obj_kind_list: u32 = 5;
const obj_kind_error: u32 = 8;
const obj_kind_array: u32 = 19;
const obj_kind_mut_buf: u32 = 25;
const wasi_err_exist: u8 = 7;
const wasi_err_noent: u8 = 20;
const wasi_dir_type: u8 = 3;

fn checkedSize(n: u32, width: u32, base: u32) u32 {
    if (n > (0x7fff_ffff - base) / width) @trap();
    return n * width + base;
}

fn descriptorKind(t: u8) u32 {
    return switch (t) {
        6 => 1,
        3 => 2,
        5 => 3,
        0 => 0,
        else => 4,
    };
}

fn clampMtimeMs(sec: u64, nsec: u64) u64 {
    const max_i64: u64 = 0x7fff_ffff_ffff_ffff;
    if (sec > (max_i64 - 999) / 1000) return max_i64;
    return sec * 1000 + @as(u32, @truncate(nsec)) / 1_000_000;
}

fn hasInvalidPathSegment(path: []const u8) bool {
    if (path.len == 0) return true;
    var i: usize = 0;
    while (i < path.len) {
        const start = i;
        while (i < path.len and path[i] != '/') : (i += 1) {
            if (path[i] == 0) return true;
        }
        if (i - start == 2 and mem.eql(u8, path[start..i], "..")) return true;
        i += 1;
    }
    return false;
}

fn trimTrailingSlashes(s: []const u8) []const u8 {
    var end = s.len;
    while (end > 1 and s[end - 1] == '/') : (end -= 1) {}
    return s[0..end];
}

fn matchAbsoluteMount(path: []const u8, mount_name: []const u8, best_so_far: usize) ?usize {
    const m = trimTrailingSlashes(mount_name);
    if (m.len <= best_so_far or m.len > path.len) return null;
    if (!mem.eql(u8, m, path[0..m.len])) return null;
    if (path.len == m.len or m.len == 1 or path[m.len] == '/') return m.len;
    return null;
}

const ParentSplit = struct {
    dir: []const u8,
    base: []const u8,
};

fn splitParent(rel: []const u8) ?ParentSplit {
    var cut = rel.len;
    while (cut > 0 and rel[cut - 1] != '/') : (cut -= 1) {}
    if (cut == rel.len) return null;
    const base = rel[cut..];
    if (base.len == 1 and base[0] == '.') return null;
    const dir = if (cut > 0) rel[0 .. cut - 1] else ".";
    return .{ .dir = dir, .base = base };
}

fn formatLeakMessage(buf: *[64]u8, live_in: u64) []const u8 {
    const prefix = "PERCEUS RC LEAK live_allocations=";
    @memcpy(buf[0..prefix.len], prefix);
    var digits: [20]u8 = undefined;
    var k: usize = 0;
    var v = live_in;
    while (true) {
        digits[k] = @intCast('0' + (v % 10));
        k += 1;
        v /= 10;
        if (v == 0) break;
    }
    var i: usize = prefix.len;
    while (k > 0) {
        k -= 1;
        buf[i] = digits[k];
        i += 1;
    }
    return buf[0..i];
}

// All WASI imports and exported symbols live behind `if (is_wasm32)` so host
// `zig test` can exercise the layout assertions and pure helpers without WASI.
const wasm_impl = struct {
    // Shared prelude allocator imports
    extern "env" fn allocRaw(size: u32, alignment: u32) callconv(.c) ?[*]u8;
    extern "env" fn freeRaw(ptr: ?[*]u8) callconv(.c) void;
    extern "env" fn allocObj(size: u32, alignment: u32, kind: u32, tag: u32) callconv(.c) *Obj;

    // WASI Preview 2 imports
    extern "wasi:cli/environment@0.2.0" fn @"get-arguments"(out: *Slice) callconv(.c) void;
    extern "wasi:cli/environment@0.2.0" fn @"get-environment"(out: *Slice) callconv(.c) void;
    extern "wasi:cli/environment@0.2.0" fn @"initial-cwd"(out: *Result) callconv(.c) void;
    extern "wasi:cli/stdin@0.2.0" fn @"get-stdin"() callconv(.c) u32;
    extern "wasi:cli/stdout@0.2.0" fn @"get-stdout"() callconv(.c) u32;
    extern "wasi:cli/stderr@0.2.0" fn @"get-stderr"() callconv(.c) u32;
    extern "wasi:cli/terminal-stdin@0.2.0" fn @"get-terminal-stdin"(out: *Result) callconv(.c) void;
    extern "wasi:cli/terminal-stdout@0.2.0" fn @"get-terminal-stdout"(out: *Result) callconv(.c) void;
    extern "wasi:cli/terminal-stderr@0.2.0" fn @"get-terminal-stderr"(out: *Result) callconv(.c) void;
    extern "wasi:cli/terminal-input@0.2.0" fn @"[resource-drop]terminal-input"(h: u32) callconv(.c) void;
    extern "wasi:cli/terminal-output@0.2.0" fn @"[resource-drop]terminal-output"(h: u32) callconv(.c) void;
    extern "wasi:io/error@0.2.0" fn @"[resource-drop]error"(h: u32) callconv(.c) void;
    extern "wasi:io/streams@0.2.0" fn @"[resource-drop]input-stream"(h: u32) callconv(.c) void;
    extern "wasi:io/streams@0.2.0" fn @"[resource-drop]output-stream"(h: u32) callconv(.c) void;
    extern "wasi:io/streams@0.2.0" fn @"[method]input-stream.blocking-read"(h: u32, len: u64, out: *Result) callconv(.c) void;
    extern "wasi:io/streams@0.2.0" fn @"[method]output-stream.blocking-write-and-flush"(h: u32, ptr: [*]const u8, len: u32, out: *Result) callconv(.c) void;
    extern "wasi:clocks/monotonic-clock@0.2.0" fn now() callconv(.c) u64;
    extern "wasi:clocks/monotonic-clock@0.2.0" fn @"subscribe-duration"(ns: u64) callconv(.c) u32;
    extern "wasi:io/poll@0.2.0" fn @"[method]pollable.block"(h: u32) callconv(.c) void;
    extern "wasi:io/poll@0.2.0" fn @"[resource-drop]pollable"(h: u32) callconv(.c) void;
    extern "wasi:random/random@0.2.0" fn @"get-random-bytes"(len: u64, out: *Slice) callconv(.c) void;
    extern "wasi:filesystem/preopens@0.2.0" fn @"get-directories"(out: *Slice) callconv(.c) void;
    extern "wasi:filesystem/types@0.2.0" fn @"[method]descriptor.open-at"(fd: u32, path_flags: u32, path: [*]const u8, path_len: u32, open_flags: u32, flags: u32, out: *Result) callconv(.c) void;
    extern "wasi:filesystem/types@0.2.0" fn @"[method]descriptor.stat-at"(fd: u32, path_flags: u32, path: [*]const u8, path_len: u32, out: *Stat) callconv(.c) void;
    extern "wasi:filesystem/types@0.2.0" fn @"[method]descriptor.read-via-stream"(fd: u32, offset: u64, out: *Result) callconv(.c) void;
    extern "wasi:filesystem/types@0.2.0" fn @"[method]descriptor.write-via-stream"(fd: u32, offset: u64, out: *Result) callconv(.c) void;
    extern "wasi:filesystem/types@0.2.0" fn @"[method]descriptor.append-via-stream"(fd: u32, out: *Result) callconv(.c) void;
    extern "wasi:filesystem/types@0.2.0" fn @"[method]descriptor.read-directory"(fd: u32, out: *Result) callconv(.c) void;
    extern "wasi:filesystem/types@0.2.0" fn @"[method]descriptor.create-directory-at"(fd: u32, path: [*]const u8, path_len: u32, out: *Result) callconv(.c) void;
    extern "wasi:filesystem/types@0.2.0" fn @"[method]descriptor.remove-directory-at"(fd: u32, path: [*]const u8, path_len: u32, out: *Result) callconv(.c) void;
    extern "wasi:filesystem/types@0.2.0" fn @"[method]descriptor.unlink-file-at"(fd: u32, path: [*]const u8, path_len: u32, out: *Result) callconv(.c) void;
    extern "wasi:filesystem/types@0.2.0" fn @"[method]descriptor.rename-at"(old_fd: u32, old_path: [*]const u8, old_len: u32, new_fd: u32, new_path: [*]const u8, new_len: u32, out: *Result) callconv(.c) void;
    extern "wasi:filesystem/types@0.2.0" fn @"[method]descriptor.readlink-at"(fd: u32, path: [*]const u8, path_len: u32, out: *Result) callconv(.c) void;
    extern "wasi:filesystem/types@0.2.0" fn @"[method]directory-entry-stream.read-directory-entry"(h: u32, out: *Entry) callconv(.c) void;
    extern "wasi:filesystem/types@0.2.0" fn @"[resource-drop]descriptor"(h: u32) callconv(.c) void;
    extern "wasi:filesystem/types@0.2.0" fn @"[resource-drop]directory-entry-stream"(h: u32) callconv(.c) void;

    const dropError = @"[resource-drop]error";
    const dropInput = @"[resource-drop]input-stream";
    const dropOutput = @"[resource-drop]output-stream";
    const dropTi = @"[resource-drop]terminal-input";
    const dropTo = @"[resource-drop]terminal-output";
    const dropPoll = @"[resource-drop]pollable";
    const closeFd = @"[resource-drop]descriptor";
    const closeDir = @"[resource-drop]directory-entry-stream";
    const readStream = @"[method]input-stream.blocking-read";
    const writeStream = @"[method]output-stream.blocking-write-and-flush";
    const blockPoll = @"[method]pollable.block";
    const openAt = @"[method]descriptor.open-at";
    const statAt = @"[method]descriptor.stat-at";
    const readerStream = @"[method]descriptor.read-via-stream";
    const writerStream = @"[method]descriptor.write-via-stream";
    const appenderStream = @"[method]descriptor.append-via-stream";
    const readDir = @"[method]descriptor.read-directory";
    const mkdirAt = @"[method]descriptor.create-directory-at";
    const rmdirAt = @"[method]descriptor.remove-directory-at";
    const unlinkAt = @"[method]descriptor.unlink-file-at";
    const renameAt = @"[method]descriptor.rename-at";
    const readlinkAt = @"[method]descriptor.readlink-at";
    const nextEntry = @"[method]directory-entry-stream.read-directory-entry";

    const Buf = struct {
        p: ?[*]u8 = null,
        n: u32 = 0,
        cap: u32 = 0,

        fn append(self: *Buf, bytes: []const u8) void {
            const len_u32: u32 = @intCast(bytes.len);
            const total = checkedSize(len_u32, 1, self.n);
            if (total > self.cap) {
                const new_cap: u32 = if (total < 1024) 1024 else if (total < 0x4000_0000) total * 2 else total;
                const q = allocRaw(new_cap, 8) orelse @trap();
                if (self.p) |old| {
                    if (self.n > 0) @memcpy(q[0..self.n], old[0..self.n]);
                    freeRaw(old);
                }
                self.p = q;
                self.cap = new_cap;
            }
            if (len_u32 > 0) {
                @memcpy(self.p.?[self.n..total], bytes);
            }
            self.n = total;
        }

        fn slice(self: *const Buf) []const u8 {
            return if (self.p) |ptr| ptr[0..self.n] else &.{};
        }

        fn deinit(self: *Buf) void {
            if (self.p) |ptr| freeRaw(ptr);
            self.* = .{};
        }
    };

    inline fn dispose(p: ?[*]u8) void {
        if (p) |ptr| freeRaw(ptr);
    }

    inline fn ref(o: *Obj) Val {
        return .{ .tag = 3, .value = @intFromPtr(o) };
    }

    inline fn sliceBytes(s: Slice) []const u8 {
        return if (s.p) |ptr| ptr[0..s.n] else &.{};
    }

    fn makeString(bytes: []const u8) *Obj {
        const n: u32 = @intCast(bytes.len);
        const o = allocObj(checkedSize(n, 1, 21), 8, obj_kind_string, 0);
        o.len = n;
        if (n > 0) {
            const dst: [*]u8 = @as([*]u8, @ptrCast(o)) + 20;
            @memcpy(dst[0..n], bytes);
        }
        return o;
    }

    fn makeArray(n: u32, kind: u32) *Obj {
        const o = allocObj(32, 8, kind, 0);
        o.len = n;
        o.cap = n;
        const elem_w: u32 = if (kind == obj_kind_array) 16 else 1;
        o.data = if (n > 0) allocRaw(checkedSize(n, elem_w, 0), 8) else null;
        return o;
    }

    fn makeBox(n: u32, kind: u32, tag: u32) *Obj {
        const o = allocObj(checkedSize(n, 16, 24), 8, kind, tag);
        o.len = n;
        return o;
    }

    fn objFields(o: *Obj) [*]Val {
        return if (o.kind == obj_kind_array)
            @ptrCast(@alignCast(o.data.?))
        else
            @ptrCast(@alignCast(@as([*]u8, @ptrCast(o)) + 24));
    }

    fn failMsg(out: *Val, msg: []const u8) i32 {
        const o = makeBox(1, obj_kind_error, io_error_tag);
        objFields(o)[0] = ref(makeString(msg));
        out.* = ref(o);
        return 1;
    }

    fn pathError(out: *Val, path: []const u8) i32 {
        var b: Buf = .{};
        defer b.deinit();
        b.append("WASI filesystem: ");
        b.append(path);
        return failMsg(out, b.slice());
    }

    var exit_code: u32 = 0;
    var failed: bool = false;
    var has_in: bool = false;
    var stdin_fd: u32 = 0;
    var start_ns: u64 = 0;
    var mounts: ?[*]Mount = null;
    var mount_count: u32 = 0;
    var fs_ready: bool = false;
    var working: Result = mem.zeroes(Result);

    fn writeAll(fd: u32, bytes: []const u8) bool {
        var off: usize = 0;
        while (off < bytes.len) {
            const k: u32 = @intCast(@min(bytes.len - off, 4096));
            var r = mem.zeroes(Result);
            writeStream(fd, bytes[off..].ptr, k, &r);
            if (@as(u8, @truncate(r.tag)) != 0) {
                if (r.payload.stream.code == 0) dropError(r.payload.stream.err);
                return true;
            }
            off += k;
        }
        return false;
    }

    fn printBytes(fd: u32, bytes: []const u8, newline: bool) void {
        failed = failed or writeAll(fd, bytes);
        if (newline) failed = failed or writeAll(fd, "\n");
        dropOutput(fd);
    }

    fn getInput() u32 {
        if (!has_in) {
            stdin_fd = @"get-stdin"();
            has_in = true;
        }
        return stdin_fd;
    }

    fn readAll(fd: u32, count: i64, line: bool, as_bytes: bool, out: *Val) i32 {
        var b: Buf = .{};
        var err = false;
        while (count < 0 or @as(i64, b.n) < count) {
            var r = mem.zeroes(Result);
            const n: u32 = if (line)
                1
            else if (count < 0 or count - @as(i64, b.n) > 65536)
                65536
            else
                @intCast(count - @as(i64, b.n));
            readStream(fd, n, &r);
            if (@as(u8, @truncate(r.tag)) != 0) {
                if (r.payload.stream.code == 0) {
                    dropError(r.payload.stream.err);
                    err = true;
                } else if (count >= 0) {
                    err = true;
                }
                break;
            }
            b.append(sliceBytes(r.payload.str));
            dispose(r.payload.str.p);
            if (line and b.n > 0 and b.p.?[b.n - 1] == '\n') break;
        }
        if (err) {
            b.deinit();
            return failMsg(out, "WASI stream read failed or unexpected EOF");
        }
        if (as_bytes) {
            const o = makeArray(0, obj_kind_mut_buf);
            o.data = b.p;
            o.len = b.n;
            o.cap = b.cap;
            out.* = ref(o);
        } else {
            out.* = ref(makeString(b.slice()));
            b.deinit();
        }
        return 0;
    }

    fn freeEnv(s: Slice) void {
        if (s.p) |ptr| {
            const items: [*]Pair = @ptrCast(@alignCast(ptr));
            for (0..s.n) |i| {
                dispose(items[i].key.p);
                dispose(items[i].value.p);
            }
            freeRaw(ptr);
        }
    }

    fn initFs() void {
        if (fs_ready) return;
        var a = mem.zeroes(Slice);
        @"get-directories"(&a);
        mounts = if (a.p) |ptr| @ptrCast(@alignCast(ptr)) else null;
        mount_count = a.n;
        @"initial-cwd"(&working);
        fs_ready = true;
    }

    const Resolved = struct {
        fd: u32,
        name: []const u8,
    };

    fn resolve(path: []const u8) ?Resolved {
        initFs();
        if (hasInvalidPathSegment(path)) return null;
        const ms = if (mounts) |ptr| ptr[0..mount_count] else &.{};
        var best: usize = 0;
        var idx: usize = ms.len;
        if (path[0] == '/') {
            for (ms, 0..) |m, i| {
                if (matchAbsoluteMount(path, sliceBytes(m.name), best)) |matched_len| {
                    idx = i;
                    best = matched_len;
                }
            }
            while (best < path.len and path[best] == '/') : (best += 1) {}
        } else {
            const has_cwd = @as(u8, @truncate(working.tag)) != 0;
            const cwd_slice = sliceBytes(working.payload.str);
            for (ms, 0..) |m, i| {
                const mname = sliceBytes(m.name);
                if (if (has_cwd) mem.eql(u8, mname, cwd_slice) else mem.eql(u8, mname, ".")) {
                    idx = i;
                    break;
                }
            }
            if (idx == ms.len and ms.len == 1 and !has_cwd) idx = 0;
        }
        if (idx == ms.len) return null;
        return .{
            .fd = ms[idx].fd,
            .name = if (best == path.len) "." else path[best..],
        };
    }

    fn metadata(path: []const u8, follow: u32) Stat {
        var s = mem.zeroes(Stat);
        s.tag = 1;
        if (resolve(path)) |m| {
            s.tag = 0;
            statAt(m.fd, follow, m.name.ptr, @intCast(m.name.len), &s);
        }
        return s;
    }

    fn statsObj(path: []const u8, follow: u32) *Obj {
        const s = metadata(path, follow);
        const o = makeArray(9, obj_kind_array);
        const mtime: u64 = if (@as(u8, @truncate(s.modified)) != 0) clampMtimeMs(s.sec, s.nsec) else 0;
        const values = [9]u64{ 1, descriptorKind(@truncate(s.file_type)), s.length, s.length, 0, 0, s.links, 0, mtime };
        const failed_tag = @as(u8, @truncate(s.tag)) != 0;
        for (values, 0..) |v, i| {
            objFields(o)[i] = .{ .tag = 1, .value = if (failed_tag) 0 else v };
        }
        return o;
    }

    fn fileIo(path: []const u8, data: []const u8, mode: u32, out: *Val) i32 {
        const m = resolve(path) orelse return pathError(out, path);
        var r = mem.zeroes(Result);
        const open_flags: u32 = if (mode < 2) 0 else if (mode == 2) 9 else 1;
        const desc_flags: u32 = if (mode < 2) 1 else 2;
        openAt(m.fd, 1, m.name.ptr, @intCast(m.name.len), open_flags, desc_flags, &r);
        if (@as(u8, @truncate(r.tag)) != 0) return pathError(out, path);
        const fd = r.payload.handle;
        if (mode < 2) {
            readerStream(fd, 0, &r);
        } else if (mode == 2) {
            writerStream(fd, 0, &r);
        } else {
            appenderStream(fd, &r);
        }
        var status: i32 = 0;
        if (@as(u8, @truncate(r.tag)) != 0) {
            status = pathError(out, path);
        } else if (mode < 2) {
            status = readAll(r.payload.handle, -1, false, mode == 1, out);
            dropInput(r.payload.handle);
        } else {
            if (writeAll(r.payload.handle, data)) {
                status = pathError(out, path);
            } else {
                out.* = .{ .tag = 0, .value = 0 };
            }
            dropOutput(r.payload.handle);
        }
        closeFd(fd);
        return status;
    }

    fn fileWriteBool(path: []const u8, data: []const u8, append_mode: bool) i32 {
        const m = resolve(path) orelse return 0;
        var r = mem.zeroes(Result);
        openAt(m.fd, 1, m.name.ptr, @intCast(m.name.len), if (append_mode) 1 else 9, 2, &r);
        if (@as(u8, @truncate(r.tag)) != 0) return 0;
        const fd = r.payload.handle;
        if (append_mode) appenderStream(fd, &r) else writerStream(fd, 0, &r);
        var ok: i32 = 0;
        if (@as(u8, @truncate(r.tag)) == 0) {
            ok = if (writeAll(r.payload.handle, data)) 0 else 1;
            dropOutput(r.payload.handle);
        }
        closeFd(fd);
        return ok;
    }

    fn listDir(path: []const u8, out: *Val, typed: bool) i32 {
        const m = resolve(path) orelse return pathError(out, path);
        var r = mem.zeroes(Result);
        openAt(m.fd, 1, m.name.ptr, @intCast(m.name.len), 2, 1, &r);
        if (@as(u8, @truncate(r.tag)) != 0) return pathError(out, path);
        const fd = r.payload.handle;
        readDir(fd, &r);
        if (@as(u8, @truncate(r.tag)) != 0) {
            closeFd(fd);
            return pathError(out, path);
        }
        var b: Buf = .{};
        var e = mem.zeroes(Entry);
        while (true) {
            nextEntry(r.payload.handle, &e);
            if (@as(u8, @truncate(e.tag)) != 0 or @as(u8, @truncate(e.present)) == 0) break;
            b.append(mem.asBytes(&e));
        }
        closeDir(r.payload.handle);
        closeFd(fd);
        const count = b.n / @sizeOf(Entry);
        const ok_obj: ?*Obj = if (@as(u8, @truncate(e.tag)) == 0)
            (if (typed) makeArray(count, obj_kind_array) else makeBox(count, obj_kind_list, 0))
        else
            null;
        const items: [*]Entry = if (b.p) |ptr| @ptrCast(@alignCast(ptr)) else undefined;
        for (0..count) |i| {
            const item = items[i];
            const s = sliceBytes(item.name);
            if (ok_obj) |o| {
                if (typed) {
                    var name: Buf = .{};
                    const t = [1]u8{@intCast('0' + descriptorKind(@truncate(item.file_type)))};
                    name.append(&t);
                    name.append(s);
                    objFields(o)[i] = ref(makeString(name.slice()));
                    name.deinit();
                } else {
                    objFields(o)[i] = ref(makeString(s));
                }
            }
            dispose(item.name.p);
        }
        b.deinit();
        const o = ok_obj orelse return pathError(out, path);
        out.* = ref(o);
        return 0;
    }

    fn resolveParent(path: []const u8) ?Resolved {
        const m = resolve(path) orelse return null;
        const sp = splitParent(m.name) orelse return null;
        var r = mem.zeroes(Result);
        openAt(m.fd, 0, sp.dir.ptr, @intCast(sp.dir.len), 2, 33, &r);
        if (@as(u8, @truncate(r.tag)) != 0) return null;
        return .{ .fd = r.payload.handle, .name = sp.base };
    }

    fn removeTree(parent_fd: u32, name: []const u8, depth: u32) bool {
        if (depth > 96) return true;
        var s = mem.zeroes(Stat);
        statAt(parent_fd, 0, name.ptr, @intCast(name.len), &s);
        if (@as(u8, @truncate(s.tag)) != 0) {
            return @as(u8, @truncate(s.file_type)) != wasi_err_noent;
        }
        var r = mem.zeroes(Result);
        if (@as(u8, @truncate(s.file_type)) != wasi_dir_type) {
            unlinkAt(parent_fd, name.ptr, @intCast(name.len), &r);
            return @as(u8, @truncate(r.tag)) != 0;
        }
        openAt(parent_fd, 0, name.ptr, @intCast(name.len), 2, 33, &r);
        if (@as(u8, @truncate(r.tag)) != 0) return true;
        const fd = r.payload.handle;
        readDir(fd, &r);
        var bad = @as(u8, @truncate(r.tag)) != 0;
        if (!bad) {
            var e = mem.zeroes(Entry);
            while (!bad) {
                nextEntry(r.payload.handle, &e);
                if (@as(u8, @truncate(e.tag)) != 0 or @as(u8, @truncate(e.present)) == 0) break;
                bad = removeTree(fd, sliceBytes(e.name), depth + 1);
                dispose(e.name.p);
            }
            bad = bad or @as(u8, @truncate(e.tag)) != 0;
            closeDir(r.payload.handle);
        }
        closeFd(fd);
        if (bad) return true;
        rmdirAt(parent_fd, name.ptr, @intCast(name.len), &r);
        return @as(u8, @truncate(r.tag)) != 0;
    }

    fn rejectMsg(comptime name: []const u8) noreturn {
        const msg = "WASI command unsupported: " ++ name;
        printBytes(@"get-stderr"(), msg, true);
        @trap();
    }

    fn io_println(p: [*]const u8, n: u32) callconv(.c) void {
        printBytes(@"get-stdout"(), p[0..n], true);
    }
    fn io_print(p: [*]const u8, n: u32) callconv(.c) void {
        printBytes(@"get-stdout"(), p[0..n], false);
    }
    fn io_eprintln(p: [*]const u8, n: u32) callconv(.c) void {
        printBytes(@"get-stderr"(), p[0..n], true);
    }
    fn io_write_stdout_bytes(o: *Obj) callconv(.c) void {
        const bytes: []const u8 = if (o.data) |ptr| ptr[0..o.len] else &.{};
        printBytes(@"get-stdout"(), bytes, false);
    }
    fn io_is_tty(fd: i64) callconv(.c) u32 {
        var r = mem.zeroes(Result);
        if (fd == 0) {
            @"get-terminal-stdin"(&r);
        } else if (fd == 1) {
            @"get-terminal-stdout"(&r);
        } else if (fd == 2) {
            @"get-terminal-stderr"(&r);
        } else return 0;
        if (@as(u8, @truncate(r.tag)) == 0) return 0;
        if (fd != 0) dropTo(r.payload.handle) else dropTi(r.payload.handle);
        return 1;
    }
    fn io_read_line(out: *Val) callconv(.c) i32 {
        return readAll(getInput(), -1, true, false, out);
    }
    fn io_read_bytes(n: i64, out: *Val) callconv(.c) i32 {
        if (n > 0x7fff_ffff) return failMsg(out, "read too large");
        return readAll(getInput(), if (n < 0) 0 else n, false, false, out);
    }
    fn io_read_stdin_bytes(out: *Val) callconv(.c) i32 {
        return readAll(getInput(), -1, false, true, out);
    }
    fn clock_now_ms() callconv(.c) u64 {
        const t = now();
        if (start_ns == 0) start_ns = t;
        return (t - start_ns) / 1_000_000;
    }
    fn clock_sleep_ms(_: u32, ms: i64) callconv(.c) void {
        if (ms <= 0) return;
        const u_ms: u64 = @intCast(ms);
        if (u_ms > std.math.maxInt(u64) / 1_000_000) @trap();
        const p = @"subscribe-duration"(u_ms * 1_000_000);
        blockPoll(p);
        dropPoll(p);
    }
    fn safepoint_yield(_: u32) callconv(.c) void {}
    fn sys_exit(code: i64) callconv(.c) i32 {
        exit_code = @truncate(@as(u64, @bitCast(code)));
        return 3;
    }
    fn proc_set_exit_code(code: i64) callconv(.c) void {
        exit_code = @truncate(@as(u64, @bitCast(code)));
    }
    fn sys_random_bytes(count: i64, out: *Val) callconv(.c) i32 {
        if (count < 0 or count > 16_777_216) return failMsg(out, "randomBytes count out of range");
        var s = mem.zeroes(Slice);
        @"get-random-bytes"(@intCast(count), &s);
        const o = makeArray(s.n, obj_kind_array);
        const bytes = sliceBytes(s);
        for (bytes, 0..) |b, i| objFields(o)[i] = .{ .tag = 1, .value = b };
        dispose(s.p);
        out.* = ref(o);
        return 0;
    }
    fn env_args() callconv(.c) *Obj {
        var s = mem.zeroes(Slice);
        @"get-arguments"(&s);
        const items: [*]Slice = if (s.p) |ptr| @ptrCast(@alignCast(ptr)) else undefined;
        const o = makeBox(if (s.n > 0) s.n - 1 else 0, obj_kind_list, 0);
        for (0..s.n) |i| {
            if (i > 0) objFields(o)[i - 1] = ref(makeString(sliceBytes(items[i])));
            dispose(items[i].p);
        }
        dispose(s.p);
        return o;
    }
    fn env_entries() callconv(.c) *Obj {
        var s = mem.zeroes(Slice);
        @"get-environment"(&s);
        const items: [*]Pair = if (s.p) |ptr| @ptrCast(@alignCast(ptr)) else undefined;
        const o = makeBox(s.n, obj_kind_list, 0);
        for (0..s.n) |i| {
            var b: Buf = .{};
            b.append(sliceBytes(items[i].key));
            b.append("=");
            b.append(sliceBytes(items[i].value));
            objFields(o)[i] = ref(makeString(b.slice()));
            b.deinit();
        }
        freeEnv(s);
        return o;
    }
    fn env_get_or(p: [*]const u8, n: u32, tag: u32, value: u64, out: *Val) callconv(.c) void {
        var s = mem.zeroes(Slice);
        @"get-environment"(&s);
        const items: [*]Pair = if (s.p) |ptr| @ptrCast(@alignCast(ptr)) else undefined;
        const needle = p[0..n];
        for (0..s.n) |i| {
            if (mem.eql(u8, needle, sliceBytes(items[i].key))) {
                out.* = ref(makeString(sliceBytes(items[i].value)));
                freeEnv(s);
                return;
            }
        }
        freeEnv(s);
        if (tag == 3 and value != 0) {
            const o: *Obj = @ptrFromInt(@as(usize, @truncate(value)));
            if (o.rc > 0) o.rc += 1;
        }
        out.* = .{ .tag = tag, .value = value };
    }
    fn fs_lstat(p: [*]const u8, n: u32) callconv(.c) *Obj {
        return statsObj(p[0..n], 0);
    }
    fn fs_stat(p: [*]const u8, n: u32) callconv(.c) *Obj {
        return statsObj(p[0..n], 1);
    }
    fn fs_is_dir(p: [*]const u8, n: u32) callconv(.c) i32 {
        const s = metadata(p[0..n], 1);
        return if (@as(u8, @truncate(s.tag)) == 0 and @as(u8, @truncate(s.file_type)) == wasi_dir_type) 1 else 0;
    }
    fn fs_exists(p: [*]const u8, n: u32) callconv(.c) i32 {
        return if (@as(u8, @truncate(metadata(p[0..n], 1).tag)) == 0) 1 else 0;
    }
    fn fs_read_file(p: [*]const u8, n: u32, out: *Val) callconv(.c) i32 {
        return fileIo(p[0..n], &.{}, 0, out);
    }
    fn fs_read_bytes(p: [*]const u8, n: u32, out: *Val) callconv(.c) i32 {
        return fileIo(p[0..n], &.{}, 1, out);
    }
    fn fs_write_file(p: [*]const u8, n: u32, data: [*]const u8, len: u32, out: *Val) callconv(.c) i32 {
        return fileIo(p[0..n], data[0..len], 2, out);
    }
    fn fs_write_bytes(p: [*]const u8, n: u32, o: ?*Obj) callconv(.c) i32 {
        const obj = o orelse return 0;
        const bytes: []const u8 = if (obj.data) |ptr| ptr[0..obj.len] else &.{};
        return fileWriteBool(p[0..n], bytes, false);
    }
    fn fs_write_buffer(p: [*]const u8, n: u32, o: *Obj, out: *Val) callconv(.c) i32 {
        const bytes: []const u8 = if (o.data) |ptr| ptr[0..o.len] else &.{};
        return fileIo(p[0..n], bytes, 2, out);
    }
    fn fs_append_bytes(p: [*]const u8, n: u32, o: ?*Obj) callconv(.c) i32 {
        const obj = o orelse return 0;
        const bytes: []const u8 = if (obj.data) |ptr| ptr[0..obj.len] else &.{};
        return fileWriteBool(p[0..n], bytes, true);
    }
    fn fs_readlink(p: [*]const u8, n: u32, out: *Val) callconv(.c) i32 {
        const path = p[0..n];
        const m = resolve(path) orelse return pathError(out, path);
        var r = mem.zeroes(Result);
        readlinkAt(m.fd, m.name.ptr, @intCast(m.name.len), &r);
        if (@as(u8, @truncate(r.tag)) != 0) return pathError(out, path);
        out.* = ref(makeString(sliceBytes(r.payload.str)));
        dispose(r.payload.str.p);
        return 0;
    }
    fn fs_mkdir_all(p: [*]const u8, n: u32, out: *Val) callconv(.c) i32 {
        const path = p[0..n];
        const m = resolve(path) orelse return pathError(out, path);
        var i: usize = 1;
        while (i <= m.name.len) : (i += 1) {
            if ((i == m.name.len or m.name[i] == '/') and m.name[i - 1] != '/') {
                var r = mem.zeroes(Result);
                mkdirAt(m.fd, m.name.ptr, @intCast(i), &r);
                if (@as(u8, @truncate(r.tag)) != 0) {
                    var s = mem.zeroes(Stat);
                    statAt(m.fd, 1, m.name.ptr, @intCast(i), &s);
                    if (@as(u8, @truncate(s.tag)) != 0 or @as(u8, @truncate(s.file_type)) != wasi_dir_type) {
                        return pathError(out, path);
                    }
                }
            }
        }
        out.* = .{ .tag = 0, .value = 0 };
        return 0;
    }
    fn fs_list_dir(p: [*]const u8, n: u32, out: *Val) callconv(.c) i32 {
        return listDir(p[0..n], out, false);
    }
    fn fs_list_dir_types(p: [*]const u8, n: u32, out: *Val) callconv(.c) i32 {
        return listDir(p[0..n], out, true);
    }
    fn cache_unlink(p: [*]const u8, n: u32) callconv(.c) i32 {
        const m = resolveParent(p[0..n]) orelse return 1;
        var r = mem.zeroes(Result);
        unlinkAt(m.fd, m.name.ptr, @intCast(m.name.len), &r);
        closeFd(m.fd);
        return @as(u8, @truncate(r.tag));
    }
    fn cache_rename(p: [*]const u8, n: u32, q: [*]const u8, k: u32) callconv(.c) i32 {
        const a = resolveParent(p[0..n]) orelse return 1;
        const b = resolveParent(q[0..k]) orelse {
            closeFd(a.fd);
            return 1;
        };
        var r = mem.zeroes(Result);
        renameAt(a.fd, a.name.ptr, @intCast(a.name.len), b.fd, b.name.ptr, @intCast(b.name.len), &r);
        closeFd(b.fd);
        closeFd(a.fd);
        return @as(u8, @truncate(r.tag));
    }
    fn fs_remove_all(p: [*]const u8, n: u32, out: *Val) callconv(.c) i32 {
        const path = p[0..n];
        const m = resolveParent(path) orelse return pathError(out, path);
        const bad = removeTree(m.fd, m.name, 0);
        closeFd(m.fd);
        if (bad) return pathError(out, path);
        out.* = .{ .tag = 0, .value = 0 };
        return 0;
    }
    fn fs_mkdtemp(p: [*]const u8, n: u32, out: *Val) callconv(.c) i32 {
        var prefix_len: usize = n;
        if (prefix_len >= 6 and mem.eql(u8, p[prefix_len - 6 .. prefix_len], "XXXXXX")) {
            prefix_len -= 6;
        }
        var b: Buf = .{};
        defer b.deinit();
        b.append(p[0..prefix_len]);
        b.append("000000000000");
        if (resolve(b.slice())) |m| {
            const hex = "0123456789abcdef";
            for (0..16) |_| {
                var s = mem.zeroes(Slice);
                @"get-random-bytes"(6, &s);
                const rbytes = sliceBytes(s);
                for (0..12) |j| {
                    const shift: u3 = if (j % 2 == 0) 0 else 4;
                    b.p.?[prefix_len + j] = hex[(rbytes[j / 2] >> shift) & 0xf];
                }
                dispose(s.p);
                var r = mem.zeroes(Result);
                mkdirAt(m.fd, m.name.ptr, @intCast(m.name.len), &r);
                if (@as(u8, @truncate(r.tag)) == 0) {
                    out.* = ref(makeString(b.slice()));
                    return 0;
                }
                const mr: *const MkdirResult = @ptrCast(&r);
                if (mr.err_code != wasi_err_exist) break;
            }
        }
        return pathError(out, p[0..prefix_len]);
    }
    fn finish(status: u32, live: u64) callconv(.c) i32 {
        if (has_in) {
            dropInput(stdin_fd);
            has_in = false;
        }
        if (fs_ready) {
            if (mounts) |ptr| {
                for (0..mount_count) |i| {
                    closeFd(ptr[i].fd);
                    dispose(ptr[i].name.p);
                }
                freeRaw(@ptrCast(ptr));
            }
            if (@as(u8, @truncate(working.tag)) != 0) dispose(working.payload.str.p);
            fs_ready = false;
        }
        if (live != 0) {
            var msg_buf: [64]u8 = undefined;
            printBytes(@"get-stderr"(), formatLeakMessage(&msg_buf, live), true);
            return 1;
        }
        return if (failed or exit_code != 0 or (status != 0 and status != 3)) 1 else 0;
    }

    // Unsupported native-only imports fail closed with an explicit diagnostic trap.
    fn fiber_fork(_: u32, _: u32, _: u32, _: u64, _: u32) callconv(.c) u32 {
        rejectMsg("fiber_fork");
    }
    fn fiber_join(_: u32, _: u32, _: u64, _: u32) callconv(.c) u32 {
        rejectMsg("fiber_join");
    }
    fn fiber_zip(_: u32, _: u32, _: u32, _: u64, _: u32, _: u64, _: u32) callconv(.c) u32 {
        rejectMsg("fiber_zip");
    }
    fn fiber_all(_: u32, _: u32, _: u32, _: u64, _: u32) callconv(.c) u32 {
        rejectMsg("fiber_all");
    }
    fn fiber_handle_drop(_: u32) callconv(.c) void {
        rejectMsg("fiber_handle_drop");
    }
    fn call_js_closure(_: u32, _: u32, _: u32, _: u32, _: u32, _: u32) callconv(.c) u32 {
        rejectMsg("call_js_closure");
    }
    fn assert_fail(_: u32, _: u32, _: u64, _: u32, _: u64) callconv(.c) void {
        rejectMsg("assert_fail");
    }
    fn fs_chmod(_: u32, _: u32, _: u64, _: u32) callconv(.c) u32 {
        rejectMsg("fs_chmod");
    }
    fn sys_umask() callconv(.c) u64 {
        rejectMsg("sys_umask");
    }
    fn sys_uid() callconv(.c) u64 {
        rejectMsg("sys_uid");
    }
    fn proc_run(_: u32, _: u32, _: u32, _: u32) callconv(.c) u32 {
        rejectMsg("proc_run");
    }
    fn proc_capture(_: u32, _: u32, _: u32, _: u32) callconv(.c) u32 {
        rejectMsg("proc_capture");
    }
    fn fiber_race(_: u32, _: u32, _: u32, _: u64, _: u32, _: u64, _: u32) callconv(.c) u32 {
        rejectMsg("fiber_race");
    }
    fn clock_timeout(_: u32, _: u32, _: u64, _: u32, _: u64, _: u32) callconv(.c) u32 {
        rejectMsg("clock_timeout");
    }
    fn sync_handle_drop(_: u32, _: u32) callconv(.c) void {
        rejectMsg("sync_handle_drop");
    }
    fn deferred_make() callconv(.c) u32 {
        rejectMsg("deferred_make");
    }
    fn deferred_succeed(_: u32, _: u32, _: u64) callconv(.c) u32 {
        rejectMsg("deferred_succeed");
    }
    fn deferred_await(_: u32, _: u32, _: u32) callconv(.c) u32 {
        rejectMsg("deferred_await");
    }
    fn queue_bounded(_: u64) callconv(.c) u32 {
        rejectMsg("queue_bounded");
    }
    fn queue_unbounded() callconv(.c) u32 {
        rejectMsg("queue_unbounded");
    }
    fn queue_offer(_: u32, _: u32, _: u32, _: u64) callconv(.c) u32 {
        rejectMsg("queue_offer");
    }
    fn queue_take(_: u32, _: u32, _: u32) callconv(.c) u32 {
        rejectMsg("queue_take");
    }
    fn queue_size(_: u32) callconv(.c) u64 {
        rejectMsg("queue_size");
    }
    fn semaphore_make(_: u64) callconv(.c) u32 {
        rejectMsg("semaphore_make");
    }
    fn semaphore_acquire(_: u32, _: u32, _: u64) callconv(.c) u32 {
        rejectMsg("semaphore_acquire");
    }
    fn semaphore_release(_: u32, _: u64) callconv(.c) void {
        rejectMsg("semaphore_release");
    }
    fn crypto_dispatch(_: i64, _: *Obj, _: *Obj, _: *Obj, _: i64) callconv(.c) *Obj {
        rejectMsg("crypto_dispatch");
    }
};

const exported_names = [_][]const u8{
    "io_println", "io_print", "io_eprintln", "io_write_stdout_bytes",
    "io_is_tty", "io_read_line", "io_read_bytes", "io_read_stdin_bytes",
    "clock_now_ms", "clock_sleep_ms", "safepoint_yield", "sys_exit",
    "proc_set_exit_code", "sys_random_bytes", "env_args", "env_entries",
    "env_get_or", "fs_lstat", "fs_stat", "fs_is_dir", "fs_exists",
    "fs_read_file", "fs_read_bytes", "fs_write_file", "fs_write_bytes",
    "fs_write_buffer", "fs_append_bytes", "fs_readlink", "fs_mkdir_all",
    "fs_list_dir", "fs_list_dir_types", "cache_unlink", "cache_rename",
    "fs_remove_all", "fs_mkdtemp", "finish",
    "fiber_fork", "fiber_join", "fiber_zip", "fiber_all",
    "fiber_handle_drop", "call_js_closure", "assert_fail", "fs_chmod",
    "sys_umask", "sys_uid", "proc_run", "proc_capture", "fiber_race",
    "clock_timeout", "sync_handle_drop", "deferred_make",
    "deferred_succeed", "deferred_await", "queue_bounded",
    "queue_unbounded", "queue_offer", "queue_take", "queue_size",
    "semaphore_make", "semaphore_acquire", "semaphore_release",
    "crypto_dispatch",
};

comptime {
    if (is_wasm32) {
        for (exported_names) |name| {
            @export(&@field(wasm_impl, name), .{ .name = name, .visibility = .default });
        }
    }
}

test "Canonical ABI helpers, path guards, mount matching, and leak formatting" {
    try std.testing.expectEqual(@as(u32, 37), checkedSize(16, 1, 21));
    try std.testing.expectEqual(@as(u32, 56), checkedSize(2, 16, 24));
    try std.testing.expectEqual(@as(u32, 1), descriptorKind(6));
    try std.testing.expectEqual(@as(u32, 2), descriptorKind(3));
    try std.testing.expectEqual(@as(u32, 3), descriptorKind(5));
    try std.testing.expectEqual(@as(u32, 0), descriptorKind(0));
    try std.testing.expectEqual(@as(u32, 4), descriptorKind(7));

    try std.testing.expectEqual(@as(u64, 12_345), clampMtimeMs(12, 345_999_999));
    try std.testing.expectEqual(@as(u64, 0x7fff_ffff_ffff_ffff), clampMtimeMs(std.math.maxInt(u64), 0));

    try std.testing.expect(hasInvalidPathSegment(""));
    try std.testing.expect(hasInvalidPathSegment(".."));
    try std.testing.expect(hasInvalidPathSegment("a/../b"));
    try std.testing.expect(hasInvalidPathSegment("a/b/.."));
    try std.testing.expect(hasInvalidPathSegment("a\x00b"));
    try std.testing.expect(!hasInvalidPathSegment("a/b..c/..d/e"));
    try std.testing.expect(!hasInvalidPathSegment("/tmp/file.txt"));

    try std.testing.expectEqual(@as(?usize, 4), matchAbsoluteMount("/tmp/a", "/tmp/", 0));
    try std.testing.expectEqual(@as(?usize, 1), matchAbsoluteMount("/tmp/a", "/", 0));
    try std.testing.expectEqual(@as(?usize, null), matchAbsoluteMount("/tmp2/a", "/tmp", 0));
    try std.testing.expectEqual(@as(?usize, null), matchAbsoluteMount("/tmp/a", "/tmp", 4));

    const sp1 = splitParent("a/b/c.txt").?;
    try std.testing.expectEqualStrings("a/b", sp1.dir);
    try std.testing.expectEqualStrings("c.txt", sp1.base);
    const sp2 = splitParent("file.txt").?;
    try std.testing.expectEqualStrings(".", sp2.dir);
    try std.testing.expectEqualStrings("file.txt", sp2.base);
    try std.testing.expect(splitParent("a/b/") == null);
    try std.testing.expect(splitParent(".") == null);

    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("PERCEUS RC LEAK live_allocations=1", formatLeakMessage(&buf, 1));
    try std.testing.expectEqualStrings("PERCEUS RC LEAK live_allocations=4209", formatLeakMessage(&buf, 4209));
}
