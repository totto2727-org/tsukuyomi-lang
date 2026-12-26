const std = @import("std");
const builtin = @import("builtin");
const abi = @import("abi.zig");
const rc = @import("rc.zig");
const fiber = @import("fiber.zig");
const buffer = @import("buffer.zig");
const collections = @import("collections.zig");
const string = @import("string.zig");
const os = @import("os.zig");

const c = std.c;

// Serializes tests that assert exact process-wide live allocation deltas or exit code.
var g_rt_test_mu: c.pthread_mutex_t = c.PTHREAD_MUTEX_INITIALIZER;

extern "c" fn mkdtemp(template: [*:0]u8) ?[*:0]u8;
extern "c" fn fopen(path: [*:0]const u8, mode: [*:0]const u8) ?*anyopaque;
extern "c" fn fclose(stream: *anyopaque) c_int;
extern "c" fn fread(ptr: [*]u8, size: usize, nmemb: usize, stream: *anyopaque) usize;
extern "c" fn fwrite(ptr: [*]const u8, size: usize, nmemb: usize, stream: *anyopaque) usize;
extern "c" fn fseek(stream: *anyopaque, offset: c_long, whence: c_int) c_int;
extern "c" fn ftell(stream: *anyopaque) c_long;
extern "c" fn symlink(target: [*:0]const u8, linkpath: [*:0]const u8) c_int;
extern "c" fn getpid() c.pid_t;

fn bufPrintZ(buf: []u8, comptime fmt: []const u8, args: anytype) ![:0]u8 {
    if (buf.len == 0) return error.NoSpaceLeft;
    const s = try std.fmt.bufPrint(buf[0 .. buf.len - 1], fmt, args);
    buf[s.len] = 0;
    return buf[0..s.len :0];
}

fn makeTmpDir(buf: *[256]u8, tag: []const u8) ![:0]const u8 {
    const printed = try bufPrintZ(buf, "/tmp/tky_rt_zig_{s}_XXXXXX", .{tag});
    const res = mkdtemp(printed.ptr) orelse return error.MkdtempFailed;
    return std.mem.span(res);
}

fn writeRawFile(path: [*:0]const u8, bytes: []const u8) !void {
    const fp = fopen(path, "wb") orelse return error.OpenFailed;
    defer _ = fclose(fp);
    if (bytes.len > 0) {
        if (fwrite(bytes.ptr, 1, bytes.len, fp) != bytes.len) return error.WriteFailed;
    }
}

fn readRawFile(allocator: std.mem.Allocator, path: [*:0]const u8) ![]u8 {
    const fp = fopen(path, "rb") orelse return error.OpenFailed;
    defer _ = fclose(fp);
    if (fseek(fp, 0, 2) != 0) return error.SeekFailed;
    const sz = ftell(fp);
    if (sz < 0) return error.SeekFailed;
    if (fseek(fp, 0, 0) != 0) return error.SeekFailed;
    const out = try allocator.alloc(u8, @intCast(sz));
    if (sz > 0) {
        const nr = fread(out.ptr, 1, @intCast(sz), fp);
        if (nr != @as(usize, @intCast(sz))) {
            allocator.free(out);
            return error.ReadFailed;
        }
    }
    return out;
}

fn strEqBytes(v: abi.TkyVal, expected: []const u8) bool {
    const n = string.tky_str_len_i64(v);
    if (n != @as(i64, @intCast(expected.len))) return false;
    for (expected, 0..) |b, i| {
        if (string.tky_str_byte_at(v, @intCast(i)) != @as(i64, b)) return false;
    }
    return true;
}

fn fixtureDigest(fd: c_int, hash: [*]u8, total: *u64) callconv(.c) bool {
    var st: os.FsStat = undefined;
    if (os.fstatFd(fd, &st) != 0) return false;
    total.* = @intCast(st.size);
    @memset(hash[0..32], 0xab);
    return true;
}

fn cstrSpan(ptr: [*:0]const u8) []const u8 {
    return std.mem.span(ptr);
}

fn fileIno(path: [*:0]const u8) !u64 {
    var st: os.FsStat = undefined;
    if (os.statPath(path, &st) != 0) return error.StatFailed;
    return @intCast(st.ino);
}

fn fileMode(path: [*:0]const u8) !u32 {
    var st: os.FsStat = undefined;
    if (os.statPath(path, &st) != 0) return error.StatFailed;
    return @intCast(st.mode & 0o777);
}

fn pathExists(path: [*:0]const u8) bool {
    var st: os.FsStat = undefined;
    return os.lstatPath(path, &st) == 0;
}

fn cleanupDir(dir: [:0]const u8) void {
    const dv = string.tky_str_new(dir.ptr, dir.len);
    var out: abi.TkyOutcome = .{};
    _ = os.tky_fs_remove_all(dv, &out);
    rc.release(out.value);
    rc.release(dv);
}

// ============================================================================
// Migrated from tests/runtime_boundaries.c
// ============================================================================
test "runtime_boundaries: slab shared init, fs root identity, >16MiB buf, split, x86_64 stack" {
    _ = c.pthread_mutex_lock(&g_rt_test_mu);
    defer _ = c.pthread_mutex_unlock(&g_rt_test_mu);

    const base = rc.tky_live_allocations();

    const slab = buffer.tky_slab_from_i64_slice(null, 1);
    const hdr = slab.payload.obj.?;
    try std.testing.expectEqual(abi.SHARED_ATOMIC, abi.objMeta(hdr).shared);
    try std.testing.expect(rc.isUniqueObj(hdr));
    const retained = rc.retain(slab);
    try std.testing.expect(!rc.isUniqueObj(hdr));
    rc.release(retained);
    rc.release(slab);

    var root: os.FsStat = std.mem.zeroes(os.FsStat);
    root.dev = 1;
    root.ino = 2;
    var alias = root;
    try std.testing.expect(os.fsIsRoot(&alias, &root));
    alias.dev += 1;
    try std.testing.expect(!os.fsIsRoot(&alias, &root));
    alias = root;
    alias.ino += 1;
    try std.testing.expect(!os.fsIsRoot(&alias, &root));

    const big_len: usize = 16777217;
    const bytes = try std.testing.allocator.alloc(u8, big_len);
    defer std.testing.allocator.free(bytes);
    @memset(bytes, 0);
    bytes[big_len - 1] = 42;
    const buf = buffer.tky_mut_buf_from_raw(bytes.ptr, big_len);
    const b: *abi.TkyBuf = @ptrCast(@alignCast(buf.payload.obj.?));
    try std.testing.expectEqual(big_len, b.len);
    try std.testing.expect(std.mem.eql(u8, b.data.?[0..big_len], bytes));
    rc.release(buf);

    const s = string.tky_str_from_cstr("a::b::c::d::e::f::g::h::i::j");
    const sep = string.tky_str_from_cstr("::");
    const parts = string.tky_str_split(s, sep);
    try std.testing.expectEqual(@as(i64, 10), rc.tky_list_len(parts));
    const last = rc.tky_list_get(parts, 9);
    try std.testing.expectEqualStrings("j", cstrSpan(string.tky_str_cstr(last)));
    rc.release(last);
    rc.release(parts);
    rc.release(sep);
    rc.release(s);

    if (builtin.target.cpu.arch == .x86_64) {
        const f = fiber.createFiberForTest(true);
        try std.testing.expectEqual(@as(u64, 0), fiber.fiberStackPtr(f) % 16);
        fiber.fiberUnrefForTest(f);
        fiber.fiberUnrefForTest(f);
    }

    try std.testing.expectEqual(base, rc.tky_live_allocations());
}

