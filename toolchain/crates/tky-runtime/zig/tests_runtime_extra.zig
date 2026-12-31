const std = @import("std");
const builtin = @import("builtin");
const abi = @import("abi.zig");
const rc = @import("rc.zig");
const fiber = @import("fiber.zig");
const buffer = @import("buffer.zig");

test "container allocation cap rejects requests exceeding MAX_CONTAINER_LEN" {
    try std.testing.expectEqual(@as(u64, 100_000_000_000), abi.MAX_CONTAINER_LEN);
    const over: u64 = abi.MAX_CONTAINER_LEN + 1;
    if (std.math.cast(usize, over)) |over_sz| {
        try std.testing.expect(buffer.tryBufAlloc(over_sz) == null);
    }
}

test "tky_rt_run_on_main_thread executes on OS thread 0 with concurrency and re-entrancy" {
    const base = rc.tky_live_allocations();
    const MainThreadTestCtx = struct {
        const darwin = if (builtin.os.tag.isDarwin()) struct {
            extern "c" fn pthread_main_np() callconv(.c) c_int;
        } else struct {};

        var worker_saw_main: std.atomic.Value(bool) = .init(true);
        var callback_saw_main: std.atomic.Value(bool) = .init(false);
        var callback_darwin_main_np: std.atomic.Value(c_int) = .init(0);
        var reentrant_ran: std.atomic.Value(bool) = .init(false);
        var bg_ran_during_main: std.atomic.Value(bool) = .init(false);
        var main_waiting: std.atomic.Value(bool) = .init(false);
        var fanout_count: std.atomic.Value(i32) = .init(0);
        var fanout_all_main: std.atomic.Value(bool) = .init(true);
        var reentrant_rc: std.atomic.Value(c_int) = .init(-99);

        fn reentrantCallback(_: ?*anyopaque) callconv(.c) void {
            if (!fiber.tky_rt_is_os_main_thread()) {
                fanout_all_main.store(false, .release);
            }
            reentrant_ran.store(true, .release);
        }

        fn primaryCallback(_: ?*anyopaque) callconv(.c) void {
            callback_saw_main.store(fiber.tky_rt_is_os_main_thread(), .release);
            if (comptime builtin.os.tag.isDarwin()) {
                callback_darwin_main_np.store(darwin.pthread_main_np(), .release);
            } else {
                callback_darwin_main_np.store(1, .release);
            }
            reentrant_rc.store(fiber.tky_rt_run_on_main_thread(reentrantCallback, null), .release);
            main_waiting.store(true, .release);
            var spins: usize = 0;
            while (!bg_ran_during_main.load(.acquire) and spins < 2000) : (spins += 1) {
                var ts: std.c.timespec = .{ .sec = 0, .nsec = 1_000_000 };
                _ = std.c.nanosleep(&ts, null);
            }
        }

        fn fanoutCallback(_: ?*anyopaque) callconv(.c) void {
            if (!fiber.tky_rt_is_os_main_thread()) {
                fanout_all_main.store(false, .release);
            }
            _ = fanout_count.fetchAdd(1, .acq_rel);
        }

        fn bgFiber(
            _: ?*abi.TkyFiberCtx,
            _: ?*const abi.TkyEnv,
            _: ?[*]const abi.TkyVal,
            _: u32,
            _: ?[*]const abi.TkyVal,
            res: ?*abi.TkyOutcome,
        ) callconv(.c) c_int {
            worker_saw_main.store(fiber.tky_rt_is_os_main_thread(), .release);
            var spins: usize = 0;
            while (!main_waiting.load(.acquire) and spins < 2000) : (spins += 1) {
                var ts: std.c.timespec = .{ .sec = 0, .nsec = 1_000_000 };
                _ = std.c.nanosleep(&ts, null);
            }
            bg_ran_during_main.store(true, .release);
            res.?.value = abi.tkyUnit();
            return abi.TKY_DONE_OK;
        }

        fn fanoutFiber(
            _: ?*abi.TkyFiberCtx,
            _: ?*const abi.TkyEnv,
            _: ?[*]const abi.TkyVal,
            _: u32,
            _: ?[*]const abi.TkyVal,
            res: ?*abi.TkyOutcome,
        ) callconv(.c) c_int {
            const rc_val = fiber.tky_rt_run_on_main_thread(fanoutCallback, null);
            std.debug.assert(rc_val == 0);
            res.?.value = abi.tkyUnit();
            return abi.TKY_DONE_OK;
        }

        fn runMain(ctx: ?*abi.TkyFiberCtx, env: ?*const abi.TkyEnv, res: ?*abi.TkyOutcome) callconv(.c) c_int {
            const bg_fn = rc.tky_closure_new(bgFiber, 0, null);
            var bg_handle: abi.TkyOutcome = .{};
            const bg_st = fiber.tky_fiber_fork(ctx.?, env, bg_fn, &bg_handle);
            rc.release(bg_fn);
            std.debug.assert(bg_st == abi.TKY_DONE_OK);

            const rc_primary = fiber.tky_rt_run_on_main_thread(primaryCallback, null);
            std.debug.assert(rc_primary == 0);

            var bg_out: abi.TkyOutcome = .{};
            std.debug.assert(fiber.tky_fiber_join(ctx.?, bg_handle.value, &bg_out) == abi.TKY_DONE_OK);
            rc.release(bg_out.value);
            rc.release(bg_handle.value);

            var handles: [4]abi.TkyVal = undefined;
            for (&handles) |*slot| {
                const f_cl = rc.tky_closure_new(fanoutFiber, 0, null);
                var fh: abi.TkyOutcome = .{};
                std.debug.assert(fiber.tky_fiber_fork(ctx.?, env, f_cl, &fh) == abi.TKY_DONE_OK);
                rc.release(f_cl);
                slot.* = fh.value;
            }
            for (handles) |h| {
                var j_out: abi.TkyOutcome = .{};
                std.debug.assert(fiber.tky_fiber_join(ctx.?, h, &j_out) == abi.TKY_DONE_OK);
                rc.release(j_out.value);
                rc.release(h);
            }

            res.?.value = abi.tkyUnit();
            return abi.TKY_DONE_OK;
        }
    };

    MainThreadTestCtx.worker_saw_main.store(true, .release);
    MainThreadTestCtx.callback_saw_main.store(false, .release);
    MainThreadTestCtx.callback_darwin_main_np.store(0, .release);
    MainThreadTestCtx.reentrant_ran.store(false, .release);
    MainThreadTestCtx.bg_ran_during_main.store(false, .release);
    MainThreadTestCtx.main_waiting.store(false, .release);
    MainThreadTestCtx.fanout_count.store(0, .release);
    MainThreadTestCtx.fanout_all_main.store(true, .release);
    MainThreadTestCtx.reentrant_rc.store(-99, .release);

    try std.testing.expectEqual(@as(c_int, 0), fiber.tky_runtime_run(MainThreadTestCtx.runMain));
    try std.testing.expect(!MainThreadTestCtx.worker_saw_main.load(.acquire));
    try std.testing.expect(MainThreadTestCtx.callback_saw_main.load(.acquire));
    try std.testing.expectEqual(@as(c_int, 1), MainThreadTestCtx.callback_darwin_main_np.load(.acquire));
    try std.testing.expect(MainThreadTestCtx.reentrant_ran.load(.acquire));
    try std.testing.expectEqual(@as(c_int, 0), MainThreadTestCtx.reentrant_rc.load(.acquire));
    try std.testing.expect(MainThreadTestCtx.bg_ran_during_main.load(.acquire));
    try std.testing.expectEqual(@as(i32, 4), MainThreadTestCtx.fanout_count.load(.acquire));
    try std.testing.expect(MainThreadTestCtx.fanout_all_main.load(.acquire));
    try std.testing.expectEqual(@as(c_int, -1), fiber.tky_rt_run_on_main_thread(null, null));
    try std.testing.expectEqual(base, rc.tky_live_allocations());
}

