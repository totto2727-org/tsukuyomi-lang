const std = @import("std");
const builtin = @import("builtin");
const abi = @import("abi.zig");
const rc = @import("rc.zig");
const fiber = @import("fiber.zig");
const buffer = @import("buffer.zig");
const collections = @import("collections.zig");
const string = @import("string.zig");
const os = @import("os.zig");

pub const c = std.c;

// Serializes tests that assert exact process-wide live allocation deltas or exit code.
pub var g_rt_test_mu: c.pthread_mutex_t = c.PTHREAD_MUTEX_INITIALIZER;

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

pub fn strEqBytes(v: abi.TkyVal, expected: []const u8) bool {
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

    // 1. Array (immortal empty singleton: first push allocates, subsequent unique pushes reuse in place)
    const c0 = rc.tky_cow_reuses();
    const a0 = collections.tky_array_empty();
    try std.testing.expect(!rc.isUnique(a0));
    const a1 = collections.tky_array_push(a0, abi.tkyInt(10));
    try std.testing.expect(a1.payload.obj != a0.payload.obj);
    const p1 = a1.payload.obj;
    rc.release(a0);
    const a2 = collections.tky_array_push(a1, abi.tkyInt(20));
    try std.testing.expectEqual(p1, a2.payload.obj);
    rc.release(a1);
    const a3 = collections.tky_array_set(a2, 0, abi.tkyInt(99));
    try std.testing.expectEqual(p1, a3.payload.obj);
    rc.release(a2);
    try std.testing.expect(rc.tky_cow_reuses() >= c0 + 2);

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
    try std.testing.expectEqual(@as(i64, 12), collections.tky_array_len(st_file));
    try std.testing.expectEqual(@as(i64, 1), collections.tky_array_get(st_file, 0).payload.i64_val);
    try std.testing.expectEqual(@as(i64, 1), collections.tky_array_get(st_file, 1).payload.i64_val);
    try std.testing.expectEqual(@as(i64, raw_bytes.len), collections.tky_array_get(st_file, 2).payload.i64_val);
    try std.testing.expect(collections.tky_array_get(st_file, 9).payload.i64_val > 0);
    try std.testing.expectEqual(collections.tky_array_get(st_file, 11).payload.i64_val, collections.tky_array_get(st_file, 10).payload.i64_val);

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
pub extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
pub extern "c" fn unsetenv(name: [*:0]const u8) c_int;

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
    // First push allocates off immortal empty singleton; remaining 99 reuse in place.
    try std.testing.expectEqual(cow_before + 8 * 99, rc.tky_cow_reuses());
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

    // 2. Empty unique boxed upgrade on push_i64_obj / push_f64_obj; immortal empty clones; non-empty stays boxed
    const imm_empty = collections.tky_array_empty();
    const imm_upgraded_i = collections.tky_array_push_i64_obj(imm_empty.payload.obj, 42);
    try std.testing.expect(imm_upgraded_i != imm_empty.payload.obj);
    rc.release(imm_empty);
    rc.releaseObj(imm_upgraded_i);

    const empty_to_i = collections.tky_array_new(0, null);
    const empty_to_i_ptr = empty_to_i.payload.obj;
    const upgraded_i = collections.tky_array_push_i64_obj(empty_to_i_ptr, 42);
    try std.testing.expectEqual(empty_to_i_ptr, upgraded_i);
    try std.testing.expectEqual(abi.TKY_ARRAY_LAYOUT_I64, upgraded_i.tag);
    rc.release(empty_to_i);
    rc.releaseObj(upgraded_i);

    const empty_to_f = collections.tky_array_new(0, null);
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
    buffer.tky_simd_from_array(frozen_f, @backingInt(abi.TkySimdElem.f64), 4, &out_f64);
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
    buffer.tky_simd_from_array(frozen_i, @backingInt(abi.TkySimdElem.i64), 4, &out_i64);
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

const tests_coro = @import("tests_coro.zig");
const dummyLegacy = tests_coro.dummyLegacy;
test {
    _ = @import("tests_coro.zig");
}
test {
    _ = @import("tests_values.zig");
}

test "security regressions: atomic_int_array, collection hashing, os nofollow/symlink/nul/tmp/umask/cov" {
    _ = c.pthread_mutex_lock(&g_rt_test_mu);
    defer _ = c.pthread_mutex_unlock(&g_rt_test_mu);
    const base = rc.tky_live_allocations();

    // 1. AtomicIntArray rejects forged TKY_OBJ_RECORD handles
    const arr = buffer.tky_atomic_int_array_new(4, 10);
    try std.testing.expectEqual(@as(i64, 4), buffer.tky_atomic_int_array_len(arr));
    try std.testing.expectEqual(@as(i64, 10), buffer.tky_atomic_int_array_load(arr, 1, 0));
    try std.testing.expect(buffer.tky_atomic_int_array_store(arr, 1, 20, 0));
    try std.testing.expectEqual(@as(i64, 20), buffer.tky_atomic_int_array_fetch_add(arr, 1, 5, 0));
    try std.testing.expectEqual(@as(i64, 25), buffer.tky_atomic_int_array_fetch_sub(arr, 1, 3, 0));
    try std.testing.expect(buffer.tky_atomic_int_array_cas(arr, 1, 22, 99, 0));
    try std.testing.expectEqual(@as(i64, 99), buffer.tky_atomic_int_array_load(arr, 1, 0));
    rc.release(arr);

    const forged_fields = [_]abi.TkyVal{
        abi.tkyInt(0x544B5941544D4152),
        abi.tkyInt(16),
        abi.tkyInt(0x1000),
    };
    const forged = rc.tky_box_new(abi.TKY_OBJ_RECORD, 0, 3, &forged_fields);
    try std.testing.expectEqual(@as(i64, 0), buffer.tky_atomic_int_array_len(forged));
    try std.testing.expectEqual(@as(i64, 0), buffer.tky_atomic_int_array_load(forged, 0, 0));
    try std.testing.expect(!buffer.tky_atomic_int_array_store(forged, 0, 1, 0));
    try std.testing.expectEqual(@as(i64, 0), buffer.tky_atomic_int_array_fetch_add(forged, 0, 1, 0));
    try std.testing.expectEqual(@as(i64, 0), buffer.tky_atomic_int_array_fetch_sub(forged, 0, 1, 0));
    try std.testing.expect(!buffer.tky_atomic_int_array_cas(forged, 0, 0, 1, 0));
    rc.release(forged);

    // 2. Order-independent deterministic hashing for IMAP and SET
    const ka = string.tky_str_from_cstr("alpha");
    const kb = string.tky_str_from_cstr("beta");
    const m0 = collections.tky_imap_empty();
    const m1a = collections.tky_imap_set(m0, ka, abi.tkyInt(1));
    const m1 = collections.tky_imap_set(m1a, kb, abi.tkyInt(2));
    const m2a = collections.tky_imap_set(m0, kb, abi.tkyInt(2));
    const m2 = collections.tky_imap_set(m2a, ka, abi.tkyInt(1));
    try std.testing.expect(rc.tky_val_eq(m1, m2));
    try std.testing.expectEqual(rc.tky_val_hash_i64(m1), rc.tky_val_hash_i64(m2));
    try std.testing.expectEqual(rc.valHashKeyedU32(m1), rc.valHashKeyedU32(m2));
    rc.release(m2);
    rc.release(m2a);
    rc.release(m1);
    rc.release(m1a);
    rc.release(m0);

    const s0 = collections.tky_set_empty();
    const s1a = collections.tky_set_add(s0, ka);
    const s1 = collections.tky_set_add(s1a, kb);
    const s2a = collections.tky_set_add(s0, kb);
    const s2 = collections.tky_set_add(s2a, ka);
    try std.testing.expect(rc.tky_val_eq(s1, s2));
    try std.testing.expectEqual(rc.tky_val_hash_i64(s1), rc.tky_val_hash_i64(s2));
    try std.testing.expectEqual(rc.valHashKeyedU32(s1), rc.valHashKeyedU32(s2));
    rc.release(s2);
    rc.release(s2a);
    rc.release(s1);
    rc.release(s1a);
    rc.release(s0);
    rc.release(kb);
    rc.release(ka);

    // 3. Embedded NUL rejection, nofollow dir listing, symlink safety, tmp_path, umask, copy_atomic, cov_dump
    var dir_buf: [256]u8 = undefined;
    const root_dir = try makeTmpDir(&dir_buf, "sec");
    const root_v = string.tky_str_new(root_dir.ptr, root_dir.len);
    {
        defer {
            var rm_out: abi.TkyOutcome = .{};
            _ = os.tky_fs_remove_all(root_v, &rm_out);
            rc.release(rm_out.value);
            rc.release(root_v);
        }

        var p1: [512]u8 = undefined;
        var p2: [512]u8 = undefined;
        var p3: [512]u8 = undefined;
        var p4: [512]u8 = undefined;
        const real_dir = try bufPrintZ(&p1, "{s}/real_dir", .{root_dir});
        const link_dir = try bufPrintZ(&p2, "{s}/link_dir", .{root_dir});
        const victim = try bufPrintZ(&p3, "{s}/victim.txt", .{root_dir});
        const link_file = try bufPrintZ(&p4, "{s}/link_file", .{root_dir});
        try std.testing.expectEqual(@as(c_int, 0), c.mkdir(real_dir.ptr, 0o700));
        try writeRawFile(victim.ptr, "keep-secret");
        try std.testing.expectEqual(@as(c_int, 0), c.chmod(victim.ptr, 0o666));
        try std.testing.expectEqual(@as(c_int, 0), symlink(real_dir.ptr, link_dir.ptr));
        try std.testing.expectEqual(@as(c_int, 0), symlink(victim.ptr, link_file.ptr));

        const nul_raw = "/tmp/x\x00evil";
        const nul_v = string.tky_str_new(nul_raw.ptr, nul_raw.len);
        try std.testing.expect(!os.tky_fs_exists(nul_v));
        var out: abi.TkyOutcome = .{};
        try std.testing.expect(os.tky_fs_read_file(nul_v, &out) != .ok);
        rc.release(out.value);
        try std.testing.expect(os.tky_fs_list_dir_types_nofollow(nul_v, &out) != .ok);
        rc.release(out.value);
        rc.release(nul_v);

        const real_dir_v = string.tky_str_new(real_dir.ptr, real_dir.len);
        const link_dir_v = string.tky_str_new(link_dir.ptr, link_dir.len);
        try std.testing.expectEqual(@as(abi.TkyStatus, .ok), os.tky_fs_list_dir_types_nofollow(real_dir_v, &out));
        rc.release(out.value);
        try std.testing.expectEqual(@as(abi.TkyStatus, .ok), os.tky_fs_list_dir_lstat_nofollow(real_dir_v, &out));
        rc.release(out.value);
        try std.testing.expect(os.tky_fs_list_dir_types_nofollow(link_dir_v, &out) != .ok);
        rc.release(out.value);
        try std.testing.expect(os.tky_fs_list_dir_lstat_nofollow(link_dir_v, &out) != .ok);
        rc.release(out.value);
        try std.testing.expectEqual(@as(abi.TkyStatus, .ok), os.tky_fs_list_dir_types(link_dir_v, &out));
        rc.release(out.value);
        rc.release(real_dir_v);
        rc.release(link_dir_v);

        // No-follow dirfd traversal and atomic bounded regular-file read
        var sub_buf: [512]u8 = undefined;
        const sub_dir = try bufPrintZ(&sub_buf, "{s}/real_dir/sub", .{root_dir});
        try std.testing.expectEqual(@as(c_int, 0), c.mkdir(sub_dir.ptr, 0o700));
        var sub_link_buf: [512]u8 = undefined;
        const sub_link = try bufPrintZ(&sub_link_buf, "{s}/real_dir/sub_lnk", .{root_dir});
        try std.testing.expectEqual(@as(c_int, 0), symlink(sub_dir.ptr, sub_link.ptr));
        var ig_buf: [512]u8 = undefined;
        const ig_file = try bufPrintZ(&ig_buf, "{s}/real_dir/sub/ig.txt", .{root_dir});
        try writeRawFile(ig_file.ptr, "hello-ig");

        const ok_under = os.tky_fs_list_dir_types_nofollow_under(real_dir.ptr, "sub");
        try std.testing.expectEqual(@as(i64, 0), rc.tky_box_get(ok_under, 0).payload.i64_val);
        rc.release(ok_under);
        const bad_under_final = os.tky_fs_list_dir_types_nofollow_under(real_dir.ptr, "sub_lnk");
        try std.testing.expectEqual(@as(i64, 1), rc.tky_box_get(bad_under_final, 0).payload.i64_val);
        rc.release(bad_under_final);
        const bad_under_mid = os.tky_fs_list_dir_types_nofollow_under(root_dir.ptr, "link_dir/sub");
        try std.testing.expectEqual(@as(i64, 1), rc.tky_box_get(bad_under_mid, 0).payload.i64_val);
        rc.release(bad_under_mid);

        const ok_lstat = os.tky_fs_list_dir_lstat_nofollow_res(real_dir.ptr);
        try std.testing.expectEqual(@as(i64, 0), rc.tky_box_get(ok_lstat, 0).payload.i64_val);
        rc.release(ok_lstat);
        const bad_lstat = os.tky_fs_list_dir_lstat_nofollow_res(link_dir.ptr);
        try std.testing.expectEqual(@as(i64, 1), rc.tky_box_get(bad_lstat, 0).payload.i64_val);
        rc.release(bad_lstat);

        const ok_read = os.tky_fs_read_regular_limited_nofollow(real_dir.ptr, "sub/ig.txt", 16, 1);
        try std.testing.expectEqual(@as(i64, 0), rc.tky_box_get(ok_read, 0).payload.i64_val);
        const ok_read_payload = rc.tky_box_get(ok_read, 1);
        try std.testing.expect(strEqBytes(ok_read_payload, "hello-ig"));
        rc.release(ok_read_payload);
        rc.release(ok_read);

        const over_read = os.tky_fs_read_regular_limited_nofollow(real_dir.ptr, "sub/ig.txt", 4, 1);
        try std.testing.expectEqual(@as(i64, 2), rc.tky_box_get(over_read, 0).payload.i64_val);
        rc.release(over_read);

        const dir_read = os.tky_fs_read_regular_limited_nofollow(real_dir.ptr, "sub", 16, 0);
        try std.testing.expectEqual(@as(i64, 1), rc.tky_box_get(dir_read, 0).payload.i64_val);
        rc.release(dir_read);

        const sym_read = os.tky_fs_read_regular_limited_nofollow(root_dir.ptr, "link_file", 64, 0);
        try std.testing.expectEqual(@as(i64, 1), rc.tky_box_get(sym_read, 0).payload.i64_val);
        rc.release(sym_read);

        try std.testing.expect(fiber.tky_rt_current_fiber_id() >= 1);

        // Cache root symlink rejection
        const stats_s = std.mem.span(os.tky_rt_dir_stats(link_dir.ptr));
        try std.testing.expectEqualStrings("0:0", stats_s);
        const prune_s = std.mem.span(os.tky_rt_prune_cache(link_dir.ptr, 0, 0, 0));
        try std.testing.expectEqualStrings("0:0", prune_s);
        try std.testing.expectEqual(@as(i64, 0), os.tky_rt_maybe_auto_prune(link_dir.ptr, 0, 0, 0));

        // fs_write_file replaces symlink without writing through or inheriting 0o666 mode
        const link_file_v = string.tky_str_new(link_file.ptr, link_file.len);
        const new_content = string.tky_str_from_cstr("fresh");
        try std.testing.expectEqual(@as(abi.TkyStatus, .ok), os.tky_fs_write_file(link_file_v, new_content, &out));
        rc.release(out.value);
        rc.release(new_content);
        rc.release(link_file_v);
        const victim_v = string.tky_str_new(victim.ptr, victim.len);
        try std.testing.expectEqual(@as(abi.TkyStatus, .ok), os.tky_fs_read_file(victim_v, &out));
        try std.testing.expect(strEqBytes(out.value, "keep-secret"));
        rc.release(out.value);
        rc.release(victim_v);

        // cov_dump refuses symlink target without truncating victim
        var p5: [512]u8 = undefined;
        const cov_link = try bufPrintZ(&p5, "{s}/cov_link.json", .{root_dir});
        try std.testing.expectEqual(@as(c_int, 0), symlink(victim.ptr, cov_link.ptr));
        const cov_link_v = string.tky_str_new(cov_link.ptr, cov_link.len);
        os.tky_cov_init(4);
        os.tky_cov_hit(1);
        os.tky_cov_dump(cov_link_v);
        rc.release(cov_link_v);
        const victim_v2 = string.tky_str_new(victim.ptr, victim.len);
        try std.testing.expectEqual(@as(abi.TkyStatus, .ok), os.tky_fs_read_file(victim_v2, &out));
        try std.testing.expect(strEqBytes(out.value, "keep-secret"));
        rc.release(out.value);
        rc.release(victim_v2);

        // tky_rt_tmp_path uniqueness and truncation rejection
        var tmp1: [512]u8 = undefined;
        const tp1 = os.tky_rt_tmp_path(victim.ptr);
        const tp1_span = std.mem.span(tp1);
        try std.testing.expect(tp1_span.len > victim.len);
        @memcpy(tmp1[0..tp1_span.len], tp1_span);
        const tp2 = std.mem.span(os.tky_rt_tmp_path(victim.ptr));
        try std.testing.expect(!std.mem.eql(u8, tmp1[0..tp1_span.len], tp2));
        var huge_path: [4200]u8 = @splat('a');
        huge_path[4199] = 0;
        try std.testing.expectEqual(@as(usize, 0), std.mem.len(os.tky_rt_tmp_path(@ptrCast(&huge_path))));

        // tky_rt_copy_atomic preserves mode and rejects directory source
        var p6: [512]u8 = undefined;
        const copied = try bufPrintZ(&p6, "{s}/copied.txt", .{root_dir});
        try std.testing.expectEqual(@as(c_int, 0), c.chmod(victim.ptr, 0o600));
        try std.testing.expectEqual(@as(i64, 0), os.tky_rt_copy_atomic(victim.ptr, copied.ptr));
        try std.testing.expectEqual(@as(u32, 0o600), try fileMode(copied.ptr));
        try std.testing.expectEqual(@as(i64, -1), os.tky_rt_copy_atomic(real_dir.ptr, copied.ptr));

        // tky_sys_umask stability
        const um1 = os.tky_sys_umask();
        const um2 = os.tky_sys_umask();
        try std.testing.expectEqual(um1, um2);
        try std.testing.expect(um1 >= 0 and um1 <= 0o777);

        // 4. Timeout interrupts structured zip children and blocked join waiters
        const TimeoutCtx = struct {
            fn slowSleep(
                ctx: ?*abi.TkyFiberCtx,
                _: ?*const abi.TkyEnv,
                _: ?[*]const abi.TkyVal,
                _: u32,
                _: ?[*]const abi.TkyVal,
                res: ?*abi.TkyOutcome,
            ) callconv(.c) c_int {
                const st = fiber.tky_clock_sleep_ms(ctx.?, 500);
                res.?.value = abi.tkyUnit();
                return st;
            }
            fn zipSlow(
                ctx: ?*abi.TkyFiberCtx,
                env: ?*const abi.TkyEnv,
                _: ?[*]const abi.TkyVal,
                _: u32,
                _: ?[*]const abi.TkyVal,
                res: ?*abi.TkyOutcome,
            ) callconv(.c) c_int {
                const left = rc.tky_closure_new(slowSleep, 0, null);
                const right = rc.tky_closure_new(slowSleep, 0, null);
                const st = fiber.tky_fiber_zip(ctx.?, env, left, right, res.?);
                rc.release(right);
                rc.release(left);
                return st;
            }
            fn awaitGate(
                ctx: ?*abi.TkyFiberCtx,
                _: ?*const abi.TkyEnv,
                caps: ?[*]const abi.TkyVal,
                _: u32,
                _: ?[*]const abi.TkyVal,
                res: ?*abi.TkyOutcome,
            ) callconv(.c) c_int {
                return fiber.tky_deferred_await(ctx.?, caps.?[0], res.?);
            }
            fn joinHandle(
                ctx: ?*abi.TkyFiberCtx,
                _: ?*const abi.TkyEnv,
                caps: ?[*]const abi.TkyVal,
                _: u32,
                _: ?[*]const abi.TkyVal,
                res: ?*abi.TkyOutcome,
            ) callconv(.c) c_int {
                return fiber.tky_fiber_join(ctx.?, caps.?[0], res.?);
            }
            fn runMain(ctx: ?*abi.TkyFiberCtx, env: ?*const abi.TkyEnv, res: ?*abi.TkyOutcome) callconv(.c) c_int {
                // (a) Structured zip children cancelled on timeout
                const zip_th = rc.tky_closure_new(zipSlow, 0, null);
                const st_a = fiber.tky_clock_timeout(ctx.?, env, 25, zip_th, res.?);
                rc.release(zip_th);
                std.debug.assert(st_a == abi.TKY_DONE_ERR);
                std.debug.assert(res.?.value.tag == abi.TKY_TAG_OBJ);
                std.debug.assert(res.?.value.payload.obj.?.kind == abi.TKY_OBJ_ERROR);
                std.debug.assert(res.?.value.payload.obj.?.tag == abi.BUILTIN_TIMEOUT_ERROR_TAG);
                rc.release(res.?.value);
                res.?.value = abi.tkyUnit();

                // (b) Blocked join waiter woken on timeout; drain child cleanly afterwards
                const gate = fiber.tky_deferred_make();
                const child_fn = rc.tky_closure_new(awaitGate, 1, &.{gate});
                var fh: abi.TkyOutcome = .{};
                const st_f = fiber.tky_fiber_fork(ctx.?, env, child_fn, &fh);
                rc.release(child_fn);
                std.debug.assert(st_f == abi.TKY_DONE_OK);

                const join_th = rc.tky_closure_new(joinHandle, 1, &.{fh.value});
                const st_b = fiber.tky_clock_timeout(ctx.?, env, 25, join_th, res.?);
                rc.release(join_th);
                std.debug.assert(st_b == abi.TKY_DONE_ERR);
                std.debug.assert(res.?.value.tag == abi.TKY_TAG_OBJ);
                std.debug.assert(res.?.value.payload.obj.?.kind == abi.TKY_OBJ_ERROR);
                std.debug.assert(res.?.value.payload.obj.?.tag == abi.BUILTIN_TIMEOUT_ERROR_TAG);
                rc.release(res.?.value);
                res.?.value = abi.tkyUnit();

                _ = fiber.tky_deferred_succeed(gate, abi.tkyUnit());
                var j_out: abi.TkyOutcome = .{};
                const st_j = fiber.tky_fiber_join(ctx.?, fh.value, &j_out);
                std.debug.assert(st_j == abi.TKY_DONE_OK);
                rc.release(j_out.value);
                rc.release(fh.value);
                rc.release(gate);
                return abi.TKY_DONE_OK;
            }
        };
        try std.testing.expectEqual(@as(c_int, 0), fiber.tky_runtime_run(TimeoutCtx.runMain));
    }

    try std.testing.expectEqual(base, rc.tky_live_allocations());
}

test "container allocation cap rejects requests exceeding MAX_CONTAINER_LEN" {
    try std.testing.expectEqual(@as(u64, 100_000_000_000), abi.MAX_CONTAINER_LEN);
    const over: u64 = abi.MAX_CONTAINER_LEN + 1;
    if (std.math.cast(usize, over)) |over_sz| {
        try std.testing.expect(buffer.tryBufAlloc(over_sz) == null);
    }
}

test "tky_rt_run_on_main_thread executes on OS thread 0 with concurrency and re-entrancy" {
    const base = rc.tky_live_allocations();
    const MainThreadTestCtx = struct {
        const darwin = if (builtin.os.tag.isDarwin()) struct {
            extern "c" fn pthread_main_np() callconv(.c) c_int;
        } else struct {};

        var worker_saw_main: std.atomic.Value(bool) = .init(true);
        var callback_saw_main: std.atomic.Value(bool) = .init(false);
        var callback_darwin_main_np: std.atomic.Value(c_int) = .init(0);
        var reentrant_ran: std.atomic.Value(bool) = .init(false);
        var bg_ran_during_main: std.atomic.Value(bool) = .init(false);
        var main_waiting: std.atomic.Value(bool) = .init(false);
        var fanout_count: std.atomic.Value(i32) = .init(0);
        var fanout_all_main: std.atomic.Value(bool) = .init(true);
        var reentrant_rc: std.atomic.Value(c_int) = .init(-99);

        fn reentrantCallback(_: ?*anyopaque) callconv(.c) void {
            if (!fiber.tky_rt_is_os_main_thread()) {
                fanout_all_main.store(false, .release);
            }
            reentrant_ran.store(true, .release);
        }

        fn primaryCallback(_: ?*anyopaque) callconv(.c) void {
            callback_saw_main.store(fiber.tky_rt_is_os_main_thread(), .release);
            if (comptime builtin.os.tag.isDarwin()) {
                callback_darwin_main_np.store(darwin.pthread_main_np(), .release);
            } else {
                callback_darwin_main_np.store(1, .release);
            }
            reentrant_rc.store(fiber.tky_rt_run_on_main_thread(reentrantCallback, null), .release);
            main_waiting.store(true, .release);
            var spins: usize = 0;
            while (!bg_ran_during_main.load(.acquire) and spins < 2000) : (spins += 1) {
                var ts: std.c.timespec = .{ .sec = 0, .nsec = 1_000_000 };
                _ = std.c.nanosleep(&ts, null);
            }
        }

        fn fanoutCallback(_: ?*anyopaque) callconv(.c) void {
            if (!fiber.tky_rt_is_os_main_thread()) {
                fanout_all_main.store(false, .release);
            }
            _ = fanout_count.fetchAdd(1, .acq_rel);
        }

        fn bgFiber(
            _: ?*abi.TkyFiberCtx,
            _: ?*const abi.TkyEnv,
            _: ?[*]const abi.TkyVal,
            _: u32,
            _: ?[*]const abi.TkyVal,
            res: ?*abi.TkyOutcome,
        ) callconv(.c) c_int {
            worker_saw_main.store(fiber.tky_rt_is_os_main_thread(), .release);
            var spins: usize = 0;
            while (!main_waiting.load(.acquire) and spins < 2000) : (spins += 1) {
                var ts: std.c.timespec = .{ .sec = 0, .nsec = 1_000_000 };
                _ = std.c.nanosleep(&ts, null);
            }
            bg_ran_during_main.store(true, .release);
            res.?.value = abi.tkyUnit();
            return abi.TKY_DONE_OK;
        }

        fn fanoutFiber(
            _: ?*abi.TkyFiberCtx,
            _: ?*const abi.TkyEnv,
            _: ?[*]const abi.TkyVal,
            _: u32,
            _: ?[*]const abi.TkyVal,
            res: ?*abi.TkyOutcome,
        ) callconv(.c) c_int {
            const rc_val = fiber.tky_rt_run_on_main_thread(fanoutCallback, null);
            std.debug.assert(rc_val == 0);
            res.?.value = abi.tkyUnit();
            return abi.TKY_DONE_OK;
        }

        fn runMain(ctx: ?*abi.TkyFiberCtx, env: ?*const abi.TkyEnv, res: ?*abi.TkyOutcome) callconv(.c) c_int {
            const bg_fn = rc.tky_closure_new(bgFiber, 0, null);
            var bg_handle: abi.TkyOutcome = .{};
            const bg_st = fiber.tky_fiber_fork(ctx.?, env, bg_fn, &bg_handle);
            rc.release(bg_fn);
            std.debug.assert(bg_st == abi.TKY_DONE_OK);

            const rc_primary = fiber.tky_rt_run_on_main_thread(primaryCallback, null);
            std.debug.assert(rc_primary == 0);

            var bg_out: abi.TkyOutcome = .{};
            std.debug.assert(fiber.tky_fiber_join(ctx.?, bg_handle.value, &bg_out) == abi.TKY_DONE_OK);
            rc.release(bg_out.value);
            rc.release(bg_handle.value);

            var handles: [4]abi.TkyVal = undefined;
            for (&handles) |*slot| {
                const f_cl = rc.tky_closure_new(fanoutFiber, 0, null);
                var fh: abi.TkyOutcome = .{};
                std.debug.assert(fiber.tky_fiber_fork(ctx.?, env, f_cl, &fh) == abi.TKY_DONE_OK);
                rc.release(f_cl);
                slot.* = fh.value;
            }
            for (handles) |h| {
                var j_out: abi.TkyOutcome = .{};
                std.debug.assert(fiber.tky_fiber_join(ctx.?, h, &j_out) == abi.TKY_DONE_OK);
                rc.release(j_out.value);
                rc.release(h);
            }

            res.?.value = abi.tkyUnit();
            return abi.TKY_DONE_OK;
        }
    };

    MainThreadTestCtx.worker_saw_main.store(true, .release);
    MainThreadTestCtx.callback_saw_main.store(false, .release);
    MainThreadTestCtx.callback_darwin_main_np.store(0, .release);
    MainThreadTestCtx.reentrant_ran.store(false, .release);
    MainThreadTestCtx.bg_ran_during_main.store(false, .release);
    MainThreadTestCtx.main_waiting.store(false, .release);
    MainThreadTestCtx.fanout_count.store(0, .release);
    MainThreadTestCtx.fanout_all_main.store(true, .release);
    MainThreadTestCtx.reentrant_rc.store(-99, .release);

    try std.testing.expectEqual(@as(c_int, 0), fiber.tky_runtime_run(MainThreadTestCtx.runMain));
    try std.testing.expect(!MainThreadTestCtx.worker_saw_main.load(.acquire));
    try std.testing.expect(MainThreadTestCtx.callback_saw_main.load(.acquire));
    try std.testing.expectEqual(@as(c_int, 1), MainThreadTestCtx.callback_darwin_main_np.load(.acquire));
    try std.testing.expect(MainThreadTestCtx.reentrant_ran.load(.acquire));
    try std.testing.expectEqual(@as(c_int, 0), MainThreadTestCtx.reentrant_rc.load(.acquire));
    try std.testing.expect(MainThreadTestCtx.bg_ran_during_main.load(.acquire));
    try std.testing.expectEqual(@as(i32, 4), MainThreadTestCtx.fanout_count.load(.acquire));
    try std.testing.expect(MainThreadTestCtx.fanout_all_main.load(.acquire));
    try std.testing.expectEqual(@as(c_int, -1), fiber.tky_rt_run_on_main_thread(null, null));
    try std.testing.expectEqual(base, rc.tky_live_allocations());
}

comptime {
    _ = @import("tests_perf_rt.zig");
}
