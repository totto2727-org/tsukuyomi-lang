const std = @import("std");
const builtin = @import("builtin");
const abi = @import("abi.zig");
const rc = @import("rc.zig");
const buffer = @import("buffer.zig");
const collections = @import("collections.zig");
const string = @import("string.zig");
const fiber = @import("fiber.zig");

pub const TkyStatus = abi.TkyStatus;
pub const TkyVal = abi.TkyVal;
pub const TkyString = abi.TkyString;
const TkyVec = abi.TkyVec;
pub const TkyBuf = abi.TkyBuf;
pub const TkyOutcome = abi.TkyOutcome;
const TkyFileDigest = abi.TkyFileDigest;

pub const is_darwin = builtin.target.os.tag.isDarwin();
pub const is_linux = builtin.target.os.tag == .linux;

pub const STDIN_FILENO: std.c.fd_t = 0;
pub const STDOUT_FILENO: std.c.fd_t = 1;
pub const STDERR_FILENO: std.c.fd_t = 2;

pub const EEXIST: c_int = @backingInt(std.c.E.EXIST);
pub const EINTR: c_int = @backingInt(std.c.E.INTR);
const ENOENT: c_int = @backingInt(std.c.E.NOENT);
const ENOSYS: c_int = @backingInt(std.c.E.NOSYS);

// ============================================================================
// Libc & Platform Declarations Missing from Zig 0.17.1 std.c
// ============================================================================

pub extern "c" fn snprintf(buf: [*]u8, size: usize, fmt: [*:0]const u8, ...) c_int;
pub extern "c" fn strerror(errnum: c_int) [*:0]const u8;
extern "c" fn time(tloc: ?*std.c.time_t) std.c.time_t;
extern "c" fn fseek(stream: *std.c.FILE, offset: c_long, whence: c_int) c_int;
extern "c" fn ftell(stream: *std.c.FILE) c_long;
extern "c" fn rewind(stream: *std.c.FILE) void;
pub extern "c" fn ferror(stream: *std.c.FILE) c_int;
extern "c" fn clearerr(stream: *std.c.FILE) void;
extern "c" fn fflush(stream: ?*std.c.FILE) c_int;
extern "c" fn fputc(ch: c_int, stream: *std.c.FILE) c_int;
extern "c" fn fputs(s: [*:0]const u8, stream: *std.c.FILE) c_int;
extern "c" fn fprintf(stream: *std.c.FILE, fmt: [*:0]const u8, ...) c_int;
pub extern "c" fn fileno(stream: *std.c.FILE) c_int;
extern "c" fn getline(lineptr: *?[*:0]u8, n: *usize, stream: *std.c.FILE) isize;
pub extern "c" fn mkdtemp(template: [*:0]u8) ?[*:0]u8;
pub extern "c" fn dirfd(dirp: *std.c.DIR) c_int;
extern "c" fn fdopen(fd: std.c.fd_t, mode: [*:0]const u8) ?*std.c.FILE;
pub extern "c" fn geteuid() c_uint;

extern "c" fn _NSGetEnviron() ?*?[*:null]?[*:0]u8;
extern "c" fn _NSGetExecutablePath(buf: [*]u8, bufsize: *u32) c_int;

extern "c" var __stdinp: *std.c.FILE;
extern "c" var __stdoutp: *std.c.FILE;
extern "c" var __stderrp: *std.c.FILE;
extern "c" var stdin: *std.c.FILE;
extern "c" var stdout: *std.c.FILE;
extern "c" var stderr: *std.c.FILE;

inline fn cStdin() *std.c.FILE {
    return if (comptime is_darwin) __stdinp else stdin;
}

inline fn cStdout() *std.c.FILE {
    return if (comptime is_darwin) __stdoutp else stdout;
}

inline fn cStderr() *std.c.FILE {
    return if (comptime is_darwin) __stderrp else stderr;
}

const LinuxSpawnFileActions = extern struct {
    __allocated: c_int = 0,
    __used: c_int = 0,
    __actions: ?*anyopaque = null,
    __pad: [16]c_int = @splat(0),
};

pub const SpawnFileActions = if (is_darwin) std.c.posix_spawn_file_actions_t else LinuxSpawnFileActions;

pub extern "c" fn posix_spawn_file_actions_init(actions: *SpawnFileActions) c_int;
pub extern "c" fn posix_spawn_file_actions_destroy(actions: *SpawnFileActions) c_int;
pub extern "c" fn posix_spawn_file_actions_addclose(actions: *SpawnFileActions, filedes: std.c.fd_t) c_int;
pub extern "c" fn posix_spawn_file_actions_adddup2(actions: *SpawnFileActions, filedes: std.c.fd_t, newfiledes: std.c.fd_t) c_int;
pub extern "c" fn posix_spawnp(
    pid: *std.c.pid_t,
    path: [*:0]const u8,
    actions: ?*const SpawnFileActions,
    attr: ?*const anyopaque,
    argv: [*:null]const ?[*:0]const u8,
    envp: [*:null]const ?[*:0]const u8,
) c_int;

// Unified stat wrapper: Darwin uses std.c.Stat directly; Linux uses statx
// because std.c.Stat is void in Zig 0.17.1.
pub const FsStat = if (is_darwin) std.c.Stat else extern struct {
    dev: u64 = 0,
    ino: u64 = 0,
    nlink: u64 = 0,
    mode: u32 = 0,
    uid: u32 = 0,
    size: i64 = 0,
    blocks: i64 = 0,
    mtime_sec: i64 = 0,
    mtime_nsec: i64 = 0,
    ctime_sec: i64 = 0,
    ctime_nsec: i64 = 0,
};

fn linuxMakeDev(major: u32, minor: u32) u64 {
    return ((@as(u64, major) & 0x0000_0fff) << 8) |
        ((@as(u64, major) & 0xffff_f000) << 32) |
        (@as(u64, minor) & 0x0000_00ff) |
        ((@as(u64, minor) & 0xffff_ff00) << 12);
}

fn linuxStatxToFsStat(sx: *const std.os.linux.Statx) FsStat {
    return .{
        .dev = linuxMakeDev(sx.dev_major, sx.dev_minor),
        .ino = sx.ino,
        .nlink = sx.nlink,
        .mode = sx.mode,
        .uid = sx.uid,
        .size = @bitCast(sx.size),
        .blocks = @bitCast(sx.blocks),
        .mtime_sec = sx.mtime.sec,
        .mtime_nsec = sx.mtime.nsec,
        .ctime_sec = sx.ctime.sec,
        .ctime_nsec = sx.ctime.nsec,
    };
}

const linux_statx_mask: std.os.linux.STATX = if (is_linux) .{
    .TYPE = true,
    .MODE = true,
    .UID = true,
    .NLINK = true,
    .INO = true,
    .SIZE = true,
    .BLOCKS = true,
    .MTIME = true,
    .CTIME = true,
} else undefined;

pub fn statPath(path: [*:0]const u8, st: *FsStat) c_int {
    if (comptime is_darwin) {
        return std.c.stat(path, st);
    } else {
        var sx: std.os.linux.Statx = undefined;
        const r = std.c.statx(std.c.AT.FDCWD, path, 0, linux_statx_mask, &sx);
        if (r == 0) st.* = linuxStatxToFsStat(&sx);
        return r;
    }
}

pub fn lstatPath(path: [*:0]const u8, st: *FsStat) c_int {
    if (comptime is_darwin) {
        return std.c.fstatat(std.c.AT.FDCWD, path, st, std.c.AT.SYMLINK_NOFOLLOW);
    } else {
        var sx: std.os.linux.Statx = undefined;
        const r = std.c.statx(std.c.AT.FDCWD, path, std.c.AT.SYMLINK_NOFOLLOW, linux_statx_mask, &sx);
        if (r == 0) st.* = linuxStatxToFsStat(&sx);
        return r;
    }
}

pub fn fstatFd(fd: std.c.fd_t, st: *FsStat) c_int {
    if (comptime is_darwin) {
        return std.c.fstat(fd, st);
    } else {
        var sx: std.os.linux.Statx = undefined;
        const r = std.c.statx(fd, "", std.c.AT.EMPTY_PATH, linux_statx_mask, &sx);
        if (r == 0) st.* = linuxStatxToFsStat(&sx);
        return r;
    }
}

pub fn fstatatNoFollow(dfd: std.c.fd_t, path: [*:0]const u8, st: *FsStat) c_int {
    if (comptime is_darwin) {
        return std.c.fstatat(dfd, path, st, std.c.AT.SYMLINK_NOFOLLOW);
    } else {
        var sx: std.os.linux.Statx = undefined;
        const r = std.c.statx(dfd, path, std.c.AT.SYMLINK_NOFOLLOW, linux_statx_mask, &sx);
        if (r == 0) st.* = linuxStatxToFsStat(&sx);
        return r;
    }
}

inline fn statMtimeSec(st: *const FsStat) i64 {
    return if (comptime is_darwin) @intCast(st.mtime().sec) else st.mtime_sec;
}

inline fn statMtimeNsec(st: *const FsStat) i64 {
    return if (comptime is_darwin) @intCast(st.mtime().nsec) else st.mtime_nsec;
}

inline fn statCtimeSec(st: *const FsStat) i64 {
    return if (comptime is_darwin) @intCast(st.ctime().sec) else st.ctime_sec;
}

inline fn statCtimeNsec(st: *const FsStat) i64 {
    return if (comptime is_darwin) @intCast(st.ctime().nsec) else st.ctime_nsec;
}

pub inline fn statDevI64(st: *const FsStat) i64 {
    return if (comptime is_darwin) @intCast(st.dev) else @bitCast(st.dev);
}

inline fn statDevU64(st: *const FsStat) u64 {
    return if (comptime is_darwin) @intCast(st.dev) else st.dev;
}

pub inline fn statInoI64(st: *const FsStat) i64 {
    return @bitCast(st.ino);
}

