// Freestanding wasm32 allocator and minimal C memory/string shims.
// Single-threaded, linear-memory backed via @wasmMemoryGrow.

const std = @import("std");
const abi = @import("abi.zig");
const wasi = @import("wasi.zig");

const PAGE_BYTES: usize = 65536;
const NUM_BUCKETS: usize = 20; // 32 .. 16 MiB
const MIN_CLASS_SHIFT: u5 = 5; // 32 bytes

const BlockHdr = extern struct {
    alloc_base: usize,
    total_size: usize,
    usable_size: usize,
    bucket: u32, // 0..NUM_BUCKETS-1 for pooled, 0xFFFF_FFFF for large direct
};

const FreeNode = extern struct {
    next: ?*FreeNode,
};

var g_buckets: [NUM_BUCKETS]?*FreeNode = @splat(null);
var g_large_free: ?*BlockHdr = null;
var g_brk_cur: usize = 0;
var g_brk_end: usize = 0;

fn growPages(need_bytes: usize) bool {
    const pages = (need_bytes + PAGE_BYTES - 1) / PAGE_BYTES;
    const prev = @wasmMemoryGrow(0, pages);
    if (prev < 0) return false;
    const start: usize = @intCast(prev * @as(isize, PAGE_BYTES));
    if (g_brk_cur == g_brk_end or g_brk_cur == 0) {
        g_brk_cur = start;
        g_brk_end = start + pages * PAGE_BYTES;
    } else if (start == g_brk_end) {
        g_brk_end += pages * PAGE_BYTES;
    } else {
        g_brk_cur = start;
        g_brk_end = start + pages * PAGE_BYTES;
    }
    return true;
}

fn brkAlloc(size: usize, align_req: usize) ?usize {
    const mask = align_req - 1;
    var aligned = (g_brk_cur + mask) & ~mask;
    if (aligned + size > g_brk_end) {
        const need = (size + align_req) + PAGE_BYTES;
        if (!growPages(need)) return null;
        aligned = (g_brk_cur + mask) & ~mask;
        if (aligned + size > g_brk_end) return null;
    }
    g_brk_cur = aligned + size;
    return aligned;
}

inline fn sizeToBucket(size: usize) u32 {
    const min_cap: usize = @as(usize, 1) << MIN_CLASS_SHIFT;
    if (size <= min_cap) return 0;
    const b: u32 = @intCast((@bitSizeOf(usize) - @clz(size - 1)) - MIN_CLASS_SHIFT);
    return if (b < NUM_BUCKETS) b else 0xFFFF_FFFF;
}

fn bucketCap(b: u32) usize {
    return @as(usize, 1) << @intCast(MIN_CLASS_SHIFT + b);
}

pub fn wMallocAligned(size: usize, align_req: usize) ?*anyopaque {
    const eff_size = if (size == 0) 1 else size;
    const eff_align: usize = if (align_req < 16) 16 else align_req;
    const hdr_size = @sizeOf(BlockHdr);

    if (eff_align <= 16) {
        const b = sizeToBucket(eff_size);
        if (b < NUM_BUCKETS) {
            if (g_buckets[b]) |node| {
                g_buckets[b] = node.next;
                const ret_addr = @intFromPtr(node);
                const hdr: *BlockHdr = @ptrFromInt(ret_addr - hdr_size);
                hdr.usable_size = bucketCap(b);
                hdr.bucket = b;
                return @ptrFromInt(ret_addr);
            }
            const cap = bucketCap(b);
            const total = hdr_size + cap;
            const base = brkAlloc(total, 16) orelse return null;
            const hdr: *BlockHdr = @ptrFromInt(base);
            hdr.* = .{
                .alloc_base = base,
                .total_size = total,
                .usable_size = cap,
                .bucket = b,
            };
            return @ptrFromInt(base + hdr_size);
        }
    }

    // Large or over-aligned (>16B, e.g. 64B SIMD slab) allocation: reuse matching free node or bump.
    var prev_ptr: *?*BlockHdr = &g_large_free;
    var cur = g_large_free;
    while (cur) |node| {
        const ret_addr = node.alloc_base;
        const next_opt: ?*BlockHdr = if (node.total_size == 0) null else @ptrFromInt(node.total_size);
        if (node.usable_size >= eff_size and (ret_addr & (eff_align - 1)) == 0) {
            prev_ptr.* = next_opt;
            node.bucket = 0xFFFF_FFFF;
            node.total_size = node.usable_size + hdr_size;
            return @ptrFromInt(ret_addr);
        }
        prev_ptr = @ptrCast(&node.total_size);
        cur = next_opt;
    }

    const total = eff_size + hdr_size + eff_align;
    const raw_base = brkAlloc(total, 16) orelse return null;
    const ret_addr = (raw_base + hdr_size + eff_align - 1) & ~(eff_align - 1);
    const hdr: *BlockHdr = @ptrFromInt(ret_addr - hdr_size);
    hdr.* = .{
        .alloc_base = ret_addr,
        .total_size = total,
        .usable_size = eff_size,
        .bucket = 0xFFFF_FFFF,
    };
    return @ptrFromInt(ret_addr);
}