// ============================================================================
// Migrated from tests/collections_cow.rs
// ============================================================================
test "collections_cow: perceus rc==1 in-place reuse and shared persistence zero leaks" {
    _ = c.pthread_mutex_lock(&g_rt_test_mu);
    defer _ = c.pthread_mutex_unlock(&g_rt_test_mu);

    const base_allocs = rc.tky_live_allocations();

    // 1. Array
    const c0 = rc.tky_cow_reuses();
    const a0 = collections.tky_array_empty();
    const p0 = a0.payload.obj;
    const a1 = collections.tky_array_push(a0, abi.tkyInt(10));
    try std.testing.expectEqual(p0, a1.payload.obj);
    rc.release(a0);
    const a2 = collections.tky_array_push(a1, abi.tkyInt(20));
    try std.testing.expectEqual(p0, a2.payload.obj);
    rc.release(a1);
    const a3 = collections.tky_array_set(a2, 0, abi.tkyInt(99));
    try std.testing.expectEqual(p0, a3.payload.obj);
    rc.release(a2);
    try std.testing.expect(rc.tky_cow_reuses() >= c0 + 3);

    const shared = rc.retain(a3);
    const a4 = collections.tky_array_push(a3, abi.tkyInt(30));
    try std.testing.expect(a4.payload.obj != a3.payload.obj);
    try std.testing.expectEqual(@as(i64, 2), collections.tky_array_len(a3));
    try std.testing.expectEqual(@as(i64, 3), collections.tky_array_len(a4));
    const e0 = collections.tky_array_get(a3, 0);
    try std.testing.expectEqual(@as(i64, 99), e0.payload.i64_val);
    rc.release(e0);
    rc.release(a4);
    rc.release(shared);
    rc.release(a3);

    // 2. Map
    const cm0 = rc.tky_cow_reuses();
    const k1 = string.tky_str_from_cstr("alpha");
    const k2 = string.tky_str_from_cstr("beta");
    const m0 = collections.tky_imap_empty();
    const mp0 = m0.payload.obj;
    const m1 = collections.tky_imap_set(m0, k1, abi.tkyInt(1));
    try std.testing.expectEqual(mp0, m1.payload.obj);
    rc.release(m0);
    const m2 = collections.tky_imap_set(m1, k2, abi.tkyInt(2));
    try std.testing.expectEqual(mp0, m2.payload.obj);
    rc.release(m1);
    const m_shared = rc.retain(m2);
    const m3 = collections.tky_imap_remove(m2, k1);
    try std.testing.expect(m3.payload.obj != m2.payload.obj);
    try std.testing.expect(collections.tky_imap_has(m2, k1));
    try std.testing.expect(!collections.tky_imap_has(m3, k1));
    try std.testing.expectEqual(@as(i64, 2), collections.tky_imap_len(m2));
    try std.testing.expectEqual(@as(i64, 1), collections.tky_imap_len(m3));
    rc.release(m3);
    rc.release(m_shared);
    const m4 = collections.tky_imap_remove(m2, k2);
    try std.testing.expectEqual(mp0, m4.payload.obj);
    rc.release(m2);
    rc.release(m4);
    try std.testing.expect(rc.tky_cow_reuses() >= cm0 + 3);
    rc.release(k1);
    rc.release(k2);

    // 3. Set
    const cs0 = rc.tky_cow_reuses();
    const s0 = collections.tky_set_empty();
    const sp0 = s0.payload.obj;
    const s1 = collections.tky_set_add(s0, abi.tkyInt(7));
    try std.testing.expectEqual(sp0, s1.payload.obj);
    rc.release(s0);
    const s2 = collections.tky_set_add(s1, abi.tkyInt(8));
    try std.testing.expectEqual(sp0, s2.payload.obj);
    rc.release(s1);
    const s_shared = rc.retain(s2);
    const s3 = collections.tky_set_remove(s2, abi.tkyInt(7));
    try std.testing.expect(s3.payload.obj != s2.payload.obj);
    try std.testing.expect(collections.tky_set_has(s2, abi.tkyInt(7)));
    try std.testing.expect(!collections.tky_set_has(s3, abi.tkyInt(7)));
    try std.testing.expectEqual(@as(i64, 2), collections.tky_set_len(s2));
    try std.testing.expectEqual(@as(i64, 1), collections.tky_set_len(s3));
    rc.release(s3);
    rc.release(s_shared);
    const s4 = collections.tky_set_remove(s2, abi.tkyInt(8));
    try std.testing.expectEqual(sp0, s4.payload.obj);
    rc.release(s2);
    rc.release(s4);
    try std.testing.expect(rc.tky_cow_reuses() >= cs0 + 3);

    try std.testing.expectEqual(base_allocs, rc.tky_live_allocations());
}

