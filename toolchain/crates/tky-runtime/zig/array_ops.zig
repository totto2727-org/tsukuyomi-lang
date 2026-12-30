const is_wasm = @import("builtin").target.cpu.arch.isWasm();
const std = @import("std");
const abi = @import("abi.zig");
const rc = @import("rc.zig");
const sys = if (is_wasm) @import("libc_wasm32.zig") else std.c;
const fiber = if (is_wasm) @import("fiber_wasm32.zig") else @import("fiber.zig");
const collections = @import("collections.zig");
const max_usize = collections.max_usize;
const array_par_default_threshold = collections.array_par_default_threshold;
const max_par_fibers = collections.max_par_fibers;
const ParMode = collections.ParMode;
const ParChunkTask = collections.ParChunkTask;
const capacityHint = collections.capacityHint;
const vecAs = collections.vecAs;
const safepoint = collections.safepoint;
const ceilDiv = collections.ceilDiv;
const promoteIfShared = collections.promoteIfShared;
const vecElemSize = collections.vecElemSize;
const max_aos_stack_bytes = collections.max_aos_stack_bytes;
const aosElemPtrMut = collections.aosElemPtrMut;
const aosElemPtrConst = collections.aosElemPtrConst;
const aosDropElem = collections.aosDropElem;
const aosRetainElem = collections.aosRetainElem;
const aosPromoteElem = collections.aosPromoteElem;
const vecLayoutsMatch = collections.vecLayoutsMatch;
const aosTempAlloc = collections.aosTempAlloc;
const aosTempFree = collections.aosTempFree;
const aosUnboxInto = collections.aosUnboxInto;
const vecBorrowVal = collections.vecBorrowVal;
const vecReadVal = collections.vecReadVal;
const valMatchesLayout = collections.valMatchesLayout;
const vecWriteFlatSlotAssumeMatch = collections.vecWriteFlatSlotAssumeMatch;
const vecWriteSlotAssumeMatch = collections.vecWriteSlotAssumeMatch;
const vecPromoteToBoxed = collections.vecPromoteToBoxed;
const arrAllocLike = collections.arrAllocLike;
const arrAllocLayout = collections.arrAllocLayout;
const arrAlloc = collections.arrAlloc;
const vecEnsureCapOrAbort = collections.vecEnsureCapOrAbort;
const arrClone = collections.arrClone;
const arrCloneBoxed = collections.arrCloneBoxed;
const vecGet = collections.vecGet;
const vecGetOpt = collections.vecGetOpt;
const vecGetOr = collections.vecGetOr;
const mutArraySetUnchecked = collections.mutArraySetUnchecked;
const arraySetInPlaceOrClone = collections.arraySetInPlaceOrClone;
const arraySliceCopy = collections.arraySliceCopy;
const vecConvertKind = collections.vecConvertKind;
const packed_arrays = @import("packed_arrays.zig");
const isFlatLayoutId = packed_arrays.isFlatLayoutId;
const tky_mut_array_ensure_layout_obj_inplace = packed_arrays.tky_mut_array_ensure_layout_obj_inplace;

// ============================================================================
// Immutable Array (29 C ABI exports)
// ============================================================================

const TkyImmortalEmptyArray = extern struct {
    meta: abi.TkyObjMeta,
    vec: abi.TkyVec,
};

comptime {
    std.debug.assert(@offsetOf(TkyImmortalEmptyArray, "vec") == @sizeOf(abi.TkyObjMeta));
}

var k_empty_array: TkyImmortalEmptyArray = .{
    .meta = .{
        .shared = abi.SHARED_IMMORTAL,
        .pool_class = 0,
        .base_offset = @intCast(@sizeOf(abi.TkyObjMeta)),
        ._meta_pad = 0,
        ._meta_pad2 = 0,
    },
    .vec = .{
        .hdr = .{
            .rc = @as(u64, 1) << 60,
            .kind = abi.TKY_OBJ_ARRAY,
            .tag = abi.TKY_ARRAY_LAYOUT_VAL,
            .drop_fn = null,
        },
        .len = 0,
        .cap = 0,
        .data = null,
    },
};

pub export fn tky_array_empty() callconv(.c) abi.TkyVal {
    return abi.tkyObj(&k_empty_array.vec.hdr);
}

pub export fn tky_array_new(len: u32, elems: ?[*]const abi.TkyVal) callconv(.c) abi.TkyVal {
    const n: usize = len;
    const arr = arrAlloc(abi.TKY_OBJ_ARRAY, n);
    arr.len = n;
    if (n > 0) {
        const src = elems.?;
        const dst = arr.data.?;
        for (0..n) |i| dst[i] = rc.retain(src[i]);
    }
    return abi.tkyObj(&arr.hdr);
}

pub export fn tky_array_new_layout(len: u32, elems: ?[*]const abi.TkyVal, layout: u32) callconv(.c) abi.TkyVal {
    if (!isFlatLayoutId(layout)) return tky_array_new(len, elems);
    const n: usize = len;
    if (n == 0) return abi.tkyObj(&arrAllocLayout(abi.TKY_OBJ_ARRAY, layout, 0).hdr);
    const src = elems.?;
    for (0..n) |i| {
        if (!valMatchesLayout(layout, src[i])) return tky_array_new(len, elems);
    }
    const arr = arrAllocLayout(abi.TKY_OBJ_ARRAY, layout, n);
    arr.len = n;
    for (0..n) |i| vecWriteFlatSlotAssumeMatch(arr, i, src[i]);
    return abi.tkyObj(&arr.hdr);
}

pub export fn tky_array_len(arr: abi.TkyVal) callconv(.c) i64 {
    const v = vecAs(arr, abi.TKY_OBJ_ARRAY) orelse return 0;
    return @intCast(v.len);
}

pub export fn tky_array_get(arr: abi.TkyVal, idx: i64) callconv(.c) abi.TkyVal {
    return vecGet(abi.TKY_OBJ_ARRAY, arr, idx);
}

pub export fn tky_array_get_opt(arr: abi.TkyVal, idx: i64) callconv(.c) abi.TkyVal {
    return vecGetOpt(abi.TKY_OBJ_ARRAY, arr, idx);
}

pub export fn tky_array_get_or(arr: abi.TkyVal, idx: i64, def_val: abi.TkyVal) callconv(.c) abi.TkyVal {
    return vecGetOr(abi.TKY_OBJ_ARRAY, arr, idx, def_val);
}

