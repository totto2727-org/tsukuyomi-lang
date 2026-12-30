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
