// WASI snapshot_preview1 imports for freestanding wasm32 Tsukuyomi runtime.

pub const ERRNO_SUCCESS: u16 = 0;
pub const ERRNO_BADF: u16 = 8;
pub const ERRNO_EXIST: u16 = 20;
pub const ERRNO_INTR: u16 = 27;
pub const ERRNO_INVAL: u16 = 28;
pub const ERRNO_NOENT: u16 = 44;
pub const ERRNO_NOSYS: u16 = 52;

pub const Ciovec = extern struct {
    buf: [*]const u8,
    buf_len: usize,
};

pub const Iovec = extern struct {
    buf: [*]u8,
    buf_len: usize,
};

pub const Filestat = extern struct {
    dev: u64 = 0,
    ino: u64 = 0,
    filetype: u8 = 0,
    nlink: u64 = 0,
    size: u64 = 0,
    atim: u64 = 0,
    mtim: u64 = 0,
    ctim: u64 = 0,
};

pub const Prestat = extern struct {
    tag: u8 = 0,
    _pad: [3]u8 = .{ 0, 0, 0 },
    name_len: u32 = 0,
};

pub const Dirent = extern struct {
    d_next: u64,
    d_ino: u64,
    d_namlen: u32,
    d_type: u8,
};

pub const FILETYPE_UNKNOWN: u8 = 0;
pub const FILETYPE_BLOCK_DEVICE: u8 = 1;
pub const FILETYPE_CHARACTER_DEVICE: u8 = 2;
pub const FILETYPE_DIRECTORY: u8 = 3;
pub const FILETYPE_REGULAR_FILE: u8 = 4;
pub const FILETYPE_SOCKET_DGRAM: u8 = 5;
pub const FILETYPE_SOCKET_STREAM: u8 = 6;
pub const FILETYPE_SYMBOLIC_LINK: u8 = 7;

pub const OFLAGS_CREAT: u16 = 1 << 0;
pub const OFLAGS_DIR: u16 = 1 << 1;
pub const OFLAGS_TRUNC: u16 = 1 << 3;

pub const FDFLAGS_APPEND: u16 = 1 << 0;
pub const FDFLAGS_NONBLOCK: u16 = 1 << 2;

pub const LOOKUPFLAGS_SYMLINK_FOLLOW: u32 = 1 << 0;

pub const RIGHTS_ALL: u64 = 0x1fff_ffff;
pub const RIGHT_FD_WRITE: u64 = 1 << 6;
pub const RIGHTS_FILE_READ: u64 = (1 << 1) | (1 << 2) | (1 << 5) | (1 << 21);
pub const RIGHT_PATH_FILESTAT_GET: u64 = 1 << 18;
pub const RIGHTS_DIR_READ: u64 = (1 << 14) | (1 << 21);

pub const CLOCK_REALTIME: u32 = 0;
pub const CLOCK_MONOTONIC: u32 = 1;

pub const WHENCE_SET: u8 = 0;
pub const WHENCE_CUR: u8 = 1;
pub const WHENCE_END: u8 = 2;

