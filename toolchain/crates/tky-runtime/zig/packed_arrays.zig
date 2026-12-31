const std = @import("std");
const is_wasm = @import("builtin").target.cpu.arch.isWasm();
const abi = @import("abi.zig");
const rc = @import("rc.zig");
const sys = if (is_wasm) @import("libc_wasm32.zig") else std.c;
const collections = @import("collections.zig");
const max_usize = collections.max_usize;
const capacityHint = collections.capacityHint;
const promoteIfShared = collections.promoteIfShared;
const vecElemSize = collections.vecElemSize;
const max_aos_stack_bytes = collections.max_aos_stack_bytes;
const aosElemPtrMut = collections.aosElemPtrMut;
const aosElemPtrConst = collections.aosElemPtrConst;
const aosBoxElem = collections.aosBoxElem;
const aosDropElem = collections.aosDropElem;
const aosRetainElem = collections.aosRetainElem;
const aosPromoteElem = collections.aosPromoteElem;
const aosTempAlloc = collections.aosTempAlloc;
const aosTempFree = collections.aosTempFree;
const aosUnboxInto = collections.aosUnboxInto;
const vecTypedData = collections.vecTypedData;
const vecI64Data = collections.vecI64Data;
const vecF64Data = collections.vecF64Data;
const vecReadVal = collections.vecReadVal;
const valMatchesLayout = collections.valMatchesLayout;
const vecWriteFlatSlotAssumeMatch = collections.vecWriteFlatSlotAssumeMatch;
const vecPromoteToBoxed = collections.vecPromoteToBoxed;
const arrAllocAos = collections.arrAllocAos;
const arrAllocLayout = collections.arrAllocLayout;
const vecEnsureCapOrAbort = collections.vecEnsureCapOrAbort;
const arrClone = collections.arrClone;
const arrCloneBoxed = collections.arrCloneBoxed;
const mutArraySetUnchecked = collections.mutArraySetUnchecked;
const vecConvertKind = collections.vecConvertKind;
const array_ops = @import("array_ops.zig");
const tky_mut_array_push_slow = array_ops.tky_mut_array_push_slow;

// ============================================================================
// Additive Flat Unboxed Array / MutableArray C ABI Exports (8 B/elem)
// ============================================================================

fn flatBoxedVal(comptime layout: u32, val: if (layout == abi.TKY_ARRAY_LAYOUT_I64) i64 else f64) abi.TkyVal {
    return if (layout == abi.TKY_ARRAY_LAYOUT_I64) abi.tkyInt(val) else abi.tkyF64(val);
}

fn flatWriteAt(comptime layout: u32, v: *abi.TkyVec, idx: usize, val: if (layout == abi.TKY_ARRAY_LAYOUT_I64) i64 else f64) void {
    if (layout == abi.TKY_ARRAY_LAYOUT_I64) {
        vecI64Data(v)[idx] = val;
    } else {
        vecF64Data(v)[idx] = val;
    }
}

fn arrayPushTypedObj(
    comptime layout: u32,
    obj: ?*abi.TkyObjHeader,
    val: if (layout == abi.TKY_ARRAY_LAYOUT_I64) i64 else f64,
    ctx: [*:0]const u8,
) *abi.TkyObjHeader {
    const o = obj orelse {
        const nv = arrAllocLayout(abi.TKY_OBJ_ARRAY, layout, 8);
        flatWriteAt(layout, nv, 0, val);
        nv.len = 1;
        return &nv.hdr;
    };
    if (o.kind != abi.TKY_OBJ_ARRAY) {
        const nv = arrAllocLayout(abi.TKY_OBJ_ARRAY, layout, 8);
        flatWriteAt(layout, nv, 0, val);
        nv.len = 1;
        return &nv.hdr;
    }
    const v: *abi.TkyVec = @ptrCast(@alignCast(o));
    if (rc.isUniqueObj(&v.hdr)) {
        if (v.hdr.tag == abi.TKY_ARRAY_LAYOUT_VAL and v.len == 0 and v.data == null) {
            v.hdr.tag = layout;
        }
        rc.incCowReuse();
        if (v.hdr.tag == layout) {
            if (v.len == v.cap) {
                if (v.cap > (max_usize / 8) / 2) rc.tky_oom_abort(ctx);
                const ncap: usize = if (v.cap == 0) 8 else v.cap * 2;
                vecEnsureCapOrAbort(v, ncap, ctx);
            }
            flatWriteAt(layout, v, v.len, val);
            v.len += 1;
            return rc.retainObj(&v.hdr).?;
        }
        if (v.hdr.tag != abi.TKY_ARRAY_LAYOUT_VAL) {
            vecPromoteToBoxed(v);
        }
        if (v.len == v.cap) {
            if (v.cap > (max_usize / @sizeOf(abi.TkyVal)) / 2) rc.tky_oom_abort(ctx);
            const ncap: usize = if (v.cap == 0) 8 else v.cap * 2;
            vecEnsureCapOrAbort(v, ncap, ctx);
        }
        v.data.?[v.len] = flatBoxedVal(layout, val);
        v.len += 1;
        return rc.retainObj(&v.hdr).?;
    }
    const ncap = @max(v.len + 1, 8);
    if (v.hdr.tag == layout) {
        const nv = arrClone(v, abi.TKY_OBJ_ARRAY, ncap);
        flatWriteAt(layout, nv, nv.len, val);
        nv.len += 1;
        return &nv.hdr;
    }
    if (v.hdr.tag == abi.TKY_ARRAY_LAYOUT_VAL and v.len == 0) {
        const nv = arrAllocLayout(abi.TKY_OBJ_ARRAY, layout, ncap);
        flatWriteAt(layout, nv, 0, val);
        nv.len = 1;
        return &nv.hdr;
    }
    const nv = arrCloneBoxed(v, abi.TKY_OBJ_ARRAY, ncap);
    nv.data.?[nv.len] = flatBoxedVal(layout, val);
    nv.len += 1;
    return &nv.hdr;
}

fn arraySetTypedInPlaceOrClone(
    comptime layout: u32,
    v: *abi.TkyVec,
    idx: usize,
    val: if (layout == abi.TKY_ARRAY_LAYOUT_I64) i64 else f64,
) *abi.TkyObjHeader {
    if (rc.isUniqueObj(&v.hdr)) {
        rc.incCowReuse();
        if (v.hdr.tag == layout) {
            flatWriteAt(layout, v, idx, val);
        } else {
            if (v.hdr.tag != abi.TKY_ARRAY_LAYOUT_VAL) {
                vecPromoteToBoxed(v);
            }
            rc.release(v.data.?[idx]);
            v.data.?[idx] = flatBoxedVal(layout, val);
        }
        return rc.retainObj(&v.hdr).?;
    }
    if (v.hdr.tag == layout) {
        const copy = arrClone(v, abi.TKY_OBJ_ARRAY, v.len);
        flatWriteAt(layout, copy, idx, val);
        return &copy.hdr;
    }
    const copy = arrCloneBoxed(v, abi.TKY_OBJ_ARRAY, v.len);
    rc.release(copy.data.?[idx]);
    copy.data.?[idx] = flatBoxedVal(layout, val);
    return &copy.hdr;
}

fn arrayUnsafeSetTypedObj(
    comptime layout: u32,
    obj: ?*abi.TkyObjHeader,
    idx: i64,
    val: if (layout == abi.TKY_ARRAY_LAYOUT_I64) i64 else f64,
) *abi.TkyObjHeader {
    const o = obj orelse rc.tky_bounds_trap("Array", idx, 0);
    if (o.kind != abi.TKY_OBJ_ARRAY) rc.tky_bounds_trap("Array", idx, 0);
    const v: *abi.TkyVec = @ptrCast(@alignCast(o));
    if (idx < 0 or @as(u64, @bitCast(idx)) >= v.len) {
        rc.tky_bounds_trap("Array", idx, @intCast(v.len));
    }
    return arraySetTypedInPlaceOrClone(layout, v, @intCast(idx), val);
}

