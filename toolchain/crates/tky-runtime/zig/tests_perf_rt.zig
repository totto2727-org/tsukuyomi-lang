const std = @import("std");
const c = std.c;
const abi = @import("abi.zig");
const rc = @import("rc.zig");
const fiber = @import("fiber.zig");
const buffer = @import("buffer.zig");
const collections = @import("collections.zig");
const array_ops = @import("array_ops.zig");
const string = @import("string.zig");

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;

var g_perf_test_mu: c.pthread_mutex_t = c.PTHREAD_MUTEX_INITIALIZER;

// ============================================================================
// Rt-1: Lazy Worker-Pool Startup & Adaptive globalPop Batching
// ============================================================================

fn rt1SyncNoSpawnMain(_: ?*abi.TkyFiberCtx, _: ?*const abi.TkyEnv, out: ?*abi.TkyOutcome) callconv(.c) c_int {
    std.debug.assert(!fiber.isPoolStarted());
    std.debug.assert(@atomicLoad(usize, &fiber.g_sched.active_worker_slots, .acquire) == 1);
    out.?.value = abi.tkyInt(42);
    return abi.TKY_DONE_OK;
}

fn rt1YieldCoroResume(
    ctx_opt: ?*abi.TkyFiberCtx,
    _: ?*const abi.TkyEnv,
    raw: ?*abi.TkyCoroFrame,
    _: c_int,
    _: abi.TkyVal,
    out_status: ?*c_int,
    out_val: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    if (raw.?.state == 0) {
        std.debug.assert(!fiber.isPoolStarted());
        return fiber.tky_coro_park_yield(ctx_opt.?, 1, raw.?);
    }
    std.debug.assert(!fiber.isPoolStarted());
    out_status.?.* = abi.TKY_DONE_OK;
    out_val.?.value = abi.tkyInt(7);
    return abi.TKY_CORO_READY;
}

fn rt1YieldCoroDrop(raw: ?*abi.TkyCoroFrame) callconv(.c) void {
    rc.tky_coro_free(@ptrCast(raw.?), @sizeOf(abi.TkyCoroFrame));
}

fn rt1YieldCoroCreate() callconv(.c) ?*abi.TkyCoroFrame {
    const raw = rc.tky_coro_alloc(@sizeOf(abi.TkyCoroFrame)).?;
    const frame: *abi.TkyCoroFrame = @ptrCast(@alignCast(raw));
    frame.* = .{ .resume_fn = rt1YieldCoroResume, .drop_fn = rt1YieldCoroDrop };
    return frame;
}

fn rt1ChildFn(_: ?*abi.TkyFiberCtx, _: ?*const abi.TkyEnv, _: ?[*]const abi.TkyVal, _: u32, _: ?[*]const abi.TkyVal, out: ?*abi.TkyOutcome) callconv(.c) c_int {
    std.debug.assert(fiber.isPoolStarted());
    out.?.value = abi.tkyInt(99);
    return abi.TKY_DONE_OK;
}

fn rt1SpawnTriggersPoolMain(ctx: ?*abi.TkyFiberCtx, env: ?*const abi.TkyEnv, out: ?*abi.TkyOutcome) callconv(.c) c_int {
    std.debug.assert(!fiber.isPoolStarted());
    const th = rc.tky_closure_new(rt1ChildFn, 0, null);
    var fh: abi.TkyOutcome = .{};
    std.debug.assert(fiber.tky_fiber_fork(ctx.?, env, th, &fh) == abi.TKY_DONE_OK);
    std.debug.assert(fiber.isPoolStarted());
    var jout: abi.TkyOutcome = .{};
    std.debug.assert(fiber.tky_fiber_join(ctx.?, fh.value, &jout) == abi.TKY_DONE_OK);
    std.debug.assert(jout.value.payload.i64_val == 99);
    rc.release(jout.value);
    rc.release(fh.value);
    rc.release(th);
    out.?.value = abi.tkyUnit();
    return abi.TKY_DONE_OK;
}

fn rt1TimerTriggersPoolMain(ctx: ?*abi.TkyFiberCtx, _: ?*const abi.TkyEnv, out: ?*abi.TkyOutcome) callconv(.c) c_int {
    std.debug.assert(!fiber.isPoolStarted());
    std.debug.assert(fiber.tky_clock_sleep_ms(ctx.?, 1) == abi.TKY_DONE_OK);
    std.debug.assert(fiber.isPoolStarted());
    out.?.value = abi.tkyUnit();
    return abi.TKY_DONE_OK;
}

fn rt1ParFn(_: ?*abi.TkyFiberCtx, _: ?*const abi.TkyEnv, _: ?[*]const abi.TkyVal, _: u32, argv: ?[*]const abi.TkyVal, out: ?*abi.TkyOutcome) callconv(.c) c_int {
    out.?.value = abi.tkyInt(argv.?[0].payload.i64_val * 2);
    return abi.TKY_DONE_OK;
}