pub export fn tky_array_push(arr: abi.TkyVal, val: abi.TkyVal) callconv(.c) abi.TkyVal {
    const v = vecAs(arr, abi.TKY_OBJ_ARRAY) orelse {
        const nv = arrAlloc(abi.TKY_OBJ_ARRAY, 8);
        nv.data.?[0] = rc.retain(val);
        nv.len = 1;
        return abi.tkyObj(&nv.hdr);
    };
    if (v.hdr.tag == abi.TKY_ARRAY_LAYOUT_AOS) {
        if (abi.vecAosDesc(&v.hdr)) |desc| {
            var stack_buf: [max_aos_stack_bytes]u8 align(16) = undefined;
            const tmp = aosTempAlloc(desc.elem_size, &stack_buf);
            defer aosTempFree(tmp.ptr, tmp.heap);
            if (aosUnboxInto(desc, val, tmp.ptr)) {
                if (rc.isUnique(arr)) {
                    if (abi.objMeta(&v.hdr).shared != abi.SHARED_LOCAL) aosPromoteElem(desc, tmp.ptr);
                    rc.incCowReuse();
                    if (v.len == v.cap) {
                        const elem_size: usize = desc.elem_size;
                        if (v.cap > (max_usize / elem_size) / 2) rc.tky_oom_abort("tky_array_push");
                        vecEnsureCapOrAbort(v, if (v.cap == 0) 8 else v.cap * 2, "tky_array_push");
                    }
                    const dst = aosElemPtrMut(v, desc, v.len);
                    @memcpy(dst[0..desc.elem_size], tmp.ptr[0..desc.elem_size]);
                    v.len += 1;
                    return rc.retain(arr);
                }
                const nv = arrClone(v, abi.TKY_OBJ_ARRAY, @max(v.len + 1, 8));
                const dst = aosElemPtrMut(nv, desc, nv.len);
                @memcpy(dst[0..desc.elem_size], tmp.ptr[0..desc.elem_size]);
                nv.len += 1;
                return abi.tkyObj(&nv.hdr);
            }
        }
        if (rc.isUnique(arr)) {
            vecPromoteToBoxed(v);
            promoteIfShared(&v.hdr, val);
            rc.incCowReuse();
            if (v.len == v.cap) {
                const elem_size = @sizeOf(abi.TkyVal);
                if (v.cap > (max_usize / elem_size) / 2) rc.tky_oom_abort("tky_array_push");
                vecEnsureCapOrAbort(v, if (v.cap == 0) 8 else v.cap * 2, "tky_array_push");
            }
            vecWriteSlotAssumeMatch(v, v.len, val);
            v.len += 1;
            return rc.retain(arr);
        }
        const nv = arrCloneBoxed(v, abi.TKY_OBJ_ARRAY, @max(v.len + 1, 8));
        vecWriteSlotAssumeMatch(nv, nv.len, val);
        nv.len += 1;
        return abi.tkyObj(&nv.hdr);
    }
    if (rc.isUnique(arr)) {
        if (!valMatchesLayout(v.hdr.tag, val)) {
            vecPromoteToBoxed(v);
        }
        promoteIfShared(&v.hdr, val);
        rc.incCowReuse();
        if (v.len == v.cap) {
            const elem_size = vecElemSize(v.hdr.tag);
            if (v.cap > (max_usize / elem_size) / 2) {
                rc.tky_oom_abort("tky_array_push");
            }
            const ncap: usize = if (v.cap == 0) 8 else v.cap * 2;
            vecEnsureCapOrAbort(v, ncap, "tky_array_push");
        }
        vecWriteSlotAssumeMatch(v, v.len, val);
        v.len += 1;
        return rc.retain(arr);
    }
    const ncap = @max(v.len + 1, 8);
    const nv = if (valMatchesLayout(v.hdr.tag, val))
        arrClone(v, abi.TKY_OBJ_ARRAY, ncap)
    else
        arrCloneBoxed(v, abi.TKY_OBJ_ARRAY, ncap);
    vecWriteSlotAssumeMatch(nv, nv.len, val);
    nv.len += 1;
    return abi.tkyObj(&nv.hdr);
}

pub export fn tky_array_set(arr: abi.TkyVal, idx: i64, val: abi.TkyVal) callconv(.c) abi.TkyVal {
    const v = vecAs(arr, abi.TKY_OBJ_ARRAY) orelse return tky_array_empty();
    if (idx < 0 or @as(u64, @bitCast(idx)) >= v.len) return rc.retain(arr);
    return arraySetInPlaceOrClone(arr, v, @intCast(idx), val);
}

pub export fn tky_array_set_opt(arr: abi.TkyVal, idx: i64, val: abi.TkyVal) callconv(.c) abi.TkyVal {
    const v = vecAs(arr, abi.TKY_OBJ_ARRAY) orelse return rc.tky_option_none();
    if (idx < 0 or @as(u64, @bitCast(idx)) >= v.len) return rc.tky_option_none();
    const updated = arraySetInPlaceOrClone(arr, v, @intCast(idx), val);
    const opt = rc.tky_option_some(updated);
    rc.release(updated);
    return opt;
}

pub export fn tky_array_unsafe_set(arr: abi.TkyVal, idx: i64, val: abi.TkyVal) callconv(.c) abi.TkyVal {
    const v = vecAs(arr, abi.TKY_OBJ_ARRAY) orelse rc.tky_bounds_trap("Array", idx, 0);
    if (idx < 0 or @as(u64, @bitCast(idx)) >= v.len) {
        rc.tky_bounds_trap("Array", idx, @intCast(v.len));
    }
    return arraySetInPlaceOrClone(arr, v, @intCast(idx), val);
}

fn arraySlice(arr: abi.TkyVal, start: i64, end: i64) abi.TkyVal {
    const v = vecAs(arr, abi.TKY_OBJ_ARRAY) orelse return tky_array_empty();
    const n: i64 = @intCast(v.len);
    const lo = @max(start, 0);
    const hi = @min(end, n);
    if (lo >= hi) return abi.tkyObj(&arrAllocLike(abi.TKY_OBJ_ARRAY, v, 0).hdr);
    return arraySliceCopy(v, @intCast(lo), @intCast(hi));
}

pub export fn tky_array_slice_opt(arr: abi.TkyVal, start: i64, end: i64) callconv(.c) abi.TkyVal {
    const v = vecAs(arr, abi.TKY_OBJ_ARRAY) orelse return rc.tky_option_none();
    if (start < 0 or end < start or @as(u64, @bitCast(end)) > v.len) return rc.tky_option_none();
    const out_val = arraySliceCopy(v, @intCast(start), @intCast(end));
    const opt = rc.tky_option_some(out_val);
    rc.release(out_val);
    return opt;
}