fn arraySetTypedObj(
    comptime layout: u32,
    obj: ?*abi.TkyObjHeader,
    idx: i64,
    val: if (layout == abi.TKY_ARRAY_LAYOUT_I64) i64 else f64,
) abi.TkyVal {
    const o = obj orelse return rc.tky_option_none();
    if (o.kind != abi.TKY_OBJ_ARRAY) return rc.tky_option_none();
    const v: *abi.TkyVec = @ptrCast(@alignCast(o));
    if (idx < 0 or @as(u64, @bitCast(idx)) >= v.len) return rc.tky_option_none();
    const updated = abi.tkyObj(arraySetTypedInPlaceOrClone(layout, v, @intCast(idx), val));
    const opt = rc.tky_option_some(updated);
    rc.release(updated);
    return opt;
}

fn mutArrayPushTypedSlow(
    comptime layout: u32,
    v: *abi.TkyVec,
    val: if (layout == abi.TKY_ARRAY_LAYOUT_I64) i64 else f64,
    ctx: [*:0]const u8,
) void {
    if (v.hdr.tag == abi.TKY_ARRAY_LAYOUT_VAL and v.len == 0 and v.data == null) {
        v.hdr.tag = layout;
    }
    if (v.hdr.tag == layout) {
        if (v.len == v.cap) {
            if (v.cap > (max_usize / 8) / 2) rc.tky_oom_abort(ctx);
            const ncap: usize = if (v.cap == 0) 8 else v.cap * 2;
            vecEnsureCapOrAbort(v, ncap, ctx);
        }
        flatWriteAt(layout, v, v.len, val);
        v.len += 1;
        return;
    }
    tky_mut_array_push_slow(v, flatBoxedVal(layout, val));
}

pub export fn tky_array_empty_i64() callconv(.c) abi.TkyVal {
    return abi.tkyObj(&arrAllocLayout(abi.TKY_OBJ_ARRAY, abi.TKY_ARRAY_LAYOUT_I64, 0).hdr);
}

pub export fn tky_array_empty_f64() callconv(.c) abi.TkyVal {
    return abi.tkyObj(&arrAllocLayout(abi.TKY_OBJ_ARRAY, abi.TKY_ARRAY_LAYOUT_F64, 0).hdr);
}

pub export fn tky_array_push_i64_obj(obj: ?*abi.TkyObjHeader, val: i64) callconv(.c) *abi.TkyObjHeader {
    return arrayPushTypedObj(abi.TKY_ARRAY_LAYOUT_I64, obj, val, "tky_array_push_i64");
}

pub export fn tky_array_push_f64_obj(obj: ?*abi.TkyObjHeader, val: f64) callconv(.c) *abi.TkyObjHeader {
    return arrayPushTypedObj(abi.TKY_ARRAY_LAYOUT_F64, obj, val, "tky_array_push_f64");
}

pub export fn tky_array_push_i64(arr: abi.TkyVal, val: i64) callconv(.c) abi.TkyVal {
    return abi.tkyObj(tky_array_push_i64_obj(abi.tkyValAsObj(arr, abi.TKY_OBJ_ARRAY), val));
}

pub export fn tky_array_push_f64(arr: abi.TkyVal, val: f64) callconv(.c) abi.TkyVal {
    return abi.tkyObj(tky_array_push_f64_obj(abi.tkyValAsObj(arr, abi.TKY_OBJ_ARRAY), val));
}

pub export fn tky_array_unsafe_set_i64_obj(obj: ?*abi.TkyObjHeader, idx: i64, val: i64) callconv(.c) *abi.TkyObjHeader {
    return arrayUnsafeSetTypedObj(abi.TKY_ARRAY_LAYOUT_I64, obj, idx, val);
}

pub export fn tky_array_unsafe_set_f64_obj(obj: ?*abi.TkyObjHeader, idx: i64, val: f64) callconv(.c) *abi.TkyObjHeader {
    return arrayUnsafeSetTypedObj(abi.TKY_ARRAY_LAYOUT_F64, obj, idx, val);
}

pub export fn tky_array_unsafe_set_i64(arr: abi.TkyVal, idx: i64, val: i64) callconv(.c) abi.TkyVal {
    return abi.tkyObj(tky_array_unsafe_set_i64_obj(abi.tkyValAsObj(arr, abi.TKY_OBJ_ARRAY), idx, val));
}

pub export fn tky_array_unsafe_set_f64(arr: abi.TkyVal, idx: i64, val: f64) callconv(.c) abi.TkyVal {
    return abi.tkyObj(tky_array_unsafe_set_f64_obj(abi.tkyValAsObj(arr, abi.TKY_OBJ_ARRAY), idx, val));
}

pub export fn tky_array_set_i64_obj(obj: ?*abi.TkyObjHeader, idx: i64, val: i64) callconv(.c) abi.TkyVal {
    return arraySetTypedObj(abi.TKY_ARRAY_LAYOUT_I64, obj, idx, val);
}

pub export fn tky_array_set_f64_obj(obj: ?*abi.TkyObjHeader, idx: i64, val: f64) callconv(.c) abi.TkyVal {
    return arraySetTypedObj(abi.TKY_ARRAY_LAYOUT_F64, obj, idx, val);
}

pub export fn tky_array_set_i64(arr: abi.TkyVal, idx: i64, val: i64) callconv(.c) abi.TkyVal {
    return tky_array_set_i64_obj(abi.tkyValAsObj(arr, abi.TKY_OBJ_ARRAY), idx, val);
}

pub export fn tky_array_set_f64(arr: abi.TkyVal, idx: i64, val: f64) callconv(.c) abi.TkyVal {
    return tky_array_set_f64_obj(abi.tkyValAsObj(arr, abi.TKY_OBJ_ARRAY), idx, val);
}

pub export fn tky_mut_array_new_i64() callconv(.c) abi.TkyVal {
    return abi.tkyObj(&arrAllocLayout(abi.TKY_OBJ_MUT_ARRAY, abi.TKY_ARRAY_LAYOUT_I64, 0).hdr);
}

pub export fn tky_mut_array_new_f64() callconv(.c) abi.TkyVal {
    return abi.tkyObj(&arrAllocLayout(abi.TKY_OBJ_MUT_ARRAY, abi.TKY_ARRAY_LAYOUT_F64, 0).hdr);
}

pub export fn tky_mut_array_with_capacity_i64(cap: i64) callconv(.c) abi.TkyVal {
    return abi.tkyObj(&arrAllocLayout(abi.TKY_OBJ_MUT_ARRAY, abi.TKY_ARRAY_LAYOUT_I64, capacityHint(cap)).hdr);
}

pub export fn tky_mut_array_with_capacity_f64(cap: i64) callconv(.c) abi.TkyVal {
    return abi.tkyObj(&arrAllocLayout(abi.TKY_OBJ_MUT_ARRAY, abi.TKY_ARRAY_LAYOUT_F64, capacityHint(cap)).hdr);
}

pub export fn tky_mut_array_push_i64_slow(v: *abi.TkyVec, val: i64) callconv(.c) void {
    mutArrayPushTypedSlow(abi.TKY_ARRAY_LAYOUT_I64, v, val, "tky_mut_array_push_i64_slow");
}

pub export fn tky_mut_array_push_f64_slow(v: *abi.TkyVec, val: f64) callconv(.c) void {
    mutArrayPushTypedSlow(abi.TKY_ARRAY_LAYOUT_F64, v, val, "tky_mut_array_push_f64_slow");
}

// ============================================================================
// Narrow & Unified Packed Array / MutableArray C ABI Exports (1B/2B/4B/8B)
// ============================================================================

pub inline fn isFlatLayoutId(layout: u32) bool {
    return layout >= abi.TKY_ARRAY_LAYOUT_I64 and layout <= abi.TKY_ARRAY_LAYOUT_U64;
}