fn rt1ParTriggersPoolMain(ctx: ?*abi.TkyFiberCtx, env: ?*const abi.TkyEnv, out: ?*abi.TkyOutcome) callconv(.c) c_int {
    std.debug.assert(!fiber.isPoolStarted());
    const fn_val = rc.tky_closure_new(rt1ParFn, 0, null);
    var res: abi.TkyOutcome = .{};
    const st = collections.tky_array_parallel_fill_chunked(ctx, env, 64, 512, fn_val, &res);
    std.debug.assert(st == abi.TKY_DONE_OK);
    std.debug.assert(fiber.isPoolStarted());
    std.debug.assert(collections.tky_array_len(res.value) == 512);
    const e5 = collections.tky_array_get(res.value, 5);
    std.debug.assert(e5.payload.i64_val == 10);
    rc.release(e5);
    rc.release(res.value);
    rc.release(fn_val);
    out.?.value = abi.tkyUnit();
    return abi.TKY_DONE_OK;
}

test "rt1_lazy_pool_and_adaptive_global_pop" {
    _ = c.pthread_mutex_lock(&g_perf_test_mu);
    defer _ = c.pthread_mutex_unlock(&g_perf_test_mu);
    const base = rc.tky_live_allocations();
    _ = setenv("TKY_WORKERS", "4", 1);

    try std.testing.expectEqual(@as(c_int, 0), fiber.tky_runtime_run(rt1SyncNoSpawnMain));
    try std.testing.expectEqual(@as(c_int, 0), fiber.tky_runtime_run_coro(rt1YieldCoroCreate));
    try std.testing.expectEqual(@as(c_int, 0), fiber.tky_runtime_run(rt1SpawnTriggersPoolMain));
    try std.testing.expectEqual(@as(c_int, 0), fiber.tky_runtime_run(rt1TimerTriggersPoolMain));
    try std.testing.expectEqual(@as(c_int, 0), fiber.tky_runtime_run(rt1ParTriggersPoolMain));
    // nw == 1 fork+join exercises spare worker spawn on sync park.
    _ = setenv("TKY_WORKERS", "1", 1);
    try std.testing.expectEqual(@as(c_int, 0), fiber.tky_runtime_run(rt1SpawnTriggersPoolMain));

    // Adaptive globalPop batching: cur_len <= 2*nw pops 1; cur_len > 2*nw batches up to 32.
    try std.testing.expectEqual(@as(u32, 1), fiber.globalPopBatchWant(0, 4));
    try std.testing.expectEqual(@as(u32, 1), fiber.globalPopBatchWant(1, 4));
    try std.testing.expectEqual(@as(u32, 1), fiber.globalPopBatchWant(8, 4));
    try std.testing.expectEqual(@as(u32, 2), fiber.globalPopBatchWant(9, 4));
    try std.testing.expectEqual(@as(u32, 10), fiber.globalPopBatchWant(40, 4));
    try std.testing.expectEqual(@as(u32, 32), fiber.globalPopBatchWant(1000, 4));

    try std.testing.expectEqual(base, rc.tky_live_allocations());
}

// ============================================================================
// Rt-2: Strategy-Aware TkyQueue & Lock-Free Semaphore Fast Path
// ============================================================================

