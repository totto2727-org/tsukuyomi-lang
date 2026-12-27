const std = @import("std");
const builtin = @import("builtin");
const abi = @import("abi.zig");
const rc = @import("rc.zig");
const collections = @import("collections.zig");
const is_wasm = builtin.target.cpu.arch.isWasm();
const sys = if (is_wasm) @import("libc_wasm32.zig") else std.c;

const max_usize: usize = std.math.maxInt(usize);
const slab_overhead: usize = abi.SIMD_ALIGN + @sizeOf(abi.TkySlab);
const simd_header_bytes: usize = 32;

// ============================================================================
// Internal Helpers (shared with os.zig and collections.zig)
// ============================================================================

inline fn bufAs(val: abi.TkyVal) ?*abi.TkyBuf {
    const obj = abi.tkyValAsObj(val, abi.TKY_OBJ_MUT_BUF) orelse return null;
    return @ptrCast(@alignCast(obj));
}

inline fn slabAs(val: abi.TkyVal) ?*abi.TkySlab {
    const obj = abi.tkyValAsObj(val, abi.TKY_OBJ_SLAB) orelse return null;
    return @ptrCast(@alignCast(obj));
}

inline fn truncateU8(val: i64) u8 {
    return @truncate(@as(u64, @bitCast(val)));
}

inline fn allocAligned64(size: usize, ctx: [*:0]const u8) ?[*]u8 {
    if (size == 0) return null;
    var raw: ?*anyopaque = null;
    if (sys.posix_memalign(&raw, abi.SIMD_ALIGN, size) != 0) {
        rc.tky_oom_abort(ctx);
    }
    const ptr = raw orelse rc.tky_oom_abort(ctx);
    return @ptrCast(ptr);
}

inline fn allocAligned64PreHeader(payload_total: usize, ctx: [*:0]const u8) [*]u8 {
    const raw = allocAligned64(payload_total, ctx) orelse rc.tky_oom_abort(ctx);
    @memset(raw[0..payload_total], 0);
    return raw;
}

inline fn initMetaAt64(raw: [*]u8, shared: u8) void {
    const meta: *abi.TkyObjMeta = @ptrCast(@alignCast(raw + abi.SIMD_ALIGN - @sizeOf(abi.TkyObjMeta)));
    meta.* = .{
        .shared = shared,
        .pool_class = 0,
        .base_offset = @intCast(abi.SIMD_ALIGN),
        ._meta_pad = 0,
        ._meta_pad2 = 0,
    };
}

inline fn bufPutLeInt(comptime U: type, b: *abi.TkyBuf, v: U) void {
    const n = @sizeOf(U);
    var bits: U = v;
    bufReserve(b, n);
    const dst = b.data.?;
    inline for (0..n) |i| {
        dst[b.len + i] = @truncate(bits);
        if (i + 1 < n) bits >>= 8;
    }
    b.len += n;
}

inline fn bufSliceBytes(b: *const abi.TkyBuf, lo: usize, hi: usize) abi.TkyVal {
    if (lo >= hi) return rc.makeStr("");
    const data = b.data orelse return rc.makeStr("");
    return rc.makeStr(data[lo..hi]);
}

fn checkSlabI64Len(len: u64, ctx: [*:0]const u8) void {
    const max_len: u64 = @intCast((max_usize - slab_overhead) / @sizeOf(i64));
    if (len > max_len) {
        rc.stderrPrint("tky_rt: {s}\n", .{ctx});
        sys.abort();
    }
}

pub fn bufAlloc(cap: usize) *abi.TkyBuf {
    const hdr = rc.allocObj(@sizeOf(abi.TkyBuf), abi.TKY_OBJ_MUT_BUF, 0, bufDrop);
    const b: *abi.TkyBuf = @ptrCast(@alignCast(hdr));
    b.len = 0;
    b.cap = cap;
    b.data = allocAligned64(cap, "tky_alloc_aligned64");
    return b;
}

pub fn bufReserve(b: *abi.TkyBuf, extra: usize) void {
    if (extra > max_usize - b.len) {
        rc.tky_oom_abort("tky_buf_reserve");
    }
    const needed = b.len + extra;
    if (needed <= b.cap) return;
    var ncap: usize = if (b.cap == 0) 64 else b.cap;
    while (ncap < needed) {
        if (ncap > max_usize / 2) {
            ncap = needed;
            break;
        }
        ncap *= 2;
    }
    const ndata = allocAligned64(ncap, "tky_buf_reserve") orelse rc.tky_oom_abort("tky_buf_reserve");
    if (b.data) |old| {
        if (b.len > 0) @memcpy(ndata[0..b.len], old[0..b.len]);
        sys.free(@ptrCast(old));
    }
    b.data = ndata;
    b.cap = ncap;
}

pub fn bufDrop(obj: ?*abi.TkyObjHeader) callconv(.c) void {
    const hdr = obj orelse return;
    const b: *abi.TkyBuf = @ptrCast(@alignCast(hdr));
    if (b.data) |data| sys.free(@ptrCast(data));
    b.data = null;
    b.len = 0;
    b.cap = 0;
}

pub fn bufPutU16Le(b: *abi.TkyBuf, v: u16) void {
    bufPutLeInt(u16, b, v);
}

pub fn bufPutU32Le(b: *abi.TkyBuf, v: u32) void {
    bufPutLeInt(u32, b, v);
}

pub fn bufPutI64Le(b: *abi.TkyBuf, v: i64) void {
    bufPutLeInt(u64, b, @bitCast(v));
}

pub fn bufAppendBytes(b: *abi.TkyBuf, bytes: []const u8) void {
    if (bytes.len == 0) return;
    bufReserve(b, bytes.len);
    const dst = b.data.?;
    @memcpy(dst[b.len .. b.len + bytes.len], bytes);
    b.len += bytes.len;
}