inline fn boxedValFromI64Layout(layout: u32, val: i64) abi.TkyVal {
    return switch (layout) {
        abi.TKY_ARRAY_LAYOUT_I8 => abi.tkyInt(@as(i64, @as(i8, @truncate(val)))),
        abi.TKY_ARRAY_LAYOUT_I16 => abi.tkyInt(@as(i64, @as(i16, @truncate(val)))),
        abi.TKY_ARRAY_LAYOUT_I32 => abi.tkyInt(@as(i64, @as(i32, @truncate(val)))),
        abi.TKY_ARRAY_LAYOUT_I64 => abi.tkyInt(val),
        abi.TKY_ARRAY_LAYOUT_U8 => abi.tkyUint(@as(u64, @as(u8, @truncate(@as(u64, @bitCast(val)))))),
        abi.TKY_ARRAY_LAYOUT_U16 => abi.tkyUint(@as(u64, @as(u16, @truncate(@as(u64, @bitCast(val)))))),
        abi.TKY_ARRAY_LAYOUT_U32 => abi.tkyUint(@as(u64, @as(u32, @truncate(@as(u64, @bitCast(val)))))),
        abi.TKY_ARRAY_LAYOUT_U64 => abi.tkyUint(@as(u64, @bitCast(val))),
        abi.TKY_ARRAY_LAYOUT_BOOL => abi.tkyBool(val != 0),
        else => abi.tkyInt(val),
    };
}

inline fn writePackedI64Layout(layout: u32, v: *abi.TkyVec, idx: usize, val: i64) void {
    switch (layout) {
        abi.TKY_ARRAY_LAYOUT_I8 => vecTypedData(i8, v)[idx] = @truncate(val),
        abi.TKY_ARRAY_LAYOUT_U8 => vecTypedData(u8, v)[idx] = @truncate(@as(u64, @bitCast(val))),
        abi.TKY_ARRAY_LAYOUT_BOOL => vecTypedData(u8, v)[idx] = @intFromBool(val != 0),
        abi.TKY_ARRAY_LAYOUT_I16 => vecTypedData(i16, v)[idx] = @truncate(val),
        abi.TKY_ARRAY_LAYOUT_U16 => vecTypedData(u16, v)[idx] = @truncate(@as(u64, @bitCast(val))),
        abi.TKY_ARRAY_LAYOUT_I32 => vecTypedData(i32, v)[idx] = @truncate(val),
        abi.TKY_ARRAY_LAYOUT_U32 => vecTypedData(u32, v)[idx] = @truncate(@as(u64, @bitCast(val))),
        abi.TKY_ARRAY_LAYOUT_I64 => vecI64Data(v)[idx] = val,
        abi.TKY_ARRAY_LAYOUT_U64 => vecTypedData(u64, v)[idx] = @bitCast(val),
        else => unreachable,
    }
}

pub export fn tky_array_empty_layout(layout: u32) callconv(.c) abi.TkyVal {
    const eff = if (isFlatLayoutId(layout)) layout else abi.TKY_ARRAY_LAYOUT_VAL;
    return abi.tkyObj(&arrAllocLayout(abi.TKY_OBJ_ARRAY, eff, 0).hdr);
}

pub export fn tky_mut_array_new_layout(layout: u32) callconv(.c) abi.TkyVal {
    const eff = if (isFlatLayoutId(layout)) layout else abi.TKY_ARRAY_LAYOUT_VAL;
    return abi.tkyObj(&arrAllocLayout(abi.TKY_OBJ_MUT_ARRAY, eff, 0).hdr);
}

pub export fn tky_mut_array_with_capacity_layout(cap: i64, layout: u32) callconv(.c) abi.TkyVal {
    const eff = if (isFlatLayoutId(layout)) layout else abi.TKY_ARRAY_LAYOUT_VAL;
    return abi.tkyObj(&arrAllocLayout(abi.TKY_OBJ_MUT_ARRAY, eff, capacityHint(cap)).hdr);
}

pub export fn tky_array_push_i64_layout_obj(obj: ?*abi.TkyObjHeader, val: i64, layout: u32) callconv(.c) *abi.TkyObjHeader {
    const eff = if (isFlatLayoutId(layout)) layout else abi.TKY_ARRAY_LAYOUT_VAL;
    if (eff == abi.TKY_ARRAY_LAYOUT_VAL or eff == abi.TKY_ARRAY_LAYOUT_F64 or eff == abi.TKY_ARRAY_LAYOUT_F32) {
        return arrayPushTypedObj(abi.TKY_ARRAY_LAYOUT_I64, obj, val, "tky_array_push_layout");
    }
    const o = obj orelse {
        const nv = arrAllocLayout(abi.TKY_OBJ_ARRAY, eff, 8);
        writePackedI64Layout(eff, nv, 0, val);
        nv.len = 1;
        return &nv.hdr;
    };
    if (o.kind != abi.TKY_OBJ_ARRAY) {
        const nv = arrAllocLayout(abi.TKY_OBJ_ARRAY, eff, 8);
        writePackedI64Layout(eff, nv, 0, val);
        nv.len = 1;
        return &nv.hdr;
    }
    const v: *abi.TkyVec = @ptrCast(@alignCast(o));
    const elem_sz = vecElemSize(eff);
    if (rc.isUniqueObj(&v.hdr)) {
        if (v.hdr.tag == abi.TKY_ARRAY_LAYOUT_VAL and v.len == 0 and v.data == null) v.hdr.tag = eff;
        rc.incCowReuse();
        if (v.hdr.tag == eff) {
            if (v.len == v.cap) {
                if (v.cap > (max_usize / elem_sz) / 2) rc.tky_oom_abort("tky_array_push_layout");
                vecEnsureCapOrAbort(v, if (v.cap == 0) 8 else v.cap * 2, "tky_array_push_layout");
            }
            writePackedI64Layout(eff, v, v.len, val);
            v.len += 1;
            return rc.retainObj(&v.hdr).?;
        }
        if (v.hdr.tag != abi.TKY_ARRAY_LAYOUT_VAL) vecPromoteToBoxed(v);
        if (v.len == v.cap) {
            if (v.cap > (max_usize / @sizeOf(abi.TkyVal)) / 2) rc.tky_oom_abort("tky_array_push_layout");
            vecEnsureCapOrAbort(v, if (v.cap == 0) 8 else v.cap * 2, "tky_array_push_layout");
        }
        v.data.?[v.len] = boxedValFromI64Layout(eff, val);
        v.len += 1;
        return rc.retainObj(&v.hdr).?;
    }
    const ncap = @max(v.len + 1, 8);
    if (v.hdr.tag == eff) {
        const nv = arrClone(v, abi.TKY_OBJ_ARRAY, ncap);
        writePackedI64Layout(eff, nv, nv.len, val);
        nv.len += 1;
        return &nv.hdr;
    }
    if (v.hdr.tag == abi.TKY_ARRAY_LAYOUT_VAL and v.len == 0) {
        const nv = arrAllocLayout(abi.TKY_OBJ_ARRAY, eff, ncap);
        writePackedI64Layout(eff, nv, 0, val);
        nv.len = 1;
        return &nv.hdr;
    }
    const nv = arrCloneBoxed(v, abi.TKY_OBJ_ARRAY, ncap);
    nv.data.?[nv.len] = boxedValFromI64Layout(eff, val);
    nv.len += 1;
    return &nv.hdr;
}

pub export fn tky_array_push_i64_layout(arr: abi.TkyVal, val: i64, layout: u32) callconv(.c) abi.TkyVal {
    return abi.tkyObj(tky_array_push_i64_layout_obj(abi.tkyValAsObj(arr, abi.TKY_OBJ_ARRAY), val, layout));
}

