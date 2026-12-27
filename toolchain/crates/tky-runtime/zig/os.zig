const std = @import("std");
const builtin = @import("builtin");
const abi = @import("abi.zig");
const rc = @import("rc.zig");
const buffer = @import("buffer.zig");
const collections = @import("collections.zig");
const string = @import("string.zig");
const fiber = @import("fiber.zig");

const TkyStatus = abi.TkyStatus;
const TkyVal = abi.TkyVal;
const TkyString = abi.TkyString;
const TkyVec = abi.TkyVec;
const TkyBuf = abi.TkyBuf;
const TkyOutcome = abi.TkyOutcome;
const TkyFileDigest = abi.TkyFileDigest;

const is_darwin = builtin.target.os.tag.isDarwin();
const is_linux = builtin.target.os.tag == .linux;

const STDIN_FILENO: std.c.fd_t = 0;
const STDOUT_FILENO: std.c.fd_t = 1;
const STDERR_FILENO: std.c.fd_t = 2;

const EEXIST: c_int = @intFromEnum(std.c.E.EXIST);
const EINTR: c_int = @intFromEnum(std.c.E.INTR);
const ENOENT: c_int = @intFromEnum(std.c.E.NOENT);
const ENOSYS: c_int = @intFromEnum(std.c.E.NOSYS);

// ============================================================================
// Libc & Platform Declarations Missing from Zig 0.17.1 std.c
// ============================================================================

extern "c" fn snprintf(buf: [*]u8, size: usize, fmt: [*:0]const u8, ...) c_int;
extern "c" fn strerror(errnum: c_int) [*:0]const u8;
extern "c" fn time(tloc: ?*std.c.time_t) std.c.time_t;
extern "c" fn fseek(stream: *std.c.FILE, offset: c_long, whence: c_int) c_int;
extern "c" fn ftell(stream: *std.c.FILE) c_long;
extern "c" fn rewind(stream: *std.c.FILE) void;
extern "c" fn ferror(stream: *std.c.FILE) c_int;
extern "c" fn clearerr(stream: *std.c.FILE) void;
extern "c" fn fflush(stream: ?*std.c.FILE) c_int;
extern "c" fn fputc(ch: c_int, stream: *std.c.FILE) c_int;
extern "c" fn fputs(s: [*:0]const u8, stream: *std.c.FILE) c_int;
extern "c" fn fprintf(stream: *std.c.FILE, fmt: [*:0]const u8, ...) c_int;
extern "c" fn fileno(stream: *std.c.FILE) c_int;
extern "c" fn getline(lineptr: *?[*:0]u8, n: *usize, stream: *std.c.FILE) isize;
extern "c" fn mkdtemp(template: [*:0]u8) ?[*:0]u8;
extern "c" fn dirfd(dirp: *std.c.DIR) c_int;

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

const SpawnFileActions = if (is_darwin) std.c.posix_spawn_file_actions_t else LinuxSpawnFileActions;

extern "c" fn posix_spawn_file_actions_init(actions: *SpawnFileActions) c_int;
extern "c" fn posix_spawn_file_actions_destroy(actions: *SpawnFileActions) c_int;
extern "c" fn posix_spawn_file_actions_addclose(actions: *SpawnFileActions, filedes: std.c.fd_t) c_int;
extern "c" fn posix_spawn_file_actions_adddup2(actions: *SpawnFileActions, filedes: std.c.fd_t, newfiledes: std.c.fd_t) c_int;
extern "c" fn posix_spawnp(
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
    size: i64 = 0,
    blocks: i64 = 0,
    mtime_sec: i64 = 0,
    mtime_nsec: i64 = 0,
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
        .size = @bitCast(sx.size),
        .blocks = @bitCast(sx.blocks),
        .mtime_sec = sx.mtime.sec,
        .mtime_nsec = sx.mtime.nsec,
    };
}