// ============================================================================
// Migrated from tests/simd_helpers.rs
// ============================================================================
test "simd_helpers: alignment, overlap, slab, mut_buf, simd box/eq/hash/roundtrip" {
    _ = c.pthread_mutex_lock(&g_rt_test_mu);
    defer _ = c.pthread_mutex_unlock(&g_rt_test_mu);

    try std.testing.expect(buffer.tky_ptr_is_aligned(@ptrFromInt(64), 64));
    try std.testing.expect(buffer.tky_ptr_is_aligned(@ptrFromInt(128), 16));
    try std.testing.expect(!buffer.tky_ptr_is_aligned(@ptrFromInt(65), 64));
    try std.testing.expect(!buffer.tky_ptr_is_aligned(@ptrFromInt(64), 0));
    try std.testing.expect(!buffer.tky_ptr_is_aligned(@ptrFromInt(64), 48));

    var raw: [128]u8 = @splat(0);
    const base_ptr: *const anyopaque = @ptrCast(&raw[0]);
    try std.testing.expect(!buffer.tky_ranges_overlap(base_ptr, 16, @ptrCast(&raw[16]), 16));
    try std.testing.expect(!buffer.tky_ranges_overlap(@ptrCast(&raw[32]), 16, @ptrCast(&raw[16]), 16));
    try std.testing.expect(!buffer.tky_ranges_overlap(base_ptr, 16, @ptrCast(&raw[64]), 32));
    try std.testing.expect(buffer.tky_ranges_overlap(base_ptr, 17, @ptrCast(&raw[16]), 16));
    try std.testing.expect(buffer.tky_ranges_overlap(@ptrCast(&raw[16]), 16, base_ptr, 17));
    try std.testing.expect(buffer.tky_ranges_overlap(@ptrCast(&raw[8]), 32, @ptrCast(&raw[8]), 32));
    try std.testing.expect(buffer.tky_ranges_overlap(@ptrCast(&raw[8]), 64, @ptrCast(&raw[16]), 8));
    try std.testing.expect(buffer.tky_ranges_overlap(@ptrCast(&raw[16]), 8, @ptrCast(&raw[8]), 64));
    try std.testing.expect(!buffer.tky_ranges_overlap(base_ptr, 0, base_ptr, 16));
    try std.testing.expect(!buffer.tky_ranges_overlap(base_ptr, 16, base_ptr, 0));
    try std.testing.expect(!buffer.tky_ranges_overlap(null, 16, base_ptr, 16));
    try std.testing.expect(!buffer.tky_ranges_overlap(base_ptr, 16, null, 16));

    const base_allocs = rc.tky_live_allocations();

    const sb = buffer.tky_slab_alloc_bytes(131);
    try std.testing.expect(buffer.tky_slab_is_aligned64(sb));
    try std.testing.expectEqual(@as(i64, 131), buffer.tky_slab_byte_len(sb));
    const sb_ptr = buffer.tky_slab_bytes_ptr(sb).?;
    try std.testing.expect(buffer.tky_ptr_is_aligned(sb_ptr, 64));
    for (sb_ptr[0..131]) |b| try std.testing.expectEqual(@as(u8, 0), b);
    rc.release(sb);

    const si = buffer.tky_slab_alloc_i64(17);
    try std.testing.expect(buffer.tky_slab_is_aligned64(si));
    try std.testing.expectEqual(@as(i64, 17 * 8), buffer.tky_slab_byte_len(si));
    try std.testing.expect(buffer.tky_ptr_is_aligned(buffer.tky_slab_bytes_ptr(si), 64));
    rc.release(si);

    var src = [_]i64{ 10, 20, 30, 40 };
    const ss = buffer.tky_slab_from_i64_slice(&src, src.len);
    try std.testing.expect(buffer.tky_slab_is_aligned64(ss));
    try std.testing.expectEqual(@as(i64, 32), buffer.tky_slab_byte_len(ss));
    rc.release(ss);

    const mb0 = buffer.tky_mut_buf_new();
    try std.testing.expect(buffer.tky_mut_buf_is_aligned64(mb0));
    for ([_]i64{ 16, 64, 256, 4096 }) |target| {
        buffer.tky_mut_buf_resize_zero(mb0, target);
        try std.testing.expectEqual(target, buffer.tky_mut_buf_len(mb0));
        try std.testing.expect(buffer.tky_mut_buf_is_aligned64(mb0));
        try std.testing.expect(buffer.tky_ptr_is_aligned(buffer.tky_mut_buf_bytes_ptr(mb0), 64));
    }
    buffer.tky_mut_buf_resize_zero(mb0, 32);
    try std.testing.expectEqual(@as(i64, 32), buffer.tky_mut_buf_len(mb0));
    try std.testing.expect(buffer.tky_mut_buf_is_aligned64(mb0));
    rc.release(mb0);

    const mb1 = buffer.tky_mut_buf_with_capacity(16);
    try std.testing.expect(buffer.tky_mut_buf_is_aligned64(mb1));
    var i: i64 = 0;
    while (i < 300) : (i += 1) {
        buffer.tky_mut_buf_push_byte(mb1, i & 0xFF);
        try std.testing.expect(buffer.tky_mut_buf_is_aligned64(mb1));
    }
    try std.testing.expectEqual(@as(i64, 300), buffer.tky_mut_buf_len(mb1));
    rc.release(mb1);

    var out: abi.TkyOutcome = .{};
    try std.testing.expectEqual(abi.TKY_DONE_ERR, buffer.tky_simd_bounds_error(&out, 48, 16, 50));
    try std.testing.expectEqual(abi.BUILTIN_SIMD_BOUNDS_ERROR_TAG, rc.tky_box_tag(out.value));
    rc.release(out.value);

    // F32x2 / F32x8 / I32x16
    const f32_2 = [_]f32{ 1.5, -0.0 };
    const f32_2_pos0 = [_]f32{ 1.5, 0.0 };
    const f32_2_nan = [_]f32{ 1.5, std.math.nan(f32) };
    const b1 = buffer.tky_simd_box(8, 2, &f32_2, 8);
    const b2 = buffer.tky_simd_box(8, 2, &f32_2_pos0, 8);
    const bnan = buffer.tky_simd_box(8, 2, &f32_2_nan, 8);
    try std.testing.expect(rc.tky_val_eq(b1, b2));
    try std.testing.expectEqual(rc.tky_val_hash_i64(b1), rc.tky_val_hash_i64(b2));
    try std.testing.expect(!rc.tky_val_eq(bnan, bnan));
    const ptr1 = buffer.tky_simd_unbox_ptr(b1, 8, 2, 8).?;
    try std.testing.expectEqualSlices(u8, std.mem.asBytes(&f32_2), ptr1[0..8]);
    rc.release(b1);
    rc.release(b2);
    rc.release(bnan);

    const f32_8 = [_]f32{ 1, 2, 3, 4, 5, 6, 7, 8 };
    const b8 = buffer.tky_simd_box(8, 8, &f32_8, 32);
    const arr8 = buffer.tky_simd_to_array(&f32_8, 8, 8);
    var round8: [8]f32 = @splat(0);
    buffer.tky_simd_from_array(arr8, 8, 8, &round8);
    try std.testing.expectEqualSlices(f32, &f32_8, &round8);
    rc.release(arr8);
    rc.release(b8);

    const i32_16 = [_]i32{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 };
    const slab = buffer.tky_slab_alloc_bytes(64);
    const slab2 = buffer.tky_simd_store_slab(slab, 0, &i32_16, 64, true);
    const ptr_s = buffer.tky_slab_bytes_ptr(slab2).?;
    var got16: [16]i32 = undefined;
    @memcpy(std.mem.asBytes(&got16), ptr_s[0..64]);
    try std.testing.expectEqualSlices(i32, &i32_16, &got16);
    rc.release(slab);
    rc.release(slab2);

    // Slab copies input and survives until last release
    const empty = buffer.tky_slab_from_i64_slice(null, 0);
    try std.testing.expectEqual(@as(i64, 0), buffer.tky_slab_len(empty));
    try std.testing.expectEqual(@as(i64, 42), buffer.tky_slab_get_or(empty, 0, 42));
    rc.release(empty);

    var data = [_]i64{ std.math.minInt(i64), std.math.maxInt(i64) };
    const s_copy = buffer.tky_slab_from_i64_slice(&data, data.len);
    data = @splat(0);
    const alias = rc.retain(s_copy);
    rc.release(s_copy);
    try std.testing.expectEqual(base_allocs + 1, rc.tky_live_allocations());
    try std.testing.expect(buffer.tky_slab_is_aligned64(alias));
    try std.testing.expectEqual(@as(i64, 2), buffer.tky_slab_len(alias));
    try std.testing.expectEqual(@as(i64, 42), buffer.tky_slab_get_or(alias, -1, 42));
    try std.testing.expectEqual(std.math.minInt(i64), buffer.tky_slab_get(alias, 0));
    try std.testing.expectEqual(std.math.maxInt(i64), buffer.tky_slab_get(alias, 1));
    try std.testing.expectEqual(@as(i64, 42), buffer.tky_slab_get_or(alias, 2, 42));
    rc.release(alias);

    try std.testing.expectEqual(base_allocs, rc.tky_live_allocations());
}

