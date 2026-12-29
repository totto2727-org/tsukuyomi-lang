// WASI snapshot_preview1 OS layer for freestanding wasm32 Tsukuyomi runtime.
// Exports all 55 os.zig symbols plus crypto/compress dispatch stubs.

const std = @import("std");
const abi = @import("abi.zig");
const rc = @import("rc.zig");
const buffer = @import("buffer.zig");
const collections = @import("collections.zig");
const string = @import("string.zig");
const fiber = @import("fiber_wasm32.zig");
const wasi = @import("wasi.zig");
const lc = @import("libc_wasm32.zig");

const TkyStatus = abi.TkyStatus;
const TkyVal = abi.TkyVal;
const TkyBuf = abi.TkyBuf;
const TkyString = abi.TkyString;
const TkyOutcome = abi.TkyOutcome;
const TkyFileDigest = abi.TkyFileDigest;

var g_exit_code: c_int = 0;
var g_args_inited: bool = false;
var g_argc: usize = 0;
var g_argv: ?[*][*]u8 = null;
var g_env_inited: bool = false;
var g_envc: usize = 0;
var g_envp: ?[*][*]u8 = null;

const Preopen = struct {
    fd: i32 = -1,
    prefix: []const u8 = "",
};
var g_preopens_inited: bool = false;
var g_preopens: [16]Preopen = @splat(.{});
var g_preopen_count: usize = 0;
var g_tmp_counter: u64 = 0;
var g_last_str_buf: [512]u8 = @splat(0);

pub fn initWasiArgsOnce() void {
    if (g_args_inited) return;
    g_args_inited = true;
    var count: usize = 0;
    var buf_sz: usize = 0;
    if (wasi.args_sizes_get(&count, &buf_sz) != wasi.ERRNO_SUCCESS or count == 0) return;
    const ptrs_raw = lc.wCalloc(count, @sizeOf([*]u8)) orelse return;
    const buf_raw = lc.wMalloc(if (buf_sz == 0) 1 else buf_sz) orelse return;
    const ptrs: [*][*]u8 = @ptrCast(@alignCast(ptrs_raw));
    const buf: [*]u8 = @ptrCast(buf_raw);
    if (wasi.args_get(ptrs, buf) != wasi.ERRNO_SUCCESS) return;
    g_argc = count;
    g_argv = ptrs;
}

fn initWasiEnvOnce() void {
    if (g_env_inited) return;
    g_env_inited = true;
    var count: usize = 0;
    var buf_sz: usize = 0;
    if (wasi.environ_sizes_get(&count, &buf_sz) != wasi.ERRNO_SUCCESS or count == 0) return;
    const ptrs_raw = lc.wCalloc(count, @sizeOf([*]u8)) orelse return;
    const buf_raw = lc.wMalloc(if (buf_sz == 0) 1 else buf_sz) orelse return;
    const ptrs: [*][*]u8 = @ptrCast(@alignCast(ptrs_raw));
    const buf: [*]u8 = @ptrCast(buf_raw);
    if (wasi.environ_get(ptrs, buf) != wasi.ERRNO_SUCCESS) return;
    g_envc = count;
    g_envp = ptrs;
}

fn initPreopensOnce() void {
    if (g_preopens_inited) return;
    g_preopens_inited = true;
    var fd: i32 = 3;
    while (fd < 32 and g_preopen_count < g_preopens.len) : (fd += 1) {
        var ps: wasi.Prestat = .{};
        if (wasi.fd_prestat_get(fd, &ps) != wasi.ERRNO_SUCCESS) break;
        if (ps.tag != 0) continue;
        const n: usize = ps.name_len;
        const mem: [*]u8 = @ptrCast(lc.wMalloc(n + 1) orelse break);
        if (wasi.fd_prestat_dir_name(fd, mem, n) != wasi.ERRNO_SUCCESS) break;
        mem[n] = 0;
        g_preopens[g_preopen_count] = .{ .fd = fd, .prefix = mem[0..n] };
        g_preopen_count += 1;
    }
}

const ResolvedPath = struct {
    dir_fd: i32,
    rel: []const u8,
};

const NormalizedPath = struct {
    is_abs: bool,
    len: usize,
};

fn normalizePath(path: []const u8, out: []u8) ?NormalizedPath {
    if (std.mem.indexOfScalar(u8, path, 0) != null) return null;
    const is_abs = path.len > 0 and path[0] == '/';
    var depth: usize = 0;
    var seg_starts: [256]usize = undefined;
    var seg_lens: [256]usize = undefined;

    var i: usize = 0;
    while (i < path.len) {
        while (i < path.len and path[i] == '/') : (i += 1) {}
        if (i >= path.len) break;
        const start = i;
        while (i < path.len and path[i] != '/') : (i += 1) {}
        const seg = path[start..i];
        if (std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..")) {
            if (depth == 0) return null;
            depth -= 1;
            continue;
        }
        if (depth >= seg_starts.len) return null;
        seg_starts[depth] = start;
        seg_lens[depth] = seg.len;
        depth += 1;
    }

    var pos: usize = 0;
    if (is_abs) {
        if (pos >= out.len) return null;
        out[pos] = '/';
        pos += 1;
    }
    if (depth == 0) {
        if (!is_abs) {
            if (pos >= out.len) return null;
            out[pos] = '.';
            pos += 1;
        }
        return .{ .is_abs = is_abs, .len = pos };
    }
    for (0..depth) |k| {
        if (k > 0) {
            if (pos >= out.len) return null;
            out[pos] = '/';
            pos += 1;
        }
        const s = path[seg_starts[k] .. seg_starts[k] + seg_lens[k]];
        if (pos + s.len > out.len) return null;
        @memcpy(out[pos .. pos + s.len], s);
        pos += s.len;
    }
    return .{ .is_abs = is_abs, .len = pos };
}

pub fn resolveWasiPath(path: []const u8, out_buf: *[4096]u8) ?ResolvedPath {
    initPreopensOnce();
    if (g_preopen_count == 0) return null;
    const np = normalizePath(path, out_buf) orelse return null;
    const norm_path = out_buf[0..np.len];

    var best_fd: i32 = -1;
    var best_len: usize = 0;
    var best_rel_start: usize = 0;
    var best_rel_len: usize = 0;
    var pfx_buf: [4096]u8 = undefined;

    for (g_preopens[0..g_preopen_count]) |p| {
        if (p.prefix.len == 0) continue;
        const npfx = normalizePath(p.prefix, &pfx_buf) orelse continue;
        const pfx = pfx_buf[0..npfx.len];
        if (np.is_abs) {
            if (!npfx.is_abs) continue;
            if (std.mem.eql(u8, pfx, "/")) {
                if (best_fd < 0 or 1 >= best_len) {
                    best_fd = p.fd;
                    best_len = 1;
                    best_rel_start = 1;
                    best_rel_len = norm_path.len - 1;
                }
            } else if (std.mem.startsWith(u8, norm_path, pfx) and (norm_path.len == pfx.len or norm_path[pfx.len] == '/')) {
                if (pfx.len >= best_len) {
                    best_fd = p.fd;
                    best_len = pfx.len;
                    var rs = pfx.len;
                    if (rs < norm_path.len and norm_path[rs] == '/') rs += 1;
                    best_rel_start = rs;
                    best_rel_len = norm_path.len - rs;
                }
            }
        } else {
            if (!npfx.is_abs and std.mem.eql(u8, pfx, ".")) {
                return .{ .dir_fd = p.fd, .rel = norm_path };
            }
        }
    }
    if (best_fd < 0) return null;
    const rel = if (best_rel_len == 0) "." else out_buf[best_rel_start .. best_rel_start + best_rel_len];
    return .{ .dir_fd = best_fd, .rel = rel };
}

pub fn setIoErr(out: *TkyOutcome, msg: []const u8) TkyStatus {
    return @fromBackingInt(@intCast(rc.makeIoError(msg, out)));
}

fn strOf(v: TkyVal) []const u8 {
    if (abi.tkyValAsString(v)) |s| return s.slice();
    return "";
}

fn statToArray(st: *const wasi.Filestat, ok: bool) TkyVal {
    const v = collections.arrAlloc(abi.TKY_OBJ_ARRAY, 12);
    v.len = 12;
    const data = v.data.?;
    if (!ok) {
        for (0..12) |i| data[i] = abi.tkyInt(0);
        return abi.tkyObj(&v.hdr);
    }
    const kind: i64 = switch (st.filetype) {
        wasi.FILETYPE_REGULAR_FILE => 1,
        wasi.FILETYPE_DIRECTORY => 2,
        wasi.FILETYPE_SYMBOLIC_LINK => 3,
        else => 4,
    };
    const mode: i64 = switch (st.filetype) {
        wasi.FILETYPE_DIRECTORY => 0o040755,
        wasi.FILETYPE_SYMBOLIC_LINK => 0o120777,
        wasi.FILETYPE_REGULAR_FILE => 0o100644,
        else => 0,
    };
    const sz: i64 = std.math.cast(i64, st.size) orelse std.math.maxInt(i64);
    data[0] = abi.tkyInt(1);
    data[1] = abi.tkyInt(kind);
    data[2] = abi.tkyInt(sz);
    data[3] = abi.tkyInt(sz);
    data[4] = abi.tkyInt(@bitCast(st.dev));
    data[5] = abi.tkyInt(@bitCast(st.ino));
    data[6] = abi.tkyInt(std.math.cast(i64, st.nlink) orelse std.math.maxInt(i64));
    data[7] = abi.tkyInt(mode);
    data[8] = abi.tkyInt(std.math.cast(i64, st.mtim / 1_000_000) orelse std.math.maxInt(i64));
    data[9] = abi.tkyInt(std.math.cast(i64, st.ctim / 1_000_000) orelse std.math.maxInt(i64));
    data[10] = abi.tkyInt(0);
    data[11] = abi.tkyInt(0);
    return abi.tkyObj(&v.hdr);
}