pub inline fn statNlinkI64(st: *const FsStat) i64 {
    return if (comptime is_darwin) @intCast(st.nlink) else @bitCast(st.nlink);
}

pub inline fn statModeU32(st: *const FsStat) u32 {
    return @intCast(st.mode);
}

inline fn statUidI64(st: *const FsStat) i64 {
    return @intCast(st.uid);
}

pub inline fn statMtimeMs(st: *const FsStat) i64 {
    return statMtimeSec(st) *% 1000 +% @divTrunc(statMtimeNsec(st), 1_000_000);
}

inline fn statCtimeMs(st: *const FsStat) i64 {
    return statCtimeSec(st) *% 1000 +% @divTrunc(statCtimeNsec(st), 1_000_000);
}

pub fn fsIsRoot(st: *const FsStat, root: *const FsStat) bool {
    return st.dev == root.dev and st.ino == root.ino;
}

// ============================================================================
// Global State & Internal Exit-State Helpers (for fiber.zig)
// ============================================================================

pub var g_argc: c_int = 0;
pub var g_argv: ?[*]?[*:0]u8 = null;

const MAX_WALK_DEPTH: usize = 128;
pub const MAX_PROC_CAPTURE_BYTES: usize = 64 * 1024 * 1024;
pub const MAX_FS_READ_BYTES: usize = 512 * 1024 * 1024;
pub const MAX_FS_READ_HINT: usize = 4 * 1024 * 1024;

const CovTable = struct {
    counts: [*]u64,
    len: usize,
    next_retired: ?*CovTable = null,
};

var g_tmp_seq: u64 = 1;
pub var g_tky_umask_mu: std.c.pthread_mutex_t = std.c.PTHREAD_MUTEX_INITIALIZER;

var g_tky_cov_mu: std.c.pthread_mutex_t = std.c.PTHREAD_MUTEX_INITIALIZER;
var g_tky_cov_table: ?*CovTable = null;
var g_tky_cov_retired: ?*CovTable = null;

var g_tky_exit_code: c_int = 0;
var g_tky_main_ok: bool = false;

threadlocal var tl_cache_path_buf: [4096]u8 = @splat(0);
threadlocal var tl_cache_sig_buf: [160]u8 = @splat(0);
threadlocal var tl_cache_stats_buf: [96]u8 = @splat(0);

pub const empty_env = [_:null]?[*:0]const u8{null};

pub fn resetRuntimeExitState() void {
    @atomicStore(c_int, &g_tky_exit_code, 0, .monotonic);
    @atomicStore(bool, &g_tky_main_ok, false, .monotonic);
}

pub fn setMainOk(ok: bool) void {
    @atomicStore(bool, &g_tky_main_ok, ok, .monotonic);
}

pub fn getExitCode() c_int {
    return @atomicLoad(c_int, &g_tky_exit_code, .monotonic);
}

// ============================================================================
// Internal Utility Helpers
// ============================================================================

pub fn makeIoError(msg: ?[*:0]const u8, out: *TkyOutcome) TkyStatus {
    const s = string.tky_str_from_cstr(msg orelse "io error");
    out.value = rc.tky_box_new(abi.TKY_OBJ_ERROR, abi.BUILTIN_IO_ERROR_TAG, 1, @ptrCast(&s));
    rc.release(s);
    return .err;
}

pub fn getEnviron() ?[*:null]?[*:0]u8 {
    if (comptime is_darwin) {
        const ep_ptr = _NSGetEnviron() orelse return null;
        return ep_ptr.*;
    } else {
        return std.c.environ;
    }
}

pub fn openFileCloexec(path: [*:0]const u8, flags: std.c.O, mode: c_int, fmode: [*:0]const u8) ?*std.c.FILE {
    var f = flags;
    f.CLOEXEC = true;
    const fd = std.c.open(path, f, mode);
    if (fd < 0) return null;
    const fp = fdopen(fd, fmode) orelse {
        const saved = std.c._errno().*;
        _ = std.c.close(fd);
        std.c._errno().* = saved;
        return null;
    };
    return fp;
}

pub fn openDirCloexec(path: [*:0]const u8, nofollow: bool) ?*std.c.DIR {
    const fd = std.c.open(path, .{
        .ACCMODE = .RDONLY,
        .DIRECTORY = true,
        .CLOEXEC = true,
        .NOFOLLOW = nofollow,
    });
    if (fd < 0) return null;
    const d = std.c.fdopendir(fd) orelse {
        const saved = std.c._errno().*;
        _ = std.c.close(fd);
        std.c._errno().* = saved;
        return null;
    };
    return d;
}

pub fn openDirFdNoFollow(path: [*:0]const u8) std.c.fd_t {
    return std.c.open(path, .{
        .ACCMODE = .RDONLY,
        .DIRECTORY = true,
        .CLOEXEC = true,
        .NOFOLLOW = true,
    });
}

pub fn openDirAtNoFollow(dfd: std.c.fd_t, name: [*:0]const u8) std.c.fd_t {
    return std.c.openat(dfd, name, .{
        .ACCMODE = .RDONLY,
        .DIRECTORY = true,
        .CLOEXEC = true,
        .NOFOLLOW = true,
    });
}

fn formatTmpPath(p: [*:0]const u8, out: [*]u8, cap: usize) bool {
    if (cap == 0) return false;
    var rnd: [8]u8 = undefined;
    if (fillOsCsprng(&rnd, rnd.len) != 0) {
        out[0] = 0;
        return false;
    }
    const rnd_u64 = std.mem.readInt(u64, &rnd, .little);
    const seq = @atomicRmw(u64, &g_tmp_seq, .Add, 1, .monotonic);
    const pid_u: c_ulong = @intCast(std.c.getpid());
    const n = snprintf(out, cap, "%s.tmp.%lu.%llu.%016llx", p, pid_u, @as(c_ulonglong, seq), @as(c_ulonglong, rnd_u64));
    if (n <= 0 or @as(usize, @intCast(n)) >= cap) {
        out[0] = 0;
        return false;
    }
    return true;
}

fn writeAllFd(fd: std.c.fd_t, data: [*]const u8, len: usize) bool {
    var off: usize = 0;
    while (off < len) {
        const n = std.c.write(fd, data + off, len - off);
        if (n < 0) {
            if (std.c._errno().* == EINTR) continue;
            return false;
        }
        if (n == 0) return false;
        off += @intCast(n);
    }
    return true;
}

pub fn fsWriteBytesAtomic(p: [*:0]const u8, data: ?[*]const u8, len: usize, errbuf: *[512]u8) bool {
    var preserve_mode = false;
    var existing_mode: std.c.mode_t = 0o644;
    var st: FsStat = undefined;
    if (lstatPath(p, &st) == 0) {
        const mode = statModeU32(&st);
        if (std.c.S.ISLNK(mode)) {
            // Do not follow symlinks to inherit permissions or redirect writes;
            // replace the symlink atomically via temp file + rename below.
        } else if (!std.c.S.ISREG(mode)) {
            const fd = std.c.open(p, .{ .ACCMODE = .WRONLY, .NOFOLLOW = true, .CLOEXEC = true });
            if (fd < 0) {
                _ = snprintf(errbuf, errbuf.len, "failed to write file '%s': %s", p, strerror(std.c._errno().*));
                return false;
            }
            if (len > 0) {
                if (data) |ptr| {
                    if (!writeAllFd(fd, ptr, len)) {
                        const saved = std.c._errno().*;
                        _ = std.c.close(fd);
                        _ = snprintf(errbuf, errbuf.len, "write failed for '%s': %s", p, strerror(saved));
                        return false;
                    }
                }
            }
            if (std.c.close(fd) != 0) {
                _ = snprintf(errbuf, errbuf.len, "close failed for '%s': %s", p, strerror(std.c._errno().*));
                return false;
            }
            return true;
        } else {
            preserve_mode = true;
            existing_mode = @intCast(mode & 0o777);
        }
    }

    const plen = std.mem.len(p);
    const tcap = std.math.add(usize, plen, 96) catch {
        _ = snprintf(errbuf, errbuf.len, "path length overflow allocating temp path for '%s'", p);
        return false;
    };
    const tmp_raw = std.c.malloc(tcap) orelse {
        _ = snprintf(errbuf, errbuf.len, "out of memory allocating temp path for '%s'", p);
        return false;
    };
    defer std.c.free(tmp_raw);
    const tmp: [*:0]u8 = @ptrCast(tmp_raw);

    const open_mode: c_int = if (preserve_mode) @as(c_int, 0o600) else @as(c_int, 0o644);
    const flags: std.c.O = .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true, .CLOEXEC = true };
    var fd: std.c.fd_t = -1;
    var attempt: u32 = 0;
    while (attempt < 16) : (attempt += 1) {
        if (!formatTmpPath(p, tmp, tcap)) {
            _ = snprintf(errbuf, errbuf.len, "failed to format temp path for '%s'", p);
            return false;
        }
        fd = std.c.open(tmp, flags, open_mode);
        if (fd >= 0) break;
        if (std.c._errno().* != EEXIST) break;
    }
    if (fd < 0) {
        const saved = std.c._errno().*;
        _ = snprintf(errbuf, errbuf.len, "failed to create temp file for '%s': %s", p, strerror(saved));
        return false;
    }
    if (preserve_mode) {
        if (std.c.fchmod(fd, existing_mode) != 0) {
            const saved = std.c._errno().*;
            _ = std.c.close(fd);
            _ = std.c.unlink(tmp);
            _ = snprintf(errbuf, errbuf.len, "fchmod failed for '%s': %s", p, strerror(saved));
            return false;
        }
    }
    if (len > 0) {
        if (data) |ptr| {
            if (!writeAllFd(fd, ptr, len)) {
                const saved = std.c._errno().*;
                _ = std.c.close(fd);
                _ = std.c.unlink(tmp);
                _ = snprintf(errbuf, errbuf.len, "write failed for '%s': %s", p, strerror(saved));
                return false;
            }
        }
    }
    if (std.c.close(fd) != 0) {
        const saved = std.c._errno().*;
        _ = std.c.unlink(tmp);
        _ = snprintf(errbuf, errbuf.len, "close failed for '%s': %s", p, strerror(saved));
        return false;
    }
    if (std.c.rename(tmp, p) != 0) {
        const saved = std.c._errno().*;
        _ = std.c.unlink(tmp);
        _ = snprintf(errbuf, errbuf.len, "rename failed for '%s': %s", p, strerror(saved));
        return false;
    }
    return true;
}