pub fn slabAllocRaw(len: u64, elem_size: u64, payload_bytes: usize) *abi.TkySlab {
    if (payload_bytes > max_usize - slab_overhead) {
        rc.stderrWrite("tky_rt: IBSL Slab allocation size overflow\n");
        sys.abort();
    }
    const total = slab_overhead + payload_bytes;
    const raw = allocAligned64PreHeader(total, "tky_slab_alloc_raw");
    // Generated foreign calls can hand off a slab before bridge validation.
    initMetaAt64(raw, abi.SHARED_ATOMIC);
    const slab: *abi.TkySlab = @ptrCast(@alignCast(raw + abi.SIMD_ALIGN));
    slab.* = .{
        .hdr = .{
            .rc = 1,
            .kind = abi.TKY_OBJ_SLAB,
            .tag = 0,
            .drop_fn = null,
        },
        .magic = .{ 'I', 'B', 'S', 'L' },
        .version = 1,
        .len = len,
        .elem_size = elem_size,
        ._pad = @splat(0),
    };
    rc.tlsAddLive(1);
    return slab;
}

pub fn simdElemSize(elem: u8) u16 {
    return switch (elem) {
        @intFromEnum(abi.TkySimdElem.i8), @intFromEnum(abi.TkySimdElem.u8) => 1,
        @intFromEnum(abi.TkySimdElem.i16), @intFromEnum(abi.TkySimdElem.u16) => 2,
        @intFromEnum(abi.TkySimdElem.i32),
        @intFromEnum(abi.TkySimdElem.u32),
        @intFromEnum(abi.TkySimdElem.f32),
        => 4,
        else => 8,
    };
}

// ============================================================================
// MutableBuffer (29 C ABI exports)
// ============================================================================

pub export fn tky_mut_buf_new() callconv(.c) abi.TkyVal {
    return abi.tkyObj(&bufAlloc(0).hdr);
}

pub export fn tky_mut_buf_with_capacity(cap: i64) callconv(.c) abi.TkyVal {
    return abi.tkyObj(&bufAlloc(collections.capacityHint(cap)).hdr);
}

pub export fn tky_mut_buf_len(buf: abi.TkyVal) callconv(.c) i64 {
    const b = bufAs(buf) orelse return 0;
    return @intCast(b.len);
}

pub export fn tky_mut_buf_byte_at(buf: abi.TkyVal, idx: i64) callconv(.c) i64 {
    const b = bufAs(buf) orelse return 0;
    if (idx < 0 or @as(u64, @bitCast(idx)) >= b.len) return 0;
    return b.data.?[@intCast(idx)];
}

pub export fn tky_mut_buf_byte_at_opt(buf: abi.TkyVal, idx: i64) callconv(.c) abi.TkyVal {
    const b = bufAs(buf) orelse return rc.tky_option_none();
    if (idx < 0 or @as(u64, @bitCast(idx)) >= b.len) return rc.tky_option_none();
    return rc.tky_option_some(abi.tkyInt(b.data.?[@intCast(idx)]));
}

pub export fn tky_mut_buf_byte_at_or(buf: abi.TkyVal, idx: i64, def_val: i64) callconv(.c) i64 {
    const b = bufAs(buf) orelse return def_val;
    if (idx < 0 or @as(u64, @bitCast(idx)) >= b.len) return def_val;
    return b.data.?[@intCast(idx)];
}

pub export fn tky_mut_buf_unsafe_byte_at(buf: abi.TkyVal, idx: i64) callconv(.c) i64 {
    const b = bufAs(buf) orelse rc.tky_bounds_trap("MutableBuffer", idx, 0);
    if (idx < 0 or @as(u64, @bitCast(idx)) >= b.len) {
        rc.tky_bounds_trap("MutableBuffer", idx, @intCast(b.len));
    }
    return b.data.?[@intCast(idx)];
}

pub export fn tky_mut_buf_set_byte(buf: abi.TkyVal, idx: i64, val: i64) callconv(.c) void {
    const b = bufAs(buf) orelse return;
    if (idx < 0 or @as(u64, @bitCast(idx)) >= b.len) return;
    b.data.?[@intCast(idx)] = truncateU8(val);
}

pub export fn tky_mut_buf_set_byte_opt(buf: abi.TkyVal, idx: i64, val: i64) callconv(.c) abi.TkyVal {
    const b = bufAs(buf) orelse return rc.tky_option_none();
    if (idx < 0 or @as(u64, @bitCast(idx)) >= b.len) return rc.tky_option_none();
    b.data.?[@intCast(idx)] = truncateU8(val);
    return rc.tky_option_some(abi.tkyUnit());
}

pub export fn tky_mut_buf_unsafe_set_byte(buf: abi.TkyVal, idx: i64, val: i64) callconv(.c) void {
    const b = bufAs(buf) orelse rc.tky_bounds_trap("MutableBuffer", idx, 0);
    if (idx < 0 or @as(u64, @bitCast(idx)) >= b.len) {
        rc.tky_bounds_trap("MutableBuffer", idx, @intCast(b.len));
    }
    b.data.?[@intCast(idx)] = truncateU8(val);
}

pub export fn tky_mut_buf_push_byte_slow(b: *abi.TkyBuf, byte: i64) callconv(.c) void {
    bufReserve(b, 1);
    b.data.?[b.len] = truncateU8(byte);
    b.len += 1;
}

pub export fn tky_mut_buf_push_byte(buf: abi.TkyVal, byte: i64) callconv(.c) void {
    const b = bufAs(buf) orelse return;
    if (b.len < b.cap) {
        b.data.?[b.len] = truncateU8(byte);
        b.len += 1;
    } else {
        tky_mut_buf_push_byte_slow(b, byte);
    }
}

pub export fn tky_mut_buf_push_str(buf: abi.TkyVal, s: abi.TkyVal) callconv(.c) void {
    const b = bufAs(buf) orelse return;
    const str = abi.tkyValAsString(s) orelse return;
    bufAppendBytes(b, str.slice());
}