pub export fn tky_array_slice_clamped(arr: abi.TkyVal, start: i64, end: i64) callconv(.c) abi.TkyVal {
    return arraySlice(arr, start, end);
}

pub export fn tky_array_unsafe_slice(arr: abi.TkyVal, start: i64, end: i64) callconv(.c) abi.TkyVal {
    const v = vecAs(arr, abi.TKY_OBJ_ARRAY) orelse rc.tky_bounds_trap("Array.slice", start, 0);
    if (start < 0 or end < start or @as(u64, @bitCast(end)) > v.len) {
        rc.tky_bounds_trap("Array.slice", start, @intCast(v.len));
    }
    return arraySliceCopy(v, @intCast(start), @intCast(end));
}

fn copyVecRangeInto(dst: *abi.TkyVec, dst_off: usize, src: *const abi.TkyVec, count: usize) void {
    if (count == 0) return;
    if (dst.hdr.tag == abi.TKY_ARRAY_LAYOUT_VAL) {
        const dd = dst.data.?;
        const dst_shared = abi.objMeta(&dst.hdr).shared != abi.SHARED_LOCAL;
        if (src.hdr.tag == abi.TKY_ARRAY_LAYOUT_VAL) {
            const sd = src.data.?;
            for (0..count) |i| {
                const v = rc.retain(sd[i]);
                if (dst_shared) rc.tky_promote_shared_val(v);
                dd[dst_off + i] = v;
            }
        } else {
            for (0..count) |i| {
                const v = vecReadVal(src, i);
                if (dst_shared) rc.tky_promote_shared_val(v);
                dd[dst_off + i] = v;
            }
        }
    } else if (dst.hdr.tag == abi.TKY_ARRAY_LAYOUT_AOS) {
        const desc = abi.vecAosDesc(&dst.hdr).?;
        const elem_size: usize = desc.elem_size;
        const sd: [*]const u8 = @ptrCast(src.data.?);
        const dd: [*]u8 = @ptrCast(dst.data.?);
        const base = dd + dst_off * elem_size;
        @memcpy(base[0 .. count * elem_size], sd[0 .. count * elem_size]);
        if (abi.aosDescHasRc(desc)) {
            const dst_shared = abi.objMeta(&dst.hdr).shared != abi.SHARED_LOCAL;
            for (0..count) |i| {
                const slot = base + i * elem_size;
                aosRetainElem(desc, slot);
                if (dst_shared) aosPromoteElem(desc, slot);
            }
        }
    } else {
        const elem_size = vecElemSize(dst.hdr.tag);
        const sd: [*]const u8 = @ptrCast(src.data.?);
        const dd: [*]u8 = @ptrCast(dst.data.?);
        @memcpy(dd[dst_off * elem_size .. (dst_off + count) * elem_size], sd[0 .. count * elem_size]);
    }
}

pub export fn tky_array_concat(a: abi.TkyVal, b: abi.TkyVal) callconv(.c) abi.TkyVal {
    const va = vecAs(a, abi.TKY_OBJ_ARRAY);
    const vb = vecAs(b, abi.TKY_OBJ_ARRAY);
    const la: usize = if (va) |v| v.len else 0;
    const lb: usize = if (vb) |v| v.len else 0;
    if (la == 0 and vb != null) return rc.retain(b);
    if (lb == 0 and va != null) return rc.retain(a);
    if (va) |dst| {
        if (rc.isUnique(a) and a.payload.obj != b.payload.obj) {
            if (vb) |src| {
                if (!vecLayoutsMatch(dst, src)) {
                    vecPromoteToBoxed(dst);
                }
            }
            rc.incCowReuse();
            if (lb > max_usize - la) rc.tky_oom_abort("tky_array_concat");
            vecEnsureCapOrAbort(dst, la + lb, "tky_array_concat");
            if (vb) |src| {
                copyVecRangeInto(dst, la, src, lb);
            }
            dst.len = la + lb;
            return rc.retain(a);
        }
    }
    if (lb > max_usize - la) rc.tky_oom_abort("tky_array_concat");
    const out = if (la > 0 and lb > 0) blk: {
        if (vecLayoutsMatch(va.?, vb.?)) break :blk arrAllocLike(abi.TKY_OBJ_ARRAY, va.?, la + lb);
        break :blk arrAllocLayout(abi.TKY_OBJ_ARRAY, abi.TKY_ARRAY_LAYOUT_VAL, la + lb);
    } else if (la > 0)
        arrAllocLike(abi.TKY_OBJ_ARRAY, va.?, la + lb)
    else if (lb > 0)
        arrAllocLike(abi.TKY_OBJ_ARRAY, vb.?, la + lb)
    else
        arrAllocLayout(abi.TKY_OBJ_ARRAY, abi.TKY_ARRAY_LAYOUT_VAL, la + lb);
    out.len = la + lb;
    if (la > 0) copyVecRangeInto(out, 0, va.?, la);
    if (lb > 0) copyVecRangeInto(out, la, vb.?, lb);
    return abi.tkyObj(&out.hdr);
}

pub export fn tky_array_map(
    ctx: ?*abi.TkyFiberCtx,
    env: ?*const abi.TkyEnv,
    fn_val: abi.TkyVal,
    arr: abi.TkyVal,
    out: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    const out_ptr = out orelse return abi.TKY_DONE_OK;
    const v = vecAs(arr, abi.TKY_OBJ_ARRAY) orelse {
        out_ptr.value = tky_array_empty();
        return abi.TKY_DONE_OK;
    };
    const res = arrAlloc(abi.TKY_OBJ_ARRAY, v.len);
    for (0..v.len) |i| {
        const sp = safepoint(ctx);
        if (sp != abi.TKY_DONE_OK) {
            rc.release(abi.tkyObj(&res.hdr));
            return sp;
        }
        const elem = vecReadVal(v, i);
        const args = [_]abi.TkyVal{elem};
        var item_out: abi.TkyOutcome = .{ .value = abi.tkyUnit() };
        const st = rc.tky_closure_call(ctx, env, fn_val, 1, &args, &item_out);
        rc.release(elem);
        if (st != abi.TKY_DONE_OK) {
            rc.release(abi.tkyObj(&res.hdr));
            out_ptr.* = item_out;
            return st;
        }
        res.data.?[res.len] = item_out.value;
        res.len += 1;
    }
    out_ptr.value = abi.tkyObj(&res.hdr);
    return abi.TKY_DONE_OK;
}

