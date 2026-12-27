const std = @import("std");
const abi = @import("abi.zig");
const rc = @import("rc.zig");
const fiber = @import("fiber.zig");
const collections = @import("collections.zig");
const string = @import("string.zig");

const c = std.c;

extern "c" fn fopen(path: [*:0]const u8, mode: [*:0]const u8) ?*anyopaque;
extern "c" fn fclose(stream: *anyopaque) c_int;
extern "c" fn fread(ptr: [*]u8, size: usize, nmemb: usize, stream: *anyopaque) usize;
extern "c" fn fseek(stream: *anyopaque, offset: c_long, whence: c_int) c_int;
extern "c" fn ftell(stream: *anyopaque) c_long;
extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;

var g_runtime_mu: c.pthread_mutex_t = c.PTHREAD_MUTEX_INITIALIZER;

fn readTestplan(allocator: std.mem.Allocator, comptime name: []const u8) ![]u8 {
    const candidates = [_][*:0]const u8{
        "toolchain/specs/testplans/" ++ name,
        "specs/testplans/" ++ name,
        "../../specs/testplans/" ++ name,
        "../../../specs/testplans/" ++ name,
    };
    for (candidates) |p| {
        if (fopen(p, "rb")) |fp| {
            defer _ = fclose(fp);
            if (fseek(fp, 0, 2) != 0) return error.SeekFailed;
            const sz = ftell(fp);
            if (sz < 0) return error.SeekFailed;
            if (fseek(fp, 0, 0) != 0) return error.SeekFailed;
            const buf = try allocator.alloc(u8, @intCast(sz));
            if (sz > 0) {
                const nr = fread(buf.ptr, 1, @intCast(sz), fp);
                if (nr != @as(usize, @intCast(sz))) {
                    allocator.free(buf);
                    return error.ReadFailed;
                }
            }
            return buf;
        }
    }
    return error.TestplanNotFound;
}

