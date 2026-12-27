const std = @import("std");
const builtin = @import("builtin");
const abi = @import("abi.zig");

/// Parameterized inline fast paths shared by direct (`root.zig`) and
/// separate-unit (`iface.zig`) `@import("tky_rt")` consumers.
/// Optional bridge dispatchers stay unanalyzed unless referenced by generated code.
pub fn Make(comptime rt: type) type {
    return struct {
        pub const tail_mod: std.builtin.CallModifier =
            if (builtin.zig_backend == .stage2_llvm) .always_tail else .auto;

        pub const TkyFastResult = extern struct {
            tag: u32 = abi.TKY_TAG_UNIT,
            status: u32 = 0,
            payload: u64 = 0,
        };

        pub inline fn statusCode(s: anytype) c_int {
            return switch (@TypeOf(s)) {
                abi.TkyStatus => @intFromEnum(s),
                c_int => s,
                else => @compileError("unexpected status type"),
            };
        }

        pub inline fn fastPack(status: c_int, value: abi.TkyVal) TkyFastResult {
            return .{
                .tag = value.tag,
                .status = @bitCast(status),
                .payload = value.payload.u64_val,
            };
        }

        pub inline fn fastValue(r: TkyFastResult) abi.TkyVal {
            return .{
                .tag = r.tag,
                ._pad = 0,
                .payload = .{ .u64_val = r.payload },
            };
        }

        pub inline fn fastUnpack(r: TkyFastResult, out: *abi.TkyOutcome) c_int {
            out.value = fastValue(r);
            return @bitCast(r.status);
        }

        pub fn retainObjVoid(obj: ?*abi.TkyObjHeader) void {
            const o = obj orelse return;
            const sh = abi.objMeta(o).shared;
            if (sh == abi.SHARED_IMMORTAL) return;
            if (sh == abi.SHARED_LOCAL) {
                o.rc +%= 1;
            } else if (sh == abi.SHARED_ATOMIC) {
                if (comptime builtin.target.cpu.arch.isWasm()) {
                    o.rc +%= 1;
                } else {
                    @branchHint(.unlikely);
                    _ = @atomicRmw(u64, &o.rc, .Add, 1, .monotonic);
                }
            }
        }

        pub fn retainObj(obj: ?*abi.TkyObjHeader) ?*abi.TkyObjHeader {
            retainObjVoid(obj);
            return obj;
        }

        pub fn releaseObj(obj: ?*abi.TkyObjHeader) void {
            const o = obj orelse return;
            const sh = abi.objMeta(o).shared;
            if (sh == abi.SHARED_IMMORTAL) return;
            if (sh == abi.SHARED_LOCAL) {
                o.rc -%= 1;
                if (o.rc == 0) {
                    @branchHint(.unlikely);
                    rt.rc.tky_obj_drop_slow(o);
                }
            } else if (sh == abi.SHARED_ATOMIC) {
                if (comptime builtin.target.cpu.arch.isWasm()) {
                    o.rc -%= 1;
                    if (o.rc == 0) {
                        @branchHint(.unlikely);
                        rt.rc.tky_obj_drop_slow(o);
                    }
                } else {
                    @branchHint(.unlikely);
                    if (@atomicRmw(u64, &o.rc, .Sub, 1, .acq_rel) == 1) {
                        rt.rc.tky_obj_drop_slow(o);
                    }
                }
            }
        }

        // Outlined cold/size helpers for ReleaseSmall / Wasm32 code size.
        pub noinline fn retainObjVoidOut(obj: ?*abi.TkyObjHeader) void {
            retainObjVoid(obj);
        }

        pub noinline fn releaseObjOut(obj: ?*abi.TkyObjHeader) void {
            releaseObj(obj);
        }

        pub noinline fn retainValOut(v: abi.TkyVal) abi.TkyVal {
            return retain(v);
        }

        pub noinline fn releaseValOut(v: abi.TkyVal) void {
            release(v);
        }

        pub noinline fn dropValsSlice(vals: []abi.TkyVal) void {
            for (vals) |v| release(v);
        }

        // ---- Phase O2-A Unboxed Option Int (16 B) ----

        pub const TkyOptI64 = extern struct {
            val: i64 = 0,
            is_some: u8 = 0,
            _pad: [7]u8 = @splat(0),
        };

        comptime {
            std.debug.assert(@sizeOf(TkyOptI64) == 16);
        }

        pub inline fn optI64None() TkyOptI64 {
            return .{};
        }

        pub inline fn optI64Some(x: i64) TkyOptI64 {
            return .{ .val = x, .is_some = 1 };
        }

        pub fn optI64ToObj(o: TkyOptI64) *abi.TkyObjHeader {
            if (o.is_some == 0) return rt.rc.tky_adt_unit_obj(0);
            const field = abi.tkyInt(o.val);
            return rt.rc.tky_box_new_obj(abi.TKY_OBJ_ADT, 1, 1, @ptrCast(&field));
        }

        pub fn optI64ToVal(o: TkyOptI64) abi.TkyVal {
            return abi.tkyObj(optI64ToObj(o));
        }

        pub fn optI64FromObj(obj: ?*const abi.TkyObjHeader) TkyOptI64 {
            const o = obj orelse return optI64None();
            if (o.kind == abi.TKY_OBJ_ADT and o.tag == 1) {
                const b: *const abi.TkyBox = @ptrCast(@alignCast(o));
                if (b.len >= 1) {
                    const f = b.fieldsConstPtr()[0];
                    if (f.tag == abi.TKY_TAG_INT) return optI64Some(f.payload.i64_val);
                }
            }
            return optI64None();
        }

        pub fn optI64FromVal(v: abi.TkyVal) TkyOptI64 {
            if (v.tag == abi.TKY_TAG_OBJ) return optI64FromObj(v.payload.obj);
            return optI64None();
        }

        pub fn optI64Eq(a: TkyOptI64, b: TkyOptI64) bool {
            if (a.is_some != b.is_some) return false;
            return a.is_some == 0 or a.val == b.val;
        }

        // ---- Phase O2-B Coroutine Re-exports ----

        pub const TkyCoroPoll = abi.TkyCoroPoll;
        pub const TkyCoroFrame = abi.TkyCoroFrame;
        pub const TkyCoroPollFn = abi.TkyCoroPollFn;
        pub const TkyCoroDropFn = abi.TkyCoroDropFn;
        pub const TkyCoroClosureCreateFn = abi.TkyCoroClosureCreateFn;
        pub const TKY_CTX_FLAG_STACKLESS = abi.TKY_CTX_FLAG_STACKLESS;
        pub const TKY_CLOS_FLAG_NONE = abi.TKY_CLOS_FLAG_NONE;
        pub const TKY_CLOS_FLAG_NEEDS_STACKFUL = abi.TKY_CLOS_FLAG_NEEDS_STACKFUL;
        pub const TKY_CLOS_FLAG_SYNC_SAFE = abi.TKY_CLOS_FLAG_SYNC_SAFE;

        pub inline fn ctxIsStackless(ctx: *const abi.TkyFiberCtx) bool {
            return abi.ctxIsStackless(ctx);
        }

        pub inline fn coroAlloc(size: usize) ?*anyopaque {
            return rt.rc.tky_coro_alloc(size);
        }

        pub inline fn coroFree(ptr: ?*anyopaque, size: usize) void {
            rt.rc.tky_coro_free(ptr, size);
        }

        // ---- Phase O2-A Flat I64 / F64 Array Helpers ----

        pub inline fn arrayDataI64(vec: *const abi.TkyVec) [*]i64 {
            return @ptrCast(@alignCast(vec.data.?));
        }

        pub inline fn arrayDataF64(vec: *const abi.TkyVec) [*]f64 {
            return @ptrCast(@alignCast(vec.data.?));
        }

        pub fn arrayGetI64FlatObjUnchecked(obj: ?*const abi.TkyObjHeader, idx: i64) i64 {
            const v: *const abi.TkyVec = @ptrCast(@alignCast(obj.?));
            const ui: usize = @intCast(idx);
            if (v.hdr.tag == abi.TKY_ARRAY_LAYOUT_I64) return arrayDataI64(v)[ui];
            return v.data.?[ui].payload.i64_val;
        }

        pub fn arrayGetF64FlatObjUnchecked(obj: ?*const abi.TkyObjHeader, idx: i64) f64 {
            const v: *const abi.TkyVec = @ptrCast(@alignCast(obj.?));
            const ui: usize = @intCast(idx);
            if (v.hdr.tag == abi.TKY_ARRAY_LAYOUT_F64) return arrayDataF64(v)[ui];
            return v.data.?[ui].payload.f64_val;
        }

        pub fn arrayUnsafeGetI64FlatObj(obj: ?*const abi.TkyObjHeader, idx: i64) i64 {
            const o = obj orelse rt.rc.tky_bounds_trap("Array", idx, 0);
            const v: *const abi.TkyVec = @ptrCast(@alignCast(o));
            if (idx < 0 or @as(u64, @bitCast(idx)) >= @as(u64, v.len)) {
                rt.rc.tky_bounds_trap("Array", idx, @intCast(v.len));
            }
            return arrayGetI64FlatObjUnchecked(o, idx);
        }

        pub fn arrayUnsafeGetF64FlatObj(obj: ?*const abi.TkyObjHeader, idx: i64) f64 {
            const o = obj orelse rt.rc.tky_bounds_trap("Array", idx, 0);
            const v: *const abi.TkyVec = @ptrCast(@alignCast(o));
            if (idx < 0 or @as(u64, @bitCast(idx)) >= @as(u64, v.len)) {
                rt.rc.tky_bounds_trap("Array", idx, @intCast(v.len));
            }
            return arrayGetF64FlatObjUnchecked(o, idx);
        }

        pub fn arrayGetOrI64FlatObj(obj: ?*const abi.TkyObjHeader, idx: i64, def_val: i64) i64 {
            const o = obj orelse return def_val;
            const v: *const abi.TkyVec = @ptrCast(@alignCast(o));
            if (idx < 0 or @as(u64, @bitCast(idx)) >= @as(u64, v.len)) return def_val;
            return arrayGetI64FlatObjUnchecked(o, idx);
        }

        pub fn arrayGetOrF64FlatObj(obj: ?*const abi.TkyObjHeader, idx: i64, def_val: f64) f64 {
            const o = obj orelse return def_val;
            const v: *const abi.TkyVec = @ptrCast(@alignCast(o));
            if (idx < 0 or @as(u64, @bitCast(idx)) >= @as(u64, v.len)) return def_val;
            return arrayGetF64FlatObjUnchecked(o, idx);
        }

        pub fn mutArrayPushI64FlatObj(obj: ?*abi.TkyObjHeader, val: i64) void {
            const vec: *abi.TkyVec = @ptrCast(@alignCast(obj.?));
            if (vec.hdr.tag == abi.TKY_ARRAY_LAYOUT_I64 and vec.len < vec.cap) {
                arrayDataI64(vec)[vec.len] = val;
                vec.len += 1;
            } else {
                @branchHint(.unlikely);
                rt.collections.tky_mut_array_push_i64_slow(vec, val);
            }
        }

        pub fn mutArrayPushF64FlatObj(obj: ?*abi.TkyObjHeader, val: f64) void {
            const vec: *abi.TkyVec = @ptrCast(@alignCast(obj.?));
            if (vec.hdr.tag == abi.TKY_ARRAY_LAYOUT_F64 and vec.len < vec.cap) {
                arrayDataF64(vec)[vec.len] = val;
                vec.len += 1;
            } else {
                @branchHint(.unlikely);
                rt.collections.tky_mut_array_push_f64_slow(vec, val);
            }
        }

        pub fn mutArraySetI64FlatObjUnchecked(obj: ?*abi.TkyObjHeader, idx: i64, val: i64) void {
            const vec: *abi.TkyVec = @ptrCast(@alignCast(obj.?));
            const ui: usize = @intCast(idx);
            if (vec.hdr.tag == abi.TKY_ARRAY_LAYOUT_I64) {
                arrayDataI64(vec)[ui] = val;
            } else {
                const old = vec.data.?[ui];
                vec.data.?[ui] = abi.tkyInt(val);
                if (old.tag == abi.TKY_TAG_OBJ) releaseObj(old.payload.obj);
            }
        }

        pub fn mutArraySetF64FlatObjUnchecked(obj: ?*abi.TkyObjHeader, idx: i64, val: f64) void {
            const vec: *abi.TkyVec = @ptrCast(@alignCast(obj.?));
            const ui: usize = @intCast(idx);
            if (vec.hdr.tag == abi.TKY_ARRAY_LAYOUT_F64) {
                arrayDataF64(vec)[ui] = val;
            } else {
                const old = vec.data.?[ui];
                vec.data.?[ui] = abi.tkyF64(val);
                if (old.tag == abi.TKY_TAG_OBJ) releaseObj(old.payload.obj);
            }
        }

        pub fn isUniqueObj(obj: ?*const abi.TkyObjHeader) bool {
            const o = obj orelse return false;
            const sh = abi.objMeta(o).shared;
            if (sh == abi.SHARED_LOCAL) return o.rc == 1;
            if (sh == abi.SHARED_ATOMIC) {
                if (comptime builtin.target.cpu.arch.isWasm()) {
                    return o.rc == 1;
                } else {
                    @branchHint(.unlikely);
                    return @atomicLoad(u64, @constCast(&o.rc), .acquire) == 1;
                }
            }
            return false;
        }

        pub fn retain(v: abi.TkyVal) abi.TkyVal {
            if (v.tag == abi.TKY_TAG_OBJ) _ = retainObj(v.payload.obj);
            return v;
        }

        pub fn release(v: abi.TkyVal) void {
            if (v.tag == abi.TKY_TAG_OBJ) releaseObj(v.payload.obj);
        }

        // Non-inline cleanup helpers prevent Zig sema backwards-branch quota overflow
        // when releasing many locals from a single function's defer block; LLVM still inlines them.
        pub fn releaseVal(v: abi.TkyVal) void {
            release(v);
        }

        pub fn releaseObjVal(obj: ?*abi.TkyObjHeader) void {
            releaseObj(obj);
        }

        pub const empty_env: abi.TkyEnv = .{};

        pub inline fn envPtr(env: ?*const abi.TkyEnv) *const abi.TkyEnv {
            return env orelse &empty_env;
        }

        pub fn isUnique(v: abi.TkyVal) bool {
            if (v.tag == abi.TKY_TAG_OBJ) return isUniqueObj(v.payload.obj);
            return false;
        }

        pub inline fn safepointInline(ctx: *abi.TkyFiberCtx) c_int {
            ctx.fuel -%= 1;
            if (ctx.fuel <= 0) {
                @branchHint(.unlikely);
                return statusCode(rt.fiber.tky_safepoint_slow(ctx));
            }
            return abi.TKY_DONE_OK;
        }

        // ---- Checked & Nonzero Integer Division / Modulo ----

        pub fn divI64Checked(a: i64, b: i64) i64 {
            if (b == 0) {
                @branchHint(.unlikely);
                rt.rc.tky_div_zero_trap();
            }
            if (a == std.math.minInt(i64) and b == -1) {
                @branchHint(.unlikely);
                return std.math.minInt(i64);
            }
            return @divTrunc(a, b);
        }

        pub fn modI64Checked(a: i64, b: i64) i64 {
            if (b == 0) {
                @branchHint(.unlikely);
                rt.rc.tky_div_zero_trap();
            }
            if (a == std.math.minInt(i64) and b == -1) {
                @branchHint(.unlikely);
                return 0;
            }
            return @rem(a, b);
        }

        pub fn divI64Nonzero(a: i64, b: i64) i64 {
            if (a == std.math.minInt(i64) and b == -1) {
                @branchHint(.unlikely);
                return std.math.minInt(i64);
            }
            return @divTrunc(a, b);
        }

        pub fn modI64Nonzero(a: i64, b: i64) i64 {
            if (a == std.math.minInt(i64) and b == -1) {
                @branchHint(.unlikely);
                return 0;
            }
            return @rem(a, b);
        }

        pub fn divSignedChecked(comptime T: type, a: T, b: T) T {
            if (b == 0) {
                @branchHint(.unlikely);
                rt.rc.tky_div_zero_trap();
            }
            if (a == std.math.minInt(T) and b == -1) {
                @branchHint(.unlikely);
                return std.math.minInt(T);
            }
            return @divTrunc(a, b);
        }

        pub fn modSignedChecked(comptime T: type, a: T, b: T) T {
            if (b == 0) {
                @branchHint(.unlikely);
                rt.rc.tky_div_zero_trap();
            }
            if (a == std.math.minInt(T) and b == -1) {
                @branchHint(.unlikely);
                return 0;
            }
            return @rem(a, b);
        }

        pub fn divUnsignedChecked(comptime T: type, a: T, b: T) T {
            if (b == 0) {
                @branchHint(.unlikely);
                rt.rc.tky_div_zero_trap();
            }
            return @divTrunc(a, b);
        }

        pub fn modUnsignedChecked(comptime T: type, a: T, b: T) T {
            if (b == 0) {
                @branchHint(.unlikely);
                rt.rc.tky_div_zero_trap();
            }
            return @rem(a, b);
        }

        // ---- Inline IEEE 754 Math (exact parity with string.zig) ----

        pub inline fn f64Sqrt(x: f64) f64 {
            return @sqrt(x);
        }
        pub inline fn f64Floor(x: f64) f64 {
            return @floor(x);
        }
        pub inline fn f64Ceil(x: f64) f64 {
            return @ceil(x);
        }
        pub inline fn f64Round(x: f64) f64 {
            return @round(x);
        }
        pub inline fn f64Trunc(x: f64) f64 {
            return @trunc(x);
        }
        pub inline fn f64Abs(x: f64) f64 {
            return @abs(x);
        }
        pub inline fn f64IsNan(x: f64) bool {
            return std.math.isNan(x);
        }
        pub inline fn f64IsInf(x: f64) bool {
            return std.math.isInf(x);
        }
        pub inline fn f64IsFinite(x: f64) bool {
            return std.math.isFinite(x);
        }
        pub inline fn f64Min(a: f64, b: f64) f64 {
            if (std.math.isNan(a) or std.math.isNan(b)) return std.math.nan(f64);
            if (a == 0.0 and b == 0.0) {
                return if (((abi.f64ToBits(a) | abi.f64ToBits(b)) >> 63) != 0) -0.0 else 0.0;
            }
            return if (a < b) a else b;
        }
        pub inline fn f64Max(a: f64, b: f64) f64 {
            if (std.math.isNan(a) or std.math.isNan(b)) return std.math.nan(f64);
            if (a == 0.0 and b == 0.0) {
                return if (((abi.f64ToBits(a) & abi.f64ToBits(b)) >> 63) != 0) -0.0 else 0.0;
            }
            return if (a > b) a else b;
        }

        pub inline fn f32Sqrt(x: f32) f32 {
            return @sqrt(x);
        }
        pub inline fn f32Floor(x: f32) f32 {
            return @floor(x);
        }
        pub inline fn f32Ceil(x: f32) f32 {
            return @ceil(x);
        }
        pub inline fn f32Round(x: f32) f32 {
            return @round(x);
        }
        pub inline fn f32Trunc(x: f32) f32 {
            return @trunc(x);
        }
        pub inline fn f32Abs(x: f32) f32 {
            return @abs(x);
        }
        pub inline fn f32IsNan(x: f32) bool {
            return std.math.isNan(x);
        }
        pub inline fn f32IsInf(x: f32) bool {
            return std.math.isInf(x);
        }
        pub inline fn f32IsFinite(x: f32) bool {
            return std.math.isFinite(x);
        }
        pub inline fn f32Min(a: f32, b: f32) f32 {
            if (std.math.isNan(a) or std.math.isNan(b)) return std.math.nan(f32);
            if (a == 0.0 and b == 0.0) {
                return if (((abi.f32ToBits(a) | abi.f32ToBits(b)) >> 31) != 0) -0.0 else 0.0;
            }
            return if (a < b) a else b;
        }
        pub inline fn f32Max(a: f32, b: f32) f32 {
            if (std.math.isNan(a) or std.math.isNan(b)) return std.math.nan(f32);
            if (a == 0.0 and b == 0.0) {
                return if (((abi.f32ToBits(a) & abi.f32ToBits(b)) >> 31) != 0) -0.0 else 0.0;
            }
            return if (a > b) a else b;
        }

        // ---- Box / String / Slab / List / Array / MutableArray / MutableBuffer ----

        pub fn boxTagObj(obj: ?*const abi.TkyObjHeader) u32 {
            return if (obj) |o| o.tag else 0;
        }

        pub fn boxTag(v: abi.TkyVal) u32 {
            if (v.tag == abi.TKY_TAG_OBJ) {
                if (v.payload.obj) |o| return o.tag;
            }
            return 0;
        }

        pub fn boxGetObj(obj: ?*const abi.TkyObjHeader, idx: u32) abi.TkyVal {
            const o = obj orelse {
                @branchHint(.unlikely);
                return abi.tkyUnit();
            };
            const b: *const abi.TkyBox = @ptrCast(@alignCast(o));
            if (idx >= b.len) {
                @branchHint(.unlikely);
                return abi.tkyUnit();
            }
            return retain(b.fieldsConstPtr()[idx]);
        }

        pub fn boxGetI64Obj(obj: ?*const abi.TkyObjHeader, idx: u32) i64 {
            const b: *const abi.TkyBox = @ptrCast(@alignCast(obj.?));
            return b.fieldsConstPtr()[idx].payload.i64_val;
        }

        pub fn boxGetHdrObj(obj: ?*const abi.TkyObjHeader, idx: u32) ?*abi.TkyObjHeader {
            const o = obj orelse {
                @branchHint(.unlikely);
                return null;
            };
            const b: *const abi.TkyBox = @ptrCast(@alignCast(o));
            if (idx >= b.len) {
                @branchHint(.unlikely);
                return null;
            }
            return retainObj(b.fieldsConstPtr()[idx].payload.obj);
        }

        pub fn boxGet(v: abi.TkyVal, idx: u32) abi.TkyVal {
            return if (v.tag == abi.TKY_TAG_OBJ) boxGetObj(v.payload.obj, idx) else abi.tkyUnit();
        }

        pub fn strLenObj(obj: ?*const abi.TkyObjHeader) i64 {
            const o = obj orelse return 0;
            const s: *const abi.TkyString = @ptrCast(@alignCast(o));
            return @intCast(s.len);
        }

        pub fn strLen(v: abi.TkyVal) i64 {
            return if (v.tag == abi.TKY_TAG_OBJ) strLenObj(v.payload.obj) else 0;
        }

        pub fn strByteAtObjUnchecked(obj: ?*const abi.TkyObjHeader, idx: i64) i64 {
            const s: *const abi.TkyString = @ptrCast(@alignCast(obj.?));
            return @intCast(s.dataConstPtr()[@intCast(idx)]);
        }

        pub fn strByteAtUnchecked(v: abi.TkyVal, idx: i64) i64 {
            return strByteAtObjUnchecked(v.payload.obj, idx);
        }

        pub fn strByteAtOrObj(obj: ?*const abi.TkyObjHeader, idx: i64, def_val: i64) i64 {
            const o = obj orelse {
                @branchHint(.unlikely);
                return def_val;
            };
            if (o.kind != abi.TKY_OBJ_STRING) {
                @branchHint(.unlikely);
                return def_val;
            }
            const s: *const abi.TkyString = @ptrCast(@alignCast(o));
            if (idx < 0 or @as(u64, @bitCast(idx)) >= @as(u64, s.len)) {
                @branchHint(.unlikely);
                return def_val;
            }
            return @intCast(s.dataConstPtr()[@intCast(idx)]);
        }

        pub fn strByteAtOr(v: abi.TkyVal, idx: i64, def_val: i64) i64 {
            if (v.tag != abi.TKY_TAG_OBJ) {
                @branchHint(.unlikely);
                return def_val;
            }
            return strByteAtOrObj(v.payload.obj, idx, def_val);
        }

        pub fn strUnsafeByteAtObj(obj: ?*const abi.TkyObjHeader, idx: i64) i64 {
            const o = obj orelse {
                @branchHint(.unlikely);
                rt.rc.tky_bounds_trap("String", idx, 0);
            };
            if (o.kind != abi.TKY_OBJ_STRING) {
                @branchHint(.unlikely);
                rt.rc.tky_bounds_trap("String", idx, 0);
            }
            const s: *const abi.TkyString = @ptrCast(@alignCast(o));
            if (idx < 0 or @as(u64, @bitCast(idx)) >= @as(u64, s.len)) {
                @branchHint(.unlikely);
                rt.rc.tky_bounds_trap("String", idx, @intCast(s.len));
            }
            return @intCast(s.dataConstPtr()[@intCast(idx)]);
        }

        pub fn strUnsafeByteAt(v: abi.TkyVal, idx: i64) i64 {
            if (v.tag != abi.TKY_TAG_OBJ) {
                @branchHint(.unlikely);
                rt.rc.tky_bounds_trap("String", idx, 0);
            }
            return strUnsafeByteAtObj(v.payload.obj, idx);
        }

        pub fn strEqLit(v: abi.TkyVal, comptime lit: []const u8) bool {
            const s = abi.tkyValAsString(v) orelse return false;
            if (s.len != lit.len) return false;
            return std.mem.eql(u8, s.dataConstPtr()[0..lit.len], lit);
        }

        pub fn slabLenObj(obj: ?*const abi.TkyObjHeader) i64 {
            const s: *const abi.TkySlab = @ptrCast(@alignCast(obj.?));
            return @intCast(s.len);
        }

        pub fn slabLen(v: abi.TkyVal) i64 {
            return slabLenObj(v.payload.obj);
        }

        pub fn slabGetObjUnchecked(obj: ?*const abi.TkyObjHeader, idx: i64) i64 {
            const s: *const abi.TkySlab = @ptrCast(@alignCast(obj.?));
            if (s.elem_size != @sizeOf(i64)) {
                @branchHint(.unlikely);
                rt.rc.tky_bounds_trap("Slab", idx, 0);
            }
            return s.dataConstPtr()[@intCast(idx)];
        }

        pub fn slabGetUnchecked(v: abi.TkyVal, idx: i64) i64 {
            return slabGetObjUnchecked(v.payload.obj, idx);
        }

        pub fn slabGetOrObj(obj: ?*const abi.TkyObjHeader, idx: i64, def_val: i64) i64 {
            const o = obj orelse {
                @branchHint(.unlikely);
                return def_val;
            };
            if (o.kind != abi.TKY_OBJ_SLAB) {
                @branchHint(.unlikely);
                return def_val;
            }
            const s: *const abi.TkySlab = @ptrCast(@alignCast(o));
            if (idx < 0 or s.elem_size != @sizeOf(i64) or @as(u64, @bitCast(idx)) >= s.len) {
                @branchHint(.unlikely);
                return def_val;
            }
            return s.dataConstPtr()[@intCast(idx)];
        }

        pub fn slabGetOr(v: abi.TkyVal, idx: i64, def_val: i64) i64 {
            if (v.tag != abi.TKY_TAG_OBJ) {
                @branchHint(.unlikely);
                return def_val;
            }
            return slabGetOrObj(v.payload.obj, idx, def_val);
        }

        pub fn slabUnsafeGetObj(obj: ?*const abi.TkyObjHeader, idx: i64) i64 {
            const o = obj orelse {
                @branchHint(.unlikely);
                rt.rc.tky_bounds_trap("Slab", idx, 0);
            };
            if (o.kind != abi.TKY_OBJ_SLAB) {
                @branchHint(.unlikely);
                rt.rc.tky_bounds_trap("Slab", idx, 0);
            }
            const s: *const abi.TkySlab = @ptrCast(@alignCast(o));
            if (s.elem_size != @sizeOf(i64)) {
                @branchHint(.unlikely);
                rt.rc.tky_bounds_trap("Slab", idx, 0);
            }
            if (@as(u64, @bitCast(idx)) >= s.len) {
                @branchHint(.unlikely);
                rt.rc.tky_bounds_trap("Slab", idx, @intCast(s.len));
            }
            return s.dataConstPtr()[@intCast(idx)];
        }

        pub fn slabUnsafeGet(v: abi.TkyVal, idx: i64) i64 {
            if (v.tag != abi.TKY_TAG_OBJ) {
                @branchHint(.unlikely);
                rt.rc.tky_bounds_trap("Slab", idx, 0);
            }
            return slabUnsafeGetObj(v.payload.obj, idx);
        }

        pub fn listGetObjUnchecked(obj: ?*const abi.TkyObjHeader, idx: i64) abi.TkyVal {
            const b: *const abi.TkyBox = @ptrCast(@alignCast(obj.?));
            return retain(b.fieldsConstPtr()[@intCast(idx)]);
        }

        pub fn listGetUnchecked(v: abi.TkyVal, idx: i64) abi.TkyVal {
            return listGetObjUnchecked(v.payload.obj, idx);
        }

        pub fn arrayLenObj(obj: ?*const abi.TkyObjHeader) i64 {
            const v: *const abi.TkyVec = @ptrCast(@alignCast(obj.?));
            return @intCast(v.len);
        }

        pub fn arrayLen(v: abi.TkyVal) i64 {
            return arrayLenObj(v.payload.obj);
        }

        pub fn arrayGetObjUnchecked(obj: ?*const abi.TkyObjHeader, idx: i64) abi.TkyVal {
            const v: *const abi.TkyVec = @ptrCast(@alignCast(obj.?));
            const ui: usize = @intCast(idx);
            if (v.hdr.tag == abi.TKY_ARRAY_LAYOUT_I64) return abi.tkyInt(arrayDataI64(v)[ui]);
            if (v.hdr.tag == abi.TKY_ARRAY_LAYOUT_F64) return abi.tkyF64(arrayDataF64(v)[ui]);
            return retain(v.data.?[ui]);
        }

        pub fn arrayGetI64ObjUnchecked(obj: ?*const abi.TkyObjHeader, idx: i64) i64 {
            const v: *const abi.TkyVec = @ptrCast(@alignCast(obj.?));
            const ui: usize = @intCast(idx);
            if (v.hdr.tag == abi.TKY_ARRAY_LAYOUT_I64) return arrayDataI64(v)[ui];
            return v.data.?[ui].payload.i64_val;
        }

        pub fn arrayGetUnchecked(v: abi.TkyVal, idx: i64) abi.TkyVal {
            return arrayGetObjUnchecked(v.payload.obj, idx);
        }

        pub fn arrayGetOrObj(obj: ?*const abi.TkyObjHeader, idx: i64, def_val: abi.TkyVal) abi.TkyVal {
            const o = obj orelse {
                @branchHint(.unlikely);
                return retain(def_val);
            };
            if (o.kind != abi.TKY_OBJ_ARRAY) {
                @branchHint(.unlikely);
                return retain(def_val);
            }
            const vec: *const abi.TkyVec = @ptrCast(@alignCast(o));
            if (idx < 0 or @as(u64, @bitCast(idx)) >= @as(u64, vec.len)) {
                @branchHint(.unlikely);
                return retain(def_val);
            }
            return arrayGetObjUnchecked(o, idx);
        }

        pub fn arrayGetOrI64Obj(obj: ?*const abi.TkyObjHeader, idx: i64, def_val: i64) i64 {
            const o = obj orelse {
                @branchHint(.unlikely);
                return def_val;
            };
            if (o.kind != abi.TKY_OBJ_ARRAY) {
                @branchHint(.unlikely);
                return def_val;
            }
            const vec: *const abi.TkyVec = @ptrCast(@alignCast(o));
            if (idx < 0 or @as(u64, @bitCast(idx)) >= @as(u64, vec.len)) {
                @branchHint(.unlikely);
                return def_val;
            }
            return arrayGetI64ObjUnchecked(o, idx);
        }

        pub fn arrayGetOr(v: abi.TkyVal, idx: i64, def_val: abi.TkyVal) abi.TkyVal {
            if (v.tag != abi.TKY_TAG_OBJ) {
                @branchHint(.unlikely);
                return retain(def_val);
            }
            return arrayGetOrObj(v.payload.obj, idx, def_val);
        }

        pub fn arrayUnsafeGetObj(obj: ?*const abi.TkyObjHeader, idx: i64) abi.TkyVal {
            const o = obj orelse {
                @branchHint(.unlikely);
                rt.rc.tky_bounds_trap("Array", idx, 0);
            };
            if (o.kind != abi.TKY_OBJ_ARRAY) {
                @branchHint(.unlikely);
                rt.rc.tky_bounds_trap("Array", idx, 0);
            }
            const vec: *const abi.TkyVec = @ptrCast(@alignCast(o));
            if (idx < 0 or @as(u64, @bitCast(idx)) >= @as(u64, vec.len)) {
                @branchHint(.unlikely);
                rt.rc.tky_bounds_trap("Array", idx, @intCast(vec.len));
            }
            return arrayGetObjUnchecked(o, idx);
        }

        pub fn arrayUnsafeGetI64Obj(obj: ?*const abi.TkyObjHeader, idx: i64) i64 {
            const o = obj orelse {
                @branchHint(.unlikely);
                rt.rc.tky_bounds_trap("Array", idx, 0);
            };
            if (o.kind != abi.TKY_OBJ_ARRAY) {
                @branchHint(.unlikely);
                rt.rc.tky_bounds_trap("Array", idx, 0);
            }
            const vec: *const abi.TkyVec = @ptrCast(@alignCast(o));
            if (idx < 0 or @as(u64, @bitCast(idx)) >= @as(u64, vec.len)) {
                @branchHint(.unlikely);
                rt.rc.tky_bounds_trap("Array", idx, @intCast(vec.len));
            }
            return arrayGetI64ObjUnchecked(o, idx);
        }

        pub fn arrayUnsafeGet(v: abi.TkyVal, idx: i64) abi.TkyVal {
            if (v.tag != abi.TKY_TAG_OBJ) {
                @branchHint(.unlikely);
                rt.rc.tky_bounds_trap("Array", idx, 0);
            }
            return arrayUnsafeGetObj(v.payload.obj, idx);
        }

        pub fn mutArrayLenObj(obj: ?*const abi.TkyObjHeader) i64 {
            return arrayLenObj(obj);
        }
        pub fn mutArrayLen(v: abi.TkyVal) i64 {
            return arrayLenObj(v.payload.obj);
        }
        pub fn mutArrayGetObjUnchecked(obj: ?*const abi.TkyObjHeader, idx: i64) abi.TkyVal {
            return arrayGetObjUnchecked(obj, idx);
        }
        pub fn mutArrayGetI64ObjUnchecked(obj: ?*const abi.TkyObjHeader, idx: i64) i64 {
            return arrayGetI64ObjUnchecked(obj, idx);
        }
        pub fn mutArrayGetUnchecked(v: abi.TkyVal, idx: i64) abi.TkyVal {
            return arrayGetObjUnchecked(v.payload.obj, idx);
        }

        pub fn mutArraySetObjUnchecked(obj: ?*abi.TkyObjHeader, idx: i64, val: abi.TkyVal) void {
            const o = obj.?;
            const vec: *abi.TkyVec = @ptrCast(@alignCast(o));
            if (vec.hdr.tag != abi.TKY_ARRAY_LAYOUT_VAL) {
                @branchHint(.unlikely);
                rt.collections.tky_mut_array_unsafe_set(abi.tkyObj(o), idx, val);
                return;
            }
            if (val.tag == abi.TKY_TAG_OBJ and abi.objMeta(o).shared != abi.SHARED_LOCAL) {
                @branchHint(.unlikely);
                rt.rc.tky_promote_shared_val(val);
            }
            const nv = retain(val);
            const ui: usize = @intCast(idx);
            release(vec.data.?[ui]);
            vec.data.?[ui] = nv;
        }

        pub fn mutArraySetI64ObjUnchecked(obj: ?*abi.TkyObjHeader, idx: i64, val: i64) void {
            mutArraySetI64FlatObjUnchecked(obj, idx, val);
        }

        pub fn mutArraySetUnchecked(v: abi.TkyVal, idx: i64, val: abi.TkyVal) void {
            mutArraySetObjUnchecked(v.payload.obj, idx, val);
        }

        pub fn mutArrayPushObj(obj: ?*abi.TkyObjHeader, val: abi.TkyVal) void {
            const o = obj.?;
            const vec: *abi.TkyVec = @ptrCast(@alignCast(o));
            const len = vec.len;
            if (vec.hdr.tag == abi.TKY_ARRAY_LAYOUT_VAL and len < vec.cap and (val.tag != abi.TKY_TAG_OBJ or abi.objMeta(o).shared == abi.SHARED_LOCAL)) {
                vec.data.?[len] = retain(val);
                vec.len = len + 1;
            } else {
                @branchHint(.unlikely);
                rt.collections.tky_mut_array_push_slow(vec, val);
            }
        }

        pub fn mutArrayPushI64Obj(obj: ?*abi.TkyObjHeader, val: i64) void {
            mutArrayPushI64FlatObj(obj, val);
        }

        pub fn mutArrayPush(v: abi.TkyVal, val: abi.TkyVal) void {
            mutArrayPushObj(v.payload.obj, val);
        }

        pub fn mutArrayGetOrObj(obj: ?*const abi.TkyObjHeader, idx: i64, def_val: abi.TkyVal) abi.TkyVal {
            const o = obj orelse {
                @branchHint(.unlikely);
                return retain(def_val);
            };
            if (o.kind != abi.TKY_OBJ_MUT_ARRAY) {
                @branchHint(.unlikely);
                return retain(def_val);
            }
            const vec: *const abi.TkyVec = @ptrCast(@alignCast(o));
            if (idx < 0 or @as(u64, @bitCast(idx)) >= @as(u64, vec.len)) {
                @branchHint(.unlikely);
                return retain(def_val);
            }
            return arrayGetObjUnchecked(o, idx);
        }

        pub fn mutArrayGetOrI64Obj(obj: ?*const abi.TkyObjHeader, idx: i64, def_val: i64) i64 {
            const o = obj orelse {
                @branchHint(.unlikely);
                return def_val;
            };
            if (o.kind != abi.TKY_OBJ_MUT_ARRAY) {
                @branchHint(.unlikely);
                return def_val;
            }
            const vec: *const abi.TkyVec = @ptrCast(@alignCast(o));
            if (idx < 0 or @as(u64, @bitCast(idx)) >= @as(u64, vec.len)) {
                @branchHint(.unlikely);
                return def_val;
            }
            return arrayGetI64ObjUnchecked(o, idx);
        }

        pub fn mutArrayGetOr(v: abi.TkyVal, idx: i64, def_val: abi.TkyVal) abi.TkyVal {
            if (v.tag != abi.TKY_TAG_OBJ) {
                @branchHint(.unlikely);
                return retain(def_val);
            }
            return mutArrayGetOrObj(v.payload.obj, idx, def_val);
        }

        pub fn mutArrayUnsafeGetObj(obj: ?*const abi.TkyObjHeader, idx: i64) abi.TkyVal {
            const o = obj orelse {
                @branchHint(.unlikely);
                rt.rc.tky_bounds_trap("MutableArray", idx, 0);
            };
            if (o.kind != abi.TKY_OBJ_MUT_ARRAY) {
                @branchHint(.unlikely);
                rt.rc.tky_bounds_trap("MutableArray", idx, 0);
            }
            const vec: *const abi.TkyVec = @ptrCast(@alignCast(o));
            if (idx < 0 or @as(u64, @bitCast(idx)) >= @as(u64, vec.len)) {
                @branchHint(.unlikely);
                rt.rc.tky_bounds_trap("MutableArray", idx, @intCast(vec.len));
            }
            return arrayGetObjUnchecked(o, idx);
        }

        pub fn mutArrayUnsafeGetI64Obj(obj: ?*const abi.TkyObjHeader, idx: i64) i64 {
            const o = obj orelse {
                @branchHint(.unlikely);
                rt.rc.tky_bounds_trap("MutableArray", idx, 0);
            };
            if (o.kind != abi.TKY_OBJ_MUT_ARRAY) {
                @branchHint(.unlikely);
                rt.rc.tky_bounds_trap("MutableArray", idx, 0);
            }
            const vec: *const abi.TkyVec = @ptrCast(@alignCast(o));
            if (idx < 0 or @as(u64, @bitCast(idx)) >= @as(u64, vec.len)) {
                @branchHint(.unlikely);
                rt.rc.tky_bounds_trap("MutableArray", idx, @intCast(vec.len));
            }
            return arrayGetI64ObjUnchecked(o, idx);
        }

        pub fn mutArrayUnsafeGet(v: abi.TkyVal, idx: i64) abi.TkyVal {
            if (v.tag != abi.TKY_TAG_OBJ) {
                @branchHint(.unlikely);
                rt.rc.tky_bounds_trap("MutableArray", idx, 0);
            }
            return mutArrayUnsafeGetObj(v.payload.obj, idx);
        }

        pub fn mutArrayUnsafeSetObj(obj: ?*abi.TkyObjHeader, idx: i64, val: abi.TkyVal) void {
            const o = obj orelse {
                @branchHint(.unlikely);
                rt.rc.tky_bounds_trap("MutableArray", idx, 0);
            };
            if (o.kind != abi.TKY_OBJ_MUT_ARRAY) {
                @branchHint(.unlikely);
                rt.rc.tky_bounds_trap("MutableArray", idx, 0);
            }
            const vec: *const abi.TkyVec = @ptrCast(@alignCast(o));
            if (idx < 0 or @as(u64, @bitCast(idx)) >= @as(u64, vec.len)) {
                @branchHint(.unlikely);
                rt.rc.tky_bounds_trap("MutableArray", idx, @intCast(vec.len));
            }
            mutArraySetObjUnchecked(o, idx, val);
        }

        pub fn mutArrayUnsafeSetI64Obj(obj: ?*abi.TkyObjHeader, idx: i64, val: i64) void {
            const o = obj orelse {
                @branchHint(.unlikely);
                rt.rc.tky_bounds_trap("MutableArray", idx, 0);
            };
            if (o.kind != abi.TKY_OBJ_MUT_ARRAY) {
                @branchHint(.unlikely);
                rt.rc.tky_bounds_trap("MutableArray", idx, 0);
            }
            const vec: *const abi.TkyVec = @ptrCast(@alignCast(o));
            if (idx < 0 or @as(u64, @bitCast(idx)) >= @as(u64, vec.len)) {
                @branchHint(.unlikely);
                rt.rc.tky_bounds_trap("MutableArray", idx, @intCast(vec.len));
            }
            mutArraySetI64ObjUnchecked(o, idx, val);
        }

        pub fn mutArrayUnsafeSet(v: abi.TkyVal, idx: i64, val: abi.TkyVal) void {
            if (v.tag != abi.TKY_TAG_OBJ) {
                @branchHint(.unlikely);
                rt.rc.tky_bounds_trap("MutableArray", idx, 0);
            }
            mutArrayUnsafeSetObj(v.payload.obj, idx, val);
        }

        pub fn mutBufLenObj(obj: ?*const abi.TkyObjHeader) i64 {
            const b: *const abi.TkyBuf = @ptrCast(@alignCast(obj.?));
            return @intCast(b.len);
        }
        pub fn mutBufLen(v: abi.TkyVal) i64 {
            return mutBufLenObj(v.payload.obj);
        }

        pub fn mutBufByteAtObjUnchecked(obj: ?*const abi.TkyObjHeader, idx: i64) i64 {
            const b: *const abi.TkyBuf = @ptrCast(@alignCast(obj.?));
            return @intCast(b.data.?[@intCast(idx)]);
        }
        pub fn mutBufByteAtUnchecked(v: abi.TkyVal, idx: i64) i64 {
            return mutBufByteAtObjUnchecked(v.payload.obj, idx);
        }

        pub fn mutBufSetByteObjUnchecked(obj: ?*abi.TkyObjHeader, idx: i64, val: i64) void {
            const b: *abi.TkyBuf = @ptrCast(@alignCast(obj.?));
            b.data.?[@intCast(idx)] = @truncate(@as(u64, @bitCast(val)));
        }
        pub fn mutBufSetByteUnchecked(v: abi.TkyVal, idx: i64, val: i64) void {
            mutBufSetByteObjUnchecked(v.payload.obj, idx, val);
        }

        pub fn mutBufPushByteObj(obj: ?*abi.TkyObjHeader, val: i64) void {
            const b: *abi.TkyBuf = @ptrCast(@alignCast(obj.?));
            const len = b.len;
            if (len < b.cap) {
                b.data.?[len] = @truncate(@as(u64, @bitCast(val)));
                b.len = len + 1;
            } else {
                @branchHint(.unlikely);
                rt.buffer.tky_mut_buf_push_byte_slow(b, val);
            }
        }
        pub fn mutBufPushByte(v: abi.TkyVal, val: i64) void {
            mutBufPushByteObj(v.payload.obj, val);
        }

        pub fn mutBufByteAtOrObj(obj: ?*const abi.TkyObjHeader, idx: i64, def_val: i64) i64 {
            const o = obj orelse {
                @branchHint(.unlikely);
                return def_val;
            };
            if (o.kind != abi.TKY_OBJ_MUT_BUF) {
                @branchHint(.unlikely);
                return def_val;
            }
            const b: *const abi.TkyBuf = @ptrCast(@alignCast(o));
            if (idx < 0 or @as(u64, @bitCast(idx)) >= @as(u64, b.len)) {
                @branchHint(.unlikely);
                return def_val;
            }
            return @intCast(b.data.?[@intCast(idx)]);
        }
        pub fn mutBufByteAtOr(v: abi.TkyVal, idx: i64, def_val: i64) i64 {
            if (v.tag != abi.TKY_TAG_OBJ) {
                @branchHint(.unlikely);
                return def_val;
            }
            return mutBufByteAtOrObj(v.payload.obj, idx, def_val);
        }

        pub fn mutBufUnsafeByteAtObj(obj: ?*const abi.TkyObjHeader, idx: i64) i64 {
            const o = obj orelse {
                @branchHint(.unlikely);
                rt.rc.tky_bounds_trap("MutableBuffer", idx, 0);
            };
            if (o.kind != abi.TKY_OBJ_MUT_BUF) {
                @branchHint(.unlikely);
                rt.rc.tky_bounds_trap("MutableBuffer", idx, 0);
            }
            const b: *const abi.TkyBuf = @ptrCast(@alignCast(o));
            if (idx < 0 or @as(u64, @bitCast(idx)) >= @as(u64, b.len)) {
                @branchHint(.unlikely);
                rt.rc.tky_bounds_trap("MutableBuffer", idx, @intCast(b.len));
            }
            return @intCast(b.data.?[@intCast(idx)]);
        }
        pub fn mutBufUnsafeByteAt(v: abi.TkyVal, idx: i64) i64 {
            if (v.tag != abi.TKY_TAG_OBJ) {
                @branchHint(.unlikely);
                rt.rc.tky_bounds_trap("MutableBuffer", idx, 0);
            }
            return mutBufUnsafeByteAtObj(v.payload.obj, idx);
        }

        pub fn mutBufUnsafeSetByteObj(obj: ?*abi.TkyObjHeader, idx: i64, val: i64) void {
            const o = obj orelse {
                @branchHint(.unlikely);
                rt.rc.tky_bounds_trap("MutableBuffer", idx, 0);
            };
            if (o.kind != abi.TKY_OBJ_MUT_BUF) {
                @branchHint(.unlikely);
                rt.rc.tky_bounds_trap("MutableBuffer", idx, 0);
            }
            const b: *abi.TkyBuf = @ptrCast(@alignCast(o));
            if (idx < 0 or @as(u64, @bitCast(idx)) >= @as(u64, b.len)) {
                @branchHint(.unlikely);
                rt.rc.tky_bounds_trap("MutableBuffer", idx, @intCast(b.len));
            }
            b.data.?[@intCast(idx)] = @truncate(@as(u64, @bitCast(val)));
        }
        pub fn mutBufUnsafeSetByte(v: abi.TkyVal, idx: i64, val: i64) void {
            if (v.tag != abi.TKY_TAG_OBJ) {
                @branchHint(.unlikely);
                rt.rc.tky_bounds_trap("MutableBuffer", idx, 0);
            }
            mutBufUnsafeSetByteObj(v.payload.obj, idx, val);
        }

        pub fn mutBufIndexOfByteObj(obj: ?*const abi.TkyObjHeader, byte_val: i64, from: i64) i64 {
            const o = obj orelse {
                @branchHint(.unlikely);
                return -1;
            };
            const b: *const abi.TkyBuf = @ptrCast(@alignCast(o));
            const n: i64 = @intCast(b.len);
            const start: i64 = if (from < 0) 0 else from;
            if (start >= n) return -1;
            var target: i64 = @rem(byte_val, 256);
            if (target < 0) target += 256;
            const hay = b.data.?[@intCast(start)..@intCast(n)];
            if (std.mem.indexOfScalar(u8, hay, @intCast(target))) |pos| {
                return start + @as(i64, @intCast(pos));
            }
            return -1;
        }

        // ---- SIMD Helpers (compact wrappers for @Vector(N, T)) ----

        pub fn SimdAbi(comptime T: type, comptime N: comptime_int) type {
            return extern struct { lanes: [N]T };
        }

        pub inline fn simdToAbi(comptime T: type, comptime N: comptime_int, v: @Vector(N, T)) SimdAbi(T, N) {
            return .{ .lanes = v };
        }

        pub inline fn simdFromAbi(comptime T: type, comptime N: comptime_int, a: SimdAbi(T, N)) @Vector(N, T) {
            return a.lanes;
        }

        pub fn simdBox(comptime elem: u8, comptime lanes: u16, comptime Vec: type, v: Vec) abi.TkyVal {
            var tmp: Vec = v;
            return rt.buffer.tky_simd_box(elem, lanes, &tmp, @sizeOf(Vec));
        }

        pub fn simdUnbox(comptime elem: u8, comptime lanes: u16, comptime Vec: type, v: abi.TkyVal) Vec {
            const ptr = rt.buffer.tky_simd_unbox_ptr(v, elem, lanes, @sizeOf(Vec)).?;
            var out: Vec = undefined;
            @memcpy(std.mem.asBytes(&out), ptr[0..@sizeOf(Vec)]);
            return out;
        }

        pub fn simdFromArray(comptime elem: u8, comptime lanes: u16, comptime Vec: type, arr: abi.TkyVal) Vec {
            var out: Vec = undefined;
            rt.buffer.tky_simd_from_array(arr, elem, lanes, &out);
            return out;
        }

        pub fn simdFromList(comptime elem: u8, comptime lanes: u16, comptime Vec: type, list: abi.TkyVal) Vec {
            var out: Vec = undefined;
            rt.buffer.tky_simd_from_list(list, elem, lanes, &out);
            return out;
        }

        pub fn simdToArray(comptime elem: u8, comptime lanes: u16, comptime Vec: type, v: Vec) abi.TkyVal {
            var tmp: Vec = v;
            return rt.buffer.tky_simd_to_array(&tmp, elem, lanes);
        }

        pub fn simdLoad(comptime Vec: type, is_slab: bool, buf: abi.TkyVal, byte_off: i64, aligned: bool) Vec {
            const total = if (is_slab) rt.buffer.tky_slab_byte_len(buf) else rt.buffer.tky_mut_buf_len(buf);
            rt.buffer.tky_simd_check_bounds(byte_off, @sizeOf(Vec), total, aligned);
            const base = if (is_slab) rt.buffer.tky_slab_bytes_ptr(buf).? else rt.buffer.tky_mut_buf_bytes_ptr(buf).?;
            var out: Vec = undefined;
            @memcpy(std.mem.asBytes(&out), (base + @as(usize, @intCast(byte_off)))[0..@sizeOf(Vec)]);
            return out;
        }

        pub fn simdStore(comptime Vec: type, is_slab: bool, buf: abi.TkyVal, byte_off: i64, v: Vec, aligned: bool) void {
            const total = if (is_slab) rt.buffer.tky_slab_byte_len(buf) else rt.buffer.tky_mut_buf_len(buf);
            rt.buffer.tky_simd_check_bounds(byte_off, @sizeOf(Vec), total, aligned);
            const base = if (is_slab) rt.buffer.tky_slab_bytes_ptr(buf).? else rt.buffer.tky_mut_buf_bytes_ptr(buf).?;
            var tmp: Vec = v;
            @memcpy((base + @as(usize, @intCast(byte_off)))[0..@sizeOf(Vec)], std.mem.asBytes(&tmp));
        }

        pub fn simdStoreSlab(comptime Vec: type, slab: abi.TkyVal, byte_off: i64, v: Vec, aligned: bool) abi.TkyVal {
            var tmp: Vec = v;
            return rt.buffer.tky_simd_store_slab(slab, byte_off, &tmp, @sizeOf(Vec), aligned);
        }

        pub fn simdBitmask(comptime Elem: type, comptime lanes: comptime_int, v: @Vector(lanes, Elem)) i64 {
            const arr: [lanes]Elem = v;
            var mask: u64 = 0;
            const shift = @bitSizeOf(Elem) - 1;
            const UInt = @Int(.unsigned, @bitSizeOf(Elem));
            inline for (0..lanes) |i| {
                const bits: UInt = @bitCast(arr[i]);
                if ((bits >> shift) != 0) mask |= (@as(u64, 1) << @intCast(i));
            }
            return @bitCast(mask);
        }

        pub fn simdAnyTrue(comptime Elem: type, comptime lanes: comptime_int, v: @Vector(lanes, Elem)) bool {
            const arr: [lanes]Elem = v;
            inline for (0..lanes) |i| {
                if (arr[i] != 0) return true;
            }
            return false;
        }

        pub fn simdAllTrue(comptime Elem: type, comptime lanes: comptime_int, v: @Vector(lanes, Elem)) bool {
            const arr: [lanes]Elem = v;
            inline for (0..lanes) |i| {
                if (arr[i] == 0) return false;
            }
            return true;
        }

        pub fn simdShl(comptime Elem: type, comptime lanes: comptime_int, v: @Vector(lanes, Elem), count: i64) @Vector(lanes, Elem) {
            const bits = @bitSizeOf(Elem);
            const Shift = std.math.Log2Int(Elem);
            const sh: Shift = @intCast(@as(u64, @bitCast(count)) & (bits - 1));
            const svec: @Vector(lanes, Shift) = @splat(sh);
            return v << svec;
        }

        pub fn simdSshr(comptime Elem: type, comptime lanes: comptime_int, v: @Vector(lanes, Elem), count: i64) @Vector(lanes, Elem) {
            const bits = @bitSizeOf(Elem);
            const Signed = @Int(.signed, bits);
            const Shift = std.math.Log2Int(Signed);
            const sh: Shift = @intCast(@as(u64, @bitCast(count)) & (bits - 1));
            const sv: @Vector(lanes, Signed) = @bitCast(v);
            const svec: @Vector(lanes, Shift) = @splat(sh);
            return @bitCast(sv >> svec);
        }

        pub fn simdUshr(comptime Elem: type, comptime lanes: comptime_int, v: @Vector(lanes, Elem), count: i64) @Vector(lanes, Elem) {
            const bits = @bitSizeOf(Elem);
            const Unsigned = @Int(.unsigned, bits);
            const Shift = std.math.Log2Int(Unsigned);
            const sh: Shift = @intCast(@as(u64, @bitCast(count)) & (bits - 1));
            const uv: @Vector(lanes, Unsigned) = @bitCast(v);
            const svec: @Vector(lanes, Shift) = @splat(sh);
            return @bitCast(uv >> svec);
        }

        pub fn simdCmp(comptime Elem: type, comptime MaskElem: type, comptime lanes: comptime_int, comptime op: u8, a: @Vector(lanes, Elem), b: @Vector(lanes, Elem)) @Vector(lanes, MaskElem) {
            const cond: @Vector(lanes, bool) = switch (op) {
                0 => a == b,
                1 => a != b,
                2 => a < b,
                3 => a <= b,
                4 => a > b,
                else => a >= b,
            };
            const ones: @Vector(lanes, MaskElem) = @splat(@bitCast(@as(@Int(.unsigned, @bitSizeOf(MaskElem)), std.math.maxInt(@Int(.unsigned, @bitSizeOf(MaskElem))))));
            const zeros: @Vector(lanes, MaskElem) = @splat(0);
            return @select(MaskElem, cond, ones, zeros);
        }

        pub fn simdBitselect(comptime Vec: type, comptime lanes: comptime_int, a: Vec, b: Vec, mask: anytype) Vec {
            const total = @sizeOf(Vec);
            const Bytes = @Vector(total, u8);
            const ba: Bytes = @bitCast(a);
            const bb: Bytes = @bitCast(b);
            const bm: Bytes = @bitCast(mask);
            _ = lanes;
            return @bitCast((ba & bm) | (bb & ~bm));
        }

        pub fn simdSwizzle(comptime Elem: type, comptime lanes: comptime_int, a: @Vector(lanes, Elem), idx: @Vector(lanes, Elem)) @Vector(lanes, Elem) {
            const arr_a: [lanes]Elem = a;
            const arr_i: [lanes]Elem = idx;
            var out: [lanes]Elem = @splat(0);
            const Unsigned = @Int(.unsigned, @bitSizeOf(Elem));
            inline for (0..lanes) |i| {
                const k: Unsigned = @bitCast(arr_i[i]);
                out[i] = if (k < lanes) arr_a[@intCast(k)] else 0;
            }
            return out;
        }

        pub fn simdShuffle(comptime Elem: type, comptime lanes: comptime_int, a: @Vector(lanes, Elem), b: @Vector(lanes, Elem), imm: i64) @Vector(lanes, Elem) {
            const arr_a: [lanes]Elem = a;
            const arr_b: [lanes]Elem = b;
            var out: [lanes]Elem = undefined;
            const mask_bits: usize = @intCast(std.math.log2_int(usize, lanes * 2));
            const mask: usize = (@as(usize, 1) << @intCast(mask_bits)) - 1;
            const uimm: u64 = @bitCast(imm);
            inline for (0..lanes) |i| {
                const shift: u6 = @intCast((i * mask_bits) & 63);
                const sel: usize = @intCast((uimm >> shift) & mask);
                out[i] = if (sel < lanes) arr_a[sel] else arr_b[sel - lanes];
            }
            return out;
        }

        pub fn simdExtractDyn(comptime Elem: type, comptime lanes: comptime_int, v: @Vector(lanes, Elem), idx: i64) Elem {
            if (idx < 0 or idx >= lanes) {
                @branchHint(.unlikely);
                rt.rc.tky_bounds_trap("Simd.extractLane", idx, lanes);
            }
            const arr: [lanes]Elem = v;
            return arr[@intCast(idx)];
        }

        pub fn simdInsertDyn(comptime Elem: type, comptime lanes: comptime_int, v: @Vector(lanes, Elem), idx: i64, val: Elem) @Vector(lanes, Elem) {
            if (idx < 0 or idx >= lanes) {
                @branchHint(.unlikely);
                rt.rc.tky_bounds_trap("Simd.insertLane", idx, lanes);
            }
            var arr: [lanes]Elem = v;
            arr[@intCast(idx)] = val;
            return arr;
        }

        pub fn simdReduceAdd(comptime Elem: type, comptime lanes: comptime_int, v: @Vector(lanes, Elem)) Elem {
            const arr: [lanes]Elem = v;
            var acc: Elem = 0;
            inline for (0..lanes) |i| {
                if (@typeInfo(Elem) == .float) {
                    acc += arr[i];
                } else {
                    acc +%= arr[i];
                }
            }
            return acc;
        }

        pub fn simdReduceAddI64(comptime Elem: type, comptime lanes: comptime_int, v: @Vector(lanes, Elem)) i64 {
            const arr: [lanes]Elem = v;
            var acc: i64 = 0;
            inline for (0..lanes) |i| {
                acc +%= @intCast(arr[i]);
            }
            return acc;
        }

        pub fn simdReduceDot(comptime Elem: type, comptime lanes: comptime_int, a: @Vector(lanes, Elem), b: @Vector(lanes, Elem)) Elem {
            const aa: [lanes]Elem = a;
            const bb: [lanes]Elem = b;
            var acc: Elem = 0;
            inline for (0..lanes) |i| {
                if (@typeInfo(Elem) == .float) {
                    acc += aa[i] * bb[i];
                } else {
                    acc +%= aa[i] *% bb[i];
                }
            }
            return acc;
        }

        pub fn simdReduceDotI64(comptime Elem: type, comptime lanes: comptime_int, a: @Vector(lanes, Elem), b: @Vector(lanes, Elem)) i64 {
            const aa: [lanes]Elem = a;
            const bb: [lanes]Elem = b;
            var acc: i64 = 0;
            inline for (0..lanes) |i| {
                acc +%= @as(i64, @intCast(aa[i])) *% @as(i64, @intCast(bb[i]));
            }
            return acc;
        }

        pub fn simdConvertCast(comptime SrcElem: type, comptime DstElem: type, comptime lanes: comptime_int, v: @Vector(lanes, SrcElem)) @Vector(lanes, DstElem) {
            const src_arr: [lanes]SrcElem = v;
            var dst_arr: [lanes]DstElem = undefined;
            inline for (0..lanes) |i| {
                dst_arr[i] = scalarCast(SrcElem, DstElem, src_arr[i]);
            }
            return dst_arr;
        }

        pub fn simdConvertWiden(comptime SrcElem: type, comptime DstElem: type, comptime src_lanes: comptime_int, comptime hi: bool, v: @Vector(src_lanes, SrcElem)) @Vector(src_lanes / 2, DstElem) {
            const dst_lanes = src_lanes / 2;
            const src_arr: [src_lanes]SrcElem = v;
            var dst_arr: [dst_lanes]DstElem = undefined;
            const off = if (hi) dst_lanes else 0;
            inline for (0..dst_lanes) |i| {
                dst_arr[i] = scalarCast(SrcElem, DstElem, src_arr[off + i]);
            }
            return dst_arr;
        }

        pub fn simdConvertNarrowPair(comptime SrcElem: type, comptime DstElem: type, comptime src_lanes: comptime_int, a: @Vector(src_lanes, SrcElem), b: @Vector(src_lanes, SrcElem)) @Vector(src_lanes * 2, DstElem) {
            const aa: [src_lanes]SrcElem = a;
            const bb: [src_lanes]SrcElem = b;
            var dst_arr: [src_lanes * 2]DstElem = undefined;
            inline for (0..src_lanes) |i| {
                dst_arr[i] = scalarCast(SrcElem, DstElem, aa[i]);
                dst_arr[src_lanes + i] = scalarCast(SrcElem, DstElem, bb[i]);
            }
            return dst_arr;
        }

        inline fn scalarCast(comptime S: type, comptime D: type, x: S) D {
            if (S == D) return x;
            const si = @typeInfo(S);
            const di = @typeInfo(D);
            if (si == .float and di == .float) return @floatCast(x);
            if (si == .int and di == .float) return @floatFromInt(x);
            if (si == .float and di == .int) {
                return @intFromFloat(x);
            }
            const sbits = @bitSizeOf(S);
            const dbits = @bitSizeOf(D);
            if (dbits > sbits) {
                if (si == .int and di == .int and si.int.signedness == .signed and di.int.signedness == .unsigned) {
                    const widened: @Int(.signed, dbits) = @intCast(x);
                    return @bitCast(widened);
                }
                if (si == .int and di == .int and si.int.signedness == .unsigned and di.int.signedness == .signed) {
                    return @intCast(x);
                }
                return @intCast(x);
            } else {
                const U = @Int(.unsigned, sbits);
                const DU = @Int(.unsigned, dbits);
                const trunc: DU = @truncate(@as(U, @bitCast(x)));
                return @bitCast(trunc);
            }
        }

        // ---- Optional Bridge Inline Dispatchers (lazy sema: only linked if called!) ----

        const c_mem = struct {
            extern fn malloc(size: usize) callconv(.c) ?*anyopaque;
            extern fn free(ptr: ?*anyopaque) callconv(.c) void;
        };

        fn rawBytesView(v: abi.TkyVal, out_ptr: *[*]const u8, out_len: *usize) void {
            const empty_c: [*:0]const u8 = "";
            if (v.tag == abi.TKY_TAG_OBJ) {
                if (v.payload.obj) |o| {
                    if (o.kind == abi.TKY_OBJ_RECORD) {
                        const b: *const abi.TkyBox = @ptrCast(@alignCast(o));
                        if (b.len >= 1) {
                            const f = b.fieldsConstPtr()[0];
                            if (f.tag == abi.TKY_TAG_OBJ) {
                                if (f.payload.obj) |so| {
                                    if (so.kind == abi.TKY_OBJ_STRING) {
                                        const s: *const abi.TkyString = @ptrCast(@alignCast(so));
                                        out_ptr.* = if (s.len > 0) s.dataConstPtr() else @ptrCast(empty_c);
                                        out_len.* = s.len;
                                        return;
                                    }
                                }
                            }
                        }
                    } else if (o.kind == abi.TKY_OBJ_STRING) {
                        const s: *const abi.TkyString = @ptrCast(@alignCast(o));
                        out_ptr.* = if (s.len > 0) s.dataConstPtr() else @ptrCast(empty_c);
                        out_len.* = s.len;
                        return;
                    }
                }
            }
            out_ptr.* = @ptrCast(empty_c);
            out_len.* = 0;
        }

        pub fn cryptoDispatch(op: i64, a: abi.TkyVal, b: abi.TkyVal, c: abi.TkyVal, n: i64) abi.TkyVal {
            const ext = struct {
                extern fn tky_crypto_bytes(
                    op: i64,
                    a: ?[*]const u8,
                    al: usize,
                    b: ?[*]const u8,
                    bl: usize,
                    c: ?[*]const u8,
                    cl: usize,
                    n: i64,
                    out: ?[*]u8,
                    cap: usize,
                ) callconv(.c) usize;
            };
            const args = [3]abi.TkyVal{ a, b, c };
            var lens: [3]usize = undefined;
            var data: [3][*]u8 = undefined;
            inline for (0..3) |i| {
                lens[i] = @intCast(rt.collections.tky_array_len(args[i]));
                const alloc_n = if (lens[i] != 0) lens[i] else 1;
                data[i] = @ptrCast(c_mem.malloc(alloc_n) orelse @trap());
                var j: usize = 0;
                while (j < lens[i]) : (j += 1) {
                    data[i][j] = @truncate(@as(u64, @bitCast(rt.collections.tky_array_get(args[i], @intCast(j)).payload.i64_val)));
                }
            }
            const cap: usize = if (op == 9) 8160 else if (op == 13) 1024 else 64;
            const out_buf: [*]u8 = @ptrCast(c_mem.malloc(cap) orelse @trap());
            const len = ext.tky_crypto_bytes(op, data[0], lens[0], data[1], lens[1], data[2], lens[2], n, out_buf, cap);
            inline for (0..3) |i| c_mem.free(data[i]);
            const required = [_]usize{ 0, 32, 64, 32, 64, 1, 0, 64, 1, 0, 16, 20, 64 };
            if (len > cap or (op >= 1 and op <= 12 and required[@intCast(op)] != 0 and len != required[@intCast(op)])) @trap();
            var result = rt.collections.tky_array_empty();
            var i: usize = 0;
            while (i < len) : (i += 1) {
                const next = rt.collections.tky_array_push(result, abi.tkyInt(@intCast(out_buf[i])));
                release(result);
                result = next;
            }
            c_mem.free(out_buf);
            return result;
        }

        pub fn cryptoDispatchRaw(op: i64, a: abi.TkyVal, b: abi.TkyVal, c: abi.TkyVal, n: i64) abi.TkyVal {
            const ext = struct {
                extern fn tky_crypto_bytes(
                    op: i64,
                    a: ?[*]const u8,
                    al: usize,
                    b: ?[*]const u8,
                    bl: usize,
                    c: ?[*]const u8,
                    cl: usize,
                    n: i64,
                    out: ?[*]u8,
                    cap: usize,
                ) callconv(.c) usize;
            };
            var p: [3][*]const u8 = undefined;
            var l: [3]usize = undefined;
            rawBytesView(a, &p[0], &l[0]);
            rawBytesView(b, &p[1], &l[1]);
            rawBytesView(c, &p[2], &l[2]);
            const cap: usize = if (op == 9) 8160 else if (op == 13) 1024 else 64;
            var stack_out: [1024]u8 = undefined;
            const out_heap = cap > stack_out.len;
            const out_buf: [*]u8 = if (out_heap) @ptrCast(c_mem.malloc(cap) orelse @trap()) else &stack_out;
            const len = ext.tky_crypto_bytes(op, p[0], l[0], p[1], l[1], p[2], l[2], n, out_buf, cap);
            const required = [_]usize{ 0, 32, 64, 32, 64, 1, 0, 64, 1, 0, 16, 20, 64 };
            if (len > cap or (op >= 1 and op <= 12 and required[@intCast(op)] != 0 and len != required[@intCast(op)])) @trap();
            const s = rt.string.tky_str_new(out_buf, len);
            if (out_heap) c_mem.free(out_buf);
            const rec = rt.rc.tky_box_new(abi.TKY_OBJ_RECORD, 0, 1, @ptrCast(&s));
            release(s);
            return rec;
        }

        pub fn compressDispatch(op: i64, data: abi.TkyVal, limit: i64) abi.TkyVal {
            const ext = struct {
                extern fn tky_compress_dispatch_raw(
                    op: i64,
                    input: ?[*]const u8,
                    input_len: usize,
                    limit: i64,
                    out_ptr: *?[*]u8,
                    out_len: *usize,
                ) callconv(.c) i32;
                extern fn tky_compress_free(ptr: ?[*]u8, len: usize) callconv(.c) void;
            };
            const in_len: usize = @intCast(rt.collections.tky_array_len(data));
            const alloc_n = if (in_len != 0) in_len else 1;
            const in_buf: [*]u8 = @ptrCast(c_mem.malloc(alloc_n) orelse @trap());
            var j: usize = 0;
            while (j < in_len) : (j += 1) {
                in_buf[j] = @truncate(@as(u64, @bitCast(rt.collections.tky_array_get(data, @intCast(j)).payload.i64_val)));
            }
            var out_ptr: ?[*]u8 = null;
            var out_len: usize = 0;
            const status = ext.tky_compress_dispatch_raw(op, in_buf, in_len, limit, &out_ptr, &out_len);
            c_mem.free(in_buf);
            var result = rt.collections.tky_array_empty();
            var next = rt.collections.tky_array_push(result, abi.tkyInt(status));
            release(result);
            result = next;
            if (status == 0) {
                if (out_ptr) |optr| {
                    var i: usize = 0;
                    while (i < out_len) : (i += 1) {
                        next = rt.collections.tky_array_push(result, abi.tkyInt(@intCast(optr[i])));
                        release(result);
                        result = next;
                    }
                }
            }
            ext.tky_compress_free(out_ptr, out_len);
            return result;
        }

        pub fn compressDispatchRawBytes(op: i64, data: abi.TkyVal, limit: i64) abi.TkyVal {
            const ext = struct {
                extern fn tky_compress_dispatch_raw(
                    op: i64,
                    input: ?[*]const u8,
                    input_len: usize,
                    limit: i64,
                    out_ptr: *?[*]u8,
                    out_len: *usize,
                ) callconv(.c) i32;
                extern fn tky_compress_free(ptr: ?[*]u8, len: usize) callconv(.c) void;
            };
            var in_ptr: [*]const u8 = undefined;
            var in_len: usize = 0;
            rawBytesView(data, &in_ptr, &in_len);
            var out_ptr: ?[*]u8 = null;
            var out_len: usize = 0;
            const status = ext.tky_compress_dispatch_raw(op, in_ptr, in_len, limit, &out_ptr, &out_len);
            const out_s = if (status == 0 and out_ptr != null and out_len > 0)
                rt.string.tky_str_new(out_ptr, out_len)
            else
                rt.string.tky_str_new("", 0);
            ext.tky_compress_free(out_ptr, out_len);
            const rec_in = rt.rc.tky_box_new(abi.TKY_OBJ_RECORD, 0, 1, @ptrCast(&out_s));
            release(out_s);
            const fields = [2]abi.TkyVal{ abi.tkyInt(status), rec_in };
            const tup = rt.rc.tky_box_new(abi.TKY_OBJ_TUPLE, 0, 2, &fields);
            release(rec_in);
            return tup;
        }

        pub fn fileContentSig(path: ?[*:0]const u8, memo_dir: ?[*:0]const u8) [*:0]const u8 {
            const ext = struct {
                extern fn tky_crypto_file_digest(fd: c_int, hash: [*]u8, total: *u64) callconv(.c) bool;
            };
            return rt.os.tky_rt_file_content_sig_with(path, memo_dir, &ext.tky_crypto_file_digest);
        }

        // ---- Portable Perceus RC Leak Reporter ----

        pub fn reportRcLeak(leaks: i64) void {
            var buf: [128]u8 = undefined;
            const msg = std.fmt.bufPrint(&buf, "PERCEUS RC LEAK DETECTED: {d} live allocations remaining\n", .{leaks}) catch return;
            if (comptime builtin.target.cpu.arch.isWasm()) {
                rt.os.tky_wasm_write_stderr(msg.ptr, msg.len);
            } else {
                _ = std.c.write(2, msg.ptr, msg.len);
            }
        }
    };
}