const linux_statx_mask: std.os.linux.STATX = if (is_linux) .{
    .TYPE = true,
    .MODE = true,
    .NLINK = true,
    .INO = true,
    .SIZE = true,
    .BLOCKS = true,
    .MTIME = true,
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

fn fstatatNoFollow(dfd: std.c.fd_t, path: [*:0]const u8, st: *FsStat) c_int {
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

inline fn statDevI64(st: *const FsStat) i64 {
    return if (comptime is_darwin) @intCast(st.dev) else @bitCast(st.dev);
}

inline fn statDevU64(st: *const FsStat) u64 {
    return if (comptime is_darwin) @intCast(st.dev) else st.dev;
}

inline fn statInoI64(st: *const FsStat) i64 {
    return @bitCast(st.ino);
}

inline fn statNlinkI64(st: *const FsStat) i64 {
    return if (comptime is_darwin) @intCast(st.nlink) else @bitCast(st.nlink);
}

inline fn statModeU32(st: *const FsStat) u32 {
    return @intCast(st.mode);
}

inline fn statMtimeMs(st: *const FsStat) i64 {
    return statMtimeSec(st) *% 1000 +% @divTrunc(statMtimeNsec(st), 1_000_000);
}

pub fn fsIsRoot(st: *const FsStat, root: *const FsStat) bool {
    return st.dev == root.dev and st.ino == root.ino;
}

// ============================================================================
// Global State & Internal Exit-State Helpers (for fiber.zig)
// ============================================================================

var g_argc: c_int = 0;
var g_argv: ?[*]?[*:0]u8 = null;

var g_tmp_seq: u64 = 1;
var g_tky_umask_mu: std.c.pthread_mutex_t = std.c.PTHREAD_MUTEX_INITIALIZER;

var g_tky_cov_counts: ?[*]u64 = null;
var g_tky_cov_len: i64 = 0;

var g_tky_exit_code: c_int = 0;
var g_tky_main_ok: bool = false;

threadlocal var tl_cache_path_buf: [4096]u8 = @splat(0);
threadlocal var tl_cache_sig_buf: [160]u8 = @splat(0);
threadlocal var tl_cache_stats_buf: [96]u8 = @splat(0);

const empty_env = [_:null]?[*:0]const u8{null};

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

fn makeIoError(msg: ?[*:0]const u8, out: *TkyOutcome) TkyStatus {
    const s = string.tky_str_from_cstr(msg orelse "io error");
    out.value = rc.tky_box_new(abi.TKY_OBJ_ERROR, abi.BUILTIN_IO_ERROR_TAG, 1, @ptrCast(&s));
    rc.release(s);
    return .err;
}

fn getEnviron() ?[*:null]?[*:0]u8 {
    if (comptime is_darwin) {
        const ep_ptr = _NSGetEnviron() orelse return null;
        return ep_ptr.*;
    } else {
        return std.c.environ;
    }
}

fn formatTmpPath(p: [*:0]const u8, out: [*]u8, cap: usize) void {
    const seq = @atomicRmw(u64, &g_tmp_seq, .Add, 1, .monotonic);
    var ts: std.c.timespec = .{ .sec = 0, .nsec = 0 };
    _ = std.c.clock_gettime(.REALTIME, &ts);
    const addr: u64 = @intFromPtr(&seq);
    const nsec_u: u64 = @bitCast(@as(i64, ts.nsec));
    const mix: u64 = addr ^ (nsec_u *% 2654435761) ^ (seq *% 0x9e3779b97f4a7c15);
    const pid_u: c_ulong = @intCast(std.c.getpid());
    _ = snprintf(out, cap, "%s.tmp.%lu.%llu.%08llx", p, pid_u, @as(c_ulonglong, seq), @as(c_ulonglong, mix & 0xffff_ffff));
}

fn writeAllFd(fd: std.c.fd_t, data: [*]const u8, len: usize) bool {
    var off: usize = 0;
    while (off < len) {
        const n = std.c.write(fd, data + off, len - off);
        if (n < 0) {
            if (std.c._errno().* == EINTR) continue;
            return false;
        }
        off += @intCast(n);
    }
    return true;
}

fn fsWriteBytesAtomic(p: [*:0]const u8, data: ?[*]const u8, len: usize, errbuf: *[512]u8) bool {
    var preserve_mode = false;
    var existing_mode: std.c.mode_t = 0o644;
    var st: FsStat = undefined;
    if (statPath(p, &st) == 0) {
        if (!std.c.S.ISREG(statModeU32(&st))) {
            const f = std.c.fopen(p, "wb") orelse {
                _ = snprintf(errbuf, errbuf.len, "failed to write file '%s': %s", p, strerror(std.c._errno().*));
                return false;
            };
            if (len > 0) {
                if (data) |ptr| {
                    if (std.c.fwrite(ptr, 1, len, f) != len) {
                        const saved = std.c._errno().*;
                        _ = std.c.fclose(f);
                        _ = snprintf(errbuf, errbuf.len, "fwrite failed for '%s': %s", p, strerror(saved));
                        return false;
                    }
                }
            }
            if (std.c.fclose(f) != 0) {
                _ = snprintf(errbuf, errbuf.len, "fclose failed for '%s': %s", p, strerror(std.c._errno().*));
                return false;
            }
            return true;
        }
        preserve_mode = true;
        existing_mode = @intCast(statModeU32(&st) & 0o777);
    }

    const plen = std.mem.len(p);
    const tcap = plen + 96;
    const tmp_raw = std.c.malloc(tcap) orelse {
        _ = snprintf(errbuf, errbuf.len, "out of memory allocating temp path for '%s'", p);
        return false;
    };
    defer std.c.free(tmp_raw);
    const tmp: [*:0]u8 = @ptrCast(tmp_raw);

    const open_mode: c_int = @intCast(if (preserve_mode) existing_mode else @as(std.c.mode_t, 0o644));
    const flags: std.c.O = .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true };
    var fd: std.c.fd_t = -1;
    var attempt: u32 = 0;
    while (attempt < 16) : (attempt += 1) {
        formatTmpPath(p, tmp, tcap);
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
        _ = std.c.fchmod(fd, existing_mode);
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

fn statToArray(st: *const FsStat, stat_rc: c_int) TkyVal {
    const v = collections.arrAlloc(abi.TKY_OBJ_ARRAY, 9);
    v.len = 9;
    const data = v.data.?;
    if (stat_rc != 0) {
        for (0..9) |i| data[i] = abi.tkyInt(0);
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

fn covMkdirs(path: [*:0]const u8) void {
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
            _ = std.c.mkdir(@ptrCast(tmp), 0o755);
            tmp[i] = '/';
        }
    }
    _ = std.c.mkdir(@ptrCast(tmp), 0o755);
}

fn fillOsCsprng(buf: [*]u8, len: usize) c_int {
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

fn capturePipe(fds: *[2]std.c.fd_t) c_int {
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

fn moveFdAboveStdio(fd: *std.c.fd_t) bool {
    if (fd.* >= 3) return true;
    const nfd = std.c.fcntl(fd.*, f_dupfd_cloexec, @as(c_int, 3));
    if (nfd < 0) return false;
    _ = std.c.close(fd.*);
    fd.* = nfd;
    return true;
}

fn appendBytesRaw(buf: *?[*]u8, len: *usize, cap: *usize, src: [*]const u8, n: usize) bool {
    if (n == 0) return true;
    if (n > std.math.maxInt(usize) - len.* - 1) return false;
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
        const grown_raw = std.c.realloc(buf.*, next) orelse return false;
        buf.* = @ptrCast(grown_raw);
        cap.* = next;
    }
    const dst = buf.*.?;
    @memcpy(dst[len.* .. len.* + n], src[0..n]);
    len.* += n;
    dst[len.*] = 0;
    return true;
}

fn waitExitCode(status: c_int) c_int {
    const raw: u32 = @bitCast(status);
    if (std.c.W.IFEXITED(raw)) return @intCast(std.c.W.EXITSTATUS(raw));
    return 128 + @as(c_int, @intCast(@backingInt(std.c.W.TERMSIG(raw))));
}

fn removeAllImpl(path: [*:0]const u8, err_buf: *[512]u8) c_int {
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
    const d = std.c.opendir(path) orelse {
        if (std.c._errno().* == ENOENT) return 0;
        _ = snprintf(err_buf, err_buf.len, "opendir '%s' failed: %s", path, strerror(std.c._errno().*));
        return -1;
    };
    var root: FsStat = undefined;
    if (fstatFd(dirfd(d), &st) != 0 or statPath("/", &root) != 0) {
        _ = snprintf(err_buf, err_buf.len, "cannot verify directory '%s': %s", path, strerror(std.c._errno().*));
        _ = std.c.closedir(d);
        return -1;
    }
    if (fsIsRoot(&st, &root)) {
        _ = snprintf(err_buf, err_buf.len, "refusing to remove root directory: '%s'", path);
        _ = std.c.closedir(d);
        return -1;
    }
    const plen = std.mem.len(path);
    var rc_val: c_int = 0;
    while (std.c.readdir(d)) |ent| {
        const name = std.mem.sliceTo(&ent.name, 0);
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
        const clen = plen + 1 + name.len + 1;
        const child_raw = std.c.malloc(clen) orelse {
            _ = snprintf(err_buf, err_buf.len, "out of memory removing '%s'", path);
            rc_val = -1;
            break;
        };
        const child: [*]u8 = @ptrCast(child_raw);
        @memcpy(child[0..plen], path[0..plen]);
        child[plen] = '/';
        @memcpy(child[plen + 1 .. plen + 1 + name.len], name);
        child[plen + 1 + name.len] = 0;
        rc_val = removeAllImpl(@ptrCast(child), err_buf);
        std.c.free(child_raw);
        if (rc_val != 0) break;
    }
    _ = std.c.closedir(d);
    if (rc_val != 0) return rc_val;
    if (std.c.rmdir(path) != 0 and std.c._errno().* != ENOENT) {
        _ = snprintf(err_buf, err_buf.len, "rmdir '%s' failed: %s", path, strerror(std.c._errno().*));
        return -1;
    }
    return 0;
}

fn cmpCstrC(a: *const anyopaque, b: *const anyopaque) callconv(.c) c_int {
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
            const next: usize = if (self.cap == 0) 64 else self.cap * 2;
            const grown_raw = std.c.realloc(self.items, next * @sizeOf(CacheFileEnt)) orelse {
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
            std.c.free(items);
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

fn dirStatsWalk(dir: [*:0]const u8, files_out: *i64, bytes_out: *i64) void {
    const d = std.c.opendir(dir) orelse return;
    defer _ = std.c.closedir(d);
    const dlen = std.mem.len(dir);
    while (std.c.readdir(d)) |ent| {
        const name = std.mem.sliceTo(&ent.name, 0);
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
        if (std.mem.eql(u8, name, ".last_prune")) continue;
        const full_cap = dlen + name.len + 2;
        const full_raw = std.c.malloc(full_cap) orelse continue;
        defer std.c.free(full_raw);
        const full: [*:0]u8 = @ptrCast(full_raw);
        _ = snprintf(full, full_cap, "%s/%s", dir, @as([*:0]const u8, @ptrCast(&ent.name)));
        var st: FsStat = undefined;
        if (lstatPath(full, &st) == 0) {
            const mode = statModeU32(&st);
            if (std.c.S.ISDIR(mode)) {
                dirStatsWalk(full, files_out, bytes_out);
            } else if (std.c.S.ISREG(mode)) {
                files_out.* += 1;
                bytes_out.* += st.size;
            }
        }
    }
}

fn pruneWalk(
    dir: [*:0]const u8,
    now_sec: i64,
    max_age_secs: i64,
    tmp_min_age_secs: i64,
    kept: *CacheFileList,
    removed_files: *i64,
    removed_bytes: *i64,
) void {
    const d = std.c.opendir(dir) orelse return;
    defer _ = std.c.closedir(d);
    const dlen = std.mem.len(dir);
    while (std.c.readdir(d)) |ent| {
        const name = std.mem.sliceTo(&ent.name, 0);
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
        if (std.mem.eql(u8, name, ".last_prune")) continue;
        const full_cap = dlen + name.len + 2;
        const full_raw = std.c.malloc(full_cap) orelse continue;
        const full: [*:0]u8 = @ptrCast(full_raw);
        _ = snprintf(full, full_cap, "%s/%s", dir, @as([*:0]const u8, @ptrCast(&ent.name)));
        var st: FsStat = undefined;
        if (lstatPath(full, &st) == 0) {
            const mode = statModeU32(&st);
            if (std.c.S.ISDIR(mode)) {
                pruneWalk(full, now_sec, max_age_secs, tmp_min_age_secs, kept, removed_files, removed_bytes);
                std.c.free(full_raw);
            } else if (std.c.S.ISREG(mode)) {
                const msec = statMtimeSec(&st);
                const mnsec = statMtimeNsec(&st);
                var age = now_sec - msec;
                if (age < 0) age = 0;
                const is_tmp = std.mem.indexOf(u8, name, ".tmp.") != null;
                if (is_tmp and tmp_min_age_secs >= 0 and age >= tmp_min_age_secs) {
                    if (std.c.unlink(full) == 0) {
                        removed_files.* += 1;
                        removed_bytes.* += st.size;
                    }
                    std.c.free(full_raw);
                } else if (max_age_secs > 0 and age >= max_age_secs) {
                    if (std.c.unlink(full) == 0) {
                        removed_files.* += 1;
                        removed_bytes.* += st.size;
                    }
                    std.c.free(full_raw);
                } else {
                    kept.push(full, st.size, msec, mnsec);
                }
            } else {
                std.c.free(full_raw);
            }
        } else {
            std.c.free(full_raw);
        }
    }
}

// ============================================================================
// Args / Env / Sys / Proc (10 exported symbols)
// ============================================================================

pub export fn tky_set_args(argc: c_int, argv: ?[*]?[*:0]u8) callconv(.c) void {
    g_argc = argc;
    g_argv = argv;
}

pub export fn tky_env_args_array() callconv(.c) TkyVal {
    const argv = g_argv orelse return collections.tky_array_empty();
    if (g_argc <= 1) return collections.tky_array_empty();
    const n: usize = @intCast(g_argc - 1);
    const arr_obj = collections.arrAlloc(abi.TKY_OBJ_ARRAY, n);
    arr_obj.len = n;
    if (arr_obj.data) |dst| {
        for (0..n) |i| dst[i] = string.tky_str_from_cstr(argv[i + 1]);
    }
    return abi.tkyObj(&arr_obj.hdr);
}

pub export fn tky_env_args() callconv(.c) TkyVal {
    const argv = g_argv orelse return rc.tky_list_new(0, null);
    if (g_argc <= 1) return rc.tky_list_new(0, null);
    const n: usize = @intCast(g_argc - 1);
    const vals: [*]TkyVal = @ptrCast(@alignCast(rc.xcalloc(n, @sizeOf(TkyVal), "tky_env_args").?));
    for (0..n) |i| {
        vals[i] = string.tky_str_from_cstr(argv[i + 1]);
    }
    const list = rc.tky_list_new(@intCast(n), vals);
    for (0..n) |i| rc.release(vals[i]);
    std.c.free(vals);
    return list;
}

pub export fn tky_env_get_or(key: TkyVal, def_val: TkyVal) callconv(.c) TkyVal {
    if (std.c.getenv(string.tky_str_cstr(key))) |val| {
        return string.tky_str_from_cstr(val);
    }
    return rc.retain(def_val);
}

pub export fn tky_env_entries_array() callconv(.c) TkyVal {
    const envp = getEnviron() orelse return collections.tky_array_empty();
    var count: usize = 0;
    while (envp[count] != null) : (count += 1) {}
    if (count == 0) return collections.tky_array_empty();
    const arr_obj = collections.arrAlloc(abi.TKY_OBJ_ARRAY, count);
    arr_obj.len = count;
    if (arr_obj.data) |dst| {
        for (0..count) |i| dst[i] = string.tky_str_from_cstr(envp[i]);
    }
    return abi.tkyObj(&arr_obj.hdr);
}

pub export fn tky_env_entries() callconv(.c) TkyVal {
    const envp = getEnviron() orelse return rc.tky_list_new(0, null);
    var count: usize = 0;
    while (envp[count] != null) : (count += 1) {}
    if (count == 0) return rc.tky_list_new(0, null);
    const raw = std.c.calloc(count, @sizeOf(TkyVal)) orelse return rc.tky_list_new(0, null);
    const vals: [*]TkyVal = @ptrCast(@alignCast(raw));
    for (0..count) |i| {
        vals[i] = string.tky_str_from_cstr(envp[i]);
    }
    const list = rc.tky_list_new(@intCast(count), vals);
    for (0..count) |i| rc.release(vals[i]);
    std.c.free(vals);
    return list;
}

pub export fn tky_sys_random_bytes(count: i64, out: *TkyOutcome) callconv(.c) TkyStatus {
    if (count < 0) return makeIoError("randomBytes count must be non-negative", out);
    if (count == 0) {
        const empty = collections.arrAlloc(abi.TKY_OBJ_ARRAY, 0);
        out.value = abi.tkyObj(&empty.hdr);
        return .ok;
    }
    if (count > 16 * 1024 * 1024) {
        return makeIoError("randomBytes count exceeds maximum allocation", out);
    }
    const n: usize = @intCast(count);
    const raw_ptr = std.c.malloc(n) orelse return makeIoError("out of memory in randomBytes", out);
    const raw: [*]u8 = @ptrCast(raw_ptr);
    if (fillOsCsprng(raw, n) != 0) {
        const err = std.c._errno().*;
        std.c.free(raw_ptr);
        var msg: [256]u8 = undefined;
        _ = snprintf(&msg, msg.len, "OS CSPRNG failed: %s", strerror(err));
        return makeIoError(@ptrCast(&msg), out);
    }
    const v = collections.arrAlloc(abi.TKY_OBJ_ARRAY, n);
    const data = v.data.?;
    for (0..n) |i| {
        data[i] = abi.tkyInt(@intCast(raw[i]));
    }
    v.len = n;
    @memset(raw[0..n], 0);
    std.c.free(raw_ptr);
    out.value = abi.tkyObj(&v.hdr);
    return .ok;
}

pub export fn tky_sys_umask() callconv(.c) i64 {
    _ = std.c.pthread_mutex_lock(&g_tky_umask_mu);
    const m = std.c.umask(0);
    _ = std.c.umask(m);
    _ = std.c.pthread_mutex_unlock(&g_tky_umask_mu);
    return @intCast(m);
}

pub export fn tky_sys_uid() callconv(.c) i64 {
    return @intCast(std.c.getuid());
}

pub export fn tky_sys_exit(code: i64) callconv(.c) TkyStatus {
    tky_proc_set_exit_code(code);
    return .exit;
}

pub export fn tky_proc_run(prog: TkyVal, args_list: TkyVal, out: *TkyOutcome) callconv(.c) TkyStatus {
    fiber.enterFfiCurrent();
    defer fiber.exitFfiCurrent();
    const prog_s = string.tky_str_cstr(prog);
    const is_arr = abi.tkyValAsObj(args_list, abi.TKY_OBJ_ARRAY) != null;
    var argc_extra = if (is_arr) collections.tky_array_len(args_list) else rc.tky_list_len(args_list);
    if (argc_extra < 0) argc_extra = 0;
    const extra_n: usize = @intCast(argc_extra);
    if (extra_n > std.math.maxInt(usize) - 2) rc.tky_oom_abort("tky_proc_run");
    const total = extra_n + 2;
    const argv: [*:null]?[*:0]const u8 = @ptrCast(@alignCast(rc.xcalloc(total, @sizeOf(?[*:0]const u8), "tky_proc_run").?));
    const retained: ?[*]TkyVal = if (extra_n > 0)
        @ptrCast(@alignCast(rc.xcalloc(extra_n, @sizeOf(TkyVal), "tky_proc_run")))
    else
        null;
    argv[0] = prog_s;
    for (0..extra_n) |i| {
        const val = if (is_arr) collections.tky_array_get(args_list, @intCast(i)) else rc.tky_list_get(args_list, @intCast(i));
        retained.?[i] = val;
        argv[i + 1] = string.tky_str_cstr(val);
    }
    argv[extra_n + 1] = null;

    var pid: std.c.pid_t = 0;
    const envp: [*:null]const ?[*:0]const u8 = if (getEnviron()) |ep| @ptrCast(ep) else &empty_env;
    var spawn_rc: c_int = 0;
    if (comptime is_darwin) {
        var attr: std.c.posix_spawnattr_t = undefined;
        const attr_init_rc = std.c.posix_spawnattr_init(&attr);
        defer if (attr_init_rc == 0) {
            _ = std.c.posix_spawnattr_destroy(&attr);
        };
        if (attr_init_rc == 0) {
            _ = std.c.posix_spawnattr_setflags(&attr, .{ .CLOEXEC_DEFAULT = true });
        }
        var actions: SpawnFileActions = undefined;
        const act_init_rc = posix_spawn_file_actions_init(&actions);
        defer if (act_init_rc == 0) {
            _ = posix_spawn_file_actions_destroy(&actions);
        };
        if (act_init_rc == 0) {
            inline for ([_]std.c.fd_t{ STDIN_FILENO, STDOUT_FILENO, STDERR_FILENO }) |fd| {
                if (std.c.fcntl(fd, std.c.F.GETFD, @as(c_int, 0)) != -1) {
                    _ = std.c.posix_spawn_file_actions_addinherit_np(&actions, fd);
                }
            }
        }
        if (attr_init_rc == 0 and act_init_rc == 0) {
            spawn_rc = posix_spawnp(&pid, prog_s, &actions, @ptrCast(&attr), argv, envp);
        } else {
            spawn_rc = if (attr_init_rc != 0) attr_init_rc else act_init_rc;
        }
    } else {
        spawn_rc = posix_spawnp(&pid, prog_s, null, null, argv, envp);
    }
    if (retained) |ret| {
        for (0..extra_n) |i| rc.release(ret[i]);
        std.c.free(ret);
    }
    std.c.free(@ptrCast(argv));
    if (spawn_rc != 0) {
        var msg: [512]u8 = undefined;
        _ = snprintf(&msg, msg.len, "failed to spawn '%s': %s", prog_s, strerror(spawn_rc));
        return makeIoError(@ptrCast(&msg), out);
    }
    var status: c_int = 0;
    while (std.c.waitpid(pid, &status, 0) < 0) {
        if (std.c._errno().* != EINTR) return makeIoError("waitpid failed", out);
    }
    out.value = abi.tkyInt(@intCast(waitExitCode(status)));
    return .ok;
}

pub export fn tky_proc_capture(prog: TkyVal, args_list: TkyVal, out: *TkyOutcome) callconv(.c) TkyStatus {
    fiber.enterFfiCurrent();
    defer fiber.exitFfiCurrent();
    const prog_s = string.tky_str_cstr(prog);
    const is_arr = abi.tkyValAsObj(args_list, abi.TKY_OBJ_ARRAY) != null;
    var argc_extra = if (is_arr) collections.tky_array_len(args_list) else rc.tky_list_len(args_list);
    if (argc_extra < 0) argc_extra = 0;
    const extra_n: usize = @intCast(argc_extra);

    var stdout_pipe = [2]std.c.fd_t{ -1, -1 };
    var stderr_pipe = [2]std.c.fd_t{ -1, -1 };
    if (capturePipe(&stdout_pipe) != 0) {
        return makeIoError("failed to create stdout pipe", out);
    }
    if (capturePipe(&stderr_pipe) != 0) {
        _ = std.c.close(stdout_pipe[0]);
        _ = std.c.close(stdout_pipe[1]);
        return makeIoError("failed to create stderr pipe", out);
    }
    if (!moveFdAboveStdio(&stdout_pipe[0]) or
        !moveFdAboveStdio(&stdout_pipe[1]) or
        !moveFdAboveStdio(&stderr_pipe[0]) or
        !moveFdAboveStdio(&stderr_pipe[1]))
    {
        _ = std.c.close(stdout_pipe[0]);
        _ = std.c.close(stdout_pipe[1]);
        _ = std.c.close(stderr_pipe[0]);
        _ = std.c.close(stderr_pipe[1]);
        return makeIoError("failed to relocate capture pipe descriptors", out);
    }

    if (extra_n > std.math.maxInt(usize) - 2) rc.tky_oom_abort("tky_proc_capture");
    const total = extra_n + 2;
    const argv: [*:null]?[*:0]const u8 = @ptrCast(@alignCast(rc.xcalloc(total, @sizeOf(?[*:0]const u8), "tky_proc_capture").?));
    const retained: ?[*]TkyVal = if (extra_n > 0)
        @ptrCast(@alignCast(rc.xcalloc(extra_n, @sizeOf(TkyVal), "tky_proc_capture")))
    else
        null;
    argv[0] = prog_s;
    for (0..extra_n) |i| {
        const val = if (is_arr) collections.tky_array_get(args_list, @intCast(i)) else rc.tky_list_get(args_list, @intCast(i));
        retained.?[i] = val;
        argv[i + 1] = string.tky_str_cstr(val);
    }
    argv[extra_n + 1] = null;

    var actions: SpawnFileActions = if (comptime is_darwin) undefined else .{};
    const act_init_rc = posix_spawn_file_actions_init(&actions);
    defer if (act_init_rc == 0) {
        _ = posix_spawn_file_actions_destroy(&actions);
    };
    if (act_init_rc == 0) {
        _ = posix_spawn_file_actions_addclose(&actions, stdout_pipe[0]);
        _ = posix_spawn_file_actions_addclose(&actions, stderr_pipe[0]);
        _ = posix_spawn_file_actions_adddup2(&actions, stdout_pipe[1], STDOUT_FILENO);
        _ = posix_spawn_file_actions_adddup2(&actions, stderr_pipe[1], STDERR_FILENO);
        _ = posix_spawn_file_actions_addclose(&actions, stdout_pipe[1]);
        _ = posix_spawn_file_actions_addclose(&actions, stderr_pipe[1]);
        if (comptime is_darwin) {
            if (std.c.fcntl(STDIN_FILENO, std.c.F.GETFD, @as(c_int, 0)) != -1) {
                _ = std.c.posix_spawn_file_actions_addinherit_np(&actions, STDIN_FILENO);
            }
        }
    }

    var pid: std.c.pid_t = 0;
    const envp: [*:null]const ?[*:0]const u8 = if (getEnviron()) |ep| @ptrCast(ep) else &empty_env;
    var spawn_rc: c_int = 0;
    if (comptime is_darwin) {
        var attr: std.c.posix_spawnattr_t = undefined;
        const attr_init_rc = std.c.posix_spawnattr_init(&attr);
        defer if (attr_init_rc == 0) {
            _ = std.c.posix_spawnattr_destroy(&attr);
        };
        if (attr_init_rc == 0) {
            _ = std.c.posix_spawnattr_setflags(&attr, .{ .CLOEXEC_DEFAULT = true });
        }
        if (attr_init_rc == 0 and act_init_rc == 0) {
            spawn_rc = posix_spawnp(&pid, prog_s, &actions, @ptrCast(&attr), argv, envp);
        } else {
            spawn_rc = if (attr_init_rc != 0) attr_init_rc else act_init_rc;
        }
    } else {
        if (act_init_rc == 0) {
            spawn_rc = posix_spawnp(&pid, prog_s, &actions, null, argv, envp);
        } else {
            spawn_rc = act_init_rc;
        }
    }
    if (retained) |ret| {
        for (0..extra_n) |i| rc.release(ret[i]);
        std.c.free(ret);
    }
    std.c.free(@ptrCast(argv));
    _ = std.c.close(stdout_pipe[1]);
    _ = std.c.close(stderr_pipe[1]);

    if (spawn_rc != 0) {
        _ = std.c.close(stdout_pipe[0]);
        _ = std.c.close(stderr_pipe[0]);
        var msg: [512]u8 = undefined;
        _ = snprintf(&msg, msg.len, "failed to spawn '%s': %s", prog_s, strerror(spawn_rc));
        return makeIoError(@ptrCast(&msg), out);
    }

    var out_buf: ?[*]u8 = null;
    var out_len: usize = 0;
    var out_cap: usize = 0;
    var err_buf: ?[*]u8 = null;
    var err_len: usize = 0;
    var err_cap: usize = 0;
    var oom = false;

    var pfds = [2]std.c.pollfd{
        .{ .fd = stdout_pipe[0], .events = std.c.POLL.IN, .revents = 0 },
        .{ .fd = stderr_pipe[0], .events = std.c.POLL.IN, .revents = 0 },
    };
    var open_fds: usize = 2;
    var chunk: [4096]u8 = undefined;
    const ready_mask: i16 = std.c.POLL.IN | std.c.POLL.HUP | std.c.POLL.ERR;

    while (open_fds > 0) {
        const prc = std.c.poll(&pfds, 2, -1);
        if (prc < 0) {
            if (std.c._errno().* == EINTR) continue;
            break;
        }
        for (0..2) |i| {
            if (pfds[i].fd < 0) continue;
            if ((pfds[i].revents & ready_mask) != 0) {
                const n = std.c.read(pfds[i].fd, &chunk, chunk.len);
                if (n > 0) {
                    const nu: usize = @intCast(n);
                    if (i == 0) {
                        if (!appendBytesRaw(&out_buf, &out_len, &out_cap, &chunk, nu)) oom = true;
                    } else {
                        if (!appendBytesRaw(&err_buf, &err_len, &err_cap, &chunk, nu)) oom = true;
                    }
                } else if (n == 0 or (n < 0 and std.c._errno().* != EINTR)) {
                    _ = std.c.close(pfds[i].fd);
                    pfds[i].fd = -1;
                    open_fds -= 1;
                }
            }
        }
    }
    if (pfds[0].fd >= 0) _ = std.c.close(pfds[0].fd);
    if (pfds[1].fd >= 0) _ = std.c.close(pfds[1].fd);

    var status: c_int = 0;
    while (std.c.waitpid(pid, &status, 0) < 0) {
        if (std.c._errno().* != EINTR) {
            std.c.free(out_buf);
            std.c.free(err_buf);
            return makeIoError("waitpid failed", out);
        }
    }
    if (oom) {
        std.c.free(out_buf);
        std.c.free(err_buf);
        return makeIoError("out of memory capturing process output", out);
    }

    const out_s = string.tky_str_new(out_buf orelse "", out_len);
    const err_s = string.tky_str_new(err_buf orelse "", err_len);
    std.c.free(out_buf);
    std.c.free(err_buf);
    const fields = [3]TkyVal{ abi.tkyInt(@intCast(waitExitCode(status))), out_s, err_s };
    const tup = rc.tky_box_new(abi.TKY_OBJ_TUPLE, 0, 3, &fields);
    rc.release(out_s);
    rc.release(err_s);
    out.value = tup;
    return .ok;
}

// ============================================================================
// Filesystem Primitives (18 exported symbols)
// ============================================================================

pub export fn tky_fs_read_file(path: TkyVal, out: *TkyOutcome) callconv(.c) TkyStatus {
    const p = string.tky_str_cstr(path);
    const f = std.c.fopen(p, "rb") orelse {
        var buf: [512]u8 = undefined;
        _ = snprintf(&buf, buf.len, "failed to open file '%s': %s", p, strerror(std.c._errno().*));
        return makeIoError(@ptrCast(&buf), out);
    };
    if (fseek(f, 0, std.c.SEEK.END) != 0) {
        _ = std.c.fclose(f);
        return makeIoError("fseek failed", out);
    }
    const sz = ftell(f);
    if (sz < 0) {
        _ = std.c.fclose(f);
        return makeIoError("ftell failed", out);
    }
    rewind(f);
    const size_u: usize = @intCast(sz);
    const data_raw = std.c.malloc(size_u + 1) orelse {
        _ = std.c.fclose(f);
        return makeIoError("out of memory reading file", out);
    };
    const data: [*]u8 = @ptrCast(data_raw);
    const nread: usize = if (size_u > 0) std.c.fread(data, 1, size_u, f) else 0;
    _ = std.c.fclose(f);
    data[nread] = 0;
    out.value = string.tky_str_new(data, nread);
    std.c.free(data_raw);
    return .ok;
}

pub export fn tky_fs_write_file(path: TkyVal, content: TkyVal, out: *TkyOutcome) callconv(.c) TkyStatus {
    const p = string.tky_str_cstr(path);
    const len = string.tky_str_len(content);
    const bytes: [*]const u8 = @ptrCast(string.tky_str_cstr(content));
    var errbuf: [512]u8 = undefined;
    if (!fsWriteBytesAtomic(p, bytes, len, &errbuf)) {
        return makeIoError(@ptrCast(&errbuf), out);
    }
    out.value = abi.tkyUnit();
    return .ok;
}

pub export fn tky_fs_write_buffer(path: TkyVal, buf: TkyVal, out: *TkyOutcome) callconv(.c) TkyStatus {
    const p = string.tky_str_cstr(path);
    var bytes: ?[*]const u8 = null;
    var len: usize = 0;
    if (abi.tkyValAsObj(buf, abi.TKY_OBJ_MUT_BUF)) |obj| {
        const b: *const TkyBuf = @ptrCast(@alignCast(obj));
        bytes = b.data;
        len = b.len;
    }
    var errbuf: [512]u8 = undefined;
    if (!fsWriteBytesAtomic(p, bytes, len, &errbuf)) {
        return makeIoError(@ptrCast(&errbuf), out);
    }
    out.value = abi.tkyUnit();
    return .ok;
}

pub export fn tky_fs_lstat(path: TkyVal) callconv(.c) TkyVal {
    var st: FsStat = undefined;
    const rc_val = lstatPath(string.tky_str_cstr(path), &st);
    return statToArray(&st, rc_val);
}

pub export fn tky_fs_stat(path: TkyVal) callconv(.c) TkyVal {
    var st: FsStat = undefined;
    const rc_val = statPath(string.tky_str_cstr(path), &st);
    return statToArray(&st, rc_val);
}

pub export fn tky_fs_list_dir_types(path: TkyVal, out: *TkyOutcome) callconv(.c) TkyStatus {
    const p = string.tky_str_cstr(path);
    const d = std.c.opendir(p) orelse {
        var msg: [512]u8 = undefined;
        _ = snprintf(&msg, msg.len, "failed to open dir '%s': %s", p, strerror(std.c._errno().*));
        return makeIoError(@ptrCast(&msg), out);
    };
    const v = collections.arrAlloc(abi.TKY_OBJ_ARRAY, 16);
    while (std.c.readdir(d)) |ent| {
        const name = std.mem.sliceTo(&ent.name, 0);
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
        const kch: u8 = switch (ent.type) {
            std.c.DT.REG => '1',
            std.c.DT.DIR => '2',
            std.c.DT.LNK => '3',
            std.c.DT.FIFO, std.c.DT.CHR, std.c.DT.BLK, std.c.DT.SOCK => '4',
            else => '0',
        };
        const hdr = rc.allocObjUninit(@sizeOf(TkyString) + 1 + name.len + 1, abi.TKY_OBJ_STRING, 0, null);
        const s: *TkyString = @ptrCast(@alignCast(hdr));
        s.len = 1 + name.len;
        const dst = s.dataPtr();
        dst[0] = kch;
        if (name.len > 0) @memcpy(dst[1 .. 1 + name.len], name);
        dst[1 + name.len] = 0;

        if (v.len == v.cap) {
            if (v.cap > (std.math.maxInt(usize) / @sizeOf(TkyVal)) / 2) {
                rc.releaseObj(&s.hdr);
                rc.releaseObj(&v.hdr);
                _ = std.c.closedir(d);
                return makeIoError("out of memory in listDirTypes", out);
            }
            const ncap: usize = if (v.cap == 0) 16 else v.cap * 2;
            const ndata_raw = std.c.realloc(v.data, ncap * @sizeOf(TkyVal)) orelse {
                rc.releaseObj(&s.hdr);
                rc.releaseObj(&v.hdr);
                _ = std.c.closedir(d);
                return makeIoError("out of memory in listDirTypes", out);
            };
            v.data = @ptrCast(@alignCast(ndata_raw));
            v.cap = ncap;
        }
        v.data.?[v.len] = abi.tkyObj(&s.hdr);
        v.len += 1;
    }
    _ = std.c.closedir(d);
    out.value = abi.tkyObj(&v.hdr);
    return .ok;
}

pub export fn tky_fs_list_dir_lstat(path: TkyVal, out: *TkyOutcome) callconv(.c) TkyStatus {
    const p = string.tky_str_cstr(path);
    const d = std.c.opendir(p) orelse {
        var msg: [512]u8 = undefined;
        _ = snprintf(&msg, msg.len, "failed to open dir '%s': %s", p, strerror(std.c._errno().*));
        return makeIoError(@ptrCast(&msg), out);
    };
    const dfd = dirfd(d);
    if (dfd < 0) {
        _ = std.c.closedir(d);
        return makeIoError("dirfd failed in listDirLstat", out);
    }
    const b = buffer.bufAlloc(4096);
    buffer.bufPutU32Le(b, 0);
    var count: u32 = 0;
    while (std.c.readdir(d)) |ent| {
        const name = std.mem.sliceTo(&ent.name, 0);
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
        if (name.len > 65535) continue;
        var st: FsStat = undefined;
        if (fstatatNoFollow(dfd, @ptrCast(&ent.name), &st) != 0) continue;
        const mode = statModeU32(&st);
        const kind: u8 = if (std.c.S.ISREG(mode))
            1
        else if (std.c.S.ISDIR(mode))
            2
        else if (std.c.S.ISLNK(mode))
            3
        else
            4;
        const disk_bytes: i64 = st.blocks *% 512;
        buffer.bufPutU16Le(b, @intCast(name.len));
        if (name.len > 0) {
            buffer.bufReserve(b, name.len);
            @memcpy(b.data.?[b.len .. b.len + name.len], name);
            b.len += name.len;
        }
        buffer.bufReserve(b, 1);
        b.data.?[b.len] = kind;
        b.len += 1;
        buffer.bufPutI64Le(b, st.size);
        buffer.bufPutI64Le(b, disk_bytes);
        buffer.bufPutI64Le(b, statDevI64(&st));
        buffer.bufPutI64Le(b, statInoI64(&st));
        buffer.bufPutI64Le(b, statNlinkI64(&st));
        buffer.bufPutI64Le(b, @intCast(mode));
        buffer.bufPutI64Le(b, statMtimeMs(&st));
        count += 1;
    }
    _ = std.c.closedir(d);
    const data = b.data.?;
    data[0] = @truncate(count);
    data[1] = @truncate(count >> 8);
    data[2] = @truncate(count >> 16);
    data[3] = @truncate(count >> 24);
    out.value = abi.tkyObj(&b.hdr);
    return .ok;
}

pub export fn tky_fs_read_bytes(path: TkyVal, out: *TkyOutcome) callconv(.c) TkyStatus {
    const p = string.tky_str_cstr(path);
    const f = std.c.fopen(p, "rb") orelse {
        var msg: [512]u8 = undefined;
        _ = snprintf(&msg, msg.len, "failed to open file '%s': %s", p, strerror(std.c._errno().*));
        return makeIoError(@ptrCast(&msg), out);
    };
    var st: FsStat = undefined;
    const fstat_ok = fstatFd(fileno(f), &st) == 0;
    if (fstat_ok and std.c.S.ISDIR(statModeU32(&st))) {
        _ = std.c.fclose(f);
        var msg: [512]u8 = undefined;
        _ = snprintf(&msg, msg.len, "failed to read bytes '%s': is a directory", p);
        return makeIoError(@ptrCast(&msg), out);
    }
    const hint: usize = if (fstat_ok and std.c.S.ISREG(statModeU32(&st)) and st.size > 0)
        @intCast(st.size)
    else
        0;
    const b = buffer.bufAlloc(hint);
    const chunk: usize = 65536;
    while (true) {
        buffer.bufReserve(b, chunk);
        const got = std.c.fread(b.data.? + b.len, 1, chunk, f);
        b.len += got;
        if (got < chunk) {
            if (ferror(f) != 0) {
                const err = std.c._errno().*;
                _ = std.c.fclose(f);
                rc.releaseObj(&b.hdr);
                var msg: [512]u8 = undefined;
                _ = snprintf(&msg, msg.len, "failed to read file '%s': %s", p, strerror(err));
                return makeIoError(@ptrCast(&msg), out);
            }
            break;
        }
    }
    _ = std.c.fclose(f);
    out.value = abi.tkyObj(&b.hdr);
    return .ok;
}

pub export fn tky_fs_write_bytes(path: TkyVal, buf: TkyVal) callconv(.c) bool {
    const f = std.c.fopen(string.tky_str_cstr(path), "wb") orelse return false;
    var ok = true;
    if (abi.tkyValAsObj(buf, abi.TKY_OBJ_MUT_BUF)) |obj| {
        const b: *const TkyBuf = @ptrCast(@alignCast(obj));
        if (b.len > 0) {
            if (b.data) |ptr| {
                if (std.c.fwrite(ptr, 1, b.len, f) != b.len) ok = false;
            }
        }
    }
    if (std.c.fclose(f) != 0) ok = false;
    return ok;
}

pub export fn tky_fs_append_bytes(path: TkyVal, buf: TkyVal) callconv(.c) bool {
    const fd = std.c.open(
        string.tky_str_cstr(path),
        .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true },
        @as(c_int, 0o666),
    );
    if (fd < 0) return false;
    var ok = true;
    if (abi.tkyValAsObj(buf, abi.TKY_OBJ_MUT_BUF)) |obj| {
        const b: *const TkyBuf = @ptrCast(@alignCast(obj));
        if (b.data) |ptr| {
            var off: usize = 0;
            while (off < b.len) {
                const w = std.c.write(fd, ptr + off, b.len - off);
                if (w > 0) {
                    off += @intCast(w);
                } else if (w < 0 and std.c._errno().* == EINTR) {
                    continue;
                } else {
                    ok = false;
                    break;
                }
            }
        }
    }
    if (std.c.close(fd) != 0) ok = false;
    return ok;
}

pub export fn tky_fs_list_dir_array(path: TkyVal, out: *TkyOutcome) callconv(.c) TkyStatus {
    const p = string.tky_str_cstr(path);
    const d = std.c.opendir(p) orelse {
        var msg: [512]u8 = undefined;
        _ = snprintf(&msg, msg.len, "failed to open dir '%s': %s", p, strerror(std.c._errno().*));
        return makeIoError(@ptrCast(&msg), out);
    };
    var cap: usize = 16;
    var count: usize = 0;
    var names: [*][*:0]u8 = @ptrCast(@alignCast(rc.xcalloc(cap, @sizeOf([*:0]u8), "tky_fs_list_dir_array").?));
    while (std.c.readdir(d)) |ent| {
        const name = std.mem.sliceTo(&ent.name, 0);
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
        if (count == cap) {
            if (cap > std.math.maxInt(usize) / 2) rc.tky_oom_abort("tky_fs_list_dir_array");
            cap *= 2;
            names = @ptrCast(@alignCast(rc.xreallocArray(@ptrCast(names), cap, @sizeOf([*:0]u8), "tky_fs_list_dir_array")));
        }
        const dup_raw = std.c.malloc(name.len + 1) orelse rc.tky_oom_abort("tky_fs_list_dir_array");
        const dup: [*]u8 = @ptrCast(dup_raw);
        @memcpy(dup[0..name.len], name);
        dup[name.len] = 0;
        names[count] = @ptrCast(dup);
        count += 1;
    }
    _ = std.c.closedir(d);
    if (count > 1) {
        rc.qsort(@ptrCast(names), count, @sizeOf([*:0]u8), cmpCstrC);
    }
    const arr_obj = collections.arrAlloc(abi.TKY_OBJ_ARRAY, count);
    arr_obj.len = count;
    if (arr_obj.data) |dst| {
        for (0..count) |i| {
            dst[i] = string.tky_str_from_cstr(names[i]);
            std.c.free(names[i]);
        }
    }
    std.c.free(@ptrCast(names));
    out.value = abi.tkyObj(&arr_obj.hdr);
    return .ok;
}

pub export fn tky_fs_list_dir(path: TkyVal, out: *TkyOutcome) callconv(.c) TkyStatus {
    const p = string.tky_str_cstr(path);
    const d = std.c.opendir(p) orelse {
        var msg: [512]u8 = undefined;
        _ = snprintf(&msg, msg.len, "failed to open dir '%s': %s", p, strerror(std.c._errno().*));
        return makeIoError(@ptrCast(&msg), out);
    };
    var cap: usize = 16;
    var count: usize = 0;
    var names: [*][*:0]u8 = @ptrCast(@alignCast(rc.xcalloc(cap, @sizeOf([*:0]u8), "tky_fs_list_dir").?));
    while (std.c.readdir(d)) |ent| {
        const name = std.mem.sliceTo(&ent.name, 0);
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
        if (count == cap) {
            if (cap > std.math.maxInt(usize) / 2) rc.tky_oom_abort("tky_fs_list_dir");
            cap *= 2;
            names = @ptrCast(@alignCast(rc.xreallocArray(@ptrCast(names), cap, @sizeOf([*:0]u8), "tky_fs_list_dir")));
        }
        const dup_raw = std.c.malloc(name.len + 1) orelse rc.tky_oom_abort("tky_fs_list_dir");
        const dup: [*]u8 = @ptrCast(dup_raw);
        @memcpy(dup[0..name.len], name);
        dup[name.len] = 0;
        names[count] = @ptrCast(dup);
        count += 1;
    }
    _ = std.c.closedir(d);
    if (count > 1) {
        rc.qsort(@ptrCast(names), count, @sizeOf([*:0]u8), cmpCstrC);
    }
    const vals: ?[*]TkyVal = if (count > 0)
        @ptrCast(@alignCast(rc.xcalloc(count, @sizeOf(TkyVal), "tky_fs_list_dir")))
    else
        null;
    for (0..count) |i| {
        vals.?[i] = string.tky_str_from_cstr(names[i]);
        std.c.free(names[i]);
    }
    std.c.free(@ptrCast(names));
    out.value = rc.tky_list_new(@intCast(count), vals);
    if (vals) |arr| {
        for (0..count) |i| rc.release(arr[i]);
        std.c.free(arr);
    }
    return .ok;
}

pub export fn tky_fs_is_dir(path: TkyVal) callconv(.c) bool {
    var st: FsStat = undefined;
    if (statPath(string.tky_str_cstr(path), &st) != 0) return false;
    return std.c.S.ISDIR(statModeU32(&st));
}

pub export fn tky_fs_exists(path: TkyVal) callconv(.c) bool {
    var st: FsStat = undefined;
    return statPath(string.tky_str_cstr(path), &st) == 0;
}

pub export fn tky_fs_mkdir_all(path: TkyVal, out: *TkyOutcome) callconv(.c) TkyStatus {
    const p = string.tky_str_cstr(path);
    const len = std.mem.len(p);
    if (len == 0) {
        out.value = abi.tkyUnit();
        return .ok;
    }
    if (len == std.math.maxInt(usize)) rc.tky_oom_abort("tky_fs_mkdir_all");
    const tmp_raw = rc.xmalloc(len + 1, "tky_fs_mkdir_all");
    defer std.c.free(tmp_raw);
    const tmp: [*]u8 = @ptrCast(tmp_raw);
    @memcpy(tmp[0 .. len + 1], p[0 .. len + 1]);
    var i: usize = 1;
    while (i < len) : (i += 1) {
        if (tmp[i] == '/') {
            tmp[i] = 0;
            if (std.c.mkdir(@ptrCast(tmp), 0o755) != 0 and std.c._errno().* != EEXIST) {
                var msg: [512]u8 = undefined;
                _ = snprintf(&msg, msg.len, "mkdir '%s' failed: %s", @as([*:0]const u8, @ptrCast(tmp)), strerror(std.c._errno().*));
                return makeIoError(@ptrCast(&msg), out);
            }
            tmp[i] = '/';
        }
    }
    if (std.c.mkdir(@ptrCast(tmp), 0o755) != 0 and std.c._errno().* != EEXIST) {
        var msg: [512]u8 = undefined;
        _ = snprintf(&msg, msg.len, "mkdir '%s' failed: %s", @as([*:0]const u8, @ptrCast(tmp)), strerror(std.c._errno().*));
        return makeIoError(@ptrCast(&msg), out);
    }
    out.value = abi.tkyUnit();
    return .ok;
}

pub export fn tky_fs_remove_all(path: TkyVal, out: *TkyOutcome) callconv(.c) TkyStatus {
    const p = string.tky_str_cstr(path);
    if (p[0] == 0 or std.mem.eql(u8, std.mem.span(p), "/")) {
        var msg: [256]u8 = undefined;
        _ = snprintf(&msg, msg.len, "refusing to remove empty or root path: '%s'", p);
        return makeIoError(@ptrCast(&msg), out);
    }
    var err_buf: [512]u8 = @splat(0);
    if (removeAllImpl(p, &err_buf) != 0) {
        return makeIoError(@ptrCast(&err_buf), out);
    }
    out.value = abi.tkyUnit();
    return .ok;
}

pub export fn tky_fs_readlink(path: TkyVal, out: *TkyOutcome) callconv(.c) TkyStatus {
    const p = string.tky_str_cstr(path);
    var cap: usize = 1024;
    while (true) {
        const buf_raw = std.c.malloc(cap) orelse return makeIoError("out of memory in readlink", out);
        const buf: [*]u8 = @ptrCast(buf_raw);
        const n = std.c.readlink(p, buf, cap);
        if (n < 0) {
            const err = std.c._errno().*;
            std.c.free(buf_raw);
            var msg: [512]u8 = undefined;
            _ = snprintf(&msg, msg.len, "readlink '%s' failed: %s", p, strerror(err));
            return makeIoError(@ptrCast(&msg), out);
        }
        const nu: usize = @intCast(n);
        if (nu < cap) {
            const s = string.tky_str_new(buf, nu);
            std.c.free(buf_raw);
            out.value = s;
            return .ok;
        }
        std.c.free(buf_raw);
        if (cap >= 65536) return makeIoError("readlink target exceeds maximum length", out);
        cap *= 2;
    }
}

pub export fn tky_fs_chmod(path: TkyVal, mode: i64, out: *TkyOutcome) callconv(.c) TkyStatus {
    const p = string.tky_str_cstr(path);
    if (mode < 0 or mode > 0o7777) {
        var msg: [256]u8 = undefined;
        _ = snprintf(&msg, msg.len, "invalid chmod mode: %lld", @as(c_longlong, mode));
        return makeIoError(@ptrCast(&msg), out);
    }
    if (std.c.chmod(p, @intCast(mode)) != 0) {
        var msg: [512]u8 = undefined;
        _ = snprintf(&msg, msg.len, "chmod '%s' failed: %s", p, strerror(std.c._errno().*));
        return makeIoError(@ptrCast(&msg), out);
    }
    out.value = abi.tkyUnit();
    return .ok;
}

pub export fn tky_fs_mkdtemp(prefix: TkyVal, out: *TkyOutcome) callconv(.c) TkyStatus {
    const p = string.tky_str_cstr(prefix);
    const ps = std.mem.span(p);
    const has_xs = std.mem.endsWith(u8, ps, "XXXXXX");
    const total = ps.len + (if (has_xs) @as(usize, 0) else 6);
    const tmpl_raw = std.c.malloc(total + 1) orelse return makeIoError("out of memory in mkdtemp", out);
    defer std.c.free(tmpl_raw);
    const tmpl: [*]u8 = @ptrCast(tmpl_raw);
    @memcpy(tmpl[0..ps.len], ps);
    if (!has_xs) @memcpy(tmpl[ps.len .. ps.len + 6], "XXXXXX");
    tmpl[total] = 0;
    const tmpl_z: [*:0]u8 = @ptrCast(tmpl);
    if (mkdtemp(tmpl_z) == null) {
        const err = std.c._errno().*;
        var msg: [512]u8 = undefined;
        _ = snprintf(&msg, msg.len, "mkdtemp '%s' failed: %s", p, strerror(err));
        return makeIoError(@ptrCast(&msg), out);
    }
    out.value = string.tky_str_from_cstr(tmpl_z);
    return .ok;
}

// ============================================================================
// Stdio / Panic / Coverage / Exit / Test (18 exported symbols)
// ============================================================================

pub export fn tky_io_println(s: TkyVal) callconv(.c) void {
    const out = cStdout();
    _ = std.c.printf("%s\n", string.tky_str_cstr(s));
    _ = fflush(out);
}

pub export fn tky_io_print(s: TkyVal) callconv(.c) void {
    const out = cStdout();
    const len = string.tky_str_len(s);
    if (len > 0) _ = std.c.fwrite(@ptrCast(string.tky_str_cstr(s)), 1, len, out);
    _ = fflush(out);
}

pub export fn tky_io_eprintln(s: TkyVal) callconv(.c) void {
    const err = cStderr();
    const len = string.tky_str_len(s);
    if (len > 0) _ = std.c.fwrite(@ptrCast(string.tky_str_cstr(s)), 1, len, err);
    _ = fputc('\n', err);
    _ = fflush(err);
}

pub export fn tky_todo_panic(msg: TkyVal) callconv(.c) void {
    const err = cStderr();
    const len = string.tky_str_len(msg);
    const s = if (len > 0) string.tky_str_cstr(msg) else "";
    if (len > 0) _ = std.c.fwrite(@ptrCast(s), 1, len, err);
    if (len == 0 or s[len - 1] != '\n') _ = fputc('\n', err);
    _ = fflush(err);
    std.c.exit(1);
}

pub export fn tky_contract_panic(msg: TkyVal) callconv(.c) void {
    tky_todo_panic(msg);
}

pub export fn tky_cov_init(num_probes: i64) callconv(.c) void {
    const prev = @atomicRmw(?[*]u64, &g_tky_cov_counts, .Xchg, null, .acq_rel);
    @atomicStore(i64, &g_tky_cov_len, 0, .release);
    std.c.free(prev);
    if (num_probes <= 0) return;
    const raw = std.c.calloc(@intCast(num_probes), @sizeOf(u64)) orelse return;
    @atomicStore(?[*]u64, &g_tky_cov_counts, @ptrCast(@alignCast(raw)), .release);
    @atomicStore(i64, &g_tky_cov_len, num_probes, .release);
}

pub export fn tky_cov_hit(probe_id: i64) callconv(.c) void {
    const len = @atomicLoad(i64, &g_tky_cov_len, .acquire);
    if (probe_id < 0 or probe_id >= len) return;
    const buf = @atomicLoad(?[*]u64, &g_tky_cov_counts, .acquire) orelse return;
    _ = @atomicRmw(u64, &buf[@intCast(probe_id)], .Add, 1, .monotonic);
}

pub export fn tky_cov_dump(path: TkyVal) callconv(.c) void {
    const len = @atomicLoad(i64, &g_tky_cov_len, .acquire);
    const buf = @atomicRmw(?[*]u64, &g_tky_cov_counts, .Xchg, null, .acq_rel);
    @atomicStore(i64, &g_tky_cov_len, 0, .release);
    const p = string.tky_str_cstr(path);
    if (p[0] != 0) {
        covMkdirs(p);
        if (std.c.fopen(p, "w")) |fp| {
            _ = fputs("{\"schema_version\":1,\"records\":[", fp);
            var first = true;
            if (buf) |counts| {
                if (len > 0) {
                    const n: usize = @intCast(len);
                    for (0..n) |i| {
                        const hits = @atomicLoad(u64, &counts[i], .monotonic);
                        if (hits > 0) {
                            if (!first) _ = fputc(',', fp);
                            first = false;
                            _ = fprintf(fp, "{\"probe_id\":%lld,\"file\":\"\",\"line\":0,\"hits\":%llu}", @as(c_longlong, @intCast(i)), @as(c_ulonglong, hits));
                        }
                    }
                }
            }
            _ = fputs("]}\n", fp);
            _ = std.c.fclose(fp);
        }
    }
    std.c.free(buf);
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
    const target: usize = @intCast(n);
    const buf_raw = std.c.malloc(target + 1) orelse return makeIoError("out of memory in readBytes", out);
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
    const b = buffer.bufAlloc(chunk);
    while (true) {
        buffer.bufReserve(b, chunk);
        const got = std.c.read(STDIN_FILENO, b.data.? + b.len, chunk);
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
    formatTmpPath(t, &tl_cache_path_buf, tl_cache_path_buf.len);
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
    var st: FsStat = undefined;
    if (statPath(s, &st) != 0) return -1;
    const in_fd = std.c.open(s, .{ .ACCMODE = .RDONLY });
    if (in_fd < 0) return -1;

    const dlen = std.mem.len(d);
    const tcap = dlen + 96;
    const tmp_raw = std.c.malloc(tcap) orelse {
        _ = std.c.close(in_fd);
        return -1;
    };
    defer std.c.free(tmp_raw);
    const tmp: [*:0]u8 = @ptrCast(tmp_raw);

    const flags: std.c.O = .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true };
    var out_fd: std.c.fd_t = -1;
    var attempt: u32 = 0;
    while (attempt < 16) : (attempt += 1) {
        formatTmpPath(d, tmp, tcap);
        out_fd = std.c.open(tmp, flags, @as(c_int, 0o644));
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
    if (ok) _ = std.c.fchmod(out_fd, @intCast(statModeU32(&st) & 0o777));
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
                if (std.c.fopen(memo_z, "rb")) |mf| {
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
    const fd = std.c.open(p, .{ .ACCMODE = .RDONLY });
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
            var kept: CacheFileList = .{};
            defer kept.deinit();
            const now: i64 = @intCast(time(null));
            pruneWalk(r, now, max_age_secs, tmp_min_age_secs, &kept, &removed_files, &removed_bytes);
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
                        if (std.c.unlink(item.path) == 0) {
                            total -= item.size;
                            removed_files += 1;
                            removed_bytes += item.size;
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
    const cap = std.mem.len(r) + 32;
    const stamp_raw = std.c.malloc(cap) orelse return 0;
    defer std.c.free(stamp_raw);
    const stamp: [*:0]u8 = @ptrCast(stamp_raw);
    _ = snprintf(stamp, cap, "%s/.last_prune", r);
    const now: i64 = @intCast(time(null));
    var st: FsStat = undefined;
    if (statPath(stamp, &st) == 0) {
        const age = now - statMtimeSec(&st);
        if (age >= 0 and age < min_interval_secs) return 0;
    }
    if (!mkdirPC(r)) return 0;
    var ts_buf: [32]u8 = undefined;
    const ts_len = snprintf(&ts_buf, ts_buf.len, "%lld\n", @as(c_longlong, now));
    if (ts_len > 0) {
        var errbuf: [512]u8 = undefined;
        _ = fsWriteBytesAtomic(stamp, &ts_buf, @intCast(ts_len), &errbuf);
    }
    _ = tky_rt_prune_cache(r, max_bytes, 0, tmp_min_age_secs);
    return 1;
}