// ============================================================================
// 1. Perceus RC Conformance Replay (228 cases against live Zig runtime)
// ============================================================================
const RcHarness = struct {
    base_allocs: i64,
    p_handles: [4]abi.TkyVal = undefined,
    p_len: usize = 0,
    c_handles: [4]abi.TkyVal = undefined,
    c_len: usize = 0,
    p_holds_child: bool = false,
    p_reused: bool = false,
    c_reused: bool = false,

    fn init() RcHarness {
        return .{ .base_allocs = rc.tky_live_allocations() };
    }

    fn liveDelta(self: *const RcHarness) i64 {
        return rc.tky_live_allocations() - self.base_allocs;
    }

    fn pLive(self: *const RcHarness) bool {
        return self.p_len > 0;
    }

    fn cLive(self: *const RcHarness) bool {
        return self.c_len > 0 or self.p_holds_child;
    }

    fn pRc(self: *const RcHarness) i64 {
        return @intCast(self.p_len);
    }

    fn cRc(self: *const RcHarness) i64 {
        return @as(i64, @intCast(self.c_len)) + (if (self.p_holds_child) @as(i64, 1) else 0);
    }

    fn step(self: *RcHarness, action: []const u8) bool {
        const eql = std.mem.eql;
        if (eql(u8, action, "alloc_child")) {
            if (self.cLive() or self.p_holds_child) return false;
            self.c_handles[self.c_len] = string.tky_str_new("child", 5);
            self.c_len += 1;
            self.c_reused = false;
            return true;
        } else if (eql(u8, action, "alloc_parent_empty")) {
            if (self.pLive()) return false;
            self.p_handles[self.p_len] = rc.tky_box_new(abi.TKY_OBJ_RECORD, 0, 0, null);
            self.p_len += 1;
            self.p_holds_child = false;
            self.p_reused = false;
            return true;
        } else if (eql(u8, action, "alloc_parent_with_child")) {
            if (self.pLive() or !self.cLive() or self.c_len == 0 or self.cRc() >= 3) return false;
            const fields = [_]abi.TkyVal{self.c_handles[0]};
            self.p_handles[self.p_len] = rc.tky_box_new(abi.TKY_OBJ_RECORD, 1, 1, &fields);
            self.p_len += 1;
            self.p_holds_child = true;
            self.p_reused = false;
            self.c_reused = false;
            return true;
        } else if (eql(u8, action, "retain_parent")) {
            if (!self.pLive() or self.p_len == 0 or self.p_len >= 2 or self.pRc() >= 3) return false;
            self.p_handles[self.p_len] = rc.tky_rt_retain(self.p_handles[0]);
            self.p_len += 1;
            self.p_reused = false;
            return true;
        } else if (eql(u8, action, "retain_child")) {
            if (!self.cLive() or self.c_len == 0 or self.c_len >= 2 or self.cRc() >= 3) return false;
            self.c_handles[self.c_len] = rc.tky_rt_retain(self.c_handles[0]);
            self.c_len += 1;
            self.c_reused = false;
            return true;
        } else if (eql(u8, action, "reuse_parent_in_place")) {
            if (!self.pLive() or self.pRc() != 1 or self.p_len != 1) return false;
            std.debug.assert(rc.tky_rt_is_unique(self.p_handles[0]));
            self.p_reused = true;
            return true;
        } else if (eql(u8, action, "reuse_child_in_place")) {
            if (!self.cLive() or self.cRc() != 1 or self.c_len != 1) return false;
            std.debug.assert(rc.tky_rt_is_unique(self.c_handles[0]));
            self.c_reused = true;
            return true;
        } else if (eql(u8, action, "release_parent_shared")) {
            if (!self.pLive() or self.p_len == 0 or self.pRc() <= 1) return false;
            self.p_len -= 1;
            rc.tky_rt_release(self.p_handles[self.p_len]);
            return true;
        } else if (eql(u8, action, "release_parent_drop_empty")) {
            if (!self.pLive() or self.p_len != 1 or self.pRc() != 1 or self.p_holds_child) return false;
            self.p_len -= 1;
            rc.tky_rt_release(self.p_handles[self.p_len]);
            self.p_reused = false;
            return true;
        } else if (eql(u8, action, "release_parent_drop_cascade_keep_child")) {
            if (!self.pLive() or self.p_len != 1 or self.pRc() != 1 or !self.p_holds_child or !self.cLive() or self.cRc() <= 1) return false;
            self.p_len -= 1;
            rc.tky_rt_release(self.p_handles[self.p_len]);
            self.p_holds_child = false;
            self.p_reused = false;
            return true;
        } else if (eql(u8, action, "release_parent_drop_cascade_free_child")) {
            if (!self.pLive() or self.p_len != 1 or self.pRc() != 1 or !self.p_holds_child or !self.cLive() or self.cRc() != 1) return false;
            self.p_len -= 1;
            rc.tky_rt_release(self.p_handles[self.p_len]);
            self.p_holds_child = false;
            self.p_reused = false;
            self.c_reused = false;
            return true;
        } else if (eql(u8, action, "release_child_shared")) {
            if (!self.cLive() or self.c_len == 0 or self.cRc() <= 1) return false;
            self.c_len -= 1;
            rc.tky_rt_release(self.c_handles[self.c_len]);
            return true;
        } else if (eql(u8, action, "release_child_drop")) {
            if (!self.cLive() or self.c_len != 1 or self.cRc() != 1 or self.p_holds_child) return false;
            self.c_len -= 1;
            rc.tky_rt_release(self.c_handles[self.c_len]);
            self.c_reused = false;
            return true;
        }
        std.debug.panic("unknown RuntimePerceusRc action: {s}", .{action});
    }

    fn assertMatches(self: *const RcHarness, exp: std.json.ObjectMap) !void {
        try std.testing.expectEqual(exp.get("live_allocations").?.integer, self.liveDelta());
        try std.testing.expectEqual(exp.get("p_live").?.bool, self.pLive());
        try std.testing.expectEqual(exp.get("p_rc").?.integer, self.pRc());
        try std.testing.expectEqual(exp.get("c_live").?.bool, self.cLive());
        try std.testing.expectEqual(exp.get("c_rc").?.integer, self.cRc());
        if (self.p_len > 0) {
            try std.testing.expectEqual(exp.get("p_rc").?.integer == 1, rc.tky_rt_is_unique(self.p_handles[0]));
        }
        if (self.c_len > 0) {
            try std.testing.expectEqual(exp.get("c_rc").?.integer == 1, rc.tky_rt_is_unique(self.c_handles[0]));
        }
    }

    fn teardown(self: *RcHarness) !void {
        while (self.p_len > 0) {
            self.p_len -= 1;
            rc.tky_rt_release(self.p_handles[self.p_len]);
        }
        self.p_holds_child = false;
        while (self.c_len > 0) {
            self.c_len -= 1;
            rc.tky_rt_release(self.c_handles[self.c_len]);
        }
        try std.testing.expectEqual(@as(i64, 0), self.liveDelta());
    }
};

