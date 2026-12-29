const std = @import("std");
const builtin = @import("builtin");
const abi = @import("abi.zig");
const rc_module = @import("rc.zig");
const is_wasm = rc_module.is_wasm;
const sys = if (is_wasm) @import("libc_wasm32.zig") else std.c;
const fiber = if (is_wasm) @import("fiber_wasm32.zig") else @import("fiber.zig");
const wasi = if (is_wasm) @import("wasi.zig") else struct {};
const collections = @import("collections.zig");
const WorkStack = rc_module.WorkStack;
const allocObjUninit = rc_module.allocObjUninit;
const retain = rc_module.retain;
const release = rc_module.release;
const tky_oom_abort = rc_module.tky_oom_abort;

// ============================================================================
// 2. Direct String / IO Error Helpers, Box, Immortal ADT Singletons, Equality,
//    Hashing, List, Closure, Layer, Evidence Passing, Atomic Ref
// ============================================================================

pub fn makeStr(bytes: []const u8) abi.TkyVal {
    if (bytes.len > std.math.maxInt(usize) - @sizeOf(abi.TkyString) - 1) {
        tky_oom_abort("makeStr");
    }
    const obj = allocObjUninit(@sizeOf(abi.TkyString) + bytes.len + 1, abi.TKY_OBJ_STRING, 0, null);
    const s: *abi.TkyString = @ptrCast(@alignCast(obj));
    s.len = bytes.len;
    const dst = s.dataPtr();
    if (bytes.len > 0) {
        @memcpy(dst[0..bytes.len], bytes);
    }
    dst[bytes.len] = 0;
    return abi.tkyObj(&s.hdr);
}

pub fn makeIoError(msg: []const u8, out: *abi.TkyOutcome) c_int {
    const s = makeStr(msg);
    out.value = tky_box_new(abi.TKY_OBJ_ERROR, abi.BUILTIN_IO_ERROR_TAG, 1, @ptrCast(&s));
    release(s);
    return abi.TKY_DONE_ERR;
}

pub fn fnv1a(bytes: []const u8) u32 {
    var h: u32 = 2166136261;
    for (bytes) |byte| {
        h ^= byte;
        h *%= 16777619;
    }
    return h;
}

pub export fn tky_box_drop(obj: ?*abi.TkyObjHeader) callconv(.c) void {
    const o = obj orelse return;
    const b: *abi.TkyBox = @ptrCast(@alignCast(o));
    const fields = b.fieldsPtr();
    for (0..b.len) |i| {
        release(fields[i]);
    }
}

const TkyImmortalAdtUnit = extern struct {
    meta: abi.TkyObjMeta,
    hdr: abi.TkyObjHeader,
    len: u32,
    _pad: u32,
};

comptime {
    std.debug.assert(@offsetOf(TkyImmortalAdtUnit, "hdr") == @sizeOf(abi.TkyObjMeta));
    std.debug.assert(@offsetOf(TkyImmortalAdtUnit, "len") - @offsetOf(TkyImmortalAdtUnit, "hdr") == @offsetOf(abi.TkyBox, "len"));
}

var k_adt_unit_singletons: [abi.ADT_UNIT_SINGLETON_COUNT]TkyImmortalAdtUnit = blk: {
    @setEvalBranchQuota(10000);
    var arr: [abi.ADT_UNIT_SINGLETON_COUNT]TkyImmortalAdtUnit = undefined;
    for (&arr, 0..) |*entry, i| {
        entry.* = .{
            .meta = .{
                .shared = abi.SHARED_IMMORTAL,
                .pool_class = 0,
                .base_offset = @intCast(@sizeOf(abi.TkyObjMeta)),
                ._meta_pad = 0,
                ._meta_pad2 = 0,
            },
            .hdr = .{
                .rc = @as(u64, 1) << 60,
                .kind = abi.TKY_OBJ_ADT,
                .tag = @intCast(i),
                .drop_fn = null,
            },
            .len = 0,
            ._pad = 0,
        };
    }
    break :blk arr;
};

pub export fn tky_adt_unit_obj(tag: u32) callconv(.c) *abi.TkyObjHeader {
    if (tag < abi.ADT_UNIT_SINGLETON_COUNT) {
        return &k_adt_unit_singletons[tag].hdr;
    }
    return tky_box_new_obj(abi.TKY_OBJ_ADT, tag, 0, null);
}

pub export fn tky_option_none() callconv(.c) abi.TkyVal {
    return abi.tkyObj(tky_adt_unit_obj(0));
}

pub export fn tky_option_some(val: abi.TkyVal) callconv(.c) abi.TkyVal {
    return tky_box_new(abi.TKY_OBJ_ADT, 1, 1, @ptrCast(&val));
}

const SipHash13 = std.crypto.auth.siphash.SipHash64(1, 3);
var g_hash_key: [16]u8 = @splat(0);
var g_hash_k0: u64 = 0;
var g_hash_k1: u64 = 0;
var g_hash_key_state: u32 = 0; // 0 = uninit, 1 = initing, 2 = ready

fn storeHashKeyWords() void {
    g_hash_k0 = std.mem.readInt(u64, g_hash_key[0..8], .little);
    g_hash_k1 = std.mem.readInt(u64, g_hash_key[8..16], .little);
}