fn rt2QueueMain(ctx: ?*abi.TkyFiberCtx, _: ?*const abi.TkyEnv, out: ?*abi.TkyOutcome) callconv(.c) c_int {
    // Capacity clamping [1, 65536]
    const q_lo = fiber.tky_queue_with_strategy(0, -5);
    std.debug.assert(fiber.tky_queue_capacity(q_lo) == 1);
    std.debug.assert(fiber.tky_queue_strategy(q_lo) == 0);
    rc.release(q_lo);

    const q_hi = fiber.tky_queue_with_strategy(1, 999999);
    std.debug.assert(fiber.tky_queue_capacity(q_hi) == 65536);
    std.debug.assert(fiber.tky_queue_strategy(q_hi) == 1);
    rc.release(q_hi);

    const q_unb = fiber.tky_queue_unbounded();
    std.debug.assert(fiber.tky_queue_capacity(q_unb) == 0);
    std.debug.assert(fiber.tky_queue_strategy(q_unb) == -1);
    rc.release(q_unb);

    // Bounded: tryOffer returns -2 (WOULD_BLOCK) without incrementing droppedCount.
    const qb = fiber.tky_queue_with_strategy(0, 2);
    std.debug.assert(fiber.tky_queue_try_offer(qb, abi.tkyInt(10)) == fiber.QUEUE_OFFER_ACCEPTED);
    std.debug.assert(fiber.tky_queue_try_offer(qb, abi.tkyInt(20)) == fiber.QUEUE_OFFER_ACCEPTED);
    std.debug.assert(fiber.tky_queue_try_offer(qb, abi.tkyInt(30)) == fiber.QUEUE_OFFER_WOULD_BLOCK);
    std.debug.assert(fiber.tky_queue_dropped_count(qb) == 0);
    std.debug.assert(fiber.tky_queue_size(qb) == 2);

    var offer_out: abi.TkyOutcome = .{};
    const p1 = fiber.tky_queue_poll(qb);
    std.debug.assert(abi.tkyValAsObj(p1, abi.TKY_OBJ_ADT) != null);
    rc.release(p1);
    std.debug.assert(fiber.tky_queue_offer_ex(ctx.?, qb, abi.tkyInt(30), &offer_out) == abi.TKY_DONE_OK);
    std.debug.assert(offer_out.value.payload.i64_val == fiber.QUEUE_OFFER_ACCEPTED);
    const all_b = fiber.tky_queue_take_all(qb);
    std.debug.assert(collections.tky_array_len(all_b) == 2);
    const b0 = collections.tky_array_get(all_b, 0);
    const b1 = collections.tky_array_get(all_b, 1);
    std.debug.assert(b0.payload.i64_val == 20 and b1.payload.i64_val == 30);
    rc.release(b0);
    rc.release(b1);
    rc.release(all_b);
    std.debug.assert(fiber.tky_queue_size(qb) == 0);
    const p_empty = fiber.tky_queue_poll(qb);
    std.debug.assert(p_empty.payload.obj.?.tag == 0); // None
    rc.release(p_empty);

    // Close is idempotent; closed offers return 0 without incrementing droppedCount.
    fiber.tky_queue_close(qb);
    fiber.tky_queue_close(qb);
    std.debug.assert(fiber.tky_queue_is_closed(qb));
    std.debug.assert(fiber.tky_queue_try_offer(qb, abi.tkyInt(40)) == fiber.QUEUE_OFFER_CLOSED);
    std.debug.assert(fiber.tky_queue_dropped_count(qb) == 0);
    std.debug.assert(fiber.tky_queue_offer_ex(ctx.?, qb, abi.tkyInt(40), &offer_out) == abi.TKY_DONE_OK);
    std.debug.assert(offer_out.value.payload.i64_val == fiber.QUEUE_OFFER_CLOSED);
    var take_opt_out: abi.TkyOutcome = .{};
    std.debug.assert(fiber.tky_queue_take_opt(ctx.?, qb, &take_opt_out) == abi.TKY_DONE_OK);
    std.debug.assert(take_opt_out.value.payload.obj.?.tag == 0); // None
    rc.release(take_opt_out.value);
    rc.release(qb);

    // Sliding with heap strings across ring wraps + clear (>64 path and <=64 path).
    const qs = fiber.tky_queue_with_strategy(1, 2);
    const s1 = rc.makeStr("sliding-first-heap-string");
    const s2 = rc.makeStr("sliding-second-heap-string");
    const s3 = rc.makeStr("sliding-third-heap-string");
    const s4 = rc.makeStr("sliding-fourth-heap-string");
    std.debug.assert(fiber.tky_queue_try_offer(qs, s1) == fiber.QUEUE_OFFER_ACCEPTED);
    std.debug.assert(fiber.tky_queue_try_offer(qs, s2) == fiber.QUEUE_OFFER_ACCEPTED);
    std.debug.assert(fiber.tky_queue_try_offer(qs, s3) == fiber.QUEUE_OFFER_SLID);
    std.debug.assert(fiber.tky_queue_try_offer(qs, s4) == fiber.QUEUE_OFFER_SLID);
    rc.release(s1);
    rc.release(s2);
    rc.release(s3);
    rc.release(s4);
    std.debug.assert(fiber.tky_queue_dropped_count(qs) == 2);
    const all_s = fiber.tky_queue_take_all(qs);
    std.debug.assert(collections.tky_array_len(all_s) == 2);
    const gs0 = collections.tky_array_get(all_s, 0);
    const gs1 = collections.tky_array_get(all_s, 1);
    std.debug.assert(std.mem.eql(u8, abi.tkyValAsString(gs0).?.slice(), "sliding-third-heap-string"));
    std.debug.assert(std.mem.eql(u8, abi.tkyValAsString(gs1).?.slice(), "sliding-fourth-heap-string"));
    rc.release(gs0);
    rc.release(gs1);
    rc.release(all_s);
    rc.release(qs);

    // Dropping: discards incoming with -1 and increments droppedCount.
    const qd = fiber.tky_queue_with_strategy(2, 2);
    std.debug.assert(fiber.tky_queue_try_offer(qd, abi.tkyInt(1)) == fiber.QUEUE_OFFER_ACCEPTED);
    std.debug.assert(fiber.tky_queue_try_offer(qd, abi.tkyInt(2)) == fiber.QUEUE_OFFER_ACCEPTED);
    std.debug.assert(fiber.tky_queue_try_offer(qd, abi.tkyInt(3)) == fiber.QUEUE_OFFER_DROPPED);
    std.debug.assert(fiber.tky_queue_dropped_count(qd) == 1);
    std.debug.assert(fiber.tky_queue_clear(qd) == 2);
    std.debug.assert(fiber.tky_queue_size(qd) == 0);
    rc.release(qd);

    // Clear large queue (> 64 items) detaches ring cleanly with zero leaks.
    const ql = fiber.tky_queue_with_strategy(0, 200);
    const hs = rc.makeStr("clear-large-heap-item");
    for (0..100) |_| {
        std.debug.assert(fiber.tky_queue_try_offer(ql, hs) == fiber.QUEUE_OFFER_ACCEPTED);
    }
    rc.release(hs);
    std.debug.assert(fiber.tky_queue_clear(ql) == 100);
    std.debug.assert(fiber.tky_queue_size(ql) == 0);
    rc.release(ql);

    out.?.value = abi.tkyUnit();
    return abi.TKY_DONE_OK;
}