pub fn wMalloc(size: usize) ?*anyopaque {
    return wMallocAligned(size, 16);
}

pub fn wCalloc(count: usize, elem_size: usize) ?*anyopaque {
    const total = std.math.mul(usize, count, elem_size) catch return null;
    const eff = if (total == 0) 1 else total;
    const ptr = wMallocAligned(eff, 16) orelse return null;
    const bytes: [*]u8 = @ptrCast(ptr);
    @memset(bytes[0..eff], 0);
    return ptr;
}

pub fn wFree(ptr_opt: ?*anyopaque) void {
    const ptr = ptr_opt orelse return;
    const ret_addr = @intFromPtr(ptr);
    const hdr: *BlockHdr = @ptrFromInt(ret_addr - @sizeOf(BlockHdr));
    if (hdr.bucket < NUM_BUCKETS) {
        const node: *FreeNode = @ptrFromInt(ret_addr);
        node.next = g_buckets[hdr.bucket];
        g_buckets[hdr.bucket] = node;
    } else {
        // Store intrusive next pointer in total_size while in g_large_free.
        hdr.alloc_base = ret_addr;
        hdr.total_size = if (g_large_free) |h| @intFromPtr(h) else 0;
        g_large_free = hdr;
    }
}

pub fn wRealloc(ptr_opt: ?*anyopaque, new_size: usize) ?*anyopaque {
    const ptr = ptr_opt orelse return wMallocAligned(new_size, 16);
    if (new_size == 0) {
        wFree(ptr);
        return null;
    }
    const ret_addr = @intFromPtr(ptr);
    const hdr: *BlockHdr = @ptrFromInt(ret_addr - @sizeOf(BlockHdr));
    if (hdr.usable_size >= new_size) return ptr;
    const next = wMallocAligned(new_size, 16) orelse return null;
    const dst: [*]u8 = @ptrCast(next);
    const src: [*]const u8 = @ptrCast(ptr);
    @memcpy(dst[0..hdr.usable_size], src[0..hdr.usable_size]);
    wFree(ptr);
    return next;
}

pub fn wPosixMemalign(memptr: *?*anyopaque, alignment: usize, size: usize) c_int {
    const ptr = wMallocAligned(size, alignment) orelse return 12; // ENOMEM
    memptr.* = ptr;
    return 0;
}

extern fn tky_wasm_stderr_write(ptr: [*]const u8, len: usize) callconv(.c) void;

pub fn wWrite(fd: i32, buf: [*]const u8, len: usize) isize {
    return wasi.writeAll(fd, buf[0..len]);
}

pub fn wAbort() noreturn {
    const msg = "tky_rt_wasm32: abort\n";
    tky_wasm_stderr_write(msg.ptr, msg.len);
    @trap();
}

fn fmtDecU64(out: *[24]u8, val: u64) []const u8 {
    var tmp: [24]u8 = undefined;
    var n: usize = 0;
    var v = val;
    if (v == 0) {
        out[0] = '0';
        return out[0..1];
    }
    while (v != 0) {
        tmp[n] = @intCast('0' + (v % 10));
        v /= 10;
        n += 1;
    }
    var i: usize = 0;
    while (i < n) : (i += 1) {
        out[i] = tmp[n - 1 - i];
    }
    return out[0..n];
}

fn fmtDecI64(out: *[24]u8, val: i64) []const u8 {
    if (val >= 0) return fmtDecU64(out, @intCast(val));
    var tmp: [24]u8 = undefined;
    const mag: u64 = @as(u64, 0) -% @as(u64, @bitCast(val));
    const digits = fmtDecU64(&tmp, mag);
    out[0] = '-';
    @memcpy(out[1 .. 1 + digits.len], digits);
    return out[0 .. 1 + digits.len];
}