pub fn statToArray(st: *const FsStat, stat_rc: c_int) TkyVal {
    const v = collections.arrAlloc(abi.TKY_OBJ_ARRAY, 12);
    v.len = 12;
    const data = v.data.?;
    if (stat_rc != 0) {
        for (0..12) |i| data[i] = abi.tkyInt(0);
        return abi.tkyObj(&v.hdr);
    }
    const mode = statModeU32(st);
    const kind: i64 = if (std.c.S.ISREG(mode))
        1
    else if (std.c.S.ISDIR(mode))
        2
    else if (std.c.S.ISLNK(mode))
        3
    else
        4;
    const disk_bytes: i64 = st.blocks *% 512;
    data[0] = abi.tkyInt(1);
    data[1] = abi.tkyInt(kind);
    data[2] = abi.tkyInt(st.size);
    data[3] = abi.tkyInt(disk_bytes);
    data[4] = abi.tkyInt(statDevI64(st));
    data[5] = abi.tkyInt(statInoI64(st));
    data[6] = abi.tkyInt(statNlinkI64(st));
    data[7] = abi.tkyInt(@intCast(mode));
    data[8] = abi.tkyInt(statMtimeMs(st));
    data[9] = abi.tkyInt(statCtimeMs(st));
    data[10] = abi.tkyInt(statUidI64(st));
    data[11] = abi.tkyInt(@intCast(geteuid()));
    return abi.tkyObj(&v.hdr);
}

fn mkdirPC(p: [*:0]const u8) bool {
    const len = std.mem.len(p);
    if (len == 0) return false;
    const raw = std.c.malloc(len + 1) orelse return false;
    defer std.c.free(raw);
    const tmp: [*]u8 = @ptrCast(raw);
    @memcpy(tmp[0 .. len + 1], p[0 .. len + 1]);
    var i: usize = 1;
    while (i < len) : (i += 1) {
        if (tmp[i] == '/') {
            tmp[i] = 0;
            if (std.c.mkdir(@ptrCast(tmp), 0o755) != 0 and std.c._errno().* != EEXIST) {
                return false;
            }
            tmp[i] = '/';
        }
    }
    return std.c.mkdir(@ptrCast(tmp), 0o755) == 0 or std.c._errno().* == EEXIST;
}

fn covMkdirsSafe(path: [*:0]const u8) void {
    const len = std.mem.len(path);
    if (len == 0) return;
    const raw = std.c.malloc(len + 1) orelse return;
    defer std.c.free(raw);
    const tmp: [*]u8 = @ptrCast(raw);
    @memcpy(tmp[0 .. len + 1], path[0 .. len + 1]);
    const slash_idx = std.mem.lastIndexOfScalar(u8, tmp[0..len], '/') orelse return;
    if (slash_idx == 0) return;
    tmp[slash_idx] = 0;
    var i: usize = 1;
    while (i < slash_idx) : (i += 1) {
        if (tmp[i] == '/') {
            tmp[i] = 0;
            var st: FsStat = undefined;
            if (lstatPath(@ptrCast(tmp), &st) != 0) {
                if (std.c.mkdir(@ptrCast(tmp), 0o755) != 0 and std.c._errno().* != EEXIST) return;
            }
            tmp[i] = '/';
        }
    }
    var st: FsStat = undefined;
    if (lstatPath(@ptrCast(tmp), &st) != 0) {
        _ = std.c.mkdir(@ptrCast(tmp), 0o755);
    }
}

pub fn fillOsCsprng(buf: [*]u8, len: usize) c_int {
    if (len == 0) return 0;
    if (comptime is_darwin) {
        std.c.arc4random_buf(buf, len);
        return 0;
    } else {
        var done: usize = 0;
        if (comptime @TypeOf(std.c.getrandom) != @TypeOf({})) {
            while (done < len) {
                const n = std.c.getrandom(buf + done, len - done, 0);
                if (n > 0) {
                    done += @intCast(n);
                    continue;
                }
                const err = std.c._errno().*;
                if (n < 0 and err == EINTR) continue;
                if (n < 0 and err == ENOSYS) break;
                return -1;
            }
            if (done == len) return 0;
        }
        const fd = std.c.open("/dev/urandom", .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
        if (fd < 0) return -1;
        defer _ = std.c.close(fd);
        while (done < len) {
            const n = std.c.read(fd, buf + done, len - done);
            if (n > 0) {
                done += @intCast(n);
                continue;
            }
            if (n < 0 and std.c._errno().* == EINTR) continue;
            return -1;
        }
        return 0;
    }
}

pub fn capturePipe(fds: *[2]std.c.fd_t) c_int {
    if (comptime is_linux) {
        return std.c.pipe2(fds, .{ .CLOEXEC = true });
    } else {
        if (std.c.pipe(fds) != 0) return -1;
        if (std.c.fcntl(fds[0], std.c.F.SETFD, @as(c_int, std.c.FD_CLOEXEC)) == 0 and
            std.c.fcntl(fds[1], std.c.F.SETFD, @as(c_int, std.c.FD_CLOEXEC)) == 0)
        {
            return 0;
        }
        _ = std.c.close(fds[0]);
        _ = std.c.close(fds[1]);
        return -1;
    }
}

const f_dupfd_cloexec: c_int = if (is_darwin) 67 else 1030;

pub fn moveFdAboveStdio(fd: *std.c.fd_t) bool {
    if (fd.* >= 3) return true;
    const nfd = std.c.fcntl(fd.*, f_dupfd_cloexec, @as(c_int, 3));
    if (nfd < 0) return false;
    _ = std.c.close(fd.*);
    fd.* = nfd;
    return true;
}

pub fn appendBytesRawCapped(buf: *?[*]u8, len: *usize, cap: *usize, src: [*]const u8, n: usize, max_bytes: usize) c_int {
    if (n == 0) return 0;
    if (n > max_bytes or len.* > max_bytes - n) return -2;
    if (n > std.math.maxInt(usize) - len.* - 1) return -1;
    const needed = len.* + n + 1;
    if (needed > cap.*) {
        var next: usize = if (cap.* == 0) 256 else cap.*;
        while (next < needed) {
            if (next > std.math.maxInt(usize) / 2) {
                next = needed;
                break;
            }
            next *= 2;
        }
        const grown_raw = std.c.realloc(buf.*, next) orelse return -1;
        buf.* = @ptrCast(grown_raw);
        cap.* = next;
    }
    const dst = buf.*.?;
    @memcpy(dst[len.* .. len.* + n], src[0..n]);
    len.* += n;
    dst[len.*] = 0;
    return 0;
}

pub fn addLinuxCloseNonStdio(actions: *SpawnFileActions, skip_a: std.c.fd_t, skip_b: std.c.fd_t, skip_c: std.c.fd_t, skip_d: std.c.fd_t) void {
    if (comptime !is_linux) return;
    if (openDirCloexec("/proc/self/fd", false)) |d| {
        const self_dfd = dirfd(d);
        defer _ = std.c.closedir(d);
        while (std.c.readdir(d)) |ent| {
            const name = std.mem.sliceTo(&ent.name, 0);
            const fd = std.fmt.parseInt(std.c.fd_t, name, 10) catch continue;
            if (fd < 3 or fd == self_dfd or fd == skip_a or fd == skip_b or fd == skip_c or fd == skip_d) continue;
            _ = posix_spawn_file_actions_addclose(actions, fd);
        }
        return;
    }
    var fd: std.c.fd_t = 3;
    while (fd < 1024) : (fd += 1) {
        if (fd == skip_a or fd == skip_b or fd == skip_c or fd == skip_d) continue;
        _ = posix_spawn_file_actions_addclose(actions, fd);
    }
}

pub fn waitExitCode(status: c_int) c_int {
    const raw: u32 = @bitCast(status);
    if (std.c.W.IFEXITED(raw)) return @intCast(std.c.W.EXITSTATUS(raw));
    return 128 + @as(c_int, @intCast(@backingInt(std.c.W.TERMSIG(raw))));
}

const DirNameList = struct {
    items: ?[*][*:0]u8 = null,
    len: usize = 0,
    cap: usize = 0,

    fn push(self: *DirNameList, name: []const u8) bool {
        if (self.len == self.cap) {
            const next: usize = if (self.cap == 0) 32 else (std.math.mul(usize, self.cap, 2) catch return false);
            const bytes = std.math.mul(usize, next, @sizeOf([*:0]u8)) catch return false;
            const grown_raw = std.c.realloc(@ptrCast(self.items), bytes) orelse return false;
            self.items = @ptrCast(@alignCast(grown_raw));
            self.cap = next;
        }
        const dup_raw = std.c.malloc(name.len + 1) orelse return false;
        const dup: [*]u8 = @ptrCast(dup_raw);
        if (name.len > 0) @memcpy(dup[0..name.len], name);
        dup[name.len] = 0;
        self.items.?[self.len] = @ptrCast(dup);
        self.len += 1;
        return true;
    }

    fn deinit(self: *DirNameList) void {
        if (self.items) |items| {
            for (0..self.len) |i| std.c.free(items[i]);
            std.c.free(@ptrCast(items));
        }
        self.* = .{};
    }
};

fn readDirNames(dfd: std.c.fd_t, skip_last_prune: bool, out_list: *DirNameList) bool {
    out_list.* = .{};
    const dup_fd = std.c.fcntl(dfd, f_dupfd_cloexec, @as(c_int, 0));
    if (dup_fd < 0) return false;
    const d = std.c.fdopendir(dup_fd) orelse {
        const saved = std.c._errno().*;
        _ = std.c.close(dup_fd);
        std.c._errno().* = saved;
        return false;
    };
    defer _ = std.c.closedir(d);
    while (std.c.readdir(d)) |ent| {
        const name = std.mem.sliceTo(&ent.name, 0);
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
        if (skip_last_prune and std.mem.eql(u8, name, ".last_prune")) continue;
        if (!out_list.push(name)) {
            out_list.deinit();
            return false;
        }
    }
    return true;
}

const WalkFrame = struct {
    fd: std.c.fd_t = -1,
    parent_fd: std.c.fd_t = -1,
    name: ?[*:0]u8 = null,
    rel_path: ?[*:0]u8 = null,
    entries: DirNameList = .{},
    idx: usize = 0,
};

fn dupJoinRel(parent_rel: ?[*:0]const u8, name: [*:0]const u8) ?[*:0]u8 {
    const nlen = std.mem.len(name);
    if (parent_rel) |pr| {
        const plen = std.mem.len(pr);
        const cap = std.math.add(usize, plen, nlen) catch return null;
        const total = std.math.add(usize, cap, 2) catch return null;
        const raw = std.c.malloc(total) orelse return null;
        const dst: [*]u8 = @ptrCast(raw);
        @memcpy(dst[0..plen], pr[0..plen]);
        dst[plen] = '/';
        @memcpy(dst[plen + 1 .. plen + 1 + nlen], name[0..nlen]);
        dst[plen + 1 + nlen] = 0;
        return @ptrCast(dst);
    }
    const total = std.math.add(usize, nlen, 1) catch return null;
    const raw = std.c.malloc(total) orelse return null;
    const dst: [*]u8 = @ptrCast(raw);
    @memcpy(dst[0..nlen], name[0..nlen]);
    dst[nlen] = 0;
    return @ptrCast(dst);
}

fn unlinkRelativeNoFollow(root_fd: std.c.fd_t, rel: [*:0]const u8) bool {
    const span = std.mem.span(rel);
    if (span.len == 0) return false;
    var cur_fd = root_fd;
    var owns_cur = false;
    defer if (owns_cur) {
        _ = std.c.close(cur_fd);
    };
    var seg_buf: [1024]u8 = undefined;
    var start: usize = 0;
    while (std.mem.indexOfScalarPos(u8, span, start, '/')) |slash| {
        const seg = span[start..slash];
        if (seg.len == 0 or std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, "..") or seg.len >= seg_buf.len) return false;
        @memcpy(seg_buf[0..seg.len], seg);
        seg_buf[seg.len] = 0;
        const next_fd = openDirAtNoFollow(cur_fd, @ptrCast(&seg_buf));
        if (next_fd < 0) return false;
        if (owns_cur) _ = std.c.close(cur_fd);
        cur_fd = next_fd;
        owns_cur = true;
        start = slash + 1;
    }
    const leaf = span[start..];
    if (leaf.len == 0 or std.mem.eql(u8, leaf, ".") or std.mem.eql(u8, leaf, "..") or leaf.len >= seg_buf.len) return false;
    @memcpy(seg_buf[0..leaf.len], leaf);
    seg_buf[leaf.len] = 0;
    return std.c.unlinkat(cur_fd, @ptrCast(&seg_buf), 0) == 0;
}

