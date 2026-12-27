const std = @import("std");
const builtin = @import("builtin");
const abi = @import("abi.zig");
const rc = @import("rc.zig");
const collections = @import("collections.zig");
const is_wasm = builtin.target.cpu.arch.isWasm();
const sys = if (is_wasm) @import("libc_wasm32.zig") else std.c;

const TkyVal = abi.TkyVal;
const TkyString = abi.TkyString;

const native_c = if (is_wasm) struct {} else struct {
    extern "c" fn snprintf(buf: [*]u8, size: usize, fmt: [*:0]const u8, ...) c_int;
    extern "c" fn strtod(noalias nptr: [*:0]const u8, noalias endptr: ?*[*:0]const u8) f64;
    extern "c" fn strtof(noalias nptr: [*:0]const u8, noalias endptr: ?*[*:0]const u8) f32;
};

const ERANGE: c_int = if (is_wasm) 0 else @intFromEnum(std.c.E.RANGE);

// ============================================================================
// Internal Helpers
// ============================================================================

inline fn isAsciiWs(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\r' or c == '\n';
}

pub fn isValidUtf8(bytes: []const u8) bool {
    return std.unicode.utf8ValidateSlice(bytes);
}

inline fn strSliceOf(v: TkyVal) []const u8 {
    if (abi.tkyValAsString(v)) |s| return s.slice();
    return "";
}

inline fn floatBitsType(comptime T: type) type {
    return if (T == f64) u64 else u32;
}

inline fn floatToBits(comptime T: type, x: T) floatBitsType(T) {
    return @bitCast(x);
}

inline fn isNegZero(comptime T: type, x: T) bool {
    const shift = @bitSizeOf(T) - 1;
    return (floatToBits(T, x) >> shift) != 0;
}

fn parseIntChecked(bytes: []const u8) ?i64 {
    var start: usize = 0;
    while (start < bytes.len and isAsciiWs(bytes[start])) : (start += 1) {}
    var end: usize = bytes.len;
    while (end > start and isAsciiWs(bytes[end - 1])) : (end -= 1) {}
    if (start == end) return null;

    var neg = false;
    if (bytes[start] == '-') {
        neg = true;
        start += 1;
    } else if (bytes[start] == '+') {
        start += 1;
    }
    if (start == end) return null;

    const max_i64_u: u64 = @intCast(std.math.maxInt(i64));
    const max_mag: u64 = if (neg) max_i64_u + 1 else max_i64_u;
    var acc: u64 = 0;
    for (bytes[start..end]) |ch| {
        if (ch < '0' or ch > '9') return null;
        const digit: u64 = ch - '0';
        if (acc > (max_mag - digit) / 10) return null;
        acc = acc * 10 + digit;
    }

    if (neg) {
        if (acc == max_i64_u + 1) return std.math.minInt(i64);
        return -@as(i64, @intCast(acc));
    }
    return @intCast(acc);
}

fn appendSplitPart(elems: *?[*]TkyVal, count: *usize, cap: *usize, part: TkyVal) void {
    if (count.* == cap.*) {
        if (cap.* > std.math.maxInt(usize) / 2) rc.tky_oom_abort("tky_str_split");
        cap.* *= 2;
        elems.* = @ptrCast(@alignCast(rc.xreallocArray(elems.*, cap.*, @sizeOf(TkyVal), "tky_str_split")));
    }
    elems.*.?[count.*] = part;
    count.* += 1;
}

// ============================================================================
// Comptime Integer Helpers (i8/i16/i32/i64/u8/u16/u32/u64)
// ============================================================================

fn intUnsafeDiv(comptime T: type, comptime U: type, a: TkyVal, b: TkyVal) TkyVal {
    if (comptime @typeInfo(T).int.signedness == .signed) {
        const x: T = @bitCast(@as(U, @truncate(@as(u64, @bitCast(a.payload.i64_val)))));
        const y: T = @bitCast(@as(U, @truncate(@as(u64, @bitCast(b.payload.i64_val)))));
        if (y == 0 or (x == std.math.minInt(T) and y == -1)) rc.tky_div_zero_trap();
        return abi.tkyInt(@divTrunc(x, y));
    } else {
        const x: T = @truncate(a.payload.u64_val);
        const y: T = @truncate(b.payload.u64_val);
        if (y == 0) rc.tky_div_zero_trap();
        return abi.tkyUint(x / y);
    }
}