pub export fn tky_mut_buf_push_str_slice(buf: abi.TkyVal, s: abi.TkyVal, start: i64, end: i64) callconv(.c) void {
    const b = bufAs(buf) orelse return;
    const str = abi.tkyValAsString(s) orelse return;
    const slen: i64 = @intCast(str.len);
    const lo = @max(start, 0);
    const hi = @min(end, slen);
    if (lo >= hi) return;
    bufAppendBytes(b, str.slice()[@intCast(lo)..@intCast(hi)]);
}

pub export fn tky_mut_buf_push_buf_slice(buf: abi.TkyVal, src: abi.TkyVal, start: i64, len: i64) callconv(.c) void {
    const b = bufAs(buf) orelse return;
    const from = bufAs(src) orelse return;
    if (start < 0 or @as(u64, @bitCast(start)) >= from.len or len <= 0) return;
    const start_idx: usize = @intCast(start);
    const avail = from.len - start_idx;
    const req: usize = std.math.cast(usize, len) orelse avail;
    const n = @min(avail, req);
    bufReserve(b, n);
    // Read `from.data` after reserve because `src` may alias `buf`.
    const src_data = from.data orelse return;
    const dst_data = b.data.?;
    @memmove(dst_data[b.len .. b.len + n], src_data[start_idx .. start_idx + n]);
    b.len += n;
}

pub export fn tky_mut_buf_push_u32_be(buf: abi.TkyVal, value: i64) callconv(.c) void {
    const b = bufAs(buf) orelse return;
    const word: u32 = @truncate(@as(u64, @bitCast(value)));
    bufReserve(b, 4);
    const dst = b.data.?;
    dst[b.len] = @truncate(word >> 24);
    dst[b.len + 1] = @truncate(word >> 16);
    dst[b.len + 2] = @truncate(word >> 8);
    dst[b.len + 3] = @truncate(word);
    b.len += 4;
}

pub export fn tky_mut_buf_push_int(buf: abi.TkyVal, n: i64) callconv(.c) void {
    const b = bufAs(buf) orelse return;
    var tmp: [24]u8 = undefined;
    const text = std.fmt.bufPrint(&tmp, "{d}", .{n}) catch unreachable;
    bufAppendBytes(b, text);
}

pub export fn tky_mut_buf_from_raw(ptr: ?[*]const u8, len: usize) callconv(.c) abi.TkyVal {
    const hint: i64 = if (@sizeOf(usize) < 8 or len <= std.math.maxInt(i64)) @intCast(len) else -1;
    const bval = tky_mut_buf_with_capacity(hint);
    if (len > 0) {
        if (ptr) |src| {
            const b: *abi.TkyBuf = @ptrCast(@alignCast(bval.payload.obj.?));
            // Reserve explicitly so payloads >16 MiB bypass the capacity hint cap.
            bufReserve(b, len);
            @memcpy(b.data.?[0..len], src[0..len]);
            b.len = len;
        }
    }
    return bval;
}

pub export fn tky_mut_buf_slice(buf: abi.TkyVal, start: i64, end: i64) callconv(.c) abi.TkyVal {
    const b = bufAs(buf) orelse return rc.makeStr("");
    const n: i64 = @intCast(b.len);
    const lo = @max(start, 0);
    const hi = @min(end, n);
    if (lo >= hi) return rc.makeStr("");
    return bufSliceBytes(b, @intCast(lo), @intCast(hi));
}

pub export fn tky_mut_buf_slice_opt(buf: abi.TkyVal, start: i64, end: i64) callconv(.c) abi.TkyVal {
    const b = bufAs(buf) orelse return rc.tky_option_none();
    if (start < 0 or end < start or @as(u64, @bitCast(end)) > b.len) return rc.tky_option_none();
    const s = bufSliceBytes(b, @intCast(start), @intCast(end));
    const opt = rc.tky_option_some(s);
    rc.release(s);
    return opt;
}

pub export fn tky_mut_buf_slice_clamped(buf: abi.TkyVal, start: i64, end: i64) callconv(.c) abi.TkyVal {
    return tky_mut_buf_slice(buf, start, end);
}

pub export fn tky_mut_buf_unsafe_slice(buf: abi.TkyVal, start: i64, end: i64) callconv(.c) abi.TkyVal {
    const b = bufAs(buf) orelse rc.tky_bounds_trap("MutableBuffer", start, 0);
    if (start < 0 or end < start or @as(u64, @bitCast(end)) > b.len) {
        rc.tky_bounds_trap("MutableBuffer", start, @intCast(b.len));
    }
    return bufSliceBytes(b, @intCast(start), @intCast(end));
}

pub export fn tky_mut_buf_index_of_byte(buf: abi.TkyVal, byte_val: i64, from: i64) callconv(.c) i64 {
    const b = bufAs(buf) orelse return -1;
    const start: usize = if (from < 0) 0 else (std.math.cast(usize, from) orelse return -1);
    if (start >= b.len) return -1;
    const data = b.data orelse return -1;
    // Match C's signed `% 256` normalized into `[0, 255]`.
    const target: u8 = @intCast(@mod(byte_val, 256));
    const hit = std.mem.findScalarPos(u8, data[0..b.len], start, target) orelse return -1;
    return @intCast(hit);
}

pub export fn tky_mut_buf_clear(buf: abi.TkyVal) callconv(.c) void {
    const b = bufAs(buf) orelse return;
    b.len = 0;
}

pub export fn tky_mut_buf_to_string(buf: abi.TkyVal) callconv(.c) abi.TkyVal {
    const b = bufAs(buf) orelse return rc.makeStr("");
    return bufSliceBytes(b, 0, b.len);
}

pub export fn tky_mut_buf_from_string(s: abi.TkyVal) callconv(.c) abi.TkyVal {
    const len: usize = if (abi.tkyValAsString(s)) |str| str.len else 0;
    const hint: i64 = if (@sizeOf(usize) < 8 or len <= std.math.maxInt(i64)) @intCast(len) else -1;
    const bval = tky_mut_buf_with_capacity(hint);
    tky_mut_buf_push_str(bval, s);
    return bval;
}