pub fn removeAllImpl(path: [*:0]const u8, err_buf: *[512]u8) c_int {
    var st: FsStat = undefined;
    if (lstatPath(path, &st) != 0) {
        if (std.c._errno().* == ENOENT) return 0;
        _ = snprintf(err_buf, err_buf.len, "lstat '%s' failed: %s", path, strerror(std.c._errno().*));
        return -1;
    }
    if (!std.c.S.ISDIR(statModeU32(&st))) {
        if (std.c.unlink(path) != 0 and std.c._errno().* != ENOENT) {
            _ = snprintf(err_buf, err_buf.len, "unlink '%s' failed: %s", path, strerror(std.c._errno().*));
            return -1;
        }
        return 0;
    }
    const root_fd = openDirFdNoFollow(path);
    if (root_fd < 0) {
        if (std.c._errno().* == ENOENT) return 0;
        _ = snprintf(err_buf, err_buf.len, "opendir '%s' failed: %s", path, strerror(std.c._errno().*));
        return -1;
    }
    var root_fs: FsStat = undefined;
    if (fstatFd(root_fd, &st) != 0 or statPath("/", &root_fs) != 0) {
        _ = snprintf(err_buf, err_buf.len, "cannot verify directory '%s': %s", path, strerror(std.c._errno().*));
        _ = std.c.close(root_fd);
        return -1;
    }
    if (fsIsRoot(&st, &root_fs)) {
        _ = snprintf(err_buf, err_buf.len, "refusing to remove root directory: '%s'", path);
        _ = std.c.close(root_fd);
        return -1;
    }

    var stack: [MAX_WALK_DEPTH]WalkFrame = undefined;
    var depth: usize = 1;
    stack[0] = .{ .fd = root_fd };
    if (!readDirNames(root_fd, false, &stack[0].entries)) {
        _ = std.c.close(root_fd);
        _ = snprintf(err_buf, err_buf.len, "out of memory removing '%s'", path);
        return -1;
    }
    defer {
        while (depth > 0) {
            depth -= 1;
            stack[depth].entries.deinit();
            if (stack[depth].name) |nm| std.c.free(nm);
            _ = std.c.close(stack[depth].fd);
        }
    }

    while (depth > 0) {
        var top = &stack[depth - 1];
        if (top.idx < top.entries.len) {
            const name = top.entries.items.?[top.idx];
            top.idx += 1;
            var cst: FsStat = undefined;
            if (fstatatNoFollow(top.fd, name, &cst) != 0) {
                if (std.c._errno().* == ENOENT) continue;
                _ = snprintf(err_buf, err_buf.len, "fstatat '%s' failed: %s", name, strerror(std.c._errno().*));
                return -1;
            }
            if (std.c.S.ISDIR(statModeU32(&cst))) {
                if (depth >= MAX_WALK_DEPTH) {
                    _ = snprintf(err_buf, err_buf.len, "directory nesting exceeds remove limit in '%s'", path);
                    return -1;
                }
                const cfd = openDirAtNoFollow(top.fd, name);
                if (cfd < 0) {
                    if (std.c._errno().* == ENOENT) continue;
                    _ = snprintf(err_buf, err_buf.len, "openat '%s' failed: %s", name, strerror(std.c._errno().*));
                    return -1;
                }
                const nlen = std.mem.len(name);
                const ndup_raw = std.c.malloc(nlen + 1) orelse {
                    _ = std.c.close(cfd);
                    _ = snprintf(err_buf, err_buf.len, "out of memory removing '%s'", path);
                    return -1;
                };
                const ndup: [*]u8 = @ptrCast(ndup_raw);
                @memcpy(ndup[0 .. nlen + 1], name[0 .. nlen + 1]);
                var child_entries: DirNameList = .{};
                if (!readDirNames(cfd, false, &child_entries)) {
                    std.c.free(ndup_raw);
                    _ = std.c.close(cfd);
                    _ = snprintf(err_buf, err_buf.len, "out of memory removing '%s'", path);
                    return -1;
                }
                stack[depth] = .{
                    .fd = cfd,
                    .parent_fd = top.fd,
                    .name = @ptrCast(ndup),
                    .entries = child_entries,
                    .idx = 0,
                };
                depth += 1;
            } else {
                if (std.c.unlinkat(top.fd, name, 0) != 0 and std.c._errno().* != ENOENT) {
                    _ = snprintf(err_buf, err_buf.len, "unlinkat '%s' failed: %s", name, strerror(std.c._errno().*));
                    return -1;
                }
            }
        } else {
            const frame = stack[depth - 1];
            depth -= 1;
            var entries = frame.entries;
            entries.deinit();
            _ = std.c.close(frame.fd);
            if (frame.parent_fd >= 0 and frame.name != null) {
                const nm = frame.name.?;
                const urc = std.c.unlinkat(frame.parent_fd, nm, std.c.AT.REMOVEDIR);
                const uerr = std.c._errno().*;
                std.c.free(nm);
                if (urc != 0 and uerr != ENOENT) {
                    _ = snprintf(err_buf, err_buf.len, "unlinkat rmdir failed: %s", strerror(uerr));
                    return -1;
                }
            }
        }
    }
    if (std.c.rmdir(path) != 0 and std.c._errno().* != ENOENT) {
        _ = snprintf(err_buf, err_buf.len, "rmdir '%s' failed: %s", path, strerror(std.c._errno().*));
        return -1;
    }
    return 0;
}

pub fn cmpCstrC(a: *const anyopaque, b: *const anyopaque) callconv(.c) c_int {
    const pa: *const [*:0]u8 = @ptrCast(@alignCast(a));
    const pb: *const [*:0]u8 = @ptrCast(@alignCast(b));
    return switch (std.mem.order(u8, std.mem.span(pa.*), std.mem.span(pb.*))) {
        .lt => -1,
        .eq => 0,
        .gt => 1,
    };
}

const CacheFileEnt = struct {
    path: [*:0]u8,
    size: i64,
    mtime_sec: i64,
    mtime_nsec: i64,
};

