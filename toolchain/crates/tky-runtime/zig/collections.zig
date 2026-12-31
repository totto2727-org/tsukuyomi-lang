const std = @import("std");
const builtin = @import("builtin");
const abi = @import("abi.zig");
const rc = @import("rc.zig");
const is_wasm = builtin.target.cpu.arch.isWasm();
const sys = if (is_wasm) @import("libc_wasm32.zig") else std.c;
const fiber = if (is_wasm) @import("fiber_wasm32.zig") else @import("fiber.zig");

pub const max_usize: usize = std.math.maxInt(usize);
const max_capacity_hint: i64 = 16_777_216;
pub const array_par_default_threshold: i64 = 256;
pub const max_par_fibers: usize = 64;

const slot_empty: u8 = 0;
const slot_occupied: u8 = 1;
const slot_tombstone: u8 = 2;

const KvPair = struct {
    key: abi.TkyVal,
    val: abi.TkyVal,
};

pub const ParMode = enum(c_int) {
    fill = 0,
    map = 1,
    map_with_index = 2,
};

pub const ParChunkTask = extern struct {
    mode: c_int,
    _pad: c_int = 0,
    fn_val: abi.TkyVal,
    src_arr: abi.TkyVal,
    start: usize,
    end: usize,
};

// ============================================================================
// Internal Helpers (shared with os.zig and buffer.zig)
// ============================================================================

/// Match `lowerCapacity` in `compiler/mir/lower_totality.tky`, including direct
/// ABI clients. A reservation hint never changes the collection contents.
pub fn capacityHint(cap: i64) usize {
    return if (cap > 0 and cap <= max_capacity_hint) @intCast(cap) else 0;
}

pub inline fn vecAs(val: abi.TkyVal, comptime kind: u32) ?*abi.TkyVec {
    const obj = abi.tkyValAsObj(val, kind) orelse return null;
    return @ptrCast(@alignCast(obj));
}

inline fn mapAs(val: abi.TkyVal, comptime kind: u32) ?*abi.TkyMap {
    const obj = abi.tkyValAsObj(val, kind) orelse return null;
    return @ptrCast(@alignCast(obj));
}

pub inline fn safepoint(ctx: ?*abi.TkyFiberCtx) c_int {
    const c = ctx orelse return abi.TKY_DONE_OK;
    if (abi.isCancelled(c)) return abi.TKY_DONE_CANCELLED;
    c.reductions -= 1;
    if (c.reductions <= 0) {
        c.reductions = abi.REDUCTION_BUDGET;
        return fiber.tky_safepoint_slow(c);
    }
    return abi.TKY_DONE_OK;
}

pub inline fn ceilDiv(n: usize, d: usize) usize {
    return ((n - 1) / d) + 1;
}

pub inline fn promoteIfShared(hdr: *const abi.TkyObjHeader, val: abi.TkyVal) void {
    if (val.tag == abi.TKY_TAG_OBJ and abi.objMeta(hdr).shared != abi.SHARED_LOCAL) {
        rc.tky_promote_shared_val(val);
    }
}

pub inline fn vecElemSize(tag: u32) usize {
    return switch (tag) {
        abi.TKY_ARRAY_LAYOUT_I8, abi.TKY_ARRAY_LAYOUT_U8, abi.TKY_ARRAY_LAYOUT_BOOL => 1,
        abi.TKY_ARRAY_LAYOUT_I16, abi.TKY_ARRAY_LAYOUT_U16 => 2,
        abi.TKY_ARRAY_LAYOUT_I32, abi.TKY_ARRAY_LAYOUT_U32, abi.TKY_ARRAY_LAYOUT_F32 => 4,
        abi.TKY_ARRAY_LAYOUT_I64, abi.TKY_ARRAY_LAYOUT_F64, abi.TKY_ARRAY_LAYOUT_U64 => 8,
        else => @sizeOf(abi.TkyVal),
    };
}

pub inline fn vecElemSizeForVec(v: *const abi.TkyVec) usize {
    if (v.hdr.tag == abi.TKY_ARRAY_LAYOUT_AOS) {
        if (abi.vecAosDesc(&v.hdr)) |desc| return desc.elem_size;
    }
    return vecElemSize(v.hdr.tag);
}

pub const max_aos_stack_bytes: usize = 128;

pub inline fn aosElemPtrMut(v: *abi.TkyVec, desc: *const abi.TkyAosDesc, idx: usize) [*]u8 {
    const base: [*]u8 = @ptrCast(v.data.?);
    return base + idx * desc.elem_size;
}

pub inline fn aosElemPtrConst(v: *const abi.TkyVec, desc: *const abi.TkyAosDesc, idx: usize) [*]const u8 {
    const base: [*]const u8 = @ptrCast(v.data.?);
    return base + idx * desc.elem_size;
}

pub fn aosBoxElem(desc: *const abi.TkyAosDesc, elem: [*]const u8) abi.TkyVal {
    const box_fn = desc.box_elem orelse return abi.tkyUnit();
    var out: abi.TkyVal = abi.tkyUnit();
    box_fn(elem, &out);
    return out;
}

pub inline fn aosDropElem(desc: *const abi.TkyAosDesc, elem: [*]u8) void {
    if (abi.aosDescHasRc(desc)) {
        if (desc.drop_elem) |drop| drop(elem);
    }
}

pub inline fn aosRetainElem(desc: *const abi.TkyAosDesc, elem: [*]const u8) void {
    if (abi.aosDescHasRc(desc)) {
        if (desc.retain_elem) |ret| ret(elem);
    }
}

pub inline fn aosPromoteElem(desc: *const abi.TkyAosDesc, elem: [*]u8) void {
    if (abi.aosDescHasRc(desc)) {
        if (desc.promote_elem) |prom| prom(elem);
    }
}

pub inline fn vecLayoutsMatch(a: *const abi.TkyVec, b: *const abi.TkyVec) bool {
    if (a.hdr.tag != b.hdr.tag) return false;
    if (a.hdr.tag == abi.TKY_ARRAY_LAYOUT_AOS) {
        return abi.aosDescMatches(abi.vecAosDesc(&a.hdr), abi.vecAosDesc(&b.hdr));
    }
    return true;
}

pub inline fn aosTempAlloc(elem_size: usize, stack_buf: *[max_aos_stack_bytes]u8) struct { ptr: [*]u8, heap: bool } {
    if (elem_size <= max_aos_stack_bytes) {
        return .{ .ptr = stack_buf, .heap = false };
    }
    return .{ .ptr = @ptrCast(rc.xmalloc(elem_size, "aos_temp")), .heap = true };
}

pub inline fn aosTempFree(ptr: [*]u8, heap: bool) void {
    if (heap) sys.free(ptr);
}

pub fn aosUnboxInto(desc: *const abi.TkyAosDesc, val: abi.TkyVal, out_elem: [*]u8) bool {
    const unbox_fn = desc.unbox_elem orelse return false;
    var tmp_val = val;
    return unbox_fn(&tmp_val, out_elem) != 0;
}

pub inline fn vecTypedData(comptime T: type, v: *abi.TkyVec) [*]T {
    return @ptrCast(@alignCast(v.data.?));
}

inline fn vecTypedDataConst(comptime T: type, v: *const abi.TkyVec) [*]const T {
    return @ptrCast(@alignCast(v.data.?));
}

pub inline fn vecI64Data(v: *abi.TkyVec) [*]i64 {
    return vecTypedData(i64, v);
}

inline fn vecI64DataConst(v: *const abi.TkyVec) [*]const i64 {
    return vecTypedDataConst(i64, v);
}

pub inline fn vecF64Data(v: *abi.TkyVec) [*]f64 {
    return vecTypedData(f64, v);
}

inline fn vecF64DataConst(v: *const abi.TkyVec) [*]const f64 {
    return vecTypedDataConst(f64, v);
}

pub inline fn vecBorrowVal(v: *const abi.TkyVec, idx: usize) abi.TkyVal {
    return switch (v.hdr.tag) {
        abi.TKY_ARRAY_LAYOUT_I64 => abi.tkyInt(vecI64DataConst(v)[idx]),
        abi.TKY_ARRAY_LAYOUT_F64 => abi.tkyF64(vecF64DataConst(v)[idx]),
        abi.TKY_ARRAY_LAYOUT_I8 => abi.tkyInt(@as(i64, vecTypedDataConst(i8, v)[idx])),
        abi.TKY_ARRAY_LAYOUT_U8 => abi.tkyUint(@as(u64, vecTypedDataConst(u8, v)[idx])),
        abi.TKY_ARRAY_LAYOUT_BOOL => abi.tkyBool(vecTypedDataConst(u8, v)[idx] != 0),
        abi.TKY_ARRAY_LAYOUT_I16 => abi.tkyInt(@as(i64, vecTypedDataConst(i16, v)[idx])),
        abi.TKY_ARRAY_LAYOUT_U16 => abi.tkyUint(@as(u64, vecTypedDataConst(u16, v)[idx])),
        abi.TKY_ARRAY_LAYOUT_I32 => abi.tkyInt(@as(i64, vecTypedDataConst(i32, v)[idx])),
        abi.TKY_ARRAY_LAYOUT_U32 => abi.tkyUint(@as(u64, vecTypedDataConst(u32, v)[idx])),
        abi.TKY_ARRAY_LAYOUT_F32 => abi.tkyF32(vecTypedDataConst(f32, v)[idx]),
        abi.TKY_ARRAY_LAYOUT_U64 => abi.tkyUint(vecTypedDataConst(u64, v)[idx]),
        else => v.data.?[idx],
    };
}