test "r1_superblock_arena_alignment_purge_and_unmap" {
    const base = rc.tky_live_allocations();
    const rec0 = rc.slabChunksReclaimed();
    const purged0 = rc.slabChunksPurged();
    const mapped0 = rc.slabSuperblocksMapped();
    const unmapped0 = rc.slabSuperblocksUnmapped();

    const n: usize = 200_000;
    const ptrs = std.heap.c_allocator.alloc(?*anyopaque, n) catch unreachable;
    defer std.heap.c_allocator.free(ptrs);

    for (0..n) |i| {
        const p = rc.tky_coro_alloc(64) orelse return error.OutOfMemory;
        ptrs[i] = p;
        if ((i & 1023) == 0) {
            const chunk_base = @intFromPtr(p) & ~@as(usize, 65536 - 1);
            try std.testing.expectEqual(@as(usize, 0), chunk_base % 65536);
        }
    }
    try std.testing.expectEqual(base + @as(i64, @intCast(n)), rc.tky_live_allocations());
    try std.testing.expect(rc.slabSuperblocksMapped() > mapped0);

    for (0..n) |i| {
        rc.tky_coro_free(ptrs[i], 64);
    }
    try std.testing.expectEqual(base, rc.tky_live_allocations());
    try std.testing.expect(rc.slabChunksReclaimed() > rec0);
    try std.testing.expect(rc.slabChunksPurged() > purged0);
    try std.testing.expect(rc.slabSuperblocksUnmapped() > unmapped0);

    // Post-purge/post-unmap reuse across size classes remains clean and leak-free.
    const wave2: usize = 40_000;
    for ([_]usize{ 48, 80 }) |sz| {
        for (0..wave2) |i| {
            ptrs[i] = rc.tky_coro_alloc(sz) orelse return error.OutOfMemory;
        }
        for (0..wave2) |i| {
            rc.tky_coro_free(ptrs[i], sz);
        }
    }
    try std.testing.expectEqual(base, rc.tky_live_allocations());
}