const CacheFileList = struct {
    items: ?[*]CacheFileEnt = null,
    len: usize = 0,
    cap: usize = 0,

    fn push(self: *CacheFileList, path: [*:0]u8, size: i64, msec: i64, mnsec: i64) void {
        if (self.len == self.cap) {
            const next: usize = if (self.cap == 0) 64 else (std.math.mul(usize, self.cap, 2) catch {
                std.c.free(path);
                return;
            });
            const bytes = std.math.mul(usize, next, @sizeOf(CacheFileEnt)) catch {
                std.c.free(path);
                return;
            };
            const grown_raw = std.c.realloc(self.items, bytes) orelse {
                std.c.free(path);
                return;
            };
            self.items = @ptrCast(@alignCast(grown_raw));
            self.cap = next;
        }
        self.items.?[self.len] = .{
            .path = path,
            .size = size,
            .mtime_sec = msec,
            .mtime_nsec = mnsec,
        };
        self.len += 1;
    }

    fn deinit(self: *CacheFileList) void {
        if (self.items) |items| {
            for (0..self.len) |i| std.c.free(items[i].path);
            std.c.free(@ptrCast(items));
        }
        self.* = .{};
    }
};

fn cmpCacheFileEntC(a: *const anyopaque, b: *const anyopaque) callconv(.c) c_int {
    const ea: *const CacheFileEnt = @ptrCast(@alignCast(a));
    const eb: *const CacheFileEnt = @ptrCast(@alignCast(b));
    if (ea.mtime_sec != eb.mtime_sec) return if (ea.mtime_sec < eb.mtime_sec) -1 else 1;
    if (ea.mtime_nsec != eb.mtime_nsec) return if (ea.mtime_nsec < eb.mtime_nsec) -1 else 1;
    return switch (std.mem.order(u8, std.mem.span(ea.path), std.mem.span(eb.path))) {
        .lt => -1,
        .eq => 0,
        .gt => 1,
    };
}

fn dirStatsWalk(root_path: [*:0]const u8, files_out: *i64, bytes_out: *i64) void {
    const root_fd = openDirFdNoFollow(root_path);
    if (root_fd < 0) return;
    var stack: [MAX_WALK_DEPTH]WalkFrame = undefined;
    var depth: usize = 1;
    stack[0] = .{ .fd = root_fd };
    if (!readDirNames(root_fd, true, &stack[0].entries)) {
        _ = std.c.close(root_fd);
        return;
    }
    defer {
        while (depth > 0) {
            depth -= 1;
            stack[depth].entries.deinit();
            _ = std.c.close(stack[depth].fd);
        }
    }
    while (depth > 0) {
        var top = &stack[depth - 1];
        if (top.idx < top.entries.len) {
            const name = top.entries.items.?[top.idx];
            top.idx += 1;
            var st: FsStat = undefined;
            if (fstatatNoFollow(top.fd, name, &st) != 0) continue;
            const mode = statModeU32(&st);
            if (std.c.S.ISDIR(mode)) {
                if (depth >= MAX_WALK_DEPTH) continue;
                const cfd = openDirAtNoFollow(top.fd, name);
                if (cfd < 0) continue;
                var child_entries: DirNameList = .{};
                if (!readDirNames(cfd, true, &child_entries)) {
                    _ = std.c.close(cfd);
                    continue;
                }
                stack[depth] = .{ .fd = cfd, .entries = child_entries };
                depth += 1;
            } else if (std.c.S.ISREG(mode)) {
                files_out.* += 1;
                bytes_out.* += st.size;
            }
        } else {
            depth -= 1;
            stack[depth].entries.deinit();
            _ = std.c.close(stack[depth].fd);
        }
    }
}

fn pruneWalk(
    root_fd: std.c.fd_t,
    now_sec: i64,
    max_age_secs: i64,
    tmp_min_age_secs: i64,
    kept: *CacheFileList,
    removed_files: *i64,
    removed_bytes: *i64,
) void {
    var stack: [MAX_WALK_DEPTH]WalkFrame = undefined;
    var depth: usize = 1;
    stack[0] = .{ .fd = root_fd };
    if (!readDirNames(root_fd, true, &stack[0].entries)) return;
    defer {
        while (depth > 0) {
            depth -= 1;
            stack[depth].entries.deinit();
            if (stack[depth].rel_path) |rp| std.c.free(rp);
            if (depth > 0) _ = std.c.close(stack[depth].fd);
        }
    }
    while (depth > 0) {
        var top = &stack[depth - 1];
        if (top.idx < top.entries.len) {
            const name = top.entries.items.?[top.idx];
            top.idx += 1;
            var st: FsStat = undefined;
            if (fstatatNoFollow(top.fd, name, &st) != 0) continue;
            const mode = statModeU32(&st);
            if (std.c.S.ISDIR(mode)) {
                if (depth >= MAX_WALK_DEPTH) continue;
                const cfd = openDirAtNoFollow(top.fd, name);
                if (cfd < 0) continue;
                const child_rel = dupJoinRel(top.rel_path, name) orelse {
                    _ = std.c.close(cfd);
                    continue;
                };
                var child_entries: DirNameList = .{};
                if (!readDirNames(cfd, true, &child_entries)) {
                    std.c.free(child_rel);
                    _ = std.c.close(cfd);
                    continue;
                }
                stack[depth] = .{ .fd = cfd, .rel_path = child_rel, .entries = child_entries };
                depth += 1;
            } else if (std.c.S.ISREG(mode)) {
                const msec = statMtimeSec(&st);
                const mnsec = statMtimeNsec(&st);
                var age = now_sec - msec;
                if (age < 0) age = 0;
                const is_tmp = std.mem.indexOf(u8, std.mem.span(name), ".tmp.") != null;
                if ((is_tmp and tmp_min_age_secs >= 0 and age >= tmp_min_age_secs) or
                    (max_age_secs > 0 and age >= max_age_secs))
                {
                    if (std.c.unlinkat(top.fd, name, 0) == 0) {
                        removed_files.* += 1;
                        removed_bytes.* += st.size;
                    }
                } else {
                    const rel = dupJoinRel(top.rel_path, name) orelse continue;
                    kept.push(rel, st.size, msec, mnsec);
                }
            }
        } else {
            depth -= 1;
            stack[depth].entries.deinit();
            if (stack[depth].rel_path) |rp| std.c.free(rp);
            if (depth > 0) _ = std.c.close(stack[depth].fd);
        }
    }
}

// ============================================================================
// Stdio / Panic / Coverage / Exit / Test (18 exported symbols)
// ============================================================================

pub export fn tky_io_println(s: TkyVal) callconv(.c) void {
    const out = cStdout();
    if (abi.tkyValAsString(s)) |str| {
        const sl = str.slice();
        if (sl.len > 0) _ = std.c.fwrite(sl.ptr, 1, sl.len, out);
    }
    _ = fputc('\n', out);
    _ = fflush(out);
}

pub export fn tky_io_print(s: TkyVal) callconv(.c) void {
    const out = cStdout();
    if (abi.tkyValAsString(s)) |str| {
        const sl = str.slice();
        if (sl.len > 0) _ = std.c.fwrite(sl.ptr, 1, sl.len, out);
    }
    _ = fflush(out);
}

pub export fn tky_io_eprintln(s: TkyVal) callconv(.c) void {
    const err = cStderr();
    if (abi.tkyValAsString(s)) |str| {
        const sl = str.slice();
        if (sl.len > 0) _ = std.c.fwrite(sl.ptr, 1, sl.len, err);
    }
    _ = fputc('\n', err);
    _ = fflush(err);
}

pub export fn tky_todo_panic(msg: TkyVal) callconv(.c) void {
    const err = cStderr();
    const sl: []const u8 = if (abi.tkyValAsString(msg)) |str| str.slice() else "";
    if (sl.len > 0) _ = std.c.fwrite(sl.ptr, 1, sl.len, err);
    if (sl.len == 0 or sl[sl.len - 1] != '\n') _ = fputc('\n', err);
    _ = fflush(err);
    std.c.exit(1);
}

pub export fn tky_contract_panic(msg: TkyVal) callconv(.c) void {
    tky_todo_panic(msg);
}

pub export fn tky_cov_init(num_probes: i64) callconv(.c) void {
    _ = std.c.pthread_mutex_lock(&g_tky_cov_mu);
    defer _ = std.c.pthread_mutex_unlock(&g_tky_cov_mu);
    var new_tbl: ?*CovTable = null;
    if (num_probes > 0) {
        if (std.math.cast(usize, num_probes)) |n| {
            if (std.math.mul(usize, n, @sizeOf(u64))) |_| {
                const counts_raw = std.c.calloc(n, @sizeOf(u64));
                const tbl_raw = std.c.malloc(@sizeOf(CovTable));
                if (counts_raw != null and tbl_raw != null) {
                    const tbl: *CovTable = @ptrCast(@alignCast(tbl_raw));
                    tbl.* = .{
                        .counts = @ptrCast(@alignCast(counts_raw)),
                        .len = n,
                        .next_retired = null,
                    };
                    new_tbl = tbl;
                } else {
                    std.c.free(counts_raw);
                    std.c.free(tbl_raw);
                }
            } else |_| {}
        }
    }
    if (@atomicRmw(?*CovTable, &g_tky_cov_table, .Xchg, new_tbl, .acq_rel)) |prev| {
        prev.next_retired = g_tky_cov_retired;
        g_tky_cov_retired = prev;
    }
}

pub export fn tky_cov_hit(probe_id: i64) callconv(.c) void {
    if (probe_id < 0) return;
    const tbl = @atomicLoad(?*CovTable, &g_tky_cov_table, .acquire) orelse return;
    const idx: usize = @intCast(probe_id);
    if (idx >= tbl.len) return;
    _ = @atomicRmw(u64, &tbl.counts[idx], .Add, 1, .monotonic);
}

