// Unit tests for script APIs runtime exports (@clock.monoNs, @fs.mkdir/cwd/rename,
// @sys.pid/isPidAlive/kill/signals/os/arch/hostname, @proc.exec/spawn/wait/kill/pipe).

const std = @import("std");
const abi = @import("abi.zig");
const rc = @import("rc.zig");
const fiber = @import("fiber.zig");
const collections = @import("collections.zig");
const string = @import("string.zig");
const os = @import("os.zig");

const TkyVal = abi.TkyVal;
const TkyOutcome = abi.TkyOutcome;

fn mkStr(s: []const u8) TkyVal {
    return string.tky_str_new(s.ptr, s.len);
}

fn mkStrArr(items: []const []const u8) TkyVal {
    var vals: [16]TkyVal = undefined;
    std.debug.assert(items.len <= vals.len);
    for (items, 0..) |it, i| vals[i] = mkStr(it);
    const arr = collections.tky_array_new(@intCast(items.len), &vals);
    for (0..items.len) |i| rc.release(vals[i]);
    return arr;
}

fn mkEnvArr(pairs: []const [2][]const u8) TkyVal {
    var vals: [8]TkyVal = undefined;
    std.debug.assert(pairs.len <= vals.len);
    for (pairs, 0..) |p, i| {
        const k = mkStr(p[0]);
        const v = mkStr(p[1]);
        const fs = [2]TkyVal{ k, v };
        vals[i] = rc.tky_box_new(abi.TKY_OBJ_TUPLE, 0, 2, &fs);
        rc.release(k);
        rc.release(v);
    }
    const arr = collections.tky_array_new(@intCast(pairs.len), &vals);
    for (0..pairs.len) |i| rc.release(vals[i]);
    return arr;
}

fn optStr(s: ?[]const u8) TkyVal {
    if (s) |bytes| {
        const v = mkStr(bytes);
        const opt = rc.tky_option_some(v);
        rc.release(v);
        return opt;
    }
    return rc.tky_option_none();
}

fn valStr(v: TkyVal) []const u8 {
    if (abi.tkyValAsString(v)) |s| return s.slice();
    return "";
}

test "clock.monoNs is positive and monotonic" {
    const t0 = fiber.tky_clock_mono_ns();
    const t1 = fiber.tky_clock_mono_ns();
    try std.testing.expect(t0 > 0);
    try std.testing.expect(t1 >= t0);
}