test "formal_conformance: replay 228 perceus RC testplan cases" {
    _ = c.pthread_mutex_lock(&g_runtime_mu);
    defer _ = c.pthread_mutex_unlock(&g_runtime_mu);

    const src = try readTestplan(std.testing.allocator, "runtime_perceus_rc.testplan.json");
    defer std.testing.allocator.free(src);
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, src, .{});
    defer parsed.deinit();

    const cases = parsed.value.object.get("cases").?.array.items;
    try std.testing.expectEqual(@as(usize, 228), cases.len);

    var total_setup_steps: usize = 0;
    for (cases) |case_val| {
        const obj = case_val.object;
        var harness = RcHarness.init();
        for (obj.get("setup").?.array.items) |step_val| {
            const so = step_val.object;
            try std.testing.expect(harness.step(so.get("action").?.string));
            try harness.assertMatches(so.get("expected").?.object);
            total_setup_steps += 1;
        }
        const target = obj.get("target").?.object;
        const expected = obj.get("expected").?.object;
        const outcome_kind = expected.get("outcome_kind").?.string;
        const applied = harness.step(target.get("action").?.string);
        try std.testing.expectEqual(!std.mem.eql(u8, outcome_kind, "requires_failed"), applied);
        try harness.assertMatches(expected.get("state").?.object);
        try harness.teardown();
    }
    try std.testing.expect(total_setup_steps > 500);
}