pub inline fn vecReadVal(v: *const abi.TkyVec, idx: usize) abi.TkyVal {
    if (v.hdr.tag == abi.TKY_ARRAY_LAYOUT_VAL) {
        return rc.retain(v.data.?[idx]);
    }
    if (v.hdr.tag == abi.TKY_ARRAY_LAYOUT_AOS) {
        const desc = abi.vecAosDesc(&v.hdr) orelse return abi.tkyUnit();
        return aosBoxElem(desc, aosElemPtrConst(v, desc, idx));
    }
    return vecBorrowVal(v, idx);
}

pub inline fn valMatchesLayout(layout: u32, val: abi.TkyVal) bool {
    return switch (layout) {
        abi.TKY_ARRAY_LAYOUT_I64 => val.tag == abi.TKY_TAG_INT,
        abi.TKY_ARRAY_LAYOUT_F64 => val.tag == abi.TKY_TAG_F64,
        abi.TKY_ARRAY_LAYOUT_I8 => val.tag == abi.TKY_TAG_INT and val.payload.i64_val >= -128 and val.payload.i64_val <= 127,
        abi.TKY_ARRAY_LAYOUT_U8 => val.tag == abi.TKY_TAG_UINT and val.payload.u64_val <= 255,
        abi.TKY_ARRAY_LAYOUT_BOOL => val.tag == abi.TKY_TAG_BOOL,
        abi.TKY_ARRAY_LAYOUT_I16 => val.tag == abi.TKY_TAG_INT and val.payload.i64_val >= -32768 and val.payload.i64_val <= 32767,
        abi.TKY_ARRAY_LAYOUT_U16 => val.tag == abi.TKY_TAG_UINT and val.payload.u64_val <= 65535,
        abi.TKY_ARRAY_LAYOUT_I32 => val.tag == abi.TKY_TAG_INT and val.payload.i64_val >= -2147483648 and val.payload.i64_val <= 2147483647,
        abi.TKY_ARRAY_LAYOUT_U32 => val.tag == abi.TKY_TAG_UINT and val.payload.u64_val <= 4294967295,
        abi.TKY_ARRAY_LAYOUT_F32 => val.tag == abi.TKY_TAG_F32,
        abi.TKY_ARRAY_LAYOUT_U64 => val.tag == abi.TKY_TAG_UINT,
        else => true,
    };
}

pub inline fn vecWriteFlatSlotAssumeMatch(v: *abi.TkyVec, idx: usize, val: abi.TkyVal) void {
    switch (v.hdr.tag) {
        abi.TKY_ARRAY_LAYOUT_I64 => vecI64Data(v)[idx] = val.payload.i64_val,
        abi.TKY_ARRAY_LAYOUT_F64 => vecF64Data(v)[idx] = val.payload.f64_val,
        abi.TKY_ARRAY_LAYOUT_I8 => vecTypedData(i8, v)[idx] = @truncate(val.payload.i64_val),
        abi.TKY_ARRAY_LAYOUT_U8 => vecTypedData(u8, v)[idx] = @truncate(val.payload.u64_val),
        abi.TKY_ARRAY_LAYOUT_BOOL => vecTypedData(u8, v)[idx] = @intFromBool(val.payload.b_val),
        abi.TKY_ARRAY_LAYOUT_I16 => vecTypedData(i16, v)[idx] = @truncate(val.payload.i64_val),
        abi.TKY_ARRAY_LAYOUT_U16 => vecTypedData(u16, v)[idx] = @truncate(val.payload.u64_val),
        abi.TKY_ARRAY_LAYOUT_I32 => vecTypedData(i32, v)[idx] = @truncate(val.payload.i64_val),
        abi.TKY_ARRAY_LAYOUT_U32 => vecTypedData(u32, v)[idx] = @truncate(val.payload.u64_val),
        abi.TKY_ARRAY_LAYOUT_F32 => vecTypedData(f32, v)[idx] = val.payload.f32_val,
        abi.TKY_ARRAY_LAYOUT_U64 => vecTypedData(u64, v)[idx] = val.payload.u64_val,
        else => unreachable,
    }
}

pub inline fn vecWriteSlotAssumeMatch(v: *abi.TkyVec, idx: usize, val: abi.TkyVal) void {
    if (v.hdr.tag == abi.TKY_ARRAY_LAYOUT_VAL) {
        v.data.?[idx] = rc.retain(val);
    } else {
        vecWriteFlatSlotAssumeMatch(v, idx, val);
    }
}

inline fn vecReplaceSlotAssumeMatch(v: *abi.TkyVec, idx: usize, val: abi.TkyVal) void {
    if (v.hdr.tag == abi.TKY_ARRAY_LAYOUT_VAL) {
        const nv = rc.retain(val);
        rc.release(v.data.?[idx]);
        v.data.?[idx] = nv;
    } else {
        vecWriteFlatSlotAssumeMatch(v, idx, val);
    }
}

pub fn vecPromoteToBoxed(v: *abi.TkyVec) void {
    const layout = v.hdr.tag;
    if (layout == abi.TKY_ARRAY_LAYOUT_VAL) return;
    const is_aos = layout == abi.TKY_ARRAY_LAYOUT_AOS;
    const desc_opt = if (is_aos) abi.vecAosDesc(&v.hdr) else null;
    if (v.cap == 0) {
        v.hdr.tag = abi.TKY_ARRAY_LAYOUT_VAL;
        if (is_aos) abi.setVecAosDesc(&v.hdr, null);
        return;
    }
    const max_elems = max_usize / @sizeOf(abi.TkyVal);
    if (v.cap > max_elems) rc.tky_oom_abort("vecPromoteToBoxed");
    const raw = sys.calloc(v.cap, @sizeOf(abi.TkyVal)) orelse rc.tky_oom_abort("vecPromoteToBoxed");
    const dst: [*]abi.TkyVal = @ptrCast(@alignCast(raw));
    if (is_aos) {
        if (desc_opt) |desc| {
            for (0..v.len) |i| {
                dst[i] = aosBoxElem(desc, aosElemPtrConst(v, desc, i));
                aosDropElem(desc, aosElemPtrMut(v, desc, i));
            }
        }
        abi.setVecAosDesc(&v.hdr, null);
    } else {
        for (0..v.len) |i| dst[i] = vecBorrowVal(v, i);
    }
    if (v.data) |old| sys.free(@ptrCast(old));
    v.data = dst;
    v.hdr.tag = abi.TKY_ARRAY_LAYOUT_VAL;
}

pub fn arrAllocAos(kind: u32, desc: *const abi.TkyAosDesc, cap: usize) *abi.TkyVec {
    const elem_size: usize = desc.elem_size;
    if (elem_size == 0) {
        rc.stderrWrite("tky_rt: invalid zero-sized AoS element descriptor\n");
        sys.abort();
    }
    if (@as(u64, cap) > abi.MAX_CONTAINER_LEN or cap > max_usize / elem_size) {
        rc.stderrWrite("tky_rt: array capacity overflow\n");
        sys.abort();
    }
    const hdr = rc.allocObj(@sizeOf(abi.TkyVec), kind, abi.TKY_ARRAY_LAYOUT_AOS, vecDrop);
    abi.setVecAosDesc(hdr, desc);
    const v: *abi.TkyVec = @ptrCast(@alignCast(hdr));
    v.len = 0;
    v.cap = cap;
    if (cap > 0) {
        const mem = sys.malloc(cap * elem_size) orelse {
            rc.stderrPrint("tky_rt: out of memory allocating AoS array ({d} elements)\n", .{cap});
            sys.abort();
        };
        v.data = @ptrCast(@alignCast(mem));
    } else {
        v.data = null;
    }
    return v;
}

pub fn arrAllocLike(kind: u32, src: *const abi.TkyVec, cap: usize) *abi.TkyVec {
    if (src.hdr.tag == abi.TKY_ARRAY_LAYOUT_AOS) {
        if (abi.vecAosDesc(&src.hdr)) |desc| return arrAllocAos(kind, desc, cap);
        return arrAlloc(kind, cap);
    }
    return arrAllocLayout(kind, src.hdr.tag, cap);
}