pub fn stderrPrint(comptime fmt: []const u8, args: anytype) void {
    const field_names = @typeInfo(@TypeOf(args)).@"struct".field_names;
    comptime var pos: usize = 0;
    comptime var arg_i: usize = 0;
    inline while (pos < fmt.len) {
        const next_brace = comptime std.mem.indexOfScalarPos(u8, fmt, pos, '{') orelse fmt.len;
        if (next_brace > pos) {
            const lit = fmt[pos..next_brace];
            tky_wasm_stderr_write(lit.ptr, lit.len);
        }
        if (next_brace == fmt.len) break;
        const close_brace = comptime std.mem.indexOfScalarPos(u8, fmt, next_brace, '}') orelse @compileError("unclosed format brace");
        const spec = fmt[next_brace + 1 .. close_brace];
        if (arg_i < field_names.len) {
            const val = @field(args, field_names[arg_i]);
            if (comptime std.mem.eql(u8, spec, "s")) {
                const s: []const u8 = switch (@typeInfo(@TypeOf(val))) {
                    .pointer => |pi| if (pi.size == .many and pi.sentinel() == 0) std.mem.span(val) else val,
                    else => val,
                };
                if (s.len > 0) tky_wasm_stderr_write(s.ptr, s.len);
            } else if (comptime std.mem.eql(u8, spec, "d")) {
                var numbuf: [24]u8 = undefined;
                const s = switch (@typeInfo(@TypeOf(val))) {
                    .int => |info| if (info.signedness == .signed) fmtDecI64(&numbuf, @intCast(val)) else fmtDecU64(&numbuf, @intCast(val)),
                    .comptime_int => if (val < 0) fmtDecI64(&numbuf, @intCast(val)) else fmtDecU64(&numbuf, @intCast(val)),
                    else => @compileError("unsupported {d} arg type"),
                };
                tky_wasm_stderr_write(s.ptr, s.len);
            } else {
                @compileError("unsupported wasm stderrPrint specifier");
            }
            arg_i += 1;
        }
        pos = close_brace + 1;
    }
}

pub fn wExit(code: i32) noreturn {
    wasi.proc_exit(@bitCast(code));
}

pub fn wStrlen(s: [*:0]const u8) usize {
    var i: usize = 0;
    while (s[i] != 0) : (i += 1) {}
    return i;
}

pub fn wStrtoll(s: [*:0]const u8) i64 {
    var i: usize = 0;
    while (s[i] == ' ' or s[i] == '\t' or s[i] == '\n' or s[i] == '\r') : (i += 1) {}
    var neg = false;
    if (s[i] == '-') {
        neg = true;
        i += 1;
    } else if (s[i] == '+') {
        i += 1;
    }
    var acc: u64 = 0;
    while (s[i] >= '0' and s[i] <= '9') : (i += 1) {
        acc = acc *% 10 +% (s[i] - '0');
    }
    return if (neg) -@as(i64, @bitCast(acc)) else @bitCast(acc);
}

