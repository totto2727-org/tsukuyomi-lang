// 2 MiB (32 x 64 KiB) superblock mmap arena backing native slab chunks.
//
// Each superblock maps SUPERBLOCK_RAW_BYTES (2 MiB + 64 KiB) with anonymous
// mmap and carves a single 64 KiB-aligned 2 MiB span inside it, preserving the
// exact original (raw_base, raw_len) for exact munmap on both Linux and
// macOS/Darwin without glibc 135,168 B per-chunk mmap over-allocation.
//
// All `*Locked` entrypoints require the caller to hold rc.zig's
// `g_central_pool_mu`. This module owns no mutex of its own.

const std = @import("std");
const builtin = @import("builtin");

pub const is_wasm = builtin.target.cpu.arch.isWasm();

pub const SLAB_CHUNK_BYTES: usize = 65536;
pub const CHUNKS_PER_SUPERBLOCK: usize = 32;
pub const SUPERBLOCK_DATA_BYTES: usize = CHUNKS_PER_SUPERBLOCK * SLAB_CHUNK_BYTES;
pub const SUPERBLOCK_RAW_BYTES: usize = SUPERBLOCK_DATA_BYTES + SLAB_CHUNK_BYTES;
pub const MAX_WARM_SUPERBLOCKS: u32 = 1;

const page_align = if (is_wasm) 1 else std.heap.page_size_min;

const ListState = enum(u8) {
    detached,
    empty,
    partial,
    full,
};

pub const SlabSuperblock = if (is_wasm) struct {} else struct {
    raw_base: [*]align(page_align) u8,
    raw_len: usize,
    aligned_base: usize,
    in_use_mask: u32 = 0,
    list_state: ListState = .detached,
    prev: ?*SlabSuperblock = null,
    next: ?*SlabSuperblock = null,
};

pub const ChunkSlot = if (is_wasm) struct {} else struct {
    ptr: [*]align(SLAB_CHUNK_BYTES) u8,
    sb: *SlabSuperblock,
    chunk_index: u8,
};

pub const PurgeEntry = if (is_wasm) struct {} else struct {
    sb: *SlabSuperblock,
    chunk_index: u8,
};

pub const UnmapList = if (is_wasm) struct {
    pub fn drainOffLock(_: *@This()) void {}
} else struct {
    head: ?*SlabSuperblock = null,

    pub fn push(self: *@This(), sb: *SlabSuperblock) void {
        std.debug.assert(sb.list_state == .detached);
        sb.prev = null;
        sb.next = self.head;
        self.head = sb;
    }

    pub fn drainOffLock(self: *@This()) void {
        var cur = self.head;
        self.head = null;
        while (cur) |sb| {
            const nxt = sb.next;
            // Unmap the full original mmap span directly — no madvise before munmap.
            _ = std.c.munmap(@ptrCast(sb.raw_base), sb.raw_len);
            std.c.free(@ptrCast(sb));
            cur = nxt;
        }
    }
};

const native_state = if (is_wasm) struct {} else struct {
    comptime {
        std.debug.assert(SLAB_CHUNK_BYTES >= page_align and SLAB_CHUNK_BYTES % page_align == 0);
        std.debug.assert(CHUNKS_PER_SUPERBLOCK == 32);
    }

    var g_partial_head: ?*SlabSuperblock = null;
    var g_full_head: ?*SlabSuperblock = null;
    var g_empty_head: ?*SlabSuperblock = null;
    var g_empty_sb_count: u32 = 0;

    var g_superblocks_mapped: u64 = 0;
    var g_superblocks_unmapped: u64 = 0;
    var g_chunks_purged: u64 = 0;

    inline fn chunkAddr(sb: *const SlabSuperblock, idx: u8) [*]align(SLAB_CHUNK_BYTES) u8 {
        std.debug.assert(idx < CHUNKS_PER_SUPERBLOCK);
        return @ptrFromInt(sb.aligned_base + @as(usize, idx) * SLAB_CHUNK_BYTES);
    }

    inline fn listPtr(state: ListState) *?*SlabSuperblock {
        return switch (state) {
            .empty => &g_empty_head,
            .partial => &g_partial_head,
            .full => &g_full_head,
            .detached => unreachable,
        };
    }

    inline fn unlinkLocked(sb: *SlabSuperblock) void {
        const state = sb.list_state;
        if (state == .detached) return;
        const list = listPtr(state);
        if (sb.prev) |p| p.next = sb.next else list.* = sb.next;
        if (sb.next) |n| n.prev = sb.prev;
        sb.prev = null;
        sb.next = null;
        sb.list_state = .detached;
        if (state == .empty) {
            std.debug.assert(g_empty_sb_count > 0);
            g_empty_sb_count -= 1;
        }
    }

    inline fn pushHeadLocked(state: ListState, sb: *SlabSuperblock) void {
        std.debug.assert(sb.list_state == .detached);
        const list = listPtr(state);
        sb.prev = null;
        sb.next = list.*;
        if (list.*) |h| h.prev = sb;
        list.* = sb;
        sb.list_state = state;
        if (state == .empty) {
            g_empty_sb_count += 1;
        }
    }
};