pub export fn tky_array_fold(
    ctx: ?*abi.TkyFiberCtx,
    env: ?*const abi.TkyEnv,
    fn_val: abi.TkyVal,
    init: abi.TkyVal,
    arr: abi.TkyVal,
    out: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    const out_ptr = out orelse return abi.TKY_DONE_OK;
    const v = vecAs(arr, abi.TKY_OBJ_ARRAY) orelse {
        out_ptr.value = rc.retain(init);
        return abi.TKY_DONE_OK;
    };
    var acc = rc.retain(init);
    for (0..v.len) |i| {
        const sp = safepoint(ctx);
        if (sp != abi.TKY_DONE_OK) {
            rc.release(acc);
            return sp;
        }
        const elem = vecReadVal(v, i);
        const args = [_]abi.TkyVal{ acc, elem };
        var next_out: abi.TkyOutcome = .{ .value = abi.tkyUnit() };
        const st = rc.tky_closure_call(ctx, env, fn_val, 2, &args, &next_out);
        rc.release(acc);
        rc.release(elem);
        if (st != abi.TKY_DONE_OK) {
            out_ptr.* = next_out;
            return st;
        }
        acc = next_out.value;
    }
    out_ptr.value = acc;
    return abi.TKY_DONE_OK;
}

pub export fn tky_array_filter(
    ctx: ?*abi.TkyFiberCtx,
    env: ?*const abi.TkyEnv,
    fn_val: abi.TkyVal,
    arr: abi.TkyVal,
    out: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    const out_ptr = out orelse return abi.TKY_DONE_OK;
    const v = vecAs(arr, abi.TKY_OBJ_ARRAY) orelse {
        out_ptr.value = tky_array_empty();
        return abi.TKY_DONE_OK;
    };
    const res = arrAllocLike(abi.TKY_OBJ_ARRAY, v, v.len);
    for (0..v.len) |i| {
        const sp = safepoint(ctx);
        if (sp != abi.TKY_DONE_OK) {
            rc.release(abi.tkyObj(&res.hdr));
            return sp;
        }
        const elem = vecReadVal(v, i);
        const args = [_]abi.TkyVal{elem};
        var item_out: abi.TkyOutcome = .{ .value = abi.tkyUnit() };
        const st = rc.tky_closure_call(ctx, env, fn_val, 1, &args, &item_out);
        if (st != abi.TKY_DONE_OK) {
            rc.release(elem);
            rc.release(abi.tkyObj(&res.hdr));
            out_ptr.* = item_out;
            return st;
        }
        const keep = item_out.value.tag == abi.TKY_TAG_BOOL and item_out.value.payload.b_val;
        rc.release(item_out.value);
        if (keep) {
            if (res.hdr.tag == abi.TKY_ARRAY_LAYOUT_VAL) {
                res.data.?[res.len] = elem;
            } else if (res.hdr.tag == abi.TKY_ARRAY_LAYOUT_AOS) {
                const desc = abi.vecAosDesc(&res.hdr).?;
                const elem_size: usize = desc.elem_size;
                const src_slot = aosElemPtrConst(v, desc, i);
                const dst_slot = aosElemPtrMut(res, desc, res.len);
                @memcpy(dst_slot[0..elem_size], src_slot[0..elem_size]);
                aosRetainElem(desc, dst_slot);
                rc.release(elem);
            } else {
                vecWriteSlotAssumeMatch(res, res.len, elem);
            }
            res.len += 1;
        } else {
            rc.release(elem);
        }
    }
    out_ptr.value = abi.tkyObj(&res.hdr);
    return abi.TKY_DONE_OK;
}

pub export fn tky_array_concat_chunks(chunks: abi.TkyVal) callconv(.c) abi.TkyVal {
    const outer = vecAs(chunks, abi.TKY_OBJ_ARRAY) orelse return tky_array_empty();
    if (outer.len == 0) return tky_array_empty();
    if (outer.len == 1) {
        const single = vecReadVal(outer, 0);
        if (vecAs(single, abi.TKY_OBJ_ARRAY) != null) return single;
        rc.release(single);
        return tky_array_empty();
    }
    var total_len: usize = 0;
    var common_sample: ?*const abi.TkyVec = null;
    var use_boxed = false;
    for (0..outer.len) |c| {
        const chunk_val = vecReadVal(outer, c);
        if (vecAs(chunk_val, abi.TKY_OBJ_ARRAY)) |cv| {
            if (cv.len > 0) {
                if (cv.len > max_usize - total_len) {
                    rc.release(chunk_val);
                    rc.tky_oom_abort("tky_array_concat_chunks");
                }
                total_len += cv.len;
                if (!use_boxed) {
                    if (common_sample) |cs| {
                        if (!vecLayoutsMatch(cs, cv)) use_boxed = true;
                    } else {
                        common_sample = cv;
                    }
                }
            }
        }
        rc.release(chunk_val);
    }
    if (total_len == 0) return tky_array_empty();
    const res = if (!use_boxed and common_sample != null)
        arrAllocLike(abi.TKY_OBJ_ARRAY, common_sample.?, total_len)
    else
        arrAllocLayout(abi.TKY_OBJ_ARRAY, abi.TKY_ARRAY_LAYOUT_VAL, total_len);
    res.len = total_len;
    var off: usize = 0;
    for (0..outer.len) |c| {
        const chunk_val = vecReadVal(outer, c);
        if (vecAs(chunk_val, abi.TKY_OBJ_ARRAY)) |cv| {
            if (cv.len > 0) {
                copyVecRangeInto(res, off, cv, cv.len);
                off += cv.len;
            }
        }
        rc.release(chunk_val);
    }
    return abi.tkyObj(&res.hdr);
}