pub export fn tky_array_push_f32_obj(obj: ?*abi.TkyObjHeader, val: f32) callconv(.c) *abi.TkyObjHeader {
    const f32_l = abi.TKY_ARRAY_LAYOUT_F32;
    const o = obj orelse {
        const nv = arrAllocLayout(abi.TKY_OBJ_ARRAY, f32_l, 8);
        vecTypedData(f32, nv)[0] = val;
        nv.len = 1;
        return &nv.hdr;
    };
    if (o.kind != abi.TKY_OBJ_ARRAY) {
        const nv = arrAllocLayout(abi.TKY_OBJ_ARRAY, f32_l, 8);
        vecTypedData(f32, nv)[0] = val;
        nv.len = 1;
        return &nv.hdr;
    }
    const v: *abi.TkyVec = @ptrCast(@alignCast(o));
    if (rc.isUniqueObj(&v.hdr)) {
        if (v.hdr.tag == abi.TKY_ARRAY_LAYOUT_VAL and v.len == 0 and v.data == null) v.hdr.tag = f32_l;
        rc.incCowReuse();
        if (v.hdr.tag == f32_l) {
            if (v.len == v.cap) {
                if (v.cap > (max_usize / 4) / 2) rc.tky_oom_abort("tky_array_push_f32");
                vecEnsureCapOrAbort(v, if (v.cap == 0) 8 else v.cap * 2, "tky_array_push_f32");
            }
            vecTypedData(f32, v)[v.len] = val;
            v.len += 1;
            return rc.retainObj(&v.hdr).?;
        }
        if (v.hdr.tag != abi.TKY_ARRAY_LAYOUT_VAL) vecPromoteToBoxed(v);
        if (v.len == v.cap) {
            if (v.cap > (max_usize / @sizeOf(abi.TkyVal)) / 2) rc.tky_oom_abort("tky_array_push_f32");
            vecEnsureCapOrAbort(v, if (v.cap == 0) 8 else v.cap * 2, "tky_array_push_f32");
        }
        v.data.?[v.len] = abi.tkyF32(val);
        v.len += 1;
        return rc.retainObj(&v.hdr).?;
    }
    const ncap = @max(v.len + 1, 8);
    if (v.hdr.tag == f32_l) {
        const nv = arrClone(v, abi.TKY_OBJ_ARRAY, ncap);
        vecTypedData(f32, nv)[nv.len] = val;
        nv.len += 1;
        return &nv.hdr;
    }
    if (v.hdr.tag == abi.TKY_ARRAY_LAYOUT_VAL and v.len == 0) {
        const nv = arrAllocLayout(abi.TKY_OBJ_ARRAY, f32_l, ncap);
        vecTypedData(f32, nv)[0] = val;
        nv.len = 1;
        return &nv.hdr;
    }
    const nv = arrCloneBoxed(v, abi.TKY_OBJ_ARRAY, ncap);
    nv.data.?[nv.len] = abi.tkyF32(val);
    nv.len += 1;
    return &nv.hdr;
}

pub export fn tky_array_push_f32(arr: abi.TkyVal, val: f32) callconv(.c) abi.TkyVal {
    return abi.tkyObj(tky_array_push_f32_obj(abi.tkyValAsObj(arr, abi.TKY_OBJ_ARRAY), val));
}

fn arraySetI64LayoutInPlaceOrClone(v: *abi.TkyVec, idx: usize, val: i64, layout: u32) *abi.TkyObjHeader {
    if (rc.isUniqueObj(&v.hdr)) {
        rc.incCowReuse();
        if (v.hdr.tag == layout) {
            writePackedI64Layout(layout, v, idx, val);
        } else {
            if (v.hdr.tag != abi.TKY_ARRAY_LAYOUT_VAL) vecPromoteToBoxed(v);
            rc.release(v.data.?[idx]);
            v.data.?[idx] = boxedValFromI64Layout(layout, val);
        }
        return rc.retainObj(&v.hdr).?;
    }
    if (v.hdr.tag == layout) {
        const copy = arrClone(v, abi.TKY_OBJ_ARRAY, v.len);
        writePackedI64Layout(layout, copy, idx, val);
        return &copy.hdr;
    }
    const copy = arrCloneBoxed(v, abi.TKY_OBJ_ARRAY, v.len);
    rc.release(copy.data.?[idx]);
    copy.data.?[idx] = boxedValFromI64Layout(layout, val);
    return &copy.hdr;
}

pub export fn tky_array_unsafe_set_i64_layout_obj(obj: ?*abi.TkyObjHeader, idx: i64, val: i64, layout: u32) callconv(.c) *abi.TkyObjHeader {
    const o = obj orelse rc.tky_bounds_trap("Array", idx, 0);
    if (o.kind != abi.TKY_OBJ_ARRAY) rc.tky_bounds_trap("Array", idx, 0);
    const v: *abi.TkyVec = @ptrCast(@alignCast(o));
    if (idx < 0 or @as(u64, @bitCast(idx)) >= v.len) rc.tky_bounds_trap("Array", idx, @intCast(v.len));
    return arraySetI64LayoutInPlaceOrClone(v, @intCast(idx), val, layout);
}

pub export fn tky_array_unsafe_set_i64_layout(arr: abi.TkyVal, idx: i64, val: i64, layout: u32) callconv(.c) abi.TkyVal {
    return abi.tkyObj(tky_array_unsafe_set_i64_layout_obj(abi.tkyValAsObj(arr, abi.TKY_OBJ_ARRAY), idx, val, layout));
}

pub export fn tky_array_set_i64_layout_obj(obj: ?*abi.TkyObjHeader, idx: i64, val: i64, layout: u32) callconv(.c) abi.TkyVal {
    const o = obj orelse return rc.tky_option_none();
    if (o.kind != abi.TKY_OBJ_ARRAY) return rc.tky_option_none();
    const v: *abi.TkyVec = @ptrCast(@alignCast(o));
    if (idx < 0 or @as(u64, @bitCast(idx)) >= v.len) return rc.tky_option_none();
    const updated = abi.tkyObj(arraySetI64LayoutInPlaceOrClone(v, @intCast(idx), val, layout));
    const opt = rc.tky_option_some(updated);
    rc.release(updated);
    return opt;
}

pub export fn tky_array_set_i64_layout(arr: abi.TkyVal, idx: i64, val: i64, layout: u32) callconv(.c) abi.TkyVal {
    return tky_array_set_i64_layout_obj(abi.tkyValAsObj(arr, abi.TKY_OBJ_ARRAY), idx, val, layout);
}

fn arraySetF32InPlaceOrClone(v: *abi.TkyVec, idx: usize, val: f32) *abi.TkyObjHeader {
    const f32_l = abi.TKY_ARRAY_LAYOUT_F32;
    if (rc.isUniqueObj(&v.hdr)) {
        rc.incCowReuse();
        if (v.hdr.tag == f32_l) {
            vecTypedData(f32, v)[idx] = val;
        } else {
            if (v.hdr.tag != abi.TKY_ARRAY_LAYOUT_VAL) vecPromoteToBoxed(v);
            rc.release(v.data.?[idx]);
            v.data.?[idx] = abi.tkyF32(val);
        }
        return rc.retainObj(&v.hdr).?;
    }
    if (v.hdr.tag == f32_l) {
        const copy = arrClone(v, abi.TKY_OBJ_ARRAY, v.len);
        vecTypedData(f32, copy)[idx] = val;
        return &copy.hdr;
    }
    const copy = arrCloneBoxed(v, abi.TKY_OBJ_ARRAY, v.len);
    rc.release(copy.data.?[idx]);
    copy.data.?[idx] = abi.tkyF32(val);
    return &copy.hdr;
}

pub export fn tky_array_unsafe_set_f32_obj(obj: ?*abi.TkyObjHeader, idx: i64, val: f32) callconv(.c) *abi.TkyObjHeader {
    const o = obj orelse rc.tky_bounds_trap("Array", idx, 0);
    if (o.kind != abi.TKY_OBJ_ARRAY) rc.tky_bounds_trap("Array", idx, 0);
    const v: *abi.TkyVec = @ptrCast(@alignCast(o));
    if (idx < 0 or @as(u64, @bitCast(idx)) >= v.len) rc.tky_bounds_trap("Array", idx, @intCast(v.len));
    return arraySetF32InPlaceOrClone(v, @intCast(idx), val);
}