const Rt2ParkFrame = struct {
    hdr: abi.TkyCoroFrame = undefined,
    queue: abi.TkyVal = .{},
    is_offer: bool = false,
};

fn rt2ParkResume(
    ctx_opt: ?*abi.TkyFiberCtx,
    _: ?*const abi.TkyEnv,
    raw: ?*abi.TkyCoroFrame,
    _: c_int,
    _: abi.TkyVal,
    out_status: ?*c_int,
    out_val: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    const f: *Rt2ParkFrame = @ptrCast(@alignCast(raw.?));
    if (f.is_offer) {
        return fiber.tky_coro_park_queue_offer_ex(ctx_opt.?, f.queue, abi.tkyInt(99), 1, &f.hdr, out_status.?, out_val.?);
    }
    return fiber.tky_coro_park_queue_take_opt(ctx_opt.?, f.queue, 1, &f.hdr, out_status.?, out_val.?);
}

fn rt2ParkDrop(raw: ?*abi.TkyCoroFrame) callconv(.c) void {
    const f: *Rt2ParkFrame = @ptrCast(@alignCast(raw.?));
    rc.release(f.queue);
    rc.tky_coro_free(@ptrCast(f), @sizeOf(Rt2ParkFrame));
}

fn rt2ParkCoroCreate(caps: ?[*]const abi.TkyVal, _: u32, _: ?[*]const abi.TkyVal) callconv(.c) ?*abi.TkyCoroFrame {
    const raw = rc.tky_coro_alloc(@sizeOf(Rt2ParkFrame)).?;
    const f: *Rt2ParkFrame = @ptrCast(@alignCast(raw));
    f.* = .{
        .hdr = .{ .resume_fn = rt2ParkResume, .drop_fn = rt2ParkDrop },
        .queue = rc.retain(caps.?[0]),
        .is_offer = caps.?[1].payload.i64_val != 0,
    };
    return &f.hdr;
}

fn rt2SemBodyFn(_: ?*abi.TkyFiberCtx, _: ?*const abi.TkyEnv, _: ?[*]const abi.TkyVal, _: u32, _: ?[*]const abi.TkyVal, out: ?*abi.TkyOutcome) callconv(.c) c_int {
    out.?.value = abi.tkyInt(123);
    return abi.TKY_DONE_OK;
}