pub fn arrAllocLayout(kind: u32, layout: u32, cap: usize) *abi.TkyVec {
    const elem_size = vecElemSize(layout);
    if (@as(u64, cap) > abi.MAX_CONTAINER_LEN or cap > max_usize / elem_size) {
        rc.stderrWrite("tky_rt: array capacity overflow\n");
        sys.abort();
    }
    const hdr = rc.allocObj(@sizeOf(abi.TkyVec), kind, layout, vecDrop);
    const v: *abi.TkyVec = @ptrCast(@alignCast(hdr));
    v.len = 0;
    v.cap = cap;
    if (cap > 0) {
        const mem = (if (layout == abi.TKY_ARRAY_LAYOUT_VAL)
            sys.calloc(cap, elem_size)
        else
            sys.malloc(cap * elem_size)) orelse {
            rc.stderrPrint("tky_rt: out of memory allocating array ({d} elements)\n", .{cap});
            sys.abort();
        };
        v.data = @ptrCast(@alignCast(mem));
    } else {
        v.data = null;
    }
    return v;
}

pub fn arrAlloc(kind: u32, cap: usize) *abi.TkyVec {
    return arrAllocLayout(kind, abi.TKY_ARRAY_LAYOUT_VAL, cap);
}

fn vecGrowTo(v: *abi.TkyVec, needed: usize) bool {
    const elem_size = vecElemSizeForVec(v);
    if (elem_size == 0) return false;
    const max_elems = max_usize / elem_size;
    if (@as(u64, needed) > abi.MAX_CONTAINER_LEN or needed > max_elems) return false;
    if (needed <= v.cap) return true;
    var ncap: usize = if (v.cap == 0) 8 else v.cap;
    while (ncap < needed) {
        if (ncap > max_elems / 2) {
            ncap = needed;
            break;
        }
        ncap *= 2;
    }
    const old: ?*anyopaque = if (v.data) |d| @ptrCast(d) else null;
    const raw = sys.realloc(old, ncap * elem_size) orelse return false;
    v.data = @ptrCast(@alignCast(raw));
    v.cap = ncap;
    return true;
}

pub fn vecEnsureCapOrAbort(v: *abi.TkyVec, needed: usize, ctx: [*:0]const u8) void {
    if (!vecGrowTo(v, needed)) {
        rc.tky_oom_abort(ctx);
    }
}

pub fn arrPushUncheckedGrow(v: *abi.TkyVec, val: abi.TkyVal) bool {
    if (v.len == max_usize) return false;
    if (v.hdr.tag == abi.TKY_ARRAY_LAYOUT_AOS) {
        const desc = abi.vecAosDesc(&v.hdr) orelse return false;
        var stack_buf: [max_aos_stack_bytes]u8 align(16) = undefined;
        const tmp = aosTempAlloc(desc.elem_size, &stack_buf);
        defer aosTempFree(tmp.ptr, tmp.heap);
        if (aosUnboxInto(desc, val, tmp.ptr)) {
            if (v.len == v.cap) {
                if (!vecGrowTo(v, v.len + 1)) {
                    aosDropElem(desc, tmp.ptr);
                    return false;
                }
            }
            if (abi.objMeta(&v.hdr).shared != abi.SHARED_LOCAL) aosPromoteElem(desc, tmp.ptr);
            const dst = aosElemPtrMut(v, desc, v.len);
            @memcpy(dst[0..desc.elem_size], tmp.ptr[0..desc.elem_size]);
            v.len += 1;
            return true;
        }
        vecPromoteToBoxed(v);
    } else if (!valMatchesLayout(v.hdr.tag, val)) {
        const max_elems = max_usize / @sizeOf(abi.TkyVal);
        const needed = v.len + 1;
        if (needed > max_elems) return false;
        const ncap = @max(v.cap, needed);
        const raw = sys.calloc(ncap, @sizeOf(abi.TkyVal)) orelse return false;
        const dst: [*]abi.TkyVal = @ptrCast(@alignCast(raw));
        for (0..v.len) |i| dst[i] = vecBorrowVal(v, i);
        if (v.data) |old| sys.free(@ptrCast(old));
        v.data = dst;
        v.cap = ncap;
        v.hdr.tag = abi.TKY_ARRAY_LAYOUT_VAL;
    }
    if (v.len == v.cap) {
        if (!vecGrowTo(v, v.len + 1)) return false;
    }
    promoteIfShared(&v.hdr, val);
    vecWriteSlotAssumeMatch(v, v.len, val);
    v.len += 1;
    return true;
}

pub fn vecDrop(obj: ?*abi.TkyObjHeader) callconv(.c) void {
    const hdr = obj orelse return;
    const v: *abi.TkyVec = @ptrCast(@alignCast(hdr));
    if (v.data) |data| {
        if (v.hdr.tag == abi.TKY_ARRAY_LAYOUT_VAL) {
            for (0..v.len) |i| rc.release(data[i]);
        } else if (v.hdr.tag == abi.TKY_ARRAY_LAYOUT_AOS) {
            if (abi.vecAosDesc(&v.hdr)) |desc| {
                if (abi.aosDescHasRc(desc)) {
                    if (desc.drop_elem) |drop| {
                        const base: [*]u8 = @ptrCast(data);
                        for (0..v.len) |i| drop(base + i * desc.elem_size);
                    }
                }
            }
        }
        sys.free(@ptrCast(data));
    }
    v.data = null;
    v.len = 0;
    v.cap = 0;
}

pub fn arrClone(src: *const abi.TkyVec, kind: u32, min_cap: usize) *abi.TkyVec {
    const ncap = @max(src.cap, min_cap);
    if (src.hdr.tag == abi.TKY_ARRAY_LAYOUT_AOS) {
        const desc = abi.vecAosDesc(&src.hdr) orelse return arrCloneBoxed(src, kind, min_cap);
        const dst = arrAllocAos(kind, desc, ncap);
        dst.len = src.len;
        if (src.len > 0) {
            const elem_size: usize = desc.elem_size;
            const sd: [*]const u8 = @ptrCast(src.data.?);
            const dd: [*]u8 = @ptrCast(dst.data.?);
            @memcpy(dd[0 .. src.len * elem_size], sd[0 .. src.len * elem_size]);
            if (abi.aosDescHasRc(desc)) {
                if (desc.retain_elem) |ret| {
                    for (0..src.len) |i| ret(dd + i * elem_size);
                }
            }
        }
        return dst;
    }
    const dst = arrAllocLayout(kind, src.hdr.tag, ncap);
    dst.len = src.len;
    if (src.len > 0) {
        if (src.hdr.tag == abi.TKY_ARRAY_LAYOUT_VAL) {
            const sd = src.data.?;
            const dd = dst.data.?;
            for (0..src.len) |i| dd[i] = rc.retain(sd[i]);
        } else {
            const elem_size = vecElemSize(src.hdr.tag);
            const sd: [*]const u8 = @ptrCast(src.data.?);
            const dd: [*]u8 = @ptrCast(dst.data.?);
            @memcpy(dd[0 .. src.len * elem_size], sd[0 .. src.len * elem_size]);
        }
    }
    return dst;
}

pub fn arrCloneBoxed(src: *const abi.TkyVec, kind: u32, min_cap: usize) *abi.TkyVec {
    const ncap = @max(src.cap, min_cap);
    const dst = arrAllocLayout(kind, abi.TKY_ARRAY_LAYOUT_VAL, ncap);
    dst.len = src.len;
    if (src.len > 0) {
        const dd = dst.data.?;
        for (0..src.len) |i| dd[i] = vecReadVal(src, i);
    }
    return dst;
}

pub fn vecGet(comptime kind: u32, arr: abi.TkyVal, idx: i64) abi.TkyVal {
    const v = vecAs(arr, kind) orelse return abi.tkyUnit();
    if (idx < 0 or @as(u64, @bitCast(idx)) >= v.len) return abi.tkyUnit();
    return vecReadVal(v, @intCast(idx));
}

pub fn vecGetOpt(comptime kind: u32, arr: abi.TkyVal, idx: i64) abi.TkyVal {
    const v = vecAs(arr, kind) orelse return rc.tky_option_none();
    if (idx < 0 or @as(u64, @bitCast(idx)) >= v.len) return rc.tky_option_none();
    if (v.hdr.tag == abi.TKY_ARRAY_LAYOUT_AOS) {
        const elem = vecReadVal(v, @intCast(idx));
        const opt = rc.tky_option_some(elem);
        rc.release(elem);
        return opt;
    }
    return rc.tky_option_some(vecBorrowVal(v, @intCast(idx)));
}