fn intUnsafeMod(comptime T: type, comptime U: type, a: TkyVal, b: TkyVal) TkyVal {
    if (comptime @typeInfo(T).int.signedness == .signed) {
        const x: T = @bitCast(@as(U, @truncate(@as(u64, @bitCast(a.payload.i64_val)))));
        const y: T = @bitCast(@as(U, @truncate(@as(u64, @bitCast(b.payload.i64_val)))));
        if (y == 0) rc.tky_div_zero_trap();
        if (x == std.math.minInt(T) and y == -1) return abi.tkyInt(0);
        return abi.tkyInt(@rem(x, y));
    } else {
        const x: T = @truncate(a.payload.u64_val);
        const y: T = @truncate(b.payload.u64_val);
        if (y == 0) rc.tky_div_zero_trap();
        return abi.tkyUint(x % y);
    }
}

fn intWrappingShl(comptime T: type, comptime U: type, a: TkyVal, shift: i64) TkyVal {
    const k: std.math.Log2Int(U) = @truncate(@as(u64, @bitCast(shift)));
    if (comptime @typeInfo(T).int.signedness == .signed) {
        const u: U = @truncate(@as(u64, @bitCast(a.payload.i64_val)));
        const r: T = @bitCast(u << k);
        return abi.tkyInt(r);
    } else {
        const u: T = @truncate(a.payload.u64_val);
        return abi.tkyUint(u << k);
    }
}

fn intWrappingShr(comptime T: type, comptime U: type, a: TkyVal, shift: i64) TkyVal {
    const k: std.math.Log2Int(U) = @truncate(@as(u64, @bitCast(shift)));
    if (comptime @typeInfo(T).int.signedness == .signed) {
        const x: T = @bitCast(@as(U, @truncate(@as(u64, @bitCast(a.payload.i64_val)))));
        return abi.tkyInt(x >> k);
    } else {
        const u: T = @truncate(a.payload.u64_val);
        return abi.tkyUint(u >> k);
    }
}

pub export fn tky_int_unsafe_div(a: TkyVal, b: TkyVal, mode: i64) callconv(.c) TkyVal {
    return switch (mode) {
        -8 => intUnsafeDiv(i8, u8, a, b),
        -16 => intUnsafeDiv(i16, u16, a, b),
        -32 => intUnsafeDiv(i32, u32, a, b),
        8 => intUnsafeDiv(u8, u8, a, b),
        16 => intUnsafeDiv(u16, u16, a, b),
        32 => intUnsafeDiv(u32, u32, a, b),
        64 => intUnsafeDiv(u64, u64, a, b),
        else => intUnsafeDiv(i64, u64, a, b),
    };
}

pub export fn tky_int_unsafe_mod(a: TkyVal, b: TkyVal, mode: i64) callconv(.c) TkyVal {
    return switch (mode) {
        -8 => intUnsafeMod(i8, u8, a, b),
        -16 => intUnsafeMod(i16, u16, a, b),
        -32 => intUnsafeMod(i32, u32, a, b),
        8 => intUnsafeMod(u8, u8, a, b),
        16 => intUnsafeMod(u16, u16, a, b),
        32 => intUnsafeMod(u32, u32, a, b),
        64 => intUnsafeMod(u64, u64, a, b),
        else => intUnsafeMod(i64, u64, a, b),
    };
}

pub export fn tky_int_wrapping_shl(a: TkyVal, shift: i64, mode: i64) callconv(.c) TkyVal {
    return switch (mode) {
        -8 => intWrappingShl(i8, u8, a, shift),
        -16 => intWrappingShl(i16, u16, a, shift),
        -32 => intWrappingShl(i32, u32, a, shift),
        8 => intWrappingShl(u8, u8, a, shift),
        16 => intWrappingShl(u16, u16, a, shift),
        32 => intWrappingShl(u32, u32, a, shift),
        64 => intWrappingShl(u64, u64, a, shift),
        else => intWrappingShl(i64, u64, a, shift),
    };
}

pub export fn tky_int_wrapping_shr(a: TkyVal, shift: i64, mode: i64) callconv(.c) TkyVal {
    return switch (mode) {
        -8 => intWrappingShr(i8, u8, a, shift),
        -16 => intWrappingShr(i16, u16, a, shift),
        -32 => intWrappingShr(i32, u32, a, shift),
        8 => intWrappingShr(u8, u8, a, shift),
        16 => intWrappingShr(u16, u16, a, shift),
        32 => intWrappingShr(u32, u32, a, shift),
        64 => intWrappingShr(u64, u64, a, shift),
        else => intWrappingShr(i64, u64, a, shift),
    };
}