pub export fn tky_array_unsafe_set_f32(arr: abi.TkyVal, idx: i64, val: f32) callconv(.c) abi.TkyVal {
    return abi.tkyObj(tky_array_unsafe_set_f32_obj(abi.tkyValAsObj(arr, abi.TKY_OBJ_ARRAY), idx, val));
}

pub export fn tky_array_set_f32_obj(obj: ?*abi.TkyObjHeader, idx: i64, val: f32) callconv(.c) abi.TkyVal {
    const o = obj orelse return rc.tky_option_none();
    if (o.kind != abi.TKY_OBJ_ARRAY) return rc.tky_option_none();
    const v: *abi.TkyVec = @ptrCast(@alignCast(o));
    if (idx < 0 or @as(u64, @bitCast(idx)) >= v.len) return rc.tky_option_none();
    const updated = abi.tkyObj(arraySetF32InPlaceOrClone(v, @intCast(idx), val));
    const opt = rc.tky_option_some(updated);
    rc.release(updated);
    return opt;
}

pub export fn tky_array_set_f32(arr: abi.TkyVal, idx: i64, val: f32) callconv(.c) abi.TkyVal {
    return tky_array_set_f32_obj(abi.tkyValAsObj(arr, abi.TKY_OBJ_ARRAY), idx, val);
}

pub export fn tky_mut_array_push_i64_layout_slow(v: *abi.TkyVec, val: i64, layout: u32) callconv(.c) void {
    const elem_sz = vecElemSize(layout);
    if (v.hdr.tag == abi.TKY_ARRAY_LAYOUT_VAL and v.len == 0 and v.data == null and isFlatLayoutId(layout)) {
        v.hdr.tag = layout;
    }
    if (v.hdr.tag == layout and isFlatLayoutId(layout)) {
        if (v.len == v.cap) {
            if (v.cap > (max_usize / elem_sz) / 2) rc.tky_oom_abort("tky_mut_array_push_layout_slow");
            vecEnsureCapOrAbort(v, if (v.cap == 0) 8 else v.cap * 2, "tky_mut_array_push_layout_slow");
        }
        writePackedI64Layout(layout, v, v.len, val);
        v.len += 1;
        return;
    }
    tky_mut_array_push_slow(v, boxedValFromI64Layout(layout, val));
}

pub export fn tky_mut_array_push_f32_slow(v: *abi.TkyVec, val: f32) callconv(.c) void {
    const f32_l = abi.TKY_ARRAY_LAYOUT_F32;
    if (v.hdr.tag == abi.TKY_ARRAY_LAYOUT_VAL and v.len == 0 and v.data == null) {
        v.hdr.tag = f32_l;
    }
    if (v.hdr.tag == f32_l) {
        if (v.len == v.cap) {
            if (v.cap > (max_usize / 4) / 2) rc.tky_oom_abort("tky_mut_array_push_f32_slow");
            vecEnsureCapOrAbort(v, if (v.cap == 0) 8 else v.cap * 2, "tky_mut_array_push_f32_slow");
        }
        vecTypedData(f32, v)[v.len] = val;
        v.len += 1;
        return;
    }
    tky_mut_array_push_slow(v, abi.tkyF32(val));
}

fn repackValVecInto(v: *const abi.TkyVec, layout: u32, cap: usize) ?*anyopaque {
    if (cap == 0) return null;
    const elem_sz = vecElemSize(layout);
    if (@as(u64, cap) > abi.MAX_CONTAINER_LEN or cap > max_usize / elem_sz) rc.tky_oom_abort("vec_ensure_layout");
    const raw = sys.calloc(cap, elem_sz) orelse rc.tky_oom_abort("vec_ensure_layout");
    const tmp_hdr: abi.TkyObjHeader = .{ .tag = layout };
    var tmp_vec: abi.TkyVec = .{ .hdr = tmp_hdr, .len = v.len, .cap = cap, .data = @ptrCast(@alignCast(raw)) };
    const src = v.data.?;
    for (0..v.len) |i| vecWriteFlatSlotAssumeMatch(&tmp_vec, i, src[i]);
    return raw;
}

fn valVecAllMatch(v: *const abi.TkyVec, layout: u32) bool {
    if (v.len == 0) return true;
    const src = v.data orelse return false;
    for (0..v.len) |i| {
        if (!valMatchesLayout(layout, src[i])) return false;
    }
    return true;
}

pub export fn tky_array_ensure_layout_obj(obj: ?*abi.TkyObjHeader, layout: u32) callconv(.c) ?*abi.TkyObjHeader {
    const o = obj orelse return null;
    if (o.kind != abi.TKY_OBJ_ARRAY or !isFlatLayoutId(layout)) return rc.retainObj(o);
    const v: *abi.TkyVec = @ptrCast(@alignCast(o));
    if (v.hdr.tag == layout or v.hdr.tag != abi.TKY_ARRAY_LAYOUT_VAL) return rc.retainObj(o);
    if (!valVecAllMatch(v, layout)) return rc.retainObj(o);
    if (rc.isUniqueObj(&v.hdr)) {
        const raw = repackValVecInto(v, layout, v.len);
        if (v.data) |old| sys.free(@ptrCast(old));
        v.data = if (raw) |r| @ptrCast(@alignCast(r)) else null;
        v.cap = v.len;
        v.hdr.tag = layout;
        rc.incCowReuse();
        return rc.retainObj(o);
    }
    const nv = arrAllocLayout(abi.TKY_OBJ_ARRAY, layout, v.len);
    nv.len = v.len;
    if (v.len > 0) {
        const src = v.data.?;
        for (0..v.len) |i| vecWriteFlatSlotAssumeMatch(nv, i, src[i]);
    }
    return &nv.hdr;
}

pub export fn tky_array_ensure_layout(arr: abi.TkyVal, layout: u32) callconv(.c) abi.TkyVal {
    if (arr.tag != abi.TKY_TAG_OBJ) return arr;
    return abi.tkyObj(tky_array_ensure_layout_obj(arr.payload.obj, layout));
}

pub export fn tky_mut_array_ensure_layout_obj_inplace(obj: ?*abi.TkyObjHeader, layout: u32) callconv(.c) void {
    const o = obj orelse return;
    if (o.kind != abi.TKY_OBJ_MUT_ARRAY or !isFlatLayoutId(layout)) return;
    const v: *abi.TkyVec = @ptrCast(@alignCast(o));
    if (v.hdr.tag == layout or v.hdr.tag != abi.TKY_ARRAY_LAYOUT_VAL) return;
    if (!valVecAllMatch(v, layout)) return;
    const ncap = @max(v.cap, v.len);
    const raw = repackValVecInto(v, layout, ncap);
    if (v.data) |old| sys.free(@ptrCast(old));
    v.data = if (raw) |r| @ptrCast(@alignCast(r)) else null;
    v.cap = ncap;
    v.hdr.tag = layout;
}

// ============================================================================
// Flat AoS Struct / Small ADT Array C ABI Exports (TKY_ARRAY_LAYOUT_AOS = 12)
// ============================================================================

fn aosBoxAndReleaseVal(desc: *const abi.TkyAosDesc, elem: [*]const u8) abi.TkyVal {
    return aosBoxElem(desc, elem);
}

pub export fn tky_vec_read_val_obj_out(obj: ?*const abi.TkyObjHeader, idx: i64, out: *abi.TkyVal) callconv(.c) void {
    const o = obj orelse {
        out.* = abi.tkyUnit();
        return;
    };
    if (o.kind != abi.TKY_OBJ_ARRAY and o.kind != abi.TKY_OBJ_MUT_ARRAY) {
        out.* = abi.tkyUnit();
        return;
    }
    const v: *const abi.TkyVec = @ptrCast(@alignCast(o));
    if (idx < 0 or @as(u64, @bitCast(idx)) >= v.len) {
        out.* = abi.tkyUnit();
        return;
    }
    out.* = vecReadVal(v, @intCast(idx));
}