test "fs.mkdir, fs.cwd, and fs.rename enforce POSIX semantics with zero RC leaks" {
    const base = rc.tky_live_allocations();
    {
        var out: TkyOutcome = .{};

        try std.testing.expectEqual(abi.TkyStatus.ok, os.tky_fs_cwd(&out));
        defer rc.release(out.value);
        try std.testing.expect(valStr(out.value).len > 0);

        var tmpl_buf: [64]u8 = undefined;
        const tmpl_s = "/tmp/tky-zig-script-apis-XXXXXX";
        @memcpy(tmpl_buf[0..tmpl_s.len], tmpl_s);
        const tmpl_v = mkStr(tmpl_buf[0..tmpl_s.len]);
        defer rc.release(tmpl_v);
        var tmp_out: TkyOutcome = .{};
        try std.testing.expectEqual(abi.TkyStatus.ok, os.tky_fs_mkdtemp(tmpl_v, &tmp_out));
        defer rc.release(tmp_out.value);
        const tmp_dir = valStr(tmp_out.value);
        defer {
            var rm_out: TkyOutcome = .{};
            _ = os.tky_fs_remove_all(tmp_out.value, &rm_out);
            rc.release(rm_out.value);
        }

        var sub_buf: [256]u8 = undefined;
        const sub_path = try std.fmt.bufPrint(&sub_buf, "{s}/dir1", .{tmp_dir});
        const sub_v = mkStr(sub_path);
        defer rc.release(sub_v);

        var o1: TkyOutcome = .{};
        try std.testing.expectEqual(abi.TkyStatus.ok, os.tky_fs_mkdir(sub_v, &o1));
        rc.release(o1.value);

        // Second mkdir must fail with EEXIST.
        var o2: TkyOutcome = .{};
        try std.testing.expectEqual(abi.TkyStatus.err, os.tky_fs_mkdir(sub_v, &o2));
        rc.release(o2.value);

        // Non-recursive: missing parent must fail.
        var nested_buf: [256]u8 = undefined;
        const nested_path = try std.fmt.bufPrint(&nested_buf, "{s}/missing/child", .{tmp_dir});
        const nested_v = mkStr(nested_path);
        defer rc.release(nested_v);
        var o3: TkyOutcome = .{};
        try std.testing.expectEqual(abi.TkyStatus.err, os.tky_fs_mkdir(nested_v, &o3));
        rc.release(o3.value);

        // Rename file.
        var src_buf: [256]u8 = undefined;
        var dst_buf: [256]u8 = undefined;
        const src_v = mkStr(try std.fmt.bufPrint(&src_buf, "{s}/a.txt", .{tmp_dir}));
        defer rc.release(src_v);
        const dst_v = mkStr(try std.fmt.bufPrint(&dst_buf, "{s}/b.txt", .{tmp_dir}));
        defer rc.release(dst_v);
        const body_v = mkStr("atomic-move-payload");
        defer rc.release(body_v);

        var wo: TkyOutcome = .{};
        try std.testing.expectEqual(abi.TkyStatus.ok, os.tky_fs_write_file(src_v, body_v, &wo));
        rc.release(wo.value);

        var ro: TkyOutcome = .{};
        try std.testing.expectEqual(abi.TkyStatus.ok, os.tky_fs_rename(src_v, dst_v, &ro));
        rc.release(ro.value);
        try std.testing.expect(!os.tky_fs_exists(src_v));
        try std.testing.expect(os.tky_fs_exists(dst_v));

        var rd_out: TkyOutcome = .{};
        try std.testing.expectEqual(abi.TkyStatus.ok, os.tky_fs_read_file(dst_v, &rd_out));
        try std.testing.expectEqualStrings("atomic-move-payload", valStr(rd_out.value));
        rc.release(rd_out.value);
    }
    try std.testing.expectEqual(base, rc.tky_live_allocations());
}

test "sys pid, liveness, kill guards, host info, and signal trap" {
    const base = rc.tky_live_allocations();
    const pid = os.tky_sys_pid();
    try std.testing.expect(pid > 0);
    try std.testing.expect(os.tky_sys_is_pid_alive(pid));
    try std.testing.expect(!os.tky_sys_is_pid_alive(0));
    try std.testing.expect(!os.tky_sys_is_pid_alive(-1));

    var out: TkyOutcome = .{};
    try std.testing.expectEqual(abi.TkyStatus.err, os.tky_sys_kill(0, 15, &out));
    rc.release(out.value);
    try std.testing.expectEqual(abi.TkyStatus.err, os.tky_sys_kill(-1, 15, &out));
    rc.release(out.value);

    const os_v = os.tky_sys_os();
    try std.testing.expect(valStr(os_v).len > 0);
    rc.release(os_v);

    const arch_v = os.tky_sys_arch();
    try std.testing.expect(valStr(arch_v).len > 0);
    rc.release(arch_v);

    var host_out: TkyOutcome = .{};
    try std.testing.expectEqual(abi.TkyStatus.ok, os.tky_sys_hostname(&host_out));
    try std.testing.expect(valStr(host_out.value).len > 0);
    rc.release(host_out.value);

    var trap_out: TkyOutcome = .{};
    try std.testing.expectEqual(abi.TkyStatus.ok, os.tky_sys_trap_signals(&trap_out));
    rc.release(trap_out.value);
    defer os.tky_sys_untrap_signals();

    var k_out: TkyOutcome = .{};
    try std.testing.expectEqual(abi.TkyStatus.ok, os.tky_sys_kill(pid, 2, &k_out));
    rc.release(k_out.value);

    const got = os.tky_sys_take_signal();
    try std.testing.expectEqual(@as(u32, 1), rc.tky_box_tag(got));
    const sig_v = rc.tky_box_get(got, 0);
    try std.testing.expectEqual(@as(i64, 2), sig_v.payload.i64_val);
    rc.release(sig_v);
    rc.release(got);

    const none_v = os.tky_sys_take_signal();
    try std.testing.expectEqual(@as(u32, 0), rc.tky_box_tag(none_v));
    rc.release(none_v);

    var w_out: TkyOutcome = .{};
    try std.testing.expectEqual(abi.TkyStatus.ok, os.tky_sys_wait_signal(10, &w_out));
    try std.testing.expectEqual(@as(u32, 0), rc.tky_box_tag(w_out.value));
    rc.release(w_out.value);

    try std.testing.expectEqual(base, rc.tky_live_allocations());
}