pub export fn tky_mut_buf_is_aligned64(buf: abi.TkyVal) callconv(.c) bool {
    const b = bufAs(buf) orelse return false;
    if (b.data == null and b.len == 0) return true;
    return tky_ptr_is_aligned(@ptrCast(b.data), abi.SIMD_ALIGN);
}

pub export fn tky_mut_buf_bytes_ptr(buf: abi.TkyVal) callconv(.c) ?[*]u8 {
    const b = bufAs(buf) orelse return null;
    return b.data;
}

pub export fn tky_mut_buf_resize_zero(buf: abi.TkyVal, new_len: i64) callconv(.c) void {
    const b = bufAs(buf) orelse return;
    const target: usize = if (new_len <= 0) 0 else (std.math.cast(usize, new_len) orelse rc.tky_oom_abort("MutableBuffer.resizeZero"));
    if (target > b.len) {
        bufReserve(b, target - b.len);
        @memset(b.data.?[b.len..target], 0);
    }
    b.len = target;
}

// ============================================================================
// Slab (IBSL v1) (12 C ABI exports)
// ============================================================================

pub export fn tky_slab_from_array(arr: abi.TkyVal) callconv(.c) abi.TkyVal {
    const obj = abi.tkyValAsObj(arr, abi.TKY_OBJ_ARRAY) orelse {
        const slab = slabAllocRaw(0, @sizeOf(i64), 0);
        return abi.tkyObj(&slab.hdr);
    };
    const v: *const abi.TkyVec = @ptrCast(@alignCast(obj));
    const n = v.len;
    const slab = slabAllocRaw(n, @sizeOf(i64), n * @sizeOf(i64));
    const dst = slab.dataPtr();
    if (n > 0 and v.data != null) {
        if (v.hdr.tag == abi.TKY_ARRAY_LAYOUT_I64) {
            const src: [*]const i64 = @ptrCast(@alignCast(v.data.?));
            @memcpy(dst[0..n], src[0..n]);
        } else {
            for (0..n) |i| {
                const elem = collections.vecBorrowVal(v, i);
                dst[i] = elem.payload.i64_val;
            }
        }
    }
    return abi.tkyObj(&slab.hdr);
}

pub export fn tky_slab_from_list(list: abi.TkyVal) callconv(.c) abi.TkyVal {
    const n: usize = rc.tky_box_len(list);
    const slab = slabAllocRaw(n, @sizeOf(i64), n * @sizeOf(i64));
    const dst = slab.dataPtr();
    for (0..n) |i| {
        const elem = rc.tky_box_get(list, @intCast(i));
        dst[i] = elem.payload.i64_val;
        rc.release(elem);
    }
    return abi.tkyObj(&slab.hdr);
}

pub export fn tky_slab_from_i64_slice(data: ?[*]const i64, len: u64) callconv(.c) abi.TkyVal {
    checkSlabI64Len(len, "IBSL Slab i64 slice length overflow");
    const n: usize = @intCast(len);
    const byte_len = n * @sizeOf(i64);
    const slab = slabAllocRaw(len, @sizeOf(i64), byte_len);
    if (data) |src| {
        if (n > 0) @memcpy(slab.dataPtr()[0..n], src[0..n]);
    }
    return abi.tkyObj(&slab.hdr);
}

pub export fn tky_slab_len(slab_val: abi.TkyVal) callconv(.c) i64 {
    const s = slabAs(slab_val) orelse return 0;
    return @intCast(s.len);
}

pub export fn tky_slab_get(slab_val: abi.TkyVal, idx: i64) callconv(.c) i64 {
    const s = slabAs(slab_val) orelse rc.tky_bounds_trap("Slab", idx, 0);
    if (s.elem_size != @sizeOf(i64)) rc.tky_bounds_trap("Slab", idx, 0);
    if (idx < 0 or @as(u64, @bitCast(idx)) >= s.len) {
        rc.tky_bounds_trap("Slab", idx, @intCast(s.len));
    }
    return s.dataConstPtr()[@intCast(idx)];
}

pub export fn tky_slab_get_opt(slab_val: abi.TkyVal, idx: i64) callconv(.c) abi.TkyVal {
    const s = slabAs(slab_val) orelse return rc.tky_option_none();
    if (idx < 0 or s.elem_size != @sizeOf(i64) or @as(u64, @bitCast(idx)) >= s.len) {
        return rc.tky_option_none();
    }
    return rc.tky_option_some(abi.tkyInt(s.dataConstPtr()[@intCast(idx)]));
}

pub export fn tky_slab_get_or(slab_val: abi.TkyVal, idx: i64, def_val: i64) callconv(.c) i64 {
    const s = slabAs(slab_val) orelse return def_val;
    if (idx < 0 or s.elem_size != @sizeOf(i64) or @as(u64, @bitCast(idx)) >= s.len) {
        return def_val;
    }
    return s.dataConstPtr()[@intCast(idx)];
}

pub export fn tky_slab_unsafe_get(slab_val: abi.TkyVal, idx: i64) callconv(.c) i64 {
    return tky_slab_get(slab_val, idx);
}

pub export fn tky_slab_is_aligned64(slab: abi.TkyVal) callconv(.c) bool {
    const s = slabAs(slab) orelse return false;
    return tky_ptr_is_aligned(@ptrCast(s.bytesPtr()), abi.SIMD_ALIGN);
}

pub export fn tky_slab_alloc_bytes(byte_len: i64) callconv(.c) abi.TkyVal {
    const n: usize = if (byte_len <= 0) 0 else (std.math.cast(usize, byte_len) orelse rc.tky_oom_abort("Slab.allocBytes"));
    return abi.tkyObj(&slabAllocRaw(n, 1, n).hdr);
}

pub export fn tky_slab_alloc_i64(len: i64) callconv(.c) abi.TkyVal {
    const n: u64 = if (len > 0) @intCast(len) else 0;
    checkSlabI64Len(n, "IBSL Slab i64 length overflow");
    return abi.tkyObj(&slabAllocRaw(n, @sizeOf(i64), @as(usize, @intCast(n)) * @sizeOf(i64)).hdr);
}