pub export fn tky_set_args(argc: c_int, argv: ?[*]?[*:0]u8) callconv(.c) void {
    if (argc <= 0 or argv == null) return;
    g_args_inited = true;
    g_argc = @intCast(argc);
    const ptrs_raw = lc.wCalloc(g_argc, @sizeOf([*]u8)) orelse return;
    const ptrs: [*][*]u8 = @ptrCast(@alignCast(ptrs_raw));
    for (0..g_argc) |i| {
        ptrs[i] = if (argv.?[i]) |p| @ptrCast(p) else @constCast("");
    }
    g_argv = ptrs;
}

pub export fn tky_env_args_array() callconv(.c) TkyVal {
    initWasiArgsOnce();
    if (g_argc <= 1 or g_argv == null) return collections.tky_array_empty();
    const n = g_argc - 1;
    const arr_obj = collections.arrAlloc(abi.TKY_OBJ_ARRAY, n);
    arr_obj.len = n;
    if (arr_obj.data) |dst| {
        for (0..n) |i| {
            const s: [*:0]const u8 = @ptrCast(g_argv.?[i + 1]);
            dst[i] = string.tky_str_from_cstr(s);
        }
    }
    return abi.tkyObj(&arr_obj.hdr);
}

pub export fn tky_env_get_or(key: TkyVal, def_val: TkyVal) callconv(.c) TkyVal {
    initWasiEnvOnce();
    const ks = abi.tkyValAsString(key) orelse return rc.retain(def_val);
    const k = ks.slice();
    if (std.mem.indexOfScalar(u8, k, 0) != null) return rc.retain(def_val);
    if (g_envp) |envp| {
        for (0..g_envc) |i| {
            const entry = std.mem.span(@as([*:0]const u8, @ptrCast(envp[i])));
            if (entry.len > k.len and entry[k.len] == '=' and std.mem.eql(u8, entry[0..k.len], k)) {
                const v = entry[k.len + 1 ..];
                return string.tky_str_new(v.ptr, v.len);
            }
        }
    }
    return rc.retain(def_val);
}

pub export fn tky_env_entries_array() callconv(.c) TkyVal {
    initWasiEnvOnce();
    if (g_envc == 0 or g_envp == null) return collections.tky_array_empty();
    const arr_obj = collections.arrAlloc(abi.TKY_OBJ_ARRAY, g_envc);
    arr_obj.len = g_envc;
    if (arr_obj.data) |dst| {
        for (0..g_envc) |i| {
            const entry = std.mem.span(@as([*:0]const u8, @ptrCast(g_envp.?[i])));
            dst[i] = string.tky_str_new(entry.ptr, entry.len);
        }
    }
    return abi.tkyObj(&arr_obj.hdr);
}

pub export fn tky_sys_random_bytes(count: i64, out: *TkyOutcome) callconv(.c) TkyStatus {
    if (count < 0) return setIoErr(out, "randomBytes count must be non-negative");
    if (count == 0) {
        const empty = collections.arrAlloc(abi.TKY_OBJ_ARRAY, 0);
        out.value = abi.tkyObj(&empty.hdr);
        return .ok;
    }
    if (count > 16 * 1024 * 1024) return setIoErr(out, "randomBytes count exceeds maximum allocation");
    const n: usize = @intCast(count);
    const raw_ptr = lc.wMalloc(n) orelse return setIoErr(out, "out of memory in randomBytes");
    const raw: [*]u8 = @ptrCast(raw_ptr);
    if (wasi.random_get(raw, n) != wasi.ERRNO_SUCCESS) {
        @memset(raw[0..n], 0);
        lc.wFree(raw_ptr);
        return setIoErr(out, "wasi random_get failed");
    }
    const v = collections.arrAlloc(abi.TKY_OBJ_ARRAY, n);
    const data = v.data.?;
    for (0..n) |i| {
        data[i] = abi.tkyInt(@intCast(raw[i]));
    }
    v.len = n;
    @memset(raw[0..n], 0);
    lc.wFree(raw_ptr);
    out.value = abi.tkyObj(&v.hdr);
    return .ok;
}

pub export fn tky_sys_umask() callconv(.c) i64 {
    return 0o022;
}

pub export fn tky_sys_uid() callconv(.c) i64 {
    return 0;
}

pub export fn tky_sys_exit(code: i64) callconv(.c) TkyStatus {
    g_exit_code = @truncate(code);
    return .exit;
}

pub export fn tky_proc_run(_: TkyVal, _: TkyVal, out: *TkyOutcome) callconv(.c) TkyStatus {
    return setIoErr(out, "proc.run is unavailable on wasm32-wasi");
}

pub export fn tky_proc_capture(_: TkyVal, _: TkyVal, out: *TkyOutcome) callconv(.c) TkyStatus {
    return setIoErr(out, "proc.capture is unavailable on wasm32-wasi");
}

const MAX_WASM_READ_BYTES: usize = 64 * 1024 * 1024;
const MAX_WASM_LINE_BYTES: usize = 16 * 1024 * 1024;

var g_stdin_buf: [4096]u8 = undefined;
var g_stdin_pos: usize = 0;
var g_stdin_len: usize = 0;

fn stdinRefill() isize {
    if (g_stdin_pos < g_stdin_len) return @intCast(g_stdin_len - g_stdin_pos);
    g_stdin_pos = 0;
    g_stdin_len = 0;
    const n = wasi.readSome(0, &g_stdin_buf);
    if (n <= 0) return n;
    g_stdin_len = @intCast(n);
    return n;
}

fn readAllFd(fd: i32, out_bytes: *[]u8) bool {
    var cap: usize = 4096;
    var len: usize = 0;
    var ptr: [*]u8 = @ptrCast(lc.wMalloc(cap) orelse return false);
    while (true) {
        if (len >= MAX_WASM_READ_BYTES) {
            lc.wFree(ptr);
            return false;
        }
        const avail = cap - len;
        if (avail == 0) {
            var ncap = std.math.mul(usize, cap, 2) catch {
                lc.wFree(ptr);
                return false;
            };
            if (ncap > MAX_WASM_READ_BYTES) ncap = MAX_WASM_READ_BYTES;
            if (ncap <= cap) {
                lc.wFree(ptr);
                return false;
            }
            const next = lc.wRealloc(ptr, ncap) orelse {
                lc.wFree(ptr);
                return false;
            };
            ptr = @ptrCast(next);
            cap = ncap;
        }
        const want = @min(cap - len, MAX_WASM_READ_BYTES - len);
        const n = wasi.readSome(fd, ptr[len .. len + want]);
        if (n < 0) {
            lc.wFree(ptr);
            return false;
        }
        if (n == 0) break;
        len += @intCast(n);
    }
    out_bytes.* = ptr[0..len];
    return true;
}

pub export fn tky_fs_read_file(path: TkyVal, out: *TkyOutcome) callconv(.c) TkyStatus {
    const p = strOf(path);
    var path_buf: [4096]u8 = undefined;
    const rp = resolveWasiPath(p, &path_buf) orelse return setIoErr(out, "no WASI preopen for path");
    var fd: i32 = -1;
    if (wasi.path_open(rp.dir_fd, wasi.LOOKUPFLAGS_SYMLINK_FOLLOW, rp.rel.ptr, rp.rel.len, 0, wasi.RIGHTS_FILE_READ, 0, 0, &fd) != wasi.ERRNO_SUCCESS) {
        return setIoErr(out, "failed to open file");
    }
    defer _ = wasi.fd_close(fd);
    var data: []u8 = undefined;
    if (!readAllFd(fd, &data)) return setIoErr(out, "failed to read file");
    defer lc.wFree(data.ptr);
    out.value = string.tky_str_new(data.ptr, data.len);
    return .ok;
}

pub export fn tky_fs_read_bytes(path: TkyVal, out: *TkyOutcome) callconv(.c) TkyStatus {
    const p = strOf(path);
    var path_buf: [4096]u8 = undefined;
    const rp = resolveWasiPath(p, &path_buf) orelse return setIoErr(out, "no WASI preopen for path");
    var fd: i32 = -1;
    if (wasi.path_open(rp.dir_fd, wasi.LOOKUPFLAGS_SYMLINK_FOLLOW, rp.rel.ptr, rp.rel.len, 0, wasi.RIGHTS_FILE_READ, 0, 0, &fd) != wasi.ERRNO_SUCCESS) {
        return setIoErr(out, "failed to open file");
    }
    defer _ = wasi.fd_close(fd);
    var data: []u8 = undefined;
    if (!readAllFd(fd, &data)) return setIoErr(out, "failed to read file");
    defer lc.wFree(data.ptr);
    out.value = buffer.tky_mut_buf_from_raw(data.ptr, data.len);
    return .ok;
}

fn writeFileRaw(p: []const u8, data: []const u8, append: bool) bool {
    var path_buf: [4096]u8 = undefined;
    const rp = resolveWasiPath(p, &path_buf) orelse return false;
    var fd: i32 = -1;
    const oflags: u16 = if (append) wasi.OFLAGS_CREAT else (wasi.OFLAGS_CREAT | wasi.OFLAGS_TRUNC);
    const fdflags: u16 = if (append) wasi.FDFLAGS_APPEND else 0;
    if (wasi.path_open(rp.dir_fd, 0, rp.rel.ptr, rp.rel.len, oflags, wasi.RIGHT_FD_WRITE, 0, fdflags, &fd) != wasi.ERRNO_SUCCESS) {
        return false;
    }
    const wrote = wasi.writeAll(fd, data);
    const close_ok = wasi.fd_close(fd) == wasi.ERRNO_SUCCESS;
    return wrote == @as(isize, @intCast(data.len)) and close_ok;
}

pub export fn tky_fs_write_file(path: TkyVal, content: TkyVal, out: *TkyOutcome) callconv(.c) TkyStatus {
    if (!writeFileRaw(strOf(path), strOf(content), false)) return setIoErr(out, "failed to write file");
    out.value = abi.tkyUnit();
    return .ok;
}