// ============================================================================
// 2. Fiber Lifecycle Conformance Replay (519 cases)
// ============================================================================
const FiberModel = struct {
    parent_state: []const u8 = "Spawned",
    parent_returned: bool = false,
    left_state: []const u8 = "Spawned",
    left_stack_owners: i64 = 0,
    left_cancel: bool = false,
    left_scope_depth: i64 = 0,
    left_scope_acquired: i64 = 0,
    left_scope_released: i64 = 0,
    left_last_released: i64 = 0,
    left_exit_kind: []const u8 = "ExitNone",
    right_state: []const u8 = "Spawned",
    right_stack_owners: i64 = 0,
    right_cancel: bool = false,

    fn eql(a: []const u8, b: []const u8) bool {
        return std.mem.eql(u8, a, b);
    }

    fn step(self: *FiberModel, action: []const u8) bool {
        if (eql(action, "zip_spawn")) {
            if (!eql(self.parent_state, "Spawned")) return false;
            self.* = .{ .parent_state = "WaitingJoin" };
            return true;
        } else if (eql(action, "left_pick_worker")) {
            if (!eql(self.parent_state, "WaitingJoin") or !(eql(self.left_state, "Spawned") or eql(self.left_state, "PostSwitchEnqueued")) or self.left_stack_owners != 0) return false;
            self.left_state = "Running";
            self.left_stack_owners = 1;
            return true;
        } else if (eql(action, "left_scope_acquire")) {
            if (!eql(self.left_state, "Running") or self.left_scope_acquired >= 2 or self.left_scope_released != 0) return false;
            self.left_scope_depth += 1;
            self.left_scope_acquired += 1;
            return true;
        } else if (eql(action, "left_yield_on_stack")) {
            if (!eql(self.left_state, "Running") or self.left_cancel) return false;
            self.left_state = "YieldingOnFiberStack";
            return true;
        } else if (eql(action, "left_post_switch_enqueue")) {
            if (!eql(self.left_state, "YieldingOnFiberStack")) return false;
            self.left_state = "PostSwitchEnqueued";
            self.left_stack_owners = 0;
            return true;
        } else if (eql(action, "left_park_timer")) {
            if (!eql(self.left_state, "YieldingOnFiberStack")) return false;
            self.left_state = "ParkedTimer";
            self.left_stack_owners = 0;
            return true;
        } else if (eql(action, "left_timer_wake")) {
            if (!eql(self.left_state, "ParkedTimer")) return false;
            self.left_state = "PostSwitchEnqueued";
            self.left_stack_owners = 0;
            return true;
        } else if (eql(action, "left_observe_cancel")) {
            if (!eql(self.left_state, "Running") or !self.left_cancel) return false;
            self.left_state = "CancelSignaled";
            return true;
        } else if (eql(action, "left_enter_finalizers_ok")) {
            if (!eql(self.left_state, "Running") or self.left_cancel or self.left_scope_depth <= 0) return false;
            self.left_state = "RunningScopeFinalizers";
            self.left_exit_kind = "ExitOk";
            return true;
        } else if (eql(action, "left_enter_finalizers_err")) {
            if (!eql(self.left_state, "Running") or self.left_scope_depth <= 0) return false;
            self.left_state = "RunningScopeFinalizers";
            self.left_exit_kind = "ExitErr";
            return true;
        } else if (eql(action, "left_enter_finalizers_cancel")) {
            if (!eql(self.left_state, "CancelSignaled") or self.left_scope_depth <= 0) return false;
            self.left_state = "RunningScopeFinalizers";
            self.left_exit_kind = "ExitCancel";
            return true;
        } else if (eql(action, "left_run_one_finalizer")) {
            if (!eql(self.left_state, "RunningScopeFinalizers") or self.left_scope_depth <= 0) return false;
            self.left_last_released = self.left_scope_depth;
            self.left_scope_depth -= 1;
            self.left_scope_released += 1;
            return true;
        } else if (eql(action, "left_complete_ok")) {
            const ok_direct = eql(self.left_state, "Running") and !self.left_cancel and self.left_scope_depth == 0;
            const ok_fin = eql(self.left_state, "RunningScopeFinalizers") and self.left_scope_depth == 0 and eql(self.left_exit_kind, "ExitOk");
            if (!(ok_direct or ok_fin)) return false;
            self.left_state = "CompletedOk";
            self.left_stack_owners = 0;
            self.left_exit_kind = "ExitNone";
            return true;
        } else if (eql(action, "left_complete_err")) {
            const err_direct = eql(self.left_state, "Running") and self.left_scope_depth == 0;
            const err_fin = eql(self.left_state, "RunningScopeFinalizers") and self.left_scope_depth == 0 and eql(self.left_exit_kind, "ExitErr");
            if (!(err_direct or err_fin)) return false;
            self.left_state = "CompletedErr";
            self.left_stack_owners = 0;
            self.left_exit_kind = "ExitNone";
            self.right_cancel = true;
            return true;
        } else if (eql(action, "left_complete_cancelled")) {
            const c_direct = eql(self.left_state, "CancelSignaled") and self.left_scope_depth == 0;
            const c_fin = eql(self.left_state, "RunningScopeFinalizers") and self.left_scope_depth == 0 and eql(self.left_exit_kind, "ExitCancel");
            if (!(c_direct or c_fin)) return false;
            self.left_state = "CompletedCancelled";
            self.left_stack_owners = 0;
            self.left_exit_kind = "ExitNone";
            return true;
        } else if (eql(action, "right_pick_worker")) {
            if (!eql(self.parent_state, "WaitingJoin") or !(eql(self.right_state, "Spawned") or eql(self.right_state, "PostSwitchEnqueued")) or self.right_stack_owners != 0) return false;
            self.right_state = "Running";
            self.right_stack_owners = 1;
            return true;
        } else if (eql(action, "right_yield_on_stack")) {
            if (!eql(self.right_state, "Running") or self.right_cancel) return false;
            self.right_state = "YieldingOnFiberStack";
            return true;
        } else if (eql(action, "right_post_switch_enqueue")) {
            if (!eql(self.right_state, "YieldingOnFiberStack")) return false;
            self.right_state = "PostSwitchEnqueued";
            self.right_stack_owners = 0;
            return true;
        } else if (eql(action, "right_complete_ok")) {
            if (!eql(self.right_state, "Running") or self.right_cancel) return false;
            self.right_state = "CompletedOk";
            self.right_stack_owners = 0;
            return true;
        } else if (eql(action, "right_complete_err")) {
            if (!eql(self.right_state, "Running")) return false;
            self.right_state = "CompletedErr";
            self.right_stack_owners = 0;
            self.left_cancel = true;
            return true;
        } else if (eql(action, "right_complete_cancelled")) {
            if (!eql(self.right_state, "Running") or !self.right_cancel) return false;
            self.right_state = "CompletedCancelled";
            self.right_stack_owners = 0;
            return true;
        } else if (eql(action, "parent_join_complete")) {
            const left_done = eql(self.left_state, "CompletedOk") or eql(self.left_state, "CompletedErr") or eql(self.left_state, "CompletedCancelled");
            const right_done = eql(self.right_state, "CompletedOk") or eql(self.right_state, "CompletedErr") or eql(self.right_state, "CompletedCancelled");
            if (!eql(self.parent_state, "WaitingJoin") or !left_done or !right_done) return false;
            self.parent_state = "Joined";
            self.parent_returned = true;
            self.left_state = "Joined";
            self.right_state = "Joined";
            return true;
        } else if (eql(action, "reset_cycle")) {
            if (!eql(self.parent_state, "Joined")) return false;
            self.* = .{};
            return true;
        }
        std.debug.panic("unknown RuntimeFiberLifecycle action: {s}", .{action});
    }

    fn assertMatches(self: *const FiberModel, exp: std.json.ObjectMap) !void {
        try std.testing.expectEqualStrings(exp.get("parent_state").?.string, self.parent_state);
        try std.testing.expectEqual(exp.get("parent_returned").?.bool, self.parent_returned);
        try std.testing.expectEqualStrings(exp.get("left_state").?.string, self.left_state);
        try std.testing.expectEqual(exp.get("left_stack_owners").?.integer, self.left_stack_owners);
        try std.testing.expectEqual(exp.get("left_cancel").?.bool, self.left_cancel);
        try std.testing.expectEqual(exp.get("left_scope_depth").?.integer, self.left_scope_depth);
        try std.testing.expectEqual(exp.get("left_scope_acquired").?.integer, self.left_scope_acquired);
        try std.testing.expectEqual(exp.get("left_scope_released").?.integer, self.left_scope_released);
        try std.testing.expectEqual(exp.get("left_last_released").?.integer, self.left_last_released);
        try std.testing.expectEqualStrings(exp.get("left_exit_kind").?.string, self.left_exit_kind);
        try std.testing.expectEqualStrings(exp.get("right_state").?.string, self.right_state);
        try std.testing.expectEqual(exp.get("right_stack_owners").?.integer, self.right_stack_owners);
        try std.testing.expectEqual(exp.get("right_cancel").?.bool, self.right_cancel);
    }
};