pub export fn tky_array_tabulate(
    ctx: ?*abi.TkyFiberCtx,
    env: ?*const abi.TkyEnv,
    n: i64,
    fn_val: abi.TkyVal,
    out: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    const out_ptr = out orelse return abi.TKY_DONE_OK;
    if (n <= 0) {
        out_ptr.value = tky_array_empty();
        return abi.TKY_DONE_OK;
    }
    const count: usize = std.math.cast(usize, n) orelse rc.tky_oom_abort("Array.tabulate");
    const res = arrAlloc(abi.TKY_OBJ_ARRAY, count);
    for (0..count) |i| {
        const sp = safepoint(ctx);
        if (sp != abi.TKY_DONE_OK) {
            rc.release(abi.tkyObj(&res.hdr));
            return sp;
        }
        const args = [_]abi.TkyVal{abi.tkyInt(@intCast(i))};
        var item_out: abi.TkyOutcome = .{ .value = abi.tkyUnit() };
        const st = rc.tky_closure_call(ctx, env, fn_val, 1, &args, &item_out);
        if (st != abi.TKY_DONE_OK) {
            rc.release(abi.tkyObj(&res.hdr));
            out_ptr.* = item_out;
            return st;
        }
        res.data.?[res.len] = item_out.value;
        res.len += 1;
    }
    out_ptr.value = abi.tkyObj(&res.hdr);
    return abi.TKY_DONE_OK;
}

pub export fn tky_array_map_with_index(
    ctx: ?*abi.TkyFiberCtx,
    env: ?*const abi.TkyEnv,
    fn_val: abi.TkyVal,
    arr: abi.TkyVal,
    out: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    const out_ptr = out orelse return abi.TKY_DONE_OK;
    const v = vecAs(arr, abi.TKY_OBJ_ARRAY) orelse {
        out_ptr.value = tky_array_empty();
        return abi.TKY_DONE_OK;
    };
    if (v.len == 0) {
        out_ptr.value = tky_array_empty();
        return abi.TKY_DONE_OK;
    }
    const res = arrAlloc(abi.TKY_OBJ_ARRAY, v.len);
    for (0..v.len) |i| {
        const sp = safepoint(ctx);
        if (sp != abi.TKY_DONE_OK) {
            rc.release(abi.tkyObj(&res.hdr));
            return sp;
        }
        const elem = vecReadVal(v, i);
        const args = [_]abi.TkyVal{ abi.tkyInt(@intCast(i)), elem };
        var item_out: abi.TkyOutcome = .{ .value = abi.tkyUnit() };
        const st = rc.tky_closure_call(ctx, env, fn_val, 2, &args, &item_out);
        rc.release(elem);
        if (st != abi.TKY_DONE_OK) {
            rc.release(abi.tkyObj(&res.hdr));
            out_ptr.* = item_out;
            return st;
        }
        res.data.?[res.len] = item_out.value;
        res.len += 1;
    }
    out_ptr.value = abi.tkyObj(&res.hdr);
    return abi.TKY_DONE_OK;
}

const PAR_SAFEPOINT_STRIDE: usize = 64;

inline fn parSafepointBatch(ctx: ?*abi.TkyFiberCtx) c_int {
    const c = ctx orelse return abi.TKY_DONE_OK;
    if (abi.isCancelled(c)) return abi.TKY_DONE_CANCELLED;
    c.reductions -= @intCast(PAR_SAFEPOINT_STRIDE);
    if (c.reductions <= 0) {
        c.reductions = abi.REDUCTION_BUDGET;
        return fiber.tky_safepoint_slow(c);
    }
    return abi.TKY_DONE_OK;
}

inline fn parEvalOne(
    ctx: ?*abi.TkyFiberCtx,
    env: ?*const abi.TkyEnv,
    task: *ParChunkTask,
    src: ?*abi.TkyVec,
    i: usize,
    item_out: *abi.TkyOutcome,
) c_int {
    return switch (task.mode) {
        @backingInt(ParMode.fill) => blk: {
            const args = [_]abi.TkyVal{abi.tkyInt(@intCast(i))};
            break :blk rc.tky_closure_call(ctx, env, task.fn_val, 1, &args, item_out);
        },
        @backingInt(ParMode.map) => blk: {
            const elem = vecReadVal(src.?, i);
            const args = [_]abi.TkyVal{elem};
            const call_st = rc.tky_closure_call(ctx, env, task.fn_val, 1, &args, item_out);
            rc.release(elem);
            break :blk call_st;
        },
        else => blk: {
            const elem = vecReadVal(src.?, i);
            const args = [_]abi.TkyVal{ abi.tkyInt(@intCast(i)), elem };
            const call_st = rc.tky_closure_call(ctx, env, task.fn_val, 2, &args, item_out);
            rc.release(elem);
            break :blk call_st;
        },
    };
}

pub fn parChunkWorker(
    ctx: ?*abi.TkyFiberCtx,
    env: ?*const abi.TkyEnv,
    arg: ?*anyopaque,
    out: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    const task: *ParChunkTask = @ptrCast(@alignCast(arg orelse return abi.TKY_DONE_OK));
    const out_ptr = out orelse return abi.TKY_DONE_OK;
    const start = task.start;
    const end = task.end;
    if (start >= end) {
        out_ptr.value = tky_array_empty();
        return abi.TKY_DONE_OK;
    }
    const src: ?*abi.TkyVec = if (task.mode != @backingInt(ParMode.fill))
        vecAs(task.src_arr, abi.TKY_OBJ_ARRAY)
    else
        null;

    const first_sp = parSafepointBatch(ctx);
    if (first_sp != abi.TKY_DONE_OK) return first_sp;

    var first_out: abi.TkyOutcome = .{ .value = abi.tkyUnit() };
    const first_st = parEvalOne(ctx, env, task, src, start, &first_out);
    if (first_st != abi.TKY_DONE_OK) {
        out_ptr.* = first_out;
        return first_st;
    }

    const total = end - start;
    const chunk = if (first_out.value.tag == abi.TKY_TAG_INT) blk: {
        const v = arrAllocLayout(abi.TKY_OBJ_ARRAY, abi.TKY_ARRAY_LAYOUT_I64, total);
        collections.vecI64Data(v)[0] = first_out.value.payload.i64_val;
        v.len = 1;
        break :blk v;
    } else if (first_out.value.tag == abi.TKY_TAG_F64) blk: {
        const v = arrAllocLayout(abi.TKY_OBJ_ARRAY, abi.TKY_ARRAY_LAYOUT_F64, total);
        collections.vecF64Data(v)[0] = first_out.value.payload.f64_val;
        v.len = 1;
        break :blk v;
    } else blk: {
        const v = arrAlloc(abi.TKY_OBJ_ARRAY, total);
        v.data.?[0] = first_out.value;
        v.len = 1;
        break :blk v;
    };

    for (start + 1..end) |i| {
        if (((i - start) & (PAR_SAFEPOINT_STRIDE - 1)) == 0) {
            const sp = parSafepointBatch(ctx);
            if (sp != abi.TKY_DONE_OK) {
                rc.release(abi.tkyObj(&chunk.hdr));
                return sp;
            }
        }
        var item_out: abi.TkyOutcome = .{ .value = abi.tkyUnit() };
        const st = parEvalOne(ctx, env, task, src, i, &item_out);
        if (st != abi.TKY_DONE_OK) {
            rc.release(abi.tkyObj(&chunk.hdr));
            out_ptr.* = item_out;
            return st;
        }
        if (chunk.hdr.tag == abi.TKY_ARRAY_LAYOUT_I64) {
            if (item_out.value.tag == abi.TKY_TAG_INT) {
                collections.vecI64Data(chunk)[chunk.len] = item_out.value.payload.i64_val;
            } else {
                vecPromoteToBoxed(chunk);
                chunk.data.?[chunk.len] = item_out.value;
            }
        } else if (chunk.hdr.tag == abi.TKY_ARRAY_LAYOUT_F64) {
            if (item_out.value.tag == abi.TKY_TAG_F64) {
                collections.vecF64Data(chunk)[chunk.len] = item_out.value.payload.f64_val;
            } else {
                vecPromoteToBoxed(chunk);
                chunk.data.?[chunk.len] = item_out.value;
            }
        } else {
            chunk.data.?[chunk.len] = item_out.value;
        }
        chunk.len += 1;
    }
    out_ptr.value = abi.tkyObj(&chunk.hdr);
    return abi.TKY_DONE_OK;
}