fn rt2QueueCoroAndSemMain(ctx: ?*abi.TkyFiberCtx, env: ?*const abi.TkyEnv, out: ?*abi.TkyOutcome) callconv(.c) c_int {
    // Coro offer_ex park woke by close returns 0; coro take_opt park woke by close returns None.
    const qc = fiber.tky_queue_with_strategy(0, 1);
    std.debug.assert(fiber.tky_queue_try_offer(qc, abi.tkyInt(1)) == fiber.QUEUE_OFFER_ACCEPTED);
    const offer_caps = [_]abi.TkyVal{ qc, abi.tkyInt(1) };
    const offer_clo = rc.tky_closure_new_coro(rt2SemBodyFn, rt2ParkCoroCreate, 0, 2, &offer_caps);
    var fh_off: abi.TkyOutcome = .{};
    std.debug.assert(fiber.tky_fiber_fork(ctx.?, env, offer_clo, &fh_off) == abi.TKY_DONE_OK);
    rc.release(offer_clo);
    _ = fiber.tky_clock_sleep_ms(ctx.?, 5);
    fiber.tky_queue_close(qc);
    var j_off: abi.TkyOutcome = .{};
    std.debug.assert(fiber.tky_fiber_join(ctx.?, fh_off.value, &j_off) == abi.TKY_DONE_OK);
    std.debug.assert(j_off.value.payload.i64_val == fiber.QUEUE_OFFER_CLOSED);
    rc.release(j_off.value);
    rc.release(fh_off.value);
    rc.release(qc);

    const qt = fiber.tky_queue_with_strategy(0, 1);
    const take_caps = [_]abi.TkyVal{ qt, abi.tkyInt(0) };
    const take_clo = rc.tky_closure_new_coro(rt2SemBodyFn, rt2ParkCoroCreate, 0, 2, &take_caps);
    var fh_tk: abi.TkyOutcome = .{};
    std.debug.assert(fiber.tky_fiber_fork(ctx.?, env, take_clo, &fh_tk) == abi.TKY_DONE_OK);
    rc.release(take_clo);
    _ = fiber.tky_clock_sleep_ms(ctx.?, 5);
    fiber.tky_queue_close(qt);
    var j_tk: abi.TkyOutcome = .{};
    std.debug.assert(fiber.tky_fiber_join(ctx.?, fh_tk.value, &j_tk) == abi.TKY_DONE_OK);
    std.debug.assert(j_tk.value.payload.obj.?.tag == 0); // None
    rc.release(j_tk.value);
    rc.release(fh_tk.value);
    rc.release(qt);

    // Uncontended semaphore fast path (sync + coro).
    const sem = fiber.tky_semaphore_make(2);
    const body = rc.tky_closure_new(rt2SemBodyFn, 0, null);
    for (0..32) |_| {
        var sout: abi.TkyOutcome = .{};
        std.debug.assert(fiber.tky_semaphore_with_permits(ctx.?, env, sem, 1, body, &sout) == abi.TKY_DONE_OK);
        std.debug.assert(sout.value.payload.i64_val == 123);
        const sframe = fiber.tky_coro_new_sem_with_permits(env, sem, 1, body);
        var csout: abi.TkyOutcome = .{};
        std.debug.assert(fiber.tky_coro_drive_sync(ctx.?, env, sframe, &csout) == abi.TKY_DONE_OK);
        std.debug.assert(csout.value.payload.i64_val == 123);
    }
    rc.release(body);
    rc.release(sem);
    out.?.value = abi.tkyUnit();
    return abi.TKY_DONE_OK;
}

test "rt2_strategy_queue_and_semaphore_fast_path" {
    _ = c.pthread_mutex_lock(&g_perf_test_mu);
    defer _ = c.pthread_mutex_unlock(&g_perf_test_mu);
    const base = rc.tky_live_allocations();
    _ = setenv("TKY_WORKERS", "4", 1);
    try std.testing.expectEqual(@as(c_int, 0), fiber.tky_runtime_run(rt2QueueMain));
    try std.testing.expectEqual(@as(c_int, 0), fiber.tky_runtime_run(rt2QueueCoroAndSemMain));
    try std.testing.expectEqual(base, rc.tky_live_allocations());
}

// ============================================================================
// Rt-3: MutableBuffer Zero-Copy into_string, Immortal Empty Array, parChunkWorker
// ============================================================================

test "rt3_buffer_str_prefix_into_string_and_promote64" {
    _ = c.pthread_mutex_lock(&g_perf_test_mu);
    defer _ = c.pthread_mutex_unlock(&g_perf_test_mu);
    const base = rc.tky_live_allocations();

    // Small buffer uses STR_PREFIX and converts zero-copy via into_string.
    const bv = buffer.tky_mut_buf_with_capacity(64);
    const b: *abi.TkyBuf = @ptrCast(@alignCast(bv.payload.obj.?));
    try std.testing.expectEqual(buffer.BUF_TAG_STR_PREFIX, b.hdr.tag);
    const payload = "hello zero-copy buffer string";
    const s_in = rc.makeStr(payload);
    buffer.tky_mut_buf_push_str(bv, s_in);
    rc.release(s_in);
    const orig_ptr = b.data.?;

    const s_out = buffer.tky_mut_buf_into_string(bv);
    const str_obj = abi.tkyValAsString(s_out).?;
    try std.testing.expectEqual(@as([*]const u8, orig_ptr), str_obj.dataConstPtr());
    try std.testing.expectEqual(@as(u8, 0), str_obj.dataConstPtr()[str_obj.len]);
    try std.testing.expectEqualStrings(payload, str_obj.slice());
    try std.testing.expectEqual(@as(usize, 0), b.len);
    try std.testing.expectEqual(@as(usize, 0), b.cap);
    try std.testing.expect(b.data == null);
    rc.release(s_out);

    // Reuse detached buffer cleanly.
    const s2 = rc.makeStr("reused");
    buffer.tky_mut_buf_push_str(bv, s2);
    rc.release(s2);
    const s_out2 = buffer.tky_mut_buf_into_string(bv);
    try std.testing.expectEqualStrings("reused", abi.tkyValAsString(s_out2).?.slice());
    rc.release(s_out2);
    rc.release(bv);

    // Waste guard: cap > 4096 with tiny len falls back to copy and retains buffer capacity.
    const bw = buffer.tky_mut_buf_with_capacity(8192);
    const bw_obj: *abi.TkyBuf = @ptrCast(@alignCast(bw.payload.obj.?));
    const tiny = rc.makeStr("tiny");
    buffer.tky_mut_buf_push_str(bw, tiny);
    rc.release(tiny);
    const bw_ptr = bw_obj.data.?;
    const sw = buffer.tky_mut_buf_into_string(bw);
    try std.testing.expect(abi.tkyValAsString(sw).?.dataConstPtr() != @as([*]const u8, bw_ptr));
    try std.testing.expectEqualStrings("tiny", abi.tkyValAsString(sw).?.slice());
    try std.testing.expectEqual(@as(usize, 8192), bw_obj.cap);
    try std.testing.expectEqual(@as(usize, 0), bw_obj.len);
    rc.release(sw);
    rc.release(bw);

    // tky_mut_buf_bytes_ptr promotes STR_PREFIX to 64B-aligned BUF_TAG_ALIGNED64.
    const bp = buffer.tky_mut_buf_with_capacity(32);
    const bp_obj: *abi.TkyBuf = @ptrCast(@alignCast(bp.payload.obj.?));
    const raw_ptr = buffer.tky_mut_buf_bytes_ptr(bp).?;
    try std.testing.expectEqual(buffer.BUF_TAG_ALIGNED64, bp_obj.hdr.tag);
    try std.testing.expectEqual(@as(usize, 0), @intFromPtr(raw_ptr) % abi.SIMD_ALIGN);
    rc.release(bp);

    try std.testing.expectEqual(base, rc.tky_live_allocations());
}