// ============================================================================
// String Primitives (27 exported symbols)
// ============================================================================

pub export fn tky_str_new(data: ?[*]const u8, len: usize) callconv(.c) TkyVal {
    if (len > std.math.maxInt(usize) - @sizeOf(TkyString) - 1) {
        rc.tky_oom_abort("tky_str_new");
    }
    const hdr = rc.allocObjUninit(@sizeOf(TkyString) + len + 1, abi.TKY_OBJ_STRING, 0, null);
    const s: *TkyString = @ptrCast(@alignCast(hdr));
    s.len = len;
    const dst = s.dataPtr();
    if (len > 0) {
        if (data) |src| {
            @memcpy(dst[0..len], src[0..len]);
        }
    }
    dst[len] = 0;
    return abi.tkyObj(&s.hdr);
}

pub export fn tky_str_from_cstr(cstr: ?[*:0]const u8) callconv(.c) TkyVal {
    const ptr = cstr orelse return tky_str_new(null, 0);
    const s = std.mem.span(ptr);
    return tky_str_new(s.ptr, s.len);
}

pub export fn tky_str_cstr(v: TkyVal) callconv(.c) [*:0]const u8 {
    if (abi.tkyValAsString(v)) |s| return @ptrCast(s.dataConstPtr());
    return "";
}

pub export fn tky_str_len(v: TkyVal) callconv(.c) usize {
    if (abi.tkyValAsString(v)) |s| return s.len;
    return 0;
}

pub export fn tky_str_concat(a: TkyVal, b: TkyVal) callconv(.c) TkyVal {
    const sa = strSliceOf(a);
    const sb = strSliceOf(b);
    if (sa.len > std.math.maxInt(usize) - sb.len) rc.tky_oom_abort("tky_str_concat");
    const total = sa.len + sb.len;
    if (total > std.math.maxInt(usize) - @sizeOf(TkyString) - 1) rc.tky_oom_abort("tky_str_concat");
    const hdr = rc.allocObjUninit(@sizeOf(TkyString) + total + 1, abi.TKY_OBJ_STRING, 0, null);
    const out: *TkyString = @ptrCast(@alignCast(hdr));
    out.len = total;
    const dst = out.dataPtr();
    if (sa.len > 0) @memcpy(dst[0..sa.len], sa);
    if (sb.len > 0) @memcpy(dst[sa.len..total], sb);
    dst[total] = 0;
    return abi.tkyObj(&out.hdr);
}

pub export fn tky_int_to_string(x: i64) callconv(.c) TkyVal {
    var buf: [32]u8 = undefined;
    const formatted = std.fmt.bufPrint(&buf, "{d}", .{x}) catch "";
    return tky_str_new(formatted.ptr, formatted.len);
}

pub export fn tky_str_len_i64(s: TkyVal) callconv(.c) i64 {
    return @intCast(tky_str_len(s));
}

pub export fn tky_str_byte_at(s: TkyVal, idx: i64) callconv(.c) i64 {
    if (idx < 0) return -1;
    const str = abi.tkyValAsString(s) orelse return -1;
    const uidx: usize = @intCast(idx);
    if (uidx >= str.len) return -1;
    return @intCast(str.dataConstPtr()[uidx]);
}

pub export fn tky_str_byte_at_opt(s: TkyVal, idx: i64) callconv(.c) TkyVal {
    const str = abi.tkyValAsString(s) orelse return rc.tky_option_none();
    if (idx < 0 or @as(u64, @bitCast(idx)) >= str.len) return rc.tky_option_none();
    const uidx: usize = @intCast(idx);
    return rc.tky_option_some(abi.tkyInt(@intCast(str.dataConstPtr()[uidx])));
}

pub export fn tky_str_byte_at_or(s: TkyVal, idx: i64, def_val: i64) callconv(.c) i64 {
    const str = abi.tkyValAsString(s) orelse return def_val;
    if (idx < 0 or @as(u64, @bitCast(idx)) >= str.len) return def_val;
    const uidx: usize = @intCast(idx);
    return @intCast(str.dataConstPtr()[uidx]);
}