pub export fn tky_array_empty_aos(desc: *const abi.TkyAosDesc) callconv(.c) abi.TkyVal {
    return abi.tkyObj(&arrAllocAos(abi.TKY_OBJ_ARRAY, desc, 0).hdr);
}

pub export fn tky_mut_array_new_aos(desc: *const abi.TkyAosDesc) callconv(.c) abi.TkyVal {
    return abi.tkyObj(&arrAllocAos(abi.TKY_OBJ_MUT_ARRAY, desc, 0).hdr);
}

pub export fn tky_mut_array_with_capacity_aos(cap: i64, desc: *const abi.TkyAosDesc) callconv(.c) abi.TkyVal {
    return abi.tkyObj(&arrAllocAos(abi.TKY_OBJ_MUT_ARRAY, desc, capacityHint(cap)).hdr);
}

pub export fn tky_mut_array_from_array_aos(arr: abi.TkyVal, desc: *const abi.TkyAosDesc) callconv(.c) abi.TkyVal {
    const res = vecConvertKind(abi.TKY_OBJ_ARRAY, abi.TKY_OBJ_MUT_ARRAY, arr);
    tky_mut_array_ensure_layout_aos_obj_inplace(abi.tkyValAsObj(res, abi.TKY_OBJ_MUT_ARRAY), desc);
    return res;
}

pub export fn tky_mut_array_push_aos_slow(v: *abi.TkyVec, elem: ?*const anyopaque, desc: *const abi.TkyAosDesc) callconv(.c) void {
    const src: [*]const u8 = @ptrCast(elem orelse return);
    const elem_size: usize = desc.elem_size;
    if (v.hdr.tag == abi.TKY_ARRAY_LAYOUT_VAL and v.len == 0) {
        if (v.data) |old| {
            const cap_hint = v.cap;
            if (cap_hint > 0 and elem_size > 0) {
                const ncap = @min(cap_hint, max_usize / elem_size);
                if (ncap > 0) {
                    const need_bytes = ncap * elem_size;
                    const old_bytes = cap_hint * @sizeOf(abi.TkyVal);
                    if (need_bytes != old_bytes) {
                        const raw = sys.realloc(@ptrCast(old), need_bytes) orelse rc.tky_oom_abort("tky_mut_array_push_aos_slow");
                        v.data = @ptrCast(@alignCast(raw));
                    }
                    v.cap = ncap;
                } else {
                    sys.free(@ptrCast(old));
                    v.data = null;
                    v.cap = 0;
                }
            } else {
                sys.free(@ptrCast(old));
                v.data = null;
                v.cap = 0;
            }
        }
        v.hdr.tag = abi.TKY_ARRAY_LAYOUT_AOS;
        abi.setVecAosDesc(&v.hdr, desc);
    }
    if (v.hdr.tag == abi.TKY_ARRAY_LAYOUT_AOS and abi.aosDescMatches(abi.vecAosDesc(&v.hdr), desc)) {
        if (v.len < v.cap) {
            const base_addr = @intFromPtr(v.data.?);
            const src_addr = @intFromPtr(src);
            const cap_bytes = v.cap * elem_size;
            if (src_addr < base_addr or src_addr >= base_addr + cap_bytes) {
                const dst = aosElemPtrMut(v, desc, v.len);
                @memcpy(dst[0..elem_size], src[0..elem_size]);
                aosRetainElem(desc, dst);
                if (abi.objMeta(&v.hdr).shared != abi.SHARED_LOCAL) aosPromoteElem(desc, dst);
                v.len += 1;
                return;
            }
        }
        var stack_buf: [max_aos_stack_bytes]u8 align(16) = undefined;
        const tmp = aosTempAlloc(elem_size, &stack_buf);
        defer aosTempFree(tmp.ptr, tmp.heap);
        @memcpy(tmp.ptr[0..elem_size], src[0..elem_size]);
        aosRetainElem(desc, tmp.ptr);
        if (abi.objMeta(&v.hdr).shared != abi.SHARED_LOCAL) aosPromoteElem(desc, tmp.ptr);
        if (v.len == v.cap) {
            if (v.cap > (max_usize / elem_size) / 2) {
                aosDropElem(desc, tmp.ptr);
                rc.tky_oom_abort("tky_mut_array_push_aos_slow");
            }
            vecEnsureCapOrAbort(v, if (v.cap == 0) 8 else v.cap * 2, "tky_mut_array_push_aos_slow");
        }
        const dst = aosElemPtrMut(v, desc, v.len);
        @memcpy(dst[0..elem_size], tmp.ptr[0..elem_size]);
        v.len += 1;
        return;
    }
    const boxed = aosBoxAndReleaseVal(desc, src);
    tky_mut_array_push_slow(v, boxed);
    rc.release(boxed);
}

pub export fn tky_mut_array_set_aos_slow(v: *abi.TkyVec, idx: i64, elem: ?*const anyopaque, desc: *const abi.TkyAosDesc) callconv(.c) void {
    if (idx < 0 or @as(u64, @bitCast(idx)) >= v.len) return;
    const src: [*]const u8 = @ptrCast(elem orelse return);
    const ui: usize = @intCast(idx);
    if (v.hdr.tag == abi.TKY_ARRAY_LAYOUT_AOS and abi.aosDescMatches(abi.vecAosDesc(&v.hdr), desc)) {
        const elem_size: usize = desc.elem_size;
        var stack_buf: [max_aos_stack_bytes]u8 align(16) = undefined;
        const tmp = aosTempAlloc(elem_size, &stack_buf);
        defer aosTempFree(tmp.ptr, tmp.heap);
        @memcpy(tmp.ptr[0..elem_size], src[0..elem_size]);
        aosRetainElem(desc, tmp.ptr);
        if (abi.objMeta(&v.hdr).shared != abi.SHARED_LOCAL) aosPromoteElem(desc, tmp.ptr);
        const dst = aosElemPtrMut(v, desc, ui);
        aosDropElem(desc, dst);
        @memcpy(dst[0..elem_size], tmp.ptr[0..elem_size]);
        return;
    }
    const boxed = aosBoxAndReleaseVal(desc, src);
    mutArraySetUnchecked(v, ui, boxed);
    rc.release(boxed);
}