test "formal_conformance: replay 519 fiber lifecycle testplan cases" {
    const src = try readTestplan(std.testing.allocator, "runtime_fiber_lifecycle.testplan.json");
    defer std.testing.allocator.free(src);
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, src, .{});
    defer parsed.deinit();

    const cases = parsed.value.object.get("cases").?.array.items;
    try std.testing.expectEqual(@as(usize, 519), cases.len);

    for (cases) |case_val| {
        const obj = case_val.object;
        var model: FiberModel = .{};
        for (obj.get("setup").?.array.items) |step_val| {
            const so = step_val.object;
            try std.testing.expect(model.step(so.get("action").?.string));
            try model.assertMatches(so.get("expected").?.object);
        }
        const target = obj.get("target").?.object;
        const expected = obj.get("expected").?.object;
        const applied = model.step(target.get("action").?.string);
        try std.testing.expectEqual(!std.mem.eql(u8, expected.get("outcome_kind").?.string, "requires_failed"), applied);
        try model.assertMatches(expected.get("state").?.object);
    }
}

// ============================================================================
// 3. Real M:N Runtime Execution Witnesses
// ============================================================================
var g_lifo_mu: c.pthread_mutex_t = c.PTHREAD_MUTEX_INITIALIZER;
var g_lifo_log: [16]i64 = @splat(0);
var g_lifo_len: usize = 0;
var g_children_active: i64 = 0;
var g_witness_status: i64 = -1;

fn lifoReset() void {
    _ = c.pthread_mutex_lock(&g_lifo_mu);
    g_lifo_len = 0;
    _ = c.pthread_mutex_unlock(&g_lifo_mu);
    @atomicStore(i64, &g_children_active, 0, .seq_cst);
    @atomicStore(i64, &g_witness_status, -1, .seq_cst);
}

fn acqResId(_: ?*abi.TkyFiberCtx, _: ?*const abi.TkyEnv, captures: ?[*]const abi.TkyVal, _: u32, _: ?[*]const abi.TkyVal, out: ?*abi.TkyOutcome) callconv(.c) c_int {
    out.?.value = captures.?[0];
    return abi.TKY_DONE_OK;
}

fn relRecordLifo(ctx: ?*abi.TkyFiberCtx, _: ?*const abi.TkyEnv, _: ?[*]const abi.TkyVal, _: u32, argv: ?[*]const abi.TkyVal, out: ?*abi.TkyOutcome) callconv(.c) c_int {
    const st = fiber.tky_fiber_yield_now(ctx.?);
    std.debug.assert(st == abi.TKY_DONE_OK);
    const id = argv.?[0].payload.i64_val;
    _ = c.pthread_mutex_lock(&g_lifo_mu);
    g_lifo_log[g_lifo_len] = id;
    g_lifo_len += 1;
    _ = c.pthread_mutex_unlock(&g_lifo_mu);
    out.?.value = abi.tkyUnit();
    return abi.TKY_DONE_OK;
}

fn useSleepAndYield(ctx: ?*abi.TkyFiberCtx, _: ?*const abi.TkyEnv, captures: ?[*]const abi.TkyVal, _: u32, _: ?[*]const abi.TkyVal, out: ?*abi.TkyOutcome) callconv(.c) c_int {
    const sleep_ms = captures.?[0].payload.i64_val;
    var st = fiber.tky_fiber_yield_now(ctx.?);
    if (st != abi.TKY_DONE_OK) {
        out.?.value = abi.tkyUnit();
        return st;
    }
    st = fiber.tky_clock_sleep_ms(ctx.?, sleep_ms);
    if (st != abi.TKY_DONE_OK) {
        out.?.value = abi.tkyUnit();
        return st;
    }
    out.?.value = abi.tkyInt(42);
    return abi.TKY_DONE_OK;
}