fn initHashKey() void {
    if (if (comptime is_wasm) g_hash_key_state == 2 else @atomicLoad(u32, &g_hash_key_state, .acquire) == 2) return;
    if (comptime is_wasm) {
        if (wasi.random_get(&g_hash_key, g_hash_key.len) != wasi.ERRNO_SUCCESS) {
            var seed: u64 = wasi.nowNs(wasi.CLOCK_MONOTONIC) ^ @as(u64, @intFromPtr(&g_hash_key));
            for (0..2) |i| {
                seed = (seed ^ (seed >> 30)) *% 0xbf58476d1ce4e5b9;
                seed = (seed ^ (seed >> 27)) *% 0x94d049bb133111eb;
                seed = seed ^ (seed >> 31);
                std.mem.writeInt(u64, g_hash_key[i * 8 ..][0..8], seed, .little);
            }
        }
        storeHashKeyWords();
        g_hash_key_state = 2;
        return;
    }
    if (@cmpxchgStrong(u32, &g_hash_key_state, 0, 1, .acq_rel, .acquire) != null) {
        while (@atomicLoad(u32, &g_hash_key_state, .acquire) != 2) {
            _ = std.c.sched_yield();
        }
        return;
    }
    var filled = false;
    if (comptime builtin.target.os.tag.isDarwin()) {
        std.c.arc4random_buf(&g_hash_key, g_hash_key.len);
        filled = true;
    } else if (comptime builtin.target.os.tag == .linux) {
        var done: usize = 0;
        if (comptime @TypeOf(std.c.getrandom) != @TypeOf({})) {
            while (done < g_hash_key.len) {
                const n = std.c.getrandom(g_hash_key[done..].ptr, g_hash_key.len - done, 0);
                if (n > 0) {
                    done += @intCast(n);
                    continue;
                }
                const err = std.c._errno().*;
                if (n < 0 and err == @backingInt(std.c.E.INTR)) continue;
                break;
            }
        }
        if (done < g_hash_key.len) {
            const fd = std.c.open("/dev/urandom", .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
            if (fd >= 0) {
                defer _ = std.c.close(fd);
                while (done < g_hash_key.len) {
                    const n = std.c.read(fd, g_hash_key[done..].ptr, g_hash_key.len - done);
                    if (n > 0) {
                        done += @intCast(n);
                        continue;
                    }
                    if (n < 0 and std.c._errno().* == @backingInt(std.c.E.INTR)) continue;
                    break;
                }
            }
        }
        filled = (done == g_hash_key.len);
    }
    if (!filled) {
        var ts: std.c.timespec = .{ .sec = 0, .nsec = 0 };
        _ = std.c.clock_gettime(.REALTIME, &ts);
        var seed: u64 = @as(u64, @bitCast(@as(i64, ts.sec))) ^ (@as(u64, @bitCast(@as(i64, ts.nsec))) << 21) ^ @intFromPtr(&g_hash_key);
        for (0..2) |i| {
            seed = (seed ^ (seed >> 30)) *% 0xbf58476d1ce4e5b9;
            seed = (seed ^ (seed >> 27)) *% 0x94d049bb133111eb;
            seed = seed ^ (seed >> 31);
            std.mem.writeInt(u64, g_hash_key[i * 8 ..][0..8], seed, .little);
        }
    }
    storeHashKeyWords();
    @atomicStore(u32, &g_hash_key_state, 2, .release);
}

inline fn ensureHashKeyReady() void {
    const ready = if (comptime is_wasm) g_hash_key_state == 2 else @atomicLoad(u32, &g_hash_key_state, .acquire) == 2;
    if (!ready) initHashKey();
}

const SipState = struct {
    v0: u64,
    v1: u64,
    v2: u64,
    v3: u64,

    inline fn init(k0: u64, k1: u64) SipState {
        return .{
            .v0 = k0 ^ 0x736f6d6570736575,
            .v1 = k1 ^ 0x646f72616e646f6d,
            .v2 = k0 ^ 0x6c7967656e657261,
            .v3 = k1 ^ 0x7465646279746573,
        };
    }

    inline fn round(self: *SipState) void {
        self.v0 +%= self.v1;
        self.v1 = std.math.rotl(u64, self.v1, 13);
        self.v1 ^= self.v0;
        self.v0 = std.math.rotl(u64, self.v0, 32);
        self.v2 +%= self.v3;
        self.v3 = std.math.rotl(u64, self.v3, 16);
        self.v3 ^= self.v2;
        self.v0 +%= self.v3;
        self.v3 = std.math.rotl(u64, self.v3, 21);
        self.v3 ^= self.v0;
        self.v2 +%= self.v1;
        self.v1 = std.math.rotl(u64, self.v1, 17);
        self.v1 ^= self.v2;
        self.v2 = std.math.rotl(u64, self.v2, 32);
    }

    inline fn compress(self: *SipState, m: u64) void {
        self.v3 ^= m;
        self.round();
        self.v0 ^= m;
    }

    inline fn finishU32(self: *SipState) u32 {
        self.v2 ^= 0xff;
        self.round();
        self.round();
        self.round();
        const out = self.v0 ^ self.v1 ^ self.v2 ^ self.v3;
        return @truncate(out ^ (out >> 32));
    }
};

pub fn sipHash13U64(k0: u64, k1: u64, domain: u64, x: u64) u32 {
    var st = SipState.init(k0, k1);
    st.compress(domain);
    st.compress(x);
    st.compress(@as(u64, 16) << 56);
    return st.finishU32();
}

pub fn sipHash13Bytes(k0: u64, k1: u64, domain: u64, bytes: []const u8) u32 {
    var st = SipState.init(k0, k1);
    st.compress(domain);
    var off: usize = 0;
    while (off + 8 <= bytes.len) : (off += 8) {
        st.compress(std.mem.readInt(u64, bytes[off..][0..8], .little));
    }
    var tail: u64 = @as(u64, @as(u8, @truncate(bytes.len +% 8))) << 56;
    const rem = bytes.len - off;
    if (rem >= 7) tail |= @as(u64, bytes[off + 6]) << 48;
    if (rem >= 6) tail |= @as(u64, bytes[off + 5]) << 40;
    if (rem >= 5) tail |= @as(u64, bytes[off + 4]) << 32;
    if (rem >= 4) tail |= @as(u64, bytes[off + 3]) << 24;
    if (rem >= 3) tail |= @as(u64, bytes[off + 2]) << 16;
    if (rem >= 2) tail |= @as(u64, bytes[off + 1]) << 8;
    if (rem >= 1) tail |= @as(u64, bytes[off]);
    st.compress(tail);
    return st.finishU32();
}

inline fn sipFeedU8(h: *SipHash13, x: u8) void {
    h.update(&[_]u8{x});
}

inline fn sipFeedU32(h: *SipHash13, x: u32) void {
    var b: [4]u8 = undefined;
    std.mem.writeInt(u32, &b, x, .little);
    h.update(&b);
}

inline fn sipFeedU64(h: *SipHash13, x: u64) void {
    var b: [8]u8 = undefined;
    std.mem.writeInt(u64, &b, x, .little);
    h.update(&b);
}

inline fn isBoxKind(kind: u32) bool {
    return kind == abi.TKY_OBJ_RECORD or
        kind == abi.TKY_OBJ_ADT or
        kind == abi.TKY_OBJ_TUPLE or
        kind == abi.TKY_OBJ_ERROR;
}

pub export fn tky_box_new_obj(
    kind: u32,
    tag: u32,
    nfields: u32,
    fields: ?[*]const abi.TkyVal,
) callconv(.c) *abi.TkyObjHeader {
    const fbytes = std.math.mul(usize, @as(usize, nfields), @sizeOf(abi.TkyVal)) catch tky_oom_abort("tky_box_new_obj");
    const total = std.math.add(usize, @sizeOf(abi.TkyBox), fbytes) catch tky_oom_abort("tky_box_new_obj");
    if (nfields > 0 and fields == null) tky_oom_abort("tky_box_new_obj");
    const obj = allocObjUninit(total, kind, tag, tky_box_drop);
    const b: *abi.TkyBox = @ptrCast(@alignCast(obj));
    b.len = nfields;
    if (nfields > 0) {
        const src = fields.?;
        const dst = b.fieldsPtr();
        for (0..nfields) |i| {
            dst[i] = retain(src[i]);
        }
    }
    return &b.hdr;
}

pub export fn tky_box_new_move_obj(
    kind: u32,
    tag: u32,
    nfields: u32,
    fields: ?[*]const abi.TkyVal,
) callconv(.c) *abi.TkyObjHeader {
    const obj = allocObjUninit(@sizeOf(abi.TkyBox) + @sizeOf(abi.TkyVal) * nfields, kind, tag, tky_box_drop);
    const b: *abi.TkyBox = @ptrCast(@alignCast(obj));
    b.len = nfields;
    if (nfields > 0) {
        const src = fields.?;
        const dst = b.fieldsPtr();
        @memcpy(dst[0..nfields], src[0..nfields]);
    }
    return &b.hdr;
}

pub export fn tky_box_new(
    kind: u32,
    tag: u32,
    nfields: u32,
    fields: ?[*]const abi.TkyVal,
) callconv(.c) abi.TkyVal {
    return abi.tkyObj(tky_box_new_obj(kind, tag, nfields, fields));
}

pub export fn tky_box_tag(v: abi.TkyVal) callconv(.c) u32 {
    if (v.tag == abi.TKY_TAG_OBJ) {
        if (v.payload.obj) |o| return o.tag;
    }
    return 0;
}

pub export fn tky_box_len(v: abi.TkyVal) callconv(.c) u32 {
    if (v.tag == abi.TKY_TAG_OBJ) {
        if (v.payload.obj) |o| {
            if (!isBoxKind(o.kind)) return 0;
            const b: *const abi.TkyBox = @ptrCast(@alignCast(o));
            return b.len;
        }
    }
    return 0;
}

pub export fn tky_box_get(v: abi.TkyVal, idx: u32) callconv(.c) abi.TkyVal {
    if (v.tag == abi.TKY_TAG_OBJ) {
        if (v.payload.obj) |o| {
            if (!isBoxKind(o.kind)) return abi.tkyUnit();
            const b: *const abi.TkyBox = @ptrCast(@alignCast(o));
            if (idx < b.len) {
                return retain(b.fieldsConstPtr()[idx]);
            }
        }
    }
    return abi.tkyUnit();
}

pub const MapFindHookFn = *const fn (*const abi.TkyMap, abi.TkyVal) ?*const abi.TkyVal;
pub const SetHasHookFn = *const fn (*const abi.TkyMap, abi.TkyVal) bool;
var g_map_find_hook: usize = 0;
var g_set_has_hook: usize = 0;

pub fn registerMapHooks(find_fn: MapFindHookFn, set_has_fn: SetHasHookFn) void {
    if (comptime is_wasm) {
        if (g_set_has_hook != 0) return;
        g_map_find_hook = @intFromPtr(find_fn);
        g_set_has_hook = @intFromPtr(set_has_fn);
    } else {
        if (@atomicLoad(usize, &g_set_has_hook, .acquire) != 0) return;
        @atomicStore(usize, &g_map_find_hook, @intFromPtr(find_fn), .release);
        @atomicStore(usize, &g_set_has_hook, @intFromPtr(set_has_fn), .release);
    }
}

inline fn loadMapFindHook() ?MapFindHookFn {
    const p = if (comptime is_wasm) g_map_find_hook else @atomicLoad(usize, &g_map_find_hook, .acquire);
    return if (p == 0) null else @ptrFromInt(p);
}

inline fn loadSetHasHook() ?SetHasHookFn {
    const p = if (comptime is_wasm) g_set_has_hook else @atomicLoad(usize, &g_set_has_hook, .acquire);
    return if (p == 0) null else @ptrFromInt(p);
}

const EqPair = struct {
    a: abi.TkyVal,
    b: abi.TkyVal,
    release_a: bool = false,
    release_b: bool = false,
};

noinline fn valEqArrayStep(oa: *const abi.TkyObjHeader, ob: *const abi.TkyObjHeader, work: *WorkStack(EqPair, 64)) bool {
    const va: *const abi.TkyVec = @ptrCast(@alignCast(oa));
    const vb: *const abi.TkyVec = @ptrCast(@alignCast(ob));
    if (va.len != vb.len) return false;
    if (va.len == 0) return true;
    if (oa.tag == ob.tag) {
        if (oa.tag == abi.TKY_ARRAY_LAYOUT_F64) {
            const da: [*]const f64 = @ptrCast(@alignCast(va.data orelse return false));
            const db: [*]const f64 = @ptrCast(@alignCast(vb.data orelse return false));
            for (0..va.len) |i| {
                if (!(da[i] == db[i])) return false;
            }
            return true;
        }
        if (oa.tag == abi.TKY_ARRAY_LAYOUT_F32) {
            const da: [*]const f32 = @ptrCast(@alignCast(va.data orelse return false));
            const db: [*]const f32 = @ptrCast(@alignCast(vb.data orelse return false));
            for (0..va.len) |i| {
                if (!(da[i] == db[i])) return false;
            }
            return true;
        }
        if (oa.tag == abi.TKY_ARRAY_LAYOUT_AOS) {
            const desc_a = abi.vecAosDesc(oa);
            const desc_b = abi.vecAosDesc(ob);
            const da_raw: [*]const u8 = @ptrCast(va.data orelse return false);
            const db_raw: [*]const u8 = @ptrCast(vb.data orelse return false);
            if (abi.aosDescMatches(desc_a, desc_b)) {
                const desc = desc_a.?;
                const elem_sz: usize = desc.elem_size;
                if (desc.eq_elem) |eq_fn| {
                    for (0..va.len) |i| {
                        if (eq_fn(da_raw + i * elem_sz, db_raw + i * elem_sz) == 0) return false;
                    }
                    return true;
                }
            }
            var i: usize = va.len;
            while (i > 0) {
                i -= 1;
                const ea = collections.vecReadVal(va, i);
                const eb = collections.vecReadVal(vb, i);
                work.push(.{ .a = ea, .b = eb, .release_a = true, .release_b = true });
            }
            return true;
        }
        if (oa.tag != abi.TKY_ARRAY_LAYOUT_VAL) {
            if (oa == ob) return true;
            const elem_sz = collections.vecElemSize(oa.tag);
            const da: [*]const u8 = @ptrCast(va.data orelse return false);
            const db: [*]const u8 = @ptrCast(vb.data orelse return false);
            return std.mem.eql(u8, da[0 .. va.len * elem_sz], db[0 .. vb.len * elem_sz]);
        }
        const da = va.data orelse return false;
        const db = vb.data orelse return false;
        var i: usize = va.len;
        while (i > 0) {
            i -= 1;
            work.push(.{ .a = da[i], .b = db[i] });
        }
        return true;
    }
    if (va.data == null or vb.data == null) return false;
    const a_aos = oa.tag == abi.TKY_ARRAY_LAYOUT_AOS;
    const b_aos = ob.tag == abi.TKY_ARRAY_LAYOUT_AOS;
    var i: usize = va.len;
    while (i > 0) {
        i -= 1;
        const ea = if (a_aos) collections.vecReadVal(va, i) else collections.vecBorrowVal(va, i);
        const eb = if (b_aos) collections.vecReadVal(vb, i) else collections.vecBorrowVal(vb, i);
        work.push(.{ .a = ea, .b = eb, .release_a = a_aos, .release_b = b_aos });
    }
    return true;
}

noinline fn valEqSimd(oa: *const abi.TkyObjHeader, ob: *const abi.TkyObjHeader) bool {
    const pa: [*]const u8 = @as([*]const u8, @ptrCast(oa)) + 24;
    const pb: [*]const u8 = @as([*]const u8, @ptrCast(ob)) + 24;
    const ea = pa[0];
    const eb = pb[0];
    var la: u16 = 0;
    var lb: u16 = 0;
    var ba_len: u16 = 0;
    var bb_len: u16 = 0;
    @memcpy(std.mem.asBytes(&la), pa[2..4]);
    @memcpy(std.mem.asBytes(&lb), pb[2..4]);
    @memcpy(std.mem.asBytes(&ba_len), pa[4..6]);
    @memcpy(std.mem.asBytes(&bb_len), pb[4..6]);
    if (ea != eb or la != lb or ba_len != bb_len) return false;
    const da: [*]const u8 = @as([*]const u8, @ptrCast(oa)) + 32;
    const db: [*]const u8 = @as([*]const u8, @ptrCast(ob)) + 32;
    if (ea == @backingInt(abi.TkySimdElem.f32)) {
        for (0..la) |i| {
            var fa: f32 = 0.0;
            var fb: f32 = 0.0;
            @memcpy(std.mem.asBytes(&fa), da[i * 4 ..][0..4]);
            @memcpy(std.mem.asBytes(&fb), db[i * 4 ..][0..4]);
            if (!(fa == fb)) return false;
        }
        return true;
    }
    if (ea == @backingInt(abi.TkySimdElem.f64)) {
        for (0..la) |i| {
            var fa: f64 = 0.0;
            var fb: f64 = 0.0;
            @memcpy(std.mem.asBytes(&fa), da[i * 8 ..][0..8]);
            @memcpy(std.mem.asBytes(&fb), db[i * 8 ..][0..8]);
            if (!(fa == fb)) return false;
        }
        return true;
    }
    return std.mem.eql(u8, da[0..ba_len], db[0..ba_len]);
}

noinline fn valEqCompoundSlow(a_in: abi.TkyVal, b_in: abi.TkyVal) bool {
    var work: WorkStack(EqPair, 64) = .{};
    defer {
        while (work.pop()) |rem| {
            if (rem.release_a) release(rem.a);
            if (rem.release_b) release(rem.b);
        }
        work.deinit();
    }
    var eq = true;
    work.push(.{ .a = a_in, .b = b_in });
    while (work.pop()) |pair| {
        const a = pair.a;
        const b = pair.b;
        defer {
            if (pair.release_a) release(a);
            if (pair.release_b) release(b);
        }
        if (a.tag != b.tag) {
            eq = false;
            break;
        }
        switch (a.tag) {
            abi.TKY_TAG_UNIT => {},
            abi.TKY_TAG_INT => if (a.payload.i64_val != b.payload.i64_val) {
                eq = false;
                break;
            },
            abi.TKY_TAG_UINT => if (a.payload.u64_val != b.payload.u64_val) {
                eq = false;
                break;
            },
            abi.TKY_TAG_F64 => if (a.payload.f64_val != b.payload.f64_val) {
                eq = false;
                break;
            },
            abi.TKY_TAG_F32 => if (a.payload.f32_val != b.payload.f32_val) {
                eq = false;
                break;
            },
            abi.TKY_TAG_BOOL => if (a.payload.b_val != b.payload.b_val) {
                eq = false;
                break;
            },
            abi.TKY_TAG_OBJ => {
                const ao = a.payload.obj;
                const bo = b.payload.obj;
                if (ao == bo and (ao == null or (ao.?.kind != abi.TKY_OBJ_SIMD and ao.?.kind != abi.TKY_OBJ_ARRAY))) continue;
                const oa = ao orelse {
                    eq = false;
                    break;
                };
                const ob = bo orelse {
                    eq = false;
                    break;
                };
                if (oa.kind != ob.kind) {
                    eq = false;
                    break;
                }
                if (oa.kind != abi.TKY_OBJ_ARRAY and oa.tag != ob.tag) {
                    eq = false;
                    break;
                }
                switch (oa.kind) {
                    abi.TKY_OBJ_STRING => {
                        const sa: *const abi.TkyString = @ptrCast(@alignCast(oa));
                        const sb: *const abi.TkyString = @ptrCast(@alignCast(ob));
                        if (!std.mem.eql(u8, sa.slice(), sb.slice())) {
                            eq = false;
                            break;
                        }
                    },
                    abi.TKY_OBJ_RECORD,
                    abi.TKY_OBJ_ADT,
                    abi.TKY_OBJ_TUPLE,
                    abi.TKY_OBJ_ERROR,
                    => {
                        const ba: *const abi.TkyBox = @ptrCast(@alignCast(oa));
                        const bb: *const abi.TkyBox = @ptrCast(@alignCast(ob));
                        if (ba.len != bb.len) {
                            eq = false;
                            break;
                        }
                        const fa = ba.fieldsConstPtr();
                        const fb = bb.fieldsConstPtr();
                        var i: usize = ba.len;
                        while (i > 0) {
                            i -= 1;
                            work.push(.{ .a = fa[i], .b = fb[i] });
                        }
                    },
                    abi.TKY_OBJ_ARRAY => {
                        if (!valEqArrayStep(oa, ob, &work)) {
                            eq = false;
                            break;
                        }
                    },
                    abi.TKY_OBJ_SIMD => {
                        if (!valEqSimd(oa, ob)) {
                            eq = false;
                            break;
                        }
                    },
                    abi.TKY_OBJ_IMAP => {
                        const ma: *const abi.TkyMap = @ptrCast(@alignCast(oa));
                        const mb: *const abi.TkyMap = @ptrCast(@alignCast(ob));
                        if (ma.len != mb.len) {
                            eq = false;
                            break;
                        }
                        const slots = ma.slots orelse continue;
                        const find_fn = loadMapFindHook() orelse {
                            eq = false;
                            break;
                        };
                        var ok_map = true;
                        for (0..ma.cap) |i| {
                            if (slots[i].state == 1) {
                                const vb_ptr = find_fn(mb, slots[i].key) orelse {
                                    ok_map = false;
                                    break;
                                };
                                work.push(.{ .a = slots[i].val, .b = vb_ptr.* });
                            }
                        }
                        if (!ok_map) {
                            eq = false;
                            break;
                        }
                    },
                    abi.TKY_OBJ_SET => {
                        const sa: *const abi.TkyMap = @ptrCast(@alignCast(oa));
                        const sb: *const abi.TkyMap = @ptrCast(@alignCast(ob));
                        if (sa.len != sb.len) {
                            eq = false;
                            break;
                        }
                        const slots = sa.slots orelse continue;
                        const set_has_fn = loadSetHasHook() orelse {
                            eq = false;
                            break;
                        };
                        var ok_set = true;
                        for (0..sa.cap) |i| {
                            if (slots[i].state == 1) {
                                if (!set_has_fn(sb, slots[i].key)) {
                                    ok_set = false;
                                    break;
                                }
                            }
                        }
                        if (!ok_set) {
                            eq = false;
                            break;
                        }
                    },
                    else => {
                        eq = false;
                        break;
                    },
                }
            },
            else => {
                eq = false;
                break;
            },
        }
    }
    return eq;
}

pub export fn tky_val_eq(a_in: abi.TkyVal, b_in: abi.TkyVal) callconv(.c) bool {
    if (a_in.tag != b_in.tag) return false;
    switch (a_in.tag) {
        abi.TKY_TAG_UNIT => return true,
        abi.TKY_TAG_INT => return a_in.payload.i64_val == b_in.payload.i64_val,
        abi.TKY_TAG_UINT => return a_in.payload.u64_val == b_in.payload.u64_val,
        abi.TKY_TAG_F64 => return a_in.payload.f64_val == b_in.payload.f64_val,
        abi.TKY_TAG_F32 => return a_in.payload.f32_val == b_in.payload.f32_val,
        abi.TKY_TAG_BOOL => return a_in.payload.b_val == b_in.payload.b_val,
        abi.TKY_TAG_OBJ => {
            const ao = a_in.payload.obj;
            const bo = b_in.payload.obj;
            if (ao == bo) {
                if (ao == null) return true;
                const k = ao.?.kind;
                if (k != abi.TKY_OBJ_SIMD and k != abi.TKY_OBJ_ARRAY) return true;
            }
            const oa = ao orelse return false;
            const ob = bo orelse return false;
            if (oa.kind != ob.kind) return false;
            if (oa.kind != abi.TKY_OBJ_ARRAY and oa.tag != ob.tag) return false;
            if (oa.kind == abi.TKY_OBJ_STRING) {
                const sa: *const abi.TkyString = @ptrCast(@alignCast(oa));
                const sb: *const abi.TkyString = @ptrCast(@alignCast(ob));
                return std.mem.eql(u8, sa.slice(), sb.slice());
            }
            return valEqCompoundSlow(a_in, b_in);
        },
        else => return false,
    }
}

inline fn splitMix64Fold(x0: u64) u32 {
    var x = x0;
    x = (x ^ (x >> 30)) *% 0xbf58476d1ce4e5b9;
    x = (x ^ (x >> 27)) *% 0x94d049bb133111eb;
    x = x ^ (x >> 31);
    return @truncate(x ^ (x >> 32));
}

const HashFrame = union(enum) {
    val: abi.TkyVal,
    release_val: abi.TkyVal,
    mix_begin: u32,
    mix_fold,
};

pub fn valHashU32(root: abi.TkyVal) u32 {
    return switch (root.tag) {
        abi.TKY_TAG_UNIT => 0x9e3779b9,
        abi.TKY_TAG_INT, abi.TKY_TAG_UINT => splitMix64Fold(root.payload.u64_val),
        abi.TKY_TAG_F64 => blk: {
            const d: f64 = if (root.payload.f64_val == 0.0) 0.0 else root.payload.f64_val;
            break :blk splitMix64Fold(abi.f64ToBits(d));
        },
        abi.TKY_TAG_F32 => blk: {
            const f: f32 = if (root.payload.f32_val == 0.0) 0.0 else root.payload.f32_val;
            break :blk splitMix64Fold(@as(u64, abi.f32ToBits(f)));
        },
        abi.TKY_TAG_BOOL => if (root.payload.b_val) 0x12345679 else 0x12345678,
        abi.TKY_TAG_OBJ => blk: {
            const o = root.payload.obj orelse break :blk 0;
            if (o.kind == abi.TKY_OBJ_STRING) {
                const s: *const abi.TkyString = @ptrCast(@alignCast(o));
                break :blk fnv1a(s.slice());
            }
            break :blk valHashCompoundSlow(root);
        },
        else => 0,
    };
}

noinline fn valHashCompoundSlow(root: abi.TkyVal) u32 {
    var stack: WorkStack(HashFrame, 64) = .{};
    defer {
        while (stack.pop()) |fr| {
            switch (fr) {
                .release_val => |rv| release(rv),
                else => {},
            }
        }
        stack.deinit();
    }
    var acc_stack: WorkStack(u32, 64) = .{};
    defer acc_stack.deinit();

    stack.push(.{ .val = root });
    while (stack.pop()) |frame| {
        switch (frame) {
            .mix_begin => |init_h| acc_stack.push(init_h),
            .mix_fold => {
                const elem_h = acc_stack.pop() orelse 0;
                const prev_h = acc_stack.pop() orelse 0;
                acc_stack.push((prev_h *% 16777619) ^ elem_h);
            },
            .release_val => |rv| release(rv),
            .val => |v| {
                const leaf_h: u32 = switch (v.tag) {
                    abi.TKY_TAG_UNIT => 0x9e3779b9,
                    abi.TKY_TAG_INT, abi.TKY_TAG_UINT => splitMix64Fold(v.payload.u64_val),
                    abi.TKY_TAG_F64 => blk: {
                        const d: f64 = if (v.payload.f64_val == 0.0) 0.0 else v.payload.f64_val;
                        break :blk splitMix64Fold(abi.f64ToBits(d));
                    },
                    abi.TKY_TAG_F32 => blk: {
                        const f: f32 = if (v.payload.f32_val == 0.0) 0.0 else v.payload.f32_val;
                        break :blk splitMix64Fold(@as(u64, abi.f32ToBits(f)));
                    },
                    abi.TKY_TAG_BOOL => if (v.payload.b_val) 0x12345679 else 0x12345678,
                    abi.TKY_TAG_OBJ => blk: {
                        const o = v.payload.obj orelse break :blk 0;
                        switch (o.kind) {
                            abi.TKY_OBJ_STRING => {
                                const s: *const abi.TkyString = @ptrCast(@alignCast(o));
                                break :blk fnv1a(s.slice());
                            },
                            abi.TKY_OBJ_RECORD,
                            abi.TKY_OBJ_ADT,
                            abi.TKY_OBJ_TUPLE,
                            abi.TKY_OBJ_ERROR,
                            => {
                                const b: *const abi.TkyBox = @ptrCast(@alignCast(o));
                                var h: u32 = 2166136261 ^ o.kind;
                                h = (h *% 16777619) ^ o.tag;
                                h = (h *% 16777619) ^ b.len;
                                if (b.len == 0) break :blk h;
                                const fields = b.fieldsConstPtr();
                                var i: usize = b.len;
                                while (i > 0) {
                                    i -= 1;
                                    stack.push(.mix_fold);
                                    stack.push(.{ .val = fields[i] });
                                }
                                stack.push(.{ .mix_begin = h });
                                continue;
                            },
                            abi.TKY_OBJ_ARRAY => {
                                const a: *const abi.TkyVec = @ptrCast(@alignCast(o));
                                var h: u32 = 2166136261 ^ abi.TKY_OBJ_ARRAY;
                                h = (h *% 16777619) ^ @as(u32, @truncate(a.len));
                                if (a.data == null or a.len == 0) break :blk h;
                                const is_aos = a.hdr.tag == abi.TKY_ARRAY_LAYOUT_AOS;
                                var i: usize = a.len;
                                while (i > 0) {
                                    i -= 1;
                                    const elem = if (is_aos) collections.vecReadVal(a, i) else collections.vecBorrowVal(a, i);
                                    if (is_aos) stack.push(.{ .release_val = elem });
                                    stack.push(.mix_fold);
                                    stack.push(.{ .val = elem });
                                }
                                stack.push(.{ .mix_begin = h });
                                continue;
                            },
                            abi.TKY_OBJ_SIMD => {
                                const p: [*]const u8 = @as([*]const u8, @ptrCast(o)) + 24;
                                const elem = p[0];
                                var lanes: u16 = 0;
                                var byte_len: u16 = 0;
                                @memcpy(std.mem.asBytes(&lanes), p[2..4]);
                                @memcpy(std.mem.asBytes(&byte_len), p[4..6]);
                                const data: [*]const u8 = @as([*]const u8, @ptrCast(o)) + 32;
                                var h: u32 = 2166136261 ^ abi.TKY_OBJ_SIMD;
                                h = (h *% 16777619) ^ elem;
                                h = (h *% 16777619) ^ lanes;
                                if (elem == @backingInt(abi.TkySimdElem.f32)) {
                                    for (0..lanes) |i| {
                                        var f: f32 = 0.0;
                                        @memcpy(std.mem.asBytes(&f), data[i * 4 ..][0..4]);
                                        if (f == 0.0) f = 0.0;
                                        h = (h *% 16777619) ^ abi.f32ToBits(f);
                                    }
                                    break :blk h;
                                }
                                if (elem == @backingInt(abi.TkySimdElem.f64)) {
                                    for (0..lanes) |i| {
                                        var d: f64 = 0.0;
                                        @memcpy(std.mem.asBytes(&d), data[i * 8 ..][0..8]);
                                        if (d == 0.0) d = 0.0;
                                        const bits = abi.f64ToBits(d);
                                        h = (h *% 16777619) ^ @as(u32, @truncate(bits ^ (bits >> 32)));
                                    }
                                    break :blk h;
                                }
                                for (0..byte_len) |i| {
                                    h = (h *% 16777619) ^ data[i];
                                }
                                break :blk h;
                            },
                            abi.TKY_OBJ_IMAP => {
                                const m: *const abi.TkyMap = @ptrCast(@alignCast(o));
                                var acc_xor: u32 = 0;
                                var acc_add: u32 = 0;
                                if (m.slots) |slots| {
                                    for (0..m.cap) |i| {
                                        if (slots[i].state == 1) {
                                            const pair_h = splitMix64Fold((@as(u64, valHashU32(slots[i].key)) << 32) | valHashU32(slots[i].val));
                                            acc_xor ^= pair_h;
                                            acc_add +%= pair_h;
                                        }
                                    }
                                }
                                var h: u32 = 2166136261 ^ abi.TKY_OBJ_IMAP;
                                h = (h *% 16777619) ^ @as(u32, @truncate(m.len));
                                h = (h *% 16777619) ^ acc_xor;
                                h = (h *% 16777619) ^ acc_add;
                                break :blk h;
                            },
                            abi.TKY_OBJ_SET => {
                                const m: *const abi.TkyMap = @ptrCast(@alignCast(o));
                                var acc_xor: u32 = 0;
                                var acc_add: u32 = 0;
                                if (m.slots) |slots| {
                                    for (0..m.cap) |i| {
                                        if (slots[i].state == 1) {
                                            const kh = splitMix64Fold(@as(u64, valHashU32(slots[i].key)));
                                            acc_xor ^= kh;
                                            acc_add +%= kh;
                                        }
                                    }
                                }
                                var h: u32 = 2166136261 ^ abi.TKY_OBJ_SET;
                                h = (h *% 16777619) ^ @as(u32, @truncate(m.len));
                                h = (h *% 16777619) ^ acc_xor;
                                h = (h *% 16777619) ^ acc_add;
                                break :blk h;
                            },
                            else => {
                                // Never expose raw heap pointer addresses via pure @rt.hash.
                                break :blk splitMix64Fold((@as(u64, o.kind) << 32) | o.tag);
                            },
                        }
                    },
                    else => 0,
                };
                acc_stack.push(leaf_h);
            },
        }
    }
    return acc_stack.pop() orelse 0;
}

const KeyedHashItem = struct {
    val: abi.TkyVal,
    release_val: bool = false,
};

/// Keyed SipHash-1-3 hash for open-addressing hash-table buckets in collections.zig.
pub fn valHashKeyedU32(root: abi.TkyVal) u32 {
    ensureHashKeyReady();
    const k0 = g_hash_k0;
    const k1 = g_hash_k1;
    return switch (root.tag) {
        abi.TKY_TAG_UNIT => sipHash13U64(k0, k1, abi.TKY_TAG_UNIT, 0),
        abi.TKY_TAG_INT, abi.TKY_TAG_UINT => sipHash13U64(k0, k1, root.tag, root.payload.u64_val),
        abi.TKY_TAG_F64 => blk: {
            const d: f64 = if (root.payload.f64_val == 0.0) 0.0 else root.payload.f64_val;
            break :blk sipHash13U64(k0, k1, abi.TKY_TAG_F64, abi.f64ToBits(d));
        },
        abi.TKY_TAG_F32 => blk: {
            const f: f32 = if (root.payload.f32_val == 0.0) 0.0 else root.payload.f32_val;
            break :blk sipHash13U64(k0, k1, abi.TKY_TAG_F32, @as(u64, abi.f32ToBits(f)));
        },
        abi.TKY_TAG_BOOL => sipHash13U64(k0, k1, abi.TKY_TAG_BOOL, @intFromBool(root.payload.b_val)),
        abi.TKY_TAG_OBJ => blk: {
            const o = root.payload.obj orelse break :blk sipHash13U64(k0, k1, abi.TKY_TAG_OBJ, 0);
            if (o.kind == abi.TKY_OBJ_STRING) {
                const s: *const abi.TkyString = @ptrCast(@alignCast(o));
                const domain: u64 = (@as(u64, abi.TKY_OBJ_STRING) << 32) | o.tag;
                break :blk sipHash13Bytes(k0, k1, domain, s.slice());
            }
            break :blk valHashKeyedCompoundSlow(root, &g_hash_key);
        },
        else => sipHash13U64(k0, k1, root.tag, 0),
    };
}

noinline fn valHashKeyedCompoundSlow(root: abi.TkyVal, key: *const [16]u8) u32 {
    var hasher = SipHash13.init(key);
    var work: WorkStack(KeyedHashItem, 64) = .{};
    defer {
        while (work.pop()) |rem| {
            if (rem.release_val) release(rem.val);
        }
        work.deinit();
    }
    work.push(.{ .val = root });
    while (work.pop()) |item| {
        const v = item.val;
        defer if (item.release_val) release(v);
        sipFeedU32(&hasher, v.tag);
        switch (v.tag) {
            abi.TKY_TAG_UNIT => {},
            abi.TKY_TAG_INT, abi.TKY_TAG_UINT => sipFeedU64(&hasher, v.payload.u64_val),
            abi.TKY_TAG_F64 => {
                const d: f64 = if (v.payload.f64_val == 0.0) 0.0 else v.payload.f64_val;
                sipFeedU64(&hasher, abi.f64ToBits(d));
            },
            abi.TKY_TAG_F32 => {
                const f: f32 = if (v.payload.f32_val == 0.0) 0.0 else v.payload.f32_val;
                sipFeedU32(&hasher, abi.f32ToBits(f));
            },
            abi.TKY_TAG_BOOL => sipFeedU8(&hasher, @intFromBool(v.payload.b_val)),
            abi.TKY_TAG_OBJ => {
                const o = v.payload.obj orelse {
                    sipFeedU32(&hasher, 0);
                    continue;
                };
                sipFeedU32(&hasher, o.kind);
                if (o.kind != abi.TKY_OBJ_ARRAY) sipFeedU32(&hasher, o.tag);
                switch (o.kind) {
                    abi.TKY_OBJ_STRING => {
                        const s: *const abi.TkyString = @ptrCast(@alignCast(o));
                        sipFeedU64(&hasher, @as(u64, s.len));
                        hasher.update(s.slice());
                    },
                    abi.TKY_OBJ_RECORD,
                    abi.TKY_OBJ_ADT,
                    abi.TKY_OBJ_TUPLE,
                    abi.TKY_OBJ_ERROR,
                    => {
                        const b: *const abi.TkyBox = @ptrCast(@alignCast(o));
                        sipFeedU32(&hasher, b.len);
                        const fields = b.fieldsConstPtr();
                        var i: usize = b.len;
                        while (i > 0) {
                            i -= 1;
                            work.push(.{ .val = fields[i] });
                        }
                    },
                    abi.TKY_OBJ_ARRAY => {
                        const a: *const abi.TkyVec = @ptrCast(@alignCast(o));
                        sipFeedU64(&hasher, @as(u64, a.len));
                        if (a.data != null and a.len > 0) {
                            const is_aos = a.hdr.tag == abi.TKY_ARRAY_LAYOUT_AOS;
                            var i: usize = a.len;
                            while (i > 0) {
                                i -= 1;
                                const elem = if (is_aos) collections.vecReadVal(a, i) else collections.vecBorrowVal(a, i);
                                work.push(.{ .val = elem, .release_val = is_aos });
                            }
                        }
                    },
                    abi.TKY_OBJ_SIMD => {
                        const p: [*]const u8 = @as([*]const u8, @ptrCast(o)) + 24;
                        const elem = p[0];
                        var lanes: u16 = 0;
                        var byte_len: u16 = 0;
                        @memcpy(std.mem.asBytes(&lanes), p[2..4]);
                        @memcpy(std.mem.asBytes(&byte_len), p[4..6]);
                        const data: [*]const u8 = @as([*]const u8, @ptrCast(o)) + 32;
                        sipFeedU8(&hasher, elem);
                        sipFeedU32(&hasher, lanes);
                        if (elem == @backingInt(abi.TkySimdElem.f32)) {
                            for (0..lanes) |i| {
                                var f: f32 = 0.0;
                                @memcpy(std.mem.asBytes(&f), data[i * 4 ..][0..4]);
                                if (f == 0.0) f = 0.0;
                                sipFeedU32(&hasher, abi.f32ToBits(f));
                            }
                        } else if (elem == @backingInt(abi.TkySimdElem.f64)) {
                            for (0..lanes) |i| {
                                var d: f64 = 0.0;
                                @memcpy(std.mem.asBytes(&d), data[i * 8 ..][0..8]);
                                if (d == 0.0) d = 0.0;
                                sipFeedU64(&hasher, abi.f64ToBits(d));
                            }
                        } else {
                            hasher.update(data[0..byte_len]);
                        }
                    },
                    abi.TKY_OBJ_IMAP => {
                        const m: *const abi.TkyMap = @ptrCast(@alignCast(o));
                        sipFeedU64(&hasher, @as(u64, m.len));
                        var acc_xor: u64 = 0;
                        var acc_add: u64 = 0;
                        if (m.slots) |slots| {
                            for (0..m.cap) |i| {
                                if (slots[i].state == 1) {
                                    var kh = SipHash13.init(key);
                                    sipFeedU32(&kh, valHashKeyedU32(slots[i].key));
                                    sipFeedU32(&kh, valHashKeyedU32(slots[i].val));
                                    const entry_h = kh.finalInt();
                                    acc_xor ^= entry_h;
                                    acc_add +%= entry_h;
                                }
                            }
                        }
                        sipFeedU64(&hasher, acc_xor);
                        sipFeedU64(&hasher, acc_add);
                    },
                    abi.TKY_OBJ_SET => {
                        const m: *const abi.TkyMap = @ptrCast(@alignCast(o));
                        sipFeedU64(&hasher, @as(u64, m.len));
                        var acc_xor: u64 = 0;
                        var acc_add: u64 = 0;
                        if (m.slots) |slots| {
                            for (0..m.cap) |i| {
                                if (slots[i].state == 1) {
                                    var kh = SipHash13.init(key);
                                    sipFeedU32(&kh, valHashKeyedU32(slots[i].key));
                                    const entry_h = kh.finalInt();
                                    acc_xor ^= entry_h;
                                    acc_add +%= entry_h;
                                }
                            }
                        }
                        sipFeedU64(&hasher, acc_xor);
                        sipFeedU64(&hasher, acc_add);
                    },
                    else => {
                        // Opaque object kinds hash by (kind, tag) only, never heap address.
                    },
                }
            },
            else => {},
        }
    }
    const out = hasher.finalInt();
    return @truncate(out ^ (out >> 32));
}

pub export fn tky_val_hash_i64(v: abi.TkyVal) callconv(.c) i64 {
    return @bitCast(@as(u64, valHashU32(v)));
}

pub export fn tky_val_cmp(a: abi.TkyVal, b: abi.TkyVal) callconv(.c) i64 {
    return @as(i64, valCmpImpl(a, b));
}

inline fn floatCmpTotal(comptime T: type, a: T, b: T) c_int {
    const a_nan = std.math.isNan(a);
    const b_nan = std.math.isNan(b);
    if (a_nan or b_nan) {
        if (a_nan and b_nan) return 0;
        return if (a_nan) 1 else -1;
    }
    if (a < b) return -1;
    if (a > b) return 1;
    return 0;
}

const CmpItem = union(enum) {
    pair: EqPair,
    len_tie: i8,
};

pub fn valCmpImpl(a_in: abi.TkyVal, b_in: abi.TkyVal) c_int {
    if (a_in.tag != b_in.tag) return if (a_in.tag < b_in.tag) -1 else 1;
    switch (a_in.tag) {
        abi.TKY_TAG_UNIT => return 0,
        abi.TKY_TAG_INT => return if (a_in.payload.i64_val < b_in.payload.i64_val) -1 else if (a_in.payload.i64_val > b_in.payload.i64_val) 1 else 0,
        abi.TKY_TAG_UINT => return if (a_in.payload.u64_val < b_in.payload.u64_val) -1 else if (a_in.payload.u64_val > b_in.payload.u64_val) 1 else 0,
        abi.TKY_TAG_F64 => return floatCmpTotal(f64, a_in.payload.f64_val, b_in.payload.f64_val),
        abi.TKY_TAG_F32 => return floatCmpTotal(f32, a_in.payload.f32_val, b_in.payload.f32_val),
        abi.TKY_TAG_BOOL => return @as(c_int, @intFromBool(a_in.payload.b_val)) - @as(c_int, @intFromBool(b_in.payload.b_val)),
        abi.TKY_TAG_OBJ => {
            if (a_in.payload.obj == b_in.payload.obj) return 0;
            const oa = a_in.payload.obj orelse return -1;
            const ob = b_in.payload.obj orelse return 1;
            if (oa.kind != ob.kind) return if (oa.kind < ob.kind) -1 else 1;
            if (oa.kind != abi.TKY_OBJ_ARRAY and oa.tag != ob.tag) return if (oa.tag < ob.tag) -1 else 1;
            if (oa.kind == abi.TKY_OBJ_STRING) {
                const sa: *const abi.TkyString = @ptrCast(@alignCast(oa));
                const sb: *const abi.TkyString = @ptrCast(@alignCast(ob));
                return switch (std.mem.order(u8, sa.slice(), sb.slice())) {
                    .lt => -1,
                    .eq => 0,
                    .gt => 1,
                };
            }
            return valCmpCompoundSlow(a_in, b_in);
        },
        else => return 0,
    }
}

noinline fn valCmpCompoundSlow(a_in: abi.TkyVal, b_in: abi.TkyVal) c_int {
    var work: WorkStack(CmpItem, 64) = .{};
    defer {
        while (work.pop()) |rem| {
            switch (rem) {
                .pair => |p| {
                    if (p.release_a) release(p.a);
                    if (p.release_b) release(p.b);
                },
                .len_tie => {},
            }
        }
        work.deinit();
    }
    var cmp_res: c_int = 0;
    work.push(.{ .pair = .{ .a = a_in, .b = b_in } });
    while (work.pop()) |item| {
        switch (item) {
            .len_tie => |t| if (t != 0) {
                cmp_res = t;
                break;
            },
            .pair => |p| {
                const a = p.a;
                const b = p.b;
                defer {
                    if (p.release_a) release(a);
                    if (p.release_b) release(b);
                }
                if (a.tag != b.tag) {
                    cmp_res = if (a.tag < b.tag) -1 else 1;
                    break;
                }
                switch (a.tag) {
                    abi.TKY_TAG_UNIT => {},
                    abi.TKY_TAG_INT => if (a.payload.i64_val != b.payload.i64_val) {
                        cmp_res = if (a.payload.i64_val < b.payload.i64_val) -1 else 1;
                        break;
                    },
                    abi.TKY_TAG_UINT => if (a.payload.u64_val != b.payload.u64_val) {
                        cmp_res = if (a.payload.u64_val < b.payload.u64_val) -1 else 1;
                        break;
                    },
                    abi.TKY_TAG_F64 => {
                        const c = floatCmpTotal(f64, a.payload.f64_val, b.payload.f64_val);
                        if (c != 0) {
                            cmp_res = c;
                            break;
                        }
                    },
                    abi.TKY_TAG_F32 => {
                        const c = floatCmpTotal(f32, a.payload.f32_val, b.payload.f32_val);
                        if (c != 0) {
                            cmp_res = c;
                            break;
                        }
                    },
                    abi.TKY_TAG_BOOL => {
                        const c = @as(c_int, @intFromBool(a.payload.b_val)) - @as(c_int, @intFromBool(b.payload.b_val));
                        if (c != 0) {
                            cmp_res = c;
                            break;
                        }
                    },
                    abi.TKY_TAG_OBJ => {
                        if (a.payload.obj == b.payload.obj) continue;
                        const oa = a.payload.obj orelse {
                            cmp_res = -1;
                            break;
                        };
                        const ob = b.payload.obj orelse {
                            cmp_res = 1;
                            break;
                        };
                        if (oa.kind != ob.kind) {
                            cmp_res = if (oa.kind < ob.kind) -1 else 1;
                            break;
                        }
                        if (oa.kind != abi.TKY_OBJ_ARRAY and oa.tag != ob.tag) {
                            cmp_res = if (oa.tag < ob.tag) -1 else 1;
                            break;
                        }
                        switch (oa.kind) {
                            abi.TKY_OBJ_STRING => {
                                const sa: *const abi.TkyString = @ptrCast(@alignCast(oa));
                                const sb: *const abi.TkyString = @ptrCast(@alignCast(ob));
                                switch (std.mem.order(u8, sa.slice(), sb.slice())) {
                                    .lt => {
                                        cmp_res = -1;
                                        break;
                                    },
                                    .eq => {},
                                    .gt => {
                                        cmp_res = 1;
                                        break;
                                    },
                                }
                            },
                            abi.TKY_OBJ_RECORD,
                            abi.TKY_OBJ_ADT,
                            abi.TKY_OBJ_TUPLE,
                            abi.TKY_OBJ_ERROR,
                            => {
                                const ba: *const abi.TkyBox = @ptrCast(@alignCast(oa));
                                const bb: *const abi.TkyBox = @ptrCast(@alignCast(ob));
                                const tie: i8 = if (ba.len < bb.len) -1 else if (ba.len > bb.len) 1 else 0;
                                if (tie != 0) work.push(.{ .len_tie = tie });
                                const mlen = @min(ba.len, bb.len);
                                const fa = ba.fieldsConstPtr();
                                const fb = bb.fieldsConstPtr();
                                var i: usize = mlen;
                                while (i > 0) {
                                    i -= 1;
                                    work.push(.{ .pair = .{ .a = fa[i], .b = fb[i] } });
                                }
                            },
                            abi.TKY_OBJ_ARRAY => {
                                const va: *const abi.TkyVec = @ptrCast(@alignCast(oa));
                                const vb: *const abi.TkyVec = @ptrCast(@alignCast(ob));
                                const tie: i8 = if (va.len < vb.len) -1 else if (va.len > vb.len) 1 else 0;
                                if (tie != 0) work.push(.{ .len_tie = tie });
                                const mlen = @min(va.len, vb.len);
                                const a_aos = va.hdr.tag == abi.TKY_ARRAY_LAYOUT_AOS;
                                const b_aos = vb.hdr.tag == abi.TKY_ARRAY_LAYOUT_AOS;
                                var i: usize = mlen;
                                while (i > 0) {
                                    i -= 1;
                                    const ea = if (a_aos) collections.vecReadVal(va, i) else collections.vecBorrowVal(va, i);
                                    const eb = if (b_aos) collections.vecReadVal(vb, i) else collections.vecBorrowVal(vb, i);
                                    work.push(.{ .pair = .{ .a = ea, .b = eb, .release_a = a_aos, .release_b = b_aos } });
                                }
                            },
                            else => {
                                cmp_res = if (@intFromPtr(oa) < @intFromPtr(ob)) -1 else 1;
                                break;
                            },
                        }
                    },
                    else => {},
                }
            },
        }
    }
    return cmp_res;
}

// ============================================================================
// List
// ============================================================================

inline fn releaseChildIntoWorklist(v: abi.TkyVal, work: *WorkStack(*abi.TkyObjHeader, 64)) void {
    if (v.tag != abi.TKY_TAG_OBJ) return;
    const child = v.payload.obj orelse return;
    const csh = abi.objMeta(child).shared;
    if (csh == abi.SHARED_LOCAL) {
        const next_rc = child.rc - 1;
        child.rc = next_rc;
        if (next_rc == 0) work.push(child);
    } else if (comptime !is_wasm) {
        if (csh == abi.SHARED_ATOMIC) {
            if (@atomicRmw(u64, &child.rc, .Sub, 1, .acq_rel) == 1) work.push(child);
        }
    }
}

fn dropWorkLoop(work: *WorkStack(*abi.TkyObjHeader, 64), tls_in: ?*rc_module.TkyTlsState) void {
    var tls = tls_in;
    while (work.pop()) |cur| {
        if (cur.drop_fn) |dfn| {
            switch (cur.kind) {
                abi.TKY_OBJ_RECORD, abi.TKY_OBJ_ADT, abi.TKY_OBJ_TUPLE, abi.TKY_OBJ_ERROR => {
                    const b: *abi.TkyBox = @ptrCast(@alignCast(cur));
                    const fields = b.fieldsPtr();
                    for (0..b.len) |i| releaseChildIntoWorklist(fields[i], work);
                },
                abi.TKY_OBJ_CLOSURE => {
                    const c: *abi.TkyClosure = @ptrCast(@alignCast(cur));
                    const captures = c.capturesPtr();
                    for (0..c.ncaptures) |i| releaseChildIntoWorklist(captures[i], work);
                },
                abi.TKY_OBJ_LAYER => {
                    const l: *abi.TkyLayer = @ptrCast(@alignCast(cur));
                    const entries = l.entriesPtr();
                    for (0..l.count) |i| {
                        releaseChildIntoWorklist(entries[i].vtable, work);
                        releaseChildIntoWorklist(entries[i].build_fn, work);
                        releaseChildIntoWorklist(entries[i].release_fn, work);
                        releaseChildIntoWorklist(entries[i].make_fn, work);
                    }
                },
                abi.TKY_OBJ_ARRAY, abi.TKY_OBJ_MUT_ARRAY => {
                    if (cur.tag == abi.TKY_ARRAY_LAYOUT_VAL) {
                        const v: *abi.TkyVec = @ptrCast(@alignCast(cur));
                        if (v.data) |data| {
                            for (0..v.len) |i| releaseChildIntoWorklist(data[i], work);
                            sys.free(@ptrCast(data));
                            v.data = null;
                        }
                        v.len = 0;
                        v.cap = 0;
                    } else dfn(cur);
                },
                abi.TKY_OBJ_IMAP, abi.TKY_OBJ_SET, abi.TKY_OBJ_MUT_MAP, abi.TKY_OBJ_MUT_SET => {
                    const m: *abi.TkyMap = @ptrCast(@alignCast(cur));
                    if (m.slots) |slots| {
                        for (0..m.cap) |i| {
                            if (slots[i].state == 1) {
                                releaseChildIntoWorklist(slots[i].key, work);
                                releaseChildIntoWorklist(slots[i].val, work);
                            }
                        }
                        sys.free(@ptrCast(slots));
                        m.slots = null;
                    }
                    m.len = 0;
                    m.used = 0;
                    m.cap = 0;
                },
                else => dfn(cur),
            }
        }
        const t = tls orelse blk: {
            const loaded = rc_module.tlsGet();
            tls = loaded;
            break :blk loaded;
        };
        rc_module.freeObjHeader(cur, t);
    }
}

pub noinline fn dropObjWorklistSlow(first: *abi.TkyObjHeader) void {
    @branchHint(.cold);
    var work: WorkStack(*abi.TkyObjHeader, 64) = .{};
    defer work.deinit();
    work.push(first);
    dropWorkLoop(&work, null);
}

pub noinline fn dropObjWithRemainder(
    cur: *abi.TkyObjHeader,
    first_dead: *abi.TkyObjHeader,
    second_dead: *abi.TkyObjHeader,
    vals: [*]const abi.TkyVal,
    next_idx: usize,
    total_len: usize,
    tls_in: ?*rc_module.TkyTlsState,
) void {
    @branchHint(.cold);
    var work: WorkStack(*abi.TkyObjHeader, 64) = .{};
    defer work.deinit();
    work.push(first_dead);
    work.push(second_dead);
    for (next_idx..total_len) |i| releaseChildIntoWorklist(vals[i], &work);
    const t = tls_in orelse rc_module.tlsGet();
    rc_module.freeObjHeader(cur, t);
    dropWorkLoop(&work, t);
}

pub noinline fn dropObjVecWithRemainder(
    cur: *abi.TkyObjHeader,
    v: *abi.TkyVec,
    first_dead: *abi.TkyObjHeader,
    second_dead: *abi.TkyObjHeader,
    data: [*]abi.TkyVal,
    next_idx: usize,
    total_len: usize,
    tls_in: ?*rc_module.TkyTlsState,
) void {
    @branchHint(.cold);
    var work: WorkStack(*abi.TkyObjHeader, 64) = .{};
    defer work.deinit();
    work.push(first_dead);
    work.push(second_dead);
    for (next_idx..total_len) |i| releaseChildIntoWorklist(data[i], &work);
    sys.free(@ptrCast(data));
    v.data = null;
    v.len = 0;
    v.cap = 0;
    const t = tls_in orelse rc_module.tlsGet();
    rc_module.freeObjHeader(cur, t);
    dropWorkLoop(&work, t);
}

inline fn pushPromoteVal(v: abi.TkyVal, work: *WorkStack(*abi.TkyObjHeader, 64)) void {
    if (v.tag == abi.TKY_TAG_OBJ) {
        if (v.payload.obj) |child| {
            if (abi.objMeta(child).shared == abi.SHARED_LOCAL) work.push(child);
        }
    }
}

fn enqueuePromoteChildren(o: *abi.TkyObjHeader, work: *WorkStack(*abi.TkyObjHeader, 64)) void {
    switch (o.kind) {
        abi.TKY_OBJ_RECORD, abi.TKY_OBJ_ADT, abi.TKY_OBJ_TUPLE, abi.TKY_OBJ_ERROR => {
            const b: *abi.TkyBox = @ptrCast(@alignCast(o));
            const fields = b.fieldsPtr();
            for (0..b.len) |i| pushPromoteVal(fields[i], work);
        },
        abi.TKY_OBJ_CLOSURE => {
            const c: *abi.TkyClosure = @ptrCast(@alignCast(o));
            const captures = c.capturesPtr();
            for (0..c.ncaptures) |i| pushPromoteVal(captures[i], work);
        },
        abi.TKY_OBJ_LAYER => {
            const l: *abi.TkyLayer = @ptrCast(@alignCast(o));
            const entries = l.entriesPtr();
            for (0..l.count) |i| {
                pushPromoteVal(entries[i].vtable, work);
                pushPromoteVal(entries[i].build_fn, work);
                pushPromoteVal(entries[i].release_fn, work);
                pushPromoteVal(entries[i].make_fn, work);
            }
        },
        abi.TKY_OBJ_ARRAY, abi.TKY_OBJ_MUT_ARRAY => {
            const v: *abi.TkyVec = @ptrCast(@alignCast(o));
            if (v.hdr.tag == abi.TKY_ARRAY_LAYOUT_VAL) {
                if (v.data) |data| {
                    for (0..v.len) |i| pushPromoteVal(data[i], work);
                }
            } else if (v.hdr.tag == abi.TKY_ARRAY_LAYOUT_AOS) {
                if (abi.vecAosDesc(&v.hdr)) |desc| {
                    if (abi.aosDescHasRc(desc)) {
                        if (desc.promote_elem) |prom| {
                            if (v.data) |data| {
                                const base: [*]u8 = @ptrCast(data);
                                for (0..v.len) |i| {
                                    prom(base + i * desc.elem_size);
                                }
                            }
                        }
                    }
                }
            }
        },
        abi.TKY_OBJ_IMAP, abi.TKY_OBJ_SET, abi.TKY_OBJ_MUT_MAP, abi.TKY_OBJ_MUT_SET => {
            const m: *abi.TkyMap = @ptrCast(@alignCast(o));
            if (m.slots) |slots| {
                for (0..m.cap) |i| {
                    if (slots[i].state == 1) {
                        pushPromoteVal(slots[i].key, work);
                        pushPromoteVal(slots[i].val, work);
                    }
                }
            }
        },
        abi.TKY_OBJ_REF => {},
        abi.TKY_OBJ_DEFERRED => fiber.promoteDeferred(o),
        abi.TKY_OBJ_QUEUE => fiber.promoteQueue(o),
        else => {},
    }
}

fn promoteWorkLoop(work: *WorkStack(*abi.TkyObjHeader, 64)) void {
    while (work.pop()) |o| {
        const meta = abi.objMeta(o);
        if (meta.shared != abi.SHARED_LOCAL) continue;
        const cur_rc = o.rc;
        meta.shared = abi.SHARED_ATOMIC;
        @atomicStore(u64, &o.rc, cur_rc, .monotonic);
        enqueuePromoteChildren(o, work);
    }
}

pub noinline fn promoteSharedChildrenSlow(already_atomic_obj: *abi.TkyObjHeader) void {
    @branchHint(.cold);
    var work: WorkStack(*abi.TkyObjHeader, 64) = .{};
    defer work.deinit();
    enqueuePromoteChildren(already_atomic_obj, &work);
    promoteWorkLoop(&work);
}

pub noinline fn promoteSharedWithRemainder(
    first_child: *abi.TkyObjHeader,
    second_child: *abi.TkyObjHeader,
    vals: [*]const abi.TkyVal,
    next_idx: usize,
    total_len: usize,
) void {
    @branchHint(.cold);
    var work: WorkStack(*abi.TkyObjHeader, 64) = .{};
    defer work.deinit();
    work.push(first_child);
    work.push(second_child);
    for (next_idx..total_len) |i| pushPromoteVal(vals[i], &work);
    promoteWorkLoop(&work);
}

const SharedEnvImpl = struct {
    refs: u32 = 1,
    env: abi.TkyEnv = .{},
};

fn envHasAnyCap(env: *const abi.TkyEnv) bool {
    for (0..abi.MAX_CAPS) |i| {
        if (env.caps[i].tag != abi.TKY_TAG_UNIT) return true;
    }
    return false;
}

pub fn sharedEnvFromRaw(env_opt: ?*const abi.TkyEnv) ?*abi.TkySharedEnv {
    const e = env_opt orelse return null;
    if (e == &rc_module.k_empty_env or !envHasAnyCap(e)) return null;
    const se: *SharedEnvImpl = @ptrCast(@alignCast(rc_module.tky_coro_alloc(@sizeOf(SharedEnvImpl)).?));
    if (comptime is_wasm) {
        se.refs = 1;
    } else {
        @atomicStore(u32, &se.refs, 1, .monotonic);
    }
    for (0..abi.MAX_CAPS) |i| {
        if (e.caps[i].tag != abi.TKY_TAG_UNIT) {
            rc_module.tky_promote_shared_val(e.caps[i]);
            se.env.caps[i] = retain(e.caps[i]);
        } else {
            se.env.caps[i] = abi.tkyUnit();
        }
    }
    return @ptrCast(se);
}

pub fn sharedEnvClone(env_opt: ?*const abi.TkyEnv) *abi.TkySharedEnv {
    const se: *SharedEnvImpl = @ptrCast(@alignCast(rc_module.tky_coro_alloc(@sizeOf(SharedEnvImpl)).?));
    if (comptime is_wasm) {
        se.refs = 1;
    } else {
        @atomicStore(u32, &se.refs, 1, .monotonic);
    }
    if (env_opt) |e| {
        if (e != &rc_module.k_empty_env) {
            for (0..abi.MAX_CAPS) |i| {
                if (e.caps[i].tag != abi.TKY_TAG_UNIT) {
                    rc_module.tky_promote_shared_val(e.caps[i]);
                    se.env.caps[i] = retain(e.caps[i]);
                } else {
                    se.env.caps[i] = abi.tkyUnit();
                }
            }
            return @ptrCast(se);
        }
    }
    se.env = .{};
    return @ptrCast(se);
}

pub fn sharedEnvSetCapCow(cur_opt: ?*abi.TkySharedEnv, slot: u32, val: abi.TkyVal) ?*abi.TkySharedEnv {
    if (slot >= abi.MAX_CAPS) return cur_opt;
    rc_module.tky_promote_shared_val(val);
    if (cur_opt) |cur_opaque| {
        const cur: *SharedEnvImpl = @ptrCast(@alignCast(cur_opaque));
        const is_uniq = if (comptime is_wasm) cur.refs == 1 else @atomicLoad(u32, &cur.refs, .acquire) == 1;
        if (is_uniq) {
            const old = cur.env.caps[slot];
            cur.env.caps[slot] = retain(val);
            release(old);
            return cur_opaque;
        }
        const next_opaque = sharedEnvClone(&cur.env);
        const next: *SharedEnvImpl = @ptrCast(@alignCast(next_opaque));
        const old = next.env.caps[slot];
        next.env.caps[slot] = retain(val);
        release(old);
        tky_shared_env_unref(cur_opaque);
        return next_opaque;
    }
    if (val.tag == abi.TKY_TAG_UNIT) return null;
    const next_opaque = sharedEnvClone(null);
    const next: *SharedEnvImpl = @ptrCast(@alignCast(next_opaque));
    next.env.caps[slot] = retain(val);
    return next_opaque;
}

pub export fn tky_shared_env_apply(base_env: ?*const abi.TkyEnv, layer: abi.TkyVal) callconv(.c) ?*abi.TkySharedEnv {
    const obj = abi.tkyValAsObj(layer, abi.TKY_OBJ_LAYER) orelse return sharedEnvFromRaw(base_env);
    const l: *const abi.TkyLayer = @ptrCast(@alignCast(obj));
    if (l.count == 0) return sharedEnvFromRaw(base_env);
    const se_opaque = sharedEnvClone(base_env);
    const se: *SharedEnvImpl = @ptrCast(@alignCast(se_opaque));
    const entries = l.entriesConstPtr();
    for (0..l.count) |i| {
        const slot = entries[i].cap_slot;
        if (slot < abi.MAX_CAPS) {
            rc_module.tky_promote_shared_val(entries[i].vtable);
            const old = se.env.caps[slot];
            se.env.caps[slot] = retain(entries[i].vtable);
            release(old);
        }
    }
    return se_opaque;
}

pub export fn tky_shared_env_retain(env_opt: ?*abi.TkySharedEnv) callconv(.c) void {
    const se: *SharedEnvImpl = @ptrCast(@alignCast(env_opt orelse return));
    if (comptime is_wasm) {
        se.refs += 1;
    } else {
        _ = @atomicRmw(u32, &se.refs, .Add, 1, .monotonic);
    }
}

pub export fn tky_shared_env_unref(env_opt: ?*abi.TkySharedEnv) callconv(.c) void {
    const se: *SharedEnvImpl = @ptrCast(@alignCast(env_opt orelse return));
    const was_one = if (comptime is_wasm) blk: {
        const prev = se.refs;
        se.refs = prev - 1;
        break :blk prev == 1;
    } else @atomicRmw(u32, &se.refs, .Sub, 1, .acq_rel) == 1;
    if (was_one) {
        for (0..abi.MAX_CAPS) |i| {
            if (se.env.caps[i].tag == abi.TKY_TAG_OBJ) {
                rc_module.releaseObj(se.env.caps[i].payload.obj);
            }
        }
        rc_module.tky_coro_free(@ptrCast(se), @sizeOf(SharedEnvImpl));
    }
}

pub export fn tky_shared_env_ptr(env_opt: ?*const abi.TkySharedEnv) callconv(.c) *const abi.TkyEnv {
    const se: *const SharedEnvImpl = @ptrCast(@alignCast(env_opt orelse return &rc_module.k_empty_env));
    return &se.env;
}

inline fn safepoint(ctx: ?*abi.TkyFiberCtx) c_int {
    const c = ctx orelse return abi.TKY_DONE_OK;
    if (abi.isCancelled(c)) return abi.TKY_DONE_CANCELLED;
    c.reductions -= 1;
    if (c.reductions <= 0) {
        return fiber.tky_yield_from_safepoint(c);
    }
    return abi.TKY_DONE_OK;
}