pub export fn tky_str_unsafe_byte_at(s: TkyVal, idx: i64) callconv(.c) i64 {
    const str = abi.tkyValAsString(s) orelse rc.tky_bounds_trap("String", idx, 0);
    if (idx < 0 or @as(u64, @bitCast(idx)) >= str.len) {
        rc.tky_bounds_trap("String", idx, @intCast(str.len));
    }
    const uidx: usize = @intCast(idx);
    return @intCast(str.dataConstPtr()[uidx]);
}

pub export fn tky_str_slice(s: TkyVal, start_in: i64, end_in: i64) callconv(.c) TkyVal {
    const str = abi.tkyValAsString(s) orelse return tky_str_new("", 0);
    const len_i64: i64 = @intCast(str.len);
    var start = start_in;
    var end = end_in;
    if (start < 0) start = 0;
    if (end < 0) end = 0;
    if (start > len_i64) start = len_i64;
    if (end > len_i64) end = len_i64;
    if (start >= end) return tky_str_new("", 0);
    if (start == 0 and end == len_i64) return rc.retain(s);
    const ustart: usize = @intCast(start);
    const uend: usize = @intCast(end);
    return tky_str_new(str.dataConstPtr() + ustart, uend - ustart);
}

pub export fn tky_str_slice_opt(s: TkyVal, start: i64, end: i64) callconv(.c) TkyVal {
    const str = abi.tkyValAsString(s) orelse return rc.tky_option_none();
    if (start < 0 or end < start or @as(u64, @bitCast(end)) > str.len) {
        return rc.tky_option_none();
    }
    const ustart: usize = @intCast(start);
    const uend: usize = @intCast(end);
    const sub = if (ustart == 0 and uend == str.len)
        rc.retain(s)
    else
        tky_str_new(str.dataConstPtr() + ustart, uend - ustart);
    const opt = rc.tky_option_some(sub);
    rc.release(sub);
    return opt;
}

pub export fn tky_str_slice_clamped(s: TkyVal, start: i64, end: i64) callconv(.c) TkyVal {
    return tky_str_slice(s, start, end);
}

pub export fn tky_str_unsafe_slice(s: TkyVal, start: i64, end: i64) callconv(.c) TkyVal {
    const str = abi.tkyValAsString(s) orelse rc.tky_bounds_trap("String", start, 0);
    if (start < 0 or end < start or @as(u64, @bitCast(end)) > str.len) {
        rc.tky_bounds_trap("String", start, @intCast(str.len));
    }
    const ustart: usize = @intCast(start);
    const uend: usize = @intCast(end);
    if (ustart == 0 and uend == str.len) return rc.retain(s);
    return tky_str_new(str.dataConstPtr() + ustart, uend - ustart);
}

pub export fn tky_str_from_byte(b: i64) callconv(.c) TkyVal {
    const c: [1]u8 = .{@truncate(@as(u64, @bitCast(b)))};
    return tky_str_new(&c, 1);
}

pub export fn tky_str_parse_int(s: TkyVal) callconv(.c) i64 {
    const data = tky_str_cstr(s);
    if (data[0] == 0) return 0;
    return @intCast(sys.strtoll(@ptrCast(data), null, 10));
}

pub export fn tky_str_index_of(hay: TkyVal, needle: TkyVal) callconv(.c) i64 {
    const h = strSliceOf(hay);
    const n = strSliceOf(needle);
    if (n.len == 0) return 0;
    if (n.len > h.len) return -1;
    const pos = std.mem.indexOf(u8, h, n) orelse return -1;
    return @intCast(pos);
}

pub export fn tky_str_contains(hay: TkyVal, needle: TkyVal) callconv(.c) bool {
    return tky_str_index_of(hay, needle) >= 0;
}

pub export fn tky_str_compare(a: TkyVal, b: TkyVal) callconv(.c) i64 {
    return switch (std.mem.order(u8, strSliceOf(a), strSliceOf(b))) {
        .lt => -1,
        .eq => 0,
        .gt => 1,
    };
}

pub export fn tky_str_starts_with(s: TkyVal, prefix: TkyVal) callconv(.c) bool {
    return std.mem.startsWith(u8, strSliceOf(s), strSliceOf(prefix));
}

pub export fn tky_str_ends_with(s: TkyVal, suffix: TkyVal) callconv(.c) bool {
    return std.mem.endsWith(u8, strSliceOf(s), strSliceOf(suffix));
}