fn useInnerScope(ctx: ?*abi.TkyFiberCtx, env: ?*const abi.TkyEnv, captures: ?[*]const abi.TkyVal, _: u32, _: ?[*]const abi.TkyVal, out: ?*abi.TkyOutcome) callconv(.c) c_int {
    const sleep_ms = captures.?[0];
    const cap2 = [_]abi.TkyVal{abi.tkyInt(2)};
    const acq2 = rc.tky_closure_new(acqResId, 1, &cap2);
    const rel2 = rc.tky_closure_new(relRecordLifo, 0, null);
    const use_cap = [_]abi.TkyVal{sleep_ms};
    const use2 = rc.tky_closure_new(useSleepAndYield, 1, &use_cap);
    const st = fiber.tky_scope_acquire_release(ctx.?, env, acq2, rel2, use2, out.?);
    rc.release(acq2);
    rc.release(rel2);
    rc.release(use2);
    return st;
}

fn leftNestedScopeFiber(ctx: ?*abi.TkyFiberCtx, env: ?*const abi.TkyEnv, captures: ?[*]const abi.TkyVal, _: u32, _: ?[*]const abi.TkyVal, out: ?*abi.TkyOutcome) callconv(.c) c_int {
    _ = @atomicRmw(i64, &g_children_active, .Add, 1, .seq_cst);
    defer _ = @atomicRmw(i64, &g_children_active, .Sub, 1, .seq_cst);
    const sleep_ms = captures.?[0];
    const cap1 = [_]abi.TkyVal{abi.tkyInt(1)};
    const acq1 = rc.tky_closure_new(acqResId, 1, &cap1);
    const rel1 = rc.tky_closure_new(relRecordLifo, 0, null);
    const use_cap = [_]abi.TkyVal{sleep_ms};
    const use1 = rc.tky_closure_new(useInnerScope, 1, &use_cap);
    const st = fiber.tky_scope_acquire_release(ctx.?, env, acq1, rel1, use1, out.?);
    rc.release(acq1);
    rc.release(rel1);
    rc.release(use1);
    return st;
}

fn rightOkFiber(ctx: ?*abi.TkyFiberCtx, _: ?*const abi.TkyEnv, _: ?[*]const abi.TkyVal, _: u32, _: ?[*]const abi.TkyVal, out: ?*abi.TkyOutcome) callconv(.c) c_int {
    _ = @atomicRmw(i64, &g_children_active, .Add, 1, .seq_cst);
    defer _ = @atomicRmw(i64, &g_children_active, .Sub, 1, .seq_cst);
    const st = fiber.tky_fiber_yield_now(ctx.?);
    if (st != abi.TKY_DONE_OK) {
        out.?.value = abi.tkyUnit();
        return st;
    }
    out.?.value = abi.tkyInt(99);
    return abi.TKY_DONE_OK;
}

fn rightErrAfterSleepFiber(ctx: ?*abi.TkyFiberCtx, _: ?*const abi.TkyEnv, _: ?[*]const abi.TkyVal, _: u32, _: ?[*]const abi.TkyVal, out: ?*abi.TkyOutcome) callconv(.c) c_int {
    _ = @atomicRmw(i64, &g_children_active, .Add, 1, .seq_cst);
    defer _ = @atomicRmw(i64, &g_children_active, .Sub, 1, .seq_cst);
    _ = fiber.tky_clock_sleep_ms(ctx.?, 15);
    const s = string.tky_str_new("boom", 4);
    const fields = [_]abi.TkyVal{s};
    out.?.value = rc.tky_box_new(abi.TKY_OBJ_ERROR, 1, 1, &fields);
    rc.release(s);
    return abi.TKY_DONE_ERR;
}

fn mainCoroZipOkCreate() callconv(.c) ?*abi.TkyCoroFrame {
    const cap = [_]abi.TkyVal{abi.tkyInt(5)};
    const left = rc.tky_closure_new(leftNestedScopeFiber, 1, &cap);
    const right = rc.tky_closure_new(rightOkFiber, 0, null);
    const S = struct {
        const Frame = struct { hdr: abi.TkyCoroFrame, left: abi.TkyVal, right: abi.TkyVal };
        fn r(ctx: ?*abi.TkyFiberCtx, env: ?*const abi.TkyEnv, raw: ?*abi.TkyCoroFrame, rs: c_int, rv: abi.TkyVal, os: ?*c_int, ov: ?*abi.TkyOutcome) callconv(.c) c_int {
            const f: *Frame = @ptrCast(@alignCast(raw.?));
            if (f.hdr.state == 0) {
                return fiber.tky_coro_push_frame(ctx.?, fiber.tky_coro_new_fiber_zip(env, f.left, f.right), 1, &f.hdr);
            }
            std.debug.assert(@atomicLoad(i64, &g_children_active, .seq_cst) == 0);
            @atomicStore(i64, &g_witness_status, rs, .seq_cst);
            rc.release(rv);
            os.?.* = rs;
            ov.?.value = abi.tkyUnit();
            return abi.TKY_CORO_READY;
        }
        fn d(raw: ?*abi.TkyCoroFrame) callconv(.c) void {
            const f: *Frame = @ptrCast(@alignCast(raw.?));
            rc.release(f.left);
            rc.release(f.right);
            rc.tky_coro_free(@ptrCast(f), @sizeOf(Frame));
        }
    };
    const f: *S.Frame = @ptrCast(@alignCast(rc.tky_coro_alloc(@sizeOf(S.Frame)).?));
    f.* = .{ .hdr = .{ .resume_fn = S.r, .drop_fn = S.d }, .left = left, .right = right };
    return &f.hdr;
}