pub fn vecGetOr(comptime kind: u32, arr: abi.TkyVal, idx: i64, def_val: abi.TkyVal) abi.TkyVal {
    const v = vecAs(arr, kind) orelse return rc.retain(def_val);
    if (idx < 0 or @as(u64, @bitCast(idx)) >= v.len) return rc.retain(def_val);
    return vecReadVal(v, @intCast(idx));
}

fn vecUnsafeGet(comptime kind: u32, comptime trap_name: [*:0]const u8, arr: abi.TkyVal, idx: i64) abi.TkyVal {
    const v = vecAs(arr, kind) orelse rc.tky_bounds_trap(trap_name, idx, 0);
    if (idx < 0 or @as(u64, @bitCast(idx)) >= v.len) {
        rc.tky_bounds_trap(trap_name, idx, @intCast(v.len));
    }
    return vecReadVal(v, @intCast(idx));
}

pub fn mutArraySetUnchecked(v: *abi.TkyVec, idx: usize, val: abi.TkyVal) void {
    if (v.hdr.tag == abi.TKY_ARRAY_LAYOUT_AOS) {
        if (abi.vecAosDesc(&v.hdr)) |desc| {
            var stack_buf: [max_aos_stack_bytes]u8 align(16) = undefined;
            const tmp = aosTempAlloc(desc.elem_size, &stack_buf);
            defer aosTempFree(tmp.ptr, tmp.heap);
            if (aosUnboxInto(desc, val, tmp.ptr)) {
                if (abi.objMeta(&v.hdr).shared != abi.SHARED_LOCAL) aosPromoteElem(desc, tmp.ptr);
                const dst = aosElemPtrMut(v, desc, idx);
                aosDropElem(desc, dst);
                @memcpy(dst[0..desc.elem_size], tmp.ptr[0..desc.elem_size]);
                return;
            }
        }
        vecPromoteToBoxed(v);
    } else if (!valMatchesLayout(v.hdr.tag, val)) {
        vecPromoteToBoxed(v);
    }
    promoteIfShared(&v.hdr, val);
    vecReplaceSlotAssumeMatch(v, idx, val);
}

pub fn arraySetInPlaceOrClone(arr: abi.TkyVal, v: *abi.TkyVec, idx: usize, val: abi.TkyVal) abi.TkyVal {
    if (v.hdr.tag == abi.TKY_ARRAY_LAYOUT_AOS) {
        if (abi.vecAosDesc(&v.hdr)) |desc| {
            var stack_buf: [max_aos_stack_bytes]u8 align(16) = undefined;
            const tmp = aosTempAlloc(desc.elem_size, &stack_buf);
            defer aosTempFree(tmp.ptr, tmp.heap);
            if (aosUnboxInto(desc, val, tmp.ptr)) {
                if (rc.isUnique(arr)) {
                    if (abi.objMeta(&v.hdr).shared != abi.SHARED_LOCAL) aosPromoteElem(desc, tmp.ptr);
                    rc.incCowReuse();
                    const dst = aosElemPtrMut(v, desc, idx);
                    aosDropElem(desc, dst);
                    @memcpy(dst[0..desc.elem_size], tmp.ptr[0..desc.elem_size]);
                    return rc.retain(arr);
                }
                const copy = arrClone(v, abi.TKY_OBJ_ARRAY, v.len);
                const dst = aosElemPtrMut(copy, desc, idx);
                aosDropElem(desc, dst);
                @memcpy(dst[0..desc.elem_size], tmp.ptr[0..desc.elem_size]);
                return abi.tkyObj(&copy.hdr);
            }
        }
        if (rc.isUnique(arr)) {
            vecPromoteToBoxed(v);
            promoteIfShared(&v.hdr, val);
            rc.incCowReuse();
            vecReplaceSlotAssumeMatch(v, idx, val);
            return rc.retain(arr);
        }
        const copy = arrCloneBoxed(v, abi.TKY_OBJ_ARRAY, v.len);
        vecReplaceSlotAssumeMatch(copy, idx, val);
        return abi.tkyObj(&copy.hdr);
    }
    if (rc.isUnique(arr)) {
        if (!valMatchesLayout(v.hdr.tag, val)) {
            vecPromoteToBoxed(v);
        }
        promoteIfShared(&v.hdr, val);
        rc.incCowReuse();
        vecReplaceSlotAssumeMatch(v, idx, val);
        return rc.retain(arr);
    }
    const copy = if (valMatchesLayout(v.hdr.tag, val))
        arrClone(v, abi.TKY_OBJ_ARRAY, v.len)
    else
        arrCloneBoxed(v, abi.TKY_OBJ_ARRAY, v.len);
    vecReplaceSlotAssumeMatch(copy, idx, val);
    return abi.tkyObj(&copy.hdr);
}

pub fn arraySliceCopy(v: *const abi.TkyVec, start: usize, end: usize) abi.TkyVal {
    const slen = end - start;
    const out = arrAllocLike(abi.TKY_OBJ_ARRAY, v, slen);
    out.len = slen;
    if (slen > 0) {
        if (v.hdr.tag == abi.TKY_ARRAY_LAYOUT_VAL) {
            const src = v.data.?;
            const dst = out.data.?;
            for (0..slen) |i| dst[i] = rc.retain(src[start + i]);
        } else if (v.hdr.tag == abi.TKY_ARRAY_LAYOUT_AOS) {
            if (abi.vecAosDesc(&v.hdr)) |desc| {
                const elem_size: usize = desc.elem_size;
                const src: [*]const u8 = @ptrCast(v.data.?);
                const dst: [*]u8 = @ptrCast(out.data.?);
                @memcpy(dst[0 .. slen * elem_size], src[start * elem_size .. (start + slen) * elem_size]);
                if (abi.aosDescHasRc(desc)) {
                    if (desc.retain_elem) |ret| {
                        for (0..slen) |i| ret(dst + i * elem_size);
                    }
                }
            }
        } else {
            const elem_size = vecElemSize(v.hdr.tag);
            const src: [*]const u8 = @ptrCast(v.data.?);
            const dst: [*]u8 = @ptrCast(out.data.?);
            @memcpy(dst[0 .. slen * elem_size], src[start * elem_size .. (start + slen) * elem_size]);
        }
    }
    return abi.tkyObj(&out.hdr);
}

pub fn vecConvertKind(
    comptime from_kind: u32,
    comptime to_kind: u32,
    arr: abi.TkyVal,
) abi.TkyVal {
    const v = vecAs(arr, from_kind) orelse return abi.tkyObj(&arrAlloc(to_kind, 0).hdr);
    if (rc.isUniqueObj(&v.hdr)) {
        rc.retainObjVoid(&v.hdr);
        v.hdr.kind = to_kind;
        rc.incCowReuse();
        return arr;
    }
    return abi.tkyObj(&arrClone(v, to_kind, v.len).hdr);
}

// ============================================================================
// Open-Addressing Hash Table Core (shared by Map, Set, MutableMap, MutableSet)
// ============================================================================

fn mapDrop(obj: ?*abi.TkyObjHeader) callconv(.c) void {
    const hdr = obj orelse return;
    htClearFree(@ptrCast(@alignCast(hdr)));
}

fn htSetHasMap(m: *const abi.TkyMap, key: abi.TkyVal) bool {
    return htFindPtr(m, key) != null;
}

fn htAlloc(kind: u32) *abi.TkyMap {
    rc.registerMapHooks(htFindPtr, htSetHasMap);
    const hdr = rc.allocObj(@sizeOf(abi.TkyMap), kind, 0, mapDrop);
    const m: *abi.TkyMap = @ptrCast(@alignCast(hdr));
    m.* = .{
        .hdr = hdr.*,
        .len = 0,
        .used = 0,
        .cap = 0,
        .slots = null,
    };
    return m;
}

fn htAllocCap(kind: u32, cap: i64) *abi.TkyMap {
    const m = htAlloc(kind);
    const req = capacityHint(cap);
    if (req == 0) return m;
    const max_slots = max_usize / @sizeOf(abi.TkyMapSlot);
    if (req > max_slots / 2) return m;
    const target = req * 2;
    var ncap: usize = 8;
    while (ncap < target) {
        if (ncap > max_slots / 2) return m;
        ncap *= 2;
    }
    const raw = rc.xcalloc(ncap, @sizeOf(abi.TkyMapSlot), "tky_ht_alloc_cap");
    m.slots = @ptrCast(@alignCast(raw));
    m.cap = ncap;
    return m;
}

