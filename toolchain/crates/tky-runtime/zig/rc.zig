const std = @import("std");
const builtin = @import("builtin");
const abi = @import("abi.zig");
pub const is_wasm = builtin.target.cpu.arch.isWasm();
const sys = if (is_wasm) @import("libc_wasm32.zig") else std.c;
const fiber = if (is_wasm) @import("fiber_wasm32.zig") else @import("fiber.zig");
const wasi = if (is_wasm) @import("wasi.zig") else struct {};
const collections = @import("collections.zig");

pub const qsort = if (is_wasm) sys.qsort else native_qsort.qsort;
const native_qsort = if (is_wasm) struct {} else struct {
    pub extern "c" fn qsort(
        base: *anyopaque,
        nmemb: usize,
        size: usize,
        compar: *const fn (*const anyopaque, *const anyopaque) callconv(.c) c_int,
    ) void;
};

// ============================================================================
// 1. Fiber-Local / Thread-Safe Perceus RC, Per-Worker Free-Lists & Live Delta
// ============================================================================

const TKY_POOL_CLASSES: usize = 7; // 0 = heap, 1..6 = small object size classes
const TKY_POOL_MAX_PER_CLASS: u32 = 4096;
const TKY_POOL_BATCH: u32 = 256;
const TKY_SLAB_CHUNK_BYTES: usize = 65536;

const k_pool_class_sizes = [TKY_POOL_CLASSES]usize{ 0, 48, 64, 80, 96, 128, 192 };

const TkyFreeNode = extern struct {
    next: ?*TkyFreeNode,
    from_slab: u8,
};

const TkySlabChunk = extern struct {
    next: ?*TkySlabChunk,
    _pad: [16 - @sizeOf(?*TkySlabChunk)]u8 = @splat(0),
};

comptime {
    std.debug.assert(@sizeOf(TkySlabChunk) == 16);
}

pub fn WorkStack(comptime T: type, comptime inline_cap: usize) type {
    return struct {
        inline_buf: [inline_cap]T = undefined,
        heap: ?[*]T = null,
        len: usize = 0,
        cap: usize = inline_cap,

        const Self = @This();

        pub fn push(self: *Self, item: T) void {
            if (self.len == self.cap) {
                const new_cap = std.math.mul(usize, self.cap, 2) catch tky_oom_abort("WorkStack");
                const new_bytes = std.math.mul(usize, new_cap, @sizeOf(T)) catch tky_oom_abort("WorkStack");
                if (self.heap) |h| {
                    const nh = sys.realloc(@ptrCast(h), new_bytes) orelse tky_oom_abort("WorkStack");
                    self.heap = @ptrCast(@alignCast(nh));
                } else {
                    const nh = sys.malloc(new_bytes) orelse tky_oom_abort("WorkStack");
                    const ptr: [*]T = @ptrCast(@alignCast(nh));
                    @memcpy(ptr[0..self.len], self.inline_buf[0..self.len]);
                    self.heap = ptr;
                }
                self.cap = new_cap;
            }
            if (self.heap) |h| {
                h[self.len] = item;
            } else {
                self.inline_buf[self.len] = item;
            }
            self.len += 1;
        }

        pub fn pop(self: *Self) ?T {
            if (self.len == 0) return null;
            self.len -= 1;
            return if (self.heap) |h| h[self.len] else self.inline_buf[self.len];
        }

        pub fn deinit(self: *Self) void {
            if (self.heap) |h| {
                sys.free(@ptrCast(h));
                self.heap = null;
            }
            self.len = 0;
            self.cap = inline_cap;
        }
    };
}

pub const TkyTlsState = struct {
    freelists: [TKY_POOL_CLASSES]?*TkyFreeNode = @splat(null),
    freelist_counts: [TKY_POOL_CLASSES]u32 = @splat(0),
    live_delta: i64 = 0,
    cow_reuses: i64 = 0,
    prev: ?*TkyTlsState = null,
    next: ?*TkyTlsState = null,
    registered: bool = false,
};

const CentralBatch = struct {
    head: ?*TkyFreeNode = null,
    count: u32 = 0,
};

var g_live_allocs: i64 = 0;
var g_cow_reuses: i64 = 0;

var g_slab_chunks: ?*TkySlabChunk = null;
var g_tls_single: TkyTlsState = .{};

const native_tls = if (is_wasm) struct {} else struct {
    var g_tls_mu: std.c.pthread_mutex_t = std.c.PTHREAD_MUTEX_INITIALIZER;
    var g_tls_head: ?*TkyTlsState = null;
    var g_tls_key: std.c.pthread_key_t = undefined;
    var g_tls_key_ready: bool = false;
    threadlocal var tky_tl_state: ?*TkyTlsState = null;

    // Dedicated central pool mutex — NEVER nest inside g_tls_mu.
    var g_central_pool_mu: std.c.pthread_mutex_t = std.c.PTHREAD_MUTEX_INITIALIZER;
    var g_central_freelists: [TKY_POOL_CLASSES]?*TkyFreeNode = @splat(null);
    var g_central_counts: [TKY_POOL_CLASSES]u32 = @splat(0);
};

const wasm_stderr = if (is_wasm) struct {
    pub extern fn tky_wasm_stderr_write(ptr: [*]const u8, len: usize) callconv(.c) void;
} else struct {};

pub fn stderrWrite(msg: []const u8) void {
    if (comptime is_wasm) {
        if (msg.len > 0) wasm_stderr.tky_wasm_stderr_write(msg.ptr, msg.len);
    } else {
        var written: usize = 0;
        while (written < msg.len) {
            const rc = std.c.write(2, msg.ptr + written, msg.len - written);
            if (rc <= 0) break;
            written += @intCast(rc);
        }
    }
}

pub fn stderrPrint(comptime fmt: []const u8, args: anytype) void {
    if (comptime is_wasm) {
        sys.stderrPrint(fmt, args);
    } else {
        var buf: [512]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, fmt, args) catch "tky_rt: fatal error\n";
        stderrWrite(msg);
    }
}

// Anti-CSE TLS barrier: prevents LLVM from hoisting/caching thread-local loads
// across cooperative fiber switches onto a different OS worker thread.
noinline fn tky_tls_store_raw(tls: ?*TkyTlsState) void {
    if (comptime is_wasm) {
        return;
    } else {
        var raw: usize = @intFromPtr(tls);
        asm volatile (""
            : [v] "+r" (raw),
            :
            : .{ .memory = true });
        native_tls.tky_tl_state = @ptrFromInt(raw);
        asm volatile ("" ::: .{ .memory = true });
    }
}

pub export fn tky_tls_load_raw() callconv(.c) ?*TkyTlsState {
    if (comptime is_wasm) {
        return &g_tls_single;
    } else {
        var raw: usize = @intFromPtr(native_tls.tky_tl_state);
        asm volatile (""
            : [v] "+r" (raw),
            :
            : .{ .memory = true });
        return @ptrFromInt(raw);
    }
}

fn centralPushChain(pc: u8, head: *TkyFreeNode, tail: *TkyFreeNode, count: u32) void {
    if (comptime is_wasm) {
        return;
    } else {
        if (count == 0) return;
        _ = std.c.pthread_mutex_lock(&native_tls.g_central_pool_mu);
        tail.next = native_tls.g_central_freelists[pc];
        native_tls.g_central_freelists[pc] = head;
        native_tls.g_central_counts[pc] += count;
        _ = std.c.pthread_mutex_unlock(&native_tls.g_central_pool_mu);
    }
}

fn centralPopBatch(pc: u8, max_n: u32) CentralBatch {
    if (comptime is_wasm) {
        return .{};
    } else {
        if (max_n == 0) return .{};
        _ = std.c.pthread_mutex_lock(&native_tls.g_central_pool_mu);
        const head = native_tls.g_central_freelists[pc] orelse {
            _ = std.c.pthread_mutex_unlock(&native_tls.g_central_pool_mu);
            return .{};
        };
        var tail = head;
        var count: u32 = 1;
        while (count < max_n) {
            const next = tail.next orelse break;
            tail = next;
            count += 1;
        }
        native_tls.g_central_freelists[pc] = tail.next;
        tail.next = null;
        native_tls.g_central_counts[pc] -= count;
        _ = std.c.pthread_mutex_unlock(&native_tls.g_central_pool_mu);
        return .{ .head = head, .count = count };
    }
}

fn tlsDrainFreelists(tls: *TkyTlsState) void {
    for (1..TKY_POOL_CLASSES) |cls| {
        var slab_head: ?*TkyFreeNode = null;
        var slab_tail: ?*TkyFreeNode = null;
        var slab_count: u32 = 0;
        var node = tls.freelists[cls];
        while (node) |n| {
            const next = n.next;
            if (n.from_slab == 0) {
                sys.free(n);
            } else {
                n.next = slab_head;
                if (slab_tail == null) slab_tail = n;
                slab_head = n;
                slab_count += 1;
            }
            node = next;
        }
        tls.freelists[cls] = null;
        tls.freelist_counts[cls] = 0;
        if (slab_head) |sh| {
            centralPushChain(@intCast(cls), sh, slab_tail.?, slab_count);
        }
    }
}

fn tlsFlushAndUnregister(tls: *TkyTlsState) void {
    if (comptime is_wasm) {
        return;
    } else {
        tlsDrainFreelists(tls);
        _ = std.c.pthread_mutex_lock(&native_tls.g_tls_mu);
        const delta = @atomicRmw(i64, &tls.live_delta, .Xchg, 0, .acq_rel);
        if (delta != 0) {
            _ = @atomicRmw(i64, &g_live_allocs, .Add, delta, .acq_rel);
        }
        const cow = @atomicRmw(i64, &tls.cow_reuses, .Xchg, 0, .acq_rel);
        if (cow != 0) {
            _ = @atomicRmw(i64, &g_cow_reuses, .Add, cow, .acq_rel);
        }
        if (tls.registered) {
            if (tls.prev) |p| {
                p.next = tls.next;
            } else {
                native_tls.g_tls_head = tls.next;
            }
            if (tls.next) |n| {
                n.prev = tls.prev;
            }
            tls.prev = null;
            tls.next = null;
            tls.registered = false;
        }
        _ = std.c.pthread_mutex_unlock(&native_tls.g_tls_mu);
    }
}