pub export fn tky_str_parse_int_opt(s: TkyVal) callconv(.c) TkyVal {
    const str = abi.tkyValAsString(s) orelse return rc.tky_option_none();
    const val = parseIntChecked(str.slice()) orelse return rc.tky_option_none();
    return rc.tky_option_some(abi.tkyInt(val));
}

pub export fn tky_str_parse_int_or(s: TkyVal, def_val: i64) callconv(.c) i64 {
    const str = abi.tkyValAsString(s) orelse return def_val;
    return parseIntChecked(str.slice()) orelse def_val;
}

pub export fn tky_str_unsafe_parse_int(s: TkyVal) callconv(.c) i64 {
    const str = abi.tkyValAsString(s) orelse rc.tky_parse_trap("Int", "", 0);
    return parseIntChecked(str.slice()) orelse rc.tky_parse_trap("Int", @ptrCast(str.dataConstPtr()), str.len);
}

pub export fn tky_str_trim(s: TkyVal) callconv(.c) TkyVal {
    const data = strSliceOf(s);
    var start: usize = 0;
    while (start < data.len and isAsciiWs(data[start])) : (start += 1) {}
    var end: usize = data.len;
    while (end > start and isAsciiWs(data[end - 1])) : (end -= 1) {}
    if (start == 0 and end == data.len) return rc.retain(s);
    return tky_str_new(data.ptr + start, end - start);
}

pub export fn tky_str_split(s: TkyVal, sep: TkyVal) callconv(.c) TkyVal {
    const data = strSliceOf(s);
    const sp = strSliceOf(sep);
    if (sp.len == 0) {
        const raw = if (data.len > 0) rc.xcalloc(data.len, @sizeOf(TkyVal), "tky_str_split") else null;
        const elems: ?[*]TkyVal = if (raw) |p| @ptrCast(@alignCast(p)) else null;
        if (elems) |arr| {
            for (data, 0..) |_, i| {
                arr[i] = tky_str_new(data.ptr + i, 1);
            }
        }
        const list = rc.tky_list_new(@intCast(data.len), elems);
        if (elems) |arr| {
            for (0..data.len) |i| rc.release(arr[i]);
            sys.free(arr);
        }
        return list;
    }

    var cap: usize = 8;
    var count: usize = 0;
    var elems: ?[*]TkyVal = @ptrCast(@alignCast(rc.xcalloc(cap, @sizeOf(TkyVal), "tky_str_split")));
    var start: usize = 0;
    var i: usize = 0;

    if (sp.len == 1) {
        const sep_ch = sp[0];
        while (i < data.len) {
            const pos = std.mem.indexOfScalarPos(u8, data, i, sep_ch) orelse break;
            appendSplitPart(&elems, &count, &cap, tky_str_new(data.ptr + start, pos - start));
            i = pos + 1;
            start = i;
        }
    } else {
        while (i + sp.len <= data.len) {
            const pos = std.mem.indexOfPos(u8, data, i, sp) orelse break;
            appendSplitPart(&elems, &count, &cap, tky_str_new(data.ptr + start, pos - start));
            i = pos + sp.len;
            start = i;
        }
    }

    appendSplitPart(&elems, &count, &cap, tky_str_new(data.ptr + start, data.len - start));
    const list = rc.tky_list_new(@intCast(count), elems);
    if (elems) |arr| {
        for (0..count) |j| rc.release(arr[j]);
        sys.free(arr);
    }
    return list;
}

