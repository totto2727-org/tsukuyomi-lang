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
    const str = abi.tkyValAsString(v) orelse return false;
    return std.mem.eql(u8, str.slice(), expected);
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
    const parts = string.tky_str_split_array(s, sep);
    try std.testing.expectEqual(@as(i64, 10), collections.tky_array_len(parts));
    const last = collections.tky_array_get(parts, 9);
    try std.testing.expectEqualStrings("j", cstrSpan(string.tky_str_cstr(last)));
    rc.release(last);
    rc.release(parts);
    rc.release(sep);
    rc.release(s);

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

    try std.testing.expect(buffer.ptrIsAligned(@ptrFromInt(64), 64));
    try std.testing.expect(buffer.ptrIsAligned(@ptrFromInt(128), 16));
    try std.testing.expect(!buffer.ptrIsAligned(@ptrFromInt(65), 64));
    try std.testing.expect(!buffer.ptrIsAligned(@ptrFromInt(64), 0));
    try std.testing.expect(!buffer.ptrIsAligned(@ptrFromInt(64), 48));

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
    try std.testing.expectEqual(@as(i64, 131), buffer.tky_slab_byte_len(sb));
    const sb_ptr = buffer.tky_slab_bytes_ptr(sb).?;
    try std.testing.expect(buffer.ptrIsAligned(sb_ptr, 64));
    for (sb_ptr[0..131]) |b| try std.testing.expectEqual(@as(u8, 0), b);
    rc.release(sb);

    const si = buffer.tky_slab_alloc_i64(17);
    try std.testing.expectEqual(@as(i64, 17 * 8), buffer.tky_slab_byte_len(si));
    try std.testing.expect(buffer.ptrIsAligned(buffer.tky_slab_bytes_ptr(si), 64));
    rc.release(si);

    var src = [_]i64{ 10, 20, 30, 40 };
    const ss = buffer.tky_slab_from_i64_slice(&src, src.len);
    try std.testing.expect(buffer.ptrIsAligned(buffer.tky_slab_bytes_ptr(ss), 64));
    try std.testing.expectEqual(@as(i64, 32), buffer.tky_slab_byte_len(ss));
    rc.release(ss);

    const mb0 = buffer.tky_mut_buf_new();
    for ([_]i64{ 16, 64, 256, 4096 }) |target| {
        buffer.tky_mut_buf_resize_zero(mb0, target);
        try std.testing.expectEqual(target, buffer.tky_mut_buf_len(mb0));
        try std.testing.expect(buffer.ptrIsAligned(buffer.tky_mut_buf_bytes_ptr(mb0), 64));
    }
    buffer.tky_mut_buf_resize_zero(mb0, 32);
    try std.testing.expectEqual(@as(i64, 32), buffer.tky_mut_buf_len(mb0));
    try std.testing.expect(buffer.ptrIsAligned(buffer.tky_mut_buf_bytes_ptr(mb0), 64));
    rc.release(mb0);

    const mb1 = buffer.tky_mut_buf_with_capacity(16);
    const mb1_ptr: *abi.TkyBuf = @ptrCast(@alignCast(mb1.payload.obj.?));
    try std.testing.expect(buffer.ptrIsAligned(buffer.tky_mut_buf_bytes_ptr(mb1), 64));
    var i: i64 = 0;
    while (i < 300) : (i += 1) {
        buffer.tky_mut_buf_push_byte_slow(mb1_ptr, i & 0xFF);
        try std.testing.expect(buffer.ptrIsAligned(buffer.tky_mut_buf_bytes_ptr(mb1), 64));
    }
    try std.testing.expectEqual(@as(i64, 300), buffer.tky_mut_buf_len(mb1));
    rc.release(mb1);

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
    try std.testing.expectEqual(@as(u32, 0), rc.tky_box_tag(buffer.tky_slab_get_opt(empty, 0)));
    rc.release(empty);

    var data = [_]i64{ std.math.minInt(i64), std.math.maxInt(i64) };
    const s_copy = buffer.tky_slab_from_i64_slice(&data, data.len);
    data = @splat(0);
    const alias = rc.retain(s_copy);
    rc.release(s_copy);
    try std.testing.expectEqual(base_allocs + 1, rc.tky_live_allocations());
    try std.testing.expect(buffer.ptrIsAligned(buffer.tky_slab_bytes_ptr(alias), 64));
    try std.testing.expectEqual(@as(i64, 2), buffer.tky_slab_len(alias));
    try std.testing.expectEqual(@as(u32, 0), rc.tky_box_tag(buffer.tky_slab_get_opt(alias, -1)));
    try std.testing.expectEqual(std.math.minInt(i64), buffer.tky_slab_get(alias, 0));
    try std.testing.expectEqual(std.math.maxInt(i64), buffer.tky_slab_get(alias, 1));
    try std.testing.expectEqual(@as(u32, 0), rc.tky_box_tag(buffer.tky_slab_get_opt(alias, 2)));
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

    // 1. String slice & mut_buf (search/byteAt migrated to pure .tky std/str in Item 527)
    const hay = string.tky_str_from_cstr("abracadabra-needle-xyz");
    const hay_len: i64 = @intCast(string.tky_str_len(hay));
    const same = string.tky_str_slice_clamped(hay, 0, hay_len);
    try std.testing.expectEqual(hay.payload.obj, same.payload.obj);
    const empty_sl = string.tky_str_slice_clamped(hay, 5, 5);
    try std.testing.expectEqual(@as(usize, 0), string.tky_str_len(empty_sl));

    const buf = buffer.tky_mut_buf_with_capacity(8);
    const buf_ptr: *abi.TkyBuf = @ptrCast(@alignCast(buf.payload.obj.?));
    try std.testing.expect(buffer.ptrIsAligned(buffer.tky_mut_buf_bytes_ptr(buf), 64));
    buffer.tky_mut_buf_push_byte_slow(buf_ptr, 0x11);
    buffer.tky_mut_buf_push_byte_slow(buf_ptr, 0x7f);
    buffer.tky_mut_buf_push_byte_slow(buf_ptr, 0x00);
    try std.testing.expectEqual(@as(i64, 3), buffer.tky_mut_buf_len(buf));
    const buf_bytes = buffer.tky_mut_buf_bytes_ptr(buf).?;
    try std.testing.expectEqual(@as(u8, 0x11), buf_bytes[0]);
    try std.testing.expectEqual(@as(u8, 0x7f), buf_bytes[1]);
    try std.testing.expectEqual(@as(u8, 0x00), buf_bytes[2]);

    rc.release(buf);
    rc.release(empty_sl);
    rc.release(same);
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
    const wbuf_ptr: *abi.TkyBuf = @ptrCast(@alignCast(wbuf.payload.obj.?));
    for (raw_bytes) |b| buffer.tky_mut_buf_push_byte_slow(wbuf_ptr, b);
    try std.testing.expect(os.tky_fs_write_bytes(fp, wbuf));
    try std.testing.expect(!os.tky_fs_write_bytes(dp, wbuf));

    var out: abi.TkyOutcome = .{};
    try std.testing.expectEqual(@as(abi.TkyStatus, .ok), os.tky_fs_read_bytes(fp, &out));
    const rbuf = out.value;
    try std.testing.expect(buffer.ptrIsAligned(buffer.tky_mut_buf_bytes_ptr(rbuf), 64));
    try std.testing.expectEqual(@as(i64, raw_bytes.len), buffer.tky_mut_buf_len(rbuf));
    const rbuf_bytes = buffer.tky_mut_buf_bytes_ptr(rbuf).?;
    for (raw_bytes, 0..) |b, i| {
        try std.testing.expectEqual(b, rbuf_bytes[i]);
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
    const abuf_ptr: *abi.TkyBuf = @ptrCast(@alignCast(abuf.payload.obj.?));
    buffer.tky_mut_buf_push_byte_slow(abuf_ptr, 0x41);
    buffer.tky_mut_buf_push_byte_slow(abuf_ptr, 0x42);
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

    const env_arr = os.tky_env_entries_array();
    const elen = collections.tky_array_len(env_arr);
    try std.testing.expect(elen > 0);
    rc.release(env_arr);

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
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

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
    const sorted_keys = collections.tky_imap_keys_array(im1);
    try std.testing.expectEqual(@as(i64, 4), collections.tky_array_len(sorted_keys));
    const last_k = collections.tky_array_get(sorted_keys, 3);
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
    const arr = collections.tky_array_new(8, &thunks);
    for (thunks) |t| rc.release(t);
    const st = fiber.tky_fiber_all_array(ctx.?, env, arr, out.?);
    rc.release(arr);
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
    const prog = string.tky_str_from_cstr("echo");
    const arg = string.tky_str_new(msg.ptr, msg.len);
    const args_arr = collections.tky_array_new(1, @ptrCast(&arg));
    rc.release(arg);

    for (0..4) |_| {
        var cap_out: abi.TkyOutcome = .{};
        const st = os.tky_proc_capture(prog, args_arr, &cap_out);
        if (st != .ok) {
            rc.release(cap_out.value);
            rc.release(args_arr);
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
            rc.release(args_arr);
            rc.release(prog);
            out.?.value = abi.tkyUnit();
            return abi.TKY_DONE_ERR;
        }
    }
    rc.release(args_arr);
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
    const arr = collections.tky_array_new(8, &thunks);
    for (thunks) |t| rc.release(t);
    const st = fiber.tky_fiber_all_array(ctx.?, env, arr, out.?);
    rc.release(arr);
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

// ============================================================================
// Hybrid Stackless + Pooled Stackful Runtime Tests
// ============================================================================

const SleepAndAddFrame = struct {
    hdr: abi.TkyCoroFrame,
    ms: i64 = 0,
    val: i64 = 0,
    acc: abi.TkyVal = .{},
};

fn sleepAndAddResume(
    ctx: ?*abi.TkyFiberCtx,
    _: ?*const abi.TkyEnv,
    raw: ?*abi.TkyCoroFrame,
    resume_status: c_int,
    _: abi.TkyVal,
    out_status: ?*c_int,
    out_val: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    const f: *SleepAndAddFrame = @ptrCast(@alignCast(raw.?));
    if (f.hdr.state == 0) {
        return fiber.tky_coro_park_sleep_ms(ctx.?, f.ms, 1, &f.hdr, out_status.?, out_val.?);
    }
    if (resume_status != abi.TKY_DONE_OK) {
        out_status.?.* = resume_status;
        out_val.?.value = abi.tkyUnit();
        return abi.TKY_CORO_READY;
    }
    if (f.acc.tag == abi.TKY_TAG_OBJ) {
        _ = rc.tky_ref_inc(f.acc);
    }
    out_status.?.* = abi.TKY_DONE_OK;
    out_val.?.value = abi.tkyInt(f.val);
    return abi.TKY_CORO_READY;
}

fn sleepAndAddDrop(raw: ?*abi.TkyCoroFrame) callconv(.c) void {
    const f: *SleepAndAddFrame = @ptrCast(@alignCast(raw.?));
    rc.release(f.acc);
    rc.tky_shared_env_unref(f.hdr.owned_env);
    rc.tky_coro_free(@ptrCast(f), @sizeOf(SleepAndAddFrame));
}

fn sleepAndAddCreate(captures: ?[*]const abi.TkyVal, _: u32, _: ?[*]const abi.TkyVal) callconv(.c) ?*abi.TkyCoroFrame {
    const f: *SleepAndAddFrame = @ptrCast(@alignCast(rc.tky_coro_alloc(@sizeOf(SleepAndAddFrame)).?));
    f.* = .{
        .hdr = .{ .resume_fn = sleepAndAddResume, .drop_fn = sleepAndAddDrop },
        .ms = captures.?[0].payload.i64_val,
        .val = captures.?[1].payload.i64_val,
        .acc = rc.retain(captures.?[2]),
    };
    return &f.hdr;
}

fn sleepAndAddLegacy(
    ctx: ?*abi.TkyFiberCtx,
    _: ?*const abi.TkyEnv,
    captures: ?[*]const abi.TkyVal,
    _: u32,
    _: ?[*]const abi.TkyVal,
    out: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    const st = fiber.tky_clock_sleep_ms(ctx.?, captures.?[0].payload.i64_val);
    if (st != abi.TKY_DONE_OK) {
        out.?.value = abi.tkyUnit();
        return st;
    }
    if (captures.?[2].tag == abi.TKY_TAG_OBJ) _ = rc.tky_ref_inc(captures.?[2]);
    out.?.value = abi.tkyInt(captures.?[1].payload.i64_val);
    return abi.TKY_DONE_OK;
}

const DeferredWaitFrame = struct {
    hdr: abi.TkyCoroFrame,
    deferred: abi.TkyVal = .{},
};

fn deferredWaitResume(
    ctx: ?*abi.TkyFiberCtx,
    _: ?*const abi.TkyEnv,
    raw: ?*abi.TkyCoroFrame,
    _: c_int,
    _: abi.TkyVal,
    out_status: ?*c_int,
    out_val: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    const f: *DeferredWaitFrame = @ptrCast(@alignCast(raw.?));
    return fiber.tky_coro_park_deferred_await(ctx.?, f.deferred, 1, &f.hdr, out_status.?, out_val.?);
}

fn deferredWaitDrop(raw: ?*abi.TkyCoroFrame) callconv(.c) void {
    const f: *DeferredWaitFrame = @ptrCast(@alignCast(raw.?));
    rc.release(f.deferred);
    rc.tky_shared_env_unref(f.hdr.owned_env);
    rc.tky_coro_free(@ptrCast(f), @sizeOf(DeferredWaitFrame));
}

fn deferredWaitCreate(captures: ?[*]const abi.TkyVal, _: u32, _: ?[*]const abi.TkyVal) callconv(.c) ?*abi.TkyCoroFrame {
    const f: *DeferredWaitFrame = @ptrCast(@alignCast(rc.tky_coro_alloc(@sizeOf(DeferredWaitFrame)).?));
    f.* = .{
        .hdr = .{ .resume_fn = deferredWaitResume, .drop_fn = deferredWaitDrop },
        .deferred = rc.retain(captures.?[0]),
    };
    return &f.hdr;
}

const QueueOfferFrame = struct {
    hdr: abi.TkyCoroFrame,
    queue: abi.TkyVal = .{},
    val: abi.TkyVal = .{},
};

fn queueOfferResume(
    ctx: ?*abi.TkyFiberCtx,
    _: ?*const abi.TkyEnv,
    raw: ?*abi.TkyCoroFrame,
    _: c_int,
    _: abi.TkyVal,
    out_status: ?*c_int,
    out_val: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    const f: *QueueOfferFrame = @ptrCast(@alignCast(raw.?));
    return fiber.tky_coro_park_queue_offer(ctx.?, f.queue, f.val, 1, &f.hdr, out_status.?, out_val.?);
}

fn queueOfferDrop(raw: ?*abi.TkyCoroFrame) callconv(.c) void {
    const f: *QueueOfferFrame = @ptrCast(@alignCast(raw.?));
    rc.release(f.queue);
    rc.release(f.val);
    rc.tky_shared_env_unref(f.hdr.owned_env);
    rc.tky_coro_free(@ptrCast(f), @sizeOf(QueueOfferFrame));
}

fn queueOfferCreate(captures: ?[*]const abi.TkyVal, _: u32, _: ?[*]const abi.TkyVal) callconv(.c) ?*abi.TkyCoroFrame {
    const f: *QueueOfferFrame = @ptrCast(@alignCast(rc.tky_coro_alloc(@sizeOf(QueueOfferFrame)).?));
    f.* = .{
        .hdr = .{ .resume_fn = queueOfferResume, .drop_fn = queueOfferDrop },
        .queue = rc.retain(captures.?[0]),
        .val = rc.retain(captures.?[1]),
    };
    return &f.hdr;
}

const QueueTakeFrame = struct {
    hdr: abi.TkyCoroFrame,
    queue: abi.TkyVal = .{},
};

fn queueTakeResume(
    ctx: ?*abi.TkyFiberCtx,
    _: ?*const abi.TkyEnv,
    raw: ?*abi.TkyCoroFrame,
    _: c_int,
    _: abi.TkyVal,
    out_status: ?*c_int,
    out_val: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    const f: *QueueTakeFrame = @ptrCast(@alignCast(raw.?));
    return fiber.tky_coro_park_queue_take(ctx.?, f.queue, 1, &f.hdr, out_status.?, out_val.?);
}

fn queueTakeDrop(raw: ?*abi.TkyCoroFrame) callconv(.c) void {
    const f: *QueueTakeFrame = @ptrCast(@alignCast(raw.?));
    rc.release(f.queue);
    rc.tky_shared_env_unref(f.hdr.owned_env);
    rc.tky_coro_free(@ptrCast(f), @sizeOf(QueueTakeFrame));
}

fn queueTakeCreate(captures: ?[*]const abi.TkyVal, _: u32, _: ?[*]const abi.TkyVal) callconv(.c) ?*abi.TkyCoroFrame {
    const f: *QueueTakeFrame = @ptrCast(@alignCast(rc.tky_coro_alloc(@sizeOf(QueueTakeFrame)).?));
    f.* = .{
        .hdr = .{ .resume_fn = queueTakeResume, .drop_fn = queueTakeDrop },
        .queue = rc.retain(captures.?[0]),
    };
    return &f.hdr;
}

const YieldAndCheckMaskFrame = struct {
    hdr: abi.TkyCoroFrame,
    log: abi.TkyVal = .{},
    id: i64 = 0,
    expect_masked: bool = false,
};

fn yieldMaskResume(
    ctx: ?*abi.TkyFiberCtx,
    _: ?*const abi.TkyEnv,
    raw: ?*abi.TkyCoroFrame,
    _: c_int,
    _: abi.TkyVal,
    out_status: ?*c_int,
    out_val: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    const f: *YieldAndCheckMaskFrame = @ptrCast(@alignCast(raw.?));
    if (f.hdr.state == 0) {
        if (f.expect_masked) {
            std.debug.assert(@atomicLoad(u32, &ctx.?.cancel_mask_depth, .acquire) > 0);
        }
        return fiber.tky_coro_park_yield(ctx.?, 1, &f.hdr);
    }
    if (f.expect_masked) {
        std.debug.assert(@atomicLoad(u32, &ctx.?.cancel_mask_depth, .acquire) > 0);
    }
    const prev = rc.tky_ref_get(f.log);
    rc.tky_ref_set(f.log, prev * 10 + f.id);
    out_status.?.* = abi.TKY_DONE_OK;
    out_val.?.value = abi.tkyUnit();
    return abi.TKY_CORO_READY;
}

fn yieldMaskDrop(raw: ?*abi.TkyCoroFrame) callconv(.c) void {
    const f: *YieldAndCheckMaskFrame = @ptrCast(@alignCast(raw.?));
    rc.release(f.log);
    rc.tky_shared_env_unref(f.hdr.owned_env);
    rc.tky_coro_free(@ptrCast(f), @sizeOf(YieldAndCheckMaskFrame));
}

fn yieldMaskCreate(captures: ?[*]const abi.TkyVal, _: u32, _: ?[*]const abi.TkyVal) callconv(.c) ?*abi.TkyCoroFrame {
    const f: *YieldAndCheckMaskFrame = @ptrCast(@alignCast(rc.tky_coro_alloc(@sizeOf(YieldAndCheckMaskFrame)).?));
    f.* = .{
        .hdr = .{ .resume_fn = yieldMaskResume, .drop_fn = yieldMaskDrop },
        .log = rc.retain(captures.?[0]),
        .id = captures.?[1].payload.i64_val,
        .expect_masked = captures.?[2].payload.b_val,
    };
    return &f.hdr;
}

fn dummyLegacy(
    _: ?*abi.TkyFiberCtx,
    _: ?*const abi.TkyEnv,
    _: ?[*]const abi.TkyVal,
    _: u32,
    _: ?[*]const abi.TkyVal,
    out: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    out.?.value = abi.tkyUnit();
    return abi.TKY_DONE_OK;
}

fn failErrCreate(_: ?[*]const abi.TkyVal, _: u32, _: ?[*]const abi.TkyVal) callconv(.c) ?*abi.TkyCoroFrame {
    const S = struct {
        fn res(_: ?*abi.TkyFiberCtx, _: ?*const abi.TkyEnv, _: ?*abi.TkyCoroFrame, _: c_int, _: abi.TkyVal, out_status: ?*c_int, out_val: ?*abi.TkyOutcome) callconv(.c) c_int {
            out_status.?.* = abi.TKY_DONE_ERR;
            out_val.?.value = abi.tkyInt(-42);
            return abi.TKY_CORO_READY;
        }
        fn drp(raw: ?*abi.TkyCoroFrame) callconv(.c) void {
            rc.tky_coro_free(@ptrCast(raw.?), @sizeOf(abi.TkyCoroFrame));
        }
    };
    const f: *abi.TkyCoroFrame = @ptrCast(@alignCast(rc.tky_coro_alloc(@sizeOf(abi.TkyCoroFrame)).?));
    f.* = .{ .resume_fn = S.res, .drop_fn = S.drp };
    return f;
}

fn failAfterSleepCreate(captures: ?[*]const abi.TkyVal, _: u32, _: ?[*]const abi.TkyVal) callconv(.c) ?*abi.TkyCoroFrame {
    const S = struct {
        const Frame = struct { hdr: abi.TkyCoroFrame, ms: i64 };
        fn res(ctx: ?*abi.TkyFiberCtx, _: ?*const abi.TkyEnv, raw: ?*abi.TkyCoroFrame, _: c_int, _: abi.TkyVal, out_status: ?*c_int, out_val: ?*abi.TkyOutcome) callconv(.c) c_int {
            const f: *Frame = @ptrCast(@alignCast(raw.?));
            if (f.hdr.state == 0) {
                return fiber.tky_coro_park_sleep_ms(ctx.?, f.ms, 1, &f.hdr, out_status.?, out_val.?);
            }
            out_status.?.* = abi.TKY_DONE_ERR;
            out_val.?.value = abi.tkyInt(-7);
            return abi.TKY_CORO_READY;
        }
        fn drp(raw: ?*abi.TkyCoroFrame) callconv(.c) void {
            rc.tky_coro_free(@ptrCast(raw.?), @sizeOf(Frame));
        }
    };
    const f: *S.Frame = @ptrCast(@alignCast(rc.tky_coro_alloc(@sizeOf(S.Frame)).?));
    f.* = .{ .hdr = .{ .resume_fn = S.res, .drop_fn = S.drp }, .ms = captures.?[0].payload.i64_val };
    return &f.hdr;
}

fn syncSafeFn(
    _: ?*abi.TkyFiberCtx,
    env: ?*const abi.TkyEnv,
    captures: ?[*]const abi.TkyVal,
    argc: u32,
    argv: ?[*]const abi.TkyVal,
    out: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    _ = argc;
    const cap_bonus: i64 = if (env) |e| (if (e.caps[2].tag == abi.TKY_TAG_INT) e.caps[2].payload.i64_val else 0) else 0;
    out.?.value = abi.tkyInt(captures.?[0].payload.i64_val + argv.?[0].payload.i64_val + cap_bonus);
    return abi.TKY_DONE_OK;
}

fn hybridMain(ctx: ?*abi.TkyFiberCtx, env: ?*const abi.TkyEnv, out: ?*abi.TkyOutcome) callconv(.c) c_int {
    const sl0 = fiber.tky_rt_stackless_fibers_spawned();

    // 1. Stackless fiber_zip + sleep + SYNC_SAFE
    const ref_cnt = rc.tky_ref_new(0);
    const l_caps = [_]abi.TkyVal{ abi.tkyInt(2), abi.tkyInt(10), ref_cnt };
    const r_caps = [_]abi.TkyVal{ abi.tkyInt(2), abi.tkyInt(20), ref_cnt };
    const l_thunk = rc.tky_closure_new_coro(sleepAndAddLegacy, sleepAndAddCreate, abi.TKY_CLOS_FLAG_NONE, 3, &l_caps);
    const r_thunk = rc.tky_closure_new_coro(sleepAndAddLegacy, sleepAndAddCreate, abi.TKY_CLOS_FLAG_NONE, 3, &r_caps);
    const zip_frame = fiber.tky_coro_new_fiber_zip(env, l_thunk, r_thunk);
    var res: abi.TkyOutcome = .{};
    var st = fiber.tky_coro_drive_sync(ctx.?, env, zip_frame, &res);
    std.debug.assert(st == abi.TKY_DONE_OK);
    std.debug.assert(rc.tky_box_get(res.value, 0).payload.i64_val == 10);
    std.debug.assert(rc.tky_box_get(res.value, 1).payload.i64_val == 20);
    std.debug.assert(rc.tky_ref_get(ref_cnt) == 2);
    rc.release(res.value);
    rc.release(l_thunk);
    rc.release(r_thunk);
    std.debug.assert(fiber.tky_rt_stackless_fibers_spawned() >= sl0 + 2);

    // 2. Stackless fiber_all error priority (ERR > CANCELLED)
    const sleep_long_caps = [_]abi.TkyVal{ abi.tkyInt(5000), abi.tkyInt(1), ref_cnt };
    const err_delay_caps = [_]abi.TkyVal{abi.tkyInt(5)};
    const t0 = rc.tky_closure_new_coro(sleepAndAddLegacy, sleepAndAddCreate, abi.TKY_CLOS_FLAG_NONE, 3, &sleep_long_caps);
    const t1 = rc.tky_closure_new_coro(dummyLegacy, failAfterSleepCreate, abi.TKY_CLOS_FLAG_NONE, 1, &err_delay_caps);
    const all_arr = [_]abi.TkyVal{ t0, t1 };
    const all_list = collections.tky_array_new(2, &all_arr);
    const all_frame = fiber.tky_coro_new_fiber_all_array(env, all_list);
    st = fiber.tky_coro_drive_sync(ctx.?, env, all_frame, &res);
    std.debug.assert(st == abi.TKY_DONE_ERR);
    std.debug.assert(res.value.payload.i64_val == -7);
    rc.release(all_list);
    rc.release(t0);
    rc.release(t1);

    // 3. Stackless fiber_race + timeout (loser cancelled, timer is stackless)
    const fast_caps = [_]abi.TkyVal{ abi.tkyInt(1), abi.tkyInt(55), ref_cnt };
    const fast = rc.tky_closure_new_coro(sleepAndAddLegacy, sleepAndAddCreate, abi.TKY_CLOS_FLAG_NONE, 3, &fast_caps);
    const slow = rc.tky_closure_new_coro(sleepAndAddLegacy, sleepAndAddCreate, abi.TKY_CLOS_FLAG_NONE, 3, &sleep_long_caps);
    const race_frame = fiber.tky_coro_new_fiber_race(env, fast, slow);
    st = fiber.tky_coro_drive_sync(ctx.?, env, race_frame, &res);
    std.debug.assert(st == abi.TKY_DONE_OK and res.value.payload.i64_val == 55);
    const to_frame = fiber.tky_coro_new_clock_timeout(env, 10, slow);
    st = fiber.tky_coro_drive_sync(ctx.?, env, to_frame, &res);
    std.debug.assert(st == abi.TKY_DONE_ERR and rc.tky_box_tag(res.value) == abi.BUILTIN_TIMEOUT_ERROR_TAG);
    rc.release(res.value);
    rc.release(fast);
    rc.release(slow);

    // 4. Stackless deferred, bounded queue, semaphore
    const d = fiber.tky_deferred_make();
    const d_caps = [_]abi.TkyVal{d};
    const d_waiter = rc.tky_closure_new_coro(dummyLegacy, deferredWaitCreate, abi.TKY_CLOS_FLAG_NONE, 1, &d_caps);
    var fh_out: abi.TkyOutcome = .{};
    st = fiber.tky_fiber_fork(ctx.?, env, d_waiter, &fh_out);
    std.debug.assert(st == abi.TKY_DONE_OK);
    _ = fiber.tky_clock_sleep_ms(ctx.?, 3);
    std.debug.assert(fiber.tky_deferred_succeed(d, abi.tkyInt(123)));
    st = fiber.tky_fiber_join(ctx.?, fh_out.value, &res);
    std.debug.assert(st == abi.TKY_DONE_OK and res.value.payload.i64_val == 123);
    rc.release(fh_out.value);
    rc.release(d_waiter);
    rc.release(d);

    const q = fiber.tky_queue_bounded(1);
    const q_caps1 = [_]abi.TkyVal{ q, abi.tkyInt(10) };
    const q_caps2 = [_]abi.TkyVal{ q, abi.tkyInt(20) };
    const q_q = [_]abi.TkyVal{q};
    const q_off1 = rc.tky_closure_new_coro(dummyLegacy, queueOfferCreate, abi.TKY_CLOS_FLAG_NONE, 2, &q_caps1);
    const q_off2 = rc.tky_closure_new_coro(dummyLegacy, queueOfferCreate, abi.TKY_CLOS_FLAG_NONE, 2, &q_caps2);
    const q_tak1 = rc.tky_closure_new_coro(dummyLegacy, queueTakeCreate, abi.TKY_CLOS_FLAG_NONE, 1, &q_q);
    const q_tak2 = rc.tky_closure_new_coro(dummyLegacy, queueTakeCreate, abi.TKY_CLOS_FLAG_NONE, 1, &q_q);
    const q_list_arr = [_]abi.TkyVal{ q_off1, q_off2, q_tak1, q_tak2 };
    const q_list = collections.tky_array_new(4, &q_list_arr);
    st = fiber.tky_coro_drive_sync(ctx.?, env, fiber.tky_coro_new_fiber_all_array(env, q_list), &res);
    std.debug.assert(st == abi.TKY_DONE_OK);
    std.debug.assert(fiber.tky_queue_size(q) == 0);
    rc.release(res.value);
    rc.release(q_list);
    for (q_list_arr) |v| rc.release(v);
    rc.release(q);

    const sem = fiber.tky_semaphore_make(1);
    const sem_in_use = rc.tky_ref_new(0);
    const sem_max = rc.tky_ref_new(0);
    const SemBody = struct {
        const Frame = struct { hdr: abi.TkyCoroFrame, cur: abi.TkyVal, max: abi.TkyVal };
        fn r(c2: ?*abi.TkyFiberCtx, _: ?*const abi.TkyEnv, raw: ?*abi.TkyCoroFrame, _: c_int, _: abi.TkyVal, os2: ?*c_int, ov2: ?*abi.TkyOutcome) callconv(.c) c_int {
            const f: *Frame = @ptrCast(@alignCast(raw.?));
            if (f.hdr.state == 0) {
                const now = rc.tky_ref_inc(f.cur);
                if (now > rc.tky_ref_get(f.max)) rc.tky_ref_set(f.max, now);
                return fiber.tky_coro_park_sleep_ms(c2.?, 2, 1, &f.hdr, os2.?, ov2.?);
            }
            rc.tky_ref_set(f.cur, rc.tky_ref_get(f.cur) - 1);
            os2.?.* = abi.TKY_DONE_OK;
            ov2.?.value = abi.tkyUnit();
            return abi.TKY_CORO_READY;
        }
        fn drp(raw: ?*abi.TkyCoroFrame) callconv(.c) void {
            const f: *Frame = @ptrCast(@alignCast(raw.?));
            rc.release(f.cur);
            rc.release(f.max);
            rc.tky_coro_free(@ptrCast(f), @sizeOf(Frame));
        }
        fn mk(caps: ?[*]const abi.TkyVal, _: u32, _: ?[*]const abi.TkyVal) callconv(.c) ?*abi.TkyCoroFrame {
            const f: *Frame = @ptrCast(@alignCast(rc.tky_coro_alloc(@sizeOf(Frame)).?));
            f.* = .{ .hdr = .{ .resume_fn = r, .drop_fn = drp }, .cur = rc.retain(caps.?[0]), .max = rc.retain(caps.?[1]) };
            return &f.hdr;
        }
    };
    const sb_caps = [_]abi.TkyVal{ sem_in_use, sem_max };
    const sem_body = rc.tky_closure_new_coro(dummyLegacy, SemBody.mk, abi.TKY_CLOS_FLAG_NONE, 2, &sb_caps);
    const sem_wrap_mk = struct {
        const Frame = struct { hdr: abi.TkyCoroFrame, sem: abi.TkyVal, body: abi.TkyVal };
        fn r(c2: ?*abi.TkyFiberCtx, e2: ?*const abi.TkyEnv, raw: ?*abi.TkyCoroFrame, _: c_int, _: abi.TkyVal, _: ?*c_int, _: ?*abi.TkyOutcome) callconv(.c) c_int {
            const f: *Frame = @ptrCast(@alignCast(raw.?));
            return fiber.tky_coro_replace_frame(c2.?, fiber.tky_coro_new_sem_with_permits(e2, f.sem, 1, f.body), &f.hdr);
        }
        fn drp(raw: ?*abi.TkyCoroFrame) callconv(.c) void {
            const f: *Frame = @ptrCast(@alignCast(raw.?));
            rc.release(f.sem);
            rc.release(f.body);
            rc.tky_coro_free(@ptrCast(f), @sizeOf(Frame));
        }
        fn mk(caps: ?[*]const abi.TkyVal, _: u32, _: ?[*]const abi.TkyVal) callconv(.c) ?*abi.TkyCoroFrame {
            const f: *Frame = @ptrCast(@alignCast(rc.tky_coro_alloc(@sizeOf(Frame)).?));
            f.* = .{ .hdr = .{ .resume_fn = r, .drop_fn = drp }, .sem = rc.retain(caps.?[0]), .body = rc.retain(caps.?[1]) };
            return &f.hdr;
        }
    }.mk;
    const sw_caps = [_]abi.TkyVal{ sem, sem_body };
    const sw = rc.tky_closure_new_coro(dummyLegacy, sem_wrap_mk, abi.TKY_CLOS_FLAG_NONE, 2, &sw_caps);
    const sw_arr = [_]abi.TkyVal{ sw, sw, sw, sw };
    const sw_list = collections.tky_array_new(4, &sw_arr);
    st = fiber.tky_coro_drive_sync(ctx.?, env, fiber.tky_coro_new_fiber_all_array(env, sw_list), &res);
    std.debug.assert(st == abi.TKY_DONE_OK and rc.tky_ref_get(sem_max) == 1);
    rc.release(res.value);
    rc.release(sw_list);
    rc.release(sw);
    rc.release(sem_body);
    rc.release(sem_max);
    rc.release(sem_in_use);
    rc.release(sem);

    // 5. Stackless scope_acquire_release + ensuring + on_interrupt with suspending masked finalizers
    const log = rc.tky_ref_new(0);
    const acq_caps = [_]abi.TkyVal{ log, abi.tkyInt(1), abi.tkyBool(false) };
    const fin_caps = [_]abi.TkyVal{ log, abi.tkyInt(2), abi.tkyBool(true) };
    const int_caps = [_]abi.TkyVal{ log, abi.tkyInt(3), abi.tkyBool(true) };
    const acq_fn = rc.tky_closure_new_coro(dummyLegacy, yieldMaskCreate, abi.TKY_CLOS_FLAG_NONE, 3, &acq_caps);
    const fin_fn = rc.tky_closure_new_coro(dummyLegacy, yieldMaskCreate, abi.TKY_CLOS_FLAG_NONE, 3, &fin_caps);
    const int_fn = rc.tky_closure_new_coro(dummyLegacy, yieldMaskCreate, abi.TKY_CLOS_FLAG_NONE, 3, &int_caps);
    const err_body = rc.tky_closure_new_coro(dummyLegacy, failErrCreate, abi.TKY_CLOS_FLAG_NONE, 0, null);
    st = fiber.tky_coro_drive_sync(ctx.?, env, fiber.tky_coro_new_scope_ensuring(env, err_body, fin_fn), &res);
    std.debug.assert(st == abi.TKY_DONE_ERR and rc.tky_ref_get(log) == 2);
    std.debug.assert(@atomicLoad(u32, &ctx.?.cancel_mask_depth, .acquire) == 0);
    st = fiber.tky_coro_drive_sync(ctx.?, env, fiber.tky_coro_new_scope_acquire_release(env, acq_fn, fin_fn, err_body), &res);
    std.debug.assert(st == abi.TKY_DONE_ERR and rc.tky_ref_get(log) == 212);
    std.debug.assert(@atomicLoad(u32, &ctx.?.cancel_mask_depth, .acquire) == 0);
    st = fiber.tky_coro_drive_sync(ctx.?, env, fiber.tky_coro_new_scope_on_interrupt(env, err_body, int_fn), &res);
    std.debug.assert(st == abi.TKY_DONE_ERR and rc.tky_ref_get(log) == 212); // not cancelled, hook skipped
    rc.release(err_body);
    rc.release(int_fn);
    rc.release(fin_fn);
    rc.release(acq_fn);
    rc.release(log);

    // 6. Layer provide (pure) + non-coro SYNC_SAFE closure runs inline (no coro frame)
    const sync_cap = abi.tkyInt(100);
    const sync_cls = rc.tky_closure_new_coro(syncSafeFn, null, abi.TKY_CLOS_FLAG_SYNC_SAFE, 1, @ptrCast(&sync_cap));
    const one_arg = [_]abi.TkyVal{abi.tkyInt(5)};
    std.debug.assert(fiber.tky_coro_from_closure(sync_cls, 1, &one_arg) == null);
    const layer = rc.tky_layer_single(2, abi.tkyInt(7));
    const BodyWrap = struct {
        const Frame = struct { hdr: abi.TkyCoroFrame, cls: abi.TkyVal };
        fn r(c2: ?*abi.TkyFiberCtx, e2: ?*const abi.TkyEnv, raw: ?*abi.TkyCoroFrame, _: c_int, _: abi.TkyVal, os2: ?*c_int, ov2: ?*abi.TkyOutcome) callconv(.c) c_int {
            const f: *Frame = @ptrCast(@alignCast(raw.?));
            const arg = [_]abi.TkyVal{abi.tkyInt(5)};
            os2.?.* = rc.tky_closure_call(c2, e2, f.cls, 1, &arg, ov2);
            return abi.TKY_CORO_READY;
        }
        fn drp(raw: ?*abi.TkyCoroFrame) callconv(.c) void {
            const f: *Frame = @ptrCast(@alignCast(raw.?));
            rc.release(f.cls);
            rc.tky_coro_free(@ptrCast(f), @sizeOf(Frame));
        }
        fn mk(caps: ?[*]const abi.TkyVal, _: u32, _: ?[*]const abi.TkyVal) callconv(.c) ?*abi.TkyCoroFrame {
            const f: *Frame = @ptrCast(@alignCast(rc.tky_coro_alloc(@sizeOf(Frame)).?));
            f.* = .{ .hdr = .{ .resume_fn = r, .drop_fn = drp }, .cls = rc.retain(caps.?[0]) };
            return &f.hdr;
        }
    };
    const bw = rc.tky_closure_new_coro(dummyLegacy, BodyWrap.mk, abi.TKY_CLOS_FLAG_NONE, 1, @ptrCast(&sync_cls));
    st = rc.tky_closure_call(ctx, env, sync_cls, 1, &one_arg, &res);
    std.debug.assert(st == abi.TKY_DONE_OK and res.value.payload.i64_val == 105);
    st = fiber.tky_coro_drive_sync(ctx.?, env, fiber.tky_coro_new_layer_provide(env, layer, bw), &res);
    std.debug.assert(st == abi.TKY_DONE_OK and res.value.payload.i64_val == 112);
    rc.release(bw);
    rc.release(layer);
    rc.release(sync_cls);
    rc.release(ref_cnt);

    // 8. schedule_retry with stackless body
    const retry_cnt = rc.tky_ref_new(0);
    const RetryBody = struct {
        const Frame = struct { hdr: abi.TkyCoroFrame, cnt: abi.TkyVal };
        fn r(_: ?*abi.TkyFiberCtx, _: ?*const abi.TkyEnv, raw: ?*abi.TkyCoroFrame, _: c_int, _: abi.TkyVal, os2: ?*c_int, ov2: ?*abi.TkyOutcome) callconv(.c) c_int {
            const f: *Frame = @ptrCast(@alignCast(raw.?));
            const n = rc.tky_ref_inc(f.cnt);
            if (n < 3) {
                os2.?.* = abi.TKY_DONE_ERR;
                ov2.?.value = abi.tkyInt(-1);
            } else {
                os2.?.* = abi.TKY_DONE_OK;
                ov2.?.value = abi.tkyInt(n);
            }
            return abi.TKY_CORO_READY;
        }
        fn drp(raw: ?*abi.TkyCoroFrame) callconv(.c) void {
            const f: *Frame = @ptrCast(@alignCast(raw.?));
            rc.release(f.cnt);
            rc.tky_coro_free(@ptrCast(f), @sizeOf(Frame));
        }
        fn mk(caps: ?[*]const abi.TkyVal, _: u32, _: ?[*]const abi.TkyVal) callconv(.c) ?*abi.TkyCoroFrame {
            const f: *Frame = @ptrCast(@alignCast(rc.tky_coro_alloc(@sizeOf(Frame)).?));
            f.* = .{ .hdr = .{ .resume_fn = r, .drop_fn = drp }, .cnt = rc.retain(caps.?[0]) };
            return &f.hdr;
        }
    };
    const rbody = rc.tky_closure_new_coro(dummyLegacy, RetryBody.mk, abi.TKY_CLOS_FLAG_NONE, 1, @ptrCast(&retry_cnt));
    const sched = fiber.tky_schedule_recurs(4);
    st = fiber.tky_coro_drive_sync(ctx.?, env, fiber.tky_coro_new_schedule_retry(env, sched, rbody), &res);
    std.debug.assert(st == abi.TKY_DONE_OK and res.value.payload.i64_val == 3);
    rc.release(sched);
    rc.release(rbody);
    rc.release(retry_cnt);

    out.?.value = abi.tkyUnit();
    return abi.TKY_DONE_OK;
}

test "stackless_runtime: compact sizes, stackless combinators, inline sync closures, zero leaks" {
    _ = c.pthread_mutex_lock(&g_rt_test_mu);
    defer _ = c.pthread_mutex_unlock(&g_rt_test_mu);

    try std.testing.expect(@sizeOf(fiber.TkyFiber) <= 160);
    try std.testing.expectEqual(@as(usize, 40), @sizeOf(abi.TkyCoroFrame));
    try std.testing.expectEqual(@as(usize, 48), @sizeOf(abi.TkyClosure));

    const base = rc.tky_live_allocations();
    _ = setenv("TKY_WORKERS", "4", 1);
    try std.testing.expectEqual(@as(c_int, 0), fiber.tky_runtime_run(hybridMain));
    try std.testing.expectEqual(base, rc.tky_live_allocations());
}

// Track A: Flat unboxed Array Int / Array Float (8 B/elem) tests
// ============================================================================
test "flat_array: alloc/drop, COW, cross-layout eq/hash, NaN/-0.0, demotion, simd, clear" {
    _ = c.pthread_mutex_lock(&g_rt_test_mu);
    defer _ = c.pthread_mutex_unlock(&g_rt_test_mu);

    const base = rc.tky_live_allocations();

    // 1. Empty flat arrays and element size
    const ei = collections.tky_array_empty_i64();
    const ef = collections.tky_array_empty_f64();
    const eb = collections.tky_array_empty();
    try std.testing.expectEqual(abi.TKY_ARRAY_LAYOUT_I64, ei.payload.obj.?.tag);
    try std.testing.expectEqual(abi.TKY_ARRAY_LAYOUT_F64, ef.payload.obj.?.tag);
    try std.testing.expectEqual(abi.TKY_ARRAY_LAYOUT_VAL, eb.payload.obj.?.tag);
    try std.testing.expectEqual(@as(usize, 8), collections.vecElemSize(abi.TKY_ARRAY_LAYOUT_I64));
    try std.testing.expectEqual(@as(usize, 8), collections.vecElemSize(abi.TKY_ARRAY_LAYOUT_F64));
    try std.testing.expectEqual(@as(usize, 16), collections.vecElemSize(abi.TKY_ARRAY_LAYOUT_VAL));
    try std.testing.expect(rc.tky_val_eq(ei, eb));
    try std.testing.expect(rc.tky_val_eq(ei, ef));
    try std.testing.expectEqual(rc.tky_val_hash_i64(ei), rc.tky_val_hash_i64(eb));
    try std.testing.expectEqual(rc.tky_val_hash_i64(ef), rc.tky_val_hash_i64(eb));
    rc.release(ei);
    rc.release(ef);
    rc.release(eb);

    // 2. Empty unique boxed upgrade on push_i64_obj / push_f64_obj; non-empty stays boxed
    const empty_to_i = collections.tky_array_empty();
    const empty_to_i_ptr = empty_to_i.payload.obj;
    const upgraded_i = collections.tky_array_push_i64_obj(empty_to_i_ptr, 42);
    try std.testing.expectEqual(empty_to_i_ptr, upgraded_i);
    try std.testing.expectEqual(abi.TKY_ARRAY_LAYOUT_I64, upgraded_i.tag);
    rc.release(empty_to_i);
    rc.releaseObj(upgraded_i);

    const empty_to_f = collections.tky_array_empty();
    const empty_to_f_ptr = empty_to_f.payload.obj;
    const upgraded_f = collections.tky_array_push_f64_obj(empty_to_f_ptr, 3.5);
    try std.testing.expectEqual(empty_to_f_ptr, upgraded_f);
    try std.testing.expectEqual(abi.TKY_ARRAY_LAYOUT_F64, upgraded_f.tag);
    rc.release(empty_to_f);
    rc.releaseObj(upgraded_f);

    const legacy_elems = [_]abi.TkyVal{ abi.tkyInt(1), abi.tkyInt(2) };
    const legacy_arr = collections.tky_array_new(2, &legacy_elems);
    try std.testing.expectEqual(abi.TKY_ARRAY_LAYOUT_VAL, legacy_arr.payload.obj.?.tag);
    const legacy_pushed = collections.tky_array_push_i64(legacy_arr, 3);
    try std.testing.expectEqual(abi.TKY_ARRAY_LAYOUT_VAL, legacy_pushed.payload.obj.?.tag);
    try std.testing.expectEqual(@as(i64, 3), collections.tky_array_len(legacy_pushed));
    rc.release(legacy_arr);
    rc.release(legacy_pushed);

    // 3. tky_array_new_layout(I64/F64) homogeneous vs mismatch fallback
    const flat_i = collections.tky_array_new_layout(2, &legacy_elems, abi.TKY_ARRAY_LAYOUT_I64);
    try std.testing.expectEqual(abi.TKY_ARRAY_LAYOUT_I64, flat_i.payload.obj.?.tag);
    const boxed_i = collections.tky_array_new(2, &legacy_elems);
    try std.testing.expectEqual(abi.TKY_ARRAY_LAYOUT_VAL, boxed_i.payload.obj.?.tag);
    try std.testing.expect(rc.tky_val_eq(flat_i, boxed_i));
    try std.testing.expect(rc.tky_val_eq(boxed_i, flat_i));
    try std.testing.expectEqual(rc.tky_val_hash_i64(flat_i), rc.tky_val_hash_i64(boxed_i));

    const bad_s = string.tky_str_from_cstr("oops");
    const mixed_elems = [_]abi.TkyVal{ abi.tkyInt(1), bad_s };
    const fallback_i = collections.tky_array_new_layout(2, &mixed_elems, abi.TKY_ARRAY_LAYOUT_I64);
    try std.testing.expectEqual(abi.TKY_ARRAY_LAYOUT_VAL, fallback_i.payload.obj.?.tag);
    rc.release(fallback_i);
    const fallback_f = collections.tky_array_new_layout(2, &mixed_elems, abi.TKY_ARRAY_LAYOUT_F64);
    try std.testing.expectEqual(abi.TKY_ARRAY_LAYOUT_VAL, fallback_f.payload.obj.?.tag);
    rc.release(fallback_f);
    rc.release(bad_s);

    // 4. COW in-place (rc == 1) vs clone (rc > 1), set_i64 Option return, unsafe_set_i64
    const cow0 = rc.tky_cow_reuses();
    const ip0 = collections.tky_array_push_i64(flat_i, 3);
    try std.testing.expectEqual(flat_i.payload.obj, ip0.payload.obj);
    try std.testing.expectEqual(abi.TKY_ARRAY_LAYOUT_I64, ip0.payload.obj.?.tag);
    try std.testing.expect(rc.tky_cow_reuses() >= cow0 + 1);
    rc.release(flat_i);

    const ip1 = collections.tky_array_unsafe_set_i64(ip0, 1, 20);
    try std.testing.expectEqual(ip0.payload.obj, ip1.payload.obj);
    try std.testing.expectEqual(abi.TKY_ARRAY_LAYOUT_I64, ip1.payload.obj.?.tag);
    rc.release(ip0);

    const set_opt_ok = collections.tky_array_set_i64(ip1, 0, 10);
    try std.testing.expectEqual(@as(u32, 1), rc.tky_box_tag(set_opt_ok));
    const set_opt_arr = rc.tky_box_get(set_opt_ok, 0);
    try std.testing.expectEqual(ip1.payload.obj, set_opt_arr.payload.obj);
    try std.testing.expectEqual(@as(i64, 10), collections.tky_array_get(set_opt_arr, 0).payload.i64_val);
    try std.testing.expectEqual(@as(i64, 20), collections.tky_array_get(set_opt_arr, 1).payload.i64_val);
    try std.testing.expectEqual(@as(i64, 3), collections.tky_array_get(set_opt_arr, 2).payload.i64_val);
    rc.release(set_opt_arr);
    rc.release(set_opt_ok);

    try std.testing.expectEqual(@as(u32, 0), rc.tky_box_tag(collections.tky_array_set_i64(ip1, 9, 99)));
    try std.testing.expectEqual(@as(u32, 0), rc.tky_box_tag(collections.tky_array_set_i64(abi.tkyUnit(), 0, 99)));

    // Shared clone preserves flat layout and leaves original untouched
    const shared_i = rc.retain(ip1);
    const cloned_i = collections.tky_array_push_i64(ip1, 40);
    try std.testing.expect(cloned_i.payload.obj != ip1.payload.obj);
    try std.testing.expectEqual(abi.TKY_ARRAY_LAYOUT_I64, cloned_i.payload.obj.?.tag);
    try std.testing.expectEqual(@as(i64, 3), collections.tky_array_len(ip1));
    try std.testing.expectEqual(@as(i64, 4), collections.tky_array_len(cloned_i));
    const set_opt_shared = collections.tky_array_set_i64(ip1, 2, 300);
    const set_shared_arr = rc.tky_box_get(set_opt_shared, 0);
    try std.testing.expect(set_shared_arr.payload.obj != ip1.payload.obj);
    try std.testing.expectEqual(abi.TKY_ARRAY_LAYOUT_I64, set_shared_arr.payload.obj.?.tag);
    try std.testing.expectEqual(@as(i64, 3), collections.tky_array_get(ip1, 2).payload.i64_val);
    try std.testing.expectEqual(@as(i64, 300), collections.tky_array_get(set_shared_arr, 2).payload.i64_val);
    rc.release(set_shared_arr);
    rc.release(set_opt_shared);

    // Mismatched generic push on shared flat array clones boxed without mutating original
    const tag_s = string.tky_str_from_cstr("demote");
    const demoted_shared = collections.tky_array_push(ip1, tag_s);
    try std.testing.expectEqual(abi.TKY_ARRAY_LAYOUT_VAL, demoted_shared.payload.obj.?.tag);
    try std.testing.expectEqual(abi.TKY_ARRAY_LAYOUT_I64, ip1.payload.obj.?.tag);
    try std.testing.expectEqual(@as(i64, 4), collections.tky_array_len(demoted_shared));
    rc.release(demoted_shared);
    rc.release(shared_i);

    // Mismatched generic set on unique flat array promotes in-place to boxed
    const demoted_ip = collections.tky_array_set(ip1, 0, tag_s);
    try std.testing.expectEqual(ip1.payload.obj, demoted_ip.payload.obj);
    try std.testing.expectEqual(abi.TKY_ARRAY_LAYOUT_VAL, demoted_ip.payload.obj.?.tag);
    const got_s = collections.tky_array_get(demoted_ip, 0);
    try std.testing.expect(strEqBytes(got_s, "demote"));
    rc.release(got_s);
    rc.release(demoted_ip);
    rc.release(ip1);
    rc.release(tag_s);

    // Mismatched typed push (f64 into flat i64) promotes fail-closed to boxed
    const cross_pushed = collections.tky_array_push_f64(cloned_i, 1.25);
    try std.testing.expectEqual(abi.TKY_ARRAY_LAYOUT_VAL, cross_pushed.payload.obj.?.tag);
    try std.testing.expectEqual(@as(i64, 5), collections.tky_array_len(cross_pushed));
    rc.release(cross_pushed);
    rc.release(cloned_i);
    rc.release(boxed_i);

    // 5. Flat F64: NaN != NaN (even self), -0.0 == +0.0, cross-layout hash parity
    const f_elems_pos = [_]abi.TkyVal{ abi.tkyF64(1.5), abi.tkyF64(0.0) };
    const f_elems_neg = [_]abi.TkyVal{ abi.tkyF64(1.5), abi.tkyF64(-0.0) };
    const flat_f_pos = collections.tky_array_new_layout(2, &f_elems_pos, abi.TKY_ARRAY_LAYOUT_F64);
    const flat_f_neg = collections.tky_array_new_layout(2, &f_elems_neg, abi.TKY_ARRAY_LAYOUT_F64);
    const boxed_f_pos = collections.tky_array_new(2, &f_elems_pos);
    try std.testing.expectEqual(abi.TKY_ARRAY_LAYOUT_F64, flat_f_pos.payload.obj.?.tag);
    try std.testing.expectEqual(abi.TKY_ARRAY_LAYOUT_F64, flat_f_neg.payload.obj.?.tag);
    try std.testing.expect(rc.tky_val_eq(flat_f_pos, flat_f_neg));
    try std.testing.expect(rc.tky_val_eq(flat_f_neg, boxed_f_pos));
    try std.testing.expectEqual(rc.tky_val_hash_i64(flat_f_pos), rc.tky_val_hash_i64(flat_f_neg));
    try std.testing.expectEqual(rc.tky_val_hash_i64(flat_f_neg), rc.tky_val_hash_i64(boxed_f_pos));
    rc.release(flat_f_pos);
    rc.release(boxed_f_pos);

    const nan_elems = [_]abi.TkyVal{abi.tkyF64(std.math.nan(f64))};
    const flat_nan = collections.tky_array_new_layout(1, &nan_elems, abi.TKY_ARRAY_LAYOUT_F64);
    const boxed_nan = collections.tky_array_new(1, &nan_elems);
    try std.testing.expect(!rc.tky_val_eq(flat_nan, flat_nan));
    try std.testing.expect(!rc.tky_val_eq(boxed_nan, boxed_nan));
    try std.testing.expect(!rc.tky_val_eq(flat_nan, boxed_nan));
    rc.release(flat_nan);
    rc.release(boxed_nan);

    // 6. Concat (same layout preserves flat; mixed promotes to boxed), concat_chunks, slice, filter, map, fold
    const ci1_e = collections.tky_array_empty_i64();
    const ci1_a = collections.tky_array_push_i64(ci1_e, 7);
    rc.release(ci1_e);
    const ci2_e = collections.tky_array_empty_i64();
    const ci2_a = collections.tky_array_push_i64(ci2_e, 8);
    rc.release(ci2_e);
    const ci_cat = collections.tky_array_concat(ci1_a, ci2_a);
    try std.testing.expectEqual(abi.TKY_ARRAY_LAYOUT_I64, ci_cat.payload.obj.?.tag);
    try std.testing.expectEqual(@as(i64, 2), collections.tky_array_len(ci_cat));
    const ci_sl = collections.tky_array_slice_clamped(ci_cat, 1, 2);
    try std.testing.expectEqual(abi.TKY_ARRAY_LAYOUT_I64, ci_sl.payload.obj.?.tag);
    try std.testing.expectEqual(@as(i64, 8), collections.tky_array_get_or(ci_sl, 0, abi.tkyInt(-1)).payload.i64_val);
    rc.release(ci_sl);

    // Filter preserves flat layout; map and fold read flat elements cleanly
    const fns = struct {
        fn isEven(_: ?*abi.TkyFiberCtx, _: ?*const abi.TkyEnv, _: ?[*]const abi.TkyVal, _: u32, argv: ?[*]const abi.TkyVal, out: ?*abi.TkyOutcome) callconv(.c) c_int {
            out.?.value = abi.tkyBool(@rem(argv.?[0].payload.i64_val, 2) == 0);
            return abi.TKY_DONE_OK;
        }
        fn addOne(_: ?*abi.TkyFiberCtx, _: ?*const abi.TkyEnv, _: ?[*]const abi.TkyVal, _: u32, argv: ?[*]const abi.TkyVal, out: ?*abi.TkyOutcome) callconv(.c) c_int {
            out.?.value = abi.tkyInt(argv.?[0].payload.i64_val + 1);
            return abi.TKY_DONE_OK;
        }
        fn sum(_: ?*abi.TkyFiberCtx, _: ?*const abi.TkyEnv, _: ?[*]const abi.TkyVal, _: u32, argv: ?[*]const abi.TkyVal, out: ?*abi.TkyOutcome) callconv(.c) c_int {
            out.?.value = abi.tkyInt(argv.?[0].payload.i64_val + argv.?[1].payload.i64_val);
            return abi.TKY_DONE_OK;
        }
        fn idxPlus(_: ?*abi.TkyFiberCtx, _: ?*const abi.TkyEnv, _: ?[*]const abi.TkyVal, _: u32, argv: ?[*]const abi.TkyVal, out: ?*abi.TkyOutcome) callconv(.c) c_int {
            out.?.value = abi.tkyInt(argv.?[0].payload.i64_val + argv.?[1].payload.i64_val);
            return abi.TKY_DONE_OK;
        }
    };
    var fctx: abi.TkyFiberCtx = .{ .reductions = 100 };
    const fenv: abi.TkyEnv = .{};
    var fout: abi.TkyOutcome = .{};
    const cls_even = rc.tky_closure_new(fns.isEven, 0, null);
    try std.testing.expectEqual(abi.TKY_DONE_OK, collections.tky_array_filter(&fctx, &fenv, cls_even, ci_cat, &fout));
    try std.testing.expectEqual(abi.TKY_ARRAY_LAYOUT_I64, fout.value.payload.obj.?.tag);
    try std.testing.expectEqual(@as(i64, 1), collections.tky_array_len(fout.value));
    try std.testing.expectEqual(@as(i64, 8), collections.tky_array_get(fout.value, 0).payload.i64_val);
    rc.release(fout.value);
    rc.release(cls_even);

    const cls_inc = rc.tky_closure_new(fns.addOne, 0, null);
    try std.testing.expectEqual(abi.TKY_DONE_OK, collections.tky_array_map(&fctx, &fenv, cls_inc, ci_cat, &fout));
    try std.testing.expectEqual(@as(i64, 8), collections.tky_array_get(fout.value, 0).payload.i64_val);
    try std.testing.expectEqual(@as(i64, 9), collections.tky_array_get(fout.value, 1).payload.i64_val);
    rc.release(fout.value);
    rc.release(cls_inc);

    const cls_sum = rc.tky_closure_new(fns.sum, 0, null);
    try std.testing.expectEqual(abi.TKY_DONE_OK, collections.tky_array_fold(&fctx, &fenv, cls_sum, abi.tkyInt(0), ci_cat, &fout));
    try std.testing.expectEqual(@as(i64, 15), fout.value.payload.i64_val);
    rc.release(cls_sum);

    const cls_idx = rc.tky_closure_new(fns.idxPlus, 0, null);
    try std.testing.expectEqual(abi.TKY_DONE_OK, collections.tky_array_map_with_index(&fctx, &fenv, cls_idx, ci_cat, &fout));
    try std.testing.expectEqual(@as(i64, 7), collections.tky_array_get(fout.value, 0).payload.i64_val);
    try std.testing.expectEqual(@as(i64, 9), collections.tky_array_get(fout.value, 1).payload.i64_val);
    rc.release(fout.value);
    rc.release(cls_idx);

    const mixed_cat = collections.tky_array_concat(ci_cat, flat_f_neg);
    try std.testing.expectEqual(abi.TKY_ARRAY_LAYOUT_VAL, mixed_cat.payload.obj.?.tag);
    try std.testing.expectEqual(@as(i64, 4), collections.tky_array_len(mixed_cat));
    rc.release(ci1_a);
    rc.release(ci2_a);
    rc.release(ci_cat);

    // concat_chunks homogeneous flat vs mixed
    const ch_a0 = collections.tky_array_empty_i64();
    const ch_a = collections.tky_array_push_i64(ch_a0, 1);
    rc.release(ch_a0);
    const ch_b0 = collections.tky_array_empty_i64();
    const ch_b = collections.tky_array_push_i64(ch_b0, 2);
    rc.release(ch_b0);
    const outer_hom = collections.tky_array_new(2, &[_]abi.TkyVal{ ch_a, ch_b });
    const cat_hom = collections.tky_array_concat_chunks(outer_hom);
    try std.testing.expectEqual(abi.TKY_ARRAY_LAYOUT_I64, cat_hom.payload.obj.?.tag);
    try std.testing.expectEqual(@as(i64, 2), collections.tky_array_len(cat_hom));
    rc.release(cat_hom);
    rc.release(outer_hom);

    const outer_mix = collections.tky_array_new(2, &[_]abi.TkyVal{ ch_a, flat_f_neg });
    const cat_mix = collections.tky_array_concat_chunks(outer_mix);
    try std.testing.expectEqual(abi.TKY_ARRAY_LAYOUT_VAL, cat_mix.payload.obj.?.tag);
    try std.testing.expectEqual(@as(i64, 3), collections.tky_array_len(cat_mix));
    rc.release(cat_mix);
    rc.release(outer_mix);
    rc.release(ch_a);
    rc.release(ch_b);
    rc.release(mixed_cat);
    rc.release(flat_f_neg);

    // 7. MutableArray flat i64 / f64, with_capacity clamps, O(1) clear, pop, demotion, freeze
    const mi_neg = collections.tky_mut_array_with_capacity_i64(-5);
    const mi_huge = collections.tky_mut_array_with_capacity_i64(16_777_217);
    const mi_neg_v: *abi.TkyVec = @ptrCast(@alignCast(mi_neg.payload.obj.?));
    const mi_huge_v: *abi.TkyVec = @ptrCast(@alignCast(mi_huge.payload.obj.?));
    try std.testing.expectEqual(@as(usize, 0), mi_neg_v.cap);
    try std.testing.expectEqual(@as(usize, 0), mi_neg_v.len);
    try std.testing.expectEqual(@as(usize, 0), mi_huge_v.cap);
    try std.testing.expectEqual(@as(usize, 0), mi_huge_v.len);
    rc.release(mi_neg);
    rc.release(mi_huge);

    const mi = collections.tky_mut_array_new_i64();
    const mi_v: *abi.TkyVec = @ptrCast(@alignCast(mi.payload.obj.?));
    try std.testing.expectEqual(abi.TKY_ARRAY_LAYOUT_I64, mi_v.hdr.tag);
    for (0..12) |k| collections.tky_mut_array_push_i64_slow(mi_v, @intCast(k * 10));
    try std.testing.expectEqual(@as(usize, 12), mi_v.len);
    try std.testing.expectEqual(@as(i64, 50), collections.tky_mut_array_get_or(mi, 5, abi.tkyInt(-1)).payload.i64_val);
    const popped = collections.tky_mut_array_pop(mi);
    try std.testing.expectEqual(@as(u32, 1), rc.tky_box_tag(popped));
    try std.testing.expectEqual(@as(i64, 110), rc.tky_box_get(popped, 0).payload.i64_val);
    rc.release(popped);
    const cap_before_clear = mi_v.cap;
    collections.tky_mut_array_clear(mi);
    try std.testing.expectEqual(@as(usize, 0), mi_v.len);
    try std.testing.expectEqual(cap_before_clear, mi_v.cap);
    try std.testing.expectEqual(abi.TKY_ARRAY_LAYOUT_I64, mi_v.hdr.tag);
    try std.testing.expectEqual(@as(u32, 0), rc.tky_box_tag(collections.tky_mut_array_pop(mi)));
    collections.tky_mut_array_push_i64_slow(mi_v, 9);
    collections.tky_mut_array_push(mi, abi.tkyF64(1.0)); // mismatch promotes to boxed
    try std.testing.expectEqual(abi.TKY_ARRAY_LAYOUT_VAL, mi_v.hdr.tag);
    try std.testing.expectEqual(@as(usize, 2), mi_v.len);
    rc.release(mi);

    // Generic mut_array_with_capacity (data != null) stays boxed on push_i64_slow
    const mb_cap = collections.tky_mut_array_with_capacity(4);
    const mb_cap_v: *abi.TkyVec = @ptrCast(@alignCast(mb_cap.payload.obj.?));
    collections.tky_mut_array_push_i64_slow(mb_cap_v, 77);
    try std.testing.expectEqual(abi.TKY_ARRAY_LAYOUT_VAL, mb_cap_v.hdr.tag);
    try std.testing.expectEqual(@as(i64, 77), collections.tky_mut_array_get_or(mb_cap, 0, abi.tkyInt(-1)).payload.i64_val);
    rc.release(mb_cap);

    // 8. MutableArray f64 -> freeze in-place -> tky_simd_from_array + shared promotion
    const mf = collections.tky_mut_array_with_capacity_f64(4);
    const mf_v: *abi.TkyVec = @ptrCast(@alignCast(mf.payload.obj.?));
    const expected_f64 = [_]f64{ 1.25, -2.5, 3.75, 4.0 };
    for (expected_f64) |x| collections.tky_mut_array_push_f64_slow(mf_v, x);
    const frozen_f = collections.tky_mut_array_to_array(mf);
    try std.testing.expectEqual(mf.payload.obj, frozen_f.payload.obj);
    try std.testing.expectEqual(abi.TKY_ARRAY_LAYOUT_F64, frozen_f.payload.obj.?.tag);
    var out_f64: [4]f64 = @splat(0.0);
    buffer.tky_simd_from_array(frozen_f, @intFromEnum(abi.TkySimdElem.f64), 4, &out_f64);
    try std.testing.expectEqualSlices(f64, &expected_f64, &out_f64);
    rc.tky_promote_shared_val(frozen_f);
    try std.testing.expectEqual(abi.SHARED_ATOMIC, abi.objMeta(frozen_f.payload.obj.?).shared);
    rc.release(mf);
    rc.release(frozen_f);

    // Also test tky_simd_from_array on flat i64 array
    const mi2 = collections.tky_mut_array_new_i64();
    const mi2_v: *abi.TkyVec = @ptrCast(@alignCast(mi2.payload.obj.?));
    const expected_i64 = [_]i64{ -10, 20, -30, 40 };
    for (expected_i64) |x| collections.tky_mut_array_push_i64_slow(mi2_v, x);
    const frozen_i = collections.tky_mut_array_to_array(mi2);
    var out_i64: [4]i64 = @splat(0);
    buffer.tky_simd_from_array(frozen_i, @intFromEnum(abi.TkySimdElem.i64), 4, &out_i64);
    try std.testing.expectEqualSlices(i64, &expected_i64, &out_i64);
    rc.release(mi2);
    rc.release(frozen_i);

    try std.testing.expectEqual(base, rc.tky_live_allocations());
}

noinline fn deepStackProbe(depth: usize, acc: i64) i64 {
    var buf: [4096]u8 = @splat(@intCast(depth & 0xff));
    std.mem.doNotOptimizeAway(&buf);
    if (depth == 0) return acc + @as(i64, buf[0]) + @as(i64, buf[4095]);
    return deepStackProbe(depth - 1, acc + @as(i64, buf[0]));
}

fn deepStackCoroCreate(captures: ?[*]const abi.TkyVal, _: u32, _: ?[*]const abi.TkyVal) callconv(.c) ?*abi.TkyCoroFrame {
    const S = struct {
        const Frame = struct { hdr: abi.TkyCoroFrame, depth: usize };
        fn res(_: ?*abi.TkyFiberCtx, _: ?*const abi.TkyEnv, raw: ?*abi.TkyCoroFrame, _: c_int, _: abi.TkyVal, out_status: ?*c_int, out_val: ?*abi.TkyOutcome) callconv(.c) c_int {
            const f: *Frame = @ptrCast(@alignCast(raw.?));
            out_status.?.* = abi.TKY_DONE_OK;
            out_val.?.value = abi.tkyInt(deepStackProbe(f.depth, 0));
            return abi.TKY_CORO_READY;
        }
        fn drp(raw: ?*abi.TkyCoroFrame) callconv(.c) void {
            rc.tky_coro_free(@ptrCast(raw.?), @sizeOf(Frame));
        }
    };
    const f: *S.Frame = @ptrCast(@alignCast(rc.tky_coro_alloc(@sizeOf(S.Frame)).?));
    f.* = .{ .hdr = .{ .resume_fn = S.res, .drop_fn = S.drp }, .depth = @intCast(captures.?[0].payload.i64_val) };
    return &f.hdr;
}

fn deepStackMain(ctx: ?*abi.TkyFiberCtx, env: ?*const abi.TkyEnv, out: ?*abi.TkyOutcome) callconv(.c) c_int {
    const depth: usize = 200;
    const caps = [_]abi.TkyVal{abi.tkyInt(@intCast(depth))};
    const l_thunk = rc.tky_closure_new_coro(dummyLegacy, deepStackCoroCreate, abi.TKY_CLOS_FLAG_NONE, 1, &caps);
    const r_thunk = rc.tky_closure_new_coro(dummyLegacy, deepStackCoroCreate, abi.TKY_CLOS_FLAG_NONE, 1, &caps);
    const zip_frame = fiber.tky_coro_new_fiber_zip(env, l_thunk, r_thunk);
    var res: abi.TkyOutcome = .{};
    const st = fiber.tky_coro_drive_sync(ctx.?, env, zip_frame, &res);
    const expected = deepStackProbe(depth, 0);
    std.debug.assert(st == abi.TKY_DONE_OK);
    std.debug.assert(rc.tky_box_get(res.value, 0).payload.i64_val == expected);
    std.debug.assert(rc.tky_box_get(res.value, 1).payload.i64_val == expected);
    rc.release(res.value);
    rc.release(l_thunk);
    rc.release(r_thunk);
    out.?.value = abi.tkyUnit();
    return abi.TKY_DONE_OK;
}

test "worker pthread stack supports >768 KiB stackless coroutine recursion" {
    const base = rc.tky_live_allocations();
    const exit_rc = fiber.tky_runtime_run(deepStackMain);
    try std.testing.expectEqual(@as(c_int, 0), exit_rc);
    try std.testing.expectEqual(base, rc.tky_live_allocations());
}

fn syncDriveInnerResume(
    ctx: ?*abi.TkyFiberCtx,
    _: ?*const abi.TkyEnv,
    raw: ?*abi.TkyCoroFrame,
    _: c_int,
    _: abi.TkyVal,
    out_status: ?*c_int,
    out_val: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    const f = raw.?;
    if (f.state == 0) {
        return fiber.tky_coro_park_yield(ctx.?, 1, f);
    }
    const st = fiber.tky_safepoint_slow(ctx.?);
    std.debug.assert(st == abi.TKY_DONE_OK);
    out_status.?.* = abi.TKY_DONE_OK;
    out_val.?.value = abi.tkyInt(99);
    return abi.TKY_CORO_READY;
}

fn syncDriveInnerDrop(raw: ?*abi.TkyCoroFrame) callconv(.c) void {
    rc.tky_coro_free(@ptrCast(raw.?), @sizeOf(abi.TkyCoroFrame));
}

fn syncDriveWorker(
    ctx: ?*abi.TkyFiberCtx,
    env: ?*const abi.TkyEnv,
    _: ?[*]const abi.TkyVal,
    _: u32,
    _: ?[*]const abi.TkyVal,
    out: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    const frame: *abi.TkyCoroFrame = @ptrCast(@alignCast(rc.tky_coro_alloc(@sizeOf(abi.TkyCoroFrame)).?));
    frame.* = .{ .resume_fn = syncDriveInnerResume, .drop_fn = syncDriveInnerDrop };
    var inner_out: abi.TkyOutcome = .{};
    const st = fiber.tky_coro_drive_sync(ctx.?, env, frame, &inner_out);
    std.debug.assert(st == abi.TKY_DONE_OK);
    std.debug.assert(inner_out.value.payload.i64_val == 99);
    out.?.value = inner_out.value;
    return abi.TKY_DONE_OK;
}

fn syncDriveMain(ctx: ?*abi.TkyFiberCtx, env: ?*const abi.TkyEnv, out: ?*abi.TkyOutcome) callconv(.c) c_int {
    const l_thunk = rc.tky_closure_new_coro(syncDriveWorker, null, abi.TKY_CLOS_FLAG_SYNC_SAFE, 0, null);
    const r_thunk = rc.tky_closure_new_coro(syncDriveWorker, null, abi.TKY_CLOS_FLAG_SYNC_SAFE, 0, null);
    const zip_frame = fiber.tky_coro_new_fiber_zip(env, l_thunk, r_thunk);
    var res: abi.TkyOutcome = .{};
    const st = fiber.tky_coro_drive_sync(ctx.?, env, zip_frame, &res);
    std.debug.assert(st == abi.TKY_DONE_OK);
    std.debug.assert(rc.tky_box_get(res.value, 0).payload.i64_val == 99);
    std.debug.assert(rc.tky_box_get(res.value, 1).payload.i64_val == 99);
    rc.release(res.value);
    rc.release(l_thunk);
    rc.release(r_thunk);
    out.?.value = abi.tkyUnit();
    return abi.TKY_DONE_OK;
}

test "tky_coro_drive_sync handles safepoint yield inside a stackless fiber" {
    const base = rc.tky_live_allocations();
    const exit_rc = fiber.tky_runtime_run(syncDriveMain);
    try std.testing.expectEqual(@as(c_int, 0), exit_rc);
    try std.testing.expectEqual(base, rc.tky_live_allocations());
}

const multi_join_payload = "multi-join-retained-fiber-payload-0123456789";

fn multiJoinTargetCreate(_: ?[*]const abi.TkyVal, _: u32, _: ?[*]const abi.TkyVal) callconv(.c) ?*abi.TkyCoroFrame {
    const S = struct {
        const Frame = struct { hdr: abi.TkyCoroFrame };
        fn res(
            c2: ?*abi.TkyFiberCtx,
            _: ?*const abi.TkyEnv,
            raw: ?*abi.TkyCoroFrame,
            _: c_int,
            _: abi.TkyVal,
            os2: ?*c_int,
            ov2: ?*abi.TkyOutcome,
        ) callconv(.c) c_int {
            const f: *Frame = @ptrCast(@alignCast(raw.?));
            if (f.hdr.state == 0) {
                return fiber.tky_coro_park_sleep_ms(c2.?, 10, 1, &f.hdr, os2.?, ov2.?);
            }
            os2.?.* = abi.TKY_DONE_OK;
            ov2.?.value = string.tky_str_new(multi_join_payload.ptr, multi_join_payload.len);
            return abi.TKY_CORO_READY;
        }
        fn drp(raw: ?*abi.TkyCoroFrame) callconv(.c) void {
            rc.tky_coro_free(@ptrCast(raw.?), @sizeOf(Frame));
        }
    };
    const f: *S.Frame = @ptrCast(@alignCast(rc.tky_coro_alloc(@sizeOf(S.Frame)).?));
    f.* = .{ .hdr = .{ .resume_fn = S.res, .drop_fn = S.drp } };
    return &f.hdr;
}

fn multiJoinWaiterCoroCreate(captures: ?[*]const abi.TkyVal, _: u32, _: ?[*]const abi.TkyVal) callconv(.c) ?*abi.TkyCoroFrame {
    const S = struct {
        const Frame = struct { hdr: abi.TkyCoroFrame, handle: abi.TkyVal };
        fn res(
            c2: ?*abi.TkyFiberCtx,
            _: ?*const abi.TkyEnv,
            raw: ?*abi.TkyCoroFrame,
            _: c_int,
            _: abi.TkyVal,
            os2: ?*c_int,
            ov2: ?*abi.TkyOutcome,
        ) callconv(.c) c_int {
            const f: *Frame = @ptrCast(@alignCast(raw.?));
            return fiber.tky_coro_park_join(c2.?, f.handle, 1, &f.hdr, os2.?, ov2.?);
        }
        fn drp(raw: ?*abi.TkyCoroFrame) callconv(.c) void {
            const f: *Frame = @ptrCast(@alignCast(raw.?));
            rc.release(f.handle);
            rc.tky_coro_free(@ptrCast(f), @sizeOf(Frame));
        }
    };
    const f: *S.Frame = @ptrCast(@alignCast(rc.tky_coro_alloc(@sizeOf(S.Frame)).?));
    f.* = .{
        .hdr = .{ .resume_fn = S.res, .drop_fn = S.drp },
        .handle = rc.retain(captures.?[0]),
    };
    return &f.hdr;
}

fn multiJoinWaiterStackful(
    ctx: ?*abi.TkyFiberCtx,
    _: ?*const abi.TkyEnv,
    captures: ?[*]const abi.TkyVal,
    _: u32,
    _: ?[*]const abi.TkyVal,
    out: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    return fiber.tky_fiber_join(ctx.?, captures.?[0], out.?);
}

fn multiJoinMain(ctx: ?*abi.TkyFiberCtx, env: ?*const abi.TkyEnv, out: ?*abi.TkyOutcome) callconv(.c) c_int {
    fiber.tky_proc_set_jobs(4);

    // Sequential double join on a finished fiber returning a heap String.
    const seq_thunk = rc.tky_closure_new_coro(dummyLegacy, multiJoinTargetCreate, abi.TKY_CLOS_FLAG_NONE, 0, null);
    var seq_fh: abi.TkyOutcome = .{};
    std.debug.assert(fiber.tky_fiber_fork(ctx.?, env, seq_thunk, &seq_fh) == abi.TKY_DONE_OK);
    var j1: abi.TkyOutcome = .{};
    var j2: abi.TkyOutcome = .{};
    std.debug.assert(fiber.tky_fiber_join(ctx.?, seq_fh.value, &j1) == abi.TKY_DONE_OK);
    std.debug.assert(fiber.tky_fiber_join(ctx.?, seq_fh.value, &j2) == abi.TKY_DONE_OK);
    std.debug.assert(strEqBytes(j1.value, multi_join_payload));
    std.debug.assert(strEqBytes(j2.value, multi_join_payload));
    rc.release(j1.value);
    rc.release(j2.value);
    rc.release(seq_fh.value);
    rc.release(seq_thunk);

    // Concurrent multi-thread join by both stackful and stackless waiters.
    const target_thunk = rc.tky_closure_new_coro(dummyLegacy, multiJoinTargetCreate, abi.TKY_CLOS_FLAG_NONE, 0, null);
    var target_fh: abi.TkyOutcome = .{};
    std.debug.assert(fiber.tky_fiber_fork(ctx.?, env, target_thunk, &target_fh) == abi.TKY_DONE_OK);
    const caps = [_]abi.TkyVal{target_fh.value};

    var waiter_thunks: [8]abi.TkyVal = undefined;
    var waiter_handles: [8]abi.TkyOutcome = undefined;
    for (0..4) |i| {
        waiter_thunks[i] = rc.tky_closure_new_coro(multiJoinWaiterStackful, null, abi.TKY_CLOS_FLAG_NONE, 1, &caps);
        std.debug.assert(fiber.tky_fiber_fork(ctx.?, env, waiter_thunks[i], &waiter_handles[i]) == abi.TKY_DONE_OK);
    }
    for (4..8) |i| {
        waiter_thunks[i] = rc.tky_closure_new_coro(dummyLegacy, multiJoinWaiterCoroCreate, abi.TKY_CLOS_FLAG_NONE, 1, &caps);
        std.debug.assert(fiber.tky_fiber_fork(ctx.?, env, waiter_thunks[i], &waiter_handles[i]) == abi.TKY_DONE_OK);
    }

    for (0..8) |i| {
        var w_res: abi.TkyOutcome = .{};
        std.debug.assert(fiber.tky_fiber_join(ctx.?, waiter_handles[i].value, &w_res) == abi.TKY_DONE_OK);
        std.debug.assert(strEqBytes(w_res.value, multi_join_payload));
        rc.release(w_res.value);
        rc.release(waiter_handles[i].value);
        rc.release(waiter_thunks[i]);
    }
    rc.release(target_fh.value);
    rc.release(target_thunk);

    out.?.value = abi.tkyUnit();
    return abi.TKY_DONE_OK;
}

test "fiber join supports sequential double join and concurrent multi-waiter retention" {
    _ = c.pthread_mutex_lock(&g_rt_test_mu);
    defer _ = c.pthread_mutex_unlock(&g_rt_test_mu);

    const base = rc.tky_live_allocations();
    const exit_rc = fiber.tky_runtime_run(multiJoinMain);
    try std.testing.expectEqual(@as(c_int, 0), exit_rc);
    try std.testing.expectEqual(base, rc.tky_live_allocations());
}

test "byte slab rejects elem_size == 1 indexed reads" {
    _ = c.pthread_mutex_lock(&g_rt_test_mu);
    defer _ = c.pthread_mutex_unlock(&g_rt_test_mu);

    const base = rc.tky_live_allocations();

    const sb = buffer.tky_slab_alloc_bytes(16);
    const opt = buffer.tky_slab_get_opt(sb, 0);
    try std.testing.expectEqual(@as(u32, 0), rc.tky_box_tag(opt));

    rc.release(opt);
    rc.release(sb);
    try std.testing.expectEqual(base, rc.tky_live_allocations());
}

test "buffer slice and search safely handle oversized i64 bounds" {
    _ = c.pthread_mutex_lock(&g_rt_test_mu);
    defer _ = c.pthread_mutex_unlock(&g_rt_test_mu);

    const base = rc.tky_live_allocations();

    const src = buffer.tky_mut_buf_new();
    const dst = buffer.tky_mut_buf_new();
    const text = string.tky_str_new("abcdef", 6);
    buffer.tky_mut_buf_push_str(src, text);
    buffer.tky_mut_buf_push_buf_slice(dst, src, 2, @as(i64, 1) << 33);
    try std.testing.expectEqual(@as(i64, 4), buffer.tky_mut_buf_len(dst));
    const out1 = buffer.tky_mut_buf_to_string(dst);
    try std.testing.expect(strEqBytes(out1, "cdef"));
    rc.release(out1);

    buffer.tky_mut_buf_push_buf_slice(dst, src, 1, std.math.maxInt(i64));
    const out2 = buffer.tky_mut_buf_to_string(dst);
    try std.testing.expect(strEqBytes(out2, "cdefbcdef"));
    rc.release(out2);

    try std.testing.expectEqual(@as(i64, -1), buffer.tky_mut_buf_index_of_byte(src, 'a', @as(i64, 1) << 33));
    try std.testing.expectEqual(@as(i64, 3), buffer.tky_mut_buf_index_of_byte(src, 'd', 0));

    rc.release(text);
    rc.release(dst);
    rc.release(src);
    try std.testing.expectEqual(base, rc.tky_live_allocations());
}

test "mul128Limbs matches wrapping u128 multiplication across edge cases" {
    const cases = [_]struct { a: u128, b: u128 }{
        .{ .a = 0, .b = 0 },
        .{ .a = 1, .b = 1 },
        .{ .a = 0xffff_ffff, .b = 0xffff_ffff },
        .{ .a = 0x1_0000_0000, .b = 0x1_0000_0000 },
        .{ .a = std.math.maxInt(u64), .b = std.math.maxInt(u64) },
        .{ .a = std.math.maxInt(u128), .b = std.math.maxInt(u128) },
        .{ .a = 0x0123_4567_89ab_cdef_fedc_ba98_7654_3210, .b = 0xf0e1_d2c3_b4a5_9687_7869_5a4b_3c2d_1e0f },
        .{ .a = (@as(u128, 0xffff_ffff_0000_0001) << 64) | 0xffff_ffff_ffff_ffff, .b = (@as(u128, 0x0000_0001_ffff_ffff) << 64) | 0x8000_0000_0000_0001 },
    };
    for (cases) |tc| {
        const expected = tc.a *% tc.b;
        const got = abi.mul128Limbs(@truncate(tc.a), @truncate(tc.a >> 64), @truncate(tc.b), @truncate(tc.b >> 64));
        try std.testing.expectEqual(@as(u64, @truncate(expected)), got[0]);
        try std.testing.expectEqual(@as(u64, @truncate(expected >> 64)), got[1]);
    }
}

test "narrow packed arrays (1B/2B/4B/U64): constructors, sign/zero ext, COW, slice, concat, eq/cmp/hash, ensure_layout" {
    const base = rc.tky_live_allocations();

    // 1. All integer/bool layouts (1B/2B/4B/8B) via push, get, slice, concat, clone, eq, cmp, hash, pop, clear
    const int_cases = [_]struct {
        layout: u32,
        elem_size: usize,
        v0: i64,
        v1: i64,
        v2: i64,
        exp_tag: u32,
        exp0: i64,
        exp1: i64,
    }{
        .{ .layout = abi.TKY_ARRAY_LAYOUT_I8, .elem_size = 1, .v0 = -128, .v1 = 127, .v2 = -1, .exp_tag = abi.TKY_TAG_INT, .exp0 = -128, .exp1 = 127 },
        .{ .layout = abi.TKY_ARRAY_LAYOUT_U8, .elem_size = 1, .v0 = 0, .v1 = 255, .v2 = 42, .exp_tag = abi.TKY_TAG_UINT, .exp0 = 0, .exp1 = 255 },
        .{ .layout = abi.TKY_ARRAY_LAYOUT_BOOL, .elem_size = 1, .v0 = 0, .v1 = 1, .v2 = 1, .exp_tag = abi.TKY_TAG_BOOL, .exp0 = 0, .exp1 = 1 },
        .{ .layout = abi.TKY_ARRAY_LAYOUT_I16, .elem_size = 2, .v0 = -32768, .v1 = 32767, .v2 = -77, .exp_tag = abi.TKY_TAG_INT, .exp0 = -32768, .exp1 = 32767 },
        .{ .layout = abi.TKY_ARRAY_LAYOUT_U16, .elem_size = 2, .v0 = 0, .v1 = 65535, .v2 = 1234, .exp_tag = abi.TKY_TAG_UINT, .exp0 = 0, .exp1 = 65535 },
        .{ .layout = abi.TKY_ARRAY_LAYOUT_I32, .elem_size = 4, .v0 = -2147483648, .v1 = 2147483647, .v2 = -99999, .exp_tag = abi.TKY_TAG_INT, .exp0 = -2147483648, .exp1 = 2147483647 },
        .{ .layout = abi.TKY_ARRAY_LAYOUT_U32, .elem_size = 4, .v0 = 0, .v1 = 4294967295, .v2 = 77777, .exp_tag = abi.TKY_TAG_UINT, .exp0 = 0, .exp1 = 4294967295 },
        .{ .layout = abi.TKY_ARRAY_LAYOUT_U64, .elem_size = 8, .v0 = 0, .v1 = -1, .v2 = 999, .exp_tag = abi.TKY_TAG_UINT, .exp0 = 0, .exp1 = -1 },
    };

    for (int_cases) |tc| {
        try std.testing.expectEqual(tc.elem_size, collections.vecElemSize(tc.layout));
        var a = collections.tky_array_empty_layout(tc.layout);
        try std.testing.expectEqual(tc.layout, a.payload.obj.?.tag);

        const a1 = collections.tky_array_push_i64_layout(a, tc.v0, tc.layout);
        rc.release(a);
        a = a1;
        const a2 = collections.tky_array_push_i64_layout(a, tc.v1, tc.layout);
        rc.release(a);
        a = a2;
        const a3 = collections.tky_array_push_i64_layout(a, tc.v2, tc.layout);
        rc.release(a);
        a = a3;
        try std.testing.expectEqual(tc.layout, a.payload.obj.?.tag);
        try std.testing.expectEqual(@as(i64, 3), collections.tky_array_len(a));

        const g0 = collections.tky_array_get(a, 0);
        const g1 = collections.tky_array_get(a, 1);
        try std.testing.expectEqual(tc.exp_tag, g0.tag);
        try std.testing.expectEqual(tc.exp_tag, g1.tag);
        if (tc.exp_tag == abi.TKY_TAG_BOOL) {
            try std.testing.expectEqual(tc.exp0 != 0, g0.payload.b_val);
            try std.testing.expectEqual(tc.exp1 != 0, g1.payload.b_val);
        } else if (tc.exp_tag == abi.TKY_TAG_UINT) {
            try std.testing.expectEqual(@as(u64, @bitCast(tc.exp0)), g0.payload.u64_val);
            try std.testing.expectEqual(@as(u64, @bitCast(tc.exp1)), g1.payload.u64_val);
        } else {
            try std.testing.expectEqual(tc.exp0, g0.payload.i64_val);
            try std.testing.expectEqual(tc.exp1, g1.payload.i64_val);
        }

        // Shared COW set keeps original unmodified
        const keep = rc.retain(a);
        const shared_set = collections.tky_array_unsafe_set_i64_layout(a, 0, tc.v2, tc.layout);
        rc.release(keep);
        try std.testing.expectEqual(tc.layout, shared_set.payload.obj.?.tag);
        try std.testing.expect(!rc.tky_val_eq(a, shared_set));
        try std.testing.expectEqual(g0.payload.u64_val, collections.tky_array_get(a, 0).payload.u64_val);

        // Slice (non-empty and empty preserve layout)
        const sl = collections.tky_array_slice_clamped(a, 1, 3);
        try std.testing.expectEqual(tc.layout, sl.payload.obj.?.tag);
        try std.testing.expectEqual(@as(i64, 2), collections.tky_array_len(sl));
        const sl_empty = collections.tky_array_slice_clamped(a, 2, 2);
        try std.testing.expectEqual(tc.layout, sl_empty.payload.obj.?.tag);
        try std.testing.expectEqual(@as(i64, 0), collections.tky_array_len(sl_empty));

        // Concat preserves layout (retain a so concat copies instead of mutating a in place)
        const keep_cat = rc.retain(a);
        const cat = collections.tky_array_concat(a, sl);
        rc.release(keep_cat);
        try std.testing.expectEqual(tc.layout, cat.payload.obj.?.tag);
        try std.testing.expectEqual(@as(i64, 5), collections.tky_array_len(cat));
        const chunks_in = [_]abi.TkyVal{ a, sl };
        const carr = collections.tky_array_new(2, &chunks_in);
        const cc = collections.tky_array_concat_chunks(carr);
        try std.testing.expectEqual(tc.layout, cc.payload.obj.?.tag);
        try std.testing.expect(rc.tky_val_eq(cat, cc));
        try std.testing.expectEqual(@as(c_int, 0), rc.valCmpImpl(cat, cc));
        try std.testing.expectEqual(rc.valHashU32(cat), rc.valHashU32(cc));

        // Round-trip through VAL16 array -> new_layout -> eq/cmp/hash
        const alen: usize = @intCast(collections.tky_array_len(a));
        var box_elems: [8]abi.TkyVal = undefined;
        for (0..alen) |bi| box_elems[bi] = collections.tky_array_get(a, @intCast(bi));
        const boxed_arr = collections.tky_array_new(@intCast(alen), &box_elems);
        for (0..alen) |bi| rc.release(box_elems[bi]);
        try std.testing.expectEqual(abi.TKY_ARRAY_LAYOUT_VAL, boxed_arr.payload.obj.?.tag);
        try std.testing.expect(rc.tky_val_eq(a, boxed_arr));
        try std.testing.expectEqual(@as(c_int, 0), rc.valCmpImpl(a, boxed_arr));
        try std.testing.expectEqual(rc.valHashU32(a), rc.valHashU32(boxed_arr));

        const from_l = collections.tky_array_new_layout(@intCast(alen), &box_elems, tc.layout);
        try std.testing.expectEqual(tc.layout, from_l.payload.obj.?.tag);
        try std.testing.expect(rc.tky_val_eq(a, from_l));

        // ensure_layout on shared VAL16 array returns new narrow array without corrupting source
        const keep_b = rc.retain(boxed_arr);
        const norm_shared = collections.tky_array_ensure_layout(boxed_arr, tc.layout);
        rc.release(keep_b);
        try std.testing.expectEqual(tc.layout, norm_shared.payload.obj.?.tag);
        try std.testing.expectEqual(abi.TKY_ARRAY_LAYOUT_VAL, boxed_arr.payload.obj.?.tag);
        try std.testing.expect(norm_shared.payload.obj != boxed_arr.payload.obj);
        try std.testing.expect(rc.tky_val_eq(a, norm_shared));
        rc.release(norm_shared);

        // ensure_layout on unique VAL16 array packs in place
        const norm_uniq = collections.tky_array_ensure_layout(boxed_arr, tc.layout);
        try std.testing.expectEqual(tc.layout, norm_uniq.payload.obj.?.tag);
        try std.testing.expect(rc.tky_val_eq(a, norm_uniq));
        rc.release(boxed_arr);
        rc.release(norm_uniq);

        // MutableArray ensure_layout_inplace preserves box pointer identity
        const box_for_mut = collections.tky_array_new(@intCast(alen), &box_elems);
        const mut_box = collections.tky_mut_array_from_array(box_for_mut);
        rc.release(box_for_mut);
        const orig_ptr = mut_box.payload.obj;
        collections.tky_mut_array_ensure_layout_obj_inplace(orig_ptr, tc.layout);
        try std.testing.expectEqual(orig_ptr, mut_box.payload.obj);
        try std.testing.expectEqual(tc.layout, mut_box.payload.obj.?.tag);
        const mut_v: *abi.TkyVec = @ptrCast(@alignCast(orig_ptr.?));
        collections.tky_mut_array_push_i64_layout_slow(mut_v, tc.v0, tc.layout);
        const set_opt = collections.tky_mut_array_set_opt(mut_box, 0, abi.tkyInt(tc.v1));
        rc.release(set_opt);
        try std.testing.expectEqual(@as(usize, 4), mut_v.len);
        const mut_empty = collections.tky_mut_array_with_capacity(8);
        const empty_ptr = mut_empty.payload.obj;
        collections.tky_mut_array_ensure_layout_obj_inplace(empty_ptr, tc.layout);
        try std.testing.expectEqual(empty_ptr, mut_empty.payload.obj);
        try std.testing.expectEqual(tc.layout, mut_empty.payload.obj.?.tag);
        const mut_fl = collections.tky_mut_array_from_array_layout(a, tc.layout);
        try std.testing.expectEqual(tc.layout, mut_fl.payload.obj.?.tag);
        rc.release(mut_fl);
        rc.release(mut_empty);
        rc.release(mut_box);

        // Demotion on mismatched element type
        const mut_d = collections.tky_mut_array_new_layout(tc.layout);
        const mut_dv: *abi.TkyVec = @ptrCast(@alignCast(mut_d.payload.obj.?));
        collections.tky_mut_array_push_i64_layout_slow(mut_dv, tc.v0, tc.layout);
        collections.tky_mut_array_push(mut_d, abi.tkyF64(1.5));
        try std.testing.expectEqual(abi.TKY_ARRAY_LAYOUT_VAL, mut_dv.hdr.tag);
        rc.release(mut_d);

        rc.release(from_l);
        rc.release(cc);
        rc.release(carr);
        rc.release(cat);
        rc.release(sl_empty);
        rc.release(sl);
        rc.release(shared_set);
        rc.release(a);
    }

    // 2. F32 array: IEEE-754 NaN != NaN and -0.0 == +0.0, COW, concat, ensure_layout
    var fa = collections.tky_array_empty_layout(abi.TKY_ARRAY_LAYOUT_F32);
    const fa1 = collections.tky_array_push_f32(fa, -0.0);
    rc.release(fa);
    fa = fa1;
    const fa2 = collections.tky_array_push_f32(fa, 1.5);
    rc.release(fa);
    fa = fa2;
    try std.testing.expectEqual(abi.TKY_ARRAY_LAYOUT_F32, fa.payload.obj.?.tag);
    try std.testing.expectEqual(@as(usize, 4), collections.vecElemSize(abi.TKY_ARRAY_LAYOUT_F32));

    const fb = collections.tky_array_unsafe_set_f32(fa, 0, 0.0);
    try std.testing.expect(rc.tky_val_eq(fa, fb)); // -0.0 == +0.0
    const fnan = collections.tky_array_unsafe_set_f32(fa, 1, std.math.nan(f32));
    try std.testing.expect(!rc.tky_val_eq(fnan, fnan)); // NaN != NaN even with self!
    const fcat = collections.tky_array_concat(fa, fb);
    try std.testing.expectEqual(abi.TKY_ARRAY_LAYOUT_F32, fcat.payload.obj.?.tag);
    try std.testing.expectEqual(@as(i64, 4), collections.tky_array_len(fcat));

    const felems = [_]abi.TkyVal{ abi.tkyF32(-0.0), abi.tkyF32(1.5) };
    const fboxed = collections.tky_array_new(2, &felems);
    try std.testing.expectEqual(abi.TKY_ARRAY_LAYOUT_VAL, fboxed.payload.obj.?.tag);
    try std.testing.expect(rc.tky_val_eq(fa, fboxed));
    const fnorm = collections.tky_array_ensure_layout(fboxed, abi.TKY_ARRAY_LAYOUT_F32);
    try std.testing.expectEqual(abi.TKY_ARRAY_LAYOUT_F32, fnorm.payload.obj.?.tag);
    try std.testing.expect(rc.tky_val_eq(fa, fnorm));
    const fboxed2 = collections.tky_array_new(2, &felems);
    const fmut = collections.tky_mut_array_from_array(fboxed2);
    rc.release(fboxed2);
    const fmut_ptr = fmut.payload.obj;
    collections.tky_mut_array_ensure_layout_obj_inplace(fmut_ptr, abi.TKY_ARRAY_LAYOUT_F32);
    try std.testing.expectEqual(fmut_ptr, fmut.payload.obj);
    try std.testing.expectEqual(abi.TKY_ARRAY_LAYOUT_F32, fmut.payload.obj.?.tag);

    rc.release(fmut);
    rc.release(fnorm);
    rc.release(fboxed);
    rc.release(fcat);
    rc.release(fnan);
    rc.release(fb);
    rc.release(fa);
    try std.testing.expectEqual(base, rc.tky_live_allocations());
}

fn blockingSleepOk(
    _: ?*abi.TkyFiberCtx,
    _: ?*const abi.TkyEnv,
    _: ?[*]const abi.TkyVal,
    _: u32,
    _: ?[*]const abi.TkyVal,
    out: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    var req: std.c.timespec = .{ .sec = 0, .nsec = 25 * 1_000_000 };
    _ = std.c.nanosleep(&req, null);
    out.?.value = abi.tkyInt(42);
    return abi.TKY_DONE_OK;
}

fn blockingFailErr(
    _: ?*abi.TkyFiberCtx,
    _: ?*const abi.TkyEnv,
    _: ?[*]const abi.TkyVal,
    _: u32,
    _: ?[*]const abi.TkyVal,
    out: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    out.?.value = string.tky_str_from_cstr("blk-err");
    return abi.TKY_DONE_ERR;
}

var g_blk_peer_ran: i64 = 0;

fn blockingPeerWorker(
    _: ?*abi.TkyFiberCtx,
    _: ?*const abi.TkyEnv,
    _: ?[*]const abi.TkyVal,
    _: u32,
    _: ?[*]const abi.TkyVal,
    out: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    @atomicStore(i64, &g_blk_peer_ran, fiber.tky_clock_now_ms(), .release);
    out.?.value = abi.tkyInt(7);
    return abi.TKY_DONE_OK;
}

fn blockingMain(ctx: ?*abi.TkyFiberCtx, env: ?*const abi.TkyEnv, out: ?*abi.TkyOutcome) callconv(.c) c_int {
    @atomicStore(i64, &g_blk_peer_ran, 0, .monotonic);
    const t0 = fiber.tky_clock_now_ms();
    const blk_fn = rc.tky_closure_new_coro(blockingSleepOk, null, abi.TKY_CLOS_FLAG_SYNC_SAFE, 0, null);
    const err_fn = rc.tky_closure_new_coro(blockingFailErr, null, abi.TKY_CLOS_FLAG_SYNC_SAFE, 0, null);
    const peer_fn = rc.tky_closure_new_coro(blockingPeerWorker, null, abi.TKY_CLOS_FLAG_SYNC_SAFE, 0, null);

    // Run blocking task on a forked stackless fiber while peer runs on TKY_WORKERS=1
    const blk_frame = fiber.tky_coro_new_fiber_blocking(env, blk_fn);
    var res1: abi.TkyOutcome = .{};
    const st1 = fiber.tky_coro_drive_sync(ctx.?, env, blk_frame, &res1);
    std.debug.assert(st1 == abi.TKY_DONE_OK);
    std.debug.assert(res1.value.payload.i64_val == 42);
    rc.release(res1.value);

    // Run peer concurrently with blocking frame via fiber_zip on TKY_WORKERS=1
    const Wrapper = struct {
        fn call(fctx: ?*abi.TkyFiberCtx, e: ?*const abi.TkyEnv, caps: ?[*]const abi.TkyVal, _: u32, _: ?[*]const abi.TkyVal, o: ?*abi.TkyOutcome) callconv(.c) c_int {
            return fiber.tky_fiber_blocking(fctx.?, e, caps.?[0], o.?);
        }
    };
    const wrap = rc.tky_closure_new(Wrapper.call, 1, &.{blk_fn});
    var z_out: abi.TkyOutcome = .{};
    const z_st = fiber.tky_fiber_zip(ctx.?, env, wrap, peer_fn, &z_out);
    std.debug.assert(z_st == abi.TKY_DONE_OK);
    std.debug.assert(rc.tky_box_get(z_out.value, 0).payload.i64_val == 42);
    std.debug.assert(rc.tky_box_get(z_out.value, 1).payload.i64_val == 7);
    std.debug.assert(@atomicLoad(i64, &g_blk_peer_ran, .acquire) - t0 < 100);
    rc.release(z_out.value);
    rc.release(wrap);

    var res_err: abi.TkyOutcome = .{};
    const st_err = fiber.tky_fiber_blocking(ctx.?, env, err_fn, &res_err);
    std.debug.assert(st_err == abi.TKY_DONE_ERR);
    rc.release(res_err.value);

    rc.release(blk_fn);
    rc.release(err_fn);
    rc.release(peer_fn);
    out.?.value = abi.tkyUnit();
    return abi.TKY_DONE_OK;
}

test "fiber.blocking runs off-worker concurrently on TKY_WORKERS=1, propagates error, zero leaks" {
    const base = rc.tky_live_allocations();
    _ = setenv("TKY_WORKERS", "1", 1);
    const exit_rc = fiber.tky_runtime_run(blockingMain);
    try std.testing.expectEqual(@as(c_int, 0), exit_rc);
    try std.testing.expectEqual(base, rc.tky_live_allocations());
}

var g_handoff_peer_ms: i64 = 0;

fn sysmonStalledFfi(
    _: ?*abi.TkyFiberCtx,
    _: ?*const abi.TkyEnv,
    _: ?[*]const abi.TkyVal,
    _: u32,
    _: ?[*]const abi.TkyVal,
    out: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    fiber.enterFfiCurrent();
    var req: c.timespec = .{ .sec = 0, .nsec = 40 * 1_000_000 };
    _ = c.nanosleep(&req, null);
    fiber.exitFfiCurrent();
    out.?.value = abi.tkyInt(11);
    return abi.TKY_DONE_OK;
}

fn sysmonPeerFast(
    _: ?*abi.TkyFiberCtx,
    _: ?*const abi.TkyEnv,
    _: ?[*]const abi.TkyVal,
    _: u32,
    _: ?[*]const abi.TkyVal,
    out: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    @atomicStore(i64, &g_handoff_peer_ms, fiber.tky_clock_now_ms(), .release);
    out.?.value = abi.tkyInt(22);
    return abi.TKY_DONE_OK;
}

fn sysmonHandoffMain(ctx: ?*abi.TkyFiberCtx, env: ?*const abi.TkyEnv, out: ?*abi.TkyOutcome) callconv(.c) c_int {
    @atomicStore(i64, &g_handoff_peer_ms, 0, .monotonic);
    const t0 = fiber.tky_clock_now_ms();
    const h0 = fiber.tky_rt_ffi_handoffs();
    const a_fn = rc.tky_closure_new(sysmonStalledFfi, 0, null);
    const b_fn = rc.tky_closure_new(sysmonPeerFast, 0, null);
    var fa_out: abi.TkyOutcome = .{};
    var fb_out: abi.TkyOutcome = .{};
    std.debug.assert(fiber.tky_fiber_fork(ctx.?, env, a_fn, &fa_out) == abi.TKY_DONE_OK);
    std.debug.assert(fiber.tky_fiber_fork(ctx.?, env, b_fn, &fb_out) == abi.TKY_DONE_OK);
    rc.release(a_fn);
    rc.release(b_fn);
    var ja: abi.TkyOutcome = .{};
    var jb: abi.TkyOutcome = .{};
    std.debug.assert(fiber.tky_fiber_join(ctx.?, fa_out.value, &ja) == abi.TKY_DONE_OK);
    std.debug.assert(fiber.tky_fiber_join(ctx.?, fb_out.value, &jb) == abi.TKY_DONE_OK);
    rc.release(fa_out.value);
    rc.release(fb_out.value);
    std.debug.assert(ja.value.payload.i64_val == 11);
    std.debug.assert(jb.value.payload.i64_val == 22);
    const peer_dt = @atomicLoad(i64, &g_handoff_peer_ms, .acquire) - t0;
    std.debug.assert(peer_dt < 30);
    std.debug.assert(fiber.tky_rt_ffi_handoffs() >= h0 + 1);
    out.?.value = abi.tkyUnit();
    return abi.TKY_DONE_OK;
}

test "sysmon hands off queued fibers to spare worker when FFI stalls beyond TKY_FFI_HANDOFF_MS" {
    const base = rc.tky_live_allocations();
    _ = setenv("TKY_WORKERS", "1", 1);
    _ = setenv("TKY_FFI_HANDOFF_MS", "2", 1);
    defer _ = unsetenv("TKY_FFI_HANDOFF_MS");
    const exit_rc = fiber.tky_runtime_run(sysmonHandoffMain);
    try std.testing.expectEqual(@as(c_int, 0), exit_rc);
    try std.testing.expectEqual(base, rc.tky_live_allocations());
}

const TestYieldMapFrame = struct {
    hdr: abi.TkyCoroFrame,
    val: i64 = 0,
};

fn testYieldMapResume(
    ctx: ?*abi.TkyFiberCtx,
    _: ?*const abi.TkyEnv,
    raw: ?*abi.TkyCoroFrame,
    _: c_int,
    _: abi.TkyVal,
    out_status: ?*c_int,
    out_val: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    const f: *TestYieldMapFrame = @ptrCast(@alignCast(raw.?));
    if (f.hdr.state == 0) {
        return fiber.tky_coro_park_yield(ctx.?, 1, raw.?);
    }
    out_status.?.* = abi.TKY_DONE_OK;
    out_val.?.value = abi.tkyInt(f.val * 3);
    return abi.TKY_CORO_READY;
}

fn testYieldMapDrop(raw: ?*abi.TkyCoroFrame) callconv(.c) void {
    rc.tky_coro_free(raw, @sizeOf(TestYieldMapFrame));
}

fn testYieldMapCreate(_: ?[*]const abi.TkyVal, argc: u32, argv: ?[*]const abi.TkyVal) callconv(.c) ?*abi.TkyCoroFrame {
    const f: *TestYieldMapFrame = @ptrCast(@alignCast(rc.tky_coro_alloc(@sizeOf(TestYieldMapFrame)).?));
    f.* = .{
        .hdr = .{ .resume_fn = testYieldMapResume, .drop_fn = testYieldMapDrop },
        .val = if (argc >= 1) argv.?[0].payload.i64_val else 0,
    };
    return &f.hdr;
}

fn testYieldMapSync(
    _: ?*abi.TkyFiberCtx,
    _: ?*const abi.TkyEnv,
    _: ?[*]const abi.TkyVal,
    argc: u32,
    argv: ?[*]const abi.TkyVal,
    out: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    out.?.value = abi.tkyInt((if (argc >= 1) argv.?[0].payload.i64_val else 0) * 3);
    return abi.TKY_DONE_OK;
}

const TestMainCoroFrame = struct {
    hdr: abi.TkyCoroFrame,
};

fn testMainCoroResume(
    ctx: ?*abi.TkyFiberCtx,
    env: ?*const abi.TkyEnv,
    raw: ?*abi.TkyCoroFrame,
    resume_status: c_int,
    resume_val: abi.TkyVal,
    out_status: ?*c_int,
    out_val: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    const f: *TestMainCoroFrame = @ptrCast(@alignCast(raw.?));
    if (f.hdr.state == 0) {
        const elems = [_]abi.TkyVal{ abi.tkyInt(1), abi.tkyInt(2), abi.tkyInt(3) };
        const arr = collections.tky_array_new(3, &elems);
        const fn_v = rc.tky_closure_new_coro(testYieldMapSync, testYieldMapCreate, 0, 0, null);
        const args = [_]abi.TkyVal{ fn_v, arr };
        const child = fiber.tky_coro_new_hof(env, 0, 2, &args);
        rc.release(fn_v);
        rc.release(arr);
        return fiber.tky_coro_push_frame(ctx.?, child, 1, raw.?);
    }
    if (f.hdr.state == 1) {
        std.debug.assert(resume_status == abi.TKY_DONE_OK);
        std.debug.assert(collections.tky_array_len(resume_val) == 3);
        const v0 = collections.tky_array_get(resume_val, 0);
        const v2 = collections.tky_array_get(resume_val, 2);
        std.debug.assert(v0.payload.i64_val == 3 and v2.payload.i64_val == 9);
        rc.release(resume_val);

        const fn_v = rc.tky_closure_new_coro(testYieldMapSync, testYieldMapCreate, 0, 0, null);
        const child = fiber.tky_coro_new_array_parallel(env, 0, 64, 300, fn_v, abi.tkyUnit());
        rc.release(fn_v);
        return fiber.tky_coro_push_frame(ctx.?, child, 2, raw.?);
    }
    std.debug.assert(resume_status == abi.TKY_DONE_OK);
    std.debug.assert(collections.tky_array_len(resume_val) == 300);
    std.debug.assert(collections.tky_array_get(resume_val, 100).payload.i64_val == 300);
    rc.release(resume_val);
    out_status.?.* = abi.TKY_DONE_OK;
    out_val.?.value = abi.tkyUnit();
    return abi.TKY_CORO_READY;
}

fn testMainCoroDrop(raw: ?*abi.TkyCoroFrame) callconv(.c) void {
    rc.tky_coro_free(raw, @sizeOf(TestMainCoroFrame));
}

fn testMainCoroCreate() callconv(.c) ?*abi.TkyCoroFrame {
    const f: *TestMainCoroFrame = @ptrCast(@alignCast(rc.tky_coro_alloc(@sizeOf(TestMainCoroFrame)).?));
    f.* = .{ .hdr = .{ .resume_fn = testMainCoroResume, .drop_fn = testMainCoroDrop } };
    return &f.hdr;
}

test "tky_runtime_run_coro runs main, array.map HOF, and parallel array 100% stacklessly" {
    const base = rc.tky_live_allocations();
    _ = setenv("TKY_WORKERS", "2", 1);
    const exit_rc = fiber.tky_runtime_run_coro(testMainCoroCreate);
    try std.testing.expectEqual(@as(c_int, 0), exit_rc);
    try std.testing.expectEqual(base, rc.tky_live_allocations());
}

test "AoS arrays (POD and low-RC): push, get, set, self-overwrite, COW, slice, concat, pop, clear, eq/hash/cmp, ensure_layout, demotion" {
    _ = c.pthread_mutex_lock(&g_rt_test_mu);
    defer _ = c.pthread_mutex_unlock(&g_rt_test_mu);

    const base = rc.tky_live_allocations();

    // 1. POD AoS struct: { f64 x, i64 y } (16B)
    const PodElem = extern struct { x: f64, y: i64 };
    const pod_cbs = struct {
        fn box(elem: ?*const anyopaque, out: *abi.TkyVal) callconv(.c) void {
            const e: *const PodElem = @ptrCast(@alignCast(elem.?));
            const fs = [_]abi.TkyVal{ abi.tkyF64(e.x), abi.tkyInt(e.y) };
            out.* = rc.tky_box_new(abi.TKY_OBJ_RECORD, 0, 2, &fs);
        }
        fn unbox(val: *const abi.TkyVal, out_elem: ?*anyopaque) callconv(.c) i32 {
            const o = abi.tkyValAsObj(val.*, abi.TKY_OBJ_RECORD) orelse return 0;
            const b: *const abi.TkyBox = @ptrCast(@alignCast(o));
            if (b.len != 2) return 0;
            const fs = b.fieldsConstPtr();
            if (fs[0].tag != abi.TKY_TAG_F64 or fs[1].tag != abi.TKY_TAG_INT) return 0;
            const dst: *PodElem = @ptrCast(@alignCast(out_elem.?));
            dst.* = .{ .x = fs[0].payload.f64_val, .y = fs[1].payload.i64_val };
            return 1;
        }
        fn eq(a: ?*const anyopaque, b: ?*const anyopaque) callconv(.c) i32 {
            const ea: *const PodElem = @ptrCast(@alignCast(a.?));
            const eb: *const PodElem = @ptrCast(@alignCast(b.?));
            return @intFromBool((ea.x == eb.x) and (ea.y == eb.y));
        }
    };
    const pod_desc: abi.TkyAosDesc = .{
        .layout_hash = 0x1111_2222_3333_4444,
        .elem_size = @sizeOf(PodElem),
        .elem_align = @alignOf(PodElem),
        .flags = 0,
        .box_elem = pod_cbs.box,
        .unbox_elem = pod_cbs.unbox,
        .eq_elem = pod_cbs.eq,
    };

    var p0: PodElem = .{ .x = -0.0, .y = 10 };
    var p1: PodElem = .{ .x = 2.5, .y = 20 };
    var pa = collections.tky_array_empty_aos(&pod_desc);
    try std.testing.expectEqual(abi.TKY_ARRAY_LAYOUT_AOS, pa.payload.obj.?.tag);
    const pa1 = collections.tky_array_push_aos(pa, &p0, &pod_desc);
    rc.release(pa);
    pa = pa1;
    const pa2 = collections.tky_array_push_aos(pa, &p1, &pod_desc);
    rc.release(pa);
    pa = pa2;
    try std.testing.expectEqual(@as(i64, 2), collections.tky_array_len(pa));

    const pg0 = collections.tky_array_get(pa, 0);
    try std.testing.expectEqual(@as(i64, 10), rc.tky_box_get(pg0, 1).payload.i64_val);
    rc.release(pg0);

    var out_p: PodElem = .{ .x = 0.0, .y = 0 };
    try std.testing.expectEqual(@as(i32, 1), collections.tky_vec_get_aos_slow_obj(pa.payload.obj, 1, &out_p, &pod_desc));
    try std.testing.expectEqual(@as(i64, 20), out_p.y);

    // -0.0 == +0.0 & round-trip through VAL16 + tky_vec_read_val_obj_out + tky_set_from_array
    var p0_pos: PodElem = .{ .x = 0.0, .y = 10 };
    const pb = collections.tky_array_unsafe_set_aos(pa, 0, &p0_pos, &pod_desc);
    try std.testing.expect(rc.tky_val_eq(pa, pb));
    try std.testing.expectEqual(rc.valHashU32(pa), rc.valHashU32(pb));
    var out_v: abi.TkyVal = abi.tkyUnit();
    collections.tky_vec_read_val_obj_out(pa.payload.obj, 1, &out_v);
    try std.testing.expectEqual(@as(i64, 20), rc.tky_box_get(out_v, 1).payload.i64_val);
    rc.release(out_v);
    const pset = collections.tky_set_from_array(pa);
    try std.testing.expectEqual(@as(i64, 2), collections.tky_set_len(pset));
    const p0_box = collections.tky_array_get(pa, 0);
    const p1_box = collections.tky_array_get(pa, 1);
    const pvals = [_]abi.TkyVal{ p0_box, p1_box };
    const pboxed = collections.tky_array_new(2, &pvals);
    rc.release(p0_box);
    rc.release(p1_box);
    try std.testing.expectEqual(abi.TKY_ARRAY_LAYOUT_VAL, pboxed.payload.obj.?.tag);
    try std.testing.expect(rc.tky_val_eq(pa, pboxed));
    try std.testing.expectEqual(@as(c_int, 0), rc.valCmpImpl(pa, pboxed));
    try std.testing.expectEqual(rc.valHashU32(pa), rc.valHashU32(pboxed));
    const pens = collections.tky_array_ensure_layout_aos(pboxed, &pod_desc);
    try std.testing.expectEqual(abi.TKY_ARRAY_LAYOUT_AOS, pens.payload.obj.?.tag);
    try std.testing.expect(rc.tky_val_eq(pa, pens));
    const pma = collections.tky_mut_array_from_array_aos(pboxed, &pod_desc);
    try std.testing.expectEqual(abi.TKY_ARRAY_LAYOUT_AOS, pma.payload.obj.?.tag);
    const psl = collections.tky_array_slice_clamped(pa, 0, 1);
    const pcat = collections.tky_array_concat(pa, psl);
    try std.testing.expectEqual(abi.TKY_ARRAY_LAYOUT_AOS, pcat.payload.obj.?.tag);
    try std.testing.expectEqual(@as(i64, 3), collections.tky_array_len(pcat));
    rc.release(pcat);
    rc.release(psl);
    rc.release(pma);
    rc.release(pens);
    rc.release(pboxed);
    rc.release(pset);
    rc.release(pb);
    rc.release(pa);

    // 2. Low-RC AoS struct: { ?*TkyObjHeader s, i64 k }
    const RcElem = extern struct { s: ?*abi.TkyObjHeader, k: i64 };
    const rc_cbs = struct {
        fn drop(elem: ?*anyopaque) callconv(.c) void {
            const e: *RcElem = @ptrCast(@alignCast(elem.?));
            rc.releaseObj(e.s);
        }
        fn retain(elem: ?*const anyopaque) callconv(.c) void {
            const e: *const RcElem = @ptrCast(@alignCast(elem.?));
            rc.retainObjVoid(e.s);
        }
        fn promote(elem: ?*anyopaque) callconv(.c) void {
            const e: *RcElem = @ptrCast(@alignCast(elem.?));
            rc.tky_promote_shared_obj(e.s);
        }
        fn box(elem: ?*const anyopaque, out: *abi.TkyVal) callconv(.c) void {
            const e: *const RcElem = @ptrCast(@alignCast(elem.?));
            const fs = [_]abi.TkyVal{ abi.tkyObj(e.s), abi.tkyInt(e.k) };
            out.* = rc.tky_box_new(abi.TKY_OBJ_RECORD, 0, 2, &fs);
        }
        fn unbox(val: *const abi.TkyVal, out_elem: ?*anyopaque) callconv(.c) i32 {
            const o = abi.tkyValAsObj(val.*, abi.TKY_OBJ_RECORD) orelse return 0;
            const b: *const abi.TkyBox = @ptrCast(@alignCast(o));
            if (b.len != 2) return 0;
            const fs = b.fieldsConstPtr();
            if (fs[0].tag != abi.TKY_TAG_OBJ or fs[1].tag != abi.TKY_TAG_INT) return 0;
            rc.retainObjVoid(fs[0].payload.obj);
            const dst: *RcElem = @ptrCast(@alignCast(out_elem.?));
            dst.* = .{ .s = fs[0].payload.obj, .k = fs[1].payload.i64_val };
            return 1;
        }
        fn eq(a: ?*const anyopaque, b: ?*const anyopaque) callconv(.c) i32 {
            const ea: *const RcElem = @ptrCast(@alignCast(a.?));
            const eb: *const RcElem = @ptrCast(@alignCast(b.?));
            if (ea.k != eb.k) return 0;
            return @intFromBool(rc.tky_val_eq(abi.tkyObj(ea.s), abi.tkyObj(eb.s)));
        }
    };
    const rc_desc: abi.TkyAosDesc = .{
        .layout_hash = 0x5555_6666_7777_8888,
        .elem_size = @sizeOf(RcElem),
        .elem_align = @alignOf(RcElem),
        .flags = abi.TKY_AOS_FLAG_HAS_RC,
        .drop_elem = rc_cbs.drop,
        .retain_elem = rc_cbs.retain,
        .promote_elem = rc_cbs.promote,
        .box_elem = rc_cbs.box,
        .unbox_elem = rc_cbs.unbox,
        .eq_elem = rc_cbs.eq,
    };

    const s1 = string.tky_str_from_cstr("alpha-rc");
    const s2 = string.tky_str_from_cstr("beta-rc");
    var r0: RcElem = .{ .s = s1.payload.obj, .k = 1 };
    var r1: RcElem = .{ .s = s2.payload.obj, .k = 2 };
    const ma = collections.tky_mut_array_new_aos(&rc_desc);
    const mv: *abi.TkyVec = @ptrCast(@alignCast(ma.payload.obj.?));
    collections.tky_mut_array_push_aos_slow(mv, &r0, &rc_desc);
    collections.tky_mut_array_push_aos_slow(mv, &r1, &rc_desc);
    var out_rc: abi.TkyVal = abi.tkyUnit();
    collections.tky_vec_read_val_obj_out(ma.payload.obj, 1, &out_rc);
    try std.testing.expectEqual(@as(i64, 2), rc.tky_box_get(out_rc, 1).payload.i64_val);
    rc.release(out_rc);
    // Self-overwrite aliasing slot 0 into slot 0 and pushing slot 0!
    const slot0_ptr: *const anyopaque = @as([*]const u8, @ptrCast(mv.data.?));
    collections.tky_mut_array_set_aos_slow(mv, 0, slot0_ptr, &rc_desc);
    collections.tky_mut_array_push_aos_slow(mv, slot0_ptr, &rc_desc);
    try std.testing.expectEqual(@as(usize, 3), mv.len);
    const popped = collections.tky_mut_array_pop(ma);
    rc.release(popped);
    try std.testing.expectEqual(@as(usize, 2), mv.len);
    // Polymorphic push with wrong type demotes cleanly and preserves RC
    collections.tky_mut_array_push(ma, abi.tkyInt(99));
    try std.testing.expectEqual(abi.TKY_ARRAY_LAYOUT_VAL, mv.hdr.tag);
    try std.testing.expectEqual(@as(usize, 3), mv.len);
    collections.tky_mut_array_clear(ma);
    collections.tky_mut_array_ensure_layout_aos_inplace(ma, &rc_desc);
    try std.testing.expectEqual(abi.TKY_ARRAY_LAYOUT_AOS, mv.hdr.tag);
    collections.tky_mut_array_push_aos_slow(mv, &r0, &rc_desc);
    rc.tky_promote_shared_val(ma);
    try std.testing.expectEqual(abi.SHARED_ATOMIC, abi.objMeta(s1.payload.obj.?).shared);
    rc.release(ma);
    rc.release(s2);
    rc.release(s1);

    try std.testing.expectEqual(base, rc.tky_live_allocations());
}

test "wasm round and roundf IEEE-754 edge cases" {
    const neg_zero64: f64 = -0.0;
    const pos_zero64: f64 = 0.0;
    const below_half64: f64 = @bitCast(@as(u64, 0x3fdf_ffff_ffff_ffff));
    const neg_below_half64: f64 = -below_half64;
    const two52: f64 = 4503599627370496.0;
    try std.testing.expect(std.math.isNan(abi.roundF64Impl(std.math.nan(f64))));
    try std.testing.expectEqual(@as(u64, @bitCast(pos_zero64)), @as(u64, @bitCast(abi.roundF64Impl(pos_zero64))));
    try std.testing.expectEqual(@as(u64, @bitCast(neg_zero64)), @as(u64, @bitCast(abi.roundF64Impl(neg_zero64))));
    try std.testing.expectEqual(std.math.inf(f64), abi.roundF64Impl(std.math.inf(f64)));
    try std.testing.expectEqual(-std.math.inf(f64), abi.roundF64Impl(-std.math.inf(f64)));
    try std.testing.expectEqual(@as(f64, 1.0), abi.roundF64Impl(0.5));
    try std.testing.expectEqual(@as(f64, -1.0), abi.roundF64Impl(-0.5));
    try std.testing.expectEqual(@as(f64, 2.0), abi.roundF64Impl(1.5));
    try std.testing.expectEqual(@as(f64, -2.0), abi.roundF64Impl(-1.5));
    try std.testing.expectEqual(@as(f64, 3.0), abi.roundF64Impl(2.5));
    try std.testing.expectEqual(@as(f64, -3.0), abi.roundF64Impl(-2.5));
    try std.testing.expectEqual(@as(u64, @bitCast(pos_zero64)), @as(u64, @bitCast(abi.roundF64Impl(below_half64))));
    try std.testing.expectEqual(@as(u64, @bitCast(neg_zero64)), @as(u64, @bitCast(abi.roundF64Impl(neg_below_half64))));
    try std.testing.expectEqual(two52, abi.roundF64Impl(two52 - 0.5));
    try std.testing.expectEqual(-two52, abi.roundF64Impl(-(two52 - 0.5)));
    try std.testing.expectEqual(two52, abi.roundF64Impl(two52));
    try std.testing.expectEqual(-two52, abi.roundF64Impl(-two52));

    const neg_zero32: f32 = -0.0;
    const pos_zero32: f32 = 0.0;
    const below_half32: f32 = @bitCast(@as(u32, 0x3eff_ffff));
    const neg_below_half32: f32 = -below_half32;
    const two23: f32 = 8388608.0;
    try std.testing.expect(std.math.isNan(abi.roundF32Impl(std.math.nan(f32))));
    try std.testing.expectEqual(@as(u32, @bitCast(pos_zero32)), @as(u32, @bitCast(abi.roundF32Impl(pos_zero32))));
    try std.testing.expectEqual(@as(u32, @bitCast(neg_zero32)), @as(u32, @bitCast(abi.roundF32Impl(neg_zero32))));
    try std.testing.expectEqual(std.math.inf(f32), abi.roundF32Impl(std.math.inf(f32)));
    try std.testing.expectEqual(-std.math.inf(f32), abi.roundF32Impl(-std.math.inf(f32)));
    try std.testing.expectEqual(@as(f32, 1.0), abi.roundF32Impl(0.5));
    try std.testing.expectEqual(@as(f32, -1.0), abi.roundF32Impl(-0.5));
    try std.testing.expectEqual(@as(f32, 2.0), abi.roundF32Impl(1.5));
    try std.testing.expectEqual(@as(f32, -2.0), abi.roundF32Impl(-1.5));
    try std.testing.expectEqual(@as(f32, 3.0), abi.roundF32Impl(2.5));
    try std.testing.expectEqual(@as(f32, -3.0), abi.roundF32Impl(-2.5));
    try std.testing.expectEqual(@as(u32, @bitCast(pos_zero32)), @as(u32, @bitCast(abi.roundF32Impl(below_half32))));
    try std.testing.expectEqual(@as(u32, @bitCast(neg_zero32)), @as(u32, @bitCast(abi.roundF32Impl(neg_below_half32))));
    try std.testing.expectEqual(two23, abi.roundF32Impl(two23 - 0.5));
    try std.testing.expectEqual(-two23, abi.roundF32Impl(-(two23 - 0.5)));
    try std.testing.expectEqual(two23, abi.roundF32Impl(two23));
    try std.testing.expectEqual(-two23, abi.roundF32Impl(-two23));
}

test "wasm udivmod128Limbs and sdivmod128Limbs compiler-rt edge cases" {
    const max64: u64 = std.math.maxInt(u64);
    const highBit: u64 = @as(u64, 1) << 63;

    // 64-bit fast path
    const f1 = abi.udivmod128Limbs(100, 0, 7, 0);
    try std.testing.expectEqual([2]u64{ 14, 0 }, f1.q);
    try std.testing.expectEqual([2]u64{ 2, 0 }, f1.r);

    // 128-bit by 64-bit: (1<<64) / 3 and maxInt(u128) / 10
    const p1 = abi.udivmod128Limbs(0, 1, 3, 0);
    try std.testing.expectEqual([2]u64{ 0x5555_5555_5555_5555, 0 }, p1.q);
    try std.testing.expectEqual([2]u64{ 1, 0 }, p1.r);
    const p2 = abi.udivmod128Limbs(max64, max64, 10, 0);
    const max128_q: u128 = std.math.maxInt(u128) / 10;
    const max128_r: u128 = std.math.maxInt(u128) % 10;
    try std.testing.expectEqual([2]u64{ @truncate(max128_q), @truncate(max128_q >> 64) }, p2.q);
    try std.testing.expectEqual([2]u64{ @truncate(max128_r), @truncate(max128_r >> 64) }, p2.r);

    // 128-bit by d >= 2^127 (exercises r_carry)
    const big1 = abi.udivmod128Limbs(100, highBit, 3, highBit);
    try std.testing.expectEqual([2]u64{ 1, 0 }, big1.q);
    try std.testing.expectEqual([2]u64{ 97, 0 }, big1.r);
    const big2 = abi.udivmod128Limbs(max64, max64, 1, highBit);
    try std.testing.expectEqual([2]u64{ 1, 0 }, big2.q);
    try std.testing.expectEqual([2]u64{ max64 - 1, highBit - 1 }, big2.r);

    // n < d and n == d
    const lt = abi.udivmod128Limbs(5, 2, 6, 2);
    try std.testing.expectEqual([2]u64{ 0, 0 }, lt.q);
    try std.testing.expectEqual([2]u64{ 5, 2 }, lt.r);
    const eq = abi.udivmod128Limbs(5, 2, 5, 2);
    try std.testing.expectEqual([2]u64{ 1, 0 }, eq.q);
    try std.testing.expectEqual([2]u64{ 0, 0 }, eq.r);

    // Signed: all 4 sign combinations + minInt(i128) / 2
    const m7 = abi.neg128Limbs(7, 0);
    const m3 = abi.neg128Limbs(3, 0);
    const m2 = abi.neg128Limbs(2, 0);
    const m1 = abi.neg128Limbs(1, 0);
    const s1 = abi.sdivmod128Limbs(m7[0], m7[1], 3, 0);
    try std.testing.expectEqual(m2, s1.q);
    try std.testing.expectEqual(m1, s1.r);
    const s2 = abi.sdivmod128Limbs(7, 0, m3[0], m3[1]);
    try std.testing.expectEqual(m2, s2.q);
    try std.testing.expectEqual([2]u64{ 1, 0 }, s2.r);
    const s3 = abi.sdivmod128Limbs(m7[0], m7[1], m3[0], m3[1]);
    try std.testing.expectEqual([2]u64{ 2, 0 }, s3.q);
    try std.testing.expectEqual(m1, s3.r);
    const s4 = abi.sdivmod128Limbs(0, highBit, 2, 0);
    try std.testing.expectEqual([2]u64{ 0, @as(u64, 0xc000_0000_0000_0000) }, s4.q);
    try std.testing.expectEqual([2]u64{ 0, 0 }, s4.r);
}

fn singleFiberTailFuelRefillCreate() callconv(.c) ?*abi.TkyCoroFrame {
    const S = struct {
        const Frame = struct {
            hdr: abi.TkyCoroFrame,
            steps: i32,
            saw_negative: bool,
            saw_refill: bool,
        };
        fn res(
            ctx: ?*abi.TkyFiberCtx,
            _: ?*const abi.TkyEnv,
            raw: ?*abi.TkyCoroFrame,
            _: c_int,
            _: abi.TkyVal,
            out_st: ?*c_int,
            out_val: ?*abi.TkyOutcome,
        ) callconv(.c) c_int {
            const f: *Frame = @ptrCast(@alignCast(raw.?));
            const fctx = ctx.?;
            if (fctx.fuel < 0) f.saw_negative = true;
            if (f.steps == 0) {
                fctx.fuel = 1;
                f.steps = 1;
                return abi.TKY_CORO_TAIL_CALL;
            }
            if (f.steps == 1) {
                if (fctx.fuel == abi.SINGLE_FIBER_FUEL_BUDGET) f.saw_refill = true;
                f.steps = 2;
                return abi.TKY_CORO_TAIL_CALL;
            }
            out_st.?.* = if (!f.saw_negative and f.saw_refill) abi.TKY_DONE_OK else abi.TKY_DONE_ERR;
            out_val.?.value = abi.tkyUnit();
            return abi.TKY_CORO_READY;
        }
        fn drp(raw: ?*abi.TkyCoroFrame) callconv(.c) void {
            rc.tky_coro_free(@ptrCast(raw.?), @sizeOf(Frame));
        }
    };
    const f: *S.Frame = @ptrCast(@alignCast(rc.tky_coro_alloc(@sizeOf(S.Frame)).?));
    f.* = .{
        .hdr = .{ .resume_fn = S.res, .drop_fn = S.drp },
        .steps = 0,
        .saw_negative = false,
        .saw_refill = false,
    };
    return &f.hdr;
}

test "single-fiber tail_call refills fuel instead of underflowing negative" {
    const base = rc.tky_live_allocations();
    const exit_rc = fiber.tky_runtime_run_coro(singleFiberTailFuelRefillCreate);
    try std.testing.expectEqual(@as(c_int, 0), exit_rc);
    try std.testing.expectEqual(base, rc.tky_live_allocations());
}

test "tky_box_new_move_obj transfers ownership with leak-0 drop and sizeToBucket formula matches power-of-two buckets" {
    _ = c.pthread_mutex_lock(&g_rt_test_mu);
    defer _ = c.pthread_mutex_unlock(&g_rt_test_mu);

    const base = rc.tky_live_allocations();
    const s = string.tky_str_from_cstr("moved-into-box");
    const fields = [_]abi.TkyVal{ abi.tkyInt(77), s };
    const hdr = rc.tky_box_new_move_obj(abi.TKY_OBJ_ADT, 1, 2, &fields);
    try std.testing.expectEqual(@as(u64, 1), hdr.rc);
    try std.testing.expectEqual(@as(i64, 77), rc.tky_box_get(abi.tkyObj(hdr), 0).payload.i64_val);
    const got = rc.tky_box_get(abi.tkyObj(hdr), 1);
    try std.testing.expect(strEqBytes(got, "moved-into-box"));
    rc.release(got);
    rc.tky_obj_drop_slow(hdr);
    try std.testing.expectEqual(base, rc.tky_live_allocations());

    // Mirror libc_wasm32.zig:sizeToBucket (MIN_CLASS_SHIFT = 5, NUM_BUCKETS = 20).
    const min_cap: usize = 1 << 5;
    const calcBucket = struct {
        fn f(size: usize) u32 {
            if (size <= min_cap) return 0;
            const b: u32 = @intCast((@bitSizeOf(usize) - @clz(size - 1)) - 5);
            return if (b < 20) b else 0xFFFF_FFFF;
        }
    }.f;
    try std.testing.expectEqual(@as(u32, 0), calcBucket(0));
    try std.testing.expectEqual(@as(u32, 0), calcBucket(1));
    try std.testing.expectEqual(@as(u32, 0), calcBucket(32));
    try std.testing.expectEqual(@as(u32, 1), calcBucket(33));
    try std.testing.expectEqual(@as(u32, 1), calcBucket(64));
    try std.testing.expectEqual(@as(u32, 2), calcBucket(65));
    try std.testing.expectEqual(@as(u32, 19), calcBucket(1 << 24));
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFFF), calcBucket((1 << 24) + 1));
}