fn mainCoroZipCancelCreate() callconv(.c) ?*abi.TkyCoroFrame {
    const cap = [_]abi.TkyVal{abi.tkyInt(5000)};
    const left = rc.tky_closure_new(leftNestedScopeFiber, 1, &cap);
    const right = rc.tky_closure_new(rightErrAfterSleepFiber, 0, null);
    const S = struct {
        const Frame = struct { hdr: abi.TkyCoroFrame, left: abi.TkyVal, right: abi.TkyVal };
        fn r(ctx: ?*abi.TkyFiberCtx, env: ?*const abi.TkyEnv, raw: ?*abi.TkyCoroFrame, rs: c_int, rv: abi.TkyVal, os: ?*c_int, ov: ?*abi.TkyOutcome) callconv(.c) c_int {
            const f: *Frame = @ptrCast(@alignCast(raw.?));
            if (f.hdr.state == 0) {
                return fiber.tky_coro_push_frame(ctx.?, fiber.tky_coro_new_fiber_zip(env, f.left, f.right), 1, &f.hdr);
            }
            std.debug.assert(@atomicLoad(i64, &g_children_active, .seq_cst) == 0);
            @atomicStore(i64, &g_witness_status, rs, .seq_cst);
            rc.release(rv);
            os.?.* = abi.TKY_DONE_OK;
            ov.?.value = abi.tkyUnit();
            return abi.TKY_CORO_READY;
        }
        fn d(raw: ?*abi.TkyCoroFrame) callconv(.c) void {
            const f: *Frame = @ptrCast(@alignCast(raw.?));
            rc.release(f.left);
            rc.release(f.right);
            rc.tky_coro_free(@ptrCast(f), @sizeOf(Frame));
        }
    };
    const f: *S.Frame = @ptrCast(@alignCast(rc.tky_coro_alloc(@sizeOf(S.Frame)).?));
    f.* = .{ .hdr = .{ .resume_fn = S.r, .drop_fn = S.d }, .left = left, .right = right };
    return &f.hdr;
}

fn mainCoroFiberAllErrPriorityCreate() callconv(.c) ?*abi.TkyCoroFrame {
    const cap = [_]abi.TkyVal{abi.tkyInt(5000)};
    const c0 = rc.tky_closure_new(leftNestedScopeFiber, 1, &cap);
    const c1 = rc.tky_closure_new(rightErrAfterSleepFiber, 0, null);
    const elems = [_]abi.TkyVal{ c0, c1 };
    const arr = collections.tky_array_new(2, &elems);
    rc.release(c0);
    rc.release(c1);
    const S = struct {
        const Frame = struct { hdr: abi.TkyCoroFrame, arr: abi.TkyVal };
        fn r(ctx: ?*abi.TkyFiberCtx, env: ?*const abi.TkyEnv, raw: ?*abi.TkyCoroFrame, rs: c_int, rv: abi.TkyVal, os: ?*c_int, ov: ?*abi.TkyOutcome) callconv(.c) c_int {
            const f: *Frame = @ptrCast(@alignCast(raw.?));
            if (f.hdr.state == 0) {
                return fiber.tky_coro_push_frame(ctx.?, fiber.tky_coro_new_fiber_all_array(env, f.arr), 1, &f.hdr);
            }
            std.debug.assert(@atomicLoad(i64, &g_children_active, .seq_cst) == 0);
            @atomicStore(i64, &g_witness_status, rs, .seq_cst);
            rc.release(rv);
            os.?.* = abi.TKY_DONE_OK;
            ov.?.value = abi.tkyUnit();
            return abi.TKY_CORO_READY;
        }
        fn d(raw: ?*abi.TkyCoroFrame) callconv(.c) void {
            const f: *Frame = @ptrCast(@alignCast(raw.?));
            rc.release(f.arr);
            rc.tky_coro_free(@ptrCast(f), @sizeOf(Frame));
        }
    };
    const f: *S.Frame = @ptrCast(@alignCast(rc.tky_coro_alloc(@sizeOf(S.Frame)).?));
    f.* = .{ .hdr = .{ .resume_fn = S.r, .drop_fn = S.d }, .arr = arr };
    return &f.hdr;
}