pub export fn tky_str_split_array(s: TkyVal, sep: TkyVal) callconv(.c) TkyVal {
    const data = strSliceOf(s);
    const sp = strSliceOf(sep);
    if (sp.len == 0) {
        const arr_obj = collections.arrAlloc(abi.TKY_OBJ_ARRAY, data.len);
        arr_obj.len = data.len;
        if (arr_obj.data) |dst| {
            for (data, 0..) |_, i| {
                dst[i] = tky_str_new(data.ptr + i, 1);
            }
        }
        return abi.tkyObj(&arr_obj.hdr);
    }

    var cap: usize = 8;
    var count: usize = 0;
    var elems: ?[*]TkyVal = @ptrCast(@alignCast(rc.xcalloc(cap, @sizeOf(TkyVal), "tky_str_split_array")));
    var start: usize = 0;
    var i: usize = 0;

    if (sp.len == 1) {
        const sep_ch = sp[0];
        while (i < data.len) {
            const pos = std.mem.indexOfScalarPos(u8, data, i, sep_ch) orelse break;
            appendSplitPart(&elems, &count, &cap, tky_str_new(data.ptr + start, pos - start));
            i = pos + 1;
            start = i;
        }
    } else {
        while (i + sp.len <= data.len) {
            const pos = std.mem.indexOfPos(u8, data, i, sp) orelse break;
            appendSplitPart(&elems, &count, &cap, tky_str_new(data.ptr + start, pos - start));
            i = pos + sp.len;
            start = i;
        }
    }

    appendSplitPart(&elems, &count, &cap, tky_str_new(data.ptr + start, data.len - start));
    const arr_obj = collections.arrAlloc(abi.TKY_OBJ_ARRAY, count);
    arr_obj.len = count;
    if (elems) |src| {
        if (arr_obj.data) |dst| {
            for (0..count) |j| dst[j] = src[j];
        }
        sys.free(src);
    }
    return abi.tkyObj(&arr_obj.hdr);
}

// ============================================================================
// Comptime Float Helpers (f64 / f32)
// ============================================================================

fn floatToI64Sat(x: f64) i64 {
    if (std.math.isNan(x)) return 0;
    if (x >= 9223372036854775808.0) return std.math.maxInt(i64);
    if (x <= -9223372036854775808.0) return std.math.minInt(i64);
    return @intFromFloat(x);
}

fn floatToU64Sat(x: f64) u64 {
    if (std.math.isNan(x) or x <= 0.0) return 0;
    if (x >= 18446744073709551616.0) return std.math.maxInt(u64);
    return @intFromFloat(x);
}

fn floatToI32Sat(x: f64) i32 {
    if (std.math.isNan(x)) return 0;
    if (x >= 2147483647.0) return std.math.maxInt(i32);
    if (x <= -2147483648.0) return std.math.minInt(i32);
    return @intFromFloat(x);
}

fn floatToU32Sat(x: f64) u32 {
    if (std.math.isNan(x) or x <= 0.0) return 0;
    if (x >= 4294967295.0) return std.math.maxInt(u32);
    return @intFromFloat(x);
}

fn floatMin(comptime T: type, a: T, b: T) T {
    if (std.math.isNan(a) or std.math.isNan(b)) return std.math.nan(T);
    if (a == 0.0 and b == 0.0) {
        const shift = @bitSizeOf(T) - 1;
        return if (((floatToBits(T, a) | floatToBits(T, b)) >> shift) != 0) -0.0 else 0.0;
    }
    return if (a < b) a else b;
}

fn floatMax(comptime T: type, a: T, b: T) T {
    if (std.math.isNan(a) or std.math.isNan(b)) return std.math.nan(T);
    if (a == 0.0 and b == 0.0) {
        const shift = @bitSizeOf(T) - 1;
        return if (((floatToBits(T, a) & floatToBits(T, b)) >> shift) != 0) -0.0 else 0.0;
    }
    return if (a > b) a else b;
}

fn floatToString(comptime T: type, x: T) TkyVal {
    if (std.math.isNan(x)) return tky_str_from_cstr("NaN");
    if (std.math.isInf(x)) return tky_str_from_cstr(if (x < 0.0) "-Infinity" else "Infinity");
    if (x == 0.0) return tky_str_from_cstr(if (isNegZero(T, x)) "-0.0" else "0.0");
    var buf: [64]u8 = undefined;
    if (comptime is_wasm) {
        const out = std.fmt.bufPrint(&buf, "{d}", .{x}) catch return tky_str_new("", 0);
        return tky_str_new(out.ptr, out.len);
    } else {
        const fmt: [*:0]const u8 = if (T == f64) "%.17g" else "%.9g";
        const n = native_c.snprintf(&buf, buf.len, fmt, @as(f64, x));
        const len: usize = if (n > 0) @min(@as(usize, @intCast(n)), buf.len - 1) else 0;
        return tky_str_new(&buf, len);
    }
}

