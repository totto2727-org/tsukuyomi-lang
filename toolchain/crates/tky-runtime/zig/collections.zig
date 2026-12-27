const std = @import("std");
const builtin = @import("builtin");
const abi = @import("abi.zig");
const rc = @import("rc.zig");
const is_wasm = builtin.target.cpu.arch.isWasm();
const sys = if (is_wasm) @import("libc_wasm32.zig") else std.c;
const fiber = if (is_wasm) @import("fiber_wasm32.zig") else @import("fiber.zig");

const max_usize: usize = std.math.maxInt(usize);
const max_capacity_hint: i64 = 16_777_216;
const array_par_default_threshold: i64 = 256;
const max_par_fibers: usize = 64;

const slot_empty: u8 = 0;
const slot_occupied: u8 = 1;
const slot_tombstone: u8 = 2;

const KvPair = struct {
    key: abi.TkyVal,
    val: abi.TkyVal,
};

const ParMode = enum(c_int) {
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

inline fn safepoint(ctx: ?*abi.TkyFiberCtx) c_int {
    const c = ctx orelse return abi.TKY_DONE_OK;
    if (abi.isCancelled(c)) return abi.TKY_DONE_CANCELLED;
    c.reductions -= 1;
    if (c.reductions <= 0) {
        c.reductions = abi.REDUCTION_BUDGET;
        return fiber.tky_safepoint_slow(c);
    }
    return abi.TKY_DONE_OK;
}

inline fn ceilDiv(n: usize, d: usize) usize {
    return ((n - 1) / d) + 1;
}

inline fn promoteIfShared(hdr: *const abi.TkyObjHeader, val: abi.TkyVal) void {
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

inline fn vecTypedData(comptime T: type, v: *abi.TkyVec) [*]T {
    return @ptrCast(@alignCast(v.data.?));
}

inline fn vecTypedDataConst(comptime T: type, v: *const abi.TkyVec) [*]const T {
    return @ptrCast(@alignCast(v.data.?));
}

inline fn vecI64Data(v: *abi.TkyVec) [*]i64 {
    return vecTypedData(i64, v);
}

inline fn vecI64DataConst(v: *const abi.TkyVec) [*]const i64 {
    return vecTypedDataConst(i64, v);
}

inline fn vecF64Data(v: *abi.TkyVec) [*]f64 {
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
    return if (v.hdr.tag == abi.TKY_ARRAY_LAYOUT_VAL)
        rc.retain(v.data.?[idx])
    else
        vecBorrowVal(v, idx);
}

inline fn valMatchesLayout(layout: u32, val: abi.TkyVal) bool {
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

inline fn vecWriteFlatSlotAssumeMatch(v: *abi.TkyVec, idx: usize, val: abi.TkyVal) void {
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

inline fn vecWriteSlotAssumeMatch(v: *abi.TkyVec, idx: usize, val: abi.TkyVal) void {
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

fn vecPromoteToBoxed(v: *abi.TkyVec) void {
    const layout = v.hdr.tag;
    if (layout == abi.TKY_ARRAY_LAYOUT_VAL) return;
    if (v.cap == 0) {
        v.hdr.tag = abi.TKY_ARRAY_LAYOUT_VAL;
        return;
    }
    const max_elems = max_usize / @sizeOf(abi.TkyVal);
    if (v.cap > max_elems) rc.tky_oom_abort("vecPromoteToBoxed");
    const raw = sys.calloc(v.cap, @sizeOf(abi.TkyVal)) orelse rc.tky_oom_abort("vecPromoteToBoxed");
    const dst: [*]abi.TkyVal = @ptrCast(@alignCast(raw));
    for (0..v.len) |i| dst[i] = vecBorrowVal(v, i);
    if (v.data) |old| sys.free(@ptrCast(old));
    v.data = dst;
    v.hdr.tag = abi.TKY_ARRAY_LAYOUT_VAL;
}

pub fn arrAllocLayout(kind: u32, layout: u32, cap: usize) *abi.TkyVec {
    const elem_size = vecElemSize(layout);
    if (cap > max_usize / elem_size) {
        rc.stderrWrite("tky_rt: array capacity overflow\n");
        sys.abort();
    }
    const hdr = rc.allocObj(@sizeOf(abi.TkyVec), kind, layout, vecDrop);
    const v: *abi.TkyVec = @ptrCast(@alignCast(hdr));
    v.len = 0;
    v.cap = cap;
    if (cap > 0) {
        const mem = sys.calloc(cap, elem_size) orelse {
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
    const elem_size = vecElemSize(v.hdr.tag);
    const max_elems = max_usize / elem_size;
    if (needed > max_elems) return false;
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

fn vecEnsureCapOrAbort(v: *abi.TkyVec, needed: usize, ctx: [*:0]const u8) void {
    if (!vecGrowTo(v, needed)) {
        rc.tky_oom_abort(ctx);
    }
}

pub fn arrPushUncheckedGrow(v: *abi.TkyVec, val: abi.TkyVal) bool {
    if (v.len == max_usize) return false;
    if (!valMatchesLayout(v.hdr.tag, val)) {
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
        }
        sys.free(@ptrCast(data));
    }
    v.data = null;
    v.len = 0;
    v.cap = 0;
}

fn arrClone(src: *const abi.TkyVec, kind: u32, min_cap: usize) *abi.TkyVec {
    const ncap = @max(src.cap, min_cap);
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

fn arrCloneBoxed(src: *const abi.TkyVec, kind: u32, min_cap: usize) *abi.TkyVec {
    const ncap = @max(src.cap, min_cap);
    const dst = arrAllocLayout(kind, abi.TKY_ARRAY_LAYOUT_VAL, ncap);
    dst.len = src.len;
    if (src.len > 0) {
        const dd = dst.data.?;
        for (0..src.len) |i| dd[i] = vecReadVal(src, i);
    }
    return dst;
}

fn vecFromList(comptime kind: u32, list: abi.TkyVal) abi.TkyVal {
    const n: usize = rc.tky_box_len(list);
    const v = arrAlloc(kind, n);
    v.len = n;
    if (n > 0) {
        const data = v.data.?;
        for (0..n) |i| data[i] = rc.tky_box_get(list, @intCast(i));
    }
    return abi.tkyObj(&v.hdr);
}

fn vecToList(comptime kind: u32, arr: abi.TkyVal) abi.TkyVal {
    const v = vecAs(arr, kind) orelse return rc.tky_list_new(0, null);
    if (v.hdr.tag == abi.TKY_ARRAY_LAYOUT_VAL) {
        return rc.tky_list_new(@intCast(v.len), v.data);
    }
    if (v.len == 0) return rc.tky_list_new(0, null);
    const obj = rc.allocObjUninit(
        @sizeOf(abi.TkyBox) + @sizeOf(abi.TkyVal) * v.len,
        abi.TKY_OBJ_LIST,
        0,
        rc.tky_box_drop,
    );
    const b: *abi.TkyBox = @ptrCast(@alignCast(obj));
    b.len = @intCast(v.len);
    const fields = b.fieldsPtr();
    for (0..v.len) |i| fields[i] = vecBorrowVal(v, i);
    return abi.tkyObj(&b.hdr);
}

fn vecGet(comptime kind: u32, arr: abi.TkyVal, idx: i64) abi.TkyVal {
    const v = vecAs(arr, kind) orelse return abi.tkyUnit();
    if (idx < 0 or @as(u64, @bitCast(idx)) >= v.len) return abi.tkyUnit();
    return vecReadVal(v, @intCast(idx));
}

fn vecGetOpt(comptime kind: u32, arr: abi.TkyVal, idx: i64) abi.TkyVal {
    const v = vecAs(arr, kind) orelse return rc.tky_option_none();
    if (idx < 0 or @as(u64, @bitCast(idx)) >= v.len) return rc.tky_option_none();
    return rc.tky_option_some(vecBorrowVal(v, @intCast(idx)));
}

fn vecGetOr(comptime kind: u32, arr: abi.TkyVal, idx: i64, def_val: abi.TkyVal) abi.TkyVal {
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

fn mutArraySetUnchecked(v: *abi.TkyVec, idx: usize, val: abi.TkyVal) void {
    if (!valMatchesLayout(v.hdr.tag, val)) {
        vecPromoteToBoxed(v);
    }
    promoteIfShared(&v.hdr, val);
    vecReplaceSlotAssumeMatch(v, idx, val);
}

fn arraySetInPlaceOrClone(arr: abi.TkyVal, v: *abi.TkyVec, idx: usize, val: abi.TkyVal) abi.TkyVal {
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

fn arraySliceCopy(v: *const abi.TkyVec, start: usize, end: usize) abi.TkyVal {
    const slen = end - start;
    const out = arrAllocLayout(abi.TKY_OBJ_ARRAY, v.hdr.tag, slen);
    out.len = slen;
    if (slen > 0) {
        if (v.hdr.tag == abi.TKY_ARRAY_LAYOUT_VAL) {
            const src = v.data.?;
            const dst = out.data.?;
            for (0..slen) |i| dst[i] = rc.retain(src[start + i]);
        } else {
            const elem_size = vecElemSize(v.hdr.tag);
            const src: [*]const u8 = @ptrCast(v.data.?);
            const dst: [*]u8 = @ptrCast(out.data.?);
            @memcpy(dst[0 .. slen * elem_size], src[start * elem_size .. (start + slen) * elem_size]);
        }
    }
    return abi.tkyObj(&out.hdr);
}

fn vecConvertKind(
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
    htClear(@ptrCast(@alignCast(hdr)));
}

fn htAlloc(kind: u32) *abi.TkyMap {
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
                var idx: usize = @as(usize, rc.valHashU32(old[i].key)) & mask;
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
    var idx: usize = @as(usize, rc.valHashU32(key)) & mask;
    var first_tomb: ?usize = null;
    while (true) {
        switch (slots[idx].state) {
            slot_empty => {
                const target = first_tomb orelse idx;
                if (slots[target].state == slot_empty) m.used += 1;
                slots[target] = .{
                    .state = slot_occupied,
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
                if (rc.tky_val_eq(slots[idx].key, key)) {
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
    var idx: usize = @as(usize, rc.valHashU32(key)) & mask;
    while (true) {
        if (slots[idx].state == slot_empty) return false;
        if (slots[idx].state == slot_occupied and rc.tky_val_eq(slots[idx].key, key)) {
            rc.release(slots[idx].key);
            rc.release(slots[idx].val);
            slots[idx] = .{
                .state = slot_tombstone,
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
    var idx: usize = @as(usize, rc.valHashU32(key)) & mask;
    while (true) {
        if (slots[idx].state == slot_empty) return null;
        if (slots[idx].state == slot_occupied and rc.tky_val_eq(slots[idx].key, key)) {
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
            var idx: usize = @as(usize, rc.valHashU32(sslots[i].key)) & mask;
            while (dslots[idx].state == slot_occupied) idx = (idx + 1) & mask;
            dslots[idx] = .{
                .state = slot_occupied,
                .key = rc.retain(sslots[i].key),
                .val = rc.retain(sslots[i].val),
            };
            dst.len += 1;
            dst.used += 1;
        }
    }
    return dst;
}

fn htClear(m: *abi.TkyMap) void {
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

fn htKeysList(m: *const abi.TkyMap) abi.TkyVal {
    if (m.len == 0) return rc.tky_list_new(0, null);
    const raw = rc.xcalloc(m.len, @sizeOf(abi.TkyVal), "tky_ht_keys_list");
    const keys: [*]abi.TkyVal = @ptrCast(@alignCast(raw));
    defer sys.free(@ptrCast(keys));
    const slots = m.slots.?;
    var k: usize = 0;
    for (0..m.cap) |i| {
        if (slots[i].state == slot_occupied) {
            keys[k] = slots[i].key;
            k += 1;
        }
    }
    if (k > 1) {
        rc.qsort(@ptrCast(keys), k, @sizeOf(abi.TkyVal), cmpValC);
    }
    return rc.tky_list_new(@intCast(k), keys);
}

fn htValuesList(m: *const abi.TkyMap) abi.TkyVal {
    const kvs = htCollectSortedKvs(m) orelse return rc.tky_list_new(0, null);
    defer sys.free(@ptrCast(kvs));
    const n = m.len;
    const raw = rc.xcalloc(n, @sizeOf(abi.TkyVal), "tky_ht_values_list");
    const vals: [*]abi.TkyVal = @ptrCast(@alignCast(raw));
    defer sys.free(@ptrCast(vals));
    for (0..n) |i| vals[i] = kvs[i].val;
    return rc.tky_list_new(@intCast(n), vals);
}

fn htEntriesList(m: *const abi.TkyMap) abi.TkyVal {
    const kvs = htCollectSortedKvs(m) orelse return rc.tky_list_new(0, null);
    defer sys.free(@ptrCast(kvs));
    const n = m.len;
    const raw = rc.xcalloc(n, @sizeOf(abi.TkyVal), "tky_ht_entries_list");
    const pairs: [*]abi.TkyVal = @ptrCast(@alignCast(raw));
    defer sys.free(@ptrCast(pairs));
    for (0..n) |i| {
        const fs = [_]abi.TkyVal{ kvs[i].key, kvs[i].val };
        pairs[i] = rc.tky_box_new(abi.TKY_OBJ_TUPLE, 0, 2, &fs);
    }
    const list = rc.tky_list_new(@intCast(n), pairs);
    for (0..n) |i| rc.release(pairs[i]);
    return list;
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
// Immutable Array (29 C ABI exports)
// ============================================================================

pub export fn tky_array_empty() callconv(.c) abi.TkyVal {
    return abi.tkyObj(&arrAlloc(abi.TKY_OBJ_ARRAY, 0).hdr);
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

pub export fn tky_array_from_list(list: abi.TkyVal) callconv(.c) abi.TkyVal {
    return vecFromList(abi.TKY_OBJ_ARRAY, list);
}

pub export fn tky_array_to_list(arr: abi.TkyVal) callconv(.c) abi.TkyVal {
    return vecToList(abi.TKY_OBJ_ARRAY, arr);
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

pub export fn tky_array_unsafe_get(arr: abi.TkyVal, idx: i64) callconv(.c) abi.TkyVal {
    return vecUnsafeGet(abi.TKY_OBJ_ARRAY, "Array", arr, idx);
}

pub export fn tky_array_push(arr: abi.TkyVal, val: abi.TkyVal) callconv(.c) abi.TkyVal {
    const v = vecAs(arr, abi.TKY_OBJ_ARRAY) orelse {
        const nv = arrAlloc(abi.TKY_OBJ_ARRAY, 8);
        nv.data.?[0] = rc.retain(val);
        nv.len = 1;
        return abi.tkyObj(&nv.hdr);
    };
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

pub export fn tky_array_slice(arr: abi.TkyVal, start: i64, end: i64) callconv(.c) abi.TkyVal {
    const v = vecAs(arr, abi.TKY_OBJ_ARRAY) orelse return tky_array_empty();
    const n: i64 = @intCast(v.len);
    const lo = @max(start, 0);
    const hi = @min(end, n);
    if (lo >= hi) return abi.tkyObj(&arrAllocLayout(abi.TKY_OBJ_ARRAY, v.hdr.tag, 0).hdr);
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
    return tky_array_slice(arr, start, end);
}

pub export fn tky_array_unsafe_slice(arr: abi.TkyVal, start: i64, end: i64) callconv(.c) abi.TkyVal {
    const v = vecAs(arr, abi.TKY_OBJ_ARRAY) orelse rc.tky_bounds_trap("Array.slice", start, 0);
    if (start < 0 or end < start or @as(u64, @bitCast(end)) > v.len) {
        rc.tky_bounds_trap("Array.slice", start, @intCast(v.len));
    }
    return arraySliceCopy(v, @intCast(start), @intCast(end));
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
                if (dst.hdr.tag != src.hdr.tag) {
                    vecPromoteToBoxed(dst);
                }
                if (dst.hdr.tag == abi.TKY_ARRAY_LAYOUT_VAL and
                    src.hdr.tag == abi.TKY_ARRAY_LAYOUT_VAL and
                    abi.objMeta(&dst.hdr).shared != abi.SHARED_LOCAL)
                {
                    for (0..lb) |i| rc.tky_promote_shared_val(src.data.?[i]);
                }
            }
            rc.incCowReuse();
            if (lb > max_usize - la) rc.tky_oom_abort("tky_array_concat");
            vecEnsureCapOrAbort(dst, la + lb, "tky_array_concat");
            if (vb) |src| {
                if (dst.hdr.tag == abi.TKY_ARRAY_LAYOUT_VAL) {
                    const dd = dst.data.?;
                    for (0..lb) |i| dd[la + i] = vecReadVal(src, i);
                } else {
                    const elem_size = vecElemSize(dst.hdr.tag);
                    const sd: [*]const u8 = @ptrCast(src.data.?);
                    const dd: [*]u8 = @ptrCast(dst.data.?);
                    @memcpy(dd[la * elem_size .. (la + lb) * elem_size], sd[0 .. lb * elem_size]);
                }
            }
            dst.len = la + lb;
            return rc.retain(a);
        }
    }
    if (lb > max_usize - la) rc.tky_oom_abort("tky_array_concat");
    const out_layout: u32 = if (la > 0 and lb > 0)
        (if (va.?.hdr.tag == vb.?.hdr.tag) va.?.hdr.tag else abi.TKY_ARRAY_LAYOUT_VAL)
    else if (la > 0)
        va.?.hdr.tag
    else if (lb > 0)
        vb.?.hdr.tag
    else
        abi.TKY_ARRAY_LAYOUT_VAL;
    const out = arrAllocLayout(abi.TKY_OBJ_ARRAY, out_layout, la + lb);
    out.len = la + lb;
    if (la > 0) {
        if (out_layout == abi.TKY_ARRAY_LAYOUT_VAL) {
            const dd = out.data.?;
            for (0..la) |i| dd[i] = vecReadVal(va.?, i);
        } else {
            const elem_size = vecElemSize(out_layout);
            const sa: [*]const u8 = @ptrCast(va.?.data.?);
            const dd: [*]u8 = @ptrCast(out.data.?);
            @memcpy(dd[0 .. la * elem_size], sa[0 .. la * elem_size]);
        }
    }
    if (lb > 0) {
        if (out_layout == abi.TKY_ARRAY_LAYOUT_VAL) {
            const dd = out.data.?;
            for (0..lb) |i| dd[la + i] = vecReadVal(vb.?, i);
        } else {
            const elem_size = vecElemSize(out_layout);
            const sb: [*]const u8 = @ptrCast(vb.?.data.?);
            const dd: [*]u8 = @ptrCast(out.data.?);
            @memcpy(dd[la * elem_size .. (la + lb) * elem_size], sb[0 .. lb * elem_size]);
        }
    }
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
    const res = arrAllocLayout(abi.TKY_OBJ_ARRAY, v.hdr.tag, v.len);
    for (0..v.len) |i| {
        const sp = safepoint(ctx);
        if (sp != abi.TKY_DONE_OK) {
            rc.release(abi.tkyObj(&res.hdr));
            return sp;
        }
        const elem = vecReadVal(v, i);
        const args = [_]abi.TkyVal{elem};
        var pred_out: abi.TkyOutcome = .{ .value = abi.tkyUnit() };
        const st = rc.tky_closure_call(ctx, env, fn_val, 1, &args, &pred_out);
        if (st != abi.TKY_DONE_OK) {
            rc.release(elem);
            rc.release(abi.tkyObj(&res.hdr));
            out_ptr.* = pred_out;
            return st;
        }
        const keep = pred_out.value.tag == abi.TKY_TAG_BOOL and pred_out.value.payload.b_val;
        rc.release(pred_out.value);
        if (keep) {
            if (res.hdr.tag == abi.TKY_ARRAY_LAYOUT_VAL) {
                res.data.?[res.len] = elem;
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
        const single = vecBorrowVal(outer, 0);
        if (vecAs(single, abi.TKY_OBJ_ARRAY) != null) return rc.retain(single);
        return tky_array_empty();
    }
    var total_len: usize = 0;
    var common_layout: ?u32 = null;
    for (0..outer.len) |c| {
        if (vecAs(vecBorrowVal(outer, c), abi.TKY_OBJ_ARRAY)) |cv| {
            if (cv.len == 0) continue;
            if (cv.len > max_usize - total_len) rc.tky_oom_abort("tky_array_concat_chunks");
            total_len += cv.len;
            if (common_layout) |cl| {
                if (cl != cv.hdr.tag) common_layout = abi.TKY_ARRAY_LAYOUT_VAL;
            } else {
                common_layout = cv.hdr.tag;
            }
        }
    }
    if (total_len == 0) return tky_array_empty();
    const out_layout = common_layout orelse abi.TKY_ARRAY_LAYOUT_VAL;
    const res = arrAllocLayout(abi.TKY_OBJ_ARRAY, out_layout, total_len);
    res.len = total_len;
    var off: usize = 0;
    for (0..outer.len) |c| {
        if (vecAs(vecBorrowVal(outer, c), abi.TKY_OBJ_ARRAY)) |cv| {
            if (cv.len == 0) continue;
            if (out_layout == abi.TKY_ARRAY_LAYOUT_VAL) {
                const dd = res.data.?;
                for (0..cv.len) |j| {
                    dd[off] = vecReadVal(cv, j);
                    off += 1;
                }
            } else {
                const elem_size = vecElemSize(out_layout);
                const sd: [*]const u8 = @ptrCast(cv.data.?);
                const dd: [*]u8 = @ptrCast(res.data.?);
                @memcpy(dd[off * elem_size .. (off + cv.len) * elem_size], sd[0 .. cv.len * elem_size]);
                off += cv.len;
            }
        }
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
    const chunk = arrAlloc(abi.TKY_OBJ_ARRAY, end - start);
    const src: ?*abi.TkyVec = if (task.mode != @intFromEnum(ParMode.fill))
        vecAs(task.src_arr, abi.TKY_OBJ_ARRAY)
    else
        null;
    for (start..end) |i| {
        const sp = safepoint(ctx);
        if (sp != abi.TKY_DONE_OK) {
            rc.release(abi.tkyObj(&chunk.hdr));
            return sp;
        }
        var item_out: abi.TkyOutcome = .{ .value = abi.tkyUnit() };
        const st: c_int = switch (task.mode) {
            @intFromEnum(ParMode.fill) => blk: {
                const args = [_]abi.TkyVal{abi.tkyInt(@intCast(i))};
                break :blk rc.tky_closure_call(ctx, env, task.fn_val, 1, &args, &item_out);
            },
            @intFromEnum(ParMode.map) => blk: {
                const elem = vecReadVal(src.?, i);
                const args = [_]abi.TkyVal{elem};
                const call_st = rc.tky_closure_call(ctx, env, task.fn_val, 1, &args, &item_out);
                rc.release(elem);
                break :blk call_st;
            },
            else => blk: {
                const elem = vecReadVal(src.?, i);
                const args = [_]abi.TkyVal{ abi.tkyInt(@intCast(i)), elem };
                const call_st = rc.tky_closure_call(ctx, env, task.fn_val, 2, &args, &item_out);
                rc.release(elem);
                break :blk call_st;
            },
        };
        if (st != abi.TKY_DONE_OK) {
            rc.release(abi.tkyObj(&chunk.hdr));
            out_ptr.* = item_out;
            return st;
        }
        chunk.data.?[chunk.len] = item_out.value;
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
    const prep = prepareParallelChunks(@intFromEnum(mode), chunk_size_opt, count_arg, fn_val, src_arr);
    if (prep.use_seq) {
        return runParallelSequential(ctx, env, @intFromEnum(mode), count_arg, fn_val, src_arr, out_ptr);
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
    const mode: ParMode = @enumFromInt(mode_int);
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
    const mode: ParMode = @enumFromInt(mode_int);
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
        const max_fibers = @min(nw, max_par_fibers);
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

    var common_layout: ?u32 = null;
    for (0..num_chunks) |c| {
        if (vecAs(out_chunks[c], abi.TKY_OBJ_ARRAY)) |cv| {
            if (cv.len == 0) continue;
            if (common_layout) |cl| {
                if (cl != cv.hdr.tag) common_layout = abi.TKY_ARRAY_LAYOUT_VAL;
            } else {
                common_layout = cv.hdr.tag;
            }
        }
    }
    const out_layout = common_layout orelse abi.TKY_ARRAY_LAYOUT_VAL;
    const res = arrAllocLayout(abi.TKY_OBJ_ARRAY, out_layout, count);
    var offset: usize = 0;
    for (0..num_chunks) |c| {
        const cv_val = out_chunks[c];
        if (vecAs(cv_val, abi.TKY_OBJ_ARRAY)) |cv| {
            if (cv.len > 0) {
                if (cv.hdr.tag == res.hdr.tag) {
                    if (res.hdr.tag == abi.TKY_ARRAY_LAYOUT_VAL) {
                        if (rc.isUnique(cv_val)) {
                            const dst = res.data.?;
                            const src = cv.data.?;
                            @memcpy(dst[offset .. offset + cv.len], src[0..cv.len]);
                            offset += cv.len;
                            cv.len = 0;
                            rc.incCowReuse();
                        } else {
                            const dst = res.data.?;
                            const src = cv.data.?;
                            for (0..cv.len) |j| {
                                dst[offset] = rc.retain(src[j]);
                                offset += 1;
                            }
                        }
                    } else {
                        const elem_size = vecElemSize(res.hdr.tag);
                        const dst: [*]u8 = @ptrCast(res.data.?);
                        const src: [*]const u8 = @ptrCast(cv.data.?);
                        @memcpy(dst[offset * elem_size .. (offset + cv.len) * elem_size], src[0 .. cv.len * elem_size]);
                        offset += cv.len;
                    }
                } else {
                    const dst = res.data.?;
                    for (0..cv.len) |j| {
                        dst[offset] = vecReadVal(cv, j);
                        offset += 1;
                    }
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

pub export fn tky_mut_array_len(arr: abi.TkyVal) callconv(.c) i64 {
    const v = vecAs(arr, abi.TKY_OBJ_MUT_ARRAY) orelse return 0;
    return @intCast(v.len);
}

pub export fn tky_mut_array_get(arr: abi.TkyVal, idx: i64) callconv(.c) abi.TkyVal {
    return vecGet(abi.TKY_OBJ_MUT_ARRAY, arr, idx);
}

pub export fn tky_mut_array_get_opt(arr: abi.TkyVal, idx: i64) callconv(.c) abi.TkyVal {
    return vecGetOpt(abi.TKY_OBJ_MUT_ARRAY, arr, idx);
}

pub export fn tky_mut_array_get_or(arr: abi.TkyVal, idx: i64, def_val: abi.TkyVal) callconv(.c) abi.TkyVal {
    return vecGetOr(abi.TKY_OBJ_MUT_ARRAY, arr, idx, def_val);
}

pub export fn tky_mut_array_unsafe_get(arr: abi.TkyVal, idx: i64) callconv(.c) abi.TkyVal {
    return vecUnsafeGet(abi.TKY_OBJ_MUT_ARRAY, "MutableArray", arr, idx);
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

pub export fn tky_mut_array_unsafe_set(arr: abi.TkyVal, idx: i64, val: abi.TkyVal) callconv(.c) void {
    const v = vecAs(arr, abi.TKY_OBJ_MUT_ARRAY) orelse rc.tky_bounds_trap("MutableArray", idx, 0);
    if (idx < 0 or @as(u64, @bitCast(idx)) >= v.len) {
        rc.tky_bounds_trap("MutableArray", idx, @intCast(v.len));
    }
    mutArraySetUnchecked(v, @intCast(idx), val);
}

pub export fn tky_mut_array_push_slow(v: *abi.TkyVec, val: abi.TkyVal) callconv(.c) void {
    if (!valMatchesLayout(v.hdr.tag, val)) {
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
    if (v.len < v.cap and valMatchesLayout(v.hdr.tag, val) and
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

pub export fn tky_mut_array_to_list(arr: abi.TkyVal) callconv(.c) abi.TkyVal {
    return vecToList(abi.TKY_OBJ_MUT_ARRAY, arr);
}

pub export fn tky_mut_array_from_list(list: abi.TkyVal) callconv(.c) abi.TkyVal {
    return vecFromList(abi.TKY_OBJ_MUT_ARRAY, list);
}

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

fn arrayFromListTyped(comptime layout: u32, list: abi.TkyVal) abi.TkyVal {
    const expected_tag = if (layout == abi.TKY_ARRAY_LAYOUT_I64) abi.TKY_TAG_INT else abi.TKY_TAG_F64;
    const n: usize = rc.tky_box_len(list);
    if (n == 0) {
        return abi.tkyObj(&arrAllocLayout(abi.TKY_OBJ_ARRAY, layout, 0).hdr);
    }
    const b: *const abi.TkyBox = @ptrCast(@alignCast(list.payload.obj.?));
    const fields = b.fieldsConstPtr();
    for (0..n) |i| {
        if (fields[i].tag != expected_tag) {
            return vecFromList(abi.TKY_OBJ_ARRAY, list);
        }
    }
    const v = arrAllocLayout(abi.TKY_OBJ_ARRAY, layout, n);
    v.len = n;
    if (layout == abi.TKY_ARRAY_LAYOUT_I64) {
        const dst = vecI64Data(v);
        for (0..n) |i| dst[i] = fields[i].payload.i64_val;
    } else {
        const dst = vecF64Data(v);
        for (0..n) |i| dst[i] = fields[i].payload.f64_val;
    }
    return abi.tkyObj(&v.hdr);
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

pub export fn tky_array_from_list_i64(list: abi.TkyVal) callconv(.c) abi.TkyVal {
    return arrayFromListTyped(abi.TKY_ARRAY_LAYOUT_I64, list);
}

pub export fn tky_array_from_list_f64(list: abi.TkyVal) callconv(.c) abi.TkyVal {
    return arrayFromListTyped(abi.TKY_ARRAY_LAYOUT_F64, list);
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

inline fn isFlatLayoutId(layout: u32) bool {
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

fn vecFromListLayout(comptime kind: u32, list: abi.TkyVal, layout: u32) abi.TkyVal {
    if (!isFlatLayoutId(layout)) return vecFromList(kind, list);
    const n: usize = rc.tky_box_len(list);
    if (n == 0) return abi.tkyObj(&arrAllocLayout(kind, layout, 0).hdr);
    const b: *const abi.TkyBox = @ptrCast(@alignCast(list.payload.obj.?));
    const fields = b.fieldsConstPtr();
    for (0..n) |i| {
        if (!valMatchesLayout(layout, fields[i])) return vecFromList(kind, list);
    }
    const v = arrAllocLayout(kind, layout, n);
    v.len = n;
    for (0..n) |i| vecWriteFlatSlotAssumeMatch(v, i, fields[i]);
    return abi.tkyObj(&v.hdr);
}

pub export fn tky_array_empty_layout(layout: u32) callconv(.c) abi.TkyVal {
    const eff = if (isFlatLayoutId(layout)) layout else abi.TKY_ARRAY_LAYOUT_VAL;
    return abi.tkyObj(&arrAllocLayout(abi.TKY_OBJ_ARRAY, eff, 0).hdr);
}

pub export fn tky_array_from_list_layout(list: abi.TkyVal, layout: u32) callconv(.c) abi.TkyVal {
    return vecFromListLayout(abi.TKY_OBJ_ARRAY, list, layout);
}

pub export fn tky_mut_array_new_layout(layout: u32) callconv(.c) abi.TkyVal {
    const eff = if (isFlatLayoutId(layout)) layout else abi.TKY_ARRAY_LAYOUT_VAL;
    return abi.tkyObj(&arrAllocLayout(abi.TKY_OBJ_MUT_ARRAY, eff, 0).hdr);
}

pub export fn tky_mut_array_with_capacity_layout(cap: i64, layout: u32) callconv(.c) abi.TkyVal {
    const eff = if (isFlatLayoutId(layout)) layout else abi.TKY_ARRAY_LAYOUT_VAL;
    return abi.tkyObj(&arrAllocLayout(abi.TKY_OBJ_MUT_ARRAY, eff, capacityHint(cap)).hdr);
}

pub export fn tky_mut_array_from_list_layout(list: abi.TkyVal, layout: u32) callconv(.c) abi.TkyVal {
    return vecFromListLayout(abi.TKY_OBJ_MUT_ARRAY, list, layout);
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

pub export fn tky_mut_array_set_i64_layout_slow(v: *abi.TkyVec, idx: i64, val: i64, layout: u32) callconv(.c) void {
    if (idx < 0 or @as(u64, @bitCast(idx)) >= v.len) return;
    mutArraySetUnchecked(v, @intCast(idx), boxedValFromI64Layout(layout, val));
}

pub export fn tky_mut_array_set_f32_slow(v: *abi.TkyVec, idx: i64, val: f32) callconv(.c) void {
    if (idx < 0 or @as(u64, @bitCast(idx)) >= v.len) return;
    mutArraySetUnchecked(v, @intCast(idx), abi.tkyF32(val));
}

fn repackValVecInto(v: *const abi.TkyVec, layout: u32, cap: usize) ?*anyopaque {
    if (cap == 0) return null;
    const elem_sz = vecElemSize(layout);
    if (cap > max_usize / elem_sz) rc.tky_oom_abort("vec_ensure_layout");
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

pub export fn tky_mut_array_ensure_layout_inplace(arr: abi.TkyVal, layout: u32) callconv(.c) void {
    tky_mut_array_ensure_layout_obj_inplace(abi.tkyValAsObj(arr, abi.TKY_OBJ_MUT_ARRAY), layout);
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

pub export fn tky_imap_keys(map: abi.TkyVal) callconv(.c) abi.TkyVal {
    const m = mapAs(map, abi.TKY_OBJ_IMAP) orelse return rc.tky_list_new(0, null);
    return htKeysList(m);
}

pub export fn tky_imap_values(map: abi.TkyVal) callconv(.c) abi.TkyVal {
    const m = mapAs(map, abi.TKY_OBJ_IMAP) orelse return rc.tky_list_new(0, null);
    return htValuesList(m);
}

pub export fn tky_imap_entries(map: abi.TkyVal) callconv(.c) abi.TkyVal {
    const m = mapAs(map, abi.TKY_OBJ_IMAP) orelse return rc.tky_list_new(0, null);
    return htEntriesList(m);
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
    for (0..v.len) |i| {
        const pair = vecBorrowVal(v, i);
        const k = rc.tky_box_get(pair, 0);
        const val = rc.tky_box_get(pair, 1);
        htSetInplace(m, k, val);
        rc.release(k);
        rc.release(val);
    }
    return abi.tkyObj(&m.hdr);
}

pub export fn tky_imap_to_list(map: abi.TkyVal) callconv(.c) abi.TkyVal {
    return tky_imap_entries(map);
}

pub export fn tky_imap_from_list(list: abi.TkyVal) callconv(.c) abi.TkyVal {
    const m = htAlloc(abi.TKY_OBJ_IMAP);
    const n = rc.tky_box_len(list);
    for (0..n) |i| {
        const pair = rc.tky_box_get(list, @intCast(i));
        const k = rc.tky_box_get(pair, 0);
        const v = rc.tky_box_get(pair, 1);
        htSetInplace(m, k, v);
        rc.release(k);
        rc.release(v);
        rc.release(pair);
    }
    return abi.tkyObj(&m.hdr);
}

// ============================================================================
// Immutable Set (10 C ABI exports)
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

pub export fn tky_set_from_list(list: abi.TkyVal) callconv(.c) abi.TkyVal {
    const s = htAlloc(abi.TKY_OBJ_SET);
    const n = rc.tky_box_len(list);
    for (0..n) |i| {
        const elem = rc.tky_box_get(list, @intCast(i));
        htSetInplace(s, elem, abi.tkyUnit());
        rc.release(elem);
    }
    return abi.tkyObj(&s.hdr);
}

pub export fn tky_set_to_list(set: abi.TkyVal) callconv(.c) abi.TkyVal {
    const s = mapAs(set, abi.TKY_OBJ_SET) orelse return rc.tky_list_new(0, null);
    return htKeysList(s);
}

pub export fn tky_set_from_array(arr: abi.TkyVal) callconv(.c) abi.TkyVal {
    const s = htAlloc(abi.TKY_OBJ_SET);
    const v = vecAs(arr, abi.TKY_OBJ_ARRAY) orelse return abi.tkyObj(&s.hdr);
    for (0..v.len) |i| {
        const elem = vecBorrowVal(v, i);
        htSetInplace(s, elem, abi.tkyUnit());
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
    htClear(m);
}

pub export fn tky_mut_map_keys_array(map: abi.TkyVal) callconv(.c) abi.TkyVal {
    const m = mapAs(map, abi.TKY_OBJ_MUT_MAP) orelse return tky_array_empty();
    return htKeysArray(m);
}

pub export fn tky_mut_map_values_array(map: abi.TkyVal) callconv(.c) abi.TkyVal {
    const m = mapAs(map, abi.TKY_OBJ_MUT_MAP) orelse return tky_array_empty();
    return htValuesArray(m);
}

pub export fn tky_mut_map_keys(map: abi.TkyVal) callconv(.c) abi.TkyVal {
    const m = mapAs(map, abi.TKY_OBJ_MUT_MAP) orelse return rc.tky_list_new(0, null);
    return htKeysList(m);
}

pub export fn tky_mut_map_values(map: abi.TkyVal) callconv(.c) abi.TkyVal {
    const m = mapAs(map, abi.TKY_OBJ_MUT_MAP) orelse return rc.tky_list_new(0, null);
    return htValuesList(m);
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
    htClear(s);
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

pub export fn tky_mut_set_to_list(set: abi.TkyVal) callconv(.c) abi.TkyVal {
    const s = mapAs(set, abi.TKY_OBJ_MUT_SET) orelse return rc.tky_list_new(0, null);
    return htKeysList(s);
}