pub export fn tky_slab_bytes_ptr(slab: abi.TkyVal) callconv(.c) ?[*]u8 {
    const s = slabAs(slab) orelse return null;
    return s.bytesPtr();
}

pub export fn tky_slab_byte_len(slab: abi.TkyVal) callconv(.c) i64 {
    const s = slabAs(slab) orelse return 0;
    return @intCast(s.len * s.elem_size);
}

// ============================================================================
// SIMD Alignment, Overlap, and Lane Conversion (10 C ABI exports)
// ============================================================================

fn SimdLaneCodec(comptime T: type) type {
    return struct {
        fn write(out_bytes: [*]u8, lane: u16, v: abi.TkyVal) void {
            const size = @sizeOf(T);
            const off = @as(usize, lane) * size;
            const x: T = switch (@typeInfo(T)) {
                .int => |info| switch (info.signedness) {
                    .signed => @truncate(v.payload.i64_val),
                    .unsigned => @truncate(if (v.tag == abi.TKY_TAG_UINT)
                        v.payload.u64_val
                    else
                        @as(u64, @bitCast(v.payload.i64_val))),
                },
                .float => if (T == f32)
                    if (v.tag == abi.TKY_TAG_F32)
                        v.payload.f32_val
                    else if (v.tag == abi.TKY_TAG_F64)
                        @floatCast(v.payload.f64_val)
                    else
                        @floatFromInt(v.payload.i64_val)
                else if (v.tag == abi.TKY_TAG_F64)
                    v.payload.f64_val
                else if (v.tag == abi.TKY_TAG_F32)
                    @floatCast(v.payload.f32_val)
                else
                    @floatFromInt(v.payload.i64_val),
                else => unreachable,
            };
            @memcpy(out_bytes[off .. off + size], std.mem.asBytes(&x));
        }

        fn read(in_bytes: [*]const u8, lane: u16) abi.TkyVal {
            const size = @sizeOf(T);
            const off = @as(usize, lane) * size;
            var x: T = undefined;
            @memcpy(std.mem.asBytes(&x), in_bytes[off .. off + size]);
            return switch (@typeInfo(T)) {
                .int => |info| switch (info.signedness) {
                    .signed => abi.tkyInt(@intCast(x)),
                    .unsigned => abi.tkyUint(@intCast(x)),
                },
                .float => if (T == f32) abi.tkyF32(x) else abi.tkyF64(x),
                else => unreachable,
            };
        }
    };
}

fn simdWriteLane(out_bytes: [*]u8, elem: u8, lane: u16, v: abi.TkyVal) void {
    switch (elem) {
        @intFromEnum(abi.TkySimdElem.i8) => SimdLaneCodec(i8).write(out_bytes, lane, v),
        @intFromEnum(abi.TkySimdElem.u8) => SimdLaneCodec(u8).write(out_bytes, lane, v),
        @intFromEnum(abi.TkySimdElem.i16) => SimdLaneCodec(i16).write(out_bytes, lane, v),
        @intFromEnum(abi.TkySimdElem.u16) => SimdLaneCodec(u16).write(out_bytes, lane, v),
        @intFromEnum(abi.TkySimdElem.i32) => SimdLaneCodec(i32).write(out_bytes, lane, v),
        @intFromEnum(abi.TkySimdElem.u32) => SimdLaneCodec(u32).write(out_bytes, lane, v),
        @intFromEnum(abi.TkySimdElem.i64) => SimdLaneCodec(i64).write(out_bytes, lane, v),
        @intFromEnum(abi.TkySimdElem.u64) => SimdLaneCodec(u64).write(out_bytes, lane, v),
        @intFromEnum(abi.TkySimdElem.f32) => SimdLaneCodec(f32).write(out_bytes, lane, v),
        else => SimdLaneCodec(f64).write(out_bytes, lane, v),
    }
}

fn simdReadLane(in_bytes: [*]const u8, elem: u8, lane: u16) abi.TkyVal {
    return switch (elem) {
        @intFromEnum(abi.TkySimdElem.i8) => SimdLaneCodec(i8).read(in_bytes, lane),
        @intFromEnum(abi.TkySimdElem.u8) => SimdLaneCodec(u8).read(in_bytes, lane),
        @intFromEnum(abi.TkySimdElem.i16) => SimdLaneCodec(i16).read(in_bytes, lane),
        @intFromEnum(abi.TkySimdElem.u16) => SimdLaneCodec(u16).read(in_bytes, lane),
        @intFromEnum(abi.TkySimdElem.i32) => SimdLaneCodec(i32).read(in_bytes, lane),
        @intFromEnum(abi.TkySimdElem.u32) => SimdLaneCodec(u32).read(in_bytes, lane),
        @intFromEnum(abi.TkySimdElem.i64) => SimdLaneCodec(i64).read(in_bytes, lane),
        @intFromEnum(abi.TkySimdElem.u64) => SimdLaneCodec(u64).read(in_bytes, lane),
        @intFromEnum(abi.TkySimdElem.f32) => SimdLaneCodec(f32).read(in_bytes, lane),
        else => SimdLaneCodec(f64).read(in_bytes, lane),
    };
}

pub export fn tky_ptr_is_aligned(ptr: ?*const anyopaque, alignment: usize) callconv(.c) bool {
    if (alignment == 0 or (alignment & (alignment - 1)) != 0) return false;
    return (@intFromPtr(ptr) & (alignment - 1)) == 0;
}

pub export fn tky_ranges_overlap(
    ptr_a: ?*const anyopaque,
    len_a: usize,
    ptr_b: ?*const anyopaque,
    len_b: usize,
) callconv(.c) bool {
    if (len_a == 0 or len_b == 0 or ptr_a == null or ptr_b == null) return false;
    const a = @intFromPtr(ptr_a);
    const b = @intFromPtr(ptr_b);
    return if (a <= b) (b - a) < len_a else (a - b) < len_b;
}

