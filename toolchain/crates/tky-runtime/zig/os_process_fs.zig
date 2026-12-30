const std = @import("std");
const abi = @import("abi.zig");
const rc = @import("rc.zig");
const buffer = @import("buffer.zig");
const collections = @import("collections.zig");
const string = @import("string.zig");
const fiber = @import("fiber.zig");
const TkyStatus = shared_state.TkyStatus;
const TkyVal = shared_state.TkyVal;
const TkyString = shared_state.TkyString;
const TkyBuf = shared_state.TkyBuf;
const TkyOutcome = shared_state.TkyOutcome;
const is_darwin = shared_state.is_darwin;
const is_linux = shared_state.is_linux;
const STDIN_FILENO = shared_state.STDIN_FILENO;
const STDOUT_FILENO = shared_state.STDOUT_FILENO;
const STDERR_FILENO = shared_state.STDERR_FILENO;
const EEXIST = shared_state.EEXIST;
const EINTR = shared_state.EINTR;
const snprintf = shared_state.snprintf;
const strerror = shared_state.strerror;
const ferror = shared_state.ferror;
const fileno = shared_state.fileno;
const mkdtemp = shared_state.mkdtemp;
const dirfd = shared_state.dirfd;
const geteuid = shared_state.geteuid;
const SpawnFileActions = shared_state.SpawnFileActions;
const posix_spawn_file_actions_init = shared_state.posix_spawn_file_actions_init;
const posix_spawn_file_actions_destroy = shared_state.posix_spawn_file_actions_destroy;
const posix_spawn_file_actions_addclose = shared_state.posix_spawn_file_actions_addclose;
const posix_spawn_file_actions_adddup2 = shared_state.posix_spawn_file_actions_adddup2;
const posix_spawnp = shared_state.posix_spawnp;
const FsStat = shared_state.FsStat;
const statPath = shared_state.statPath;
const lstatPath = shared_state.lstatPath;
const fstatFd = shared_state.fstatFd;
const fstatatNoFollow = shared_state.fstatatNoFollow;
const statDevI64 = shared_state.statDevI64;
const statInoI64 = shared_state.statInoI64;
const statNlinkI64 = shared_state.statNlinkI64;
const statModeU32 = shared_state.statModeU32;
const statMtimeMs = shared_state.statMtimeMs;
const shared_state = @import("os.zig");
const MAX_PROC_CAPTURE_BYTES = shared_state.MAX_PROC_CAPTURE_BYTES;
const MAX_FS_READ_BYTES = shared_state.MAX_FS_READ_BYTES;
const MAX_FS_READ_HINT = shared_state.MAX_FS_READ_HINT;
const empty_env = shared_state.empty_env;
const makeIoError = shared_state.makeIoError;
const getEnviron = shared_state.getEnviron;
const openFileCloexec = shared_state.openFileCloexec;
const openDirCloexec = shared_state.openDirCloexec;
const openDirFdNoFollow = shared_state.openDirFdNoFollow;
const openDirAtNoFollow = shared_state.openDirAtNoFollow;
const fsWriteBytesAtomic = shared_state.fsWriteBytesAtomic;
const statToArray = shared_state.statToArray;
const fillOsCsprng = shared_state.fillOsCsprng;
const capturePipe = shared_state.capturePipe;
const moveFdAboveStdio = shared_state.moveFdAboveStdio;
const appendBytesRawCapped = shared_state.appendBytesRawCapped;
const addLinuxCloseNonStdio = shared_state.addLinuxCloseNonStdio;
const waitExitCode = shared_state.waitExitCode;
const removeAllImpl = shared_state.removeAllImpl;
const cmpCstrC = shared_state.cmpCstrC;
const tky_proc_set_exit_code = shared_state.tky_proc_set_exit_code;

// ============================================================================
// Args / Env / Sys / Proc (10 exported symbols)
// ============================================================================

pub export fn tky_set_args(argc: c_int, argv: ?[*]?[*:0]u8) callconv(.c) void {
    shared_state.g_argc = argc;
    shared_state.g_argv = argv;
}

pub export fn tky_env_args_array() callconv(.c) TkyVal {
    const argv = shared_state.g_argv orelse return collections.tky_array_empty();
    if (shared_state.g_argc <= 1) return collections.tky_array_empty();
    const n: usize = @intCast(shared_state.g_argc - 1);
    const arr_obj = collections.arrAlloc(abi.TKY_OBJ_ARRAY, n);
    arr_obj.len = n;
    if (arr_obj.data) |dst| {
        for (0..n) |i| dst[i] = string.tky_str_from_cstr(argv[i + 1]);
    }
    return abi.tkyObj(&arr_obj.hdr);
}