// ============================================================================
// Migrated from tests/cli_foundation_rt.rs
// ============================================================================
test "cli_foundation_rt: string search/slice, fs lstat/readdir/binary, csprng/remove_all, exit" {
    _ = c.pthread_mutex_lock(&g_rt_test_mu);
    defer _ = c.pthread_mutex_unlock(&g_rt_test_mu);

    const base = rc.tky_live_allocations();

    // 1. String search, slice, mut_buf
    const hay = string.tky_str_from_cstr("abracadabra-needle-xyz");
    const empty = string.tky_str_from_cstr("");
    const one = string.tky_str_from_cstr("n");
    const two = string.tky_str_from_cstr("xy");
    const multi = string.tky_str_from_cstr("needle");
    const miss = string.tky_str_from_cstr("nope");

    try std.testing.expectEqual(@as(i64, 0), string.tky_str_index_of(hay, empty));
    try std.testing.expectEqual(@as(i64, 12), string.tky_str_index_of(hay, one));
    try std.testing.expectEqual(@as(i64, 19), string.tky_str_index_of(hay, two));
    try std.testing.expectEqual(@as(i64, 12), string.tky_str_index_of(hay, multi));
    try std.testing.expectEqual(@as(i64, -1), string.tky_str_index_of(hay, miss));
    try std.testing.expect(string.tky_str_contains(hay, multi));
    try std.testing.expect(!string.tky_str_contains(hay, miss));
    try std.testing.expectEqual(@as(i64, 'a'), string.tky_str_byte_at(hay, 0));
    try std.testing.expectEqual(@as(i64, -1), string.tky_str_byte_at(hay, -1));
    try std.testing.expectEqual(@as(i64, -1), string.tky_str_byte_at(hay, 999));

    const same = string.tky_str_slice(hay, 0, string.tky_str_len_i64(hay));
    try std.testing.expectEqual(hay.payload.obj, same.payload.obj);
    const empty_sl = string.tky_str_slice(hay, 5, 5);
    try std.testing.expectEqual(@as(i64, 0), string.tky_str_len_i64(empty_sl));

    const buf = buffer.tky_mut_buf_with_capacity(8);
    try std.testing.expect(buffer.tky_mut_buf_is_aligned64(buf));
    buffer.tky_mut_buf_push_byte(buf, 0x11);
    buffer.tky_mut_buf_push_byte(buf, 0x22);
    buffer.tky_mut_buf_push_byte(buf, 0x00);
    buffer.tky_mut_buf_set_byte(buf, 1, 0x7f);
    buffer.tky_mut_buf_set_byte(buf, -1, 0xff);
    buffer.tky_mut_buf_set_byte(buf, 10, 0xff);
    try std.testing.expectEqual(@as(i64, 3), buffer.tky_mut_buf_len(buf));
    try std.testing.expectEqual(@as(i64, 0x11), buffer.tky_mut_buf_byte_at(buf, 0));
    try std.testing.expectEqual(@as(i64, 0x7f), buffer.tky_mut_buf_byte_at(buf, 1));
    try std.testing.expectEqual(@as(i64, 0x00), buffer.tky_mut_buf_byte_at(buf, 2));
    try std.testing.expectEqual(@as(i64, 0), buffer.tky_mut_buf_byte_at(buf, 9));

    rc.release(buf);
    rc.release(empty_sl);
    rc.release(same);
    rc.release(miss);
    rc.release(multi);
    rc.release(two);
    rc.release(one);
    rc.release(empty);
    rc.release(hay);

    // 2. FS lstat / list_dir_types / binary roundtrip
    var root_buf: [256]u8 = undefined;
    const root = try makeTmpDir(&root_buf, "fs");
    defer cleanupDir(root);
    var pbuf1: [512]u8 = undefined;
    var pbuf2: [512]u8 = undefined;
    var pbuf3: [512]u8 = undefined;
    var pbuf4: [512]u8 = undefined;
    var pbuf5: [512]u8 = undefined;
    const sub_p = try bufPrintZ(&pbuf1, "{s}/sub", .{root});
    const file_p = try bufPrintZ(&pbuf2, "{s}/bin.dat", .{root});
    const empty_p = try bufPrintZ(&pbuf3, "{s}/empty.dat", .{root});
    const link_p = try bufPrintZ(&pbuf4, "{s}/link_to_bin", .{root});
    const miss_p = try bufPrintZ(&pbuf5, "{s}/does_not_exist", .{root});
    try std.testing.expectEqual(@as(c_int, 0), c.mkdir(sub_p.ptr, 0o755));
    try std.testing.expectEqual(@as(c_int, 0), symlink(file_p.ptr, link_p.ptr));
    try writeRawFile(empty_p.ptr, &.{});

    const raw_bytes = [_]u8{ 0x00, 0xff, 0x80, 0x01, 0x0a, 0x00 };
    const fp = string.tky_str_new(file_p.ptr, file_p.len);
    const ep = string.tky_str_new(empty_p.ptr, empty_p.len);
    const dp = string.tky_str_new(sub_p.ptr, sub_p.len);
    const lp = string.tky_str_new(link_p.ptr, link_p.len);
    const mp = string.tky_str_new(miss_p.ptr, miss_p.len);
    const rp = string.tky_str_new(root.ptr, root.len);

    const wbuf = buffer.tky_mut_buf_with_capacity(6);
    for (raw_bytes) |b| buffer.tky_mut_buf_push_byte(wbuf, b);
    try std.testing.expect(os.tky_fs_write_bytes(fp, wbuf));
    try std.testing.expect(!os.tky_fs_write_bytes(dp, wbuf));

    var out: abi.TkyOutcome = .{};
    try std.testing.expectEqual(@as(abi.TkyStatus, .ok), os.tky_fs_read_bytes(fp, &out));
    const rbuf = out.value;
    try std.testing.expect(buffer.tky_mut_buf_is_aligned64(rbuf));
    try std.testing.expectEqual(@as(i64, raw_bytes.len), buffer.tky_mut_buf_len(rbuf));
    for (raw_bytes, 0..) |b, i| {
        try std.testing.expectEqual(@as(i64, b), buffer.tky_mut_buf_byte_at(rbuf, @intCast(i)));
    }
    rc.release(rbuf);

    try std.testing.expectEqual(@as(abi.TkyStatus, .ok), os.tky_fs_read_bytes(ep, &out));
    try std.testing.expectEqual(@as(i64, 0), buffer.tky_mut_buf_len(out.value));
    rc.release(out.value);

    try std.testing.expect(os.tky_fs_read_bytes(mp, &out) != .ok);
    rc.release(out.value);
    try std.testing.expect(os.tky_fs_read_bytes(dp, &out) != .ok);
    rc.release(out.value);

    const st_file = os.tky_fs_lstat(fp);
    try std.testing.expectEqual(@as(i64, 9), collections.tky_array_len(st_file));
    try std.testing.expectEqual(@as(i64, 1), collections.tky_array_get(st_file, 0).payload.i64_val);
    try std.testing.expectEqual(@as(i64, 1), collections.tky_array_get(st_file, 1).payload.i64_val);
    try std.testing.expectEqual(@as(i64, raw_bytes.len), collections.tky_array_get(st_file, 2).payload.i64_val);

    const st_dir = os.tky_fs_lstat(dp);
    try std.testing.expectEqual(@as(i64, 2), collections.tky_array_get(st_dir, 1).payload.i64_val);
    const st_link = os.tky_fs_lstat(lp);
    try std.testing.expectEqual(@as(i64, 3), collections.tky_array_get(st_link, 1).payload.i64_val);
    const st_follow = os.tky_fs_stat(lp);
    try std.testing.expectEqual(@as(i64, 1), collections.tky_array_get(st_follow, 1).payload.i64_val);
    const st_miss = os.tky_fs_lstat(mp);
    try std.testing.expectEqual(@as(i64, 0), collections.tky_array_get(st_miss, 0).payload.i64_val);

    const abuf = buffer.tky_mut_buf_with_capacity(2);
    buffer.tky_mut_buf_push_byte(abuf, 0x41);
    buffer.tky_mut_buf_push_byte(abuf, 0x42);
    try std.testing.expect(os.tky_fs_append_bytes(fp, abuf));
    try std.testing.expectEqual(@as(abi.TkyStatus, .ok), os.tky_fs_read_bytes(fp, &out));
    const rbuf2 = out.value;
    try std.testing.expectEqual(@as(i64, raw_bytes.len + 2), buffer.tky_mut_buf_len(rbuf2));
    try std.testing.expectEqual(@as(i64, 7), buffer.tky_mut_buf_index_of_byte(rbuf2, 0x42, 0));
    try std.testing.expectEqual(@as(i64, -1), buffer.tky_mut_buf_index_of_byte(rbuf2, 0x42, 8));
    try std.testing.expectEqual(@as(i64, 0), buffer.tky_mut_buf_index_of_byte(rbuf2, 0x00, -5));
    rc.release(rbuf2);
    rc.release(abuf);

    const empty_out = buffer.tky_mut_buf_with_capacity(0);
    os.tky_io_write_stdout_bytes(empty_out);
    rc.release(empty_out);

    try std.testing.expectEqual(@as(abi.TkyStatus, .ok), os.tky_fs_list_dir_types(rp, &out));
    const entries = out.value;
    try std.testing.expectEqual(@as(i64, 4), collections.tky_array_len(entries));
    var saw: u8 = 0;
    var i: i64 = 0;
    while (i < 4) : (i += 1) {
        const item = collections.tky_array_get(entries, i);
        if (strEqBytes(item, "1bin.dat")) saw |= 1;
        if (strEqBytes(item, "1empty.dat")) saw |= 2;
        if (strEqBytes(item, "2sub")) saw |= 4;
        if (strEqBytes(item, "3link_to_bin")) saw |= 8;
        rc.release(item);
    }
    try std.testing.expectEqual(@as(u8, 0x0F), saw);
    rc.release(entries);
    try std.testing.expect(!os.tky_io_is_tty(-1));

    // 3. CSPRNG, umask, uid, env_entries, mkdtemp, chmod, readlink, remove_all
    try std.testing.expectEqual(@as(abi.TkyStatus, .ok), os.tky_sys_random_bytes(0, &out));
    try std.testing.expectEqual(@as(i64, 0), collections.tky_array_len(out.value));
    rc.release(out.value);

    try std.testing.expectEqual(@as(abi.TkyStatus, .ok), os.tky_sys_random_bytes(32, &out));
    const r1 = out.value;
    try std.testing.expectEqual(@as(abi.TkyStatus, .ok), os.tky_sys_random_bytes(32, &out));
    const r2 = out.value;
    var differs = false;
    var idx: i64 = 0;
    while (idx < 32) : (idx += 1) {
        const b1 = collections.tky_array_get(r1, idx).payload.i64_val;
        const b2 = collections.tky_array_get(r2, idx).payload.i64_val;
        try std.testing.expect(b1 >= 0 and b1 <= 255 and b2 >= 0 and b2 <= 255);
        if (b1 != b2) differs = true;
    }
    try std.testing.expect(differs);
    rc.release(r1);
    rc.release(r2);

    try std.testing.expect(os.tky_sys_random_bytes(-1, &out) != .ok);
    rc.release(out.value);

    const um = os.tky_sys_umask();
    try std.testing.expect(um >= 0 and um <= 0o777);
    try std.testing.expect(os.tky_sys_uid() >= 0);

    const env_list = os.tky_env_entries();
    const elen = rc.tky_list_len(env_list);
    try std.testing.expect(elen > 0);
    rc.release(env_list);

    const prefix = string.tky_str_from_cstr("/tmp/tky-rt-mkdtemp-");
    try std.testing.expectEqual(@as(abi.TkyStatus, .ok), os.tky_fs_mkdtemp(prefix, &out));
    const sandbox_val = out.value;
    const ext_prefix = string.tky_str_from_cstr("/tmp/tky-rt-ext-target-");
    try std.testing.expectEqual(@as(abi.TkyStatus, .ok), os.tky_fs_mkdtemp(ext_prefix, &out));
    const ext_val = out.value;

    const sandbox_s = cstrSpan(string.tky_str_cstr(sandbox_val));
    const ext_s = cstrSpan(string.tky_str_cstr(ext_val));
    var eb1: [512]u8 = undefined;
    var eb2: [512]u8 = undefined;
    var eb3: [512]u8 = undefined;
    var eb4: [512]u8 = undefined;
    const ext_keep = try bufPrintZ(&eb1, "{s}/keep.txt", .{ext_s});
    const sb_sub = try bufPrintZ(&eb2, "{s}/sub", .{sandbox_s});
    const sb_file = try bufPrintZ(&eb3, "{s}/sub/secret.txt", .{sandbox_s});
    const sb_link = try bufPrintZ(&eb4, "{s}/link_to_ext", .{sandbox_s});
    try writeRawFile(ext_keep.ptr, "do not delete");
    try std.testing.expectEqual(@as(c_int, 0), c.mkdir(sb_sub.ptr, 0o755));
    try writeRawFile(sb_file.ptr, "hello");
    const sb_file_val = string.tky_str_new(sb_file.ptr, sb_file.len);
    try std.testing.expectEqual(@as(abi.TkyStatus, .ok), os.tky_fs_chmod(sb_file_val, 0o600, &out));
    rc.release(out.value);
    try std.testing.expectEqual(@as(u32, 0o600), try fileMode(sb_file.ptr));
    try std.testing.expectEqual(@as(c_int, 0), symlink(string.tky_str_cstr(ext_val), sb_link.ptr));
    const link_val = string.tky_str_new(sb_link.ptr, sb_link.len);
    try std.testing.expectEqual(@as(abi.TkyStatus, .ok), os.tky_fs_readlink(link_val, &out));
    try std.testing.expect(strEqBytes(out.value, ext_s));
    rc.release(out.value);

    try std.testing.expectEqual(@as(abi.TkyStatus, .ok), os.tky_fs_remove_all(sandbox_val, &out));
    rc.release(out.value);
    try std.testing.expect(!pathExists(string.tky_str_cstr(sandbox_val)));
    try std.testing.expect(pathExists(ext_keep.ptr));

    const root_slash = string.tky_str_from_cstr("/");
    try std.testing.expect(os.tky_fs_remove_all(root_slash, &out) != .ok);
    rc.release(out.value);
    rc.release(root_slash);

    try std.testing.expectEqual(@as(abi.TkyStatus, .ok), os.tky_fs_remove_all(ext_val, &out));
    rc.release(out.value);
    try std.testing.expect(!pathExists(string.tky_str_cstr(ext_val)));

    // 4. sys_exit
    try std.testing.expectEqual(@as(abi.TkyStatus, .exit), os.tky_sys_exit(42));
    try std.testing.expectEqual(@as(c_int, 42), os.tky_proc_get_exit_code());
    try std.testing.expectEqual(@as(abi.TkyStatus, .exit), os.tky_sys_exit(0));
    try std.testing.expectEqual(@as(c_int, 0), os.tky_proc_get_exit_code());

    rc.release(link_val);
    rc.release(sb_file_val);
    rc.release(ext_val);
    rc.release(ext_prefix);
    rc.release(sandbox_val);
    rc.release(prefix);
    rc.release(st_miss);
    rc.release(st_follow);
    rc.release(st_link);
    rc.release(st_dir);
    rc.release(st_file);
    rc.release(wbuf);
    rc.release(rp);
    rc.release(mp);
    rc.release(lp);
    rc.release(dp);
    rc.release(ep);
    rc.release(fp);

    try std.testing.expectEqual(base, rc.tky_live_allocations());
}