pub extern "wasi_snapshot_preview1" fn fd_write(fd: i32, iovs: [*]const Ciovec, iovs_len: usize, nwritten: *usize) callconv(.c) u16;
pub extern "wasi_snapshot_preview1" fn fd_read(fd: i32, iovs: [*]const Iovec, iovs_len: usize, nread: *usize) callconv(.c) u16;
pub extern "wasi_snapshot_preview1" fn fd_close(fd: i32) callconv(.c) u16;
pub extern "wasi_snapshot_preview1" fn fd_seek(fd: i32, offset: i64, whence: u8, newoffset: *u64) callconv(.c) u16;
pub extern "wasi_snapshot_preview1" fn fd_filestat_get(fd: i32, buf: *Filestat) callconv(.c) u16;
pub extern "wasi_snapshot_preview1" fn fd_readdir(fd: i32, buf: [*]u8, buf_len: usize, cookie: u64, bufused: *usize) callconv(.c) u16;
pub extern "wasi_snapshot_preview1" fn fd_prestat_get(fd: i32, buf: *Prestat) callconv(.c) u16;
pub extern "wasi_snapshot_preview1" fn fd_prestat_dir_name(fd: i32, path: [*]u8, path_len: usize) callconv(.c) u16;
pub extern "wasi_snapshot_preview1" fn path_open(
    fd: i32,
    dirflags: u32,
    path: [*]const u8,
    path_len: usize,
    oflags: u16,
    fs_rights_base: u64,
    fs_rights_inheriting: u64,
    fdflags: u16,
    opened_fd: *i32,
) callconv(.c) u16;
pub extern "wasi_snapshot_preview1" fn path_filestat_get(fd: i32, flags: u32, path: [*]const u8, path_len: usize, buf: *Filestat) callconv(.c) u16;
pub extern "wasi_snapshot_preview1" fn path_create_directory(fd: i32, path: [*]const u8, path_len: usize) callconv(.c) u16;
pub extern "wasi_snapshot_preview1" fn path_unlink_file(fd: i32, path: [*]const u8, path_len: usize) callconv(.c) u16;
pub extern "wasi_snapshot_preview1" fn path_remove_directory(fd: i32, path: [*]const u8, path_len: usize) callconv(.c) u16;
pub extern "wasi_snapshot_preview1" fn path_rename(old_fd: i32, old_path: [*]const u8, old_len: usize, new_fd: i32, new_path: [*]const u8, new_len: usize) callconv(.c) u16;
pub extern "wasi_snapshot_preview1" fn path_readlink(fd: i32, path: [*]const u8, path_len: usize, buf: [*]u8, buf_len: usize, bufused: *usize) callconv(.c) u16;
pub extern "wasi_snapshot_preview1" fn args_sizes_get(argc: *usize, argv_buf_size: *usize) callconv(.c) u16;
pub extern "wasi_snapshot_preview1" fn args_get(argv: [*][*]u8, argv_buf: [*]u8) callconv(.c) u16;
pub extern "wasi_snapshot_preview1" fn environ_sizes_get(environ_count: *usize, environ_buf_size: *usize) callconv(.c) u16;
pub extern "wasi_snapshot_preview1" fn environ_get(environ: [*][*]u8, environ_buf: [*]u8) callconv(.c) u16;
pub extern "wasi_snapshot_preview1" fn clock_time_get(id: u32, precision: u64, time: *u64) callconv(.c) u16;
pub extern "wasi_snapshot_preview1" fn random_get(buf: [*]u8, buf_len: usize) callconv(.c) u16;
pub extern "wasi_snapshot_preview1" fn proc_exit(rval: u32) callconv(.c) noreturn;

pub fn writeAll(fd: i32, bytes: []const u8) isize {
    var off: usize = 0;
    while (off < bytes.len) {
        const remaining = bytes.len - off;
        const ciov = Ciovec{ .buf = bytes.ptr + off, .buf_len = remaining };
        var written: usize = 0;
        const err = fd_write(fd, @ptrCast(&ciov), 1, &written);
        if (err == ERRNO_INTR) continue;
        if (err != ERRNO_SUCCESS) return -1;
        if (written == 0 or written > remaining) return -1;
        off += written;
    }
    return @intCast(off);
}

pub fn readSome(fd: i32, buf: []u8) isize {
    if (buf.len == 0) return 0;
    while (true) {
        const iov = Iovec{ .buf = buf.ptr, .buf_len = buf.len };
        var nread: usize = 0;
        const err = fd_read(fd, @ptrCast(&iov), 1, &nread);
        if (err == ERRNO_INTR) continue;
        if (err != ERRNO_SUCCESS) return -1;
        if (nread > buf.len) return -1;
        return @intCast(nread);
    }
}

pub fn nowNs(clock_id: u32) u64 {
    var t: u64 = 0;
    _ = clock_time_get(clock_id, 0, &t);
    return t;
}