fn htRehash(m: *abi.TkyMap, new_cap: usize) void {
    const raw = rc.xcalloc(new_cap, @sizeOf(abi.TkyMapSlot), "tky_ht_rehash");
    const nslots: [*]abi.TkyMapSlot = @ptrCast(@alignCast(raw));
    const mask = new_cap - 1;
    if (m.slots) |old| {
        for (0..m.cap) |i| {
            if (old[i].state == slot_occupied) {
                var idx: usize = @as(usize, old[i].hash) & mask;
                while (nslots[idx].state == slot_occupied) {
                    idx = (idx + 1) & mask;
                }
                nslots[idx] = old[i];
            }
        }
        sys.free(@ptrCast(old));
    }
    m.slots = nslots;
    m.cap = new_cap;
    m.used = m.len;
}

fn htSetInplace(m: *abi.TkyMap, key: abi.TkyVal, val: abi.TkyVal) void {
    if (m.cap == 0) {
        htRehash(m, 16);
    } else if ((m.used + 1) * 10 >= m.cap * 7) {
        if ((m.len + 1) * 2 >= m.cap) {
            if (m.cap > (max_usize / @sizeOf(abi.TkyMapSlot)) / 2) {
                rc.tky_oom_abort("tky_ht_set_inplace");
            }
            htRehash(m, m.cap * 2);
        } else {
            htRehash(m, m.cap);
        }
    }
    const slots = m.slots.?;
    const mask = m.cap - 1;
    const h = rc.valHashKeyedU32(key);
    var idx: usize = @as(usize, h) & mask;
    var first_tomb: ?usize = null;
    while (true) {
        switch (slots[idx].state) {
            slot_empty => {
                const target = first_tomb orelse idx;
                if (slots[target].state == slot_empty) m.used += 1;
                slots[target] = .{
                    .state = slot_occupied,
                    .hash = h,
                    .key = rc.retain(key),
                    .val = rc.retain(val),
                };
                m.len += 1;
                return;
            },
            slot_tombstone => {
                if (first_tomb == null) first_tomb = idx;
            },
            else => {
                if (slots[idx].hash == h and rc.tky_val_eq(slots[idx].key, key)) {
                    const nv = rc.retain(val);
                    rc.release(slots[idx].val);
                    slots[idx].val = nv;
                    return;
                }
            },
        }
        idx = (idx + 1) & mask;
    }
}

fn htRemoveInplace(m: *abi.TkyMap, key: abi.TkyVal) bool {
    if (m.cap == 0) return false;
    const slots = m.slots orelse return false;
    const mask = m.cap - 1;
    const h = rc.valHashKeyedU32(key);
    var idx: usize = @as(usize, h) & mask;
    while (true) {
        if (slots[idx].state == slot_empty) return false;
        if (slots[idx].state == slot_occupied and slots[idx].hash == h and rc.tky_val_eq(slots[idx].key, key)) {
            rc.release(slots[idx].key);
            rc.release(slots[idx].val);
            slots[idx] = .{
                .state = slot_tombstone,
                .hash = 0,
                .key = abi.tkyUnit(),
                .val = abi.tkyUnit(),
            };
            m.len -= 1;
            return true;
        }
        idx = (idx + 1) & mask;
    }
}

pub fn htFindPtr(m: *const abi.TkyMap, key: abi.TkyVal) ?*const abi.TkyVal {
    if (m.cap == 0) return null;
    const slots = m.slots orelse return null;
    const mask = m.cap - 1;
    const h = rc.valHashKeyedU32(key);
    var idx: usize = @as(usize, h) & mask;
    while (true) {
        if (slots[idx].state == slot_empty) return null;
        if (slots[idx].state == slot_occupied and slots[idx].hash == h and rc.tky_val_eq(slots[idx].key, key)) {
            return &slots[idx].val;
        }
        idx = (idx + 1) & mask;
    }
}

fn htFind(m: *const abi.TkyMap, key: abi.TkyVal) ?abi.TkyVal {
    return if (htFindPtr(m, key)) |p| p.* else null;
}

fn htClone(src: *const abi.TkyMap, kind: u32) *abi.TkyMap {
    const dst = htAlloc(kind);
    if (src.len == 0) return dst;
    const max_slots = max_usize / @sizeOf(abi.TkyMapSlot);
    var ncap: usize = 16;
    while ((src.len + 1) * 10 >= ncap * 7) {
        if (ncap > max_slots / 2) rc.tky_oom_abort("tky_ht_clone");
        ncap *= 2;
    }
    const raw = rc.xcalloc(ncap, @sizeOf(abi.TkyMapSlot), "tky_ht_clone");
    const dslots: [*]abi.TkyMapSlot = @ptrCast(@alignCast(raw));
    dst.slots = dslots;
    dst.cap = ncap;
    const mask = ncap - 1;
    const sslots = src.slots.?;
    for (0..src.cap) |i| {
        if (sslots[i].state == slot_occupied) {
            const h = sslots[i].hash;
            var idx: usize = @as(usize, h) & mask;
            while (dslots[idx].state == slot_occupied) idx = (idx + 1) & mask;
            dslots[idx] = .{
                .state = slot_occupied,
                .hash = h,
                .key = rc.retain(sslots[i].key),
                .val = rc.retain(sslots[i].val),
            };
            dst.len += 1;
            dst.used += 1;
        }
    }
    return dst;
}

fn htClearFree(m: *abi.TkyMap) void {
    if (m.slots) |slots| {
        for (0..m.cap) |i| {
            if (slots[i].state == slot_occupied) {
                rc.release(slots[i].key);
                rc.release(slots[i].val);
            }
        }
        sys.free(@ptrCast(slots));
    }
    m.slots = null;
    m.len = 0;
    m.used = 0;
    m.cap = 0;
}

fn htClearReuse(m: *abi.TkyMap) void {
    if (m.slots) |slots| {
        for (0..m.cap) |i| {
            if (slots[i].state == slot_occupied) {
                rc.release(slots[i].key);
                rc.release(slots[i].val);
            }
        }
        if (m.cap <= 256) {
            @memset(slots[0..m.cap], .{});
            m.len = 0;
            m.used = 0;
            return;
        }
        sys.free(@ptrCast(slots));
    }
    m.slots = null;
    m.len = 0;
    m.used = 0;
    m.cap = 0;
}

fn cmpValC(a: *const anyopaque, b: *const anyopaque) callconv(.c) c_int {
    const va: *const abi.TkyVal = @ptrCast(@alignCast(a));
    const vb: *const abi.TkyVal = @ptrCast(@alignCast(b));
    return rc.valCmpImpl(va.*, vb.*);
}

fn cmpKvC(a: *const anyopaque, b: *const anyopaque) callconv(.c) c_int {
    const ka: *const KvPair = @ptrCast(@alignCast(a));
    const kb: *const KvPair = @ptrCast(@alignCast(b));
    return rc.valCmpImpl(ka.key, kb.key);
}

fn htCollectSortedKvs(m: *const abi.TkyMap) ?[*]KvPair {
    if (m.len == 0) return null;
    const raw = rc.xcalloc(m.len, @sizeOf(KvPair), "tky_ht_collect_kvs");
    const kvs: [*]KvPair = @ptrCast(@alignCast(raw));
    const slots = m.slots.?;
    var k: usize = 0;
    for (0..m.cap) |i| {
        if (slots[i].state == slot_occupied) {
            kvs[k] = .{ .key = slots[i].key, .val = slots[i].val };
            k += 1;
        }
    }
    if (k > 1) {
        rc.qsort(@ptrCast(kvs), k, @sizeOf(KvPair), cmpKvC);
    }
    return kvs;
}

fn htKeysArray(m: *const abi.TkyMap) abi.TkyVal {
    if (m.len == 0) return abi.tkyObj(&arrAlloc(abi.TKY_OBJ_ARRAY, 0).hdr);
    const arr = arrAlloc(abi.TKY_OBJ_ARRAY, m.len);
    const keys = arr.data.?;
    const slots = m.slots.?;
    var k: usize = 0;
    for (0..m.cap) |i| {
        if (slots[i].state == slot_occupied) {
            keys[k] = rc.retain(slots[i].key);
            k += 1;
        }
    }
    arr.len = k;
    if (k > 1) {
        rc.qsort(@ptrCast(keys), k, @sizeOf(abi.TkyVal), cmpValC);
    }
    return abi.tkyObj(&arr.hdr);
}

fn htValuesArray(m: *const abi.TkyMap) abi.TkyVal {
    const kvs = htCollectSortedKvs(m) orelse return abi.tkyObj(&arrAlloc(abi.TKY_OBJ_ARRAY, 0).hdr);
    defer sys.free(@ptrCast(kvs));
    const n = m.len;
    const arr = arrAlloc(abi.TKY_OBJ_ARRAY, n);
    const vals = arr.data.?;
    for (0..n) |i| vals[i] = rc.retain(kvs[i].val);
    arr.len = n;
    return abi.tkyObj(&arr.hdr);
}