pub export fn tky_env_get_or(key: TkyVal, def_val: TkyVal) callconv(.c) TkyVal {
    const k = string.strAsCstrNoNul(key) orelse return rc.retain(def_val);
    if (std.c.getenv(k)) |val| {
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
    if (comptime is_linux) {
        const fd = std.c.open("/proc/self/status", .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
        if (fd >= 0) {
            defer _ = std.c.close(fd);
            var buf: [4096]u8 = undefined;
            const n = std.c.read(fd, &buf, buf.len);
            if (n > 0) {
                const text = buf[0..@intCast(n)];
                var lines = std.mem.splitScalar(u8, text, '\n');
                while (lines.next()) |line| {
                    if (std.mem.startsWith(u8, line, "Umask:")) {
                        const val = std.mem.trim(u8, line["Umask:".len..], " \t\r");
                        if (std.fmt.parseInt(i64, val, 8)) |parsed| {
                            if (parsed >= 0 and parsed <= 0o777) return parsed;
                        } else |_| {}
                        break;
                    }
                }
            }
        }
    }
    _ = std.c.pthread_mutex_lock(&shared_state.g_tky_umask_mu);
    const m = std.c.umask(0o077);
    _ = std.c.umask(m);
    _ = std.c.pthread_mutex_unlock(&shared_state.g_tky_umask_mu);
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
    const prog_s = string.strAsCstrNoNul(prog) orelse return makeIoError("program path contains embedded NUL byte", out);
    var argc_extra = collections.tky_array_len(args_list);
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
        const val = collections.tky_array_get(args_list, @intCast(i));
        retained.?[i] = val;
        argv[i + 1] = string.strAsCstrNoNul(val) orelse {
            for (0..i + 1) |j| rc.release(retained.?[j]);
            std.c.free(retained);
            std.c.free(@ptrCast(argv));
            return makeIoError("process argument contains embedded NUL byte", out);
        };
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
        var actions: SpawnFileActions = .{};
        const act_init_rc = posix_spawn_file_actions_init(&actions);
        defer if (act_init_rc == 0) {
            _ = posix_spawn_file_actions_destroy(&actions);
        };
        if (act_init_rc == 0) {
            addLinuxCloseNonStdio(&actions, -1, -1, -1, -1);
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
    const prog_s = string.strAsCstrNoNul(prog) orelse return makeIoError("program path contains embedded NUL byte", out);
    var argc_extra = collections.tky_array_len(args_list);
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
        const val = collections.tky_array_get(args_list, @intCast(i));
        retained.?[i] = val;
        argv[i + 1] = string.strAsCstrNoNul(val) orelse {
            for (0..i + 1) |j| rc.release(retained.?[j]);
            std.c.free(retained);
            std.c.free(@ptrCast(argv));
            _ = std.c.close(stdout_pipe[0]);
            _ = std.c.close(stdout_pipe[1]);
            _ = std.c.close(stderr_pipe[0]);
            _ = std.c.close(stderr_pipe[1]);
            return makeIoError("process argument contains embedded NUL byte", out);
        };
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
        } else {
            addLinuxCloseNonStdio(&actions, stdout_pipe[0], stderr_pipe[0], stdout_pipe[1], stderr_pipe[1]);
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
    var cap_exceeded = false;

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
                    const rc_app = if (i == 0)
                        appendBytesRawCapped(&out_buf, &out_len, &out_cap, &chunk, nu, MAX_PROC_CAPTURE_BYTES)
                    else
                        appendBytesRawCapped(&err_buf, &err_len, &err_cap, &chunk, nu, MAX_PROC_CAPTURE_BYTES);
                    if (rc_app != 0) {
                        if (rc_app == -2) cap_exceeded = true else oom = true;
                        _ = std.c.close(pfds[i].fd);
                        pfds[i].fd = -1;
                        open_fds -= 1;
                    }
                } else if (n == 0 or (n < 0 and std.c._errno().* != EINTR)) {
                    _ = std.c.close(pfds[i].fd);
                    pfds[i].fd = -1;
                    open_fds -= 1;
                }
            }
        }
        if (cap_exceeded or oom) break;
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
    if (cap_exceeded) {
        std.c.free(out_buf);
        std.c.free(err_buf);
        return makeIoError("process output exceeds maximum capture limit", out);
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
    const p = string.strAsCstrNoNul(path) orelse return makeIoError("path contains embedded NUL byte", out);
    const f = openFileCloexec(p, .{ .ACCMODE = .RDONLY }, 0, "rb") orelse {
        var buf: [512]u8 = undefined;
        _ = snprintf(&buf, buf.len, "failed to open file '%s': %s", p, strerror(std.c._errno().*));
        return makeIoError(@ptrCast(&buf), out);
    };
    defer _ = std.c.fclose(f);
    var st: FsStat = undefined;
    const fstat_ok = fstatFd(fileno(f), &st) == 0;
    if (fstat_ok and std.c.S.ISDIR(statModeU32(&st))) {
        var msg: [512]u8 = undefined;
        _ = snprintf(&msg, msg.len, "failed to read file '%s': is a directory", p);
        return makeIoError(@ptrCast(&msg), out);
    }
    var out_buf: ?[*]u8 = null;
    var out_len: usize = 0;
    var out_cap: usize = 0;
    defer std.c.free(out_buf);
    var chunk: [65536]u8 = undefined;
    while (true) {
        const got = std.c.fread(&chunk, 1, chunk.len, f);
        if (got > 0) {
            const app_rc = appendBytesRawCapped(&out_buf, &out_len, &out_cap, &chunk, got, MAX_FS_READ_BYTES);
            if (app_rc == -2) return makeIoError("file exceeds maximum read limit", out);
            if (app_rc != 0) return makeIoError("out of memory reading file", out);
        }
        if (got < chunk.len) {
            if (ferror(f) != 0) {
                const err = std.c._errno().*;
                var msg: [512]u8 = undefined;
                _ = snprintf(&msg, msg.len, "failed to read file '%s': %s", p, strerror(err));
                return makeIoError(@ptrCast(&msg), out);
            }
            break;
        }
    }
    out.value = string.tky_str_new(out_buf orelse "", out_len);
    return .ok;
}

pub export fn tky_fs_write_file(path: TkyVal, content: TkyVal, out: *TkyOutcome) callconv(.c) TkyStatus {
    const p = string.strAsCstrNoNul(path) orelse return makeIoError("path contains embedded NUL byte", out);
    const slice: []const u8 = if (abi.tkyValAsString(content)) |s| s.slice() else "";
    var errbuf: [512]u8 = undefined;
    if (!fsWriteBytesAtomic(p, if (slice.len > 0) slice.ptr else null, slice.len, &errbuf)) {
        return makeIoError(@ptrCast(&errbuf), out);
    }
    out.value = abi.tkyUnit();
    return .ok;
}

pub export fn tky_fs_write_buffer(path: TkyVal, buf: TkyVal, out: *TkyOutcome) callconv(.c) TkyStatus {
    const p = string.strAsCstrNoNul(path) orelse return makeIoError("path contains embedded NUL byte", out);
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
    const p = string.strAsCstrNoNul(path) orelse {
        var st: FsStat = undefined;
        return statToArray(&st, -1);
    };
    var st: FsStat = undefined;
    const rc_val = lstatPath(p, &st);
    return statToArray(&st, rc_val);
}

pub export fn tky_fs_stat(path: TkyVal) callconv(.c) TkyVal {
    const p = string.strAsCstrNoNul(path) orelse {
        var st: FsStat = undefined;
        return statToArray(&st, -1);
    };
    var st: FsStat = undefined;
    const rc_val = statPath(p, &st);
    return statToArray(&st, rc_val);
}

fn listDirTypesImpl(path: TkyVal, nofollow: bool, out: *TkyOutcome) TkyStatus {
    const p = string.strAsCstrNoNul(path) orelse return makeIoError("path contains embedded NUL byte", out);
    const d = openDirCloexec(p, nofollow) orelse {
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

pub export fn tky_fs_list_dir_types(path: TkyVal, out: *TkyOutcome) callconv(.c) TkyStatus {
    return listDirTypesImpl(path, false, out);
}

pub export fn tky_fs_list_dir_types_nofollow(path: TkyVal, out: *TkyOutcome) callconv(.c) TkyStatus {
    return listDirTypesImpl(path, true, out);
}

fn listDirLstatImpl(path: TkyVal, nofollow: bool, out: *TkyOutcome) TkyStatus {
    const p = string.strAsCstrNoNul(path) orelse return makeIoError("path contains embedded NUL byte", out);
    const d = openDirCloexec(p, nofollow) orelse {
        var msg: [512]u8 = undefined;
        _ = snprintf(&msg, msg.len, "failed to open dir '%s': %s", p, strerror(std.c._errno().*));
        return makeIoError(@ptrCast(&msg), out);
    };
    const dfd = dirfd(d);
    if (dfd < 0) {
        _ = std.c.closedir(d);
        return makeIoError("dirfd failed in listDirLstat", out);
    }
    const b = buffer.tryBufAlloc(4096) orelse {
        _ = std.c.closedir(d);
        return makeIoError("out of memory in listDirLstat", out);
    };
    buffer.bufPutU32Le(b, 0);
    var count: u32 = 0;
    while (std.c.readdir(d)) |ent| {
        const name = std.mem.sliceTo(&ent.name, 0);
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
        if (name.len > 65535) continue;
        if (count == std.math.maxInt(u32)) break;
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
        if (!buffer.tryBufReserve(b, 2 + name.len + 1 + 7 * 8)) {
            _ = std.c.closedir(d);
            rc.releaseObj(&b.hdr);
            return makeIoError("out of memory in listDirLstat", out);
        }
        buffer.bufPutU16Le(b, @intCast(name.len));
        if (name.len > 0) {
            @memcpy(b.data.?[b.len .. b.len + name.len], name);
            b.len += name.len;
        }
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

fn openDirNoFollowUnder(root: [*:0]const u8, rel: []const u8) ?std.c.fd_t {
    var cur_fd = openDirFdNoFollow(root);
    if (cur_fd < 0) return null;
    if (rel.len == 0 or std.mem.eql(u8, rel, ".")) return cur_fd;
    if (rel[0] == '/' or std.mem.indexOfScalar(u8, rel, 0) != null) {
        _ = std.c.close(cur_fd);
        return null;
    }
    var pos: usize = 0;
    while (pos < rel.len) {
        const rest = rel[pos..];
        const slash = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
        const seg = rest[0..slash];
        if (seg.len == 0 or std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, "..")) {
            _ = std.c.close(cur_fd);
            return null;
        }
        var seg_buf: [512]u8 = undefined;
        if (seg.len >= seg_buf.len) {
            _ = std.c.close(cur_fd);
            return null;
        }
        @memcpy(seg_buf[0..seg.len], seg);
        seg_buf[seg.len] = 0;
        const next_fd = openDirAtNoFollow(cur_fd, @ptrCast(&seg_buf));
        _ = std.c.close(cur_fd);
        if (next_fd < 0) return null;
        cur_fd = next_fd;
        if (slash == rest.len) break;
        pos += slash + 1;
        if (pos == rel.len) break;
    }
    return cur_fd;
}

pub export fn tky_fs_list_dir_types_nofollow_under(root: ?[*:0]const u8, rel: ?[*:0]const u8) callconv(.c) TkyVal {
    const r = root orelse return makeTupleIntVal(1, makeStrErrArr("null root path"));
    const rel_slice: []const u8 = if (rel) |p| std.mem.span(p) else "";
    if (r[0] == 0) return makeTupleIntVal(1, makeStrErrArr("empty root path"));
    const fd = openDirNoFollowUnder(r, rel_slice);
    if (fd == null) {
        var msg: [512]u8 = undefined;
        const n = snprintf(&msg, msg.len, "failed to open dir '%s' nofollow: %s", r, strerror(std.c._errno().*));
        const sl = if (n > 0) msg[0..@min(@as(usize, @intCast(n)), msg.len - 1)] else "failed to open dir nofollow";
        return makeTupleIntVal(1, makeStrErrArr(sl));
    }
    const d = std.c.fdopendir(fd.?) orelse {
        const saved = std.c._errno().*;
        _ = std.c.close(fd.?);
        var msg: [512]u8 = undefined;
        const n = snprintf(&msg, msg.len, "fdopendir failed for '%s': %s", r, strerror(saved));
        const sl = if (n > 0) msg[0..@min(@as(usize, @intCast(n)), msg.len - 1)] else "fdopendir failed";
        return makeTupleIntVal(1, makeStrErrArr(sl));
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
                return makeTupleIntVal(1, makeStrErrArr("out of memory in listDirTypesNoFollowUnder"));
            }
            const ncap: usize = if (v.cap == 0) 16 else v.cap * 2;
            const ndata_raw = std.c.realloc(v.data, ncap * @sizeOf(TkyVal)) orelse {
                rc.releaseObj(&s.hdr);
                rc.releaseObj(&v.hdr);
                _ = std.c.closedir(d);
                return makeTupleIntVal(1, makeStrErrArr("out of memory in listDirTypesNoFollowUnder"));
            };
            v.data = @ptrCast(@alignCast(ndata_raw));
            v.cap = ncap;
        }
        v.data.?[v.len] = abi.tkyObj(&s.hdr);
        v.len += 1;
    }
    _ = std.c.closedir(d);
    return makeTupleIntVal(0, abi.tkyObj(&v.hdr));
}

pub export fn tky_fs_list_dir_lstat_nofollow_res(path: ?[*:0]const u8) callconv(.c) TkyVal {
    const p = path orelse return makeTupleIntVal(1, string.tky_str_from_cstr("null dir path"));
    const d = openDirCloexec(p, true) orelse {
        var msg: [512]u8 = undefined;
        _ = snprintf(&msg, msg.len, "failed to open dir '%s': %s", p, strerror(std.c._errno().*));
        return makeTupleIntVal(1, string.tky_str_from_cstr(@ptrCast(&msg)));
    };
    const dfd = dirfd(d);
    if (dfd < 0) {
        _ = std.c.closedir(d);
        return makeTupleIntVal(1, string.tky_str_from_cstr("dirfd failed in listDirLstatNoFollow"));
    }
    const b = buffer.tryBufAlloc(4096) orelse {
        _ = std.c.closedir(d);
        return makeTupleIntVal(1, string.tky_str_from_cstr("out of memory in listDirLstatNoFollow"));
    };
    defer rc.releaseObj(&b.hdr);
    buffer.bufPutU32Le(b, 0);
    var count: u32 = 0;
    while (std.c.readdir(d)) |ent| {
        const name = std.mem.sliceTo(&ent.name, 0);
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
        if (name.len > 65535) continue;
        if (count == std.math.maxInt(u32)) break;
        var st: FsStat = undefined;
        if (fstatatNoFollow(dfd, @ptrCast(&ent.name), &st) != 0) continue;
        const mode = statModeU32(&st);
        const kind: u8 = if (std.c.S.ISREG(mode)) 1 else if (std.c.S.ISDIR(mode)) 2 else if (std.c.S.ISLNK(mode)) 3 else 4;
        const disk_bytes: i64 = st.blocks *% 512;
        if (!buffer.tryBufReserve(b, 2 + name.len + 1 + 7 * 8)) {
            _ = std.c.closedir(d);
            return makeTupleIntVal(1, string.tky_str_from_cstr("out of memory in listDirLstatNoFollow"));
        }
        buffer.bufPutU16Le(b, @intCast(name.len));
        if (name.len > 0) {
            @memcpy(b.data.?[b.len .. b.len + name.len], name);
            b.len += name.len;
        }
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
    const out_str = string.tky_str_new(@ptrCast(data), b.len);
    return makeTupleIntVal(0, out_str);
}

pub export fn tky_fs_read_regular_limited_nofollow(root: ?[*:0]const u8, rel: ?[*:0]const u8, max_bytes: i64, require_owner: i64) callconv(.c) TkyVal {
    const r = root orelse return makeTupleIntVal(1, string.tky_str_from_cstr("null root path"));
    if (r[0] == 0) return makeTupleIntVal(1, string.tky_str_from_cstr("empty root path"));
    if (max_bytes < 0 or max_bytes > 16 * 1024 * 1024) {
        return makeTupleIntVal(3, string.tky_str_from_cstr("invalid max_bytes limit"));
    }
    const rel_slice: []const u8 = if (rel) |p| std.mem.span(p) else "";
    const open_flags: std.c.O = .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .NONBLOCK = true, .CLOEXEC = true };
    const fd: std.c.fd_t = blk: {
        if (rel_slice.len == 0) {
            break :blk std.c.open(r, open_flags);
        }
        if (rel_slice[0] == '/' or std.mem.indexOfScalar(u8, rel_slice, 0) != null) {
            return makeTupleIntVal(1, string.tky_str_from_cstr("invalid relative path"));
        }
        const last_slash = std.mem.lastIndexOfScalar(u8, rel_slice, '/');
        const parent_rel = if (last_slash) |ls| rel_slice[0..ls] else "";
        const base_name = if (last_slash) |ls| rel_slice[ls + 1 ..] else rel_slice;
        if (base_name.len == 0 or std.mem.eql(u8, base_name, ".") or std.mem.eql(u8, base_name, "..") or base_name.len >= 512) {
            return makeTupleIntVal(1, string.tky_str_from_cstr("invalid target filename"));
        }
        const parent_fd = openDirNoFollowUnder(r, parent_rel) orelse {
            return makeTupleIntVal(1, string.tky_str_from_cstr("failed to open parent dir nofollow"));
        };
        defer _ = std.c.close(parent_fd);
        var base_buf: [512]u8 = undefined;
        @memcpy(base_buf[0..base_name.len], base_name);
        base_buf[base_name.len] = 0;
        break :blk std.c.openat(parent_fd, @ptrCast(&base_buf), open_flags);
    };
    if (fd < 0) {
        return makeTupleIntVal(1, string.tky_str_from_cstr("failed to open file nofollow"));
    }
    defer _ = std.c.close(fd);
    var st: FsStat = undefined;
    if (fstatFd(fd, &st) != 0 or !std.c.S.ISREG(statModeU32(&st))) {
        return makeTupleIntVal(1, string.tky_str_from_cstr("not a regular file"));
    }
    if (require_owner != 0 and st.uid != geteuid()) {
        return makeTupleIntVal(1, string.tky_str_from_cstr("untrusted file owner"));
    }
    if (st.size > max_bytes) {
        return makeTupleIntVal(2, string.tky_str_from_cstr("file exceeds size limit"));
    }
    const max_u: usize = @intCast(max_bytes);
    const cap_plus_one: usize = max_u + 1;
    const raw_mem = std.c.malloc(if (cap_plus_one == 0) 1 else cap_plus_one) orelse {
        return makeTupleIntVal(3, string.tky_str_from_cstr("out of memory"));
    };
    defer std.c.free(raw_mem);
    const buf: [*]u8 = @ptrCast(raw_mem);
    var total: usize = 0;
    while (total < cap_plus_one) {
        const n = std.c.read(fd, buf + total, cap_plus_one - total);
        if (n < 0) {
            if (std.c._errno().* == EINTR) continue;
            return makeTupleIntVal(3, string.tky_str_from_cstr("read error"));
        }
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

pub export fn tky_fs_read_bytes(path: TkyVal, out: *TkyOutcome) callconv(.c) TkyStatus {
    const p = string.strAsCstrNoNul(path) orelse return makeIoError("path contains embedded NUL byte", out);
    const f = openFileCloexec(p, .{ .ACCMODE = .RDONLY }, 0, "rb") orelse {
        var msg: [512]u8 = undefined;
        _ = snprintf(&msg, msg.len, "failed to open file '%s': %s", p, strerror(std.c._errno().*));
        return makeIoError(@ptrCast(&msg), out);
    };
    defer _ = std.c.fclose(f);
    var st: FsStat = undefined;
    const fstat_ok = fstatFd(fileno(f), &st) == 0;
    if (fstat_ok and std.c.S.ISDIR(statModeU32(&st))) {
        var msg: [512]u8 = undefined;
        _ = snprintf(&msg, msg.len, "failed to read bytes '%s': is a directory", p);
        return makeIoError(@ptrCast(&msg), out);
    }
    const hint: usize = if (fstat_ok and std.c.S.ISREG(statModeU32(&st)) and st.size > 0)
        @min(@as(usize, @intCast(st.size)), MAX_FS_READ_HINT)
    else
        0;
    const b = buffer.tryBufAlloc(hint) orelse return makeIoError("out of memory reading file bytes", out);
    const chunk: usize = 65536;
    while (true) {
        if (b.len >= MAX_FS_READ_BYTES) {
            rc.releaseObj(&b.hdr);
            return makeIoError("file exceeds maximum read limit", out);
        }
        const want = @min(chunk, MAX_FS_READ_BYTES - b.len);
        if (!buffer.tryBufReserve(b, want)) {
            rc.releaseObj(&b.hdr);
            return makeIoError("out of memory reading file bytes", out);
        }
        const got = std.c.fread(b.data.? + b.len, 1, want, f);
        b.len += got;
        if (got < want) {
            if (ferror(f) != 0) {
                const err = std.c._errno().*;
                rc.releaseObj(&b.hdr);
                var msg: [512]u8 = undefined;
                _ = snprintf(&msg, msg.len, "failed to read file '%s': %s", p, strerror(err));
                return makeIoError(@ptrCast(&msg), out);
            }
            break;
        }
    }
    out.value = abi.tkyObj(&b.hdr);
    return .ok;
}

pub export fn tky_fs_write_bytes(path: TkyVal, buf: TkyVal) callconv(.c) bool {
    const p = string.strAsCstrNoNul(path) orelse return false;
    const f = openFileCloexec(p, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o666, "wb") orelse return false;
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
    const p = string.strAsCstrNoNul(path) orelse return false;
    const fd = std.c.open(
        p,
        .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true, .CLOEXEC = true },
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
    const p = string.strAsCstrNoNul(path) orelse return makeIoError("path contains embedded NUL byte", out);
    const d = openDirCloexec(p, false) orelse {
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

pub export fn tky_fs_is_dir(path: TkyVal) callconv(.c) bool {
    const p = string.strAsCstrNoNul(path) orelse return false;
    var st: FsStat = undefined;
    if (statPath(p, &st) != 0) return false;
    return std.c.S.ISDIR(statModeU32(&st));
}

pub export fn tky_fs_exists(path: TkyVal) callconv(.c) bool {
    const p = string.strAsCstrNoNul(path) orelse return false;
    var st: FsStat = undefined;
    return statPath(p, &st) == 0;
}

pub export fn tky_fs_mkdir_all(path: TkyVal, out: *TkyOutcome) callconv(.c) TkyStatus {
    const p = string.strAsCstrNoNul(path) orelse return makeIoError("path contains embedded NUL byte", out);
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
    const p = string.strAsCstrNoNul(path) orelse return makeIoError("path contains embedded NUL byte", out);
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
    const p = string.strAsCstrNoNul(path) orelse return makeIoError("path contains embedded NUL byte", out);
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
    const p = string.strAsCstrNoNul(path) orelse return makeIoError("path contains embedded NUL byte", out);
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
    const p = string.strAsCstrNoNul(prefix) orelse return makeIoError("mkdtemp prefix contains embedded NUL byte", out);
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
// Additive Atomic Filesystem Primitives (GAP-08)
// Canonical error codes:
//   0 = Ok
//   1 = NotFound (ENOENT)
//   2 = AlreadyExists (EEXIST / symlink on O_EXCL|O_NOFOLLOW)
//   3 = PermissionDenied (EACCES / EPERM)
//   4 = IsDir (EISDIR)
//   5 = NotDir (ENOTDIR)
//   6 = CrossDevice (EXDEV)
//   7 = InvalidInput (EINVAL / ENAMETOOLONG / ELOOP / bad args)
//   9 = Other
// ============================================================================

extern "c" fn link(oldpath: [*:0]const u8, newpath: [*:0]const u8) callconv(.c) c_int;
extern "c" fn realpath(path: [*:0]const u8, resolved_path: ?[*]u8) callconv(.c) ?[*:0]u8;

fn fsErrnoCode(err: c_int) i64 {
    if (err == @backingInt(std.c.E.NOENT)) return 1;
    if (err == @backingInt(std.c.E.EXIST)) return 2;
    if (err == @backingInt(std.c.E.ACCES) or err == @backingInt(std.c.E.PERM)) return 3;
    if (err == @backingInt(std.c.E.ISDIR)) return 4;
    if (err == @backingInt(std.c.E.NOTDIR)) return 5;
    if (err == @backingInt(std.c.E.XDEV)) return 6;
    if (err == @backingInt(std.c.E.INVAL) or err == @backingInt(std.c.E.NAMETOOLONG) or err == @backingInt(std.c.E.LOOP)) return 7;
    return 9;
}

fn makeTupleIntStr(code: i64, msg: []const u8) TkyVal {
    const s = string.tky_str_new(if (msg.len > 0) msg.ptr else "", msg.len);
    return makeTupleIntVal(code, s);
}

fn fmtSlice(buf: *[512]u8, raw_len: c_int, fallback: []const u8) []const u8 {
    if (raw_len <= 0) return fallback;
    const n: usize = @min(@as(usize, @intCast(raw_len)), buf.len - 1);
    return buf[0..n];
}

fn writeAllFdLoop(fd: std.c.fd_t, data: [*]const u8, len: usize) bool {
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

pub export fn tky_fs_stat_ex(path: ?[*:0]const u8, follow: bool) callconv(.c) TkyVal {
    const p = path orelse return makeTupleIntVal(7, collections.tky_array_empty());
    if (p[0] == 0) return makeTupleIntVal(7, collections.tky_array_empty());
    var st: FsStat = undefined;
    const rc_val = if (follow) statPath(p, &st) else lstatPath(p, &st);
    if (rc_val != 0) {
        return makeTupleIntVal(fsErrnoCode(std.c._errno().*), collections.tky_array_empty());
    }
    return makeTupleIntVal(0, statToArray(&st, 0));
}

pub export fn tky_fs_link(src: ?[*:0]const u8, dst: ?[*:0]const u8) callconv(.c) TkyVal {
    const s = src orelse return makeTupleIntStr(7, "link path must not be empty");
    const d = dst orelse return makeTupleIntStr(7, "link path must not be empty");
    if (s[0] == 0 or d[0] == 0) return makeTupleIntStr(7, "link path must not be empty");
    if (link(s, d) == 0) return makeTupleIntStr(0, "");
    const err = std.c._errno().*;
    var msg: [512]u8 = undefined;
    const n = snprintf(&msg, msg.len, "link '%s' -> '%s' failed: %s", s, d, strerror(err));
    return makeTupleIntStr(fsErrnoCode(err), fmtSlice(&msg, n, "link failed"));
}

pub export fn tky_fs_realpath(path: ?[*:0]const u8) callconv(.c) TkyVal {
    const p = path orelse return makeTupleIntStr(7, "realpath path must not be empty");
    if (p[0] == 0) return makeTupleIntStr(7, "realpath path must not be empty");
    const resolved = realpath(p, null) orelse {
        const err = std.c._errno().*;
        var msg: [512]u8 = undefined;
        const n = snprintf(&msg, msg.len, "realpath '%s' failed: %s", p, strerror(err));
        return makeTupleIntStr(fsErrnoCode(err), fmtSlice(&msg, n, "realpath failed"));
    };
    defer std.c.free(@ptrCast(resolved));
    return makeTupleIntStr(0, std.mem.span(resolved));
}

pub export fn tky_fs_write_file_exclusive(path: ?[*:0]const u8, data: ?[*]const u8, len: usize, mode: i64) callconv(.c) TkyVal {
    const p = path orelse return makeTupleIntStr(7, "writeFileExclusive path must not be empty");
    if (p[0] == 0) return makeTupleIntStr(7, "writeFileExclusive path must not be empty");
    if (mode < 0 or mode > 0o777) return makeTupleIntStr(7, "invalid file mode");

    const open_mode: c_int = @intCast(mode & 0o600);
    const fd = std.c.open(
        p,
        .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true, .CLOEXEC = true },
        open_mode,
    );
    if (fd < 0) {
        const err = std.c._errno().*;
        var code = fsErrnoCode(err);
        if (err == @backingInt(std.c.E.LOOP)) {
            var st: FsStat = undefined;
            if (lstatPath(p, &st) == 0 and std.c.S.ISLNK(statModeU32(&st))) {
                code = 2;
            }
        }
        var msg: [512]u8 = undefined;
        const n = snprintf(&msg, msg.len, "writeFileExclusive '%s' failed: %s", p, strerror(err));
        return makeTupleIntStr(code, fmtSlice(&msg, n, "writeFileExclusive failed"));
    }

    if (len > 0) {
        if (data) |ptr| {
            if (!writeAllFdLoop(fd, ptr, len)) {
                const err = std.c._errno().*;
                _ = std.c.close(fd);
                _ = std.c.unlink(p);
                var msg: [512]u8 = undefined;
                const n = snprintf(&msg, msg.len, "write failed for '%s': %s", p, strerror(err));
                return makeTupleIntStr(fsErrnoCode(err), fmtSlice(&msg, n, "write failed"));
            }
        }
    }

    if (std.c.fchmod(fd, @intCast(mode)) != 0) {
        const err = std.c._errno().*;
        _ = std.c.close(fd);
        _ = std.c.unlink(p);
        var msg: [512]u8 = undefined;
        const n = snprintf(&msg, msg.len, "fchmod failed for '%s': %s", p, strerror(err));
        return makeTupleIntStr(fsErrnoCode(err), fmtSlice(&msg, n, "fchmod failed"));
    }

    if (std.c.close(fd) != 0) {
        const err = std.c._errno().*;
        _ = std.c.unlink(p);
        var msg: [512]u8 = undefined;
        const n = snprintf(&msg, msg.len, "close failed for '%s': %s", p, strerror(err));
        return makeTupleIntStr(fsErrnoCode(err), fmtSlice(&msg, n, "close failed"));
    }

    return makeTupleIntStr(0, "");
}

pub export fn tky_fs_mkstemp(dir: ?[*:0]const u8, prefix: ?[*:0]const u8, mode: i64) callconv(.c) TkyVal {
    const d = dir orelse return makeTupleIntStr(7, "mkstemp directory must not be empty");
    const pf = prefix orelse return makeTupleIntStr(7, "mkstemp prefix must not be null");
    const dir_s = std.mem.span(d);
    const pref_s = std.mem.span(pf);
    if (dir_s.len == 0) return makeTupleIntStr(7, "mkstemp directory must not be empty");
    if (std.mem.indexOfScalar(u8, pref_s, '/') != null or
        std.mem.indexOfScalar(u8, pref_s, '\\') != null or
        std.mem.eql(u8, pref_s, ".") or
        std.mem.eql(u8, pref_s, ".."))
    {
        return makeTupleIntStr(7, "mkstemp prefix must be a plain filename segment");
    }
    if (mode < 0 or mode > 0o777) return makeTupleIntStr(7, "invalid file mode");

    const need_slash = dir_s[dir_s.len - 1] != '/';
    const base_len = dir_s.len + @as(usize, @intFromBool(need_slash)) + pref_s.len;
    const total_len = std.math.add(usize, base_len, 17) catch return makeTupleIntStr(7, "mkstemp path length overflow");
    const cand_raw = std.c.malloc(total_len) orelse return makeTupleIntStr(9, "out of memory in mkstemp");
    defer std.c.free(cand_raw);
    const cand: [*]u8 = @ptrCast(cand_raw);
    @memcpy(cand[0..dir_s.len], dir_s);
    var pos: usize = dir_s.len;
    if (need_slash) {
        cand[pos] = '/';
        pos += 1;
    }
    if (pref_s.len > 0) {
        @memcpy(cand[pos .. pos + pref_s.len], pref_s);
        pos += pref_s.len;
    }

    const hex_chars = "0123456789abcdef";
    const open_mode: c_int = @intCast(mode & 0o600);
    var attempt: u32 = 0;
    while (attempt < 64) : (attempt += 1) {
        var rnd: [8]u8 = undefined;
        if (fillOsCsprng(&rnd, rnd.len) != 0) {
            return makeTupleIntStr(9, "OS CSPRNG failed in mkstemp");
        }
        for (0..8) |i| {
            cand[pos + i * 2] = hex_chars[rnd[i] >> 4];
            cand[pos + i * 2 + 1] = hex_chars[rnd[i] & 0x0f];
        }
        cand[pos + 16] = 0;
        const cand_z: [*:0]const u8 = @ptrCast(cand);
        const fd = std.c.open(
            cand_z,
            .{ .ACCMODE = .RDWR, .CREAT = true, .EXCL = true, .NOFOLLOW = true, .CLOEXEC = true },
            open_mode,
        );
        if (fd >= 0) {
            if (std.c.fchmod(fd, @intCast(mode)) != 0) {
                const err = std.c._errno().*;
                _ = std.c.close(fd);
                _ = std.c.unlink(cand_z);
                var msg: [512]u8 = undefined;
                const n = snprintf(&msg, msg.len, "fchmod failed for '%s': %s", cand_z, strerror(err));
                return makeTupleIntStr(fsErrnoCode(err), fmtSlice(&msg, n, "fchmod failed"));
            }
            if (std.c.close(fd) != 0) {
                const err = std.c._errno().*;
                _ = std.c.unlink(cand_z);
                var msg: [512]u8 = undefined;
                const n = snprintf(&msg, msg.len, "close failed for '%s': %s", cand_z, strerror(err));
                return makeTupleIntStr(fsErrnoCode(err), fmtSlice(&msg, n, "close failed"));
            }
            return makeTupleIntStr(0, cand[0 .. pos + 16]);
        }
        const err = std.c._errno().*;
        if (err == EEXIST) continue;
        var msg: [512]u8 = undefined;
        const n = snprintf(&msg, msg.len, "mkstemp in '%s' failed: %s", d, strerror(err));
        return makeTupleIntStr(fsErrnoCode(err), fmtSlice(&msg, n, "mkstemp failed"));
    }
    return makeTupleIntStr(2, "mkstemp exhausted retries");
}

comptime {
    _ = &tky_fs_stat_ex;
    _ = &tky_fs_link;
    _ = &tky_fs_realpath;
    _ = &tky_fs_write_file_exclusive;
    _ = &tky_fs_mkstemp;
}