fn tky_tls_destroy(ptr: *anyopaque) callconv(.c) void {
    if (comptime is_wasm) {
        return;
    } else {
        const tls: *TkyTlsState = @ptrCast(@alignCast(ptr));
        tky_tls_store_raw(null);
        tlsFlushAndUnregister(tls);
        std.c.free(tls);
    }
}

fn ensureTlsKey() void {
    if (comptime is_wasm) return;
    _ = std.c.pthread_mutex_lock(&native_tls.g_tls_mu);
    if (!native_tls.g_tls_key_ready) {
        if (std.c.pthread_key_create(&native_tls.g_tls_key, tky_tls_destroy) != .SUCCESS) {
            _ = std.c.pthread_mutex_unlock(&native_tls.g_tls_mu);
            stderrWrite("tky_rt: pthread_key_create failed\n");
            std.c.abort();
        }
        native_tls.g_tls_key_ready = true;
    }
    _ = std.c.pthread_mutex_unlock(&native_tls.g_tls_mu);
}

noinline fn tlsInitSlow() *TkyTlsState {
    if (comptime is_wasm) return &g_tls_single;
    ensureTlsKey();
    if (std.c.pthread_getspecific(native_tls.g_tls_key)) |existing| {
        const tls: *TkyTlsState = @ptrCast(@alignCast(existing));
        tky_tls_store_raw(tls);
        return tls;
    }
    const raw = std.c.calloc(1, @sizeOf(TkyTlsState)) orelse {
        stderrWrite("tky_rt: out of memory allocating TLS state\n");
        std.c.abort();
    };
    const tls: *TkyTlsState = @ptrCast(@alignCast(raw));
    tls.* = .{};
    @atomicStore(i64, &tls.live_delta, 0, .monotonic);

    _ = std.c.pthread_mutex_lock(&native_tls.g_tls_mu);
    tls.next = native_tls.g_tls_head;
    if (native_tls.g_tls_head) |head| {
        head.prev = tls;
    }
    native_tls.g_tls_head = tls;
    tls.registered = true;
    _ = std.c.pthread_mutex_unlock(&native_tls.g_tls_mu);

    _ = std.c.pthread_setspecific(native_tls.g_tls_key, tls);
    tky_tls_store_raw(tls);
    return tls;
}

inline fn tlsGet() *TkyTlsState {
    if (comptime is_wasm) {
        return &g_tls_single;
    } else {
        if (@call(.never_inline, tky_tls_load_raw, .{})) |tls| {
            return tls;
        }
        return tlsInitSlow();
    }
}

pub fn tlsCleanupCurrentThread() void {
    if (comptime is_wasm) return;
    const tls = @call(.never_inline, tky_tls_load_raw, .{}) orelse return;
    tky_tls_store_raw(null);
    ensureTlsKey();
    _ = std.c.pthread_setspecific(native_tls.g_tls_key, null);
    tlsFlushAndUnregister(tls);
    std.c.free(tls);
}

pub fn tlsAddLive(delta: i64) void {
    const tls = tlsGet();
    if (comptime is_wasm) {
        tls.live_delta += delta;
    } else {
        const cur = @atomicLoad(i64, &tls.live_delta, .monotonic);
        @atomicStore(i64, &tls.live_delta, cur + delta, .monotonic);
    }
}

pub fn incCowReuse() void {
    const tls = tlsGet();
    if (comptime is_wasm) {
        tls.cow_reuses += 1;
    } else {
        @atomicStore(i64, &tls.cow_reuses, @atomicLoad(i64, &tls.cow_reuses, .monotonic) + 1, .monotonic);
    }
}

inline fn sizeToPoolClass(total_bytes: usize) u8 {
    if (total_bytes <= 48) return 1;
    if (total_bytes <= 64) return 2;
    if (total_bytes <= 80) return 3;
    if (total_bytes <= 96) return 4;
    if (total_bytes <= 128) return 5;
    if (total_bytes <= 192) return 6;
    return 0;
}

pub export fn tky_live_allocations() callconv(.c) i64 {
    if (comptime is_wasm) {
        return g_live_allocs + g_tls_single.live_delta;
    } else {
        _ = std.c.pthread_mutex_lock(&native_tls.g_tls_mu);
        var total = @atomicLoad(i64, &g_live_allocs, .acquire);
        var cur = native_tls.g_tls_head;
        while (cur) |s| {
            total += @atomicLoad(i64, &s.live_delta, .acquire);
            cur = s.next;
        }
        _ = std.c.pthread_mutex_unlock(&native_tls.g_tls_mu);
        return total;
    }
}

pub export fn tky_cow_reuses() callconv(.c) i64 {
    if (comptime is_wasm) {
        return g_cow_reuses + g_tls_single.cow_reuses;
    } else {
        _ = std.c.pthread_mutex_lock(&native_tls.g_tls_mu);
        var total = @atomicLoad(i64, &g_cow_reuses, .acquire);
        var cur = native_tls.g_tls_head;
        while (cur) |s| {
            total += @atomicLoad(i64, &s.cow_reuses, .acquire);
            cur = s.next;
        }
        _ = std.c.pthread_mutex_unlock(&native_tls.g_tls_mu);
        return total;
    }
}

fn slabRefill(tls: *TkyTlsState, pc: u8) [*]u8 {
    const stride = k_pool_class_sizes[pc];
    const count = TKY_SLAB_CHUNK_BYTES / stride;
    const raw = sys.malloc(@sizeOf(TkySlabChunk) + TKY_SLAB_CHUNK_BYTES) orelse {
        stderrPrint("tky_rt: out of memory allocating {d}-byte slab chunk\n", .{TKY_SLAB_CHUNK_BYTES});
        sys.abort();
    };
    const chunk: *TkySlabChunk = @ptrCast(@alignCast(raw));
    chunk._pad = @splat(0);

    if (comptime is_wasm) {
        chunk.next = g_slab_chunks;
        g_slab_chunks = chunk;
    } else {
        _ = std.c.pthread_mutex_lock(&native_tls.g_tls_mu);
        chunk.next = g_slab_chunks;
        g_slab_chunks = chunk;
        _ = std.c.pthread_mutex_unlock(&native_tls.g_tls_mu);
    }

    const start: [*]u8 = @as([*]u8, @ptrCast(chunk)) + @sizeOf(TkySlabChunk);
    var head = tls.freelists[pc];
    var i: usize = count;
    while (i > 1) {
        i -= 1;
        const node: *TkyFreeNode = @ptrCast(@alignCast(start + i * stride));
        node.next = head;
        node.from_slab = 1;
        head = node;
    }
    tls.freelists[pc] = head;
    tls.freelist_counts[pc] += @intCast(count - 1);
    return start;
}

noinline fn allocObjSlow(tls: *TkyTlsState, total: usize, size: usize, pc: u8, zero_body: bool) struct { base: [*]u8, from_slab: u8 } {
    @branchHint(.cold);
    if (pc > 0) {
        const batch = centralPopBatch(pc, TKY_POOL_BATCH);
        const base: [*]u8 = if (batch.head) |bhead| blk: {
            tls.freelists[pc] = bhead.next;
            tls.freelist_counts[pc] = batch.count - 1;
            break :blk @ptrCast(bhead);
        } else slabRefill(tls, pc);
        const from_slab: u8 = if (batch.head) |bhead| bhead.from_slab else 1;
        if (zero_body and size > @sizeOf(abi.TkyObjHeader)) {
            const body_off = @sizeOf(abi.TkyObjMeta) + @sizeOf(abi.TkyObjHeader);
            @memset(base[body_off .. body_off + (size - @sizeOf(abi.TkyObjHeader))], 0);
        }
        return .{ .base = base, .from_slab = from_slab };
    }
    const raw = (if (zero_body) sys.calloc(1, total) else sys.malloc(total)) orelse {
        stderrPrint("tky_rt: out of memory allocating {d} bytes\n", .{total});
        sys.abort();
    };
    return .{ .base = @ptrCast(raw), .from_slab = 0 };
}

inline fn allocObjInner(size: usize, kind: u32, tag: u32, drop_fn: abi.DropFn, zero_body: bool) *abi.TkyObjHeader {
    if (size > std.math.maxInt(usize) - @sizeOf(abi.TkyObjMeta)) {
        stderrWrite("tky_rt: object allocation size overflow\n");
        sys.abort();
    }
    const total = @sizeOf(abi.TkyObjMeta) + size;
    const pc = sizeToPoolClass(total);
    const tls = tlsGet();
    var base: [*]u8 = undefined;
    var from_slab: u8 = 0;

    if (pc > 0) {
        if (tls.freelists[pc]) |node| {
            tls.freelists[pc] = node.next;
            from_slab = node.from_slab;
            tls.freelist_counts[pc] -= 1;
            base = @ptrCast(node);
            if (zero_body and size > @sizeOf(abi.TkyObjHeader)) {
                const body_off = @sizeOf(abi.TkyObjMeta) + @sizeOf(abi.TkyObjHeader);
                @memset(base[body_off .. body_off + (size - @sizeOf(abi.TkyObjHeader))], 0);
            }
        } else {
            const slow = allocObjSlow(tls, total, size, pc, zero_body);
            base = slow.base;
            from_slab = slow.from_slab;
        }
    } else {
        const slow = allocObjSlow(tls, total, size, 0, zero_body);
        base = slow.base;
        from_slab = slow.from_slab;
    }

    const meta: *abi.TkyObjMeta = @ptrCast(@alignCast(base));
    meta.* = .{
        .shared = abi.SHARED_LOCAL,
        .pool_class = pc,
        .base_offset = @intCast(@sizeOf(abi.TkyObjMeta)),
        ._meta_pad = from_slab,
        ._meta_pad2 = 0,
    };

    const obj: *abi.TkyObjHeader = @ptrCast(@alignCast(base + @sizeOf(abi.TkyObjMeta)));
    obj.* = .{
        .rc = 1,
        .kind = kind,
        .tag = tag,
        .drop_fn = drop_fn,
    };

    const cur = if (comptime is_wasm) tls.live_delta else @atomicLoad(i64, &tls.live_delta, .monotonic);
    if (comptime is_wasm) {
        tls.live_delta = cur + 1;
    } else {
        @atomicStore(i64, &tls.live_delta, cur + 1, .monotonic);
    }
    return obj;
}