// ============================================================================
// Migrated from tests/cache_atomic.rs
// ============================================================================
test "cache_atomic: atomic write, content sig memoization, tmp/rename/copy/stats/prune" {
    _ = c.pthread_mutex_lock(&g_rt_test_mu);
    defer _ = c.pthread_mutex_unlock(&g_rt_test_mu);

    var dbuf: [256]u8 = undefined;
    const dir = try makeTmpDir(&dbuf, "cache");
    defer cleanupDir(dir);

    var p1: [512]u8 = undefined;
    var p2: [512]u8 = undefined;
    var p3: [512]u8 = undefined;
    var p4: [512]u8 = undefined;
    var p5: [512]u8 = undefined;
    const target = try bufPrintZ(&p1, "{s}/payload.bin", .{dir});

    const base = rc.tky_live_allocations();
    const vp = string.tky_str_new(target.ptr, target.len);
    const v1 = string.tky_str_from_cstr("hello-v1");
    var out: abi.TkyOutcome = .{};
    try std.testing.expectEqual(@as(abi.TkyStatus, .ok), os.tky_fs_write_file(vp, v1, &out));
    rc.release(out.value);
    const ino1 = try fileIno(target.ptr);
    try std.testing.expectEqual(@as(c_int, 0), c.chmod(target.ptr, 0o600));

    const v2 = string.tky_str_from_cstr("hello-v2-longer");
    try std.testing.expectEqual(@as(abi.TkyStatus, .ok), os.tky_fs_write_file(vp, v2, &out));
    rc.release(out.value);
    try std.testing.expect(ino1 != try fileIno(target.ptr));
    try std.testing.expectEqual(@as(u32, 0o600), try fileMode(target.ptr));
    const content = try readRawFile(std.testing.allocator, target.ptr);
    defer std.testing.allocator.free(content);
    try std.testing.expectEqualStrings("hello-v2-longer", content);
    rc.release(v2);
    rc.release(v1);
    rc.release(vp);
    try std.testing.expectEqual(base, rc.tky_live_allocations());

    // Content sig memoization
    const sig_a_p = try bufPrintZ(&p2, "{s}/alpha_tool", .{dir});
    const nested = try bufPrintZ(&p3, "{s}/nested", .{dir});
    const sig_b_p = try bufPrintZ(&p4, "{s}/nested/beta_tool", .{dir});
    const memo_p = try bufPrintZ(&p5, "{s}/memo", .{dir});
    try std.testing.expectEqual(@as(c_int, 0), c.mkdir(nested.ptr, 0o755));
    try writeRawFile(sig_a_p.ptr, "identical-compiler-bytes-123456");
    try writeRawFile(sig_b_p.ptr, "identical-compiler-bytes-123456");

    var sig_a_buf: [160]u8 = undefined;
    const sig_a_s = cstrSpan(os.tky_rt_file_content_sig_with(sig_a_p.ptr, memo_p.ptr, fixtureDigest));
    @memcpy(sig_a_buf[0..sig_a_s.len], sig_a_s);
    const sig_b_s = cstrSpan(os.tky_rt_file_content_sig_with(sig_b_p.ptr, memo_p.ptr, fixtureDigest));
    try std.testing.expectEqualStrings(sig_a_buf[0..sig_a_s.len], sig_b_s);
    try std.testing.expect(std.mem.startsWith(u8, sig_b_s, "31:"));
    try std.testing.expectEqual(@as(usize, 67), sig_b_s.len);
    try std.testing.expect(cstrSpan(os.tky_rt_self_exe_path()).len > 0);

    // Clean out sub-dir for prune test in a fresh dir
    var pdir_buf: [256]u8 = undefined;
    const pdir = try makeTmpDir(&pdir_buf, "prune");
    defer cleanupDir(pdir);
    var sp_b: [512]u8 = undefined;
    var dp_b: [512]u8 = undefined;
    var mp_b: [512]u8 = undefined;
    var tp_b: [512]u8 = undefined;
    const src_p = try bufPrintZ(&sp_b, "{s}/src.bin", .{pdir});
    const dst_p = try bufPrintZ(&dp_b, "{s}/dst.bin", .{pdir});
    const moved_p = try bufPrintZ(&mp_b, "{s}/moved.bin", .{pdir});
    const stale_p = try bufPrintZ(&tp_b, "{s}/artifact.o.tmp.99.1.deadbeef", .{pdir});
    const payload = try std.testing.allocator.alloc(u8, 1024);
    defer std.testing.allocator.free(payload);
    @memset(payload, 42);
    try writeRawFile(src_p.ptr, payload);
    try std.testing.expectEqual(@as(i64, 0), os.tky_rt_copy_atomic(src_p.ptr, dst_p.ptr));

    var tmp1_buf: [512]u8 = undefined;
    const tmp1_s = cstrSpan(os.tky_rt_tmp_path(dst_p.ptr));
    const tmp1_z = try bufPrintZ(&tmp1_buf, "{s}", .{tmp1_s});
    const tmp2_s = cstrSpan(os.tky_rt_tmp_path(dst_p.ptr));
    try std.testing.expect(!std.mem.eql(u8, tmp1_z, tmp2_s));
    try std.testing.expect(std.mem.indexOf(u8, tmp1_z, ".tmp.") != null);

    try writeRawFile(tmp1_z.ptr, "stale-temp-data");
    try std.testing.expectEqual(@as(i64, 0), os.tky_rt_atomic_rename(tmp1_z.ptr, moved_p.ptr));
    try std.testing.expect(pathExists(moved_p.ptr));
    try std.testing.expectEqual(@as(i64, 0), os.tky_rt_unlink_file(moved_p.ptr));
    try std.testing.expect(!pathExists(moved_p.ptr));
    try std.testing.expectEqual(@as(i64, 0), os.tky_rt_unlink_file(moved_p.ptr));

    try writeRawFile(stale_p.ptr, "partial");
    try std.testing.expectEqualStrings("3:2055", cstrSpan(os.tky_rt_dir_stats(pdir.ptr)));
    try std.testing.expectEqualStrings("2:1031", cstrSpan(os.tky_rt_prune_cache(pdir.ptr, 1024, 0, 0)));
    try std.testing.expect(!pathExists(stale_p.ptr));
    try std.testing.expectEqualStrings("1:1024", cstrSpan(os.tky_rt_dir_stats(pdir.ptr)));
    try std.testing.expectEqual(@as(i64, 1), os.tky_rt_maybe_auto_prune(pdir.ptr, 0, 0, 600));
    try std.testing.expectEqual(@as(i64, 0), os.tky_rt_maybe_auto_prune(pdir.ptr, 0, 0, 600));
    try std.testing.expectEqualStrings("0:0", cstrSpan(os.tky_rt_dir_stats(pdir.ptr)));
}