fn floatToJsonString(comptime T: type, x: T) TkyVal {
    if (std.math.isNan(x) or std.math.isInf(x)) return tky_str_from_cstr("null");
    if (x == 0.0) return tky_str_from_cstr("0");
    var buf: [64]u8 = undefined;
    if (comptime is_wasm) {
        const out = std.fmt.bufPrint(&buf, "{d}", .{x}) catch return tky_str_new("", 0);
        return tky_str_new(out.ptr, out.len);
    } else {
        const fmt: [*:0]const u8 = if (T == f64) "%.17g" else "%.9g";
        const n = native_c.snprintf(&buf, buf.len, fmt, @as(f64, x));
        const len: usize = if (n > 0) @min(@as(usize, @intCast(n)), buf.len - 1) else 0;
        return tky_str_new(&buf, len);
    }
}

fn floatParseChecked(comptime T: type, data: [*]const u8, len: usize) ?T {
    const bytes = data[0..len];
    if (len > 0 and std.mem.indexOfScalar(u8, bytes, 0) != null) return null;
    var start: usize = 0;
    while (start < len and isAsciiWs(bytes[start])) : (start += 1) {}
    var end: usize = len;
    while (end > start and isAsciiWs(bytes[end - 1])) : (end -= 1) {}
    if (start == end) return null;
    if (bytes[start] == 0x0b or bytes[start] == 0x0c) return null;

    if (comptime is_wasm) {
        return std.fmt.parseFloat(T, bytes[start..end]) catch null;
    } else {
        const start_ptr: [*:0]const u8 = @ptrCast(data + start);
        const expected_end: [*:0]const u8 = @ptrCast(data + end);
        std.c._errno().* = 0;
        var endptr: [*:0]const u8 = undefined;
        const v: T = if (T == f64) native_c.strtod(start_ptr, &endptr) else native_c.strtof(start_ptr, &endptr);
        if (endptr == start_ptr or endptr != expected_end) return null;
        if (std.c._errno().* == ERANGE and std.math.isInf(v)) return null;
        return v;
    }
}

fn floatParseSimple(comptime T: type, s: TkyVal) T {
    if (comptime is_wasm) {
        const str = abi.tkyValAsString(s) orelse return std.math.nan(T);
        return floatParseChecked(T, str.dataConstPtr(), str.len) orelse std.math.nan(T);
    } else {
        const c_s = tky_str_cstr(s);
        var end: [*:0]const u8 = undefined;
        const v: T = if (T == f64) native_c.strtod(c_s, &end) else native_c.strtof(c_s, &end);
        if (end == c_s or end[0] != 0) return std.math.nan(T);
        return v;
    }
}

// ============================================================================
// Float Conversions, IEEE 754 Math & Formatting Exports (41 symbols)
// ============================================================================

pub export fn tky_f64_to_i64_sat(x: f64) callconv(.c) i64 {
    return floatToI64Sat(x);
}

pub export fn tky_f64_to_u64_sat(x: f64) callconv(.c) u64 {
    return floatToU64Sat(x);
}

pub export fn tky_f64_to_i32_sat(x: f64) callconv(.c) i32 {
    return floatToI32Sat(x);
}

pub export fn tky_f64_to_u32_sat(x: f64) callconv(.c) u32 {
    return floatToU32Sat(x);
}

pub export fn tky_f32_to_i64_sat(x: f32) callconv(.c) i64 {
    return floatToI64Sat(@as(f64, x));
}

pub export fn tky_f32_to_u64_sat(x: f32) callconv(.c) u64 {
    return floatToU64Sat(@as(f64, x));
}

pub export fn tky_f32_to_i32_sat(x: f32) callconv(.c) i32 {
    return floatToI32Sat(@as(f64, x));
}

pub export fn tky_f32_to_u32_sat(x: f32) callconv(.c) u32 {
    return floatToU32Sat(@as(f64, x));
}

pub export fn tky_f64_floor(x: f64) callconv(.c) f64 {
    return @floor(x);
}

pub export fn tky_f64_ceil(x: f64) callconv(.c) f64 {
    return @ceil(x);
}

pub export fn tky_f64_round(x: f64) callconv(.c) f64 {
    return @round(x);
}

pub export fn tky_f64_trunc(x: f64) callconv(.c) f64 {
    return @trunc(x);
}

pub export fn tky_f64_abs(x: f64) callconv(.c) f64 {
    return @abs(x);
}

pub export fn tky_f64_sqrt(x: f64) callconv(.c) f64 {
    return @sqrt(x);
}

pub export fn tky_f64_min(a: f64, b: f64) callconv(.c) f64 {
    return floatMin(f64, a, b);
}