pub export fn tky_simd_bounds_error(
    out: ?*abi.TkyOutcome,
    byte_offset: i64,
    access_bytes: i64,
    buf_bytes: i64,
) callconv(.c) c_int {
    var msg_buf: [160]u8 = undefined;
    const text = std.fmt.bufPrint(
        &msg_buf,
        "simd bounds error: offset {d} with width {d} exceeds buffer length {d}",
        .{ byte_offset, access_bytes, buf_bytes },
    ) catch msg_buf[0..0];
    const msg = rc.makeStr(text);
    if (out) |o| {
        const fields = [_]abi.TkyVal{msg};
        o.value = rc.tky_box_new(abi.TKY_OBJ_ERROR, abi.BUILTIN_SIMD_BOUNDS_ERROR_TAG, 1, &fields);
    }
    rc.release(msg);
    return abi.TKY_DONE_ERR;
}

pub export fn tky_simd_box(elem: u8, lanes: u16, data: ?*const anyopaque, byte_len: u16) callconv(.c) abi.TkyVal {
    const total = abi.SIMD_ALIGN + simd_header_bytes + @as(usize, byte_len);
    const raw = allocAligned64PreHeader(total, "tky_simd_box");
    initMetaAt64(raw, abi.SHARED_LOCAL);
    const hdr: *abi.TkyObjHeader = @ptrCast(@alignCast(raw + abi.SIMD_ALIGN));
    hdr.* = .{
        .rc = 1,
        .kind = abi.TKY_OBJ_SIMD,
        .tag = (@as(u32, elem) << 16) | @as(u32, lanes),
        .drop_fn = null,
    };
    const meta_bytes = raw + abi.SIMD_ALIGN + 24;
    meta_bytes[0] = elem;
    @memcpy(meta_bytes[2..4], std.mem.asBytes(&lanes));
    @memcpy(meta_bytes[4..6], std.mem.asBytes(&byte_len));
    if (data) |src| {
        if (byte_len > 0) {
            const src_bytes: [*]const u8 = @ptrCast(src);
            const dst_bytes = raw + abi.SIMD_ALIGN + simd_header_bytes;
            @memcpy(dst_bytes[0..byte_len], src_bytes[0..byte_len]);
        }
    }
    rc.tlsAddLive(1);
    return abi.tkyObj(hdr);
}

pub export fn tky_simd_unbox_ptr(v: abi.TkyVal, elem: u8, lanes: u16, byte_len: u16) callconv(.c) ?[*]const u8 {
    const obj = abi.tkyValAsObj(v, abi.TKY_OBJ_SIMD) orelse {
        rc.stderrPrint("tky_rt: expected boxed Simd object (tag={d})\n", .{v.tag});
        sys.abort();
    };
    const base: [*]const u8 = @ptrCast(obj);
    const meta_bytes = base + 24;
    var got_lanes: u16 = 0;
    var got_len: u16 = 0;
    @memcpy(std.mem.asBytes(&got_lanes), meta_bytes[2..4]);
    @memcpy(std.mem.asBytes(&got_len), meta_bytes[4..6]);
    if (meta_bytes[0] != elem or got_lanes != lanes or got_len != byte_len) {
        rc.stderrPrint(
            "tky_rt: Simd shape mismatch (expected {d}/{d}/{d}, got {d}/{d}/{d})\n",
            .{ elem, lanes, byte_len, meta_bytes[0], got_lanes, got_len },
        );
        sys.abort();
    }
    return base + simd_header_bytes;
}

pub export fn tky_simd_from_array(arr: abi.TkyVal, elem: u8, lanes: u16, out_bytes: ?*anyopaque) callconv(.c) void {
    const byte_len = @as(usize, simdElemSize(elem)) * @as(usize, lanes);
    const out: [*]u8 = @ptrCast(out_bytes orelse {
        if (byte_len == 0) return;
        rc.stderrWrite("tky_rt: simd.fromArray expects non-null output buffer\n");
        sys.abort();
    });
    @memset(out[0..byte_len], 0);
    const obj = abi.tkyValAsObj(arr, abi.TKY_OBJ_ARRAY) orelse {
        rc.stderrWrite("tky_rt: simd.fromArray expects Array\n");
        sys.abort();
    };
    const v: *const abi.TkyVec = @ptrCast(@alignCast(obj));
    if (v.len < lanes) {
        rc.stderrPrint("tky_rt: simd.fromArray expected at least {d} elements, got {d}\n", .{ lanes, v.len });
        sys.abort();
    }
    if (v.data == null) return;
    for (0..lanes) |i| {
        simdWriteLane(out, elem, @intCast(i), collections.vecBorrowVal(v, i));
    }
}

pub export fn tky_simd_from_list(list: abi.TkyVal, elem: u8, lanes: u16, out_bytes: ?*anyopaque) callconv(.c) void {
    const byte_len = @as(usize, simdElemSize(elem)) * @as(usize, lanes);
    const out: [*]u8 = @ptrCast(out_bytes orelse {
        if (byte_len == 0) return;
        rc.stderrWrite("tky_rt: simd.fromList expects non-null output buffer\n");
        sys.abort();
    });
    @memset(out[0..byte_len], 0);
    const n = rc.tky_box_len(list);
    if (n < lanes) {
        rc.stderrPrint("tky_rt: simd.fromList expected at least {d} elements, got {d}\n", .{ lanes, n });
        sys.abort();
    }
    for (0..lanes) |i| {
        const ev = rc.tky_box_get(list, @intCast(i));
        simdWriteLane(out, elem, @intCast(i), ev);
        rc.release(ev);
    }
}