pub export fn tky_array_push_aos_obj(obj: ?*abi.TkyObjHeader, elem: ?*const anyopaque, desc: *const abi.TkyAosDesc) callconv(.c) *abi.TkyObjHeader {
    const src: [*]const u8 = @ptrCast(elem orelse return obj orelse &arrAllocAos(abi.TKY_OBJ_ARRAY, desc, 0).hdr);
    const elem_size: usize = desc.elem_size;
    const o = obj orelse {
        const nv = arrAllocAos(abi.TKY_OBJ_ARRAY, desc, 8);
        const dst = aosElemPtrMut(nv, desc, 0);
        @memcpy(dst[0..elem_size], src[0..elem_size]);
        aosRetainElem(desc, dst);
        nv.len = 1;
        return &nv.hdr;
    };
    if (o.kind != abi.TKY_OBJ_ARRAY) {
        const nv = arrAllocAos(abi.TKY_OBJ_ARRAY, desc, 8);
        const dst = aosElemPtrMut(nv, desc, 0);
        @memcpy(dst[0..elem_size], src[0..elem_size]);
        aosRetainElem(desc, dst);
        nv.len = 1;
        return &nv.hdr;
    }
    const v: *abi.TkyVec = @ptrCast(@alignCast(o));
    if (rc.isUniqueObj(&v.hdr)) {
        if (v.hdr.tag == abi.TKY_ARRAY_LAYOUT_VAL and v.len == 0) {
            if (v.data) |old| {
                sys.free(@ptrCast(old));
                v.data = null;
                v.cap = 0;
            }
            v.hdr.tag = abi.TKY_ARRAY_LAYOUT_AOS;
            abi.setVecAosDesc(&v.hdr, desc);
        }
        rc.incCowReuse();
        if (v.hdr.tag == abi.TKY_ARRAY_LAYOUT_AOS and abi.aosDescMatches(abi.vecAosDesc(&v.hdr), desc)) {
            var stack_buf: [max_aos_stack_bytes]u8 align(16) = undefined;
            const tmp = aosTempAlloc(elem_size, &stack_buf);
            defer aosTempFree(tmp.ptr, tmp.heap);
            @memcpy(tmp.ptr[0..elem_size], src[0..elem_size]);
            aosRetainElem(desc, tmp.ptr);
            if (abi.objMeta(&v.hdr).shared != abi.SHARED_LOCAL) aosPromoteElem(desc, tmp.ptr);
            if (v.len == v.cap) {
                if (v.cap > (max_usize / elem_size) / 2) {
                    aosDropElem(desc, tmp.ptr);
                    rc.tky_oom_abort("tky_array_push_aos");
                }
                vecEnsureCapOrAbort(v, if (v.cap == 0) 8 else v.cap * 2, "tky_array_push_aos");
            }
            const dst = aosElemPtrMut(v, desc, v.len);
            @memcpy(dst[0..elem_size], tmp.ptr[0..elem_size]);
            v.len += 1;
            return rc.retainObj(&v.hdr).?;
        }
        if (v.hdr.tag != abi.TKY_ARRAY_LAYOUT_VAL) vecPromoteToBoxed(v);
        if (v.len == v.cap) {
            if (v.cap > (max_usize / @sizeOf(abi.TkyVal)) / 2) rc.tky_oom_abort("tky_array_push_aos");
            vecEnsureCapOrAbort(v, if (v.cap == 0) 8 else v.cap * 2, "tky_array_push_aos");
        }
        const boxed = aosBoxAndReleaseVal(desc, src);
        promoteIfShared(&v.hdr, boxed);
        v.data.?[v.len] = boxed;
        v.len += 1;
        return rc.retainObj(&v.hdr).?;
    }
    const ncap = @max(v.len + 1, 8);
    if (v.hdr.tag == abi.TKY_ARRAY_LAYOUT_AOS and abi.aosDescMatches(abi.vecAosDesc(&v.hdr), desc)) {
        const nv = arrClone(v, abi.TKY_OBJ_ARRAY, ncap);
        const dst = aosElemPtrMut(nv, desc, nv.len);
        @memcpy(dst[0..elem_size], src[0..elem_size]);
        aosRetainElem(desc, dst);
        nv.len += 1;
        return &nv.hdr;
    }
    if (v.hdr.tag == abi.TKY_ARRAY_LAYOUT_VAL and v.len == 0) {
        const nv = arrAllocAos(abi.TKY_OBJ_ARRAY, desc, ncap);
        const dst = aosElemPtrMut(nv, desc, 0);
        @memcpy(dst[0..elem_size], src[0..elem_size]);
        aosRetainElem(desc, dst);
        nv.len = 1;
        return &nv.hdr;
    }
    const nv = arrCloneBoxed(v, abi.TKY_OBJ_ARRAY, ncap);
    nv.data.?[nv.len] = aosBoxAndReleaseVal(desc, src);
    nv.len += 1;
    return &nv.hdr;
}

pub export fn tky_array_push_aos(arr: abi.TkyVal, elem: ?*const anyopaque, desc: *const abi.TkyAosDesc) callconv(.c) abi.TkyVal {
    return abi.tkyObj(tky_array_push_aos_obj(abi.tkyValAsObj(arr, abi.TKY_OBJ_ARRAY), elem, desc));
}

fn arraySetAosInPlaceOrClone(v: *abi.TkyVec, idx: usize, elem: [*]const u8, desc: *const abi.TkyAosDesc) *abi.TkyObjHeader {
    const elem_size: usize = desc.elem_size;
    if (rc.isUniqueObj(&v.hdr)) {
        rc.incCowReuse();
        if (v.hdr.tag == abi.TKY_ARRAY_LAYOUT_AOS and abi.aosDescMatches(abi.vecAosDesc(&v.hdr), desc)) {
            var stack_buf: [max_aos_stack_bytes]u8 align(16) = undefined;
            const tmp = aosTempAlloc(elem_size, &stack_buf);
            defer aosTempFree(tmp.ptr, tmp.heap);
            @memcpy(tmp.ptr[0..elem_size], elem[0..elem_size]);
            aosRetainElem(desc, tmp.ptr);
            if (abi.objMeta(&v.hdr).shared != abi.SHARED_LOCAL) aosPromoteElem(desc, tmp.ptr);
            const dst = aosElemPtrMut(v, desc, idx);
            aosDropElem(desc, dst);
            @memcpy(dst[0..elem_size], tmp.ptr[0..elem_size]);
        } else {
            if (v.hdr.tag != abi.TKY_ARRAY_LAYOUT_VAL) vecPromoteToBoxed(v);
            const boxed = aosBoxAndReleaseVal(desc, elem);
            promoteIfShared(&v.hdr, boxed);
            rc.release(v.data.?[idx]);
            v.data.?[idx] = boxed;
        }
        return rc.retainObj(&v.hdr).?;
    }
    if (v.hdr.tag == abi.TKY_ARRAY_LAYOUT_AOS and abi.aosDescMatches(abi.vecAosDesc(&v.hdr), desc)) {
        const copy = arrClone(v, abi.TKY_OBJ_ARRAY, v.len);
        const dst = aosElemPtrMut(copy, desc, idx);
        aosDropElem(desc, dst);
        @memcpy(dst[0..elem_size], elem[0..elem_size]);
        aosRetainElem(desc, dst);
        return &copy.hdr;
    }
    const copy = arrCloneBoxed(v, abi.TKY_OBJ_ARRAY, v.len);
    rc.release(copy.data.?[idx]);
    copy.data.?[idx] = aosBoxAndReleaseVal(desc, elem);
    return &copy.hdr;
}

pub export fn tky_array_unsafe_set_aos_obj(obj: ?*abi.TkyObjHeader, idx: i64, elem: ?*const anyopaque, desc: *const abi.TkyAosDesc) callconv(.c) *abi.TkyObjHeader {
    const o = obj orelse rc.tky_bounds_trap("Array", idx, 0);
    if (o.kind != abi.TKY_OBJ_ARRAY) rc.tky_bounds_trap("Array", idx, 0);
    const v: *abi.TkyVec = @ptrCast(@alignCast(o));
    if (idx < 0 or @as(u64, @bitCast(idx)) >= v.len) rc.tky_bounds_trap("Array", idx, @intCast(v.len));
    return arraySetAosInPlaceOrClone(v, @intCast(idx), @ptrCast(elem.?), desc);
}

pub export fn tky_array_unsafe_set_aos(arr: abi.TkyVal, idx: i64, elem: ?*const anyopaque, desc: *const abi.TkyAosDesc) callconv(.c) abi.TkyVal {
    return abi.tkyObj(tky_array_unsafe_set_aos_obj(abi.tkyValAsObj(arr, abi.TKY_OBJ_ARRAY), idx, elem, desc));
}

pub export fn tky_array_set_aos_obj(obj: ?*abi.TkyObjHeader, idx: i64, elem: ?*const anyopaque, desc: *const abi.TkyAosDesc) callconv(.c) abi.TkyVal {
    const o = obj orelse return rc.tky_option_none();
    if (o.kind != abi.TKY_OBJ_ARRAY) return rc.tky_option_none();
    const v: *abi.TkyVec = @ptrCast(@alignCast(o));
    if (idx < 0 or @as(u64, @bitCast(idx)) >= v.len) return rc.tky_option_none();
    const updated = abi.tkyObj(arraySetAosInPlaceOrClone(v, @intCast(idx), @ptrCast(elem.?), desc));
    const opt = rc.tky_option_some(updated);
    rc.release(updated);
    return opt;
}