pub fn popAvailableChunkLocked() ?ChunkSlot {
    if (comptime is_wasm) return null;
    if (native_state.g_partial_head) |sb| {
        const avail_mask = ~sb.in_use_mask;
        std.debug.assert(avail_mask != 0);
        const bit: u5 = @intCast(@ctz(avail_mask));
        sb.in_use_mask |= @as(u32, 1) << bit;
        if (sb.in_use_mask == 0xFFFF_FFFF) {
            native_state.unlinkLocked(sb);
            native_state.pushHeadLocked(.full, sb);
        }
        const idx: u8 = @intCast(bit);
        return .{
            .ptr = native_state.chunkAddr(sb, idx),
            .sb = sb,
            .chunk_index = idx,
        };
    }
    if (native_state.g_empty_head) |sb| {
        native_state.unlinkLocked(sb);
        sb.in_use_mask = 1;
        native_state.pushHeadLocked(.partial, sb);
        return .{
            .ptr = native_state.chunkAddr(sb, 0),
            .sb = sb,
            .chunk_index = 0,
        };
    }
    return null;
}

pub fn mapNewSuperblockOffLock() ?ChunkSlot {
    if (comptime is_wasm) return null;
    const sb_raw = std.c.malloc(@sizeOf(SlabSuperblock)) orelse return null;
    const prot: std.c.PROT = .{ .READ = true, .WRITE = true };
    const flags: std.c.MAP = .{ .TYPE = .PRIVATE, .ANONYMOUS = true };
    const raw = std.c.mmap(null, SUPERBLOCK_RAW_BYTES, prot, flags, -1, 0);
    if (raw == std.c.MAP_FAILED) {
        std.c.free(sb_raw);
        return null;
    }
    const raw_addr = @intFromPtr(raw);
    const align_mask = SLAB_CHUNK_BYTES - 1;
    const aligned_base = (raw_addr + align_mask) & ~align_mask;
    std.debug.assert(aligned_base >= raw_addr);
    std.debug.assert(aligned_base + SUPERBLOCK_DATA_BYTES <= raw_addr + SUPERBLOCK_RAW_BYTES);

    const sb: *SlabSuperblock = @ptrCast(@alignCast(sb_raw));
    sb.* = .{
        .raw_base = @ptrCast(@alignCast(raw)),
        .raw_len = SUPERBLOCK_RAW_BYTES,
        .aligned_base = aligned_base,
        .in_use_mask = 1,
        .list_state = .detached,
        .prev = null,
        .next = null,
    };
    return .{
        .ptr = native_state.chunkAddr(sb, 0),
        .sb = sb,
        .chunk_index = 0,
    };
}

pub fn registerNewSuperblockLocked(sb: *SlabSuperblock) void {
    if (comptime is_wasm) return;
    std.debug.assert(sb.list_state == .detached);
    std.debug.assert(sb.in_use_mask == 1);
    native_state.pushHeadLocked(.partial, sb);
    native_state.g_superblocks_mapped += 1;
}

pub fn tryDirectUnmapChunkLocked(sb: *SlabSuperblock, chunk_index: u8, unmap_list: *UnmapList) bool {
    if (comptime is_wasm) return false;
    const mask: u32 = @as(u32, 1) << @as(u5, @intCast(chunk_index));
    std.debug.assert((sb.in_use_mask & mask) != 0);
    if (sb.in_use_mask == mask and native_state.g_empty_sb_count >= MAX_WARM_SUPERBLOCKS) {
        native_state.unlinkLocked(sb);
        sb.in_use_mask = 0;
        unmap_list.push(sb);
        native_state.g_superblocks_unmapped += 1;
        return true;
    }
    // Keep the chunk's bit set while madvise executes off-lock so no other
    // thread can allocate this chunk or unmap `sb` during purge.
    return false;
}