fn arrayParallelExec(
    ctx: ?*abi.TkyFiberCtx,
    env: ?*const abi.TkyEnv,
    mode: ParMode,
    chunk_size_opt: i64,
    count_arg: i64,
    fn_val: abi.TkyVal,
    src_arr: abi.TkyVal,
    out: ?*abi.TkyOutcome,
) c_int {
    const out_ptr = out orelse return abi.TKY_DONE_OK;
    const prep = prepareParallelChunks(@backingInt(mode), chunk_size_opt, count_arg, fn_val, src_arr);
    if (prep.use_seq) {
        return runParallelSequential(ctx, env, @backingInt(mode), count_arg, fn_val, src_arr, out_ptr);
    }
    const final_status_and_err = blk: {
        var err_val = abi.tkyUnit();
        const st = fiber.runParallelChunks(
            ctx,
            env,
            prep.num_chunks,
            prep.worker_fn,
            prep.tasks_raw,
            prep.task_stride,
            prep.out_chunks,
            &err_val,
        );
        break :blk .{ .st = st, .err = err_val };
    };
    return finishParallelChunks(
        final_status_and_err.st,
        final_status_and_err.err,
        prep.num_chunks,
        count_arg,
        src_arr,
        prep.out_chunks,
        prep.tasks_raw,
        out_ptr,
    );
}

pub const ParallelPrep = struct {
    use_seq: bool = true,
    num_chunks: usize = 0,
    tasks_raw: [*]u8 = undefined,
    task_stride: usize = @sizeOf(ParChunkTask),
    out_chunks: [*]abi.TkyVal = undefined,
    worker_fn: fiber.NativeFiberFn = parChunkWorker,
};

pub fn runParallelSequential(
    ctx: ?*abi.TkyFiberCtx,
    env: ?*const abi.TkyEnv,
    mode_int: i32,
    count_arg: i64,
    fn_val: abi.TkyVal,
    src_arr: abi.TkyVal,
    out_ptr: *abi.TkyOutcome,
) c_int {
    const mode: ParMode = @fromBackingInt(@intCast(mode_int));
    return switch (mode) {
        .fill => tky_array_tabulate(ctx, env, count_arg, fn_val, out_ptr),
        .map => tky_array_map(ctx, env, fn_val, src_arr, out_ptr),
        .map_with_index => tky_array_map_with_index(ctx, env, fn_val, src_arr, out_ptr),
    };
}

pub fn prepareParallelChunks(
    mode_int: i32,
    chunk_size_opt: i64,
    count_arg: i64,
    fn_val: abi.TkyVal,
    src_arr: abi.TkyVal,
) ParallelPrep {
    const mode: ParMode = @fromBackingInt(@intCast(mode_int));
    const n: i64 = if (mode == .fill) count_arg else blk: {
        const v = vecAs(src_arr, abi.TKY_OBJ_ARRAY) orelse return .{ .use_seq = true };
        break :blk @intCast(v.len);
    };
    if (n <= 0) return .{ .use_seq = true };
    const count: usize = std.math.cast(usize, n) orelse rc.tky_oom_abort("Array.parallel");
    const nw_raw = fiber.tky_sys_jobs();
    const nw: usize = if (nw_raw > 0) (std.math.cast(usize, nw_raw) orelse max_par_fibers) else 1;
    if (nw <= 1) return .{ .use_seq = true };

    var chunk_sz: usize = count;
    var num_chunks: usize = 1;
    if (chunk_size_opt <= 0) {
        if (n < array_par_default_threshold) return .{ .use_seq = true };
        const target_chunks = @min(@max(nw * 2, 2), max_par_fibers);
        chunk_sz = @max(ceilDiv(count, target_chunks), 64);
        num_chunks = ceilDiv(count, chunk_sz);
        if (num_chunks <= 1) return .{ .use_seq = true };
    } else {
        chunk_sz = std.math.cast(usize, chunk_size_opt) orelse count;
        if (count <= chunk_sz) return .{ .use_seq = true };
        const max_fibers = @min(@max(nw * 4, 4), max_par_fibers);
        num_chunks = ceilDiv(count, chunk_sz);
        if (num_chunks > max_fibers) {
            chunk_sz = ceilDiv(count, max_fibers);
            num_chunks = ceilDiv(count, chunk_sz);
        }
        if (num_chunks <= 1) return .{ .use_seq = true };
    }

    rc.tky_promote_shared_val(fn_val);
    if (mode != .fill) rc.tky_promote_shared_val(src_arr);

    const tasks_raw = rc.xcalloc(num_chunks, @sizeOf(ParChunkTask), "tky_array_parallel_exec").?;
    const tasks: [*]ParChunkTask = @ptrCast(@alignCast(tasks_raw));
    for (0..num_chunks) |c| {
        const start = c * chunk_sz;
        const end = @min(start + chunk_sz, count);
        tasks[c] = .{
            .mode = mode_int,
            .fn_val = fn_val,
            .src_arr = src_arr,
            .start = start,
            .end = end,
        };
    }
    const chunks_raw = rc.xcalloc(num_chunks, @sizeOf(abi.TkyVal), "tky_array_parallel_exec").?;
    const out_chunks: [*]abi.TkyVal = @ptrCast(@alignCast(chunks_raw));
    for (0..num_chunks) |c| out_chunks[c] = abi.tkyUnit();
    return .{
        .use_seq = false,
        .num_chunks = num_chunks,
        .tasks_raw = @ptrCast(tasks),
        .task_stride = @sizeOf(ParChunkTask),
        .out_chunks = out_chunks,
        .worker_fn = parChunkWorker,
    };
}

