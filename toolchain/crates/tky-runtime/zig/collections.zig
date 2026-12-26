const std = @import("std");
const abi = @import("abi.zig");
const rc = @import("rc.zig");
const fiber = @import("fiber.zig");

extern fn tky_val_eq(a: abi.TkyVal, b: abi.TkyVal) callconv(.c) bool;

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

const ParChunkTask = extern struct {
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

inline fn vecAs(val: abi.TkyVal, comptime kind: u32) ?*abi.TkyVec {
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

pub fn arrAlloc(kind: u32, cap: usize) *abi.TkyVec {
    if (cap > max_usize / @sizeOf(abi.TkyVal)) {
        rc.stderrWrite("tky_rt: array capacity overflow\n");
        std.c.abort();
    }
    const hdr = rc.allocObj(@sizeOf(abi.TkyVec), kind, 0, vecDrop);
    const v: *abi.TkyVec = @ptrCast(@alignCast(hdr));
    v.len = 0;
    v.cap = cap;
    if (cap > 0) {
        const mem = std.c.calloc(cap, @sizeOf(abi.TkyVal)) orelse {
            rc.stderrPrint("tky_rt: out of memory allocating array ({d} elements)\n", .{cap});
            std.c.abort();
        };
        v.data = @ptrCast(@alignCast(mem));
    } else {
        v.data = null;
    }
    return v;
}

fn vecGrowTo(v: *abi.TkyVec, needed: usize) bool {
    const max_elems = max_usize / @sizeOf(abi.TkyVal);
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
    const raw = std.c.realloc(old, ncap * @sizeOf(abi.TkyVal)) orelse return false;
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
    if (v.len == v.cap) {
        if (!vecGrowTo(v, v.len + 1)) return false;
    }
    promoteIfShared(&v.hdr, val);
    v.data.?[v.len] = rc.retain(val);
    v.len += 1;
    return true;
}

pub fn vecDrop(obj: ?*abi.TkyObjHeader) callconv(.c) void {
    const hdr = obj orelse return;
    const v: *abi.TkyVec = @ptrCast(@alignCast(hdr));
    if (v.data) |data| {
        for (0..v.len) |i| rc.release(data[i]);
        std.c.free(@ptrCast(data));
    }
    v.data = null;
    v.len = 0;
    v.cap = 0;
}

fn arrClone(src: *const abi.TkyVec, kind: u32, min_cap: usize) *abi.TkyVec {
    const ncap = @max(src.cap, min_cap);
    const dst = arrAlloc(kind, ncap);
    dst.len = src.len;
    if (src.len > 0) {
        const sd = src.data.?;
        const dd = dst.data.?;
        for (0..src.len) |i| dd[i] = rc.retain(sd[i]);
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
    return rc.tky_list_new(@intCast(v.len), v.data);
}

fn vecGet(comptime kind: u32, arr: abi.TkyVal, idx: i64) abi.TkyVal {
    const v = vecAs(arr, kind) orelse return abi.tkyUnit();
    if (idx < 0 or @as(u64, @bitCast(idx)) >= v.len) return abi.tkyUnit();
    return rc.retain(v.data.?[@intCast(idx)]);
}

fn vecGetOpt(comptime kind: u32, arr: abi.TkyVal, idx: i64) abi.TkyVal {
    const v = vecAs(arr, kind) orelse return rc.tky_option_none();
    if (idx < 0 or @as(u64, @bitCast(idx)) >= v.len) return rc.tky_option_none();
    return rc.tky_option_some(v.data.?[@intCast(idx)]);
}

fn vecGetOr(comptime kind: u32, arr: abi.TkyVal, idx: i64, def_val: abi.TkyVal) abi.TkyVal {
    const v = vecAs(arr, kind) orelse return rc.retain(def_val);
    if (idx < 0 or @as(u64, @bitCast(idx)) >= v.len) return rc.retain(def_val);
    return rc.retain(v.data.?[@intCast(idx)]);
}

fn vecUnsafeGet(comptime kind: u32, comptime trap_name: [*:0]const u8, arr: abi.TkyVal, idx: i64) abi.TkyVal {
    const v = vecAs(arr, kind) orelse rc.tky_bounds_trap(trap_name, idx, 0);
    if (idx < 0 or @as(u64, @bitCast(idx)) >= v.len) {
        rc.tky_bounds_trap(trap_name, idx, @intCast(v.len));
    }
    return rc.retain(v.data.?[@intCast(idx)]);
}

fn vecSetSlot(v: *abi.TkyVec, idx: usize, val: abi.TkyVal) void {
    const nv = rc.retain(val);
    rc.release(v.data.?[idx]);
    v.data.?[idx] = nv;
}

fn mutArraySetUnchecked(v: *abi.TkyVec, idx: usize, val: abi.TkyVal) void {
    promoteIfShared(&v.hdr, val);
    vecSetSlot(v, idx, val);
}

fn arraySetInPlaceOrClone(arr: abi.TkyVal, v: *abi.TkyVec, idx: usize, val: abi.TkyVal) abi.TkyVal {
    if (rc.isUnique(arr)) {
        promoteIfShared(&v.hdr, val);
        rc.incCowReuse();
        vecSetSlot(v, idx, val);
        return rc.retain(arr);
    }
    const copy = arrClone(v, abi.TKY_OBJ_ARRAY, v.len);
    vecSetSlot(copy, idx, val);
    return abi.tkyObj(&copy.hdr);
}

fn arraySliceCopy(v: *const abi.TkyVec, start: usize, end: usize) abi.TkyVal {
    const slen = end - start;
    const out = arrAlloc(abi.TKY_OBJ_ARRAY, slen);
    out.len = slen;
    if (slen > 0) {
        const src = v.data.?;
        const dst = out.data.?;
        for (0..slen) |i| dst[i] = rc.retain(src[start + i]);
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
        _ = rc.retainObj(&v.hdr);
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
        std.c.free(@ptrCast(old));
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
                if (tky_val_eq(slots[idx].key, key)) {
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
        if (slots[idx].state == slot_occupied and tky_val_eq(slots[idx].key, key)) {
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
        if (slots[idx].state == slot_occupied and tky_val_eq(slots[idx].key, key)) {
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
        std.c.free(@ptrCast(slots));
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

fn htKeysList(m: *const abi.TkyMap) abi.TkyVal {
    if (m.len == 0) return rc.tky_list_new(0, null);
    const raw = rc.xcalloc(m.len, @sizeOf(abi.TkyVal), "tky_ht_keys_list");
    const keys: [*]abi.TkyVal = @ptrCast(@alignCast(raw));
    defer std.c.free(@ptrCast(keys));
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
    defer std.c.free(@ptrCast(kvs));
    const n = m.len;
    const raw = rc.xcalloc(n, @sizeOf(abi.TkyVal), "tky_ht_values_list");
    const vals: [*]abi.TkyVal = @ptrCast(@alignCast(raw));
    defer std.c.free(@ptrCast(vals));
    for (0..n) |i| vals[i] = kvs[i].val;
    return rc.tky_list_new(@intCast(n), vals);
}

fn htEntriesList(m: *const abi.TkyMap) abi.TkyVal {
    const kvs = htCollectSortedKvs(m) orelse return rc.tky_list_new(0, null);
    defer std.c.free(@ptrCast(kvs));
    const n = m.len;
    const raw = rc.xcalloc(n, @sizeOf(abi.TkyVal), "tky_ht_entries_list");
    const pairs: [*]abi.TkyVal = @ptrCast(@alignCast(raw));
    defer std.c.free(@ptrCast(pairs));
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
        promoteIfShared(&v.hdr, val);
        rc.incCowReuse();
        if (v.len == v.cap) {
            if (v.cap > (max_usize / @sizeOf(abi.TkyVal)) / 2) {
                rc.tky_oom_abort("tky_array_push");
            }
            const ncap: usize = if (v.cap == 0) 8 else v.cap * 2;
            vecEnsureCapOrAbort(v, ncap, "tky_array_push");
        }
        v.data.?[v.len] = rc.retain(val);
        v.len += 1;
        return rc.retain(arr);
    }
    const ncap = @max(v.len + 1, 8);
    const nv = arrClone(v, abi.TKY_OBJ_ARRAY, ncap);
    nv.data.?[nv.len] = rc.retain(val);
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
    if (lo >= hi) return tky_array_empty();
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
            if (abi.objMeta(&dst.hdr).shared != abi.SHARED_LOCAL) {
                if (vb) |src| {
                    for (0..lb) |i| rc.tky_promote_shared_val(src.data.?[i]);
                }
            }
            rc.incCowReuse();
            if (lb > max_usize - la) rc.tky_oom_abort("tky_array_concat");
            vecEnsureCapOrAbort(dst, la + lb, "tky_array_concat");
            if (vb) |src| {
                const sd = src.data.?;
                const dd = dst.data.?;
                for (0..lb) |i| dd[la + i] = rc.retain(sd[i]);
            }
            dst.len = la + lb;
            return rc.retain(a);
        }
    }
    if (lb > max_usize - la) rc.tky_oom_abort("tky_array_concat");
    const out = arrAlloc(abi.TKY_OBJ_ARRAY, la + lb);
    out.len = la + lb;
    if (la > 0) {
        const sa = va.?.data.?;
        const dd = out.data.?;
        for (0..la) |i| dd[i] = rc.retain(sa[i]);
    }
    if (lb > 0) {
        const sb = vb.?.data.?;
        const dd = out.data.?;
        for (0..lb) |i| dd[la + i] = rc.retain(sb[i]);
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
        const elem = rc.retain(v.data.?[i]);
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
        const elem = rc.retain(v.data.?[i]);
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
    const res = arrAlloc(abi.TKY_OBJ_ARRAY, v.len);
    for (0..v.len) |i| {
        const sp = safepoint(ctx);
        if (sp != abi.TKY_DONE_OK) {
            rc.release(abi.tkyObj(&res.hdr));
            return sp;
        }
        const elem = rc.retain(v.data.?[i]);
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
            res.data.?[res.len] = elem;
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
        const single = outer.data.?[0];
        if (vecAs(single, abi.TKY_OBJ_ARRAY) != null) return rc.retain(single);
        return tky_array_empty();
    }
    var total_len: usize = 0;
    for (0..outer.len) |c| {
        if (vecAs(outer.data.?[c], abi.TKY_OBJ_ARRAY)) |cv| {
            if (cv.len > max_usize - total_len) rc.tky_oom_abort("tky_array_concat_chunks");
            total_len += cv.len;
        }
    }
    if (total_len == 0) return tky_array_empty();
    const res = arrAlloc(abi.TKY_OBJ_ARRAY, total_len);
    res.len = total_len;
    var off: usize = 0;
    for (0..outer.len) |c| {
        if (vecAs(outer.data.?[c], abi.TKY_OBJ_ARRAY)) |cv| {
            for (0..cv.len) |j| {
                res.data.?[off] = rc.retain(cv.data.?[j]);
                off += 1;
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
    const count: usize = @intCast(n);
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
        const elem = rc.retain(v.data.?[i]);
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

fn parChunkWorker(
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
                const elem = rc.retain(src.?.data.?[i]);
                const args = [_]abi.TkyVal{elem};
                const call_st = rc.tky_closure_call(ctx, env, task.fn_val, 1, &args, &item_out);
                rc.release(elem);
                break :blk call_st;
            },
            else => blk: {
                const elem = rc.retain(src.?.data.?[i]);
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
    const n: i64 = if (mode == .fill) count_arg else blk: {
        const v = vecAs(src_arr, abi.TKY_OBJ_ARRAY) orelse {
            out_ptr.value = tky_array_empty();
            return abi.TKY_DONE_OK;
        };
        break :blk @intCast(v.len);
    };
    if (n <= 0) {
        out_ptr.value = tky_array_empty();
        return abi.TKY_DONE_OK;
    }
    const count: usize = @intCast(n);
    const nw_raw = fiber.tky_sys_jobs();
    const nw: usize = if (nw_raw > 0) @intCast(nw_raw) else 1;
    var use_seq = (ctx == null or ctx.?.fiber == null or nw <= 1);
    var chunk_sz: usize = count;
    var num_chunks: usize = 1;

    if (!use_seq) {
        if (chunk_size_opt <= 0) {
            if (n < array_par_default_threshold) {
                use_seq = true;
            } else {
                const target_chunks = @min(@max(nw * 2, 2), max_par_fibers);
                chunk_sz = @max(ceilDiv(count, target_chunks), 64);
                num_chunks = ceilDiv(count, chunk_sz);
                if (num_chunks <= 1) use_seq = true;
            }
        } else {
            chunk_sz = @intCast(chunk_size_opt);
            if (count <= chunk_sz) {
                use_seq = true;
            } else {
                const max_fibers = @min(nw, max_par_fibers);
                num_chunks = ceilDiv(count, chunk_sz);
                if (num_chunks > max_fibers) {
                    chunk_sz = ceilDiv(count, max_fibers);
                    num_chunks = ceilDiv(count, chunk_sz);
                }
                if (num_chunks <= 1) use_seq = true;
            }
        }
    }

    if (use_seq) {
        return switch (mode) {
            .fill => tky_array_tabulate(ctx, env, n, fn_val, out),
            .map => tky_array_map(ctx, env, fn_val, src_arr, out),
            .map_with_index => tky_array_map_with_index(ctx, env, fn_val, src_arr, out),
        };
    }

    // Promote shared inputs before exposing them to worker fibers on other OS threads.
    rc.tky_promote_shared_val(fn_val);
    if (mode != .fill) rc.tky_promote_shared_val(src_arr);

    const tasks_raw = rc.xcalloc(num_chunks, @sizeOf(ParChunkTask), "tky_array_parallel_exec");
    const tasks: [*]ParChunkTask = @ptrCast(@alignCast(tasks_raw));
    defer std.c.free(@ptrCast(tasks));

    for (0..num_chunks) |c| {
        const start = c * chunk_sz;
        const end = @min(start + chunk_sz, count);
        tasks[c] = .{
            .mode = @intFromEnum(mode),
            .fn_val = fn_val,
            .src_arr = src_arr,
            .start = start,
            .end = end,
        };
    }

    const chunks_raw = rc.xcalloc(num_chunks, @sizeOf(abi.TkyVal), "tky_array_parallel_exec");
    const out_chunks: [*]abi.TkyVal = @ptrCast(@alignCast(chunks_raw));
    defer std.c.free(@ptrCast(out_chunks));
    for (0..num_chunks) |c| out_chunks[c] = abi.tkyUnit();

    var err_val = abi.tkyUnit();
    const final_status = fiber.runParallelChunks(
        ctx,
        env,
        num_chunks,
        parChunkWorker,
        @ptrCast(tasks),
        @sizeOf(ParChunkTask),
        out_chunks,
        &err_val,
    );
    if (final_status != abi.TKY_DONE_OK) {
        for (0..num_chunks) |c| rc.release(out_chunks[c]);
        out_ptr.value = err_val;
        return final_status;
    }

    const res = arrAlloc(abi.TKY_OBJ_ARRAY, count);
    var offset: usize = 0;
    for (0..num_chunks) |c| {
        const cv_val = out_chunks[c];
        if (vecAs(cv_val, abi.TKY_OBJ_ARRAY)) |cv| {
            if (rc.isUnique(cv_val)) {
                if (cv.len > 0) {
                    const dst = res.data.?;
                    const src = cv.data.?;
                    @memcpy(dst[offset .. offset + cv.len], src[0..cv.len]);
                    offset += cv.len;
                    cv.len = 0;
                    rc.incCowReuse();
                }
            } else {
                const dst = res.data.?;
                const src = cv.data.?;
                for (0..cv.len) |j| {
                    dst[offset] = rc.retain(src[j]);
                    offset += 1;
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
    promoteIfShared(&v.hdr, val);
    if (v.len == v.cap) {
        if (v.cap > (max_usize / @sizeOf(abi.TkyVal)) / 2) {
            rc.tky_oom_abort("tky_mut_array_push_slow");
        }
        const ncap: usize = if (v.cap == 0) 8 else v.cap * 2;
        vecEnsureCapOrAbort(v, ncap, "tky_mut_array_push_slow");
    }
    v.data.?[v.len] = rc.retain(val);
    v.len += 1;
}

pub export fn tky_mut_array_push(arr: abi.TkyVal, val: abi.TkyVal) callconv(.c) void {
    const v = vecAs(arr, abi.TKY_OBJ_MUT_ARRAY) orelse return;
    if (v.len < v.cap and (val.tag != abi.TKY_TAG_OBJ or abi.objMeta(&v.hdr).shared == abi.SHARED_LOCAL)) {
        v.data.?[v.len] = rc.retain(val);
        v.len += 1;
    } else {
        tky_mut_array_push_slow(v, val);
    }
}

pub export fn tky_mut_array_pop(arr: abi.TkyVal) callconv(.c) abi.TkyVal {
    const v = vecAs(arr, abi.TKY_OBJ_MUT_ARRAY) orelse return rc.tky_option_none();
    if (v.len == 0) return rc.tky_option_none();
    v.len -= 1;
    const last = v.data.?[v.len];
    const opt = rc.tky_option_some(last);
    rc.release(last);
    return opt;
}

pub export fn tky_mut_array_clear(arr: abi.TkyVal) callconv(.c) void {
    const v = vecAs(arr, abi.TKY_OBJ_MUT_ARRAY) orelse return;
    if (v.data) |data| {
        for (0..v.len) |i| rc.release(data[i]);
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

pub export fn tky_mut_array_to_list(arr: abi.TkyVal) callconv(.c) abi.TkyVal {
    return vecToList(abi.TKY_OBJ_MUT_ARRAY, arr);
}

pub export fn tky_mut_array_from_list(list: abi.TkyVal) callconv(.c) abi.TkyVal {
    return vecFromList(abi.TKY_OBJ_MUT_ARRAY, list);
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

pub export fn tky_set_to_array(set: abi.TkyVal) callconv(.c) abi.TkyVal {
    const list = tky_set_to_list(set);
    const arr = tky_array_from_list(list);
    rc.release(list);
    return arr;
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

pub export fn tky_mut_set_to_list(set: abi.TkyVal) callconv(.c) abi.TkyVal {
    const s = mapAs(set, abi.TKY_OBJ_MUT_SET) orelse return rc.tky_list_new(0, null);
    return htKeysList(s);
}