pub export fn tky_array_set_aos(arr: abi.TkyVal, idx: i64, elem: ?*const anyopaque, desc: *const abi.TkyAosDesc) callconv(.c) abi.TkyVal {
    return tky_array_set_aos_obj(abi.tkyValAsObj(arr, abi.TKY_OBJ_ARRAY), idx, elem, desc);
}

fn repackValVecIntoAos(v: *const abi.TkyVec, desc: *const abi.TkyAosDesc, cap: usize) ?*anyopaque {
    if (cap == 0) return null;
    const elem_size: usize = desc.elem_size;
    if (elem_size == 0 or @as(u64, cap) > abi.MAX_CONTAINER_LEN or cap > max_usize / elem_size) rc.tky_oom_abort("vec_ensure_layout_aos");
    const raw = sys.calloc(cap, elem_size) orelse rc.tky_oom_abort("vec_ensure_layout_aos");
    const dst_base: [*]u8 = @ptrCast(raw);
    if (v.len > 0) {
        const src = v.data orelse {
            sys.free(raw);
            return null;
        };
        for (0..v.len) |i| {
            const dst = dst_base + i * elem_size;
            if (!aosUnboxInto(desc, src[i], dst)) {
                if (abi.aosDescHasRc(desc)) {
                    if (desc.drop_elem) |drop| {
                        for (0..i) |j| drop(dst_base + j * elem_size);
                    }
                }
                sys.free(raw);
                return null;
            }
        }
    }
    return raw;
}

pub export fn tky_array_ensure_layout_aos_obj(obj: ?*abi.TkyObjHeader, desc: *const abi.TkyAosDesc) callconv(.c) ?*abi.TkyObjHeader {
    const o = obj orelse return null;
    if (o.kind != abi.TKY_OBJ_ARRAY) return rc.retainObj(o);
    const v: *abi.TkyVec = @ptrCast(@alignCast(o));
    if (v.hdr.tag == abi.TKY_ARRAY_LAYOUT_AOS and abi.aosDescMatches(abi.vecAosDesc(&v.hdr), desc)) {
        return rc.retainObj(o);
    }
    if (v.hdr.tag != abi.TKY_ARRAY_LAYOUT_VAL) return rc.retainObj(o);
    if (rc.isUniqueObj(&v.hdr)) {
        if (v.len == 0) {
            if (v.data) |old| {
                sys.free(@ptrCast(old));
                v.data = null;
                v.cap = 0;
            }
            v.hdr.tag = abi.TKY_ARRAY_LAYOUT_AOS;
            abi.setVecAosDesc(&v.hdr, desc);
            rc.incCowReuse();
            return rc.retainObj(o);
        }
        const raw = repackValVecIntoAos(v, desc, v.len) orelse return rc.retainObj(o);
        if (abi.objMeta(&v.hdr).shared != abi.SHARED_LOCAL and abi.aosDescHasRc(desc)) {
            if (desc.promote_elem) |prom| {
                const dst_base: [*]u8 = @ptrCast(raw);
                for (0..v.len) |i| prom(dst_base + i * desc.elem_size);
            }
        }
        if (v.data) |old| {
            for (0..v.len) |i| rc.release(old[i]);
            sys.free(@ptrCast(old));
        }
        v.data = @ptrCast(@alignCast(raw));
        v.cap = v.len;
        v.hdr.tag = abi.TKY_ARRAY_LAYOUT_AOS;
        abi.setVecAosDesc(&v.hdr, desc);
        rc.incCowReuse();
        return rc.retainObj(o);
    }
    if (v.len == 0) {
        return &arrAllocAos(abi.TKY_OBJ_ARRAY, desc, 0).hdr;
    }
    const raw = repackValVecIntoAos(v, desc, v.len) orelse return rc.retainObj(o);
    const nv = arrAllocAos(abi.TKY_OBJ_ARRAY, desc, 0);
    nv.data = @ptrCast(@alignCast(raw));
    nv.len = v.len;
    nv.cap = v.len;
    return &nv.hdr;
}

pub export fn tky_array_ensure_layout_aos(arr: abi.TkyVal, desc: *const abi.TkyAosDesc) callconv(.c) abi.TkyVal {
    if (arr.tag != abi.TKY_TAG_OBJ) return arr;
    return abi.tkyObj(tky_array_ensure_layout_aos_obj(arr.payload.obj, desc));
}

pub export fn tky_mut_array_ensure_layout_aos_obj_inplace(obj: ?*abi.TkyObjHeader, desc: *const abi.TkyAosDesc) callconv(.c) void {
    const o = obj orelse return;
    if (o.kind != abi.TKY_OBJ_MUT_ARRAY) return;
    const v: *abi.TkyVec = @ptrCast(@alignCast(o));
    if (v.hdr.tag == abi.TKY_ARRAY_LAYOUT_AOS and abi.aosDescMatches(abi.vecAosDesc(&v.hdr), desc)) return;
    if (v.hdr.tag != abi.TKY_ARRAY_LAYOUT_VAL) return;
    if (v.len == 0) {
        if (v.data) |old| {
            sys.free(@ptrCast(old));
            v.data = null;
            v.cap = 0;
        }
        v.hdr.tag = abi.TKY_ARRAY_LAYOUT_AOS;
        abi.setVecAosDesc(&v.hdr, desc);
        return;
    }
    const ncap = @max(v.cap, v.len);
    const raw = repackValVecIntoAos(v, desc, ncap) orelse return;
    if (abi.objMeta(&v.hdr).shared != abi.SHARED_LOCAL and abi.aosDescHasRc(desc)) {
        if (desc.promote_elem) |prom| {
            const dst_base: [*]u8 = @ptrCast(raw);
            for (0..v.len) |i| prom(dst_base + i * desc.elem_size);
        }
    }
    if (v.data) |old| {
        for (0..v.len) |i| rc.release(old[i]);
        sys.free(@ptrCast(old));
    }
    v.data = @ptrCast(@alignCast(raw));
    v.cap = ncap;
    v.hdr.tag = abi.TKY_ARRAY_LAYOUT_AOS;
    abi.setVecAosDesc(&v.hdr, desc);
}

pub export fn tky_mut_array_ensure_layout_aos_inplace(arr: abi.TkyVal, desc: *const abi.TkyAosDesc) callconv(.c) void {
    tky_mut_array_ensure_layout_aos_obj_inplace(abi.tkyValAsObj(arr, abi.TKY_OBJ_MUT_ARRAY), desc);
}

pub export fn tky_vec_get_aos_slow_obj(obj: ?*const abi.TkyObjHeader, idx: i64, out_elem: ?*anyopaque, desc: *const abi.TkyAosDesc) callconv(.c) i32 {
    const o = obj orelse return 0;
    const dst: [*]u8 = @ptrCast(out_elem orelse return 0);
    if (o.kind != abi.TKY_OBJ_ARRAY and o.kind != abi.TKY_OBJ_MUT_ARRAY) return 0;
    const v: *const abi.TkyVec = @ptrCast(@alignCast(o));
    if (idx < 0 or @as(u64, @bitCast(idx)) >= v.len) return 0;
    const ui: usize = @intCast(idx);
    if (v.hdr.tag == abi.TKY_ARRAY_LAYOUT_AOS and abi.aosDescMatches(abi.vecAosDesc(&v.hdr), desc)) {
        const src = aosElemPtrConst(v, desc, ui);
        @memcpy(dst[0..desc.elem_size], src[0..desc.elem_size]);
        aosRetainElem(desc, dst);
        return 1;
    }
    const val = vecReadVal(v, ui);
    const ok: i32 = if (aosUnboxInto(desc, val, dst)) 1 else 0;
    rc.release(val);
    return ok;
}