fn htEntriesArray(m: *const abi.TkyMap) abi.TkyVal {
    const kvs = htCollectSortedKvs(m) orelse return abi.tkyObj(&arrAlloc(abi.TKY_OBJ_ARRAY, 0).hdr);
    defer sys.free(@ptrCast(kvs));
    const n = m.len;
    const arr = arrAlloc(abi.TKY_OBJ_ARRAY, n);
    const pairs = arr.data.?;
    for (0..n) |i| {
        const fs = [_]abi.TkyVal{ kvs[i].key, kvs[i].val };
        pairs[i] = rc.tky_box_new(abi.TKY_OBJ_TUPLE, 0, 2, &fs);
    }
    arr.len = n;
    return abi.tkyObj(&arr.hdr);
}

fn htHas(comptime kind: u32, handle: abi.TkyVal, key: abi.TkyVal) bool {
    const m = mapAs(handle, kind) orelse return false;
    return htFind(m, key) != null;
}

fn htGetOpt(comptime kind: u32, handle: abi.TkyVal, key: abi.TkyVal) abi.TkyVal {
    const m = mapAs(handle, kind) orelse return rc.tky_option_none();
    const found = htFind(m, key) orelse return rc.tky_option_none();
    return rc.tky_option_some(found);
}

fn htGetOr(comptime kind: u32, handle: abi.TkyVal, key: abi.TkyVal, def_val: abi.TkyVal) abi.TkyVal {
    const m = mapAs(handle, kind) orelse return rc.retain(def_val);
    const found = htFind(m, key) orelse return rc.retain(def_val);
    return rc.retain(found);
}

fn htCowSet(comptime kind: u32, handle: abi.TkyVal, key: abi.TkyVal, val: abi.TkyVal) abi.TkyVal {
    const m = mapAs(handle, kind) orelse {
        const nm = htAlloc(kind);
        htSetInplace(nm, key, val);
        return abi.tkyObj(&nm.hdr);
    };
    if (rc.isUnique(handle)) {
        if (abi.objMeta(&m.hdr).shared != abi.SHARED_LOCAL) {
            rc.tky_promote_shared_val(key);
            if (kind == abi.TKY_OBJ_IMAP) rc.tky_promote_shared_val(val);
        }
        rc.incCowReuse();
        htSetInplace(m, key, val);
        return rc.retain(handle);
    }
    const copy = htClone(m, kind);
    htSetInplace(copy, key, val);
    return abi.tkyObj(&copy.hdr);
}

fn htCowRemove(comptime kind: u32, handle: abi.TkyVal, key: abi.TkyVal) abi.TkyVal {
    const m = mapAs(handle, kind) orelse return abi.tkyObj(&htAlloc(kind).hdr);
    if (htFind(m, key) == null) return rc.retain(handle);
    if (rc.isUnique(handle)) {
        rc.incCowReuse();
        _ = htRemoveInplace(m, key);
        return rc.retain(handle);
    }
    const copy = htClone(m, kind);
    _ = htRemoveInplace(copy, key);
    return abi.tkyObj(&copy.hdr);
}

fn htConvertKind(comptime from_kind: u32, comptime to_kind: u32, handle: abi.TkyVal) abi.TkyVal {
    const m = mapAs(handle, from_kind) orelse return abi.tkyObj(&htAlloc(to_kind).hdr);
    if (rc.isUniqueObj(&m.hdr)) {
        m.hdr.kind = to_kind;
        rc.incCowReuse();
        return rc.retain(handle);
    }
    return abi.tkyObj(&htClone(m, to_kind).hdr);
}

// ============================================================================
// Immutable Map (12 C ABI exports)
// ============================================================================

pub export fn tky_imap_empty() callconv(.c) abi.TkyVal {
    return abi.tkyObj(&htAlloc(abi.TKY_OBJ_IMAP).hdr);
}

pub export fn tky_imap_len(map: abi.TkyVal) callconv(.c) i64 {
    const m = mapAs(map, abi.TKY_OBJ_IMAP) orelse return 0;
    return @intCast(m.len);
}

pub export fn tky_imap_has(map: abi.TkyVal, key: abi.TkyVal) callconv(.c) bool {
    return htHas(abi.TKY_OBJ_IMAP, map, key);
}

pub export fn tky_imap_get_opt(map: abi.TkyVal, key: abi.TkyVal) callconv(.c) abi.TkyVal {
    return htGetOpt(abi.TKY_OBJ_IMAP, map, key);
}

pub export fn tky_imap_get_or(map: abi.TkyVal, key: abi.TkyVal, def_val: abi.TkyVal) callconv(.c) abi.TkyVal {
    return htGetOr(abi.TKY_OBJ_IMAP, map, key, def_val);
}

pub export fn tky_imap_set(map: abi.TkyVal, key: abi.TkyVal, val: abi.TkyVal) callconv(.c) abi.TkyVal {
    return htCowSet(abi.TKY_OBJ_IMAP, map, key, val);
}

pub export fn tky_imap_remove(map: abi.TkyVal, key: abi.TkyVal) callconv(.c) abi.TkyVal {
    return htCowRemove(abi.TKY_OBJ_IMAP, map, key);
}

pub export fn tky_imap_keys_array(map: abi.TkyVal) callconv(.c) abi.TkyVal {
    const m = mapAs(map, abi.TKY_OBJ_IMAP) orelse return tky_array_empty();
    return htKeysArray(m);
}

pub export fn tky_imap_values_array(map: abi.TkyVal) callconv(.c) abi.TkyVal {
    const m = mapAs(map, abi.TKY_OBJ_IMAP) orelse return tky_array_empty();
    return htValuesArray(m);
}

pub export fn tky_imap_entries_array(map: abi.TkyVal) callconv(.c) abi.TkyVal {
    const m = mapAs(map, abi.TKY_OBJ_IMAP) orelse return tky_array_empty();
    return htEntriesArray(m);
}

pub export fn tky_imap_to_array(map: abi.TkyVal) callconv(.c) abi.TkyVal {
    return tky_imap_entries_array(map);
}

pub export fn tky_imap_from_array(arr: abi.TkyVal) callconv(.c) abi.TkyVal {
    const m = htAlloc(abi.TKY_OBJ_IMAP);
    const v = vecAs(arr, abi.TKY_OBJ_ARRAY) orelse return abi.tkyObj(&m.hdr);
    const is_aos = v.hdr.tag == abi.TKY_ARRAY_LAYOUT_AOS;
    for (0..v.len) |i| {
        const pair = if (is_aos) vecReadVal(v, i) else vecBorrowVal(v, i);
        const k = rc.tky_box_get(pair, 0);
        const val = rc.tky_box_get(pair, 1);
        htSetInplace(m, k, val);
        rc.release(k);
        rc.release(val);
        if (is_aos) rc.release(pair);
    }
    return abi.tkyObj(&m.hdr);
}

// ============================================================================
// Immutable Set (8 C ABI exports)
// ============================================================================

pub export fn tky_set_empty() callconv(.c) abi.TkyVal {
    return abi.tkyObj(&htAlloc(abi.TKY_OBJ_SET).hdr);
}

pub export fn tky_set_len(set: abi.TkyVal) callconv(.c) i64 {
    const s = mapAs(set, abi.TKY_OBJ_SET) orelse return 0;
    return @intCast(s.len);
}

pub export fn tky_set_has(set: abi.TkyVal, elem: abi.TkyVal) callconv(.c) bool {
    return htHas(abi.TKY_OBJ_SET, set, elem);
}

pub export fn tky_set_add(set: abi.TkyVal, elem: abi.TkyVal) callconv(.c) abi.TkyVal {
    return htCowSet(abi.TKY_OBJ_SET, set, elem, abi.tkyUnit());
}

pub export fn tky_set_remove(set: abi.TkyVal, elem: abi.TkyVal) callconv(.c) abi.TkyVal {
    return htCowRemove(abi.TKY_OBJ_SET, set, elem);
}

pub export fn tky_set_union(a: abi.TkyVal, b: abi.TkyVal) callconv(.c) abi.TkyVal {
    const ma = mapAs(a, abi.TKY_OBJ_SET);
    const mb = mapAs(b, abi.TKY_OBJ_SET);
    if (ma == null and mb == null) return tky_set_empty();
    if (ma == null or ma.?.len == 0) return rc.retain(b);
    if (mb == null or mb.?.len == 0) return rc.retain(a);
    const src_a = ma.?;
    const src_b = mb.?;
    const b_slots = src_b.slots.?;
    if (rc.isUnique(a) and a.payload.obj != b.payload.obj) {
        if (abi.objMeta(&src_a.hdr).shared != abi.SHARED_LOCAL) {
            for (0..src_b.cap) |i| {
                if (b_slots[i].state == slot_occupied) rc.tky_promote_shared_val(b_slots[i].key);
            }
        }
        rc.incCowReuse();
        for (0..src_b.cap) |i| {
            if (b_slots[i].state == slot_occupied) htSetInplace(src_a, b_slots[i].key, abi.tkyUnit());
        }
        return rc.retain(a);
    }
    const dst = htClone(src_a, abi.TKY_OBJ_SET);
    for (0..src_b.cap) |i| {
        if (b_slots[i].state == slot_occupied) htSetInplace(dst, b_slots[i].key, abi.tkyUnit());
    }
    return abi.tkyObj(&dst.hdr);
}