pub fn allocObj(size: usize, kind: u32, tag: u32, drop_fn: abi.DropFn) *abi.TkyObjHeader {
    return allocObjInner(size, kind, tag, drop_fn, true);
}

pub fn allocObjUninit(size: usize, kind: u32, tag: u32, drop_fn: abi.DropFn) *abi.TkyObjHeader {
    return allocObjInner(size, kind, tag, drop_fn, false);
}

pub fn retainObjVoid(obj: ?*abi.TkyObjHeader) void {
    const o = obj orelse return;
    const sh = abi.objMeta(o).shared;
    if (sh == abi.SHARED_IMMORTAL) return;
    if (sh == abi.SHARED_LOCAL) {
        o.rc += 1;
    } else if (comptime !is_wasm) {
        if (sh == abi.SHARED_ATOMIC) {
            _ = @atomicRmw(u64, &o.rc, .Add, 1, .monotonic);
        }
    }
}

pub fn retainObj(obj: ?*abi.TkyObjHeader) ?*abi.TkyObjHeader {
    retainObjVoid(obj);
    return obj;
}

pub fn releaseObj(obj: ?*abi.TkyObjHeader) void {
    const o = obj orelse return;
    const sh = abi.objMeta(o).shared;
    if (sh == abi.SHARED_LOCAL) {
        o.rc -= 1;
        if (o.rc == 0) {
            tky_obj_drop_slow(o);
        }
    } else if (comptime !is_wasm) {
        if (sh == abi.SHARED_ATOMIC) {
            if (@atomicRmw(u64, &o.rc, .Sub, 1, .acq_rel) == 1) {
                tky_obj_drop_slow(o);
            }
        }
    }
}

pub fn isUniqueObj(obj: ?*const abi.TkyObjHeader) bool {
    const o = obj orelse return false;
    const sh = abi.objMeta(o).shared;
    if (sh == abi.SHARED_LOCAL) {
        return o.rc == 1;
    }
    if (comptime !is_wasm) {
        if (sh == abi.SHARED_ATOMIC) {
            return @atomicLoad(u64, @constCast(&o.rc), .acquire) == 1;
        }
    }
    return false;
}

pub fn retain(v: abi.TkyVal) abi.TkyVal {
    if (v.tag == abi.TKY_TAG_OBJ) {
        retainObjVoid(v.payload.obj);
    }
    return v;
}

pub fn release(v: abi.TkyVal) void {
    if (v.tag == abi.TKY_TAG_OBJ) {
        releaseObj(v.payload.obj);
    }
}

pub fn isUnique(v: abi.TkyVal) bool {
    if (v.tag == abi.TKY_TAG_OBJ) {
        return isUniqueObj(v.payload.obj);
    }
    return false;
}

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

inline fn freeObjHeader(cur: *abi.TkyObjHeader, tls: *TkyTlsState) void {
    const meta = abi.objMeta(cur);
    const pc = meta.pool_class;
    const from_slab: u8 = @truncate(meta._meta_pad & 1);
    const base_off: usize = if (meta.base_offset == 0) @sizeOf(abi.TkyObjMeta) else meta.base_offset;
    const base: [*]u8 = @as([*]u8, @ptrCast(cur)) - base_off;
    if (comptime is_wasm) {
        tls.live_delta -= 1;
    } else {
        const live = @atomicLoad(i64, &tls.live_delta, .monotonic);
        @atomicStore(i64, &tls.live_delta, live - 1, .monotonic);
    }
    poolFreeBase(tls, base, pc, from_slab);
}

pub export fn tky_obj_drop_slow(obj: ?*abi.TkyObjHeader) callconv(.c) void {
    const first = obj orelse return;
    if (first.drop_fn == null) {
        freeObjHeader(first, tlsGet());
        return;
    }
    dropObjWorklistSlow(first);
}