pub export fn tky_fs_write_buffer(path: TkyVal, buf: TkyVal, out: *TkyOutcome) callconv(.c) TkyStatus {
    var slice: []const u8 = "";
    if (abi.tkyValAsObj(buf, abi.TKY_OBJ_MUT_BUF)) |obj| {
        const b: *const TkyBuf = @ptrCast(@alignCast(obj));
        if (b.data) |d| slice = d[0..b.len];
    }
    if (!writeFileRaw(strOf(path), slice, false)) return setIoErr(out, "failed to write buffer");
    out.value = abi.tkyUnit();
    return .ok;
}

pub export fn tky_fs_write_bytes(path: TkyVal, buf: TkyVal) callconv(.c) bool {
    var slice: []const u8 = "";
    if (abi.tkyValAsObj(buf, abi.TKY_OBJ_MUT_BUF)) |obj| {
        const b: *const TkyBuf = @ptrCast(@alignCast(obj));
        if (b.data) |d| slice = d[0..b.len];
    }
    return writeFileRaw(strOf(path), slice, false);
}

pub export fn tky_fs_append_bytes(path: TkyVal, buf: TkyVal) callconv(.c) bool {
    var slice: []const u8 = "";
    if (abi.tkyValAsObj(buf, abi.TKY_OBJ_MUT_BUF)) |obj| {
        const b: *const TkyBuf = @ptrCast(@alignCast(obj));
        if (b.data) |d| slice = d[0..b.len];
    }
    return writeFileRaw(strOf(path), slice, true);
}

pub export fn tky_fs_lstat(path: TkyVal) callconv(.c) TkyVal {
    var path_buf: [4096]u8 = undefined;
    const rp = resolveWasiPath(strOf(path), &path_buf) orelse return statToArray(&.{}, false);
    var st: wasi.Filestat = .{};
    const ok = wasi.path_filestat_get(rp.dir_fd, 0, rp.rel.ptr, rp.rel.len, &st) == wasi.ERRNO_SUCCESS;
    return statToArray(&st, ok);
}

pub export fn tky_fs_stat(path: TkyVal) callconv(.c) TkyVal {
    var path_buf: [4096]u8 = undefined;
    const rp = resolveWasiPath(strOf(path), &path_buf) orelse return statToArray(&.{}, false);
    var st: wasi.Filestat = .{};
    const ok = wasi.path_filestat_get(rp.dir_fd, wasi.LOOKUPFLAGS_SYMLINK_FOLLOW, rp.rel.ptr, rp.rel.len, &st) == wasi.ERRNO_SUCCESS;
    return statToArray(&st, ok);
}

pub export fn tky_fs_is_dir(path: TkyVal) callconv(.c) bool {
    var path_buf: [4096]u8 = undefined;
    const rp = resolveWasiPath(strOf(path), &path_buf) orelse return false;
    var st: wasi.Filestat = .{};
    if (wasi.path_filestat_get(rp.dir_fd, wasi.LOOKUPFLAGS_SYMLINK_FOLLOW, rp.rel.ptr, rp.rel.len, &st) != wasi.ERRNO_SUCCESS) return false;
    return st.filetype == wasi.FILETYPE_DIRECTORY;
}

pub export fn tky_fs_exists(path: TkyVal) callconv(.c) bool {
    var path_buf: [4096]u8 = undefined;
    const rp = resolveWasiPath(strOf(path), &path_buf) orelse return false;
    var st: wasi.Filestat = .{};
    return wasi.path_filestat_get(rp.dir_fd, wasi.LOOKUPFLAGS_SYMLINK_FOLLOW, rp.rel.ptr, rp.rel.len, &st) == wasi.ERRNO_SUCCESS;
}

pub export fn tky_fs_list_dir_array(path: TkyVal, out: *TkyOutcome) callconv(.c) TkyStatus {
    var path_buf: [4096]u8 = undefined;
    const rp = resolveWasiPath(strOf(path), &path_buf) orelse return setIoErr(out, "no WASI preopen for dir");
    var fd: i32 = -1;
    if (wasi.path_open(rp.dir_fd, wasi.LOOKUPFLAGS_SYMLINK_FOLLOW, rp.rel.ptr, rp.rel.len, wasi.OFLAGS_DIR, wasi.RIGHTS_DIR_READ, 0, 0, &fd) != wasi.ERRNO_SUCCESS) {
        return setIoErr(out, "failed to open dir");
    }
    defer _ = wasi.fd_close(fd);
    var rbuf: [8192]u8 = undefined;
    var cap: usize = 16;
    var cnt: usize = 0;
    var vals: [*]TkyVal = @ptrCast(@alignCast(rc.xcalloc(cap, @sizeOf(TkyVal), "listDirArr").?));
    var cookie: u64 = 0;
    while (true) {
        var used: usize = 0;
        if (wasi.fd_readdir(fd, &rbuf, rbuf.len, cookie, &used) != wasi.ERRNO_SUCCESS or used == 0) break;
        var off: usize = 0;
        while (off + @sizeOf(wasi.Dirent) <= used) {
            const de: *align(1) const wasi.Dirent = @ptrCast(&rbuf[off]);
            off += @sizeOf(wasi.Dirent);
            if (de.d_namlen > used - off) break;
            const name = rbuf[off .. off + de.d_namlen];
            off += de.d_namlen;
            cookie = de.d_next;
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
            if (cnt == cap) {
                if (cap > (std.math.maxInt(usize) / @sizeOf(TkyVal)) / 2) {
                    for (0..cnt) |i| rc.release(vals[i]);
                    lc.wFree(vals);
                    return setIoErr(out, "out of memory in listDir");
                }
                cap *= 2;
                vals = @ptrCast(@alignCast(rc.xreallocArray(vals, cap, @sizeOf(TkyVal), "listDirArr")));
            }
            vals[cnt] = string.tky_str_new(name.ptr, name.len);
            cnt += 1;
        }
        if (used < rbuf.len) break;
    }
    const arr_obj = collections.arrAlloc(abi.TKY_OBJ_ARRAY, cnt);
    arr_obj.len = cnt;
    if (arr_obj.data) |dst| {
        for (0..cnt) |i| dst[i] = vals[i];
    }
    lc.wFree(vals);
    out.value = abi.tkyObj(&arr_obj.hdr);
    return .ok;
}

fn listDirTypesImpl(path: TkyVal, nofollow: bool, out: *TkyOutcome) TkyStatus {
    var path_buf: [4096]u8 = undefined;
    const rp = resolveWasiPath(strOf(path), &path_buf) orelse return setIoErr(out, "no WASI preopen for dir");
    var fd: i32 = -1;
    const dirflags: u32 = if (nofollow) 0 else wasi.LOOKUPFLAGS_SYMLINK_FOLLOW;
    if (wasi.path_open(rp.dir_fd, dirflags, rp.rel.ptr, rp.rel.len, wasi.OFLAGS_DIR, wasi.RIGHTS_DIR_READ, 0, 0, &fd) != wasi.ERRNO_SUCCESS) {
        return setIoErr(out, "failed to open dir");
    }
    defer _ = wasi.fd_close(fd);
    const v = collections.arrAlloc(abi.TKY_OBJ_ARRAY, 16);
    var rbuf: [8192]u8 = undefined;
    var cookie: u64 = 0;
    while (true) {
        var used: usize = 0;
        if (wasi.fd_readdir(fd, &rbuf, rbuf.len, cookie, &used) != wasi.ERRNO_SUCCESS or used == 0) break;
        var off: usize = 0;
        while (off + @sizeOf(wasi.Dirent) <= used) {
            const de: *align(1) const wasi.Dirent = @ptrCast(&rbuf[off]);
            off += @sizeOf(wasi.Dirent);
            if (de.d_namlen > used - off) break;
            const name = rbuf[off .. off + de.d_namlen];
            off += de.d_namlen;
            cookie = de.d_next;
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
            if (name.len > std.math.maxInt(usize) - @sizeOf(TkyString) - 2) {
                rc.releaseObj(&v.hdr);
                return setIoErr(out, "entry name too long in listDirTypes");
            }
            const kch: u8 = switch (de.d_type) {
                wasi.FILETYPE_REGULAR_FILE => '1',
                wasi.FILETYPE_DIRECTORY => '2',
                wasi.FILETYPE_SYMBOLIC_LINK => '3',
                wasi.FILETYPE_BLOCK_DEVICE, wasi.FILETYPE_CHARACTER_DEVICE, wasi.FILETYPE_SOCKET_DGRAM, wasi.FILETYPE_SOCKET_STREAM => '4',
                else => '0',
            };
            const hdr = rc.allocObjUninit(@sizeOf(TkyString) + 1 + name.len + 1, abi.TKY_OBJ_STRING, 0, null);
            const s: *TkyString = @ptrCast(@alignCast(hdr));
            s.len = 1 + name.len;
            const dst = s.dataPtr();
            dst[0] = kch;
            if (name.len > 0) @memcpy(dst[1 .. 1 + name.len], name);
            dst[1 + name.len] = 0;
            if (!collections.arrPushUncheckedGrow(v, abi.tkyObj(&s.hdr))) {
                rc.releaseObj(&s.hdr);
                rc.releaseObj(&v.hdr);
                return setIoErr(out, "out of memory in listDirTypes");
            }
        }
        if (used < rbuf.len) break;
    }
    out.value = abi.tkyObj(&v.hdr);
    return .ok;
}

pub export fn tky_fs_list_dir_types(path: TkyVal, out: *TkyOutcome) callconv(.c) TkyStatus {
    return listDirTypesImpl(path, false, out);
}

pub export fn tky_fs_list_dir_types_nofollow(path: TkyVal, out: *TkyOutcome) callconv(.c) TkyStatus {
    return listDirTypesImpl(path, true, out);
}