// Export C-named allocator and memory primitives required by LLVM/Zig lowered code.
pub export fn malloc(size: usize) callconv(.c) ?*anyopaque {
    return wMalloc(size);
}
pub export fn calloc(count: usize, elem_size: usize) callconv(.c) ?*anyopaque {
    return wCalloc(count, elem_size);
}
pub export fn realloc(ptr: ?*anyopaque, size: usize) callconv(.c) ?*anyopaque {
    return wRealloc(ptr, size);
}
pub export fn free(ptr: ?*anyopaque) callconv(.c) void {
    wFree(ptr);
}
pub export fn posix_memalign(memptr: *?*anyopaque, alignment: usize, size: usize) callconv(.c) c_int {
    return wPosixMemalign(memptr, alignment, size);
}
pub export fn abort() callconv(.c) noreturn {
    wAbort();
}
pub export fn strlen(s: [*:0]const u8) callconv(.c) usize {
    return wStrlen(s);
}
pub export fn memcpy(dst: [*]u8, src: [*]const u8, n: usize) callconv(.c) [*]u8 {
    for (0..n) |i| dst[i] = src[i];
    return dst;
}
pub export fn memmove(dst: [*]u8, src: [*]const u8, n: usize) callconv(.c) [*]u8 {
    if (@intFromPtr(dst) < @intFromPtr(src)) {
        for (0..n) |i| dst[i] = src[i];
    } else if (@intFromPtr(dst) > @intFromPtr(src)) {
        var i: usize = n;
        while (i > 0) {
            i -= 1;
            dst[i] = src[i];
        }
    }
    return dst;
}
pub export fn memset(dst: [*]u8, c: c_int, n: usize) callconv(.c) [*]u8 {
    const b: u8 = @truncate(@as(u32, @bitCast(c)));
    for (0..n) |i| dst[i] = b;
    return dst;
}
pub export fn memcmp(a: [*]const u8, b: [*]const u8, n: usize) callconv(.c) c_int {
    for (0..n) |i| {
        if (a[i] != b[i]) return @as(c_int, a[i]) - @as(c_int, b[i]);
    }
    return 0;
}
pub export fn write(fd: c_int, buf: [*]const u8, len: usize) callconv(.c) i64 {
    return @intCast(wasi.writeAll(fd, buf[0..len]));
}
// Minimal snprintf supporting the leak-report format emitted by llvm_runtime.tky
// ("tky_rt: Perceus leak: %lld live allocation(s)\n") and general %d/%ld/%lld/%s.
pub export fn snprintf(buf: [*]u8, size: usize, fmt: [*:0]const u8, ...) callconv(.c) c_int {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    var fi: usize = 0;
    var bi: usize = 0;
    while (fmt[fi] != 0) : (fi += 1) {
        if (fmt[fi] == '%' and fmt[fi + 1] != 0) {
            fi += 1;
            var is_long = false;
            var is_llong = false;
            if (fmt[fi] == 'l') {
                is_long = true;
                fi += 1;
                if (fmt[fi] == 'l') {
                    is_llong = true;
                    fi += 1;
                }
            }
            const ch = fmt[fi];
            if (ch == 'd' or ch == 'i') {
                const v: i64 = if (is_llong) @cVaArg(&ap, i64) else if (is_long) @as(i64, @cVaArg(&ap, c_long)) else @as(i64, @cVaArg(&ap, c_int));
                var numbuf: [24]u8 = undefined;
                const s = fmtDecI64(&numbuf, v);
                for (s) |b| {
                    if (bi + 1 < size) buf[bi] = b;
                    bi += 1;
                }
            } else if (ch == 'u') {
                const v: u64 = if (is_llong) @cVaArg(&ap, u64) else if (is_long) @as(u64, @cVaArg(&ap, c_ulong)) else @as(u64, @cVaArg(&ap, c_uint));
                var numbuf: [24]u8 = undefined;
                const s = fmtDecU64(&numbuf, v);
                for (s) |b| {
                    if (bi + 1 < size) buf[bi] = b;
                    bi += 1;
                }
            } else if (ch == 's') {
                const s: [*:0]const u8 = @cVaArg(&ap, [*:0]const u8);
                var si: usize = 0;
                while (s[si] != 0) : (si += 1) {
                    if (bi + 1 < size) buf[bi] = s[si];
                    bi += 1;
                }
            } else if (ch == '%') {
                if (bi + 1 < size) buf[bi] = '%';
                bi += 1;
            }
        } else {
            if (bi + 1 < size) buf[bi] = fmt[fi];
            bi += 1;
        }
    }
    if (size > 0) {
        buf[@min(bi, size - 1)] = 0;
    }
    return @intCast(bi);
}

// Bit-exact IEEE-754 fmaf via exact f64 product + TwoSum round-to-odd narrowing.
pub export fn fmaf(a: f32, b: f32, c: f32) callconv(.c) f32 {
    const p: f64 = @as(f64, a) * @as(f64, b);
    const cd: f64 = @as(f64, c);
    const s: f64 = p + cd;
    if (!std.math.isFinite(s)) return @floatCast(s);
    const bb: f64 = s - p;
    const err: f64 = (p - (s - bb)) + (cd - bb);
    if (err == 0.0) return @floatCast(s);
    const bits: u64 = @bitCast(s);
    const low: u64 = bits & 0x1fffffff;
    if (low == 0x10000000) {
        const adj: u64 = if ((err > 0.0) == (s > 0.0)) bits + 1 else bits - 1;
        return @floatCast(@as(f64, @bitCast(adj)));
    }
    return @floatCast(s);
}

pub export fn fma(a: f64, b: f64, c: f64) callconv(.c) f64 {
    return a * b + c;
}

pub export fn round(x: f64) callconv(.c) f64 {
    return abi.roundF64Impl(x);
}

pub export fn roundf(x: f32) callconv(.c) f32 {
    return abi.roundF32Impl(x);
}

// Freestanding wasm32 compiler-rt i128 shift helpers (exact (i32 sret, i64 lo, i64 hi, i32 shift) ABI).

pub export fn __ashlti3(out: *[2]u64, lo: u64, hi: u64, shift: i32) callconv(.c) void {
    const b: u32 = @bitCast(shift);
    if (b == 0) {
        out[0] = lo;
        out[1] = hi;
    } else if (b < 64) {
        const s: u6 = @intCast(b);
        const rs: u6 = @intCast(64 - b);
        out[0] = lo << s;
        out[1] = (hi << s) | (lo >> rs);
    } else if (b < 128) {
        const s: u6 = @intCast(b - 64);
        out[0] = 0;
        out[1] = lo << s;
    } else {
        out[0] = 0;
        out[1] = 0;
    }
}