noinline fn dropObjWorklistSlow(first: *abi.TkyObjHeader) void {
    var work: WorkStack(*abi.TkyObjHeader, 64) = .{};
    defer work.deinit();
    var cur_opt: ?*abi.TkyObjHeader = first;
    var tls: ?*TkyTlsState = null;
    while (cur_opt) |cur| {
        if (cur.drop_fn) |dfn| {
            switch (cur.kind) {
                abi.TKY_OBJ_RECORD, abi.TKY_OBJ_ADT, abi.TKY_OBJ_TUPLE, abi.TKY_OBJ_ERROR => {
                    const b: *abi.TkyBox = @ptrCast(@alignCast(cur));
                    const fields = b.fieldsPtr();
                    for (0..b.len) |i| releaseChildIntoWorklist(fields[i], &work);
                },
                abi.TKY_OBJ_CLOSURE => {
                    const c: *abi.TkyClosure = @ptrCast(@alignCast(cur));
                    const captures = c.capturesPtr();
                    for (0..c.ncaptures) |i| releaseChildIntoWorklist(captures[i], &work);
                },
                abi.TKY_OBJ_LAYER => {
                    const l: *abi.TkyLayer = @ptrCast(@alignCast(cur));
                    const entries = l.entriesPtr();
                    for (0..l.count) |i| {
                        releaseChildIntoWorklist(entries[i].vtable, &work);
                        releaseChildIntoWorklist(entries[i].build_fn, &work);
                        releaseChildIntoWorklist(entries[i].release_fn, &work);
                        releaseChildIntoWorklist(entries[i].make_fn, &work);
                    }
                },
                abi.TKY_OBJ_ARRAY, abi.TKY_OBJ_MUT_ARRAY => {
                    if (cur.tag == abi.TKY_ARRAY_LAYOUT_VAL) {
                        const v: *abi.TkyVec = @ptrCast(@alignCast(cur));
                        if (v.data) |data| {
                            for (0..v.len) |i| releaseChildIntoWorklist(data[i], &work);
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
                                releaseChildIntoWorklist(slots[i].key, &work);
                                releaseChildIntoWorklist(slots[i].val, &work);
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
            const loaded = tlsGet();
            tls = loaded;
            break :blk loaded;
        };
        freeObjHeader(cur, t);
        cur_opt = work.pop();
    }
}

inline fn poolFreeBase(tls: *TkyTlsState, base: [*]u8, pc: u8, from_slab: u8) void {
    if (pc > 0 and pc < TKY_POOL_CLASSES) {
        if (comptime is_wasm) {
            if (from_slab == 0) {
                sys.free(base);
            } else {
                const node: *TkyFreeNode = @ptrCast(@alignCast(base));
                node.next = tls.freelists[pc];
                node.from_slab = from_slab;
                tls.freelists[pc] = node;
                tls.freelist_counts[pc] += 1;
            }
        } else {
            if (from_slab == 0 and tls.freelist_counts[pc] >= TKY_POOL_MAX_PER_CLASS) {
                sys.free(base);
            } else {
                const node: *TkyFreeNode = @ptrCast(@alignCast(base));
                node.next = tls.freelists[pc];
                node.from_slab = from_slab;
                tls.freelists[pc] = node;
                tls.freelist_counts[pc] += 1;

                if (tls.freelist_counts[pc] > TKY_POOL_MAX_PER_CLASS) {
                    // Leave just-freed head intact (preserves LIFO reuse) and detach older tail batch.
                    var slab_head: ?*TkyFreeNode = null;
                    var slab_tail: ?*TkyFreeNode = null;
                    var slab_count: u32 = 0;
                    var cursor = node.next;
                    var detached: u32 = 0;
                    while (detached < TKY_POOL_BATCH) {
                        const n = cursor orelse break;
                        cursor = n.next;
                        detached += 1;
                        if (n.from_slab == 1) {
                            n.next = slab_head;
                            if (slab_tail == null) slab_tail = n;
                            slab_head = n;
                            slab_count += 1;
                        } else {
                            sys.free(n);
                        }
                    }
                    node.next = cursor;
                    tls.freelist_counts[pc] -= detached;
                    if (slab_head) |sh| {
                        centralPushChain(pc, sh, slab_tail.?, slab_count);
                    }
                }
            }
        }
    } else if (from_slab == 0) {
        sys.free(base);
    }
}

pub export fn tky_rt_retain_obj_shared(obj: ?*abi.TkyObjHeader) callconv(.c) void {
    if (comptime is_wasm) return;
    const o = obj orelse return;
    if (abi.objMeta(o).shared == abi.SHARED_ATOMIC) {
        _ = @atomicRmw(u64, &o.rc, .Add, 1, .monotonic);
    }
}

pub export fn tky_rt_release_obj_shared(obj: ?*abi.TkyObjHeader) callconv(.c) void {
    if (comptime is_wasm) return;
    const o = obj orelse return;
    if (abi.objMeta(o).shared == abi.SHARED_ATOMIC) {
        if (@atomicRmw(u64, &o.rc, .Sub, 1, .acq_rel) == 1) {
            tky_obj_drop_slow(o);
        }
    }
}

pub export fn tky_rt_retain(v: abi.TkyVal) callconv(.c) abi.TkyVal {
    return retain(v);
}

pub export fn tky_rt_release(v: abi.TkyVal) callconv(.c) void {
    release(v);
}

pub export fn tky_rt_is_unique(v: abi.TkyVal) callconv(.c) bool {
    return isUnique(v);
}

pub export fn tky_promote_shared_val(v: abi.TkyVal) callconv(.c) void {
    if (v.tag == abi.TKY_TAG_OBJ) {
        tky_promote_shared_obj(v.payload.obj);
    }
}

inline fn pushPromoteVal(v: abi.TkyVal, work: *WorkStack(*abi.TkyObjHeader, 64)) void {
    if (v.tag == abi.TKY_TAG_OBJ) {
        if (v.payload.obj) |child| {
            if (abi.objMeta(child).shared == abi.SHARED_LOCAL) work.push(child);
        }
    }
}

pub export fn tky_promote_shared_obj(obj: ?*abi.TkyObjHeader) callconv(.c) void {
    if (comptime is_wasm) return;
    const first = obj orelse return;
    const meta = abi.objMeta(first);
    if (meta.shared != abi.SHARED_LOCAL) return;
    if (first.drop_fn == null) {
        const cur_rc = first.rc;
        meta.shared = abi.SHARED_ATOMIC;
        @atomicStore(u64, &first.rc, cur_rc, .monotonic);
        return;
    }
    promoteSharedCompoundSlow(first);
}

noinline fn promoteSharedCompoundSlow(first: *abi.TkyObjHeader) void {
    var work: WorkStack(*abi.TkyObjHeader, 64) = .{};
    defer work.deinit();
    work.push(first);

    while (work.pop()) |o| {
        const meta = abi.objMeta(o);
        if (meta.shared != abi.SHARED_LOCAL) continue;

        const cur_rc = o.rc;
        meta.shared = abi.SHARED_ATOMIC;
        @atomicStore(u64, &o.rc, cur_rc, .monotonic);

        switch (o.kind) {
            abi.TKY_OBJ_RECORD,
            abi.TKY_OBJ_ADT,
            abi.TKY_OBJ_TUPLE,
            abi.TKY_OBJ_ERROR,
            => {
                const b: *abi.TkyBox = @ptrCast(@alignCast(o));
                const fields = b.fieldsPtr();
                for (0..b.len) |i| pushPromoteVal(fields[i], &work);
            },
            abi.TKY_OBJ_CLOSURE => {
                const c: *abi.TkyClosure = @ptrCast(@alignCast(o));
                const captures = c.capturesPtr();
                for (0..c.ncaptures) |i| pushPromoteVal(captures[i], &work);
            },
            abi.TKY_OBJ_LAYER => {
                const l: *abi.TkyLayer = @ptrCast(@alignCast(o));
                const entries = l.entriesPtr();
                for (0..l.count) |i| {
                    pushPromoteVal(entries[i].vtable, &work);
                    pushPromoteVal(entries[i].build_fn, &work);
                    pushPromoteVal(entries[i].release_fn, &work);
                    pushPromoteVal(entries[i].make_fn, &work);
                }
            },
            abi.TKY_OBJ_ARRAY, abi.TKY_OBJ_MUT_ARRAY => {
                const v: *abi.TkyVec = @ptrCast(@alignCast(o));
                if (v.hdr.tag == abi.TKY_ARRAY_LAYOUT_VAL) {
                    if (v.data) |data| {
                        for (0..v.len) |i| pushPromoteVal(data[i], &work);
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
            abi.TKY_OBJ_IMAP,
            abi.TKY_OBJ_SET,
            abi.TKY_OBJ_MUT_MAP,
            abi.TKY_OBJ_MUT_SET,
            => {
                const m: *abi.TkyMap = @ptrCast(@alignCast(o));
                if (m.slots) |slots| {
                    for (0..m.cap) |i| {
                        if (slots[i].state == 1) {
                            pushPromoteVal(slots[i].key, &work);
                            pushPromoteVal(slots[i].val, &work);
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
}

// ============================================================================
// Trap & Checked Allocation Helpers
// ============================================================================

pub export fn tky_bounds_trap(kind: ?[*:0]const u8, idx: i64, len: i64) callconv(.c) noreturn {
    const k: []const u8 = if (kind) |p| std.mem.span(p) else "index";
    stderrPrint("tky_rt: {s} index out of bounds (idx={d}, len={d})\n", .{ k, idx, len });
    sys.abort();
}

pub export fn tky_div_zero_trap() callconv(.c) noreturn {
    stderrWrite("tky_rt: integer division or modulo overflow/by zero\n");
    sys.abort();
}

pub export fn tky_oom_abort(context: ?[*:0]const u8) callconv(.c) noreturn {
    const ctx: []const u8 = if (context) |p| std.mem.span(p) else "allocation";
    stderrPrint("tky_rt: out of memory in {s}\n", .{ctx});
    sys.abort();
}

pub export fn tky_parse_trap(kind: ?[*:0]const u8, raw: ?[*]const u8, len: usize) callconv(.c) noreturn {
    const k: []const u8 = if (kind) |p| std.mem.span(p) else "value";
    const shown = @min(len, 64);
    const slice: []const u8 = if (raw) |p| p[0..shown] else "";
    const ellipsis: []const u8 = if (len > 64) "..." else "";
    stderrPrint("tky_rt: failed to parse {s} from \"{s}\"{s}\n", .{ k, slice, ellipsis });
    sys.abort();
}

pub export fn tky_crypto_unsupported_trap(op: i64) callconv(.c) void {
    stderrPrint("tky_rt: unsupported crypto operation (op={d})\n", .{op});
    sys.abort();
}

pub fn xmalloc(size: usize, context: [*:0]const u8) *anyopaque {
    return sys.malloc(if (size == 0) 1 else size) orelse tky_oom_abort(context);
}

pub fn xcalloc(count: usize, elem_size: usize, context: [*:0]const u8) ?*anyopaque {
    if (count == 0 or elem_size == 0) return null;
    if (count > std.math.maxInt(usize) / elem_size) {
        tky_oom_abort(context);
    }
    return sys.calloc(count, elem_size) orelse tky_oom_abort(context);
}

pub fn xreallocArray(ptr: ?*anyopaque, count: usize, elem_size: usize, context: [*:0]const u8) *anyopaque {
    if (elem_size == 0 or count > std.math.maxInt(usize) / elem_size) {
        tky_oom_abort(context);
    }
    const bytes = count * elem_size;
    return sys.realloc(ptr, if (bytes == 0) 1 else bytes) orelse tky_oom_abort(context);
}

// ============================================================================
// Closure
// ============================================================================

fn closureDrop(obj: ?*abi.TkyObjHeader) callconv(.c) void {
    const o = obj orelse return;
    const c: *abi.TkyClosure = @ptrCast(@alignCast(o));
    const captures = c.capturesPtr();
    for (0..c.ncaptures) |i| {
        release(captures[i]);
    }
}

pub const k_empty_env: abi.TkyEnv = .{};

const RawAllocMeta = extern struct {
    pool_class: u8 = 0,
    from_slab: u8 = 0,
    _pad0: u16 = 0,
    _pad1: u32 = 0,
    _pad2: u64 = 0,
};

comptime {
    std.debug.assert(@sizeOf(RawAllocMeta) == 16);
}

pub export fn tky_coro_alloc(size: usize) callconv(.c) ?*anyopaque {
    const req = if (size == 0) @as(usize, 1) else size;
    if (req > std.math.maxInt(usize) - @sizeOf(RawAllocMeta)) {
        stderrWrite("tky_rt: coroutine allocation size overflow\n");
        sys.abort();
    }
    const total = @sizeOf(RawAllocMeta) + req;
    const pc = sizeToPoolClass(total);
    const tls = tlsGet();
    var base: [*]u8 = undefined;
    var from_slab: u8 = 0;

    if (pc > 0) {
        if (tls.freelists[pc]) |node| {
            tls.freelists[pc] = node.next;
            from_slab = node.from_slab;
            tls.freelist_counts[pc] -= 1;
            base = @ptrCast(node);
        } else {
            const batch = centralPopBatch(pc, TKY_POOL_BATCH);
            if (batch.head) |head| {
                tls.freelists[pc] = head.next;
                tls.freelist_counts[pc] = batch.count - 1;
                from_slab = head.from_slab;
                base = @ptrCast(head);
            } else {
                base = slabRefill(tls, pc);
                from_slab = 1;
            }
        }
        @memset(base[@sizeOf(RawAllocMeta) .. @sizeOf(RawAllocMeta) + req], 0);
    } else {
        const raw = sys.calloc(1, total) orelse {
            stderrPrint("tky_rt: out of memory allocating {d} coro bytes\n", .{total});
            sys.abort();
        };
        base = @ptrCast(raw);
    }

    const meta: *RawAllocMeta = @ptrCast(@alignCast(base));
    meta.* = .{
        .pool_class = pc,
        .from_slab = from_slab,
    };
    if (comptime is_wasm) {
        tls.live_delta += 1;
    } else {
        const cur = @atomicLoad(i64, &tls.live_delta, .monotonic);
        @atomicStore(i64, &tls.live_delta, cur + 1, .monotonic);
    }
    return @ptrCast(base + @sizeOf(RawAllocMeta));
}

pub export fn tky_coro_free(ptr: ?*anyopaque, size: usize) callconv(.c) void {
    _ = size;
    const p = ptr orelse return;
    const base: [*]u8 = @as([*]u8, @ptrCast(p)) - @sizeOf(RawAllocMeta);
    const meta: *const RawAllocMeta = @ptrCast(@alignCast(base));
    const pc = meta.pool_class;
    const from_slab = meta.from_slab;

    const tls = tlsGet();
    if (comptime is_wasm) {
        tls.live_delta -= 1;
    } else {
        const cur = @atomicLoad(i64, &tls.live_delta, .monotonic);
        @atomicStore(i64, &tls.live_delta, cur - 1, .monotonic);
    }

    poolFreeBase(tls, base, pc, from_slab);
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
    if (e == &k_empty_env or !envHasAnyCap(e)) return null;
    const se: *SharedEnvImpl = @ptrCast(@alignCast(tky_coro_alloc(@sizeOf(SharedEnvImpl)).?));
    if (comptime is_wasm) {
        se.refs = 1;
    } else {
        @atomicStore(u32, &se.refs, 1, .monotonic);
    }
    for (0..abi.MAX_CAPS) |i| {
        if (e.caps[i].tag != abi.TKY_TAG_UNIT) {
            tky_promote_shared_val(e.caps[i]);
            se.env.caps[i] = retain(e.caps[i]);
        } else {
            se.env.caps[i] = abi.tkyUnit();
        }
    }
    return @ptrCast(se);
}

pub fn sharedEnvClone(env_opt: ?*const abi.TkyEnv) *abi.TkySharedEnv {
    const se: *SharedEnvImpl = @ptrCast(@alignCast(tky_coro_alloc(@sizeOf(SharedEnvImpl)).?));
    if (comptime is_wasm) {
        se.refs = 1;
    } else {
        @atomicStore(u32, &se.refs, 1, .monotonic);
    }
    if (env_opt) |e| {
        if (e != &k_empty_env) {
            for (0..abi.MAX_CAPS) |i| {
                if (e.caps[i].tag != abi.TKY_TAG_UNIT) {
                    tky_promote_shared_val(e.caps[i]);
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
    tky_promote_shared_val(val);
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
            tky_promote_shared_val(entries[i].vtable);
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
                releaseObj(se.env.caps[i].payload.obj);
            }
        }
        tky_coro_free(@ptrCast(se), @sizeOf(SharedEnvImpl));
    }
}

pub export fn tky_shared_env_ptr(env_opt: ?*const abi.TkySharedEnv) callconv(.c) *const abi.TkyEnv {
    const se: *const SharedEnvImpl = @ptrCast(@alignCast(env_opt orelse return &k_empty_env));
    return &se.env;
}

pub export fn tky_closure_new_coro(
    fn_ptr: abi.TkyClosureFn,
    coro_create_fn: ?abi.TkyCoroClosureCreateFn,
    flags: u32,
    ncaptures: u32,
    captures: ?[*]const abi.TkyVal,
) callconv(.c) abi.TkyVal {
    const cbytes = std.math.mul(usize, @as(usize, ncaptures), @sizeOf(abi.TkyVal)) catch tky_oom_abort("tky_closure_new_coro");
    const total = std.math.add(usize, @sizeOf(abi.TkyClosure), cbytes) catch tky_oom_abort("tky_closure_new_coro");
    if (ncaptures > 0 and captures == null) tky_oom_abort("tky_closure_new_coro");
    const obj = allocObjUninit(
        total,
        abi.TKY_OBJ_CLOSURE,
        0,
        closureDrop,
    );
    const c: *abi.TkyClosure = @ptrCast(@alignCast(obj));
    c.fn_ptr = fn_ptr;
    c.ncaptures = ncaptures;
    c.flags = flags;
    c.coro_create_fn = coro_create_fn;
    if (ncaptures > 0) {
        const src = captures.?;
        const dst = c.capturesPtr();
        for (0..ncaptures) |i| {
            dst[i] = retain(src[i]);
        }
    }
    return abi.tkyObj(&c.hdr);
}

pub export fn tky_closure_new(
    fn_ptr: abi.TkyClosureFn,
    ncaptures: u32,
    captures: ?[*]const abi.TkyVal,
) callconv(.c) abi.TkyVal {
    return tky_closure_new_coro(fn_ptr, null, abi.TKY_CLOS_FLAG_NONE, ncaptures, captures);
}

pub export fn tky_closure_call(
    ctx: ?*abi.TkyFiberCtx,
    env: ?*const abi.TkyEnv,
    closure: abi.TkyVal,
    argc: u32,
    argv: ?[*]const abi.TkyVal,
    out: ?*abi.TkyOutcome,
) callconv(.c) c_int {
    const obj = abi.tkyValAsObj(closure, abi.TKY_OBJ_CLOSURE) orelse {
        stderrWrite("tky_rt: attempted to call non-closure value\n");
        sys.abort();
    };
    const c: *const abi.TkyClosure = @ptrCast(@alignCast(obj));
    return c.fn_ptr(ctx, env, c.capturesConstPtr(), argc, argv, out);
}

// ============================================================================
// Layer & Evidence Passing (Pure + Effectful + Scoped)
// ============================================================================

fn layerDrop(obj: ?*abi.TkyObjHeader) callconv(.c) void {
    const o = obj orelse return;
    const l: *abi.TkyLayer = @ptrCast(@alignCast(o));
    const entries = l.entriesPtr();
    for (0..l.count) |i| {
        release(entries[i].vtable);
        release(entries[i].build_fn);
        release(entries[i].release_fn);
        release(entries[i].make_fn);
    }
}

pub export fn tky_layer_single(cap_slot: u32, vtable: abi.TkyVal) callconv(.c) abi.TkyVal {
    const obj = allocObj(@sizeOf(abi.TkyLayer) + @sizeOf(abi.TkyLayerEntry), abi.TKY_OBJ_LAYER, 0, layerDrop);
    const l: *abi.TkyLayer = @ptrCast(@alignCast(obj));
    l.count = 1;
    l.entriesPtr()[0] = .{
        .cap_slot = cap_slot,
        .vtable = retain(vtable),
        .build_fn = abi.tkyUnit(),
        .release_fn = abi.tkyUnit(),
        .make_fn = abi.tkyUnit(),
    };
    return abi.tkyObj(&l.hdr);
}

pub export fn tky_layer_effect(cap_slot: u32, build_fn: abi.TkyVal) callconv(.c) abi.TkyVal {
    const obj = allocObj(@sizeOf(abi.TkyLayer) + @sizeOf(abi.TkyLayerEntry), abi.TKY_OBJ_LAYER, 0, layerDrop);
    const l: *abi.TkyLayer = @ptrCast(@alignCast(obj));
    l.count = 1;
    l.entriesPtr()[0] = .{
        .cap_slot = cap_slot,
        .vtable = abi.tkyUnit(),
        .build_fn = retain(build_fn),
        .release_fn = abi.tkyUnit(),
        .make_fn = abi.tkyUnit(),
    };
    return abi.tkyObj(&l.hdr);
}

pub export fn tky_layer_scoped(
    cap_slot: u32,
    acquire_fn: abi.TkyVal,
    release_fn: abi.TkyVal,
    make_fn: abi.TkyVal,
) callconv(.c) abi.TkyVal {
    const obj = allocObj(@sizeOf(abi.TkyLayer) + @sizeOf(abi.TkyLayerEntry), abi.TKY_OBJ_LAYER, 0, layerDrop);
    const l: *abi.TkyLayer = @ptrCast(@alignCast(obj));
    l.count = 1;
    l.entriesPtr()[0] = .{
        .cap_slot = cap_slot,
        .vtable = abi.tkyUnit(),
        .build_fn = retain(acquire_fn),
        .release_fn = retain(release_fn),
        .make_fn = retain(make_fn),
    };
    return abi.tkyObj(&l.hdr);
}

pub export fn tky_layer_merge(base: abi.TkyVal, other: abi.TkyVal) callconv(.c) abi.TkyVal {
    const ba_obj = abi.tkyValAsObj(base, abi.TKY_OBJ_LAYER);
    const ob_obj = abi.tkyValAsObj(other, abi.TKY_OBJ_LAYER);
    if (ba_obj == null and ob_obj == null) {
        const obj = allocObj(@sizeOf(abi.TkyLayer), abi.TKY_OBJ_LAYER, 0, layerDrop);
        const out: *abi.TkyLayer = @ptrCast(@alignCast(obj));
        out.count = 0;
        return abi.tkyObj(&out.hdr);
    }
    if (ba_obj == null) return retain(other);
    if (ob_obj == null) return retain(base);
    const la: *const abi.TkyLayer = @ptrCast(@alignCast(ba_obj.?));
    const lb: *const abi.TkyLayer = @ptrCast(@alignCast(ob_obj.?));
    const total = std.math.add(u32, la.count, lb.count) catch tky_oom_abort("tky_layer_merge");
    const ebytes = std.math.mul(usize, @as(usize, total), @sizeOf(abi.TkyLayerEntry)) catch tky_oom_abort("tky_layer_merge");
    const alloc_sz = std.math.add(usize, @sizeOf(abi.TkyLayer), ebytes) catch tky_oom_abort("tky_layer_merge");
    const obj = allocObj(
        alloc_sz,
        abi.TKY_OBJ_LAYER,
        0,
        layerDrop,
    );
    const out: *abi.TkyLayer = @ptrCast(@alignCast(obj));
    out.count = total;
    const dst = out.entriesPtr();
    const ea = la.entriesConstPtr();
    const eb = lb.entriesConstPtr();
    for (0..la.count) |i| {
        dst[i] = .{
            .cap_slot = ea[i].cap_slot,
            .vtable = retain(ea[i].vtable),
            .build_fn = retain(ea[i].build_fn),
            .release_fn = retain(ea[i].release_fn),
            .make_fn = retain(ea[i].make_fn),
        };
    }
    for (0..lb.count) |i| {
        dst[la.count + i] = .{
            .cap_slot = eb[i].cap_slot,
            .vtable = retain(eb[i].vtable),
            .build_fn = retain(eb[i].build_fn),
            .release_fn = retain(eb[i].release_fn),
            .make_fn = retain(eb[i].make_fn),
        };
    }
    return abi.tkyObj(&out.hdr);
}

pub export fn tky_env_apply_layer(dst: *abi.TkyEnv, src: *const abi.TkyEnv, layer: abi.TkyVal) callconv(.c) void {
    dst.* = src.*;
    const obj = abi.tkyValAsObj(layer, abi.TKY_OBJ_LAYER) orelse return;
    const l: *const abi.TkyLayer = @ptrCast(@alignCast(obj));
    const entries = l.entriesConstPtr();
    for (0..l.count) |i| {
        const slot = entries[i].cap_slot;
        if (slot < abi.MAX_CAPS) {
            dst.caps[slot] = entries[i].vtable;
        }
    }
}

pub export fn tky_layer_provide(
    ctx: *abi.TkyFiberCtx,
    env: *const abi.TkyEnv,
    layer: abi.TkyVal,
    body_thunk: abi.TkyVal,
    out: *abi.TkyOutcome,
) callconv(.c) c_int {
    const obj = abi.tkyValAsObj(layer, abi.TKY_OBJ_LAYER) orelse {
        const unit_arg = abi.tkyUnit();
        return tky_closure_call(ctx, env, body_thunk, 1, @ptrCast(&unit_arg), out);
    };
    const l: *const abi.TkyLayer = @ptrCast(@alignCast(obj));
    const entries = l.entriesConstPtr();
    const n: usize = l.count;
    if (n == 0) {
        const unit_arg = abi.tkyUnit();
        return tky_closure_call(ctx, env, body_thunk, 1, @ptrCast(&unit_arg), out);
    }
    var cur_env = env.*;

    const stack_cap: usize = 8;
    var prev_stack: [stack_cap]abi.TkyVal = @splat(.{});
    var built_stack: [stack_cap]abi.TkyVal = @splat(.{});
    var res_stack: [stack_cap]abi.TkyVal = @splat(.{});
    var rel_stack: [stack_cap]abi.TkyVal = @splat(.{});

    var prev_raw: ?*anyopaque = null;
    var built_raw: ?*anyopaque = null;
    var res_raw: ?*anyopaque = null;
    var rel_raw: ?*anyopaque = null;
    defer {
        if (n > stack_cap) {
            sys.free(prev_raw);
            sys.free(built_raw);
            sys.free(res_raw);
            sys.free(rel_raw);
        }
    }

    var prev_caps: [*]abi.TkyVal = &prev_stack;
    var built_vtables: [*]abi.TkyVal = &built_stack;
    var acquired_res: [*]abi.TkyVal = &res_stack;
    var acquired_rel: [*]abi.TkyVal = &rel_stack;
    if (n > stack_cap) {
        prev_raw = xcalloc(n, @sizeOf(abi.TkyVal), "tky_layer_provide");
        built_raw = xcalloc(n, @sizeOf(abi.TkyVal), "tky_layer_provide");
        res_raw = xcalloc(n, @sizeOf(abi.TkyVal), "tky_layer_provide");
        rel_raw = xcalloc(n, @sizeOf(abi.TkyVal), "tky_layer_provide");
        prev_caps = @ptrCast(@alignCast(prev_raw.?));
        built_vtables = @ptrCast(@alignCast(built_raw.?));
        acquired_res = @ptrCast(@alignCast(res_raw.?));
        acquired_rel = @ptrCast(@alignCast(rel_raw.?));
        for (0..n) |i| {
            prev_caps[i] = abi.tkyUnit();
            built_vtables[i] = abi.tkyUnit();
            acquired_res[i] = abi.tkyUnit();
            acquired_rel[i] = abi.tkyUnit();
        }
    }

    var acquired: usize = 0;
    var st: c_int = abi.TKY_DONE_OK;
    var body_out: abi.TkyOutcome = .{ .value = abi.tkyUnit() };

    for (0..n) |i| {
        const e = &entries[i];
        const slot = e.cap_slot;
        if (slot < abi.MAX_CAPS) {
            prev_caps[i] = cur_env.caps[slot];
        }
        if (e.build_fn.tag == abi.TKY_TAG_UNIT) {
            built_vtables[i] = retain(e.vtable);
        } else if (e.make_fn.tag == abi.TKY_TAG_UNIT) {
            const unit_arg = abi.tkyUnit();
            var step_out: abi.TkyOutcome = .{ .value = abi.tkyUnit() };
            st = tky_closure_call(ctx, &cur_env, e.build_fn, 1, @ptrCast(&unit_arg), &step_out);
            if (st != abi.TKY_DONE_OK) {
                body_out = step_out;
                break;
            }
            built_vtables[i] = step_out.value;
        } else {
            const unit_arg = abi.tkyUnit();
            var acq_out: abi.TkyOutcome = .{ .value = abi.tkyUnit() };
            st = tky_closure_call(ctx, &cur_env, e.build_fn, 1, @ptrCast(&unit_arg), &acq_out);
            if (st != abi.TKY_DONE_OK) {
                body_out = acq_out;
                break;
            }
            const res = acq_out.value;
            var make_out: abi.TkyOutcome = .{ .value = abi.tkyUnit() };
            st = tky_closure_call(ctx, &cur_env, e.make_fn, 1, @ptrCast(&res), &make_out);
            if (st != abi.TKY_DONE_OK) {
                _ = @atomicRmw(u32, &ctx.cancel_mask_depth, .Add, 1, .acq_rel);
                var rel_out: abi.TkyOutcome = .{ .value = abi.tkyUnit() };
                _ = tky_closure_call(ctx, &cur_env, e.release_fn, 1, @ptrCast(&res), &rel_out);
                release(rel_out.value);
                _ = @atomicRmw(u32, &ctx.cancel_mask_depth, .Sub, 1, .acq_rel);
                release(res);
                body_out = make_out;
                break;
            }
            built_vtables[i] = make_out.value;
            acquired_res[i] = res;
            acquired_rel[i] = retain(e.release_fn);
        }
        if (slot < abi.MAX_CAPS) {
            cur_env.caps[slot] = built_vtables[i];
        }
        acquired = i + 1;
    }

    if (st == abi.TKY_DONE_OK) {
        const unit_arg = abi.tkyUnit();
        st = tky_closure_call(ctx, &cur_env, body_thunk, 1, @ptrCast(&unit_arg), &body_out);
    }

    // Unwind acquired layers in strict LIFO order with cancellation masked.
    var k = acquired;
    while (k > 0) {
        k -= 1;
        const slot = entries[k].cap_slot;
        if (slot < abi.MAX_CAPS) {
            cur_env.caps[slot] = prev_caps[k];
        }
        if (acquired_rel[k].tag != abi.TKY_TAG_UNIT) {
            _ = @atomicRmw(u32, &ctx.cancel_mask_depth, .Add, 1, .acq_rel);
            var rel_out: abi.TkyOutcome = .{ .value = abi.tkyUnit() };
            _ = tky_closure_call(ctx, &cur_env, acquired_rel[k], 1, @ptrCast(&acquired_res[k]), &rel_out);
            release(rel_out.value);
            _ = @atomicRmw(u32, &ctx.cancel_mask_depth, .Sub, 1, .acq_rel);
            release(acquired_rel[k]);
            release(acquired_res[k]);
        }
        release(built_vtables[k]);
    }

    out.* = body_out;
    return st;
}

pub export fn tky_env_get_cap_op(env: *const abi.TkyEnv, cap_slot: u32, op_idx: u32) callconv(.c) abi.TkyVal {
    if (cap_slot >= abi.MAX_CAPS) {
        stderrPrint("tky_rt: invalid capability slot {d}\n", .{cap_slot});
        sys.abort();
    }
    if (op_idx == abi.CAP_OP_IS_PROVIDED) {
        return abi.tkyBool(env.caps[cap_slot].tag != abi.TKY_TAG_UNIT);
    }
    return tky_box_get(env.caps[cap_slot], op_idx);
}

// ============================================================================
// Atomic Ref
// ============================================================================

pub export fn tky_ref_new(init: i64) callconv(.c) abi.TkyVal {
    const obj = allocObj(@sizeOf(abi.TkyRef), abi.TKY_OBJ_REF, 0, null);
    const r: *abi.TkyRef = @ptrCast(@alignCast(obj));
    if (comptime is_wasm) {
        r.val = init;
    } else {
        @atomicStore(i64, &r.val, init, .monotonic);
        // Refs are shareable across fibers; promote at birth so RC updates are atomic.
        tky_promote_shared_obj(&r.hdr);
    }
    return abi.tkyObj(&r.hdr);
}

pub export fn tky_ref_get(r: abi.TkyVal) callconv(.c) i64 {
    const obj = abi.tkyValAsObj(r, abi.TKY_OBJ_REF) orelse return 0;
    const ref: *const abi.TkyRef = @ptrCast(@alignCast(obj));
    if (comptime is_wasm) return ref.val;
    return @atomicLoad(i64, @constCast(&ref.val), .acquire);
}

pub export fn tky_ref_set(r: abi.TkyVal, v: i64) callconv(.c) void {
    const obj = abi.tkyValAsObj(r, abi.TKY_OBJ_REF) orelse return;
    const ref: *abi.TkyRef = @ptrCast(@alignCast(obj));
    if (comptime is_wasm) {
        ref.val = v;
    } else {
        @atomicStore(i64, &ref.val, v, .release);
    }
}

pub export fn tky_ref_inc(r: abi.TkyVal) callconv(.c) i64 {
    const obj = abi.tkyValAsObj(r, abi.TKY_OBJ_REF) orelse return 0;
    const ref: *abi.TkyRef = @ptrCast(@alignCast(obj));
    if (comptime is_wasm) {
        ref.val +%= 1;
        return ref.val;
    }
    return @atomicRmw(i64, &ref.val, .Add, 1, .acq_rel) +% 1;
}

// ============================================================================
// Unit Tests
// ============================================================================

test "alloc, retain, release, uniqueness, and pool reuse" {
    const base = tky_live_allocations();
    const s = makeStr("hello");
    try std.testing.expectEqual(base + 1, tky_live_allocations());
    try std.testing.expect(isUnique(s));
    try std.testing.expect(tky_rt_is_unique(s));

    const s2 = tky_rt_retain(s);
    try std.testing.expect(!isUnique(s));
    tky_rt_release(s2);
    try std.testing.expect(isUnique(s));

    tky_rt_release(s);
    try std.testing.expectEqual(base, tky_live_allocations());

    // Verify small-object free-list reuse keeps live count balanced and returns same slot.
    const a = makeStr("abc");
    const a_ptr = a.payload.obj;
    release(a);
    const b = makeStr("def");
    try std.testing.expectEqual(a_ptr, b.payload.obj);
    release(b);
    try std.testing.expectEqual(base, tky_live_allocations());
}

test "immortal ADT singletons and drop cascade" {
    const base = tky_live_allocations();
    const none = tky_option_none();
    try std.testing.expectEqual(abi.SHARED_IMMORTAL, abi.objMeta(none.payload.obj.?).shared);
    try std.testing.expect(!isUnique(none));
    try std.testing.expectEqual(base, tky_live_allocations());
    _ = retain(none);
    release(none);
    try std.testing.expectEqual(base, tky_live_allocations());

    const some_s = tky_option_some(makeStr("inner"));
    try std.testing.expectEqual(base + 2, tky_live_allocations());
    // Box retains its field, so release our temporary handle first? No, makeStr returned +1 and
    // tky_option_some retained to +2! Check uniqueness and release properly.
    const inner = tky_box_get(some_s, 0);
    try std.testing.expect(!isUnique(inner));
    release(inner);
    release(inner);
    release(some_s);
    try std.testing.expectEqual(base, tky_live_allocations());

    // Deeply nested box chain tests tail-chain flattening in tky_obj_drop_slow.
    var cur = abi.tkyInt(42);
    for (0..256) |i| {
        const pair = [2]abi.TkyVal{ abi.tkyInt(@intCast(i)), cur };
        const next = tky_box_new(abi.TKY_OBJ_TUPLE, 0, 2, &pair);
        release(cur);
        cur = next;
    }
    try std.testing.expectEqual(base + 256, tky_live_allocations());
    release(cur);
    try std.testing.expectEqual(base, tky_live_allocations());
}

test "promote shared transitions local RC to atomic recursively" {
    const base = tky_live_allocations();
    const leaf = makeStr("shared-leaf");
    const pair = [2]abi.TkyVal{ leaf, abi.tkyInt(7) };
    const box = tky_box_new(abi.TKY_OBJ_RECORD, 1, 2, &pair);
    release(leaf);

    try std.testing.expectEqual(abi.SHARED_LOCAL, abi.objMeta(box.payload.obj.?).shared);
    try std.testing.expectEqual(abi.SHARED_LOCAL, abi.objMeta(leaf.payload.obj.?).shared);

    tky_promote_shared_val(box);
    try std.testing.expectEqual(abi.SHARED_ATOMIC, abi.objMeta(box.payload.obj.?).shared);
    try std.testing.expectEqual(abi.SHARED_ATOMIC, abi.objMeta(leaf.payload.obj.?).shared);

    tky_rt_retain_obj_shared(box.payload.obj);
    try std.testing.expect(!isUnique(box));
    tky_rt_release_obj_shared(box.payload.obj);
    try std.testing.expect(isUnique(box));
    tky_rt_release_obj_shared(box.payload.obj);
    try std.testing.expectEqual(base, tky_live_allocations());
}

test "equality, hashing, ordering, list, closure, layer, ref" {
    const base = tky_live_allocations();

    // NaN / signed zero equality and hashing
    const nan = abi.tkyF64(std.math.nan(f64));
    try std.testing.expect(!tky_val_eq(nan, nan));
    try std.testing.expectEqual(tky_val_hash_i64(abi.tkyF64(0.0)), tky_val_hash_i64(abi.tkyF64(-0.0)));
    try std.testing.expectEqual(tky_val_hash_i64(abi.tkyF32(0.0)), tky_val_hash_i64(abi.tkyF32(-0.0)));

    // Unsigned UTF-8 string ordering
    const s_ascii = makeStr("a");
    const s_utf8 = makeStr("\xc3\xa9");
    defer {
        release(s_ascii);
        release(s_utf8);
    }
    try std.testing.expectEqual(@as(c_int, -1), valCmpImpl(s_ascii, s_utf8));
    try std.testing.expectEqual(@as(c_int, 1), valCmpImpl(s_utf8, s_ascii));
    try std.testing.expect(tky_val_eq(s_ascii, s_ascii));

    // Box ops (tuple)
    const elems = [3]abi.TkyVal{ abi.tkyInt(10), abi.tkyInt(20), abi.tkyInt(30) };
    const box = tky_box_new(abi.TKY_OBJ_TUPLE, 0, 3, &elems);
    defer release(box);
    try std.testing.expectEqual(@as(u32, 3), tky_box_len(box));
    try std.testing.expectEqual(@as(i64, 20), tky_box_get(box, 1).payload.i64_val);

    // Closure call
    const addCap = struct {
        fn call(
            _: ?*abi.TkyFiberCtx,
            _: ?*const abi.TkyEnv,
            caps: ?[*]const abi.TkyVal,
            argc: u32,
            argv: ?[*]const abi.TkyVal,
            out: ?*abi.TkyOutcome,
        ) callconv(.c) c_int {
            if (argc == 1) {
                out.?.value = abi.tkyInt(argv.?[0].payload.i64_val + caps.?[0].payload.i64_val);
            } else {
                out.?.value = abi.tkyInt(argv.?[0].payload.i64_val + argv.?[1].payload.i64_val);
            }
            return abi.TKY_DONE_OK;
        }
    }.call;

    const cap = abi.tkyInt(5);
    const cls = tky_closure_new(addCap, 1, @ptrCast(&cap));
    defer release(cls);
    var ctx: abi.TkyFiberCtx = .{ .reductions = 100 };
    const env: abi.TkyEnv = .{};
    const call_arg = abi.tkyInt(10);
    var call_out: abi.TkyOutcome = .{};
    try std.testing.expectEqual(abi.TKY_DONE_OK, tky_closure_call(&ctx, &env, cls, 1, @ptrCast(&call_arg), &call_out));
    try std.testing.expectEqual(@as(i64, 15), call_out.value.payload.i64_val);

    // Layer + env_get_cap_op
    const vt = abi.tkyInt(99);
    const l1 = tky_layer_single(3, vt);
    defer release(l1);
    var env2: abi.TkyEnv = .{};
    tky_env_apply_layer(&env2, &env, l1);
    try std.testing.expect(tky_env_get_cap_op(&env2, 3, abi.CAP_OP_IS_PROVIDED).payload.b_val);
    try std.testing.expect(!tky_env_get_cap_op(&env2, 4, abi.CAP_OP_IS_PROVIDED).payload.b_val);

    // Atomic ref
    const r = tky_ref_new(10);
    defer release(r);
    try std.testing.expectEqual(@as(i64, 10), tky_ref_get(r));
    tky_ref_set(r, 20);
    try std.testing.expectEqual(@as(i64, 21), tky_ref_inc(r));
    try std.testing.expectEqual(@as(i64, 21), tky_ref_get(r));

    // IO error helper
    var err_out: abi.TkyOutcome = .{};
    try std.testing.expectEqual(abi.TKY_DONE_ERR, makeIoError("boom", &err_out));
    try std.testing.expectEqual(abi.BUILTIN_IO_ERROR_TAG, tky_box_tag(err_out.value));
    release(err_out.value);

    // Explicit cleanup happens via defers; checked by final live-allocations test.
    try std.testing.expect(tky_tls_load_raw() != null);
    const cow_before = tky_cow_reuses();
    incCowReuse();
    try std.testing.expectEqual(cow_before + 1, tky_cow_reuses());

    // SIMD NaN must not shortcut pointer equality.
    const simd_raw = allocObj(32 + 8, abi.TKY_OBJ_SIMD, 0, null);
    defer releaseObj(simd_raw);
    const sp: [*]u8 = @as([*]u8, @ptrCast(simd_raw)) + 24;
    sp[0] = @backingInt(abi.TkySimdElem.f64);
    sp[1] = 0;
    const lanes: u16 = 1;
    const blen: u16 = 8;
    @memcpy(sp[2..4], std.mem.asBytes(&lanes));
    @memcpy(sp[4..6], std.mem.asBytes(&blen));
    const nan_bits = abi.f64ToBits(std.math.nan(f64));
    @memcpy((@as([*]u8, @ptrCast(simd_raw)) + 32)[0..8], std.mem.asBytes(&nan_bits));
    const simd_val = abi.tkyObj(simd_raw);
    try std.testing.expect(!tky_val_eq(simd_val, simd_val));
    try std.testing.expect(tky_val_hash_i64(simd_val) != 0);
    _ = base;
}

test "scoped layer LIFO unwind and rollback on make failure" {
    const base = tky_live_allocations();
    const log = tky_ref_new(0);
    defer release(log);

    const fns = struct {
        fn acq(
            _: ?*abi.TkyFiberCtx,
            _: ?*const abi.TkyEnv,
            caps: ?[*]const abi.TkyVal,
            _: u32,
            _: ?[*]const abi.TkyVal,
            out: ?*abi.TkyOutcome,
        ) callconv(.c) c_int {
            out.?.value = abi.tkyInt(caps.?[0].payload.i64_val);
            return abi.TKY_DONE_OK;
        }
        fn rel(
            _: ?*abi.TkyFiberCtx,
            _: ?*const abi.TkyEnv,
            caps: ?[*]const abi.TkyVal,
            _: u32,
            argv: ?[*]const abi.TkyVal,
            out: ?*abi.TkyOutcome,
        ) callconv(.c) c_int {
            const ref_val = caps.?[0];
            tky_ref_set(ref_val, tky_ref_get(ref_val) * 10 + argv.?[0].payload.i64_val);
            out.?.value = abi.tkyUnit();
            return abi.TKY_DONE_OK;
        }
        fn makeOk(
            _: ?*abi.TkyFiberCtx,
            _: ?*const abi.TkyEnv,
            _: ?[*]const abi.TkyVal,
            _: u32,
            argv: ?[*]const abi.TkyVal,
            out: ?*abi.TkyOutcome,
        ) callconv(.c) c_int {
            out.?.value = argv.?[0];
            return abi.TKY_DONE_OK;
        }
        fn makeFail(
            _: ?*abi.TkyFiberCtx,
            _: ?*const abi.TkyEnv,
            _: ?[*]const abi.TkyVal,
            _: u32,
            _: ?[*]const abi.TkyVal,
            out: ?*abi.TkyOutcome,
        ) callconv(.c) c_int {
            out.?.value = abi.tkyInt(-99);
            return abi.TKY_DONE_ERR;
        }
        fn bodyOk(
            _: ?*abi.TkyFiberCtx,
            env: ?*const abi.TkyEnv,
            _: ?[*]const abi.TkyVal,
            _: u32,
            _: ?[*]const abi.TkyVal,
            out: ?*abi.TkyOutcome,
        ) callconv(.c) c_int {
            out.?.value = abi.tkyInt(env.?.caps[1].payload.i64_val + env.?.caps[2].payload.i64_val);
            return abi.TKY_DONE_OK;
        }
    };

    const id1 = abi.tkyInt(1);
    const id2 = abi.tkyInt(2);
    const acq1 = tky_closure_new(fns.acq, 1, @ptrCast(&id1));
    const acq2 = tky_closure_new(fns.acq, 1, @ptrCast(&id2));
    const rel_fn = tky_closure_new(fns.rel, 1, @ptrCast(&log));
    const mk_fn = tky_closure_new(fns.makeOk, 0, null);
    const mk_fail = tky_closure_new(fns.makeFail, 0, null);
    const body = tky_closure_new(fns.bodyOk, 0, null);
    const l1 = tky_layer_scoped(1, acq1, rel_fn, mk_fn);
    const l2 = tky_layer_scoped(2, acq2, rel_fn, mk_fn);
    const merged = tky_layer_merge(l1, l2);
    const l2_fail = tky_layer_scoped(2, acq2, rel_fn, mk_fail);
    const merged_fail = tky_layer_merge(l1, l2_fail);
    defer {
        release(acq1);
        release(acq2);
        release(rel_fn);
        release(mk_fn);
        release(mk_fail);
        release(body);
        release(l1);
        release(l2);
        release(merged);
        release(l2_fail);
        release(merged_fail);
    }

    var ctx: abi.TkyFiberCtx = .{ .reductions = 100 };
    const env: abi.TkyEnv = .{};
    var out: abi.TkyOutcome = .{};
    try std.testing.expectEqual(abi.TKY_DONE_OK, tky_layer_provide(&ctx, &env, merged, body, &out));
    try std.testing.expectEqual(@as(i64, 3), out.value.payload.i64_val);
    // Strict LIFO: layer 2 released before layer 1 -> 21
    try std.testing.expectEqual(@as(i64, 21), tky_ref_get(log));

    // When layer 2 make_fn fails, layer 2 releases immediately and layer 1 unwinds in LIFO order.
    tky_ref_set(log, 0);
    var fail_out: abi.TkyOutcome = .{};
    try std.testing.expectEqual(abi.TKY_DONE_ERR, tky_layer_provide(&ctx, &env, merged_fail, body, &fail_out));
    try std.testing.expectEqual(@as(i64, -99), fail_out.value.payload.i64_val);
    try std.testing.expectEqual(@as(i64, 21), tky_ref_get(log));
    try std.testing.expectEqual(@as(u32, 0), ctx.cancel_mask_depth);
    _ = base;
}

test "tky_coro_free overflows per-thread freelist to central pool without corrupting chain" {
    const base = tky_live_allocations();
    const total: usize = TKY_POOL_MAX_PER_CLASS + 512;
    const ptrs = std.heap.c_allocator.alloc(?*anyopaque, total) catch unreachable;
    defer std.heap.c_allocator.free(ptrs);

    for (0..total) |i| {
        ptrs[i] = tky_coro_alloc(64);
        try std.testing.expect(ptrs[i] != null);
    }
    try std.testing.expectEqual(base + @as(i64, @intCast(total)), tky_live_allocations());

    for (0..total) |i| {
        tky_coro_free(ptrs[i], 64);
    }
    try std.testing.expectEqual(base, tky_live_allocations());

    for (0..1024) |i| {
        ptrs[i] = tky_coro_alloc(64);
        try std.testing.expect(ptrs[i] != null);
    }
    for (0..1024) |i| {
        tky_coro_free(ptrs[i], 64);
    }
    try std.testing.expectEqual(base, tky_live_allocations());
}

test "hardening: kind validation, ref wrapping, deterministic hash, and deep iterative traversals" {
    const base = tky_live_allocations();

    // Non-box / non-ref / non-layer rejection
    try std.testing.expectEqual(@as(u32, 0), tky_box_len(abi.tkyInt(7)));
    try std.testing.expectEqual(abi.TKY_TAG_UNIT, tky_box_get(abi.tkyInt(7), 0).tag);
    const s = makeStr("not-a-box");
    try std.testing.expectEqual(@as(u32, 0), tky_box_len(s));
    try std.testing.expectEqual(abi.TKY_TAG_UNIT, tky_box_get(s, 0).tag);
    try std.testing.expectEqual(@as(i64, 0), tky_ref_get(abi.tkyInt(7)));
    tky_ref_set(abi.tkyInt(7), 99);
    try std.testing.expectEqual(@as(i64, 0), tky_ref_inc(abi.tkyInt(7)));
    try std.testing.expectEqual(@as(i64, 0), tky_ref_get(s));
    try std.testing.expectEqual(@as(i64, 0), tky_ref_inc(s));
    release(s);

    const bogus_layer = tky_layer_merge(abi.tkyInt(1), abi.tkyInt(2));
    try std.testing.expectEqual(abi.TKY_TAG_OBJ, bogus_layer.tag);
    release(bogus_layer);

    // Ref wrapping at i64 max and no pointer-address leak in tky_val_hash_i64
    const r1 = tky_ref_new(std.math.maxInt(i64));
    const r2 = tky_ref_new(1);
    try std.testing.expectEqual(std.math.minInt(i64), tky_ref_inc(r1));
    try std.testing.expectEqual(std.math.minInt(i64), tky_ref_get(r1));
    try std.testing.expectEqual(tky_val_hash_i64(r1), tky_val_hash_i64(r2));
    release(r2);
    release(r1);

    // Deeply nested (5000+) boxes: iterative eq, hash, cmp, promote, drop without stack overflow
    const depth: usize = 5000;
    var a = abi.tkyInt(42);
    var b = abi.tkyInt(42);
    for (0..depth) |_| {
        const fa = [_]abi.TkyVal{a};
        const next_a = tky_box_new(abi.TKY_OBJ_RECORD, 1, 1, &fa);
        release(a);
        a = next_a;
        const fb = [_]abi.TkyVal{b};
        const next_b = tky_box_new(abi.TKY_OBJ_RECORD, 1, 1, &fb);
        release(b);
        b = next_b;
    }
    try std.testing.expect(tky_val_eq(a, b));
    try std.testing.expectEqual(tky_val_hash_i64(a), tky_val_hash_i64(b));
    try std.testing.expectEqual(valHashKeyedU32(a), valHashKeyedU32(b));
    try std.testing.expectEqual(@as(i64, 0), tky_val_cmp(a, b));
    tky_promote_shared_val(a);
    release(b);
    release(a);

    try std.testing.expectEqual(base, tky_live_allocations());
}

test "live allocations return to zero after test block" {
    try std.testing.expectEqual(@as(i64, 0), tky_live_allocations());
}

const rc_values = @import("rc_values.zig");
pub const makeStr = rc_values.makeStr;
pub const makeIoError = rc_values.makeIoError;
pub const fnv1a = rc_values.fnv1a;
pub const tky_box_drop = rc_values.tky_box_drop;
pub const tky_adt_unit_obj = rc_values.tky_adt_unit_obj;
pub const tky_option_none = rc_values.tky_option_none;
pub const tky_option_some = rc_values.tky_option_some;
pub const tky_box_new_obj = rc_values.tky_box_new_obj;
pub const tky_box_new_move_obj = rc_values.tky_box_new_move_obj;
pub const tky_box_new = rc_values.tky_box_new;
pub const tky_box_tag = rc_values.tky_box_tag;
pub const tky_box_len = rc_values.tky_box_len;
pub const tky_box_get = rc_values.tky_box_get;
pub const tky_val_eq = rc_values.tky_val_eq;
pub const valHashU32 = rc_values.valHashU32;
pub const valHashKeyedU32 = rc_values.valHashKeyedU32;
pub const tky_val_hash_i64 = rc_values.tky_val_hash_i64;
pub const registerMapHooks = rc_values.registerMapHooks;
pub const tky_val_cmp = rc_values.tky_val_cmp;
pub const valCmpImpl = rc_values.valCmpImpl;
comptime {
    _ = @import("rc_values.zig");
}