test "proc.exec, proc.spawn/wait/kill, and proc.pipe with zero RC leaks" {
    const base = rc.tky_live_allocations();

    // proc.exec: cwd + env + stdinBytes (with embedded NUL) + stdout/stderr/wallNs/maxRssBytes.
    const prog_env = mkStr("env");
    const args_empty = mkStrArr(&.{});
    const cwd_opt = optStr("/tmp");
    const env_arr = mkEnvArr(&.{.{ "TKY_TEST_OVERLAY", "ok_value" }});
    const sb_none = optStr(null);
    const sf_none = optStr(null);
    const opts_fields = [4]TkyVal{ cwd_opt, env_arr, sb_none, sf_none };
    const opts = rc.tky_box_new(abi.TKY_OBJ_RECORD, 0, 4, &opts_fields);
    rc.release(cwd_opt);
    rc.release(env_arr);
    rc.release(sb_none);
    rc.release(sf_none);

    var out: TkyOutcome = .{};
    try std.testing.expectEqual(abi.TkyStatus.ok, os.tky_proc_exec(prog_env, args_empty, opts, &out));
    const exit_v = rc.tky_box_get(out.value, 0);
    const rss_v = rc.tky_box_get(out.value, 1);
    const err_v = rc.tky_box_get(out.value, 2);
    const std_v = rc.tky_box_get(out.value, 3);
    const wall_v = rc.tky_box_get(out.value, 4);
    try std.testing.expectEqual(@as(i64, 0), exit_v.payload.i64_val);
    try std.testing.expect(std.mem.indexOf(u8, valStr(std_v), "TKY_TEST_OVERLAY=ok_value") != null);
    try std.testing.expect(wall_v.payload.i64_val > 0);
    try std.testing.expectEqual(@as(u32, 1), rc.tky_box_tag(rss_v));
    rc.release(exit_v);
    rc.release(rss_v);
    rc.release(err_v);
    rc.release(std_v);
    rc.release(wall_v);
    rc.release(out.value);
    rc.release(opts);
    rc.release(args_empty);
    rc.release(prog_env);

    // proc.exec with binary stdinBytes containing NUL.
    const prog_wc = mkStr("wc");
    const args_c = mkStrArr(&.{"-c"});
    const c_none = optStr(null);
    const e_empty = mkEnvArr(&.{});
    const sb_bin = optStr("a\x00b\x00c");
    const sf_none2 = optStr(null);
    const wc_opts_fs = [4]TkyVal{ c_none, e_empty, sb_bin, sf_none2 };
    const wc_opts = rc.tky_box_new(abi.TKY_OBJ_RECORD, 0, 4, &wc_opts_fs);
    rc.release(c_none);
    rc.release(e_empty);
    rc.release(sb_bin);
    rc.release(sf_none2);

    var wc_out: TkyOutcome = .{};
    try std.testing.expectEqual(abi.TkyStatus.ok, os.tky_proc_exec(prog_wc, args_c, wc_opts, &wc_out));
    const wc_std = rc.tky_box_get(wc_out.value, 3);
    try std.testing.expect(std.mem.indexOf(u8, valStr(wc_std), "5") != null);
    rc.release(wc_std);
    rc.release(wc_out.value);
    rc.release(wc_opts);
    rc.release(args_c);
    rc.release(prog_wc);

    // proc.spawn + kill + wait.
    const prog_sleep = mkStr("sleep");
    const args_sleep = mkStrArr(&.{"10"});
    const s_cwd = optStr(null);
    const s_env = mkEnvArr(&.{});
    const s_sf = optStr(null);
    const s_opts_fs = [3]TkyVal{ s_cwd, s_env, s_sf };
    const s_opts = rc.tky_box_new(abi.TKY_OBJ_RECORD, 0, 3, &s_opts_fs);
    rc.release(s_cwd);
    rc.release(s_env);
    rc.release(s_sf);

    var sp_out: TkyOutcome = .{};
    try std.testing.expectEqual(abi.TkyStatus.ok, os.tky_proc_spawn(prog_sleep, args_sleep, s_opts, &sp_out));
    const child_pid = sp_out.value.payload.i64_val;
    try std.testing.expect(child_pid > 0);
    try std.testing.expect(os.tky_sys_is_pid_alive(child_pid));

    var ko: TkyOutcome = .{};
    try std.testing.expectEqual(abi.TkyStatus.ok, os.tky_proc_kill(child_pid, 15, &ko));
    rc.release(ko.value);

    var w_out: TkyOutcome = .{};
    try std.testing.expectEqual(abi.TkyStatus.ok, os.tky_proc_wait(child_pid, &w_out));
    const w_exit = rc.tky_box_get(w_out.value, 0);
    try std.testing.expectEqual(@as(i64, 143), w_exit.payload.i64_val);
    rc.release(w_exit);
    rc.release(w_out.value);
    rc.release(s_opts);
    rc.release(args_sleep);
    rc.release(prog_sleep);

    // proc.pipe: cat | tr a-z A-Z.
    const l_args = mkStrArr(&.{});
    const l_cwd = optStr(null);
    const l_env = mkEnvArr(&.{});
    const l_prog = mkStr("cat");
    const l_sb = optStr("hello pipe\n");
    const l_sf = optStr(null);
    const l_fs = [6]TkyVal{ l_args, l_cwd, l_env, l_prog, l_sb, l_sf };
    const lhs = rc.tky_box_new(abi.TKY_OBJ_RECORD, 0, 6, &l_fs);
    rc.release(l_args);
    rc.release(l_cwd);
    rc.release(l_env);
    rc.release(l_prog);
    rc.release(l_sb);
    rc.release(l_sf);

    const r_args = mkStrArr(&.{ "a-z", "A-Z" });
    const r_cwd = optStr(null);
    const r_env = mkEnvArr(&.{});
    const r_prog = mkStr("tr");
    const r_fs = [4]TkyVal{ r_args, r_cwd, r_env, r_prog };
    const rhs = rc.tky_box_new(abi.TKY_OBJ_RECORD, 0, 4, &r_fs);
    rc.release(r_args);
    rc.release(r_cwd);
    rc.release(r_env);
    rc.release(r_prog);

    var p_out: TkyOutcome = .{};
    try std.testing.expectEqual(abi.TkyStatus.ok, os.tky_proc_pipe(lhs, rhs, &p_out));
    const p_lexit = rc.tky_box_get(p_out.value, 0);
    const p_rexit = rc.tky_box_get(p_out.value, 2);
    const p_rout = rc.tky_box_get(p_out.value, 4);
    try std.testing.expectEqual(@as(i64, 0), p_lexit.payload.i64_val);
    try std.testing.expectEqual(@as(i64, 0), p_rexit.payload.i64_val);
    try std.testing.expectEqualStrings("HELLO PIPE\n", valStr(p_rout));
    rc.release(p_lexit);
    rc.release(p_rexit);
    rc.release(p_rout);
    rc.release(p_out.value);
    rc.release(rhs);
    rc.release(lhs);

    try std.testing.expectEqual(base, rc.tky_live_allocations());
}