fn listDirLstatImpl(path: TkyVal, nofollow: bool, out: *TkyOutcome) TkyStatus {
    var path_buf: [4096]u8 = undefined;
    const rp = resolveWasiPath(strOf(path), &path_buf) orelse return setIoErr(out, "no WASI preopen for dir");
    var fd: i32 = -1;
    const dirflags: u32 = if (nofollow) 0 else wasi.LOOKUPFLAGS_SYMLINK_FOLLOW;
    if (wasi.path_open(rp.dir_fd, dirflags, rp.rel.ptr, rp.rel.len, wasi.OFLAGS_DIR, wasi.RIGHTS_DIR_READ | wasi.RIGHT_PATH_FILESTAT_GET, 0, 0, &fd) != wasi.ERRNO_SUCCESS) {
        return setIoErr(out, "failed to open dir");
    }
    defer _ = wasi.fd_close(fd);
    const b = buffer.bufAlloc(4096);
    buffer.bufPutU32Le(b, 0);
    var count: u32 = 0;
    var rbuf: [8192]u8 = undefined;
    var cookie: u64 = 0;
    while (true) {
        var used: usize = 0;
        if (wasi.fd_readdir(fd, &rbuf, rbuf.len, cookie, &used) != wasi.ERRNO_SUCCESS or used == 0) break;
        var off: usize = 0;
        while (off + @sizeOf(wasi.Dirent) <= used) {
            const de: *align(1) const wasi.Dirent = @ptrCast(&rbuf[off]);
            off += @sizeOf(wasi.Dirent);
            if (de.d_namlen > used - off) break;
            const name = rbuf[off .. off + de.d_namlen];
            off += de.d_namlen;
            cookie = de.d_next;
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
            if (name.len > 65535) continue;
            if (count == std.math.maxInt(u32)) break;
            var st: wasi.Filestat = .{};
            if (wasi.path_filestat_get(fd, 0, name.ptr, name.len, &st) != wasi.ERRNO_SUCCESS) continue;
            const kind: u8 = switch (st.filetype) {
                wasi.FILETYPE_REGULAR_FILE => 1,
                wasi.FILETYPE_DIRECTORY => 2,
                wasi.FILETYPE_SYMBOLIC_LINK => 3,
                else => 4,
            };
            const mode: i64 = switch (st.filetype) {
                wasi.FILETYPE_REGULAR_FILE => 0o100644,
                wasi.FILETYPE_DIRECTORY => 0o040755,
                wasi.FILETYPE_SYMBOLIC_LINK => 0o120777,
                wasi.FILETYPE_BLOCK_DEVICE => 0o060644,
                wasi.FILETYPE_CHARACTER_DEVICE => 0o020644,
                wasi.FILETYPE_SOCKET_DGRAM, wasi.FILETYPE_SOCKET_STREAM => 0o140755,
                else => 0,
            };
            const size_i64: i64 = std.math.cast(i64, st.size) orelse std.math.maxInt(i64);
            const nlink_i64: i64 = std.math.cast(i64, st.nlink) orelse std.math.maxInt(i64);
            const mtime_ms: i64 = std.math.cast(i64, st.mtim / 1_000_000) orelse std.math.maxInt(i64);
            buffer.bufPutU16Le(b, @intCast(name.len));
            if (name.len > 0) {
                buffer.bufReserve(b, name.len);
                @memcpy(b.data.?[b.len .. b.len + name.len], name);
                b.len += name.len;
            }
            buffer.bufReserve(b, 1);
            b.data.?[b.len] = kind;
            b.len += 1;
            buffer.bufPutI64Le(b, size_i64);
            buffer.bufPutI64Le(b, size_i64);
            buffer.bufPutI64Le(b, @bitCast(st.dev));
            buffer.bufPutI64Le(b, @bitCast(st.ino));
            buffer.bufPutI64Le(b, nlink_i64);
            buffer.bufPutI64Le(b, mode);
            buffer.bufPutI64Le(b, mtime_ms);
            count += 1;
        }
        if (used < rbuf.len) break;
    }
    const data = b.data.?;
    data[0] = @truncate(count);
    data[1] = @truncate(count >> 8);
    data[2] = @truncate(count >> 16);
    data[3] = @truncate(count >> 24);
    out.value = abi.tkyObj(&b.hdr);
    return .ok;
}

pub export fn tky_fs_list_dir_lstat(path: TkyVal, out: *TkyOutcome) callconv(.c) TkyStatus {
    return listDirLstatImpl(path, false, out);
}

pub export fn tky_fs_list_dir_lstat_nofollow(path: TkyVal, out: *TkyOutcome) callconv(.c) TkyStatus {
    return listDirLstatImpl(path, true, out);
}

fn makeTupleIntVal(status: i64, payload: TkyVal) TkyVal {
    const fields = [_]TkyVal{ abi.tkyInt(status), payload };
    const tup = rc.tky_box_new(abi.TKY_OBJ_TUPLE, 0, 2, &fields);
    rc.release(payload);
    return tup;
}

fn makeStrErrArr(msg: []const u8) TkyVal {
    const v = collections.arrAlloc(abi.TKY_OBJ_ARRAY, 1);
    v.len = 1;
    v.data.?[0] = string.tky_str_new(msg.ptr, msg.len);
    return abi.tkyObj(&v.hdr);
}

fn openWasiDirNoFollowUnder(root: []const u8, rel: []const u8) ?i32 {
    var path_buf: [4096]u8 = undefined;
    const rp = resolveWasiPath(root, &path_buf) orelse return null;
    var cur_fd: i32 = -1;
    if (wasi.path_open(rp.dir_fd, 0, rp.rel.ptr, rp.rel.len, wasi.OFLAGS_DIR, wasi.RIGHTS_DIR_READ | wasi.RIGHT_PATH_FILESTAT_GET | wasi.RIGHTS_FILE_READ, 0, 0, &cur_fd) != wasi.ERRNO_SUCCESS) {
        return null;
    }
    if (rel.len == 0 or std.mem.eql(u8, rel, ".")) return cur_fd;
    if (rel[0] == '/' or std.mem.indexOfScalar(u8, rel, 0) != null) {
        _ = wasi.fd_close(cur_fd);
        return null;
    }
    var pos: usize = 0;
    while (pos < rel.len) {
        const rest = rel[pos..];
        const slash = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
        const seg = rest[0..slash];
        if (seg.len == 0 or std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, "..")) {
            _ = wasi.fd_close(cur_fd);
            return null;
        }
        var next_fd: i32 = -1;
        const err = wasi.path_open(cur_fd, 0, seg.ptr, seg.len, wasi.OFLAGS_DIR, wasi.RIGHTS_DIR_READ | wasi.RIGHT_PATH_FILESTAT_GET | wasi.RIGHTS_FILE_READ, 0, 0, &next_fd);
        _ = wasi.fd_close(cur_fd);
        if (err != wasi.ERRNO_SUCCESS) return null;
        cur_fd = next_fd;
        if (slash == rest.len) break;
        pos += slash + 1;
        if (pos == rel.len) break;
    }
    return cur_fd;
}

pub export fn tky_fs_list_dir_types_nofollow_under(root: ?[*:0]const u8, rel: ?[*:0]const u8) callconv(.c) TkyVal {
    const r = if (root) |p| std.mem.span(p) else return makeTupleIntVal(1, makeStrErrArr("null root path"));
    const rel_slice: []const u8 = if (rel) |p| std.mem.span(p) else "";
    const fd = openWasiDirNoFollowUnder(r, rel_slice) orelse return makeTupleIntVal(1, makeStrErrArr("failed to open dir nofollow"));
    defer _ = wasi.fd_close(fd);
    const v = collections.arrAlloc(abi.TKY_OBJ_ARRAY, 16);
    var rbuf: [8192]u8 = undefined;
    var cookie: u64 = 0;
    while (true) {
        var used: usize = 0;
        if (wasi.fd_readdir(fd, &rbuf, rbuf.len, cookie, &used) != wasi.ERRNO_SUCCESS or used == 0) break;
        var off: usize = 0;
        while (off + @sizeOf(wasi.Dirent) <= used) {
            const de: *align(1) const wasi.Dirent = @ptrCast(&rbuf[off]);
            off += @sizeOf(wasi.Dirent);
            if (de.d_namlen > used - off) break;
            const name = rbuf[off .. off + de.d_namlen];
            off += de.d_namlen;
            cookie = de.d_next;
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
            if (name.len > std.math.maxInt(usize) - @sizeOf(TkyString) - 2) {
                rc.releaseObj(&v.hdr);
                return makeTupleIntVal(1, makeStrErrArr("entry name too long"));
            }
            const kch: u8 = switch (de.d_type) {
                wasi.FILETYPE_REGULAR_FILE => '1',
                wasi.FILETYPE_DIRECTORY => '2',
                wasi.FILETYPE_SYMBOLIC_LINK => '3',
                wasi.FILETYPE_BLOCK_DEVICE, wasi.FILETYPE_CHARACTER_DEVICE, wasi.FILETYPE_SOCKET_DGRAM, wasi.FILETYPE_SOCKET_STREAM => '4',
                else => '0',
            };
            const hdr = rc.allocObjUninit(@sizeOf(TkyString) + 1 + name.len + 1, abi.TKY_OBJ_STRING, 0, null);
            const s: *TkyString = @ptrCast(@alignCast(hdr));
            s.len = 1 + name.len;
            const dst = s.dataPtr();
            dst[0] = kch;
            if (name.len > 0) @memcpy(dst[1 .. 1 + name.len], name);
            dst[1 + name.len] = 0;
            if (!collections.arrPushUncheckedGrow(v, abi.tkyObj(&s.hdr))) {
                rc.releaseObj(&s.hdr);
                rc.releaseObj(&v.hdr);
                return makeTupleIntVal(1, makeStrErrArr("out of memory"));
            }
        }
        if (used < rbuf.len) break;
    }
    return makeTupleIntVal(0, abi.tkyObj(&v.hdr));
}

pub export fn tky_fs_list_dir_lstat_nofollow_res(path: ?[*:0]const u8) callconv(.c) TkyVal {
    const p = if (path) |ptr| std.mem.span(ptr) else return makeTupleIntVal(1, string.tky_str_from_cstr("null dir path"));
    const pv = string.tky_str_new(p.ptr, p.len);
    defer rc.release(pv);
    var out: TkyOutcome = .{};
    if (listDirLstatImpl(pv, true, &out) != .ok) {
        rc.release(out.value);
        return makeTupleIntVal(1, string.tky_str_from_cstr("failed to list dir nofollow"));
    }
    defer rc.release(out.value);
    if (abi.tkyValAsObj(out.value, abi.TKY_OBJ_MUT_BUF)) |obj| {
        const b: *const TkyBuf = @ptrCast(@alignCast(obj));
        const ptr: [*]const u8 = b.data orelse "";
        return makeTupleIntVal(0, string.tky_str_new(ptr, b.len));
    }
    return makeTupleIntVal(1, string.tky_str_from_cstr("unexpected buffer type"));
}