pub export fn tky_simd_to_array(in_bytes: ?*const anyopaque, elem: u8, lanes: u16) callconv(.c) abi.TkyVal {
    const v = collections.arrAlloc(abi.TKY_OBJ_ARRAY, lanes);
    v.len = lanes;
    if (lanes > 0) {
        const src: [*]const u8 = @ptrCast(in_bytes orelse {
            rc.stderrWrite("tky_rt: simd.toArray expects non-null input buffer\n");
            sys.abort();
        });
        const dst = v.data.?;
        for (0..lanes) |i| {
            dst[i] = simdReadLane(src, elem, @intCast(i));
        }
    }
    return abi.tkyObj(&v.hdr);
}

pub export fn tky_simd_check_bounds(byte_off: i64, width: i64, total_bytes: i64, aligned: bool) callconv(.c) void {
    const align_req: i64 = if (width <= 64) width else 64;
    if (byte_off < 0 or width < 0 or total_bytes < width or byte_off > total_bytes - width) {
        rc.stderrPrint(
            "tky_rt: simd access out of bounds (off={d}, width={d}, len={d})\n",
            .{ byte_off, width, total_bytes },
        );
        sys.abort();
    }
    if (aligned and align_req > 0 and @rem(byte_off, align_req) != 0) {
        rc.stderrPrint(
            "tky_rt: simd aligned access requires {d}-byte alignment, got {d}\n",
            .{ align_req, byte_off },
        );
        sys.abort();
    }
}

pub export fn tky_simd_store_slab(
    slab: abi.TkyVal,
    byte_off: i64,
    in_bytes: ?*const anyopaque,
    byte_len: u16,
    aligned: bool,
) callconv(.c) abi.TkyVal {
    const src = slabAs(slab) orelse {
        rc.stderrWrite("tky_rt: simd.storeSlab expects Slab\n");
        sys.abort();
    };
    const src_len = std.math.cast(usize, src.len) orelse rc.tky_oom_abort("simd.storeSlab");
    const src_elem = std.math.cast(usize, src.elem_size) orelse rc.tky_oom_abort("simd.storeSlab");
    const total_bytes = std.math.mul(usize, src_len, src_elem) catch rc.tky_oom_abort("simd.storeSlab");
    const total_i64 = std.math.cast(i64, total_bytes) orelse rc.tky_oom_abort("simd.storeSlab");
    tky_simd_check_bounds(byte_off, byte_len, total_i64, aligned);
    const off: usize = std.math.cast(usize, byte_off) orelse rc.tky_oom_abort("simd.storeSlab");
    const len: usize = byte_len;
    const payload: ?[*]const u8 = if (in_bytes) |p| @ptrCast(p) else null;
    if (rc.isUnique(slab)) {
        if (len > 0) {
            if (payload) |p| @memcpy(src.bytesPtr()[off .. off + len], p[0..len]);
        }
        return rc.retain(slab);
    }
    const dst = slabAllocRaw(src.len, src.elem_size, total_bytes);
    if (total_bytes > 0) {
        @memcpy(dst.bytesPtr()[0..total_bytes], src.bytesPtr()[0..total_bytes]);
    }
    if (len > 0) {
        if (payload) |p| @memcpy(dst.bytesPtr()[off .. off + len], p[0..len]);
    }
    return abi.tkyObj(&dst.hdr);
}

// ============================================================================
// AtomicIntArray (C11 <stdatomic.h> parity backing for std/concurrent)
// ============================================================================

const TKY_ATOMIC_INT_ARRAY_MAX_LEN: i64 = 16777216;
const TKY_ATOMIC_INT_ARRAY_MAGIC: i64 = 0x544B5941544D4152;

const TkyAtomicIntArrayData = extern struct {
    len: i64,
    data: ?[*]u64,
};

fn tky_atomic_int_array_drop(obj: ?*abi.TkyObjHeader) callconv(.c) void {
    const o = obj orelse return;
    if (o.kind != abi.TKY_OBJ_RECORD) return;
    const b: *abi.TkyBox = @ptrCast(@alignCast(o));
    const fields = b.fieldsConstPtr();
    if (b.len != 2 or
        fields[0].tag != abi.TKY_TAG_INT or
        fields[1].tag != abi.TKY_TAG_INT or
        fields[1].payload.i64_val != TKY_ATOMIC_INT_ARRAY_MAGIC)
    {
        return;
    }
    const raw_ptr = fields[0].payload.i64_val;
    if (raw_ptr <= 0) return;
    const st: *TkyAtomicIntArrayData = @ptrFromInt(@as(usize, @intCast(raw_ptr)));
    if (st.data) |d| {
        sys.free(@ptrCast(d));
    }
    sys.free(@ptrCast(st));
}

fn atomicIntArrayUnpack(handle: abi.TkyVal) ?*TkyAtomicIntArrayData {
    if (handle.tag != abi.TKY_TAG_OBJ) return null;
    const o = handle.payload.obj orelse return null;
    if (o.kind != abi.TKY_OBJ_RECORD or o.tag != 0) return null;
    const b: *const abi.TkyBox = @ptrCast(@alignCast(o));
    const fields = b.fieldsConstPtr();
    if (b.len != 2 or
        fields[0].tag != abi.TKY_TAG_INT or
        fields[1].tag != abi.TKY_TAG_INT or
        fields[1].payload.i64_val != TKY_ATOMIC_INT_ARRAY_MAGIC)
    {
        return null;
    }
    const raw_ptr = fields[0].payload.i64_val;
    if (raw_ptr <= 0) return null;
    return @ptrFromInt(@as(usize, @intCast(raw_ptr)));
}