// ============================================================================
// Phase O1-B Runtime Regression & Performance Tests
// ============================================================================
extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;

fn physicalFootprintBytes() !u64 {
    if (comptime builtin.target.os.tag.isDarwin()) {
        var info: c.task_vm_info_data_t = undefined;
        var count: c.mach_msg_type_number_t = c.TASK.VM.INFO_COUNT;
        const kr = c.task_info(c.mach_task_self(), c.TASK.VM.INFO, @ptrCast(&info), &count);
        if (kr != 0) return error.TaskInfoFailed;
        return @intCast(info.phys_footprint);
    } else if (comptime builtin.target.os.tag == .linux) {
        const fp = fopen("/proc/self/statm", "rb") orelse return error.OpenFailed;
        defer _ = fclose(fp);
        var buf: [128]u8 = @splat(0);
        const nr = fread(&buf, 1, buf.len - 1, fp);
        if (nr == 0) return error.ReadFailed;
        var it = std.mem.tokenizeAny(u8, buf[0..nr], " \t\r\n");
        _ = it.next() orelse return error.ParseFailed;
        const rss_tok = it.next() orelse return error.ParseFailed;
        const rss_pages = try std.fmt.parseInt(u64, rss_tok, 10);
        const sc_page = c.sysconf(@intFromEnum(c._SC.PAGESIZE));
        const page_size: u64 = if (sc_page > 0) @intCast(sc_page) else 4096;
        return rss_pages * page_size;
    } else {
        return error.UnsupportedPlatform;
    }
}

var g_madv_ready: i32 = 0;
var g_madv_corrupted: i32 = 0;
var g_madv_gate: abi.TkyVal = .{};
var g_madv_base_bytes: u64 = 0;
var g_madv_peak_bytes: u64 = 0;
var g_madv_after_bytes: u64 = 0;
var g_madv_drop_bytes: i64 = 0;
var g_madv_failed: bool = false;

noinline fn madvTouchDeep(
    depth: usize,
    seed: u8,
    ctx: *abi.TkyFiberCtx,
    gate: abi.TkyVal,
    wait_at_bottom: bool,
) u8 {
    var frame_buf: [4096]u8 = undefined;
    const expected: u8 = seed ^ @as(u8, @truncate(depth *% 31 +% 7));
    @memset(&frame_buf, expected);
    const vptr: *volatile [4096]u8 = &frame_buf;
    var bad: u8 = 0;
    if (depth == 0) {
        if (wait_at_bottom) {
            _ = @atomicRmw(i32, &g_madv_ready, .Add, 1, .acq_rel);
            var out: abi.TkyOutcome = .{};
            _ = fiber.tky_deferred_await(ctx, gate, &out);
            rc.release(out.value);
        }
    } else {
        bad |= madvTouchDeep(depth - 1, seed, ctx, gate, wait_at_bottom);
    }
    if (vptr[0] != expected or vptr[2048] != expected or vptr[4095] != expected) {
        bad = 1;
    }
    return bad;
}

fn madvWorker(
    ctx: ?*abi.TkyFiberCtx,
    _: ?*const abi.TkyEnv,
    captures: ?[*]const abi.TkyVal,
    _: u32,
    _: ?[*]const abi.TkyVal,
    out: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    const seed: u8 = @truncate(@as(u64, @bitCast(captures.?[0].payload.i64_val)));
    const wait_flag = captures.?[1].payload.b_val;
    // 320 * 4096 B = ~1.3 MiB payload (~1.4 MiB with frame overhead) per 2 MiB stack.
    const bad = madvTouchDeep(320, seed, ctx.?, g_madv_gate, wait_flag);
    if (bad != 0) {
        _ = @atomicRmw(i32, &g_madv_corrupted, .Add, 1, .acq_rel);
    }
    out.?.value = abi.tkyUnit();
    return abi.TKY_DONE_OK;
}