pub export fn tky_fs_read_regular_limited_nofollow(root: ?[*:0]const u8, rel: ?[*:0]const u8, max_bytes: i64, _: i64) callconv(.c) TkyVal {
    const r = if (root) |p| std.mem.span(p) else return makeTupleIntVal(1, string.tky_str_from_cstr("null root path"));
    if (r.len == 0) return makeTupleIntVal(1, string.tky_str_from_cstr("empty root path"));
    if (max_bytes < 0 or max_bytes > 16 * 1024 * 1024) {
        return makeTupleIntVal(3, string.tky_str_from_cstr("invalid max_bytes limit"));
    }
    const rel_slice: []const u8 = if (rel) |p| std.mem.span(p) else "";
    var fd: i32 = -1;
    if (rel_slice.len == 0) {
        var path_buf: [4096]u8 = undefined;
        const rp = resolveWasiPath(r, &path_buf) orelse return makeTupleIntVal(1, string.tky_str_from_cstr("no WASI preopen for path"));
        if (wasi.path_open(rp.dir_fd, 0, rp.rel.ptr, rp.rel.len, 0, wasi.RIGHTS_FILE_READ, 0, wasi.FDFLAGS_NONBLOCK, &fd) != wasi.ERRNO_SUCCESS) {
            return makeTupleIntVal(1, string.tky_str_from_cstr("failed to open file nofollow"));
        }
    } else {
        if (rel_slice[0] == '/' or std.mem.indexOfScalar(u8, rel_slice, 0) != null) {
            return makeTupleIntVal(1, string.tky_str_from_cstr("invalid relative path"));
        }
        const last_slash = std.mem.lastIndexOfScalar(u8, rel_slice, '/');
        const parent_rel = if (last_slash) |ls| rel_slice[0..ls] else "";
        const base_name = if (last_slash) |ls| rel_slice[ls + 1 ..] else rel_slice;
        if (base_name.len == 0 or std.mem.eql(u8, base_name, ".") or std.mem.eql(u8, base_name, "..")) {
            return makeTupleIntVal(1, string.tky_str_from_cstr("invalid target filename"));
        }
        const parent_fd = openWasiDirNoFollowUnder(r, parent_rel) orelse return makeTupleIntVal(1, string.tky_str_from_cstr("failed to open parent dir nofollow"));
        defer _ = wasi.fd_close(parent_fd);
        if (wasi.path_open(parent_fd, 0, base_name.ptr, base_name.len, 0, wasi.RIGHTS_FILE_READ, 0, wasi.FDFLAGS_NONBLOCK, &fd) != wasi.ERRNO_SUCCESS) {
            return makeTupleIntVal(1, string.tky_str_from_cstr("failed to open file nofollow"));
        }
    }
    defer _ = wasi.fd_close(fd);
    var st: wasi.Filestat = .{};
    if (wasi.fd_filestat_get(fd, &st) != wasi.ERRNO_SUCCESS or st.filetype != wasi.FILETYPE_REGULAR_FILE) {
        return makeTupleIntVal(1, string.tky_str_from_cstr("not a regular file"));
    }
    const max_u: usize = @intCast(max_bytes);
    if (st.size > max_u) {
        return makeTupleIntVal(2, string.tky_str_from_cstr("file exceeds size limit"));
    }
    const cap_plus_one = max_u + 1;
    const raw_mem = lc.wMalloc(if (cap_plus_one == 0) 1 else cap_plus_one) orelse {
        return makeTupleIntVal(3, string.tky_str_from_cstr("out of memory"));
    };
    defer lc.wFree(raw_mem);
    const buf: [*]u8 = @ptrCast(raw_mem);
    var total: usize = 0;
    while (total < cap_plus_one) {
        const n = wasi.readSome(fd, buf[total..cap_plus_one]);
        if (n < 0) return makeTupleIntVal(3, string.tky_str_from_cstr("read error"));
        if (n == 0) break;
        total += @intCast(n);
    }
    if (total > max_u) {
        return makeTupleIntVal(2, string.tky_str_from_cstr("file exceeds size limit"));
    }
    const hdr = rc.allocObjUninit(@sizeOf(TkyString) + total + 1, abi.TKY_OBJ_STRING, 0, null);
    const s: *TkyString = @ptrCast(@alignCast(hdr));
    s.len = total;
    const dst = s.dataPtr();
    if (total > 0) @memcpy(dst[0..total], buf[0..total]);
    dst[total] = 0;
    return makeTupleIntVal(0, abi.tkyObj(&s.hdr));
}

pub export fn tky_fs_mkdir_all(path: TkyVal, out: *TkyOutcome) callconv(.c) TkyStatus {
    const p = strOf(path);
    var path_buf: [4096]u8 = undefined;
    const rp = resolveWasiPath(p, &path_buf) orelse return setIoErr(out, "no WASI preopen for mkdir");
    var i: usize = 0;
    while (i < rp.rel.len) {
        while (i < rp.rel.len and rp.rel[i] != '/') : (i += 1) {}
        const sub = rp.rel[0..i];
        if (sub.len > 0 and !std.mem.eql(u8, sub, ".")) {
            const e = wasi.path_create_directory(rp.dir_fd, sub.ptr, sub.len);
            if (e != wasi.ERRNO_SUCCESS and e != wasi.ERRNO_EXIST) return setIoErr(out, "mkdir failed");
        }
        i += 1;
    }
    out.value = abi.tkyUnit();
    return .ok;
}

const WasiRemoveFrame = struct {
    dir_fd: i32,
    parent_fd: i32,
    name_ptr: ?[*]u8,
    name_len: usize,
};

fn dupName(name: []const u8) ?[*]u8 {
    if (name.len == 0) return null;
    const raw = lc.wMalloc(name.len) orelse return null;
    const p: [*]u8 = @ptrCast(raw);
    @memcpy(p[0..name.len], name);
    return p;
}

pub export fn tky_fs_remove_all(path: TkyVal, out: *TkyOutcome) callconv(.c) TkyStatus {
    const p = strOf(path);
    if (p.len == 0 or std.mem.eql(u8, p, "/") or std.mem.eql(u8, p, ".")) {
        return setIoErr(out, "refusing to remove empty, root, or current directory");
    }
    var path_buf: [4096]u8 = undefined;
    const rp = resolveWasiPath(p, &path_buf) orelse return setIoErr(out, "no WASI preopen for remove");
    if (rp.rel.len == 0 or std.mem.eql(u8, rp.rel, ".") or std.mem.eql(u8, rp.rel, "/")) {
        return setIoErr(out, "refusing to remove preopen root directory");
    }
    var st: wasi.Filestat = .{};
    const st_err = wasi.path_filestat_get(rp.dir_fd, 0, rp.rel.ptr, rp.rel.len, &st);
    if (st_err == wasi.ERRNO_NOENT) {
        out.value = abi.tkyUnit();
        return .ok;
    }
    if (st_err != wasi.ERRNO_SUCCESS) {
        return setIoErr(out, "failed to stat path for remove");
    }
    if (st.filetype != wasi.FILETYPE_DIRECTORY) {
        const uerr = wasi.path_unlink_file(rp.dir_fd, rp.rel.ptr, rp.rel.len);
        if (uerr != wasi.ERRNO_SUCCESS and uerr != wasi.ERRNO_NOENT) {
            return setIoErr(out, "failed to unlink file");
        }
        out.value = abi.tkyUnit();
        return .ok;
    }

    var root_fd: i32 = -1;
    const open_err = wasi.path_open(rp.dir_fd, 0, rp.rel.ptr, rp.rel.len, wasi.OFLAGS_DIR, wasi.RIGHTS_ALL, wasi.RIGHTS_ALL, 0, &root_fd);
    if (open_err == wasi.ERRNO_NOENT) {
        out.value = abi.tkyUnit();
        return .ok;
    }
    if (open_err != wasi.ERRNO_SUCCESS) {
        return setIoErr(out, "failed to open directory for remove");
    }

    const MAX_DEPTH: usize = 64;
    var stack: [MAX_DEPTH]WasiRemoveFrame = undefined;
    var depth: usize = 1;
    stack[0] = .{
        .dir_fd = root_fd,
        .parent_fd = rp.dir_fd,
        .name_ptr = dupName(rp.rel),
        .name_len = rp.rel.len,
    };
    if (stack[0].name_ptr == null) {
        _ = wasi.fd_close(root_fd);
        return setIoErr(out, "out of memory in removeAll");
    }
    defer {
        while (depth > 0) {
            depth -= 1;
            _ = wasi.fd_close(stack[depth].dir_fd);
            if (stack[depth].name_ptr) |np| lc.wFree(np);
        }
    }

    var rbuf: [8192]u8 = undefined;
    while (depth > 0) {
        const top = stack[depth - 1];
        var cookie: u64 = 0;
        var pushed_child = false;
        var scan_done = false;
        while (!scan_done) {
            var used: usize = 0;
            const rerr = wasi.fd_readdir(top.dir_fd, &rbuf, rbuf.len, cookie, &used);
            if (rerr != wasi.ERRNO_SUCCESS) return setIoErr(out, "failed to read directory during remove");
            if (used == 0) break;
            var off: usize = 0;
            while (off + @sizeOf(wasi.Dirent) <= used) {
                const de: *align(1) const wasi.Dirent = @ptrCast(&rbuf[off]);
                off += @sizeOf(wasi.Dirent);
                if (de.d_namlen > used - off) break;
                const name = rbuf[off .. off + de.d_namlen];
                off += de.d_namlen;
                cookie = de.d_next;
                if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
                var cst: wasi.Filestat = .{};
                const cerr = wasi.path_filestat_get(top.dir_fd, 0, name.ptr, name.len, &cst);
                if (cerr == wasi.ERRNO_NOENT) continue;
                if (cerr != wasi.ERRNO_SUCCESS) return setIoErr(out, "failed to stat child during remove");
                if (cst.filetype == wasi.FILETYPE_DIRECTORY) {
                    if (depth >= MAX_DEPTH) return setIoErr(out, "directory nesting exceeds remove limit");
                    var cfd: i32 = -1;
                    const oerr = wasi.path_open(top.dir_fd, 0, name.ptr, name.len, wasi.OFLAGS_DIR, wasi.RIGHTS_ALL, wasi.RIGHTS_ALL, 0, &cfd);
                    if (oerr == wasi.ERRNO_NOENT) continue;
                    if (oerr != wasi.ERRNO_SUCCESS) return setIoErr(out, "failed to open subdirectory during remove");
                    const dup = dupName(name) orelse {
                        _ = wasi.fd_close(cfd);
                        return setIoErr(out, "out of memory in removeAll");
                    };
                    stack[depth] = .{
                        .dir_fd = cfd,
                        .parent_fd = top.dir_fd,
                        .name_ptr = dup,
                        .name_len = name.len,
                    };
                    depth += 1;
                    pushed_child = true;
                    scan_done = true;
                    break;
                } else {
                    const uerr = wasi.path_unlink_file(top.dir_fd, name.ptr, name.len);
                    if (uerr != wasi.ERRNO_SUCCESS and uerr != wasi.ERRNO_NOENT) {
                        return setIoErr(out, "failed to unlink child during remove");
                    }
                }
            }
            if (used < rbuf.len) scan_done = true;
        }
        if (!pushed_child) {
            depth -= 1;
            const frame = stack[depth];
            _ = wasi.fd_close(frame.dir_fd);
            const rerr = wasi.path_remove_directory(frame.parent_fd, frame.name_ptr.?, frame.name_len);
            lc.wFree(frame.name_ptr);
            if (rerr != wasi.ERRNO_SUCCESS and rerr != wasi.ERRNO_NOENT) {
                return setIoErr(out, "failed to remove directory");
            }
        }
    }
    out.value = abi.tkyUnit();
    return .ok;
}