pub export fn tky_atomic_int_array_new(len_in: i64, init_val: i64) callconv(.c) abi.TkyVal {
    const len: i64 = if (len_in < 0) 0 else if (len_in > TKY_ATOMIC_INT_ARRAY_MAX_LEN) TKY_ATOMIC_INT_ARRAY_MAX_LEN else len_in;
    const raw_st = sys.malloc(@sizeOf(TkyAtomicIntArrayData)) orelse rc.tky_oom_abort("tky_atomic_int_array_new");
    const st: *TkyAtomicIntArrayData = @ptrCast(@alignCast(raw_st));
    st.len = len;
    st.data = null;
    if (len > 0) {
        const count: usize = @intCast(len);
        const raw_bytes = count * @sizeOf(u64);
        const padded = (raw_bytes + 63) & ~@as(usize, 63);
        const raw_data = allocAligned64(padded, "tky_atomic_int_array_new") orelse rc.tky_oom_abort("tky_atomic_int_array_new");
        const data: [*]u64 = @ptrCast(@alignCast(raw_data));
        const init_u64: u64 = @bitCast(init_val);
        for (0..count) |i| {
            data[i] = init_u64;
        }
        st.data = data;
    }
    const fields = [_]abi.TkyVal{
        abi.tkyInt(@intCast(@intFromPtr(st))),
        abi.tkyInt(TKY_ATOMIC_INT_ARRAY_MAGIC),
    };
    const obj = rc.tky_box_new_obj(abi.TKY_OBJ_RECORD, 0, 2, &fields);
    obj.drop_fn = tky_atomic_int_array_drop;
    rc.tky_promote_shared_obj(obj);
    return abi.tkyObj(obj);
}

pub export fn tky_atomic_int_array_len(handle: abi.TkyVal) callconv(.c) i64 {
    const st = atomicIntArrayUnpack(handle) orelse return 0;
    return st.len;
}

pub export fn tky_atomic_int_array_load(handle: abi.TkyVal, idx: i64, ord: i64) callconv(.c) i64 {
    const st = atomicIntArrayUnpack(handle) orelse return 0;
    const data = st.data orelse return 0;
    if (idx < 0 or idx >= st.len) return 0;
    const ptr: *const u64 = &data[@intCast(idx)];
    if (comptime is_wasm) return @bitCast(ptr.*);
    const res: u64 = switch (ord) {
        0 => @atomicLoad(u64, ptr, .monotonic),
        1 => @atomicLoad(u64, ptr, .acquire),
        else => @atomicLoad(u64, ptr, .seq_cst),
    };
    return @bitCast(res);
}

pub export fn tky_atomic_int_array_store(handle: abi.TkyVal, idx: i64, val: i64, ord: i64) callconv(.c) bool {
    const st = atomicIntArrayUnpack(handle) orelse return false;
    const data = st.data orelse return false;
    if (idx < 0 or idx >= st.len) return false;
    const ptr: *u64 = &data[@intCast(idx)];
    const v: u64 = @bitCast(val);
    if (comptime is_wasm) {
        ptr.* = v;
        return true;
    }
    switch (ord) {
        0 => @atomicStore(u64, ptr, v, .monotonic),
        2 => @atomicStore(u64, ptr, v, .release),
        else => @atomicStore(u64, ptr, v, .seq_cst),
    }
    return true;
}

pub export fn tky_atomic_int_array_fetch_add(handle: abi.TkyVal, idx: i64, delta: i64, ord: i64) callconv(.c) i64 {
    const st = atomicIntArrayUnpack(handle) orelse return 0;
    const data = st.data orelse return 0;
    if (idx < 0 or idx >= st.len) return 0;
    const ptr: *u64 = &data[@intCast(idx)];
    const d: u64 = @bitCast(delta);
    if (comptime is_wasm) {
        const prev = ptr.*;
        ptr.* = prev +% d;
        return @bitCast(prev);
    }
    const prev: u64 = switch (ord) {
        0 => @atomicRmw(u64, ptr, .Add, d, .monotonic),
        1 => @atomicRmw(u64, ptr, .Add, d, .acquire),
        2 => @atomicRmw(u64, ptr, .Add, d, .release),
        3 => @atomicRmw(u64, ptr, .Add, d, .acq_rel),
        else => @atomicRmw(u64, ptr, .Add, d, .seq_cst),
    };
    return @bitCast(prev);
}

pub export fn tky_atomic_int_array_fetch_sub(handle: abi.TkyVal, idx: i64, delta: i64, ord: i64) callconv(.c) i64 {
    const st = atomicIntArrayUnpack(handle) orelse return 0;
    const data = st.data orelse return 0;
    if (idx < 0 or idx >= st.len) return 0;
    const ptr: *u64 = &data[@intCast(idx)];
    const d: u64 = @bitCast(delta);
    if (comptime is_wasm) {
        const prev = ptr.*;
        ptr.* = prev -% d;
        return @bitCast(prev);
    }
    const prev: u64 = switch (ord) {
        0 => @atomicRmw(u64, ptr, .Sub, d, .monotonic),
        1 => @atomicRmw(u64, ptr, .Sub, d, .acquire),
        2 => @atomicRmw(u64, ptr, .Sub, d, .release),
        3 => @atomicRmw(u64, ptr, .Sub, d, .acq_rel),
        else => @atomicRmw(u64, ptr, .Sub, d, .seq_cst),
    };
    return @bitCast(prev);
}

pub export fn tky_atomic_int_array_cas(
    handle: abi.TkyVal,
    idx: i64,
    expected: i64,
    desired: i64,
    ord: i64,
) callconv(.c) bool {
    const st = atomicIntArrayUnpack(handle) orelse return false;
    const data = st.data orelse return false;
    if (idx < 0 or idx >= st.len) return false;
    const ptr: *u64 = &data[@intCast(idx)];
    const exp: u64 = @bitCast(expected);
    const des: u64 = @bitCast(desired);
    if (comptime is_wasm) {
        if (ptr.* == exp) {
            ptr.* = des;
            return true;
        }
        return false;
    }
    return switch (ord) {
        0 => @cmpxchgStrong(u64, ptr, exp, des, .monotonic, .monotonic) == null,
        1 => @cmpxchgStrong(u64, ptr, exp, des, .acquire, .acquire) == null,
        2 => @cmpxchgStrong(u64, ptr, exp, des, .release, .monotonic) == null,
        3 => @cmpxchgStrong(u64, ptr, exp, des, .acq_rel, .acquire) == null,
        else => @cmpxchgStrong(u64, ptr, exp, des, .seq_cst, .seq_cst) == null,
    };
}