test "scoped layer LIFO unwind and rollback on make failure" {
    const base = rc.tky_live_allocations();
    const log = rc.tky_ref_new(0);
    defer rc.release(log);

    const fns = struct {
        fn acq(
            _: ?*abi.TkyFiberCtx,
            _: ?*const abi.TkyEnv,
            caps: ?[*]const abi.TkyVal,
            _: u32,
            _: ?[*]const abi.TkyVal,
            out: ?*abi.TkyOutcome,
        ) callconv(.c) c_int {
            out.?.value = abi.tkyInt(caps.?[0].payload.i64_val);
            return abi.TKY_DONE_OK;
        }
        fn rel(
            _: ?*abi.TkyFiberCtx,
            _: ?*const abi.TkyEnv,
            caps: ?[*]const abi.TkyVal,
            _: u32,
            argv: ?[*]const abi.TkyVal,
            out: ?*abi.TkyOutcome,
        ) callconv(.c) c_int {
            const ref_val = caps.?[0];
            rc.tky_ref_set(ref_val, rc.tky_ref_get(ref_val) * 10 + argv.?[0].payload.i64_val);
            out.?.value = abi.tkyUnit();
            return abi.TKY_DONE_OK;
        }
        fn makeOk(
            _: ?*abi.TkyFiberCtx,
            _: ?*const abi.TkyEnv,
            _: ?[*]const abi.TkyVal,
            _: u32,
            argv: ?[*]const abi.TkyVal,
            out: ?*abi.TkyOutcome,
        ) callconv(.c) c_int {
            out.?.value = argv.?[0];
            return abi.TKY_DONE_OK;
        }
        fn makeFail(
            _: ?*abi.TkyFiberCtx,
            _: ?*const abi.TkyEnv,
            _: ?[*]const abi.TkyVal,
            _: u32,
            _: ?[*]const abi.TkyVal,
            out: ?*abi.TkyOutcome,
        ) callconv(.c) c_int {
            out.?.value = abi.tkyInt(-99);
            return abi.TKY_DONE_ERR;
        }
        fn bodyOk(
            _: ?*abi.TkyFiberCtx,
            env: ?*const abi.TkyEnv,
            _: ?[*]const abi.TkyVal,
            _: u32,
            _: ?[*]const abi.TkyVal,
            out: ?*abi.TkyOutcome,
        ) callconv(.c) c_int {
            out.?.value = abi.tkyInt(env.?.caps[1].payload.i64_val + env.?.caps[2].payload.i64_val);
            return abi.TKY_DONE_OK;
        }
    };

    const id1 = abi.tkyInt(1);
    const id2 = abi.tkyInt(2);
    const acq1 = rc.tky_closure_new(fns.acq, 1, @ptrCast(&id1));
    const acq2 = rc.tky_closure_new(fns.acq, 1, @ptrCast(&id2));
    const rel_fn = rc.tky_closure_new(fns.rel, 1, @ptrCast(&log));
    const mk_fn = rc.tky_closure_new(fns.makeOk, 0, null);
    const mk_fail = rc.tky_closure_new(fns.makeFail, 0, null);
    const body = rc.tky_closure_new(fns.bodyOk, 0, null);
    const l1 = rc.tky_layer_scoped(1, acq1, rel_fn, mk_fn);
    const l2 = rc.tky_layer_scoped(2, acq2, rel_fn, mk_fn);
    const merged = rc.tky_layer_merge(l1, l2);
    const l2_fail = rc.tky_layer_scoped(2, acq2, rel_fn, mk_fail);
    const merged_fail = rc.tky_layer_merge(l1, l2_fail);
    defer {
        rc.release(acq1);
        rc.release(acq2);
        rc.release(rel_fn);
        rc.release(mk_fn);
        rc.release(mk_fail);
        rc.release(body);
        rc.release(l1);
        rc.release(l2);
        rc.release(merged);
        rc.release(l2_fail);
        rc.release(merged_fail);
    }

    var ctx: abi.TkyFiberCtx = .{ .reductions = 100 };
    const env: abi.TkyEnv = .{};
    var out: abi.TkyOutcome = .{};
    try std.testing.expectEqual(abi.TKY_DONE_OK, rc.tky_layer_provide(&ctx, &env, merged, body, &out));
    try std.testing.expectEqual(@as(i64, 3), out.value.payload.i64_val);
    // Strict LIFO: layer 2 released before layer 1 -> 21
    try std.testing.expectEqual(@as(i64, 21), rc.tky_ref_get(log));

    // When layer 2 make_fn fails, layer 2 releases immediately and layer 1 unwinds in LIFO order.
    rc.tky_ref_set(log, 0);
    var fail_out: abi.TkyOutcome = .{};
    try std.testing.expectEqual(abi.TKY_DONE_ERR, rc.tky_layer_provide(&ctx, &env, merged_fail, body, &fail_out));
    try std.testing.expectEqual(@as(i64, -99), fail_out.value.payload.i64_val);
    try std.testing.expectEqual(@as(i64, 21), rc.tky_ref_get(log));
    try std.testing.expectEqual(@as(u32, 0), ctx.cancel_mask_depth);
    _ = base;
}