test "proc.exec and proc.spawn/wait child maxRssBytes does not inherit large parent RSS" {
    const base = rc.tky_live_allocations();
    {
        // Allocate and dirty 48 MiB in the parent so hiwater_rss jumps well above 24 MiB.
        const big_len: usize = 48 * 1024 * 1024;
        const big = try std.heap.page_allocator.alloc(u8, big_len);
        defer std.heap.page_allocator.free(big);
        var p: usize = 0;
        while (p < big_len) : (p += 4096) {
            big[p] = @truncate((p / 4096) ^ 0x5A);
        }
        big[big_len - 1] = 0xC3;
        std.mem.doNotOptimizeAway(big.ptr);

        const prog_true = mkStr("true");
        defer rc.release(prog_true);
        const args_empty = mkStrArr(&.{});
        defer rc.release(args_empty);
        const cwd_none = optStr(null);
        defer rc.release(cwd_none);
        const env_empty = mkEnvArr(&.{});
        defer rc.release(env_empty);
        const sb_none = optStr(null);
        defer rc.release(sb_none);
        const sf_none = optStr(null);
        defer rc.release(sf_none);

        const e_fields = [4]TkyVal{ cwd_none, env_empty, sb_none, sf_none };
        const e_opts = rc.tky_box_new(abi.TKY_OBJ_RECORD, 0, 4, &e_fields);
        defer rc.release(e_opts);

        var exec_out: TkyOutcome = .{};
        try std.testing.expectEqual(abi.TkyStatus.ok, os.tky_proc_exec(prog_true, args_empty, e_opts, &exec_out));
        defer rc.release(exec_out.value);
        const e_exit = rc.tky_box_get(exec_out.value, 0);
        defer rc.release(e_exit);
        const e_rss_opt = rc.tky_box_get(exec_out.value, 1);
        defer rc.release(e_rss_opt);
        try std.testing.expectEqual(@as(i64, 0), e_exit.payload.i64_val);
        try std.testing.expectEqual(@as(u32, 1), rc.tky_box_tag(e_rss_opt));
        const e_rss = rc.tky_box_get(e_rss_opt, 0);
        defer rc.release(e_rss);
        try std.testing.expect(e_rss.payload.i64_val > 0);
        if (@import("builtin").target.os.tag == .linux) {
            try std.testing.expect(e_rss.payload.i64_val < 24 * 1024 * 1024);
        }

        const s_fields = [3]TkyVal{ cwd_none, env_empty, sf_none };
        const s_opts = rc.tky_box_new(abi.TKY_OBJ_RECORD, 0, 3, &s_fields);
        defer rc.release(s_opts);

        var sp_out: TkyOutcome = .{};
        try std.testing.expectEqual(abi.TkyStatus.ok, os.tky_proc_spawn(prog_true, args_empty, s_opts, &sp_out));
        const child_pid = sp_out.value.payload.i64_val;
        try std.testing.expect(child_pid > 0);

        var w_out: TkyOutcome = .{};
        try std.testing.expectEqual(abi.TkyStatus.ok, os.tky_proc_wait(child_pid, &w_out));
        defer rc.release(w_out.value);
        const w_exit = rc.tky_box_get(w_out.value, 0);
        defer rc.release(w_exit);
        const w_rss_opt = rc.tky_box_get(w_out.value, 1);
        defer rc.release(w_rss_opt);
        try std.testing.expectEqual(@as(i64, 0), w_exit.payload.i64_val);
        try std.testing.expectEqual(@as(u32, 1), rc.tky_box_tag(w_rss_opt));
        const w_rss = rc.tky_box_get(w_rss_opt, 0);
        defer rc.release(w_rss);
        try std.testing.expect(w_rss.payload.i64_val > 0);
        if (@import("builtin").target.os.tag == .linux) {
            try std.testing.expect(w_rss.payload.i64_val < 24 * 1024 * 1024);
        }

        // Verify parent memory remained intact across both child launches.
        try std.testing.expectEqual(@as(u8, 0x5A), big[0]);
        try std.testing.expectEqual(@as(u8, @truncate(((big_len / 2) / 4096) ^ 0x5A)), big[big_len / 2]);
        try std.testing.expectEqual(@as(u8, 0xC3), big[big_len - 1]);
    }
    try std.testing.expectEqual(base, rc.tky_live_allocations());
}