pub export fn tky_cov_dump(path: TkyVal) callconv(.c) void {
    _ = std.c.pthread_mutex_lock(&g_tky_cov_mu);
    const tbl_opt = @atomicRmw(?*CovTable, &g_tky_cov_table, .Xchg, null, .acq_rel);
    if (tbl_opt) |tbl| {
        tbl.next_retired = g_tky_cov_retired;
        g_tky_cov_retired = tbl;
    }
    _ = std.c.pthread_mutex_unlock(&g_tky_cov_mu);

    const p = string.strAsCstrNoNul(path) orelse return;
    if (p[0] == 0) return;
    const pspan = std.mem.span(p);
    covMkdirsSafe(p);

    var parent_buf: [4096]u8 = undefined;
    var base_buf: [1024]u8 = undefined;
    var parent_z: [*:0]const u8 = ".";
    var base_slice: []const u8 = pspan;
    if (std.mem.lastIndexOfScalar(u8, pspan, '/')) |slash| {
        base_slice = pspan[slash + 1 ..];
        if (slash == 0) {
            parent_z = "/";
        } else {
            if (slash >= parent_buf.len) return;
            @memcpy(parent_buf[0..slash], pspan[0..slash]);
            parent_buf[slash] = 0;
            parent_z = @ptrCast(&parent_buf);
        }
    }
    if (base_slice.len == 0 or std.mem.eql(u8, base_slice, ".") or std.mem.eql(u8, base_slice, "..") or base_slice.len >= base_buf.len) {
        return;
    }
    @memcpy(base_buf[0..base_slice.len], base_slice);
    base_buf[base_slice.len] = 0;
    const base_z: [*:0]const u8 = @ptrCast(&base_buf);

    const parent_fd = openDirFdNoFollow(parent_z);
    if (parent_fd < 0) return;
    defer _ = std.c.close(parent_fd);

    var target_st: FsStat = undefined;
    if (fstatatNoFollow(parent_fd, base_z, &target_st) == 0 and !std.c.S.ISREG(statModeU32(&target_st))) {
        return;
    }

    var rnd: [8]u8 = undefined;
    if (fillOsCsprng(&rnd, rnd.len) != 0) return;
    const rnd_u64 = std.mem.readInt(u64, &rnd, .little);
    const seq = @atomicRmw(u64, &g_tmp_seq, .Add, 1, .monotonic);
    var tmp_name: [128]u8 = undefined;
    const tn = snprintf(&tmp_name, tmp_name.len, ".cov.tmp.%lu.%llu.%016llx", @as(c_ulong, @intCast(std.c.getpid())), @as(c_ulonglong, seq), @as(c_ulonglong, rnd_u64));
    if (tn <= 0 or @as(usize, @intCast(tn)) >= tmp_name.len) return;
    const tmp_z: [*:0]const u8 = @ptrCast(&tmp_name);

    const out_fd = std.c.openat(parent_fd, tmp_z, .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .EXCL = true,
        .NOFOLLOW = true,
        .CLOEXEC = true,
    }, @as(c_int, 0o600));
    if (out_fd < 0) return;
    const fp = fdopen(out_fd, "w") orelse {
        _ = std.c.close(out_fd);
        _ = std.c.unlinkat(parent_fd, tmp_z, 0);
        return;
    };
    var write_ok = fputs("{\"schema_version\":1,\"records\":[", fp) >= 0;
    var first = true;
    if (write_ok) {
        if (tbl_opt) |tbl| {
            for (0..tbl.len) |i| {
                const hits = @atomicLoad(u64, &tbl.counts[i], .monotonic);
                if (hits > 0) {
                    if (!first and fputc(',', fp) < 0) {
                        write_ok = false;
                        break;
                    }
                    first = false;
                    if (fprintf(fp, "{\"probe_id\":%lld,\"file\":\"\",\"line\":0,\"hits\":%llu}", @as(c_longlong, @intCast(i)), @as(c_ulonglong, hits)) < 0) {
                        write_ok = false;
                        break;
                    }
                }
            }
        }
    }
    if (write_ok and fputs("]}\n", fp) < 0) write_ok = false;
    if (std.c.fclose(fp) != 0) write_ok = false;
    if (!write_ok or std.c.renameat(parent_fd, tmp_z, parent_fd, base_z) != 0) {
        _ = std.c.unlinkat(parent_fd, tmp_z, 0);
    }
}

pub export fn tky_io_read_line(out: *TkyOutcome) callconv(.c) TkyStatus {
    fiber.enterFfiCurrent();
    defer fiber.exitFfiCurrent();
    const in = cStdin();
    var line: ?[*:0]u8 = null;
    var cap: usize = 0;
    const n = getline(&line, &cap, in);
    if (n < 0) {
        std.c.free(line);
        if (ferror(in) != 0) {
            clearerr(in);
            return makeIoError("failed to read line from stdin", out);
        }
        out.value = string.tky_str_new("", 0);
        return .ok;
    }
    out.value = string.tky_str_new(line, @intCast(n));
    std.c.free(line);
    return .ok;
}

pub export fn tky_io_read_bytes(n: i64, out: *TkyOutcome) callconv(.c) TkyStatus {
    fiber.enterFfiCurrent();
    defer fiber.exitFfiCurrent();
    if (n <= 0) {
        out.value = string.tky_str_new("", 0);
        return .ok;
    }
    const in = cStdin();
    const target = std.math.cast(usize, n) orelse return makeIoError("out of memory in readBytes", out);
    const alloc_len = std.math.add(usize, target, 1) catch return makeIoError("out of memory in readBytes", out);
    const buf_raw = std.c.malloc(alloc_len) orelse return makeIoError("out of memory in readBytes", out);
    defer std.c.free(buf_raw);
    const buf: [*]u8 = @ptrCast(buf_raw);
    var total: usize = 0;
    while (total < target) {
        const got = std.c.fread(buf + total, 1, target - total, in);
        if (got == 0) {
            if (ferror(in) != 0) {
                clearerr(in);
                return makeIoError("failed to read bytes from stdin", out);
            }
            return makeIoError("unexpected EOF in readBytes", out);
        }
        total += got;
    }
    buf[total] = 0;
    out.value = string.tky_str_new(buf, total);
    return .ok;
}

pub export fn tky_io_read_stdin_bytes(out: *TkyOutcome) callconv(.c) TkyStatus {
    fiber.enterFfiCurrent();
    defer fiber.exitFfiCurrent();
    const chunk: usize = 65536;
    const b = buffer.tryBufAlloc(chunk) orelse return makeIoError("out of memory reading stdin bytes", out);
    while (true) {
        if (b.len >= MAX_FS_READ_BYTES) {
            rc.releaseObj(&b.hdr);
            return makeIoError("stdin input exceeds maximum read limit", out);
        }
        const want = @min(chunk, MAX_FS_READ_BYTES - b.len);
        if (!buffer.tryBufReserve(b, want)) {
            rc.releaseObj(&b.hdr);
            return makeIoError("out of memory reading stdin bytes", out);
        }
        const got = std.c.read(STDIN_FILENO, b.data.? + b.len, want);
        if (got > 0) {
            b.len += @intCast(got);
        } else if (got == 0) {
            break;
        } else if (std.c._errno().* == EINTR) {
            continue;
        } else {
            const err = std.c._errno().*;
            rc.releaseObj(&b.hdr);
            var msg: [256]u8 = undefined;
            _ = snprintf(&msg, msg.len, "failed to read stdin bytes: %s", strerror(err));
            return makeIoError(@ptrCast(&msg), out);
        }
    }
    out.value = abi.tkyObj(&b.hdr);
    return .ok;
}

pub export fn tky_proc_set_exit_code(code: i64) callconv(.c) void {
    const masked: c_int = @intCast(@as(u64, @bitCast(code)) & 0xFF);
    @atomicStore(c_int, &g_tky_exit_code, masked, .monotonic);
}

pub export fn tky_proc_get_exit_code() callconv(.c) c_int {
    return @atomicLoad(c_int, &g_tky_exit_code, .monotonic);
}

pub export fn tky_runtime_main_ok() callconv(.c) bool {
    return @atomicLoad(bool, &g_tky_main_ok, .monotonic);
}

pub export fn tky_io_write_stdout_bytes(buf: TkyVal) callconv(.c) void {
    if (abi.tkyValAsObj(buf, abi.TKY_OBJ_MUT_BUF)) |obj| {
        const b: *const TkyBuf = @ptrCast(@alignCast(obj));
        if (b.len > 0) {
            if (b.data) |ptr| {
                _ = std.c.fwrite(ptr, 1, b.len, cStdout());
            }
        }
    }
}

pub export fn tky_io_is_tty(fd: i64) callconv(.c) bool {
    if (fd < 0 or fd > std.math.maxInt(c_int)) return false;
    return std.c.isatty(@intCast(fd)) != 0;
}

pub export fn tky_test_assert_eq(a: TkyVal, b: TkyVal) callconv(.c) void {
    if (!rc.tky_val_eq(a, b)) {
        const err = cStderr();
        if (abi.tkyValAsString(a)) |sa| {
            if (abi.tkyValAsString(b)) |sb| {
                _ = fprintf(err, "TEST ASSERTION FAILED: expected \"%.*s\" != actual \"%.*s\"\n", @as(c_int, @intCast(sa.len)), @as([*]const u8, sa.dataConstPtr()), @as(c_int, @intCast(sb.len)), @as([*]const u8, sb.dataConstPtr()));
                std.c.exit(1);
            }
        }
        if (a.tag == abi.TKY_TAG_INT and b.tag == abi.TKY_TAG_INT) {
            _ = fprintf(err, "TEST ASSERTION FAILED: expected %lld != actual %lld\n", @as(c_longlong, a.payload.i64_val), @as(c_longlong, b.payload.i64_val));
        } else if (a.tag == abi.TKY_TAG_UINT and b.tag == abi.TKY_TAG_UINT) {
            _ = fprintf(err, "TEST ASSERTION FAILED: expected %llu != actual %llu\n", @as(c_ulonglong, a.payload.u64_val), @as(c_ulonglong, b.payload.u64_val));
        } else if (a.tag == abi.TKY_TAG_F64 and b.tag == abi.TKY_TAG_F64) {
            _ = fprintf(err, "TEST ASSERTION FAILED: expected %.17g != actual %.17g\n", a.payload.f64_val, b.payload.f64_val);
        } else if (a.tag == abi.TKY_TAG_F32 and b.tag == abi.TKY_TAG_F32) {
            _ = fprintf(err, "TEST ASSERTION FAILED: expected %.9g != actual %.9g\n", @as(f64, a.payload.f32_val), @as(f64, b.payload.f32_val));
        } else if (a.tag == abi.TKY_TAG_BOOL and b.tag == abi.TKY_TAG_BOOL) {
            const ea: [*:0]const u8 = if (a.payload.b_val) "true" else "false";
            const eb: [*:0]const u8 = if (b.payload.b_val) "true" else "false";
            _ = fprintf(err, "TEST ASSERTION FAILED: expected %s != actual %s\n", ea, eb);
        } else {
            _ = fprintf(err, "TEST ASSERTION FAILED: values are not equal (tags %u vs %u, i64 %lld vs %lld)\n", a.tag, b.tag, @as(c_longlong, a.payload.i64_val), @as(c_longlong, b.payload.i64_val));
        }
        std.c.exit(1);
    }
}