pub fn purgeChunkPagesOffLock(ch_ptr: *anyopaque) void {
    if (comptime is_wasm) return;
    const aligned: *align(page_align) anyopaque = @ptrCast(@alignCast(ch_ptr));
    if (comptime builtin.os.tag == .linux) {
        _ = std.c.madvise(aligned, SLAB_CHUNK_BYTES, std.c.MADV.DONTNEED);
    } else if (comptime builtin.os.tag.isDarwin()) {
        _ = std.c.madvise(aligned, SLAB_CHUNK_BYTES, std.c.MADV.FREE);
    } else if (comptime @typeInfo(std.c.MADV) == .@"struct") {
        if (comptime @hasDecl(std.c.MADV, "FREE")) {
            _ = std.c.madvise(aligned, SLAB_CHUNK_BYTES, std.c.MADV.FREE);
        } else if (comptime @hasDecl(std.c.MADV, "DONTNEED")) {
            _ = std.c.madvise(aligned, SLAB_CHUNK_BYTES, std.c.MADV.DONTNEED);
        }
    }
}

pub fn finishPurgeBatchLocked(entries: []const PurgeEntry, unmap_list: *UnmapList) void {
    if (comptime is_wasm) return;
    for (entries) |e| {
        const mask: u32 = @as(u32, 1) << @as(u5, @intCast(e.chunk_index));
        std.debug.assert((e.sb.in_use_mask & mask) != 0);
        const was_full = (e.sb.in_use_mask == 0xFFFF_FFFF);
        e.sb.in_use_mask &= ~mask;
        native_state.g_chunks_purged += 1;
        if (was_full) {
            native_state.unlinkLocked(e.sb);
            native_state.pushHeadLocked(.partial, e.sb);
        } else if (e.sb.in_use_mask == 0) {
            native_state.unlinkLocked(e.sb);
            if (native_state.g_empty_sb_count < MAX_WARM_SUPERBLOCKS) {
                native_state.pushHeadLocked(.empty, e.sb);
            } else {
                unmap_list.push(e.sb);
                native_state.g_superblocks_unmapped += 1;
            }
        }
    }
}

pub fn superblocksMappedLocked() u64 {
    if (comptime is_wasm) return 0;
    return native_state.g_superblocks_mapped;
}

pub fn superblocksUnmappedLocked() u64 {
    if (comptime is_wasm) return 0;
    return native_state.g_superblocks_unmapped;
}

pub fn chunksPurgedLocked() u64 {
    if (comptime is_wasm) return 0;
    return native_state.g_chunks_purged;
}

test "slab superblock alignment and bounds" {
    if (comptime is_wasm) return;
    const slot = mapNewSuperblockOffLock() orelse return error.OutOfMemory;
    defer {
        _ = std.c.munmap(@ptrCast(slot.sb.raw_base), slot.sb.raw_len);
        std.c.free(@ptrCast(slot.sb));
    }
    const raw_addr = @intFromPtr(slot.sb.raw_base);
    try std.testing.expectEqual(@as(usize, 0), slot.sb.aligned_base % SLAB_CHUNK_BYTES);
    try std.testing.expect(slot.sb.aligned_base >= raw_addr);
    try std.testing.expect(slot.sb.aligned_base + SUPERBLOCK_DATA_BYTES <= raw_addr + slot.sb.raw_len);
    try std.testing.expectEqual(@as(usize, SUPERBLOCK_RAW_BYTES), slot.sb.raw_len);
    try std.testing.expectEqual(@as(u8, 0), slot.chunk_index);
    try std.testing.expectEqual(@as(u32, 1), slot.sb.in_use_mask);

    for (0..CHUNKS_PER_SUPERBLOCK) |i| {
        const addr = @intFromPtr(native_state.chunkAddr(slot.sb, @intCast(i)));
        try std.testing.expectEqual(@as(usize, 0), addr % SLAB_CHUNK_BYTES);
        try std.testing.expect(addr + SLAB_CHUNK_BYTES <= raw_addr + slot.sb.raw_len);
    }
}