fn mainZipOkLifo(ctx: ?*abi.TkyFiberCtx, env: ?*const abi.TkyEnv, out: ?*abi.TkyOutcome) callconv(.c) c_int {
    const cap = [_]abi.TkyVal{abi.tkyInt(5)};
    const left = rc.tky_closure_new(leftNestedScopeFiber, 1, &cap);
    const right = rc.tky_closure_new(rightOkFiber, 0, null);
    var zip_out: abi.TkyOutcome = .{};
    const st = fiber.tky_fiber_zip(ctx.?, env, left, right, &zip_out);
    std.debug.assert(@atomicLoad(i64, &g_children_active, .seq_cst) == 0);
    @atomicStore(i64, &g_witness_status, st, .seq_cst);
    rc.release(zip_out.value);
    rc.release(left);
    rc.release(right);
    out.?.value = abi.tkyUnit();
    return st;
}

test "formal_conformance: zip ok with nested LIFO finalizers" {
    _ = c.pthread_mutex_lock(&g_runtime_mu);
    defer _ = c.pthread_mutex_unlock(&g_runtime_mu);
    lifoReset();
    const base = rc.tky_live_allocations();
    _ = setenv("TKY_WORKERS", "4", 1);
    try std.testing.expectEqual(@as(c_int, 0), fiber.tky_runtime_run_coro(mainCoroZipOkCreate));
    try std.testing.expectEqual(@as(i64, abi.TKY_DONE_OK), @atomicLoad(i64, &g_witness_status, .seq_cst));
    try std.testing.expectEqualSlices(i64, &.{ 2, 1 }, g_lifo_log[0..g_lifo_len]);
    try std.testing.expectEqual(base, rc.tky_live_allocations());
}

test "formal_conformance: tky_runtime_run sync main ABI smoke with nested LIFO finalizers" {
    _ = c.pthread_mutex_lock(&g_runtime_mu);
    defer _ = c.pthread_mutex_unlock(&g_runtime_mu);
    lifoReset();
    const base = rc.tky_live_allocations();
    _ = setenv("TKY_WORKERS", "1", 1);
    try std.testing.expectEqual(@as(c_int, 0), fiber.tky_runtime_run(mainZipOkLifo));
    try std.testing.expectEqual(@as(i64, abi.TKY_DONE_OK), @atomicLoad(i64, &g_witness_status, .seq_cst));
    try std.testing.expectEqualSlices(i64, &.{ 2, 1 }, g_lifo_log[0..g_lifo_len]);
    try std.testing.expectEqual(base, rc.tky_live_allocations());
}

test "formal_conformance: sibling error cancels sleeping fiber and runs LIFO finalizers" {
    _ = c.pthread_mutex_lock(&g_runtime_mu);
    defer _ = c.pthread_mutex_unlock(&g_runtime_mu);
    lifoReset();
    const base = rc.tky_live_allocations();
    _ = setenv("TKY_WORKERS", "4", 1);
    const t0 = fiber.tky_clock_now_ms();
    try std.testing.expectEqual(@as(c_int, 0), fiber.tky_runtime_run_coro(mainCoroZipCancelCreate));
    const elapsed = fiber.tky_clock_now_ms() - t0;
    try std.testing.expectEqual(@as(i64, abi.TKY_DONE_ERR), @atomicLoad(i64, &g_witness_status, .seq_cst));
    try std.testing.expectEqualSlices(i64, &.{ 2, 1 }, g_lifo_log[0..g_lifo_len]);
    try std.testing.expect(elapsed < 2000);
    try std.testing.expectEqual(base, rc.tky_live_allocations());
}

test "formal_conformance: fiber_all prioritizes ERR over CANCELLED" {
    _ = c.pthread_mutex_lock(&g_runtime_mu);
    defer _ = c.pthread_mutex_unlock(&g_runtime_mu);
    lifoReset();
    const base = rc.tky_live_allocations();
    _ = setenv("TKY_WORKERS", "4", 1);
    try std.testing.expectEqual(@as(c_int, 0), fiber.tky_runtime_run_coro(mainCoroFiberAllErrPriorityCreate));
    try std.testing.expectEqual(@as(i64, abi.TKY_DONE_ERR), @atomicLoad(i64, &g_witness_status, .seq_cst));
    try std.testing.expectEqualSlices(i64, &.{ 2, 1 }, g_lifo_log[0..g_lifo_len]);
    try std.testing.expectEqual(base, rc.tky_live_allocations());
}