pub export fn tky_test_assert_true(cond: bool) callconv(.c) void {
    if (!cond) {
        _ = fprintf(cStderr(), "TEST ASSERTION FAILED: expected true, got false\n");
        std.c.exit(1);
    }
}

// ============================================================================
// Atomic Cache, Content-Digest & Prune Primitives (9 exported symbols)
// ============================================================================

pub export fn tky_rt_self_exe_path() callconv(.c) [*:0]const u8 {
    tl_cache_path_buf[0] = 0;
    if (comptime is_darwin) {
        var sz: u32 = @intCast(tl_cache_path_buf.len);
        var raw: [4096]u8 = undefined;
        if (_NSGetExecutablePath(&raw, &sz) == 0) {
            const raw_z: [*:0]const u8 = @ptrCast(&raw);
            if (std.c.realpath(raw_z, &tl_cache_path_buf) == null) {
                _ = snprintf(&tl_cache_path_buf, tl_cache_path_buf.len, "%s", raw_z);
            }
        }
    } else {
        const n = std.c.readlink("/proc/self/exe", &tl_cache_path_buf, tl_cache_path_buf.len - 1);
        if (n > 0) tl_cache_path_buf[@intCast(n)] = 0;
    }
    return @ptrCast(&tl_cache_path_buf);
}

pub export fn tky_rt_tmp_path(target: ?[*:0]const u8) callconv(.c) [*:0]const u8 {
    const t = target orelse {
        tl_cache_path_buf[0] = 0;
        return @ptrCast(&tl_cache_path_buf);
    };
    if (t[0] == 0) {
        tl_cache_path_buf[0] = 0;
        return @ptrCast(&tl_cache_path_buf);
    }
    if (!formatTmpPath(t, &tl_cache_path_buf, tl_cache_path_buf.len)) {
        tl_cache_path_buf[0] = 0;
    }
    return @ptrCast(&tl_cache_path_buf);
}

pub export fn tky_rt_atomic_rename(src: ?[*:0]const u8, dst: ?[*:0]const u8) callconv(.c) i64 {
    const s = src orelse return -1;
    const d = dst orelse return -1;
    return if (std.c.rename(s, d) == 0) 0 else -1;
}

pub export fn tky_rt_unlink_file(path: ?[*:0]const u8) callconv(.c) i64 {
    const p = path orelse return 0;
    if (p[0] == 0) return 0;
    if (std.c.unlink(p) == 0 or std.c._errno().* == ENOENT) return 0;
    return -1;
}

pub export fn tky_rt_copy_atomic(src: ?[*:0]const u8, dst: ?[*:0]const u8) callconv(.c) i64 {
    const s = src orelse return -1;
    const d = dst orelse return -1;
    const in_fd = std.c.open(s, .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
    if (in_fd < 0) return -1;
    var st: FsStat = undefined;
    if (fstatFd(in_fd, &st) != 0 or !std.c.S.ISREG(statModeU32(&st))) {
        _ = std.c.close(in_fd);
        return -1;
    }

    const dlen = std.mem.len(d);
    const tcap = std.math.add(usize, dlen, 96) catch {
        _ = std.c.close(in_fd);
        return -1;
    };
    const tmp_raw = std.c.malloc(tcap) orelse {
        _ = std.c.close(in_fd);
        return -1;
    };
    defer std.c.free(tmp_raw);
    const tmp: [*:0]u8 = @ptrCast(tmp_raw);

    const flags: std.c.O = .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true, .CLOEXEC = true };
    var out_fd: std.c.fd_t = -1;
    var attempt: u32 = 0;
    while (attempt < 16) : (attempt += 1) {
        if (!formatTmpPath(d, tmp, tcap)) {
            _ = std.c.close(in_fd);
            return -1;
        }
        out_fd = std.c.open(tmp, flags, @as(c_int, 0o600));
        if (out_fd >= 0) break;
        if (std.c._errno().* != EEXIST) break;
    }
    if (out_fd < 0) {
        _ = std.c.close(in_fd);
        return -1;
    }

    var buf: [65536]u8 = undefined;
    var ok = true;
    while (true) {
        const n = std.c.read(in_fd, &buf, buf.len);
        if (n == 0) break;
        if (n < 0) {
            if (std.c._errno().* == EINTR) continue;
            ok = false;
            break;
        }
        if (!writeAllFd(out_fd, &buf, @intCast(n))) {
            ok = false;
            break;
        }
    }
    if (ok and std.c.fchmod(out_fd, @intCast(statModeU32(&st) & 0o777)) != 0) ok = false;
    _ = std.c.close(in_fd);
    if (std.c.close(out_fd) != 0) ok = false;
    if (!ok or std.c.rename(tmp, d) != 0) {
        _ = std.c.unlink(tmp);
        return -1;
    }
    return 0;
}