pub export fn tky_fs_readlink(path: TkyVal, out: *TkyOutcome) callconv(.c) TkyStatus {
    var path_buf: [4096]u8 = undefined;
    const rp = resolveWasiPath(strOf(path), &path_buf) orelse return setIoErr(out, "no WASI preopen for readlink");
    var buf: [4096]u8 = undefined;
    var used: usize = 0;
    if (wasi.path_readlink(rp.dir_fd, rp.rel.ptr, rp.rel.len, &buf, buf.len, &used) != wasi.ERRNO_SUCCESS) {
        return setIoErr(out, "readlink failed");
    }
    out.value = string.tky_str_new(&buf, used);
    return .ok;
}

pub export fn tky_fs_chmod(_: TkyVal, mode: i64, out: *TkyOutcome) callconv(.c) TkyStatus {
    if (mode < 0 or mode > 0o7777) return setIoErr(out, "invalid chmod mode");
    return setIoErr(out, "fs.chmod is unsupported on wasm32-wasi");
}

pub export fn tky_fs_mkdtemp(prefix: TkyVal, out: *TkyOutcome) callconv(.c) TkyStatus {
    const pfx = strOf(prefix);
    var buf: [512]u8 = undefined;
    var path_buf: [4096]u8 = undefined;
    const hex_chars = "0123456789abcdef";
    var attempt: usize = 0;
    while (attempt < 64) : (attempt += 1) {
        var rnd: [12]u8 = undefined;
        if (wasi.random_get(&rnd, rnd.len) != wasi.ERRNO_SUCCESS) {
            return setIoErr(out, "wasi random_get failed");
        }
        var hex: [24]u8 = undefined;
        for (rnd, 0..) |b, i| {
            hex[i * 2] = hex_chars[b >> 4];
            hex[i * 2 + 1] = hex_chars[b & 0x0f];
        }
        const p = std.fmt.bufPrint(&buf, "{s}{s}", .{ pfx, hex }) catch return setIoErr(out, "mkdtemp path too long");
        const rp = resolveWasiPath(p, &path_buf) orelse return setIoErr(out, "no WASI preopen for mkdtemp");
        if (std.mem.eql(u8, rp.rel, ".")) return setIoErr(out, "invalid mkdtemp path");
        const err = wasi.path_create_directory(rp.dir_fd, rp.rel.ptr, rp.rel.len);
        if (err == wasi.ERRNO_SUCCESS) {
            out.value = string.tky_str_new(p.ptr, p.len);
            return .ok;
        }
        if (err != wasi.ERRNO_EXIST) {
            return setIoErr(out, "mkdtemp failed");
        }
    }
    return setIoErr(out, "mkdtemp exhausted retries");
}

pub export fn tky_io_println(s: TkyVal) callconv(.c) void {
    const bytes = strOf(s);
    if (bytes.len > 0) _ = wasi.writeAll(1, bytes);
    _ = wasi.writeAll(1, "\n");
}

pub export fn tky_io_print(s: TkyVal) callconv(.c) void {
    const bytes = strOf(s);
    if (bytes.len > 0) _ = wasi.writeAll(1, bytes);
}

pub export fn tky_io_eprintln(s: TkyVal) callconv(.c) void {
    const bytes = strOf(s);
    if (bytes.len > 0) _ = wasi.writeAll(2, bytes);
    _ = wasi.writeAll(2, "\n");
}

pub export fn tky_io_write_stdout_bytes(buf: TkyVal) callconv(.c) void {
    if (abi.tkyValAsObj(buf, abi.TKY_OBJ_MUT_BUF)) |obj| {
        const b: *const TkyBuf = @ptrCast(@alignCast(obj));
        if (b.data) |d| _ = wasi.writeAll(1, d[0..b.len]);
    }
}

pub export fn tky_io_read_line(out: *TkyOutcome) callconv(.c) TkyStatus {
    var cap: usize = 128;
    var len: usize = 0;
    var ptr: ?[*]u8 = @ptrCast(lc.wMalloc(cap) orelse return setIoErr(out, "oom"));
    defer if (ptr) |p| lc.wFree(p);
    while (true) {
        if (g_stdin_pos >= g_stdin_len) {
            const n = stdinRefill();
            if (n < 0) return setIoErr(out, "failed to read line from stdin");
            if (n == 0) break;
        }
        const avail = g_stdin_buf[g_stdin_pos..g_stdin_len];
        const nl = std.mem.indexOfScalar(u8, avail, '\n');
        const take = if (nl) |idx| idx + 1 else avail.len;
        if (take > MAX_WASM_LINE_BYTES - len) return setIoErr(out, "stdin line exceeds maximum length");
        if (len + take > cap) {
            var ncap = cap;
            while (ncap < len + take) {
                ncap = std.math.mul(usize, ncap, 2) catch return setIoErr(out, "oom");
                if (ncap > MAX_WASM_LINE_BYTES) ncap = MAX_WASM_LINE_BYTES;
            }
            const next = lc.wRealloc(ptr, ncap) orelse return setIoErr(out, "oom");
            ptr = @ptrCast(next);
            cap = ncap;
        }
        @memcpy(ptr.?[len .. len + take], avail[0..take]);
        len += take;
        g_stdin_pos += take;
        if (nl != null) break;
    }
    out.value = string.tky_str_new(ptr, len);
    return .ok;
}

pub export fn tky_io_read_bytes(n: i64, out: *TkyOutcome) callconv(.c) TkyStatus {
    if (n <= 0) {
        out.value = string.tky_str_new("", 0);
        return .ok;
    }
    const want: usize = std.math.cast(usize, n) orelse return setIoErr(out, "read_bytes count overflow");
    if (want > MAX_WASM_READ_BYTES) return setIoErr(out, "read_bytes count exceeds maximum");
    const raw = lc.wMalloc(want) orelse return setIoErr(out, "out of memory in readBytes");
    defer lc.wFree(raw);
    const buf: [*]u8 = @ptrCast(raw);
    var total: usize = 0;
    while (total < want) {
        if (g_stdin_pos < g_stdin_len) {
            const take = @min(want - total, g_stdin_len - g_stdin_pos);
            @memcpy(buf[total .. total + take], g_stdin_buf[g_stdin_pos .. g_stdin_pos + take]);
            g_stdin_pos += take;
            total += take;
            continue;
        }
        const got = wasi.readSome(0, buf[total..want]);
        if (got < 0) return setIoErr(out, "failed to read bytes from stdin");
        if (got == 0) return setIoErr(out, "unexpected EOF in readBytes");
        total += @intCast(got);
    }
    out.value = string.tky_str_new(buf, total);
    return .ok;
}

pub export fn tky_io_read_stdin_bytes(out: *TkyOutcome) callconv(.c) TkyStatus {
    var cap: usize = 4096;
    var len: usize = 0;
    var ptr: ?[*]u8 = @ptrCast(lc.wMalloc(cap) orelse return setIoErr(out, "stdin read failed"));
    defer if (ptr) |p| lc.wFree(p);
    if (g_stdin_pos < g_stdin_len) {
        const take = g_stdin_len - g_stdin_pos;
        if (take > MAX_WASM_READ_BYTES) return setIoErr(out, "stdin read exceeds maximum");
        if (take > cap) {
            const next = lc.wRealloc(ptr, take) orelse return setIoErr(out, "stdin read failed");
            ptr = @ptrCast(next);
            cap = take;
        }
        @memcpy(ptr.?[0..take], g_stdin_buf[g_stdin_pos..g_stdin_len]);
        len = take;
        g_stdin_pos = 0;
        g_stdin_len = 0;
    }
    while (true) {
        if (len >= MAX_WASM_READ_BYTES) return setIoErr(out, "stdin read exceeds maximum");
        if (cap == len) {
            var ncap = std.math.mul(usize, cap, 2) catch return setIoErr(out, "stdin read failed");
            if (ncap > MAX_WASM_READ_BYTES) ncap = MAX_WASM_READ_BYTES;
            if (ncap <= cap) return setIoErr(out, "stdin read exceeds maximum");
            const next = lc.wRealloc(ptr, ncap) orelse return setIoErr(out, "stdin read failed");
            ptr = @ptrCast(next);
            cap = ncap;
        }
        const want = @min(cap - len, MAX_WASM_READ_BYTES - len);
        const n = wasi.readSome(0, ptr.?[len .. len + want]);
        if (n < 0) return setIoErr(out, "stdin read failed");
        if (n == 0) break;
        len += @intCast(n);
    }
    out.value = buffer.tky_mut_buf_from_raw(ptr.?, len);
    return .ok;
}