pub export fn tky_set_diff(a: abi.TkyVal, b: abi.TkyVal) callconv(.c) abi.TkyVal {
    const ma = mapAs(a, abi.TKY_OBJ_SET) orelse return tky_set_empty();
    if (ma.len == 0) return tky_set_empty();
    const mb = mapAs(b, abi.TKY_OBJ_SET) orelse return rc.retain(a);
    if (mb.len == 0) return rc.retain(a);
    const dst = htAlloc(abi.TKY_OBJ_SET);
    const a_slots = ma.slots.?;
    for (0..ma.cap) |i| {
        if (a_slots[i].state == slot_occupied and htFind(mb, a_slots[i].key) == null) {
            htSetInplace(dst, a_slots[i].key, abi.tkyUnit());
        }
    }
    return abi.tkyObj(&dst.hdr);
}

pub export fn tky_set_from_array(arr: abi.TkyVal) callconv(.c) abi.TkyVal {
    const s = htAlloc(abi.TKY_OBJ_SET);
    const v = vecAs(arr, abi.TKY_OBJ_ARRAY) orelse return abi.tkyObj(&s.hdr);
    const is_aos = v.hdr.tag == abi.TKY_ARRAY_LAYOUT_AOS;
    for (0..v.len) |i| {
        const elem = if (is_aos) vecReadVal(v, i) else vecBorrowVal(v, i);
        htSetInplace(s, elem, abi.tkyUnit());
        if (is_aos) rc.release(elem);
    }
    return abi.tkyObj(&s.hdr);
}

pub export fn tky_set_to_array(set: abi.TkyVal) callconv(.c) abi.TkyVal {
    const s = mapAs(set, abi.TKY_OBJ_SET) orelse return tky_array_empty();
    return htKeysArray(s);
}

// ============================================================================
// MutableMap (13 C ABI exports)
// ============================================================================

pub export fn tky_mut_map_new() callconv(.c) abi.TkyVal {
    return abi.tkyObj(&htAlloc(abi.TKY_OBJ_MUT_MAP).hdr);
}

pub export fn tky_mut_map_with_capacity(cap: i64) callconv(.c) abi.TkyVal {
    return abi.tkyObj(&htAllocCap(abi.TKY_OBJ_MUT_MAP, cap).hdr);
}

pub export fn tky_mut_map_len(map: abi.TkyVal) callconv(.c) i64 {
    const m = mapAs(map, abi.TKY_OBJ_MUT_MAP) orelse return 0;
    return @intCast(m.len);
}

pub export fn tky_mut_map_has(map: abi.TkyVal, key: abi.TkyVal) callconv(.c) bool {
    return htHas(abi.TKY_OBJ_MUT_MAP, map, key);
}

pub export fn tky_mut_map_get_opt(map: abi.TkyVal, key: abi.TkyVal) callconv(.c) abi.TkyVal {
    return htGetOpt(abi.TKY_OBJ_MUT_MAP, map, key);
}

pub export fn tky_mut_map_get_or(map: abi.TkyVal, key: abi.TkyVal, def_val: abi.TkyVal) callconv(.c) abi.TkyVal {
    return htGetOr(abi.TKY_OBJ_MUT_MAP, map, key, def_val);
}

pub export fn tky_mut_map_set(map: abi.TkyVal, key: abi.TkyVal, val: abi.TkyVal) callconv(.c) void {
    const m = mapAs(map, abi.TKY_OBJ_MUT_MAP) orelse return;
    if (abi.objMeta(&m.hdr).shared != abi.SHARED_LOCAL) {
        rc.tky_promote_shared_val(key);
        rc.tky_promote_shared_val(val);
    }
    htSetInplace(m, key, val);
}

pub export fn tky_mut_map_remove(map: abi.TkyVal, key: abi.TkyVal) callconv(.c) void {
    const m = mapAs(map, abi.TKY_OBJ_MUT_MAP) orelse return;
    _ = htRemoveInplace(m, key);
}

pub export fn tky_mut_map_clear(map: abi.TkyVal) callconv(.c) void {
    const m = mapAs(map, abi.TKY_OBJ_MUT_MAP) orelse return;
    htClearReuse(m);
}

pub export fn tky_mut_map_keys_array(map: abi.TkyVal) callconv(.c) abi.TkyVal {
    const m = mapAs(map, abi.TKY_OBJ_MUT_MAP) orelse return tky_array_empty();
    return htKeysArray(m);
}

pub export fn tky_mut_map_values_array(map: abi.TkyVal) callconv(.c) abi.TkyVal {
    const m = mapAs(map, abi.TKY_OBJ_MUT_MAP) orelse return tky_array_empty();
    return htValuesArray(m);
}

pub export fn tky_mut_map_to_map(map: abi.TkyVal) callconv(.c) abi.TkyVal {
    return htConvertKind(abi.TKY_OBJ_MUT_MAP, abi.TKY_OBJ_IMAP, map);
}

pub export fn tky_mut_map_from_map(map: abi.TkyVal) callconv(.c) abi.TkyVal {
    return htConvertKind(abi.TKY_OBJ_IMAP, abi.TKY_OBJ_MUT_MAP, map);
}

// ============================================================================
// MutableSet (10 C ABI exports)
// ============================================================================

pub export fn tky_mut_set_new() callconv(.c) abi.TkyVal {
    return abi.tkyObj(&htAlloc(abi.TKY_OBJ_MUT_SET).hdr);
}

pub export fn tky_mut_set_with_capacity(cap: i64) callconv(.c) abi.TkyVal {
    return abi.tkyObj(&htAllocCap(abi.TKY_OBJ_MUT_SET, cap).hdr);
}

pub export fn tky_mut_set_len(set: abi.TkyVal) callconv(.c) i64 {
    const s = mapAs(set, abi.TKY_OBJ_MUT_SET) orelse return 0;
    return @intCast(s.len);
}

pub export fn tky_mut_set_has(set: abi.TkyVal, elem: abi.TkyVal) callconv(.c) bool {
    return htHas(abi.TKY_OBJ_MUT_SET, set, elem);
}

pub export fn tky_mut_set_add(set: abi.TkyVal, elem: abi.TkyVal) callconv(.c) void {
    const s = mapAs(set, abi.TKY_OBJ_MUT_SET) orelse return;
    if (abi.objMeta(&s.hdr).shared != abi.SHARED_LOCAL) {
        rc.tky_promote_shared_val(elem);
    }
    htSetInplace(s, elem, abi.tkyUnit());
}

pub export fn tky_mut_set_remove(set: abi.TkyVal, elem: abi.TkyVal) callconv(.c) void {
    const s = mapAs(set, abi.TKY_OBJ_MUT_SET) orelse return;
    _ = htRemoveInplace(s, elem);
}

pub export fn tky_mut_set_clear(set: abi.TkyVal) callconv(.c) void {
    const s = mapAs(set, abi.TKY_OBJ_MUT_SET) orelse return;
    htClearReuse(s);
}

pub export fn tky_mut_set_to_set(set: abi.TkyVal) callconv(.c) abi.TkyVal {
    return htConvertKind(abi.TKY_OBJ_MUT_SET, abi.TKY_OBJ_SET, set);
}

pub export fn tky_mut_set_from_set(set: abi.TkyVal) callconv(.c) abi.TkyVal {
    return htConvertKind(abi.TKY_OBJ_SET, abi.TKY_OBJ_MUT_SET, set);
}

pub export fn tky_mut_set_to_array(set: abi.TkyVal) callconv(.c) abi.TkyVal {
    const s = mapAs(set, abi.TKY_OBJ_MUT_SET) orelse return tky_array_empty();
    return htKeysArray(s);
}