pub export fn tky_rt_file_content_sig_with(
    path: ?[*:0]const u8,
    memo_dir: ?[*:0]const u8,
    digest: TkyFileDigest,
) callconv(.c) [*:0]const u8 {
    tl_cache_sig_buf[0] = 0;
    const p = path orelse return @ptrCast(&tl_cache_sig_buf);
    if (p[0] == 0) return @ptrCast(&tl_cache_sig_buf);
    var st: FsStat = undefined;
    if (statPath(p, &st) != 0 or !std.c.S.ISREG(statModeU32(&st))) {
        return @ptrCast(&tl_cache_sig_buf);
    }

    var memo_path: [4096]u8 = undefined;
    var has_memo = false;
    if (memo_dir) |md| {
        if (md[0] != 0) {
            has_memo = true;
            const written = snprintf(
                &memo_path,
                memo_path.len,
                "%s/%llu_%llu_%lld_%lld_%lld.sig",
                md,
                @as(c_ulonglong, statDevU64(&st)),
                @as(c_ulonglong, st.ino),
                @as(c_longlong, st.size),
                @as(c_longlong, statMtimeSec(&st)),
                @as(c_longlong, statMtimeNsec(&st)),
            );
            if (written > 0 and @as(usize, @intCast(written)) < memo_path.len) {
                const memo_z: [*:0]const u8 = @ptrCast(&memo_path);
                if (openFileCloexec(memo_z, .{ .ACCMODE = .RDONLY }, 0, "rb")) |mf| {
                    const nr = std.c.fread(&tl_cache_sig_buf, 1, tl_cache_sig_buf.len - 1, mf);
                    _ = std.c.fclose(mf);
                    tl_cache_sig_buf[nr] = 0;
                    if (nr > 0) return @ptrCast(&tl_cache_sig_buf);
                }
            } else {
                has_memo = false;
            }
        }
    }

    const digest_fn = digest orelse return @ptrCast(&tl_cache_sig_buf);
    const fd = std.c.open(p, .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
    if (fd < 0) return @ptrCast(&tl_cache_sig_buf);
    var hash: [32]u8 = undefined;
    var total: u64 = 0;
    const ok = digest_fn(fd, &hash, &total);
    _ = std.c.close(fd);
    if (!ok) return @ptrCast(&tl_cache_sig_buf);

    const digits = "0123456789abcdef";
    var hex: [65]u8 = undefined;
    for (hash, 0..) |byte, i| {
        hex[2 * i] = digits[byte >> 4];
        hex[2 * i + 1] = digits[byte & 15];
    }
    hex[64] = 0;
    const sig_len = snprintf(&tl_cache_sig_buf, tl_cache_sig_buf.len, "%llu:%s", @as(c_ulonglong, total), @as([*:0]const u8, @ptrCast(&hex)));
    if (has_memo and sig_len > 0) {
        if (memo_dir) |md| {
            if (mkdirPC(md)) {
                var errbuf: [512]u8 = undefined;
                _ = fsWriteBytesAtomic(@ptrCast(&memo_path), &tl_cache_sig_buf, @intCast(sig_len), &errbuf);
            }
        }
    }
    return @ptrCast(&tl_cache_sig_buf);
}

pub export fn tky_rt_dir_stats(root: ?[*:0]const u8) callconv(.c) [*:0]const u8 {
    var files: i64 = 0;
    var bytes: i64 = 0;
    if (root) |r| {
        if (r[0] != 0) dirStatsWalk(r, &files, &bytes);
    }
    _ = snprintf(&tl_cache_stats_buf, tl_cache_stats_buf.len, "%lld:%lld", @as(c_longlong, files), @as(c_longlong, bytes));
    return @ptrCast(&tl_cache_stats_buf);
}

pub export fn tky_rt_prune_cache(
    root: ?[*:0]const u8,
    max_bytes: i64,
    max_age_secs: i64,
    tmp_min_age_secs: i64,
) callconv(.c) [*:0]const u8 {
    var removed_files: i64 = 0;
    var removed_bytes: i64 = 0;
    if (root) |r| {
        if (r[0] != 0) {
            const root_fd = openDirFdNoFollow(r);
            if (root_fd >= 0) {
                defer _ = std.c.close(root_fd);
                var kept: CacheFileList = .{};
                defer kept.deinit();
                const now: i64 = @intCast(time(null));
                pruneWalk(root_fd, now, max_age_secs, tmp_min_age_secs, &kept, &removed_files, &removed_bytes);
                if (max_bytes >= 0 and kept.len > 0) {
                    const items = kept.items.?[0..kept.len];
                    var total: i64 = 0;
                    for (items) |item| total += item.size;
                    if (total > max_bytes) {
                        if (items.len > 1) {
                            rc.qsort(@ptrCast(items.ptr), items.len, @sizeOf(CacheFileEnt), cmpCacheFileEntC);
                        }
                        for (items) |item| {
                            if (total <= max_bytes) break;
                            if (unlinkRelativeNoFollow(root_fd, item.path)) {
                                total -= item.size;
                                removed_files += 1;
                                removed_bytes += item.size;
                            }
                        }
                    }
                }
            }
        }
    }
    _ = snprintf(&tl_cache_stats_buf, tl_cache_stats_buf.len, "%lld:%lld", @as(c_longlong, removed_files), @as(c_longlong, removed_bytes));
    return @ptrCast(&tl_cache_stats_buf);
}

pub export fn tky_rt_maybe_auto_prune(
    root: ?[*:0]const u8,
    max_bytes: i64,
    tmp_min_age_secs: i64,
    min_interval_secs: i64,
) callconv(.c) i64 {
    const r = root orelse return 0;
    if (r[0] == 0) return 0;
    var root_st: FsStat = undefined;
    if (lstatPath(r, &root_st) == 0) {
        if (!std.c.S.ISDIR(statModeU32(&root_st))) return 0;
    } else if (std.c._errno().* == ENOENT) {
        if (!mkdirPC(r)) return 0;
        if (lstatPath(r, &root_st) != 0 or !std.c.S.ISDIR(statModeU32(&root_st))) return 0;
    } else {
        return 0;
    }
    const cap = std.math.add(usize, std.mem.len(r), 32) catch return 0;
    const stamp_raw = std.c.malloc(cap) orelse return 0;
    defer std.c.free(stamp_raw);
    const stamp: [*:0]u8 = @ptrCast(stamp_raw);
    _ = snprintf(stamp, cap, "%s/.last_prune", r);
    const now: i64 = @intCast(time(null));
    var st: FsStat = undefined;
    if (lstatPath(stamp, &st) == 0) {
        if (std.c.S.ISLNK(statModeU32(&st))) return 0;
        const age = now - statMtimeSec(&st);
        if (age >= 0 and age < min_interval_secs) return 0;
    }
    var ts_buf: [32]u8 = undefined;
    const ts_len = snprintf(&ts_buf, ts_buf.len, "%lld\n", @as(c_longlong, now));
    if (ts_len > 0) {
        var errbuf: [512]u8 = undefined;
        _ = fsWriteBytesAtomic(stamp, &ts_buf, @intCast(ts_len), &errbuf);
    }
    _ = tky_rt_prune_cache(r, max_bytes, 0, tmp_min_age_secs);
    return 1;
}

const os_process_fs = @import("os_process_fs.zig");
pub const tky_set_args = os_process_fs.tky_set_args;
pub const tky_env_args_array = os_process_fs.tky_env_args_array;
pub const tky_env_get_or = os_process_fs.tky_env_get_or;
pub const tky_env_entries_array = os_process_fs.tky_env_entries_array;
pub const tky_sys_random_bytes = os_process_fs.tky_sys_random_bytes;
pub const tky_sys_umask = os_process_fs.tky_sys_umask;
pub const tky_sys_uid = os_process_fs.tky_sys_uid;
pub const tky_sys_exit = os_process_fs.tky_sys_exit;
pub const tky_proc_run = os_process_fs.tky_proc_run;
pub const tky_proc_capture = os_process_fs.tky_proc_capture;
pub const tky_fs_read_file = os_process_fs.tky_fs_read_file;
pub const tky_fs_write_file = os_process_fs.tky_fs_write_file;
pub const tky_fs_write_buffer = os_process_fs.tky_fs_write_buffer;
pub const tky_fs_lstat = os_process_fs.tky_fs_lstat;
pub const tky_fs_stat = os_process_fs.tky_fs_stat;
pub const tky_fs_list_dir_types = os_process_fs.tky_fs_list_dir_types;
pub const tky_fs_list_dir_types_nofollow = os_process_fs.tky_fs_list_dir_types_nofollow;
pub const tky_fs_list_dir_lstat = os_process_fs.tky_fs_list_dir_lstat;
pub const tky_fs_list_dir_lstat_nofollow = os_process_fs.tky_fs_list_dir_lstat_nofollow;
pub const tky_fs_list_dir_types_nofollow_under = os_process_fs.tky_fs_list_dir_types_nofollow_under;
pub const tky_fs_list_dir_lstat_nofollow_res = os_process_fs.tky_fs_list_dir_lstat_nofollow_res;
pub const tky_fs_read_regular_limited_nofollow = os_process_fs.tky_fs_read_regular_limited_nofollow;
pub const tky_fs_read_bytes = os_process_fs.tky_fs_read_bytes;
pub const tky_fs_write_bytes = os_process_fs.tky_fs_write_bytes;
pub const tky_fs_append_bytes = os_process_fs.tky_fs_append_bytes;
pub const tky_fs_list_dir_array = os_process_fs.tky_fs_list_dir_array;
pub const tky_fs_is_dir = os_process_fs.tky_fs_is_dir;
pub const tky_fs_exists = os_process_fs.tky_fs_exists;
pub const tky_fs_mkdir_all = os_process_fs.tky_fs_mkdir_all;
pub const tky_fs_remove_all = os_process_fs.tky_fs_remove_all;
pub const tky_fs_readlink = os_process_fs.tky_fs_readlink;
pub const tky_fs_chmod = os_process_fs.tky_fs_chmod;
pub const tky_fs_mkdtemp = os_process_fs.tky_fs_mkdtemp;
const os_script_apis = @import("os_script_apis.zig");
pub const tky_fs_mkdir = os_script_apis.tky_fs_mkdir;
pub const tky_fs_cwd = os_script_apis.tky_fs_cwd;
pub const tky_fs_rename = os_script_apis.tky_fs_rename;
pub const tky_sys_pid = os_script_apis.tky_sys_pid;
pub const tky_sys_is_pid_alive = os_script_apis.tky_sys_is_pid_alive;
pub const tky_sys_kill = os_script_apis.tky_sys_kill;
pub const tky_sys_trap_signals = os_script_apis.tky_sys_trap_signals;
pub const tky_sys_untrap_signals = os_script_apis.tky_sys_untrap_signals;
pub const tky_sys_take_signal = os_script_apis.tky_sys_take_signal;
pub const tky_sys_wait_signal = os_script_apis.tky_sys_wait_signal;
pub const tky_sys_os = os_script_apis.tky_sys_os;
pub const tky_sys_arch = os_script_apis.tky_sys_arch;
pub const tky_sys_hostname = os_script_apis.tky_sys_hostname;
pub const tky_proc_exec = os_script_apis.tky_proc_exec;
pub const tky_proc_spawn = os_script_apis.tky_proc_spawn;
pub const tky_proc_wait = os_script_apis.tky_proc_wait;
pub const tky_proc_kill = os_script_apis.tky_proc_kill;
pub const tky_proc_pipe = os_script_apis.tky_proc_pipe;
comptime {
    _ = @import("os_process_fs.zig");
    _ = @import("os_script_apis.zig");
}

test "overflow guards reject realloc multiplication wrap in CacheFileList and os_process_fs" {
    const max_half = (std.math.maxInt(usize) / 2) + 1;
    const max_ent = (std.math.maxInt(usize) / @sizeOf(CacheFileEnt)) + 1;

    var list_half: CacheFileList = .{ .items = null, .len = max_half, .cap = max_half };
    const dup_half_raw = std.c.malloc(2) orelse return error.OutOfMemory;
    const dup_half: [*]u8 = @ptrCast(dup_half_raw);
    dup_half[0] = 'a';
    dup_half[1] = 0;
    list_half.push(@ptrCast(dup_half), 1, 0, 0);
    try std.testing.expectEqual(max_half, list_half.len);
    try std.testing.expectEqual(max_half, list_half.cap);
    try std.testing.expect(list_half.items == null);

    var list_ent: CacheFileList = .{ .items = null, .len = max_ent, .cap = max_ent };
    const dup_ent_raw = std.c.malloc(2) orelse return error.OutOfMemory;
    const dup_ent: [*]u8 = @ptrCast(dup_ent_raw);
    dup_ent[0] = 'b';
    dup_ent[1] = 0;
    list_ent.push(@ptrCast(dup_ent), 1, 0, 0);
    try std.testing.expectEqual(max_ent, list_ent.len);
    try std.testing.expectEqual(max_ent, list_ent.cap);
    try std.testing.expect(list_ent.items == null);

    var vec_half: TkyVec = .{ .hdr = undefined, .data = null, .len = max_half, .cap = max_half };
    try std.testing.expect(!os_process_fs.tryGrowValArrayForTest(&vec_half));
    try std.testing.expectEqual(max_half, vec_half.cap);
    try std.testing.expect(vec_half.data == null);

    const max_val_cap = (std.math.maxInt(usize) / @sizeOf(TkyVal)) / 2 + 1;
    var vec_mul: TkyVec = .{ .hdr = undefined, .data = null, .len = max_val_cap, .cap = max_val_cap };
    try std.testing.expect(!os_process_fs.tryGrowValArrayForTest(&vec_mul));
    try std.testing.expectEqual(max_val_cap, vec_mul.cap);
    try std.testing.expect(vec_mul.data == null);
}