pub export fn tky_io_is_tty(_: i64) callconv(.c) bool {
    return false;
}

pub export fn tky_todo_panic(msg: TkyVal) callconv(.c) void {
    _ = wasi.writeAll(2, "TODO: ");
    _ = wasi.writeAll(2, strOf(msg));
    _ = wasi.writeAll(2, "\n");
    lc.wAbort();
}

pub export fn tky_contract_panic(msg: TkyVal) callconv(.c) void {
    _ = wasi.writeAll(2, "CONTRACT: ");
    _ = wasi.writeAll(2, strOf(msg));
    _ = wasi.writeAll(2, "\n");
    lc.wAbort();
}

pub export fn tky_cov_init(_: i64) callconv(.c) void {}
pub export fn tky_cov_hit(_: i64) callconv(.c) void {}
pub export fn tky_cov_dump(_: TkyVal) callconv(.c) void {}

pub export fn tky_proc_set_exit_code(code: i64) callconv(.c) void {
    g_exit_code = @truncate(code);
}

pub export fn tky_proc_get_exit_code() callconv(.c) c_int {
    return g_exit_code;
}

pub export fn tky_runtime_main_ok() callconv(.c) bool {
    return fiber.g_main_ok;
}

pub export fn tky_test_assert_eq(a: TkyVal, b: TkyVal) callconv(.c) void {
    if (!rc.tky_val_eq(a, b)) {
        _ = wasi.writeAll(2, "TEST ASSERTION FAILED\n");
        lc.wExit(1);
    }
}

pub export fn tky_test_assert_true(cond: bool) callconv(.c) void {
    if (!cond) {
        _ = wasi.writeAll(2, "TEST ASSERTION FAILED: expected true, got false\n");
        lc.wExit(1);
    }
}

pub export fn tky_rt_self_exe_path() callconv(.c) [*:0]const u8 {
    return "tky.wasm";
}

pub export fn tky_rt_tmp_path(target: ?[*:0]const u8) callconv(.c) [*:0]const u8 {
    g_tmp_counter += 1;
    const t = if (target) |p| std.mem.span(p) else "tmp";
    const s = std.fmt.bufPrint(&g_last_str_buf, "{s}.tmp.{d}\x00", .{ t, g_tmp_counter }) catch return "/tmp/tky.tmp";
    return @ptrCast(s.ptr);
}

pub export fn tky_rt_atomic_rename(src: ?[*:0]const u8, dst: ?[*:0]const u8) callconv(.c) i64 {
    var src_buf: [4096]u8 = undefined;
    var dst_buf: [4096]u8 = undefined;
    const s = resolveWasiPath(std.mem.span(src orelse return -1), &src_buf) orelse return -1;
    const d = resolveWasiPath(std.mem.span(dst orelse return -1), &dst_buf) orelse return -1;
    return if (wasi.path_rename(s.dir_fd, s.rel.ptr, s.rel.len, d.dir_fd, d.rel.ptr, d.rel.len) == wasi.ERRNO_SUCCESS) 0 else -1;
}

pub export fn tky_rt_unlink_file(path: ?[*:0]const u8) callconv(.c) i64 {
    const p = path orelse return 0;
    const span = std.mem.span(p);
    if (span.len == 0) return 0;
    var path_buf: [4096]u8 = undefined;
    const rp = resolveWasiPath(span, &path_buf) orelse return -1;
    const err = wasi.path_unlink_file(rp.dir_fd, rp.rel.ptr, rp.rel.len);
    if (err == wasi.ERRNO_SUCCESS or err == wasi.ERRNO_NOENT) return 0;
    return -1;
}

pub export fn tky_rt_copy_atomic(_: ?[*:0]const u8, _: ?[*:0]const u8) callconv(.c) i64 {
    return -1;
}

pub export fn tky_rt_file_content_sig_with(path: ?[*:0]const u8, _: ?[*:0]const u8, _: TkyFileDigest) callconv(.c) [*:0]const u8 {
    var path_buf: [4096]u8 = undefined;
    const rp = resolveWasiPath(std.mem.span(path orelse return ""), &path_buf) orelse return "";
    var fd: i32 = -1;
    if (wasi.path_open(rp.dir_fd, wasi.LOOKUPFLAGS_SYMLINK_FOLLOW, rp.rel.ptr, rp.rel.len, 0, wasi.RIGHTS_FILE_READ, 0, 0, &fd) != wasi.ERRNO_SUCCESS) return "";
    defer _ = wasi.fd_close(fd);
    var data: []u8 = undefined;
    if (!readAllFd(fd, &data)) return "";
    defer lc.wFree(data.ptr);
    var h: u64 = 14695981039346656037;
    for (data) |b| {
        h ^= b;
        h *%= 1099511628211;
    }
    const s = std.fmt.bufPrint(&g_last_str_buf, "{x:0>16}\x00", .{h}) catch return "";
    return @ptrCast(s.ptr);
}

pub export fn tky_rt_file_content_sig(path: ?[*:0]const u8, memo_dir: ?[*:0]const u8) callconv(.c) [*:0]const u8 {
    return tky_rt_file_content_sig_with(path, memo_dir, null);
}

pub export fn tky_rt_dir_stats(_: ?[*:0]const u8) callconv(.c) [*:0]const u8 {
    return "0,0";
}

pub export fn tky_rt_prune_cache(_: ?[*:0]const u8, _: i64, _: i64, _: i64) callconv(.c) [*:0]const u8 {
    return "0,0";
}

pub export fn tky_rt_maybe_auto_prune(_: ?[*:0]const u8, _: i64, _: i64, _: i64) callconv(.c) i64 {
    return 0;
}

// Crypto / compress bridge implementations for wasm32 linking parity (zero external imports).
pub export fn tky_crypto_dispatch_raw(_: i32, _: ?[*]const u8, _: usize, _: ?[*]const u8, _: usize, _: ?[*]u8, _: usize, _: ?*usize) callconv(.c) c_int {
    return -1;
}

pub export fn tky_crypto_bytes(
    op: i64,
    a_ptr: ?[*]const u8,
    al: usize,
    b_ptr: ?[*]const u8,
    bl: usize,
    _: ?[*]const u8,
    _: usize,
    n: i64,
    out_ptr: ?[*]u8,
    cap: usize,
) callconv(.c) usize {
    const out = out_ptr orelse return 0;
    const a: []const u8 = if (a_ptr) |p| p[0..al] else &.{};
    const b: []const u8 = if (b_ptr) |p| p[0..bl] else &.{};
    switch (op) {
        1 => {
            if (cap < 32) return 0;
            std.crypto.hash.sha2.Sha256.hash(a, out[0..32], .{});
            return 32;
        },
        2 => {
            if (cap < 64) return 0;
            std.crypto.hash.sha2.Sha512.hash(a, out[0..64], .{});
            return 64;
        },
        3 => {
            if (cap < 32) return 0;
            std.crypto.auth.hmac.sha2.HmacSha256.create(out[0..32], b, a);
            return 32;
        },
        4 => {
            if (cap < 64) return 0;
            std.crypto.auth.hmac.sha2.HmacSha512.create(out[0..64], b, a);
            return 64;
        },
        5 => {
            if (cap < 1) return 0;
            var diff: u8 = if (a.len == b.len) 0 else 1;
            const diff_ptr: *volatile u8 = &diff;
            const m = @min(a.len, b.len);
            for (0..m) |i| {
                const av: *const volatile u8 = &a[i];
                const bv: *const volatile u8 = &b[i];
                diff_ptr.* |= av.* ^ bv.*;
            }
            out[0] = if (diff_ptr.* == 0) 1 else 0;
            return 1;
        },
        9 => {
            if (n < 1 or n > 8160) return 0;
            const want: usize = std.math.cast(usize, n) orelse return 0;
            if (cap < want or a.len != 32) return 0;
            std.crypto.kdf.hkdf.HkdfSha256.expand(out[0..want], b, a[0..32].*);
            return want;
        },
        10 => {
            if (cap < 16) return 0;
            std.crypto.hash.Md5.hash(a, out[0..16], .{});
            return 16;
        },
        11 => {
            if (cap < 20) return 0;
            std.crypto.hash.Sha1.hash(a, out[0..20], .{});
            return 20;
        },
        else => return 0,
    }
}

pub export fn tky_crypto_file_digest(_: c_int, _: [*]u8, _: *u64) callconv(.c) bool {
    return false;
}
pub export fn tky_compress_dispatch_raw(_: i64, _: ?[*]const u8, _: usize, _: i64, _: ?*?[*]u8, _: ?*usize) callconv(.c) c_int {
    return -1;
}
pub export fn tky_compress_free(ptr: ?[*]u8, _: usize) callconv(.c) void {
    if (ptr) |p| lc.wFree(p);
}

// ============================================================================
// JSPI / Zig-Wasm32 Entry & Wrapper Helpers
// ============================================================================

pub export fn tky_wasm_init_args() callconv(.c) void {
    initWasiArgsOnce();
}

pub export fn tky_wasm_proc_exit(code: c_int) callconv(.c) noreturn {
    wasi.proc_exit(@bitCast(code));
}

fn defaultWasmStderrWrite(ptr: [*]const u8, len: usize) callconv(.c) void {
    _ = wasi.writeAll(2, ptr[0..len]);
}

comptime {
    @export(&defaultWasmStderrWrite, .{ .name = "tky_wasm_stderr_write", .linkage = .weak });
}