test "slab superblock warm reserve, reuse, and direct unmap" {
    if (comptime is_wasm) return;
    // Save and isolate global arena state so this unit test leaves rc.zig untouched.
    const saved_partial = native_state.g_partial_head;
    const saved_full = native_state.g_full_head;
    const saved_empty = native_state.g_empty_head;
    const saved_empty_cnt = native_state.g_empty_sb_count;
    const saved_mapped = native_state.g_superblocks_mapped;
    const saved_unmapped = native_state.g_superblocks_unmapped;
    const saved_purged = native_state.g_chunks_purged;
    native_state.g_partial_head = null;
    native_state.g_full_head = null;
    native_state.g_empty_head = null;
    native_state.g_empty_sb_count = 0;
    native_state.g_superblocks_mapped = 0;
    native_state.g_superblocks_unmapped = 0;
    native_state.g_chunks_purged = 0;
    defer {
        var cleanup: UnmapList = .{};
        while (native_state.g_partial_head) |sb| {
            native_state.unlinkLocked(sb);
            cleanup.push(sb);
        }
        while (native_state.g_full_head) |sb| {
            native_state.unlinkLocked(sb);
            cleanup.push(sb);
        }
        while (native_state.g_empty_head) |sb| {
            native_state.unlinkLocked(sb);
            cleanup.push(sb);
        }
        cleanup.drainOffLock();
        native_state.g_partial_head = saved_partial;
        native_state.g_full_head = saved_full;
        native_state.g_empty_head = saved_empty;
        native_state.g_empty_sb_count = saved_empty_cnt;
        native_state.g_superblocks_mapped = saved_mapped;
        native_state.g_superblocks_unmapped = saved_unmapped;
        native_state.g_chunks_purged = saved_purged;
    }

    // Fill sb1 completely (32 chunks) to verify partial -> full -> partial.
    const first = mapNewSuperblockOffLock() orelse return error.OutOfMemory;
    registerNewSuperblockLocked(first.sb);
    var slots_sb1: [CHUNKS_PER_SUPERBLOCK]ChunkSlot = undefined;
    slots_sb1[0] = first;
    for (1..CHUNKS_PER_SUPERBLOCK) |i| {
        slots_sb1[i] = popAvailableChunkLocked() orelse return error.ExpectedChunk;
        try std.testing.expectEqual(first.sb, slots_sb1[i].sb);
        try std.testing.expectEqual(@as(u8, @intCast(i)), slots_sb1[i].chunk_index);
    }
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFFF), first.sb.in_use_mask);
    try std.testing.expectEqual(ListState.full, first.sb.list_state);
    try std.testing.expect(popAvailableChunkLocked() == null);

    // Map sb2 and sb3.
    const sb2 = mapNewSuperblockOffLock() orelse return error.OutOfMemory;
    registerNewSuperblockLocked(sb2.sb);
    const sb3 = mapNewSuperblockOffLock() orelse return error.OutOfMemory;
    registerNewSuperblockLocked(sb3.sb);
    try std.testing.expectEqual(@as(u64, 3), superblocksMappedLocked());

    // Release sb2's only chunk via purge -> moves to .empty warm reserve (count == 1).
    var unmap_list: UnmapList = .{};
    try std.testing.expect(!tryDirectUnmapChunkLocked(sb2.sb, 0, &unmap_list));
    purgeChunkPagesOffLock(@ptrCast(sb2.ptr));
    const e_sb2 = [_]PurgeEntry{.{ .sb = sb2.sb, .chunk_index = 0 }};
    finishPurgeBatchLocked(&e_sb2, &unmap_list);
    try std.testing.expectEqual(@as(u32, 1), native_state.g_empty_sb_count);
    try std.testing.expectEqual(@as(u64, 0), superblocksUnmappedLocked());

    // Release sb3's only chunk -> warm reserve is full, so direct unmap succeeds immediately.
    try std.testing.expect(tryDirectUnmapChunkLocked(sb3.sb, 0, &unmap_list));
    unmap_list.drainOffLock();
    try std.testing.expectEqual(@as(u64, 1), superblocksUnmappedLocked());
    try std.testing.expectEqual(@as(u32, 1), native_state.g_empty_sb_count);

    // Release one chunk from full sb1 -> transitions back to partial.
    try std.testing.expect(!tryDirectUnmapChunkLocked(first.sb, 5, &unmap_list));
    const e_sb1 = [_]PurgeEntry{.{ .sb = first.sb, .chunk_index = 5 }};
    finishPurgeBatchLocked(&e_sb1, &unmap_list);
    try std.testing.expectEqual(ListState.partial, first.sb.list_state);
    try std.testing.expectEqual(@as(u64, 2), chunksPurgedLocked());

    // Warm reserve superblock sb2 is reused when sb1 is full again.
    const refilled_sb1 = popAvailableChunkLocked() orelse return error.ExpectedChunk;
    try std.testing.expectEqual(first.sb, refilled_sb1.sb);
    try std.testing.expectEqual(@as(u8, 5), refilled_sb1.chunk_index);
    const reused_sb2 = popAvailableChunkLocked() orelse return error.ExpectedChunk;
    try std.testing.expectEqual(sb2.sb, reused_sb2.sb);
    try std.testing.expectEqual(@as(u32, 0), native_state.g_empty_sb_count);
    try std.testing.expectEqual(ListState.partial, sb2.sb.list_state);
}