fn rt3I64Fn(_: ?*abi.TkyFiberCtx, _: ?*const abi.TkyEnv, _: ?[*]const abi.TkyVal, _: u32, argv: ?[*]const abi.TkyVal, out: ?*abi.TkyOutcome) callconv(.c) c_int {
    out.?.value = abi.tkyInt(argv.?[0].payload.i64_val + 1);
    return abi.TKY_DONE_OK;
}

fn rt3F64Fn(_: ?*abi.TkyFiberCtx, _: ?*const abi.TkyEnv, _: ?[*]const abi.TkyVal, _: u32, argv: ?[*]const abi.TkyVal, out: ?*abi.TkyOutcome) callconv(.c) c_int {
    out.?.value = abi.tkyF64(@as(f64, @floatFromInt(argv.?[0].payload.i64_val)) + 0.5);
    return abi.TKY_DONE_OK;
}

fn rt3HeteroFn(_: ?*abi.TkyFiberCtx, _: ?*const abi.TkyEnv, _: ?[*]const abi.TkyVal, _: u32, argv: ?[*]const abi.TkyVal, out: ?*abi.TkyOutcome) callconv(.c) c_int {
    const i = argv.?[0].payload.i64_val;
    out.?.value = if ((i & 1) == 0) abi.tkyInt(i) else rc.makeStr("odd");
    return abi.TKY_DONE_OK;
}