fn madvMain(ctx: ?*abi.TkyFiberCtx, env: ?*const abi.TkyEnv, out: ?*abi.TkyOutcome) callconv(.c) c_int {
    const num_stacks = 8;
    const min_drop: u64 = 4 * 1024 * 1024;
    const base_bytes = physicalFootprintBytes() catch {
        g_madv_failed = true;
        out.?.value = abi.tkyUnit();
        return abi.TKY_DONE_ERR;
    };
    g_madv_base_bytes = base_bytes;
    g_madv_gate = fiber.tky_deferred_make();
    @atomicStore(i32, &g_madv_ready, 0, .seq_cst);
    @atomicStore(i32, &g_madv_corrupted, 0, .seq_cst);

    var handles: [num_stacks]abi.TkyVal = undefined;
    for (&handles, 0..) |*h, i| {
        const caps = [_]abi.TkyVal{ abi.tkyInt(@intCast(i + 1)), abi.tkyBool(true) };
        const thunk = rc.tky_closure_new(madvWorker, 2, &caps);
        var fh: abi.TkyOutcome = .{};
        const st = fiber.tky_fiber_fork(ctx.?, env, thunk, &fh);
        std.debug.assert(st == abi.TKY_DONE_OK);
        rc.release(thunk);
        h.* = fh.value;
    }

    var spins: usize = 0;
    while (@atomicLoad(i32, &g_madv_ready, .acquire) < num_stacks and spins < 5000) : (spins += 1) {
        _ = fiber.tky_clock_sleep_ms(ctx.?, 1);
    }
    const peak_bytes = physicalFootprintBytes() catch 0;
    g_madv_peak_bytes = peak_bytes;

    _ = fiber.tky_deferred_succeed(g_madv_gate, abi.tkyUnit());
    for (handles) |h| {
        var join_out: abi.TkyOutcome = .{};
        _ = fiber.tky_fiber_join(ctx.?, h, &join_out);
        rc.release(join_out.value);
        rc.release(h);
    }
    rc.release(g_madv_gate);
    g_madv_gate = abi.tkyUnit();

    // Wait briefly for scheduler threads to drop their refs and pool+reclaim the 8 stacks.
    var after_bytes = peak_bytes;
    var best_drop: i64 = 0;
    var wait_i: usize = 0;
    while (wait_i < 100) : (wait_i += 1) {
        _ = fiber.tky_clock_sleep_ms(ctx.?, 2);
        after_bytes = physicalFootprintBytes() catch peak_bytes;
        const drop: i64 = @as(i64, @intCast(peak_bytes)) - @as(i64, @intCast(after_bytes));
        if (drop > best_drop) best_drop = drop;
        if (drop >= @as(i64, @intCast(min_drop))) break;
    }
    g_madv_after_bytes = after_bytes;
    g_madv_drop_bytes = best_drop;

    // Reuse pooled stacks and verify zero corruption across all frames.
    var reuse_thunks: [num_stacks]abi.TkyVal = undefined;
    for (&reuse_thunks, 0..) |*t, i| {
        const caps = [_]abi.TkyVal{ abi.tkyInt(@intCast(i + 0x55)), abi.tkyBool(false) };
        t.* = rc.tky_closure_new(madvWorker, 2, &caps);
    }
    const list = rc.tky_list_new(num_stacks, &reuse_thunks);
    for (reuse_thunks) |t| rc.release(t);
    var all_out: abi.TkyOutcome = .{};
    const st = fiber.tky_fiber_all(ctx.?, env, list, &all_out);
    rc.release(all_out.value);
    rc.release(list);
    out.?.value = abi.tkyUnit();
    return st;
}

test "item328: fiber stack pool madvise reclaims physical pages and reuses stacks safely" {
    _ = c.pthread_mutex_lock(&g_rt_test_mu);
    defer _ = c.pthread_mutex_unlock(&g_rt_test_mu);

    const base = rc.tky_live_allocations();
    g_madv_failed = false;
    _ = setenv("TKY_WORKERS", "8", 1);
    const exit_rc = fiber.tky_runtime_run(madvMain);
    try std.testing.expectEqual(@as(c_int, 0), exit_rc);
    try std.testing.expect(!g_madv_failed);
    try std.testing.expectEqual(@as(i32, 8), @atomicLoad(i32, &g_madv_ready, .seq_cst));
    try std.testing.expectEqual(@as(i32, 0), @atomicLoad(i32, &g_madv_corrupted, .seq_cst));
    std.debug.print(
        "[item328 madvise] base={d}B peak={d}B after_pool={d}B drop={d}B\n",
        .{ g_madv_base_bytes, g_madv_peak_bytes, g_madv_after_bytes, g_madv_drop_bytes },
    );
    try std.testing.expect(g_madv_drop_bytes >= 4 * 1024 * 1024);
    try std.testing.expectEqual(base, rc.tky_live_allocations());
}

test "L1-C7: MutableMap tombstone compaction keeps capacity bounded and float total order" {
    _ = c.pthread_mutex_lock(&g_rt_test_mu);
    defer _ = c.pthread_mutex_unlock(&g_rt_test_mu);

    const base = rc.tky_live_allocations();
    const m = collections.tky_mut_map_new();
    var i: i64 = 0;
    while (i < 20_000) : (i += 1) {
        const k = abi.tkyInt(i);
        collections.tky_mut_map_set(m, k, abi.tkyInt(i * 3));
        collections.tky_mut_map_remove(m, k);
    }
    const mp: *const abi.TkyMap = @ptrCast(@alignCast(m.payload.obj.?));
    try std.testing.expectEqual(@as(usize, 0), mp.len);
    try std.testing.expect(mp.cap <= 64);
    rc.release(m);

    // Check valCmpImpl float total order (NaN after finite, -0.0 == +0.0) and IMAP eq single lookup.
    const nan64 = abi.tkyF64(std.math.nan(f64));
    const inf64 = abi.tkyF64(std.math.inf(f64));
    const pos0 = abi.tkyF64(0.0);
    const neg0 = abi.tkyF64(-0.0);
    try std.testing.expectEqual(@as(c_int, 0), rc.valCmpImpl(neg0, pos0));
    try std.testing.expectEqual(@as(c_int, -1), rc.valCmpImpl(inf64, nan64));
    try std.testing.expectEqual(@as(c_int, 1), rc.valCmpImpl(nan64, inf64));
    try std.testing.expectEqual(@as(c_int, 0), rc.valCmpImpl(nan64, nan64));

    const nan32 = abi.tkyF32(std.math.nan(f32));
    const fin32 = abi.tkyF32(1.0);
    try std.testing.expectEqual(@as(c_int, 0), rc.valCmpImpl(abi.tkyF32(-0.0), abi.tkyF32(0.0)));
    try std.testing.expectEqual(@as(c_int, -1), rc.valCmpImpl(fin32, nan32));
    try std.testing.expectEqual(@as(c_int, 1), rc.valCmpImpl(nan32, fin32));
    try std.testing.expectEqual(@as(c_int, 0), rc.valCmpImpl(nan32, nan32));

    var im1 = collections.tky_imap_empty();
    var im2 = collections.tky_imap_empty();
    const keys = [_]abi.TkyVal{ nan64, pos0, abi.tkyF64(-1.0), inf64 };
    for (keys, 0..) |kv, idx| {
        const next1 = collections.tky_imap_set(im1, kv, abi.tkyInt(@intCast(idx)));
        rc.release(im1);
        im1 = next1;
        const next2 = collections.tky_imap_set(im2, kv, abi.tkyInt(@intCast(idx)));
        rc.release(im2);
        im2 = next2;
    }
    const sorted_keys = collections.tky_imap_keys(im1);
    try std.testing.expectEqual(@as(i64, 4), rc.tky_list_len(sorted_keys));
    const last_k = rc.tky_list_get(sorted_keys, 3);
    try std.testing.expect(std.math.isNan(last_k.payload.f64_val));
    rc.release(last_k);
    rc.release(sorted_keys);
    // Maps containing NaN keys compare equal only when all non-NaN entries match; verify non-NaN equality path.
    var ma = collections.tky_imap_empty();
    var mb = collections.tky_imap_empty();
    const ka = string.tky_str_from_cstr("k1");
    const kb = string.tky_str_from_cstr("k2");
    const na1 = collections.tky_imap_set(ma, ka, abi.tkyInt(10));
    rc.release(ma);
    ma = na1;
    const na2 = collections.tky_imap_set(ma, kb, abi.tkyInt(20));
    rc.release(ma);
    ma = na2;
    const nb1 = collections.tky_imap_set(mb, kb, abi.tkyInt(20));
    rc.release(mb);
    mb = nb1;
    const nb2 = collections.tky_imap_set(mb, ka, abi.tkyInt(10));
    rc.release(mb);
    mb = nb2;
    try std.testing.expect(rc.tky_val_eq(ma, mb));
    const nb3 = collections.tky_imap_set(mb, kb, abi.tkyInt(99));
    rc.release(mb);
    mb = nb3;
    try std.testing.expect(!rc.tky_val_eq(ma, mb));
    rc.release(ka);
    rc.release(kb);
    rc.release(ma);
    rc.release(mb);
    rc.release(im1);
    rc.release(im2);

    try std.testing.expectEqual(base, rc.tky_live_allocations());
}