pub fn finishParallelChunks(
    final_status: c_int,
    err_val: abi.TkyVal,
    num_chunks: usize,
    count_arg: i64,
    src_arr: abi.TkyVal,
    out_chunks: [*]abi.TkyVal,
    tasks_raw: [*]u8,
    out_ptr: *abi.TkyOutcome,
) c_int {
    defer sys.free(@ptrCast(tasks_raw));
    defer sys.free(@ptrCast(out_chunks));
    const count: usize = blk: {
        if (count_arg > 0) break :blk @intCast(count_arg);
        if (vecAs(src_arr, abi.TKY_OBJ_ARRAY)) |v| break :blk v.len;
        break :blk 0;
    };
    if (final_status != abi.TKY_DONE_OK) {
        for (0..num_chunks) |c| rc.release(out_chunks[c]);
        out_ptr.value = err_val;
        return final_status;
    }

    var common_sample: ?*const abi.TkyVec = null;
    var use_boxed = false;
    for (0..num_chunks) |c| {
        if (vecAs(out_chunks[c], abi.TKY_OBJ_ARRAY)) |cv| {
            if (cv.len == 0) continue;
            if (!use_boxed) {
                if (common_sample) |cs| {
                    if (!vecLayoutsMatch(cs, cv)) use_boxed = true;
                } else {
                    common_sample = cv;
                }
            }
        }
    }
    const res = if (!use_boxed and common_sample != null)
        arrAllocLike(abi.TKY_OBJ_ARRAY, common_sample.?, count)
    else
        arrAllocLayout(abi.TKY_OBJ_ARRAY, abi.TKY_ARRAY_LAYOUT_VAL, count);
    var offset: usize = 0;
    for (0..num_chunks) |c| {
        const cv_val = out_chunks[c];
        if (vecAs(cv_val, abi.TKY_OBJ_ARRAY)) |cv| {
            if (cv.len > 0) {
                if (vecLayoutsMatch(cv, res) and res.hdr.tag == abi.TKY_ARRAY_LAYOUT_VAL and rc.isUnique(cv_val)) {
                    const dst = res.data.?;
                    const src = cv.data.?;
                    @memcpy(dst[offset .. offset + cv.len], src[0..cv.len]);
                    offset += cv.len;
                    cv.len = 0;
                    rc.incCowReuse();
                } else {
                    copyVecRangeInto(res, offset, cv, cv.len);
                    offset += cv.len;
                }
            }
        }
        rc.release(cv_val);
    }
    res.len = offset;
    out_ptr.value = abi.tkyObj(&res.hdr);
    return abi.TKY_DONE_OK;
}

pub export fn tky_array_parallel_fill(
    ctx: ?*abi.TkyFiberCtx,
    env: ?*const abi.TkyEnv,
    n: i64,
    fn_val: abi.TkyVal,
    out: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    return arrayParallelExec(ctx, env, .fill, 0, n, fn_val, abi.tkyUnit(), out);
}

pub export fn tky_array_parallel_map(
    ctx: ?*abi.TkyFiberCtx,
    env: ?*const abi.TkyEnv,
    fn_val: abi.TkyVal,
    arr: abi.TkyVal,
    out: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    return arrayParallelExec(ctx, env, .map, 0, 0, fn_val, arr, out);
}

pub export fn tky_array_parallel_map_with_index(
    ctx: ?*abi.TkyFiberCtx,
    env: ?*const abi.TkyEnv,
    fn_val: abi.TkyVal,
    arr: abi.TkyVal,
    out: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    return arrayParallelExec(ctx, env, .map_with_index, 0, 0, fn_val, arr, out);
}

pub export fn tky_array_parallel_fill_chunked(
    ctx: ?*abi.TkyFiberCtx,
    env: ?*const abi.TkyEnv,
    chunk_size: i64,
    n: i64,
    fn_val: abi.TkyVal,
    out: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    return arrayParallelExec(ctx, env, .fill, @max(chunk_size, 1), n, fn_val, abi.tkyUnit(), out);
}

pub export fn tky_array_parallel_map_chunked(
    ctx: ?*abi.TkyFiberCtx,
    env: ?*const abi.TkyEnv,
    chunk_size: i64,
    fn_val: abi.TkyVal,
    arr: abi.TkyVal,
    out: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    return arrayParallelExec(ctx, env, .map, @max(chunk_size, 1), 0, fn_val, arr, out);
}

pub export fn tky_array_parallel_map_with_index_chunked(
    ctx: ?*abi.TkyFiberCtx,
    env: ?*const abi.TkyEnv,
    chunk_size: i64,
    fn_val: abi.TkyVal,
    arr: abi.TkyVal,
    out: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    return arrayParallelExec(ctx, env, .map_with_index, @max(chunk_size, 1), 0, fn_val, arr, out);
}

// ============================================================================
// MutableArray (18 C ABI exports)
// ============================================================================

pub export fn tky_mut_array_new() callconv(.c) abi.TkyVal {
    return abi.tkyObj(&arrAlloc(abi.TKY_OBJ_MUT_ARRAY, 0).hdr);
}

pub export fn tky_mut_array_with_capacity(cap: i64) callconv(.c) abi.TkyVal {
    return abi.tkyObj(&arrAlloc(abi.TKY_OBJ_MUT_ARRAY, capacityHint(cap)).hdr);
}

pub export fn tky_mut_array_get_opt(arr: abi.TkyVal, idx: i64) callconv(.c) abi.TkyVal {
    return vecGetOpt(abi.TKY_OBJ_MUT_ARRAY, arr, idx);
}

pub export fn tky_mut_array_get_or(arr: abi.TkyVal, idx: i64, def_val: abi.TkyVal) callconv(.c) abi.TkyVal {
    return vecGetOr(abi.TKY_OBJ_MUT_ARRAY, arr, idx, def_val);
}