pub export fn __lshrti3(out: *[2]u64, lo: u64, hi: u64, shift: i32) callconv(.c) void {
    const b: u32 = @bitCast(shift);
    if (b == 0) {
        out[0] = lo;
        out[1] = hi;
    } else if (b < 64) {
        const s: u6 = @intCast(b);
        const rs: u6 = @intCast(64 - b);
        out[0] = (lo >> s) | (hi << rs);
        out[1] = hi >> s;
    } else if (b < 128) {
        const s: u6 = @intCast(b - 64);
        out[0] = hi >> s;
        out[1] = 0;
    } else {
        out[0] = 0;
        out[1] = 0;
    }
}

pub export fn __ashrti3(out: *[2]u64, lo: u64, hi: u64, shift: i32) callconv(.c) void {
    const b: u32 = @bitCast(shift);
    const shi: i64 = @bitCast(hi);
    if (b == 0) {
        out[0] = lo;
        out[1] = hi;
    } else if (b < 64) {
        const s: u6 = @intCast(b);
        const rs: u6 = @intCast(64 - b);
        out[0] = (lo >> s) | (hi << rs);
        out[1] = @bitCast(shi >> s);
    } else if (b < 128) {
        const s: u6 = @intCast(b - 64);
        out[0] = @bitCast(shi >> s);
        out[1] = @bitCast(shi >> 63);
    } else {
        const sign: u64 = @bitCast(shi >> 63);
        out[0] = sign;
        out[1] = sign;
    }
}

pub export fn __multi3(out: *[2]u64, a_lo: u64, a_hi: u64, b_lo: u64, b_hi: u64) callconv(.c) void {
    out.* = abi.mul128Limbs(a_lo, a_hi, b_lo, b_hi);
}

pub export fn __udivti3(out: *[2]u64, a_lo: u64, a_hi: u64, b_lo: u64, b_hi: u64) callconv(.c) void {
    out.* = abi.udivmod128Limbs(a_lo, a_hi, b_lo, b_hi).q;
}

pub export fn __umodti3(out: *[2]u64, a_lo: u64, a_hi: u64, b_lo: u64, b_hi: u64) callconv(.c) void {
    out.* = abi.udivmod128Limbs(a_lo, a_hi, b_lo, b_hi).r;
}

pub export fn __divti3(out: *[2]u64, a_lo: u64, a_hi: u64, b_lo: u64, b_hi: u64) callconv(.c) void {
    out.* = abi.sdivmod128Limbs(a_lo, a_hi, b_lo, b_hi).q;
}

pub export fn __modti3(out: *[2]u64, a_lo: u64, a_hi: u64, b_lo: u64, b_hi: u64) callconv(.c) void {
    out.* = abi.sdivmod128Limbs(a_lo, a_hi, b_lo, b_hi).r;
}

pub fn strtoll(s: [*:0]const u8, _: ?*[*:0]u8, _: c_int) c_longlong {
    return @intCast(wStrtoll(s));
}

pub fn qsort(
    base: *anyopaque,
    nmemb: usize,
    size: usize,
    compar: *const fn (*const anyopaque, *const anyopaque) callconv(.c) c_int,
) void {
    if (nmemb <= 1 or size == 0) return;
    const bytes: [*]u8 = @ptrCast(base);
    var tmp_stack: [64]u8 = undefined;
    var tmp_heap: ?[*]u8 = null;
    const tmp: [*]u8 = if (size <= tmp_stack.len) &tmp_stack else blk: {
        const p = wMalloc(size) orelse wAbort();
        tmp_heap = @ptrCast(p);
        break :blk @ptrCast(p);
    };
    defer if (tmp_heap) |p| wFree(@ptrCast(p));
    var i: usize = 1;
    while (i < nmemb) : (i += 1) {
        @memcpy(tmp[0..size], bytes[i * size .. (i + 1) * size]);
        var j: usize = i;
        while (j > 0 and compar(@ptrCast(bytes + (j - 1) * size), @ptrCast(tmp)) > 0) : (j -= 1) {
            @memcpy(bytes[j * size .. (j + 1) * size], bytes[(j - 1) * size .. j * size]);
        }
        @memcpy(bytes[j * size .. (j + 1) * size], tmp[0..size]);
    }
}