const SLAB_OVERFLOW_COUNT: usize = 16_000;

fn slabProducer(
    ctx: ?*abi.TkyFiberCtx,
    _: ?*const abi.TkyEnv,
    captures: ?[*]const abi.TkyVal,
    _: u32,
    _: ?[*]const abi.TkyVal,
    out: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    const q = captures.?[0];
    for (0..SLAB_OVERFLOW_COUNT) |_| {
        const s = string.tky_str_from_cstr("slab-overflow");
        const st = fiber.tky_queue_offer(ctx.?, q, s);
        std.debug.assert(st == abi.TKY_DONE_OK);
        rc.release(s);
    }
    _ = fiber.tky_queue_offer(ctx.?, q, abi.tkyInt(-1));
    out.?.value = abi.tkyUnit();
    return abi.TKY_DONE_OK;
}

fn slabConsumer(
    ctx: ?*abi.TkyFiberCtx,
    _: ?*const abi.TkyEnv,
    captures: ?[*]const abi.TkyVal,
    _: u32,
    _: ?[*]const abi.TkyVal,
    out: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    const q = captures.?[0];
    var got: usize = 0;
    while (true) {
        var item_out: abi.TkyOutcome = .{};
        const st = fiber.tky_queue_take(ctx.?, q, &item_out);
        std.debug.assert(st == abi.TKY_DONE_OK);
        if (item_out.value.tag == abi.TKY_TAG_INT and item_out.value.payload.i64_val == -1) {
            break;
        }
        rc.release(item_out.value);
        got += 1;
    }
    std.debug.assert(got == SLAB_OVERFLOW_COUNT);
    out.?.value = abi.tkyUnit();
    return abi.TKY_DONE_OK;
}

fn slabOverflowMain(ctx: ?*abi.TkyFiberCtx, env: ?*const abi.TkyEnv, out: ?*abi.TkyOutcome) callconv(.c) c_int {
    const q = fiber.tky_queue_unbounded();
    const cap = [_]abi.TkyVal{q};
    const prod = rc.tky_closure_new(slabProducer, 1, &cap);
    const cons = rc.tky_closure_new(slabConsumer, 1, &cap);
    const st = fiber.tky_fiber_zip(ctx.?, env, prod, cons, out.?);
    rc.release(prod);
    rc.release(cons);
    rc.release(q);
    return st;
}

test "L1-C5: cross-thread slab pool overflow balances live_allocations" {
    _ = c.pthread_mutex_lock(&g_rt_test_mu);
    defer _ = c.pthread_mutex_unlock(&g_rt_test_mu);

    const base = rc.tky_live_allocations();
    _ = setenv("TKY_WORKERS", "4", 1);
    const exit_rc = fiber.tky_runtime_run(slabOverflowMain);
    try std.testing.expectEqual(@as(c_int, 0), exit_rc);
    try std.testing.expectEqual(base, rc.tky_live_allocations());
}

fn cowWorker(
    ctx: ?*abi.TkyFiberCtx,
    _: ?*const abi.TkyEnv,
    _: ?[*]const abi.TkyVal,
    _: u32,
    _: ?[*]const abi.TkyVal,
    out: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    var arr = collections.tky_array_empty();
    var i: i64 = 0;
    while (i < 100) : (i += 1) {
        const next = collections.tky_array_push(arr, abi.tkyInt(i));
        rc.release(arr);
        arr = next;
        if (@rem(i, 10) == 0) {
            _ = fiber.tky_fiber_yield_now(ctx.?);
        }
    }
    rc.release(arr);
    out.?.value = abi.tkyUnit();
    return abi.TKY_DONE_OK;
}

fn cowMain(ctx: ?*abi.TkyFiberCtx, env: ?*const abi.TkyEnv, out: ?*abi.TkyOutcome) callconv(.c) c_int {
    var thunks: [8]abi.TkyVal = undefined;
    for (&thunks) |*t| t.* = rc.tky_closure_new(cowWorker, 0, null);
    const list = rc.tky_list_new(8, &thunks);
    for (thunks) |t| rc.release(t);
    const st = fiber.tky_fiber_all(ctx.?, env, list, out.?);
    rc.release(list);
    return st;
}

test "L1-C5: TLS cow_reuses accurate across parallel workers and worker exit" {
    _ = c.pthread_mutex_lock(&g_rt_test_mu);
    defer _ = c.pthread_mutex_unlock(&g_rt_test_mu);

    const base = rc.tky_live_allocations();
    const cow_before = rc.tky_cow_reuses();
    _ = setenv("TKY_WORKERS", "4", 1);
    const exit_rc = fiber.tky_runtime_run(cowMain);
    try std.testing.expectEqual(@as(c_int, 0), exit_rc);
    try std.testing.expectEqual(cow_before + 800, rc.tky_cow_reuses());
    try std.testing.expectEqual(base, rc.tky_live_allocations());
}

fn procCaptureWorker(
    _: ?*abi.TkyFiberCtx,
    _: ?*const abi.TkyEnv,
    captures: ?[*]const abi.TkyVal,
    _: u32,
    _: ?[*]const abi.TkyVal,
    out: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    const id = captures.?[0].payload.i64_val;
    var msg_buf: [32]u8 = undefined;
    var exp_buf: [32]u8 = undefined;
    const msg = std.fmt.bufPrint(&msg_buf, "fiber-{d}", .{id}) catch unreachable;
    const exp = std.fmt.bufPrint(&exp_buf, "fiber-{d}\n", .{id}) catch unreachable;
    const prog = string.tky_str_from_cstr("/bin/echo");
    const arg = string.tky_str_new(msg.ptr, msg.len);
    const args_list = rc.tky_list_new(1, @ptrCast(&arg));
    rc.release(arg);

    for (0..4) |_| {
        var cap_out: abi.TkyOutcome = .{};
        const st = os.tky_proc_capture(prog, args_list, &cap_out);
        if (st != .ok) {
            rc.release(cap_out.value);
            rc.release(args_list);
            rc.release(prog);
            out.?.value = abi.tkyUnit();
            return abi.TKY_DONE_ERR;
        }
        const tup = cap_out.value;
        const code = rc.tky_box_get(tup, 0);
        const stdout_v = rc.tky_box_get(tup, 1);
        const stderr_v = rc.tky_box_get(tup, 2);
        const ok = code.payload.i64_val == 0 and
            strEqBytes(stdout_v, exp) and
            strEqBytes(stderr_v, "");
        rc.release(stderr_v);
        rc.release(stdout_v);
        rc.release(code);
        rc.release(tup);
        if (!ok) {
            rc.release(args_list);
            rc.release(prog);
            out.?.value = abi.tkyUnit();
            return abi.TKY_DONE_ERR;
        }
    }
    rc.release(args_list);
    rc.release(prog);
    out.?.value = abi.tkyUnit();
    return abi.TKY_DONE_OK;
}

fn procCaptureMain(ctx: ?*abi.TkyFiberCtx, env: ?*const abi.TkyEnv, out: ?*abi.TkyOutcome) callconv(.c) c_int {
    var thunks: [8]abi.TkyVal = undefined;
    for (&thunks, 0..) |*t, i| {
        const id_v = abi.tkyInt(@intCast(i));
        t.* = rc.tky_closure_new(procCaptureWorker, 1, @ptrCast(&id_v));
    }
    const list = rc.tky_list_new(8, &thunks);
    for (thunks) |t| rc.release(t);
    const st = fiber.tky_fiber_all(ctx.?, env, list, out.?);
    rc.release(list);
    return st;
}

test "L1-C10: concurrent tky_proc_capture across 8 parallel fibers" {
    _ = c.pthread_mutex_lock(&g_rt_test_mu);
    defer _ = c.pthread_mutex_unlock(&g_rt_test_mu);

    const base = rc.tky_live_allocations();
    _ = setenv("TKY_WORKERS", "8", 1);
    const exit_rc = fiber.tky_runtime_run(procCaptureMain);
    try std.testing.expectEqual(@as(c_int, 0), exit_rc);
    try std.testing.expectEqual(base, rc.tky_live_allocations());
}