pub export fn tky_mut_array_set(arr: abi.TkyVal, idx: i64, val: abi.TkyVal) callconv(.c) void {
    const v = vecAs(arr, abi.TKY_OBJ_MUT_ARRAY) orelse return;
    if (idx < 0 or @as(u64, @bitCast(idx)) >= v.len) return;
    mutArraySetUnchecked(v, @intCast(idx), val);
}

pub export fn tky_mut_array_set_opt(arr: abi.TkyVal, idx: i64, val: abi.TkyVal) callconv(.c) abi.TkyVal {
    const v = vecAs(arr, abi.TKY_OBJ_MUT_ARRAY) orelse return rc.tky_option_none();
    if (idx < 0 or @as(u64, @bitCast(idx)) >= v.len) return rc.tky_option_none();
    mutArraySetUnchecked(v, @intCast(idx), val);
    return rc.tky_option_some(abi.tkyUnit());
}

pub export fn tky_mut_array_push_slow(v: *abi.TkyVec, val: abi.TkyVal) callconv(.c) void {
    if (v.hdr.tag == abi.TKY_ARRAY_LAYOUT_AOS) {
        if (abi.vecAosDesc(&v.hdr)) |desc| {
            var stack_buf: [max_aos_stack_bytes]u8 align(16) = undefined;
            const tmp = aosTempAlloc(desc.elem_size, &stack_buf);
            defer aosTempFree(tmp.ptr, tmp.heap);
            if (aosUnboxInto(desc, val, tmp.ptr)) {
                if (v.len == v.cap) {
                    const elem_size: usize = desc.elem_size;
                    if (v.cap > (max_usize / elem_size) / 2) {
                        aosDropElem(desc, tmp.ptr);
                        rc.tky_oom_abort("tky_mut_array_push_slow");
                    }
                    const ncap: usize = if (v.cap == 0) 8 else v.cap * 2;
                    vecEnsureCapOrAbort(v, ncap, "tky_mut_array_push_slow");
                }
                if (abi.objMeta(&v.hdr).shared != abi.SHARED_LOCAL) aosPromoteElem(desc, tmp.ptr);
                const dst = aosElemPtrMut(v, desc, v.len);
                @memcpy(dst[0..desc.elem_size], tmp.ptr[0..desc.elem_size]);
                v.len += 1;
                return;
            }
        }
        vecPromoteToBoxed(v);
    } else if (!valMatchesLayout(v.hdr.tag, val)) {
        vecPromoteToBoxed(v);
    }
    promoteIfShared(&v.hdr, val);
    if (v.len == v.cap) {
        const elem_size = vecElemSize(v.hdr.tag);
        if (v.cap > (max_usize / elem_size) / 2) {
            rc.tky_oom_abort("tky_mut_array_push_slow");
        }
        const ncap: usize = if (v.cap == 0) 8 else v.cap * 2;
        vecEnsureCapOrAbort(v, ncap, "tky_mut_array_push_slow");
    }
    vecWriteSlotAssumeMatch(v, v.len, val);
    v.len += 1;
}

pub export fn tky_mut_array_push(arr: abi.TkyVal, val: abi.TkyVal) callconv(.c) void {
    const v = vecAs(arr, abi.TKY_OBJ_MUT_ARRAY) orelse return;
    if (v.hdr.tag != abi.TKY_ARRAY_LAYOUT_AOS and v.len < v.cap and valMatchesLayout(v.hdr.tag, val) and
        (val.tag != abi.TKY_TAG_OBJ or abi.objMeta(&v.hdr).shared == abi.SHARED_LOCAL))
    {
        vecWriteSlotAssumeMatch(v, v.len, val);
        v.len += 1;
    } else {
        tky_mut_array_push_slow(v, val);
    }
}

pub export fn tky_mut_array_pop(arr: abi.TkyVal) callconv(.c) abi.TkyVal {
    const v = vecAs(arr, abi.TKY_OBJ_MUT_ARRAY) orelse return rc.tky_option_none();
    if (v.len == 0) return rc.tky_option_none();
    v.len -= 1;
    if (v.hdr.tag == abi.TKY_ARRAY_LAYOUT_AOS) {
        const last = vecReadVal(v, v.len);
        const opt = rc.tky_option_some(last);
        if (abi.vecAosDesc(&v.hdr)) |desc| {
            aosDropElem(desc, aosElemPtrMut(v, desc, v.len));
        }
        rc.release(last);
        return opt;
    }
    const last = vecBorrowVal(v, v.len);
    const opt = rc.tky_option_some(last);
    rc.release(last);
    return opt;
}

pub export fn tky_mut_array_clear(arr: abi.TkyVal) callconv(.c) void {
    const v = vecAs(arr, abi.TKY_OBJ_MUT_ARRAY) orelse return;
    if (v.hdr.tag == abi.TKY_ARRAY_LAYOUT_VAL) {
        if (v.data) |data| {
            for (0..v.len) |i| rc.release(data[i]);
        }
    } else if (v.hdr.tag == abi.TKY_ARRAY_LAYOUT_AOS) {
        if (abi.vecAosDesc(&v.hdr)) |desc| {
            if (abi.aosDescHasRc(desc)) {
                if (desc.drop_elem) |drop| {
                    if (v.data) |data| {
                        const base: [*]u8 = @ptrCast(data);
                        for (0..v.len) |i| drop(base + i * desc.elem_size);
                    }
                }
            }
        }
    }
    v.len = 0;
}

pub export fn tky_mut_array_to_array(arr: abi.TkyVal) callconv(.c) abi.TkyVal {
    // Preserve atomic RC if a shared array cycled through from_array, and freeze
    // in place when unique so `frozen.obj == local.obj` (required by tsan_freeze).
    return vecConvertKind(abi.TKY_OBJ_MUT_ARRAY, abi.TKY_OBJ_ARRAY, arr);
}

pub export fn tky_mut_array_from_array(arr: abi.TkyVal) callconv(.c) abi.TkyVal {
    return vecConvertKind(abi.TKY_OBJ_ARRAY, abi.TKY_OBJ_MUT_ARRAY, arr);
}

pub export fn tky_mut_array_from_array_layout(arr: abi.TkyVal, layout: u32) callconv(.c) abi.TkyVal {
    const res = vecConvertKind(abi.TKY_OBJ_ARRAY, abi.TKY_OBJ_MUT_ARRAY, arr);
    if (isFlatLayoutId(layout)) {
        tky_mut_array_ensure_layout_obj_inplace(abi.tkyValAsObj(res, abi.TKY_OBJ_MUT_ARRAY), layout);
    }
    return res;
}