const array_ops = @import("array_ops.zig");
pub const tky_array_empty = array_ops.tky_array_empty;
pub const tky_array_new = array_ops.tky_array_new;
pub const tky_array_new_layout = array_ops.tky_array_new_layout;
pub const tky_array_len = array_ops.tky_array_len;
pub const tky_array_get = array_ops.tky_array_get;
pub const tky_array_get_opt = array_ops.tky_array_get_opt;
pub const tky_array_get_or = array_ops.tky_array_get_or;
pub const tky_array_push = array_ops.tky_array_push;
pub const tky_array_set = array_ops.tky_array_set;
pub const tky_array_set_opt = array_ops.tky_array_set_opt;
pub const tky_array_unsafe_set = array_ops.tky_array_unsafe_set;
pub const tky_array_slice_opt = array_ops.tky_array_slice_opt;
pub const tky_array_slice_clamped = array_ops.tky_array_slice_clamped;
pub const tky_array_unsafe_slice = array_ops.tky_array_unsafe_slice;
pub const tky_array_concat = array_ops.tky_array_concat;
pub const tky_array_map = array_ops.tky_array_map;
pub const tky_array_fold = array_ops.tky_array_fold;
pub const tky_array_filter = array_ops.tky_array_filter;
pub const tky_array_concat_chunks = array_ops.tky_array_concat_chunks;
pub const tky_array_tabulate = array_ops.tky_array_tabulate;
pub const tky_array_map_with_index = array_ops.tky_array_map_with_index;
pub const parChunkWorker = array_ops.parChunkWorker;
pub const ParallelPrep = array_ops.ParallelPrep;
pub const runParallelSequential = array_ops.runParallelSequential;
pub const prepareParallelChunks = array_ops.prepareParallelChunks;
pub const finishParallelChunks = array_ops.finishParallelChunks;
pub const tky_array_parallel_fill = array_ops.tky_array_parallel_fill;
pub const tky_array_parallel_map = array_ops.tky_array_parallel_map;
pub const tky_array_parallel_map_with_index = array_ops.tky_array_parallel_map_with_index;
pub const tky_array_parallel_fill_chunked = array_ops.tky_array_parallel_fill_chunked;
pub const tky_array_parallel_map_chunked = array_ops.tky_array_parallel_map_chunked;
pub const tky_array_parallel_map_with_index_chunked = array_ops.tky_array_parallel_map_with_index_chunked;
pub const tky_mut_array_new = array_ops.tky_mut_array_new;
pub const tky_mut_array_with_capacity = array_ops.tky_mut_array_with_capacity;
pub const tky_mut_array_get_opt = array_ops.tky_mut_array_get_opt;
pub const tky_mut_array_get_or = array_ops.tky_mut_array_get_or;
pub const tky_mut_array_set = array_ops.tky_mut_array_set;
pub const tky_mut_array_set_opt = array_ops.tky_mut_array_set_opt;
pub const tky_mut_array_push_slow = array_ops.tky_mut_array_push_slow;
pub const tky_mut_array_push = array_ops.tky_mut_array_push;
pub const tky_mut_array_pop = array_ops.tky_mut_array_pop;
pub const tky_mut_array_clear = array_ops.tky_mut_array_clear;
pub const tky_mut_array_to_array = array_ops.tky_mut_array_to_array;
pub const tky_mut_array_from_array = array_ops.tky_mut_array_from_array;
pub const tky_mut_array_from_array_layout = array_ops.tky_mut_array_from_array_layout;
const packed_arrays = @import("packed_arrays.zig");
pub const tky_array_empty_i64 = packed_arrays.tky_array_empty_i64;
pub const tky_array_empty_f64 = packed_arrays.tky_array_empty_f64;
pub const tky_array_push_i64_obj = packed_arrays.tky_array_push_i64_obj;
pub const tky_array_push_f64_obj = packed_arrays.tky_array_push_f64_obj;
pub const tky_array_push_i64 = packed_arrays.tky_array_push_i64;
pub const tky_array_push_f64 = packed_arrays.tky_array_push_f64;
pub const tky_array_unsafe_set_i64_obj = packed_arrays.tky_array_unsafe_set_i64_obj;
pub const tky_array_unsafe_set_f64_obj = packed_arrays.tky_array_unsafe_set_f64_obj;
pub const tky_array_unsafe_set_i64 = packed_arrays.tky_array_unsafe_set_i64;
pub const tky_array_unsafe_set_f64 = packed_arrays.tky_array_unsafe_set_f64;
pub const tky_array_set_i64_obj = packed_arrays.tky_array_set_i64_obj;
pub const tky_array_set_f64_obj = packed_arrays.tky_array_set_f64_obj;
pub const tky_array_set_i64 = packed_arrays.tky_array_set_i64;
pub const tky_array_set_f64 = packed_arrays.tky_array_set_f64;
pub const tky_mut_array_new_i64 = packed_arrays.tky_mut_array_new_i64;
pub const tky_mut_array_new_f64 = packed_arrays.tky_mut_array_new_f64;
pub const tky_mut_array_with_capacity_i64 = packed_arrays.tky_mut_array_with_capacity_i64;
pub const tky_mut_array_with_capacity_f64 = packed_arrays.tky_mut_array_with_capacity_f64;
pub const tky_mut_array_push_i64_slow = packed_arrays.tky_mut_array_push_i64_slow;
pub const tky_mut_array_push_f64_slow = packed_arrays.tky_mut_array_push_f64_slow;
pub const tky_array_empty_layout = packed_arrays.tky_array_empty_layout;
pub const tky_mut_array_new_layout = packed_arrays.tky_mut_array_new_layout;
pub const tky_mut_array_with_capacity_layout = packed_arrays.tky_mut_array_with_capacity_layout;
pub const tky_array_push_i64_layout_obj = packed_arrays.tky_array_push_i64_layout_obj;
pub const tky_array_push_i64_layout = packed_arrays.tky_array_push_i64_layout;
pub const tky_array_push_f32_obj = packed_arrays.tky_array_push_f32_obj;
pub const tky_array_push_f32 = packed_arrays.tky_array_push_f32;
pub const tky_array_unsafe_set_i64_layout_obj = packed_arrays.tky_array_unsafe_set_i64_layout_obj;
pub const tky_array_unsafe_set_i64_layout = packed_arrays.tky_array_unsafe_set_i64_layout;
pub const tky_array_set_i64_layout_obj = packed_arrays.tky_array_set_i64_layout_obj;
pub const tky_array_set_i64_layout = packed_arrays.tky_array_set_i64_layout;
pub const tky_array_unsafe_set_f32_obj = packed_arrays.tky_array_unsafe_set_f32_obj;
pub const tky_array_unsafe_set_f32 = packed_arrays.tky_array_unsafe_set_f32;
pub const tky_array_set_f32_obj = packed_arrays.tky_array_set_f32_obj;
pub const tky_array_set_f32 = packed_arrays.tky_array_set_f32;
pub const tky_mut_array_push_i64_layout_slow = packed_arrays.tky_mut_array_push_i64_layout_slow;
pub const tky_mut_array_push_f32_slow = packed_arrays.tky_mut_array_push_f32_slow;
pub const tky_array_ensure_layout_obj = packed_arrays.tky_array_ensure_layout_obj;
pub const tky_array_ensure_layout = packed_arrays.tky_array_ensure_layout;
pub const tky_mut_array_ensure_layout_obj_inplace = packed_arrays.tky_mut_array_ensure_layout_obj_inplace;
pub const tky_vec_read_val_obj_out = packed_arrays.tky_vec_read_val_obj_out;
pub const tky_array_empty_aos = packed_arrays.tky_array_empty_aos;
pub const tky_mut_array_new_aos = packed_arrays.tky_mut_array_new_aos;
pub const tky_mut_array_with_capacity_aos = packed_arrays.tky_mut_array_with_capacity_aos;
pub const tky_mut_array_from_array_aos = packed_arrays.tky_mut_array_from_array_aos;
pub const tky_mut_array_push_aos_slow = packed_arrays.tky_mut_array_push_aos_slow;
pub const tky_mut_array_set_aos_slow = packed_arrays.tky_mut_array_set_aos_slow;
pub const tky_array_push_aos_obj = packed_arrays.tky_array_push_aos_obj;
pub const tky_array_push_aos = packed_arrays.tky_array_push_aos;
pub const tky_array_unsafe_set_aos_obj = packed_arrays.tky_array_unsafe_set_aos_obj;
pub const tky_array_unsafe_set_aos = packed_arrays.tky_array_unsafe_set_aos;
pub const tky_array_set_aos_obj = packed_arrays.tky_array_set_aos_obj;
pub const tky_array_set_aos = packed_arrays.tky_array_set_aos;
pub const tky_array_ensure_layout_aos_obj = packed_arrays.tky_array_ensure_layout_aos_obj;
pub const tky_array_ensure_layout_aos = packed_arrays.tky_array_ensure_layout_aos;
pub const tky_mut_array_ensure_layout_aos_obj_inplace = packed_arrays.tky_mut_array_ensure_layout_aos_obj_inplace;
pub const tky_mut_array_ensure_layout_aos_inplace = packed_arrays.tky_mut_array_ensure_layout_aos_inplace;
pub const tky_vec_get_aos_slow_obj = packed_arrays.tky_vec_get_aos_slow_obj;
comptime {
    _ = @import("array_ops.zig");
}
comptime {
    _ = @import("packed_arrays.zig");
}