pub export fn cabi_realloc(old_ptr: ?*anyopaque, old_size: usize, align_req: usize, new_size: usize) callconv(.c) ?*anyopaque {
    const eff_align: usize = if (align_req == 0) 1 else align_req;
    if ((eff_align & (eff_align - 1)) != 0) lc.wAbort();
    if (new_size == 0) {
        if (old_ptr) |p| lc.wFree(p);
        return @ptrFromInt(eff_align);
    }
    if (old_ptr == null or old_size == 0) {
        return lc.wMallocAligned(new_size, eff_align) orelse lc.wAbort();
    }
    if (eff_align <= 16) {
        return lc.wRealloc(old_ptr, new_size) orelse lc.wAbort();
    }
    const next = lc.wMallocAligned(new_size, eff_align) orelse lc.wAbort();
    const copy_len = @min(old_size, new_size);
    const dst: [*]u8 = @ptrCast(next);
    const src: [*]const u8 = @ptrCast(old_ptr.?);
    @memcpy(dst[0..copy_len], src[0..copy_len]);
    lc.wFree(old_ptr);
    return next;
}

pub export fn tky_wasm_retain(tag: u32, payload: u64) callconv(.c) void {
    const v = TkyVal{ .tag = tag, ._pad = 0, .payload = .{ .u64_val = payload } };
    _ = rc.retain(v);
}

pub export fn tky_wasm_str_alloc_uninit(byte_len: u32) callconv(.c) ?*abi.TkyObjHeader {
    const n: usize = byte_len;
    if (n > std.math.maxInt(usize) - @sizeOf(TkyString) - 1) return null;
    const hdr = rc.allocObjUninit(@sizeOf(TkyString) + n + 1, abi.TKY_OBJ_STRING, 0, null);
    const s: *TkyString = @ptrCast(@alignCast(hdr));
    s.len = n;
    s.dataPtr()[n] = 0;
    return hdr;
}

pub export fn tky_wasm_box_new(kind: u32, tag: u32, len: u32, fields_ptr: ?[*]const TkyVal) callconv(.c) ?*abi.TkyObjHeader {
    return rc.tky_box_new_obj(kind, tag, len, fields_ptr);
}

pub export fn tky_wasm_arr_new(len: u32, fields_ptr: ?[*]const TkyVal) callconv(.c) ?*abi.TkyObjHeader {
    const v = collections.tky_array_new(len, fields_ptr);
    return v.payload.obj;
}

pub export fn tky_wasm_arr_get(arr_tag: u32, arr_val: u64, idx: i64, out: *TkyVal) callconv(.c) void {
    const arr = TkyVal{ .tag = arr_tag, ._pad = 0, .payload = .{ .u64_val = arr_val } };
    out.* = collections.tky_array_get(arr, idx);
}

pub export fn tky_wasm_arr_alloc(kind: u32, len: u32) callconv(.c) ?*abi.TkyObjHeader {
    const v = collections.arrAlloc(kind, len);
    v.len = 0;
    return &v.hdr;
}

pub export fn tky_wasm_slab_alloc(len: i64) callconv(.c) ?*abi.TkyObjHeader {
    const v = buffer.tky_slab_alloc_i64(len);
    return v.payload.obj;
}

pub export fn tky_wasm_env_clone(env: ?*const abi.TkyEnv) callconv(.c) *abi.TkyEnv {
    const out = tky_wasm_env_new();
    if (env) |e| {
        for (0..abi.MAX_CAPS) |i| {
            out.caps[i] = rc.retain(e.caps[i]);
        }
    }
    return out;
}

pub export fn tky_wasm_layer_single(slot: i64, tag: u32, payload: u64) callconv(.c) ?*abi.TkyObjHeader {
    if (slot < 0) return null;
    const vt = TkyVal{ .tag = tag, ._pad = 0, .payload = .{ .u64_val = payload } };
    const l = rc.tky_layer_single(@truncate(@as(u64, @bitCast(slot))), vt);
    return l.payload.obj;
}

pub export fn tky_wasm_env_apply_layer(dst: *abi.TkyEnv, src: *const abi.TkyEnv, tag: u32, payload: u64) callconv(.c) void {
    if (@intFromPtr(dst) != @intFromPtr(src)) {
        for (0..abi.MAX_CAPS) |i| {
            const next = rc.retain(src.caps[i]);
            const old = dst.caps[i];
            dst.caps[i] = next;
            rc.release(old);
        }
    }
    const layer = TkyVal{ .tag = tag, ._pad = 0, .payload = .{ .u64_val = payload } };
    const obj = abi.tkyValAsObj(layer, abi.TKY_OBJ_LAYER) orelse return;
    const l: *const abi.TkyLayer = @ptrCast(@alignCast(obj));
    const entries = l.entriesConstPtr();
    for (0..l.count) |i| {
        const slot = entries[i].cap_slot;
        if (slot < abi.MAX_CAPS) {
            const next = rc.retain(entries[i].vtable);
            const old = dst.caps[slot];
            dst.caps[slot] = next;
            rc.release(old);
        }
    }
}

extern "tky_host" fn js_closure_call(
    cb_id: i32,
    ctx: ?*abi.TkyFiberCtx,
    env: ?*const abi.TkyEnv,
    argc: u32,
    argv: ?[*]const TkyVal,
    out: ?*TkyOutcome,
) callconv(.c) c_int;

fn jsClosureTrampoline(
    ctx: ?*abi.TkyFiberCtx,
    env: ?*const abi.TkyEnv,
    captures: ?[*]const TkyVal,
    argc: u32,
    argv: ?[*]const TkyVal,
    out: ?*TkyOutcome,
) callconv(.c) c_int {
    const caps = captures orelse return abi.TKY_DONE_ERR;
    const cb_id: i32 = @truncate(caps[0].payload.i64_val);
    return js_closure_call(cb_id, ctx, env, argc, argv, out);
}

pub export fn tky_wasm_make_js_closure(cb_id: i32) callconv(.c) ?*abi.TkyObjHeader {
    const cap = [_]TkyVal{abi.tkyInt(cb_id)};
    const cl = rc.tky_closure_new(jsClosureTrampoline, 1, &cap);
    return cl.payload.obj;
}

pub export fn tky_wasm_fiber_ctx_new() callconv(.c) *abi.TkyFiberCtx {
    const raw = lc.wCalloc(1, @sizeOf(abi.TkyFiberCtx)) orelse lc.wAbort();
    const ctx: *abi.TkyFiberCtx = @ptrCast(@alignCast(raw));
    ctx.* = .{
        .reductions = abi.REDUCTION_BUDGET,
        .cancelled = 0,
        .worker_id = 0,
        .cancel_mask_depth = 0,
        .fiber = null,
        .fuel = abi.SINGLE_FIBER_FUEL_BUDGET,
    };
    return ctx;
}

pub export fn tky_wasm_fiber_ctx_free(ctx: ?*abi.TkyFiberCtx) callconv(.c) void {
    if (ctx) |c| lc.wFree(c);
}

pub export fn tky_wasm_env_new() callconv(.c) *abi.TkyEnv {
    const raw = lc.wCalloc(1, @sizeOf(abi.TkyEnv)) orelse lc.wAbort();
    const env: *abi.TkyEnv = @ptrCast(@alignCast(raw));
    env.* = .{};
    return env;
}

pub export fn tky_wasm_env_free(env: ?*abi.TkyEnv) callconv(.c) void {
    if (env) |e| {
        for (0..abi.MAX_CAPS) |i| {
            rc.release(e.caps[i]);
            e.caps[i] = abi.tkyUnit();
        }
        lc.wFree(e);
    }
}

pub export fn tky_wasm_alloc_raw(size: u32, alignment: u32) callconv(.c) ?*anyopaque {
    const eff_align: usize = if (alignment == 0) 16 else alignment;
    if ((eff_align & (eff_align - 1)) != 0) lc.wAbort();
    return lc.wMallocAligned(size, eff_align) orelse lc.wAbort();
}

pub export fn tky_wasm_free_raw(ptr: ?*anyopaque) callconv(.c) void {
    lc.wFree(ptr);
}

pub export fn tky_wasm_release(tag: u32, payload: u64) callconv(.c) void {
    const v = TkyVal{ .tag = tag, ._pad = 0, .payload = .{ .u64_val = payload } };
    rc.release(v);
}

const os_wasm32_script_apis = @import("os_wasm32_script_apis.zig");
pub const tky_fs_mkdir = os_wasm32_script_apis.tky_fs_mkdir;
pub const tky_fs_cwd = os_wasm32_script_apis.tky_fs_cwd;
pub const tky_fs_rename = os_wasm32_script_apis.tky_fs_rename;
pub const tky_sys_pid = os_wasm32_script_apis.tky_sys_pid;
pub const tky_sys_is_pid_alive = os_wasm32_script_apis.tky_sys_is_pid_alive;
pub const tky_sys_kill = os_wasm32_script_apis.tky_sys_kill;
pub const tky_sys_trap_signals = os_wasm32_script_apis.tky_sys_trap_signals;
pub const tky_sys_untrap_signals = os_wasm32_script_apis.tky_sys_untrap_signals;
pub const tky_sys_take_signal = os_wasm32_script_apis.tky_sys_take_signal;
pub const tky_sys_wait_signal = os_wasm32_script_apis.tky_sys_wait_signal;
pub const tky_sys_os = os_wasm32_script_apis.tky_sys_os;
pub const tky_sys_arch = os_wasm32_script_apis.tky_sys_arch;
pub const tky_sys_hostname = os_wasm32_script_apis.tky_sys_hostname;
pub const tky_proc_exec = os_wasm32_script_apis.tky_proc_exec;
pub const tky_proc_spawn = os_wasm32_script_apis.tky_proc_spawn;
pub const tky_proc_wait = os_wasm32_script_apis.tky_proc_wait;
pub const tky_proc_kill = os_wasm32_script_apis.tky_proc_kill;
pub const tky_proc_pipe = os_wasm32_script_apis.tky_proc_pipe;
comptime {
    _ = @import("os_wasm32_script_apis.zig");
}