fn rt3ArrayMain(ctx: ?*abi.TkyFiberCtx, env: ?*const abi.TkyEnv, out: ?*abi.TkyOutcome) callconv(.c) c_int {
    // Immortal empty array singleton returns identical pointer, never unique.
    const e1 = array_ops.tky_array_empty();
    const e2 = array_ops.tky_array_empty();
    std.debug.assert(e1.payload.obj == e2.payload.obj);
    std.debug.assert(!rc.isUnique(e1));
    rc.release(e1);
    rc.release(e2);

    // parChunkWorker emits unboxed I64 and F64 chunks and promotes on heterogeneous elements.
    const fn_i = rc.tky_closure_new(rt3I64Fn, 0, null);
    var task_i: collections.ParChunkTask = .{ .mode = @backingInt(collections.ParMode.fill), .fn_val = fn_i, .src_arr = abi.tkyUnit(), .start = 0, .end = 130 };
    var out_i: abi.TkyOutcome = .{};
    std.debug.assert(array_ops.parChunkWorker(ctx, env, @ptrCast(&task_i), &out_i) == abi.TKY_DONE_OK);
    std.debug.assert(out_i.value.payload.obj.?.tag == abi.TKY_ARRAY_LAYOUT_I64);
    std.debug.assert(collections.tky_array_len(out_i.value) == 130);
    rc.release(out_i.value);
    rc.release(fn_i);

    const fn_f = rc.tky_closure_new(rt3F64Fn, 0, null);
    var task_f: collections.ParChunkTask = .{ .mode = @backingInt(collections.ParMode.fill), .fn_val = fn_f, .src_arr = abi.tkyUnit(), .start = 0, .end = 80 };
    var out_f: abi.TkyOutcome = .{};
    std.debug.assert(array_ops.parChunkWorker(ctx, env, @ptrCast(&task_f), &out_f) == abi.TKY_DONE_OK);
    std.debug.assert(out_f.value.payload.obj.?.tag == abi.TKY_ARRAY_LAYOUT_F64);
    rc.release(out_f.value);
    rc.release(fn_f);

    const fn_h = rc.tky_closure_new(rt3HeteroFn, 0, null);
    var task_h: collections.ParChunkTask = .{ .mode = @backingInt(collections.ParMode.fill), .fn_val = fn_h, .src_arr = abi.tkyUnit(), .start = 0, .end = 10 };
    var out_h: abi.TkyOutcome = .{};
    std.debug.assert(array_ops.parChunkWorker(ctx, env, @ptrCast(&task_h), &out_h) == abi.TKY_DONE_OK);
    std.debug.assert(out_h.value.payload.obj.?.tag == abi.TKY_ARRAY_LAYOUT_VAL);
    const h1 = collections.tky_array_get(out_h.value, 1);
    std.debug.assert(std.mem.eql(u8, abi.tkyValAsString(h1).?.slice(), "odd"));
    rc.release(h1);
    rc.release(out_h.value);

    // prepareParallelChunks with chunk_size_opt > 0 scales up to 4*nw chunks.
    const prep = array_ops.prepareParallelChunks(@backingInt(collections.ParMode.fill), 16, 4096, fn_h, abi.tkyUnit());
    std.debug.assert(!prep.use_seq);
    std.debug.assert(prep.num_chunks == 16); // 4 * nw (nw = 4)
    c.free(@ptrCast(prep.tasks_raw));
    c.free(@ptrCast(prep.out_chunks));
    rc.release(fn_h);

    out.?.value = abi.tkyUnit();
    return abi.TKY_DONE_OK;
}

test "rt3_immortal_empty_array_and_par_chunk_worker" {
    _ = c.pthread_mutex_lock(&g_perf_test_mu);
    defer _ = c.pthread_mutex_unlock(&g_perf_test_mu);
    const base = rc.tky_live_allocations();
    _ = setenv("TKY_WORKERS", "4", 1);
    try std.testing.expectEqual(@as(c_int, 0), fiber.tky_runtime_run(rt3ArrayMain));
    try std.testing.expectEqual(base, rc.tky_live_allocations());
}

// ============================================================================
// Rt-4: Slab Chunk Reclamation & Cross-Size-Class Reuse
// ============================================================================

test "rt4_slab_reclamation_and_cross_class_reuse" {
    _ = c.pthread_mutex_lock(&g_perf_test_mu);
    defer _ = c.pthread_mutex_unlock(&g_perf_test_mu);
    const base = rc.tky_live_allocations();
    const rec0 = rc.slabChunksReclaimed();
    const reuse0 = rc.slabChunksReused();

    const n: usize = 24000;
    const ptrs = std.heap.c_allocator.alloc(?*anyopaque, n) catch unreachable;
    defer std.heap.c_allocator.free(ptrs);

    // Cycle across size classes 2 (<=64B), 3 (<=80B), and 4 (<=96B) via coro_alloc (16B meta + req).
    for ([_]usize{ 48, 64, 80 }) |sz| {
        for (0..n) |i| {
            ptrs[i] = rc.tky_coro_alloc(sz);
            try std.testing.expect(ptrs[i] != null);
        }
        for (0..n) |i| {
            rc.tky_coro_free(ptrs[i], sz);
        }
    }
    try std.testing.expectEqual(base, rc.tky_live_allocations());
    try std.testing.expect(rc.slabChunksReclaimed() > rec0);
    try std.testing.expect(rc.slabChunksReused() > reuse0);
}