pub export fn tky_f64_max(a: f64, b: f64) callconv(.c) f64 {
    return floatMax(f64, a, b);
}

pub export fn tky_f64_is_nan(x: f64) callconv(.c) bool {
    return std.math.isNan(x);
}

pub export fn tky_f64_is_inf(x: f64) callconv(.c) bool {
    return std.math.isInf(x);
}

pub export fn tky_f64_is_finite(x: f64) callconv(.c) bool {
    return std.math.isFinite(x);
}

pub export fn tky_f32_floor(x: f32) callconv(.c) f32 {
    return @floor(x);
}

pub export fn tky_f32_ceil(x: f32) callconv(.c) f32 {
    return @ceil(x);
}

pub export fn tky_f32_round(x: f32) callconv(.c) f32 {
    return @round(x);
}

pub export fn tky_f32_trunc(x: f32) callconv(.c) f32 {
    return @trunc(x);
}

pub export fn tky_f32_abs(x: f32) callconv(.c) f32 {
    return @abs(x);
}

pub export fn tky_f32_sqrt(x: f32) callconv(.c) f32 {
    return @sqrt(x);
}

pub export fn tky_f32_min(a: f32, b: f32) callconv(.c) f32 {
    return floatMin(f32, a, b);
}

pub export fn tky_f32_max(a: f32, b: f32) callconv(.c) f32 {
    return floatMax(f32, a, b);
}

pub export fn tky_f32_is_nan(x: f32) callconv(.c) bool {
    return std.math.isNan(x);
}

pub export fn tky_f32_is_inf(x: f32) callconv(.c) bool {
    return std.math.isInf(x);
}

pub export fn tky_f32_is_finite(x: f32) callconv(.c) bool {
    return std.math.isFinite(x);
}

pub export fn tky_u64_to_string(x: u64) callconv(.c) TkyVal {
    var buf: [32]u8 = undefined;
    const formatted = std.fmt.bufPrint(&buf, "{d}", .{x}) catch "";
    return tky_str_new(formatted.ptr, formatted.len);
}

pub export fn tky_f64_to_string(x: f64) callconv(.c) TkyVal {
    return floatToString(f64, x);
}

pub export fn tky_f64_to_json_string(x: f64) callconv(.c) TkyVal {
    return floatToJsonString(f64, x);
}

pub export fn tky_f64_parse(s: TkyVal) callconv(.c) f64 {
    return floatParseSimple(f64, s);
}

pub export fn tky_f64_parse_opt(s: TkyVal) callconv(.c) TkyVal {
    const str = abi.tkyValAsString(s) orelse return rc.tky_option_none();
    const val = floatParseChecked(f64, str.dataConstPtr(), str.len) orelse return rc.tky_option_none();
    return rc.tky_option_some(abi.tkyF64(val));
}

pub export fn tky_f64_unsafe_parse(s: TkyVal) callconv(.c) f64 {
    const str = abi.tkyValAsString(s) orelse rc.tky_parse_trap("F64", "", 0);
    return floatParseChecked(f64, str.dataConstPtr(), str.len) orelse
        rc.tky_parse_trap("F64", @ptrCast(str.dataConstPtr()), str.len);
}

pub export fn tky_f32_to_string(x: f32) callconv(.c) TkyVal {
    return floatToString(f32, x);
}

pub export fn tky_f32_to_json_string(x: f32) callconv(.c) TkyVal {
    return floatToJsonString(f32, x);
}

pub export fn tky_f32_parse(s: TkyVal) callconv(.c) f32 {
    return floatParseSimple(f32, s);
}

pub export fn tky_f32_parse_opt(s: TkyVal) callconv(.c) TkyVal {
    const str = abi.tkyValAsString(s) orelse return rc.tky_option_none();
    const val = floatParseChecked(f32, str.dataConstPtr(), str.len) orelse return rc.tky_option_none();
    return rc.tky_option_some(abi.tkyF32(val));
}

pub export fn tky_f32_unsafe_parse(s: TkyVal) callconv(.c) f32 {
    const str = abi.tkyValAsString(s) orelse rc.tky_parse_trap("F32", "", 0);
    return floatParseChecked(f32, str.dataConstPtr(), str.len) orelse
        rc.tky_parse_trap("F32", @ptrCast(str.dataConstPtr()), str.len);
}