test "rt4_bump_carve_and_hysteresis_no_thrash" {
    _ = c.pthread_mutex_lock(&g_perf_test_mu);
    defer _ = c.pthread_mutex_unlock(&g_perf_test_mu);
    const base = rc.tky_live_allocations();

    // Warm up one pass to settle any partially-free chunks left by earlier tests,
    // then verify steady-state hot cycles (<= TKY_POOL_BATCH) do not trigger
    // reclaim/madvise thrashing.
    var small_ptrs: [256]?*anyopaque = undefined;
    for ([_]usize{ 48, 64 }) |sz| {
        for (0..small_ptrs.len) |i| {
            small_ptrs[i] = rc.tky_coro_alloc(sz);
            try std.testing.expect(small_ptrs[i] != null);
        }
        for (0..small_ptrs.len) |i| {
            rc.tky_coro_free(small_ptrs[i], sz);
        }
    }
    const rec0 = rc.slabChunksReclaimed();
    for (0..4) |_| {
        for ([_]usize{ 48, 64 }) |sz| {
            for (0..small_ptrs.len) |i| {
                small_ptrs[i] = rc.tky_coro_alloc(sz);
                try std.testing.expect(small_ptrs[i] != null);
            }
            for (0..small_ptrs.len) |i| {
                rc.tky_coro_free(small_ptrs[i], sz);
            }
        }
    }
    try std.testing.expectEqual(rec0, rc.slabChunksReclaimed());

    // A burst exceeding MAX_CACHED_EMPTY_CHUNKS across size classes reclaims and reuses chunks.
    const reuse0 = rc.slabChunksReused();
    const n: usize = 24000;
    const ptrs = std.heap.c_allocator.alloc(?*anyopaque, n) catch unreachable;
    defer std.heap.c_allocator.free(ptrs);
    for ([_]usize{ 48, 64, 80 }) |sz| {
        for (0..n) |i| {
            ptrs[i] = rc.tky_coro_alloc(sz);
            try std.testing.expect(ptrs[i] != null);
        }
        for (0..n) |i| {
            rc.tky_coro_free(ptrs[i], sz);
        }
    }
    try std.testing.expectEqual(base, rc.tky_live_allocations());
    try std.testing.expect(rc.slabChunksReclaimed() > rec0);
    try std.testing.expect(rc.slabChunksReused() > reuse0);
}

test "rt3_buffer_slab_prefix_grow_into_string_and_promote" {
    _ = c.pthread_mutex_lock(&g_perf_test_mu);
    defer _ = c.pthread_mutex_unlock(&g_perf_test_mu);
    const base = rc.tky_live_allocations();

    // Small STR_PREFIX buffer (cap=64, total=113 <= 192) is slab-backed and transfers cleanly via into_string.
    const b1v = buffer.tky_mut_buf_with_capacity(64);
    const b1: *abi.TkyBuf = @ptrCast(@alignCast(b1v.payload.obj.?));
    const m1: *const abi.TkyObjMeta = @ptrCast(@alignCast(b1.data.? - (@sizeOf(abi.TkyObjMeta) + abi.TkyString.data_offset)));
    try std.testing.expect(m1.pool_class > 0);
    const hello = rc.makeStr("slab-backed-str-prefix");
    buffer.tky_mut_buf_push_str(b1v, hello);
    rc.release(hello);
    const s1 = buffer.tky_mut_buf_into_string(b1v);
    try std.testing.expectEqualStrings("slab-backed-str-prefix", abi.tkyValAsString(s1).?.slice());
    rc.release(s1);
    rc.release(b1v);

    // Growing a slab-backed STR_PREFIX buffer past 192B copies cleanly to heap without realloc on slab memory.
    const b2v = buffer.tky_mut_buf_with_capacity(64);
    const chunk = rc.makeStr("0123456789abcdef0123456789abcdef"); // 32B
    for (0..10) |_| {
        buffer.tky_mut_buf_push_str(b2v, chunk); // 320B total > 256B
    }
    rc.release(chunk);
    const b2: *abi.TkyBuf = @ptrCast(@alignCast(b2v.payload.obj.?));
    try std.testing.expectEqual(@as(usize, 320), b2.len);
    const m2: *const abi.TkyObjMeta = @ptrCast(@alignCast(b2.data.? - (@sizeOf(abi.TkyObjMeta) + abi.TkyString.data_offset)));
    try std.testing.expectEqual(@as(u8, 0), m2.pool_class);
    const s2 = buffer.tky_mut_buf_into_string(b2v);
    const s2_slice = abi.tkyValAsString(s2).?.slice();
    try std.testing.expectEqual(@as(usize, 320), s2_slice.len);
    try std.testing.expectEqualStrings("0123456789abcdef", s2_slice[0..16]);
    try std.testing.expectEqualStrings("0123456789abcdef", s2_slice[304..320]);
    rc.release(s2);
    rc.release(b2v);

    // Promoting a slab-backed STR_PREFIX buffer via tky_mut_buf_bytes_ptr yields 64B-aligned bytes and frees slab cleanly.
    const b3v = buffer.tky_mut_buf_with_capacity(32);
    const p_in = rc.makeStr("align-me-64!");
    buffer.tky_mut_buf_push_str(b3v, p_in);
    rc.release(p_in);
    const raw3 = buffer.tky_mut_buf_bytes_ptr(b3v).?;
    const b3: *abi.TkyBuf = @ptrCast(@alignCast(b3v.payload.obj.?));
    try std.testing.expectEqual(buffer.BUF_TAG_ALIGNED64, b3.hdr.tag);
    try std.testing.expectEqual(@as(usize, 0), @intFromPtr(raw3) % abi.SIMD_ALIGN);
    try std.testing.expectEqualStrings("align-me-64!", raw3[0..b3.len]);
    rc.release(b3v);

    try std.testing.expectEqual(base, rc.tky_live_allocations());
}
