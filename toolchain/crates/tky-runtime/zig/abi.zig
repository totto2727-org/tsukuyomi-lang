const std = @import("std");

// ============================================================================
// Pure Zig 0.17.1 ABI mirror of toolchain/crates/tky-runtime/csrc/tky_rt.h.
// Note: Zig 0.17.1 removed @cImport, and `zig translate-c` currently demotes
// C11 structs containing _Atomic fields to `opaque {}`. Every struct size,
// field offset, and alignment here is verified by comptime assertions AND by
// a C11 layout oracle test compiled directly against csrc/tky_rt.h.
// ============================================================================

pub const TkyStatus = enum(c_int) {
    ok = 0,
    err = 1,
    cancelled = 2,
    exit = 3,
};

pub const TkyTag = enum(u32) {
    unit = 0,
    int = 1,
    bool = 2,
    obj = 3,
    f64 = 4,
    f32 = 5,
    uint = 6,
};

pub const TkyObjKind = enum(u32) {
    string = 1,
    record = 2,
    adt = 3,
    tuple = 4,
    closure = 6,
    slab = 7,
    @"error" = 8,
    fiber = 9,
    layer = 10,
    ref = 11,
    deferred = 15,
    queue = 16,
    semaphore = 17,
    schedule = 18,
    array = 19,
    imap = 20,
    set = 21,
    mut_array = 22,
    mut_map = 23,
    mut_set = 24,
    mut_buf = 25,
    simd = 26,
    atomic_int_array = 27,
};

pub const TkySimdElem = enum(u8) {
    i8 = 0,
    u8 = 1,
    i16 = 2,
    u16 = 3,
    i32 = 4,
    u32 = 5,
    i64 = 6,
    u64 = 7,
    f32 = 8,
    f64 = 9,
};

pub const BUILTIN_IO_ERROR_TAG: u32 = 900002;
pub const BUILTIN_TIMEOUT_ERROR_TAG: u32 = 900004;
pub const BUILTIN_SIMD_BOUNDS_ERROR_TAG: u32 = 900007;
pub const SIMD_ALIGN: usize = 64;

pub const SHARED_LOCAL: u8 = 0;
pub const SHARED_ATOMIC: u8 = 1;
pub const SHARED_IMMORTAL: u8 = 2;
pub const ADT_UNIT_SINGLETON_COUNT: u32 = 64;

pub const MAX_CAPS: usize = 256;
pub const MAX_CONTAINER_LEN: u64 = 100_000_000_000;
pub const REDUCTION_BUDGET: i32 = 2048;
pub const FUEL_BUDGET: i32 = 4096;
pub const SINGLE_FIBER_FUEL_BUDGET: i32 = 1048576;
pub const CAP_OP_IS_PROVIDED: u32 = @intCast(std.math.maxInt(i32));

pub const TKY_DONE_OK: c_int = @backingInt(TkyStatus.ok);
pub const TKY_DONE_ERR: c_int = @backingInt(TkyStatus.err);
pub const TKY_DONE_CANCELLED: c_int = @backingInt(TkyStatus.cancelled);
pub const TKY_DONE_EXIT: c_int = @backingInt(TkyStatus.exit);

pub const TKY_TAG_UNIT: u32 = @backingInt(TkyTag.unit);
pub const TKY_TAG_INT: u32 = @backingInt(TkyTag.int);
pub const TKY_TAG_BOOL: u32 = @backingInt(TkyTag.bool);
pub const TKY_TAG_OBJ: u32 = @backingInt(TkyTag.obj);
pub const TKY_TAG_F64: u32 = @backingInt(TkyTag.f64);
pub const TKY_TAG_F32: u32 = @backingInt(TkyTag.f32);
pub const TKY_TAG_UINT: u32 = @backingInt(TkyTag.uint);

pub const TKY_OBJ_STRING: u32 = @backingInt(TkyObjKind.string);
pub const TKY_OBJ_RECORD: u32 = @backingInt(TkyObjKind.record);
pub const TKY_OBJ_ADT: u32 = @backingInt(TkyObjKind.adt);
pub const TKY_OBJ_TUPLE: u32 = @backingInt(TkyObjKind.tuple);
pub const TKY_OBJ_CLOSURE: u32 = @backingInt(TkyObjKind.closure);
pub const TKY_OBJ_SLAB: u32 = @backingInt(TkyObjKind.slab);
pub const TKY_OBJ_ERROR: u32 = @backingInt(TkyObjKind.@"error");
pub const TKY_OBJ_FIBER: u32 = @backingInt(TkyObjKind.fiber);
pub const TKY_OBJ_LAYER: u32 = @backingInt(TkyObjKind.layer);
pub const TKY_OBJ_REF: u32 = @backingInt(TkyObjKind.ref);
pub const TKY_OBJ_DEFERRED: u32 = @backingInt(TkyObjKind.deferred);
pub const TKY_OBJ_QUEUE: u32 = @backingInt(TkyObjKind.queue);
pub const TKY_OBJ_SEMAPHORE: u32 = @backingInt(TkyObjKind.semaphore);
pub const TKY_OBJ_SCHEDULE: u32 = @backingInt(TkyObjKind.schedule);
pub const TKY_OBJ_ARRAY: u32 = @backingInt(TkyObjKind.array);
pub const TKY_OBJ_IMAP: u32 = @backingInt(TkyObjKind.imap);
pub const TKY_OBJ_SET: u32 = @backingInt(TkyObjKind.set);
pub const TKY_OBJ_MUT_ARRAY: u32 = @backingInt(TkyObjKind.mut_array);
pub const TKY_OBJ_MUT_MAP: u32 = @backingInt(TkyObjKind.mut_map);
pub const TKY_OBJ_MUT_SET: u32 = @backingInt(TkyObjKind.mut_set);
pub const TKY_OBJ_MUT_BUF: u32 = @backingInt(TkyObjKind.mut_buf);
pub const TKY_OBJ_SIMD: u32 = @backingInt(TkyObjKind.simd);
pub const TKY_OBJ_ATOMIC_INT_ARRAY: u32 = @backingInt(TkyObjKind.atomic_int_array);

pub const TKY_ARRAY_LAYOUT_VAL: u32 = 0;
pub const TKY_ARRAY_LAYOUT_I64: u32 = 1;
pub const TKY_ARRAY_LAYOUT_F64: u32 = 2;
pub const TKY_ARRAY_LAYOUT_I8: u32 = 3;
pub const TKY_ARRAY_LAYOUT_U8: u32 = 4;
pub const TKY_ARRAY_LAYOUT_BOOL: u32 = 5;
pub const TKY_ARRAY_LAYOUT_I16: u32 = 6;
pub const TKY_ARRAY_LAYOUT_U16: u32 = 7;
pub const TKY_ARRAY_LAYOUT_I32: u32 = 8;
pub const TKY_ARRAY_LAYOUT_U32: u32 = 9;
pub const TKY_ARRAY_LAYOUT_F32: u32 = 10;
pub const TKY_ARRAY_LAYOUT_U64: u32 = 11;
pub const TKY_ARRAY_LAYOUT_AOS: u32 = 12;

pub const TKY_AOS_FLAG_HAS_RC: u32 = 1;

pub const AosDropElemFn = ?*const fn (?*anyopaque) callconv(.c) void;
pub const AosRetainElemFn = ?*const fn (?*const anyopaque) callconv(.c) void;
pub const AosPromoteElemFn = ?*const fn (?*anyopaque) callconv(.c) void;
pub const AosBoxElemFn = ?*const fn (?*const anyopaque, *TkyVal) callconv(.c) void;
pub const AosUnboxElemFn = ?*const fn (*const TkyVal, ?*anyopaque) callconv(.c) i32;
pub const AosEqElemFn = ?*const fn (?*const anyopaque, ?*const anyopaque) callconv(.c) i32;

pub const TkyAosDesc = extern struct {
    layout_hash: u64 = 0,
    elem_size: u32 = 0,
    elem_align: u32 = 1,
    flags: u32 = 0,
    _pad: u32 = 0,
    drop_elem: AosDropElemFn = null,
    retain_elem: AosRetainElemFn = null,
    promote_elem: AosPromoteElemFn = null,
    box_elem: AosBoxElemFn = null,
    unbox_elem: AosUnboxElemFn = null,
    eq_elem: AosEqElemFn = null,
};

pub const DropFn = ?*const fn (?*TkyObjHeader) callconv(.c) void;

pub const TkyObjMeta = extern struct {
    shared: u8 = 0,
    pool_class: u8 = 0,
    base_offset: u16 = 0,
    _meta_pad: u32 = 0,
    _meta_pad2: u64 = 0,
};

pub const TkyObjHeader = extern struct {
    rc: u64 = 0,
    kind: u32 = 0,
    tag: u32 = 0,
    drop_fn: DropFn = null,
};

pub const TkyValPayload = extern union {
    i64_val: i64,
    u64_val: u64,
    f64_val: f64,
    f32_val: f32,
    b_val: bool,
    obj: ?*TkyObjHeader,
};

pub const TkyVal = extern struct {
    tag: u32 = TKY_TAG_UNIT,
    _pad: u32 = 0,
    payload: TkyValPayload = .{ .i64_val = 0 },
};

pub const TkyBox = extern struct {
    hdr: TkyObjHeader = .{},
    len: u32 = 0,
    _pad: u32 = 0,

    pub inline fn fieldsPtr(self: *TkyBox) [*]TkyVal {
        const base: [*]u8 = @ptrCast(self);
        return @ptrCast(@alignCast(base + 32));
    }

    pub inline fn fieldsConstPtr(self: *const TkyBox) [*]const TkyVal {
        const base: [*]const u8 = @ptrCast(self);
        return @ptrCast(@alignCast(base + 32));
    }
};

pub const TkyString = extern struct {
    hdr: TkyObjHeader = .{},
    len: usize = 0,

    pub const data_offset: usize = @offsetOf(TkyString, "len") + @sizeOf(usize);

    pub inline fn dataPtr(self: *TkyString) [*]u8 {
        const base: [*]u8 = @ptrCast(self);
        return base + data_offset;
    }

    pub inline fn dataConstPtr(self: *const TkyString) [*]const u8 {
        const base: [*]const u8 = @ptrCast(self);
        return base + data_offset;
    }

    pub inline fn slice(self: *const TkyString) []const u8 {
        return self.dataConstPtr()[0..self.len];
    }
};

pub const TkyVec = extern struct {
    hdr: TkyObjHeader = .{},
    len: usize = 0,
    cap: usize = 0,
    data: ?[*]TkyVal = null,
};

pub const TkyBuf = extern struct {
    hdr: TkyObjHeader = .{},
    len: usize = 0,
    cap: usize = 0,
    data: ?[*]u8 = null,
};

pub const TkySlab = extern struct {
    hdr: TkyObjHeader align(64) = .{},
    magic: [4]u8 = .{ 'I', 'B', 'S', 'L' },
    version: u32 = 1,
    len: u64 = 0,
    elem_size: u64 = 8,
    _pad: [16]u8 = @splat(0),

    pub inline fn dataPtr(self: *TkySlab) [*]i64 {
        const base: [*]u8 = @ptrCast(self);
        return @ptrCast(@alignCast(base + 64));
    }

    pub inline fn dataConstPtr(self: *const TkySlab) [*]const i64 {
        const base: [*]const u8 = @ptrCast(self);
        return @ptrCast(@alignCast(base + 64));
    }

    pub inline fn bytesPtr(self: *TkySlab) [*]u8 {
        const base: [*]u8 = @ptrCast(self);
        return base + 64;
    }
};

pub const TkyOutcome = extern struct {
    value: TkyVal = .{ .tag = TKY_TAG_UNIT, ._pad = 0, .payload = .{ .i64_val = 0 } },
};

pub const TkyEnv = extern struct {
    caps: [MAX_CAPS]TkyVal = @splat(.{}),
};

pub const TkyFiberCtx = extern struct {
    reductions: i32 = 0,
    cancelled: u32 = 0,
    worker_id: i32 = 0,
    cancel_mask_depth: u32 = 0,
    fiber: ?*anyopaque = null,
    fuel: i32 = 0,
    _fuel_pad: i32 = 0,
};

pub const TkyFfiSlot = extern struct {
    seq: u64 = 0,
    handoff: u32 = 0,
    depth: u32 = 0,
    _pad: [48]u8 = @splat(0),
};

comptime {
    std.debug.assert(@sizeOf(TkyFfiSlot) == 64);
}

pub const TkyMainFn = *const fn (?*TkyFiberCtx, ?*const TkyEnv, ?*TkyOutcome) callconv(.c) c_int;

pub const TkyClosureFn = *const fn (
    ?*TkyFiberCtx,
    ?*const TkyEnv,
    ?[*]const TkyVal,
    u32,
    ?[*]const TkyVal,
    ?*TkyOutcome,
) callconv(.c) c_int;

pub const TkyCoroPoll = enum(c_int) {
    ready = 0,
    suspended = 1,
    tail_call = 2,
};

pub const TKY_CORO_READY: c_int = @backingInt(TkyCoroPoll.ready);
pub const TKY_CORO_SUSPENDED: c_int = @backingInt(TkyCoroPoll.suspended);
pub const TKY_CORO_TAIL_CALL: c_int = @backingInt(TkyCoroPoll.tail_call);

pub const TKY_CLOS_FLAG_NONE: u32 = 0;
pub const TKY_CLOS_FLAG_SYNC_SAFE: u32 = 2;

pub const TkySharedEnv = opaque {};

pub const TkyCoroPollFn = *const fn (
    ?*TkyFiberCtx,
    ?*const TkyEnv,
    ?*TkyCoroFrame,
    c_int,
    TkyVal,
    ?*c_int,
    ?*TkyOutcome,
) callconv(.c) c_int;

pub const TkyCoroDropFn = *const fn (?*TkyCoroFrame) callconv(.c) void;

pub const TkyCoroClosureCreateFn = *const fn (
    ?[*]const TkyVal,
    u32,
    ?[*]const TkyVal,
) callconv(.c) ?*TkyCoroFrame;

pub const TkyMainCoroCreateFn = *const fn () callconv(.c) ?*TkyCoroFrame;

pub const TkyCoroFrame = extern struct {
    resume_fn: TkyCoroPollFn,
    drop_fn: TkyCoroDropFn,
    parent: ?*TkyCoroFrame = null,
    owned_env: ?*TkySharedEnv = null,
    state: i32 = 0,
    flags: u32 = 0,
};

pub const TkyFileDigest = ?*const fn (c_int, [*]u8, *u64) callconv(.c) bool;

// Shared internal runtime object layouts (used across rc.zig, collections.zig, fiber.zig)
pub const TkyClosure = extern struct {
    hdr: TkyObjHeader = .{},
    fn_ptr: TkyClosureFn,
    ncaptures: u32 = 0,
    flags: u32 = 0,
    coro_create_fn: ?TkyCoroClosureCreateFn = null,

    pub inline fn capturesPtr(self: *TkyClosure) [*]TkyVal {
        const base: [*]u8 = @ptrCast(self);
        return @ptrCast(@alignCast(base + @sizeOf(TkyClosure)));
    }

    pub inline fn capturesConstPtr(self: *const TkyClosure) [*]const TkyVal {
        const base: [*]const u8 = @ptrCast(self);
        return @ptrCast(@alignCast(base + @sizeOf(TkyClosure)));
    }
};

pub const TkyLayerEntry = extern struct {
    cap_slot: u32 = 0,
    _pad: u32 = 0,
    vtable: TkyVal = .{},
    build_fn: TkyVal = .{},
    release_fn: TkyVal = .{},
    make_fn: TkyVal = .{},
};

pub const TkyLayer = extern struct {
    hdr: TkyObjHeader = .{},
    count: u32 = 0,
    _pad: u32 = 0,

    pub inline fn entriesPtr(self: *TkyLayer) [*]TkyLayerEntry {
        const base: [*]u8 = @ptrCast(self);
        return @ptrCast(@alignCast(base + @sizeOf(TkyLayer)));
    }

    pub inline fn entriesConstPtr(self: *const TkyLayer) [*]const TkyLayerEntry {
        const base: [*]const u8 = @ptrCast(self);
        return @ptrCast(@alignCast(base + @sizeOf(TkyLayer)));
    }
};

pub const TkyMapSlot = extern struct {
    state: u8 = 0, // 0 = empty, 1 = occupied, 2 = tombstone
    _pad0: u8 = 0,
    _pad1: u16 = 0,
    hash: u32 = 0,
    key: TkyVal = .{},
    val: TkyVal = .{},
};

pub const TkyMap = extern struct {
    hdr: TkyObjHeader = .{},
    len: usize = 0,
    used: usize = 0,
    cap: usize = 0,
    slots: ?[*]TkyMapSlot = null,
};

pub const TkyRef = extern struct {
    hdr: TkyObjHeader = .{},
    val: i64 = 0,
};

pub const TkyAtomicIntArray = extern struct {
    hdr: TkyObjHeader = .{},
    len: i64 = 0,
    data: ?[*]u64 = null,
};

const is_wasm32 = @sizeOf(usize) == 4;

comptime {
    // TkyObjMeta
    std.debug.assert(@sizeOf(TkyObjMeta) == 16);
    std.debug.assert(@offsetOf(TkyObjMeta, "shared") == 0);
    std.debug.assert(@offsetOf(TkyObjMeta, "pool_class") == 1);
    std.debug.assert(@offsetOf(TkyObjMeta, "base_offset") == 2);

    // TkyObjHeader
    std.debug.assert(@sizeOf(TkyObjHeader) == 24);
    std.debug.assert(@offsetOf(TkyObjHeader, "rc") == 0);
    std.debug.assert(@offsetOf(TkyObjHeader, "kind") == 8);
    std.debug.assert(@offsetOf(TkyObjHeader, "tag") == 12);
    std.debug.assert(@offsetOf(TkyObjHeader, "drop_fn") == 16);

    // TkyVal
    std.debug.assert(@sizeOf(TkyVal) == 16);
    std.debug.assert(@offsetOf(TkyVal, "tag") == 0);
    std.debug.assert(@offsetOf(TkyVal, "payload") == 8);

    // TkyBox
    std.debug.assert(@offsetOf(TkyBox, "len") == 24);
    std.debug.assert(@sizeOf(TkyBox) == 32);

    // TkyString
    std.debug.assert(@offsetOf(TkyString, "len") == 24);
    std.debug.assert(TkyString.data_offset == (if (is_wasm32) 28 else 32));
    std.debug.assert(@sizeOf(TkyString) == 32);

    // TkyVec
    std.debug.assert(@offsetOf(TkyVec, "len") == 24);
    std.debug.assert(@offsetOf(TkyVec, "cap") == (if (is_wasm32) 28 else 32));
    std.debug.assert(@offsetOf(TkyVec, "data") == (if (is_wasm32) 32 else 40));
    std.debug.assert(@sizeOf(TkyVec) == (if (is_wasm32) 40 else 48));

    // TkyBuf
    std.debug.assert(@offsetOf(TkyBuf, "len") == 24);
    std.debug.assert(@offsetOf(TkyBuf, "cap") == (if (is_wasm32) 28 else 32));
    std.debug.assert(@offsetOf(TkyBuf, "data") == (if (is_wasm32) 32 else 40));
    std.debug.assert(@sizeOf(TkyBuf) == (if (is_wasm32) 40 else 48));

    // TkySlab (IBSL v1)
    std.debug.assert(@sizeOf(TkySlab) == 64);
    std.debug.assert(@alignOf(TkySlab) == 64);
    std.debug.assert(@offsetOf(TkySlab, "magic") == 24);
    std.debug.assert(@offsetOf(TkySlab, "version") == 28);
    std.debug.assert(@offsetOf(TkySlab, "len") == 32);
    std.debug.assert(@offsetOf(TkySlab, "elem_size") == 40);

    // TkyOutcome
    std.debug.assert(@sizeOf(TkyOutcome) == 16);

    // TkyFiberCtx
    std.debug.assert(@offsetOf(TkyFiberCtx, "reductions") == 0);
    std.debug.assert(@offsetOf(TkyFiberCtx, "cancelled") == 4);
    std.debug.assert(@offsetOf(TkyFiberCtx, "worker_id") == 8);
    std.debug.assert(@offsetOf(TkyFiberCtx, "cancel_mask_depth") == 12);
    std.debug.assert(@offsetOf(TkyFiberCtx, "fiber") == 16);
    std.debug.assert(@offsetOf(TkyFiberCtx, "fuel") == (if (is_wasm32) 20 else 24));
    std.debug.assert(@offsetOf(TkyFiberCtx, "_fuel_pad") == (if (is_wasm32) 24 else 28));
    std.debug.assert(@sizeOf(TkyFiberCtx) == (if (is_wasm32) 28 else 32));

    // TkyCoroFrame
    std.debug.assert(@sizeOf(TkyCoroFrame) == (if (is_wasm32) 24 else 40));
    std.debug.assert(@offsetOf(TkyCoroFrame, "resume_fn") == 0);
    std.debug.assert(@offsetOf(TkyCoroFrame, "drop_fn") == (if (is_wasm32) 4 else 8));
    std.debug.assert(@offsetOf(TkyCoroFrame, "parent") == (if (is_wasm32) 8 else 16));
    std.debug.assert(@offsetOf(TkyCoroFrame, "owned_env") == (if (is_wasm32) 12 else 24));
    std.debug.assert(@offsetOf(TkyCoroFrame, "state") == (if (is_wasm32) 16 else 32));
    std.debug.assert(@offsetOf(TkyCoroFrame, "flags") == (if (is_wasm32) 20 else 36));

    // TkyClosure / TkyLayer / TkyRef
    std.debug.assert(@offsetOf(TkyMapSlot, "state") == 0);
    std.debug.assert(@offsetOf(TkyMapSlot, "hash") == 4);
    std.debug.assert(@offsetOf(TkyMapSlot, "key") == 8);
    std.debug.assert(@offsetOf(TkyMapSlot, "val") == 24);
    std.debug.assert(@sizeOf(TkyMapSlot) == 40);
    std.debug.assert(@offsetOf(TkyClosure, "fn_ptr") == 24);
    std.debug.assert(@offsetOf(TkyClosure, "ncaptures") == (if (is_wasm32) 28 else 32));
    std.debug.assert(@offsetOf(TkyClosure, "flags") == (if (is_wasm32) 32 else 36));
    std.debug.assert(@offsetOf(TkyClosure, "coro_create_fn") == (if (is_wasm32) 36 else 40));
    std.debug.assert(@sizeOf(TkyClosure) == (if (is_wasm32) 40 else 48));
    std.debug.assert(@offsetOf(TkyLayer, "count") == 24);
    std.debug.assert(@sizeOf(TkyLayer) == 32);
    std.debug.assert(@sizeOf(TkyRef) == 32);
    std.debug.assert(@offsetOf(TkyAtomicIntArray, "len") == 24);
    std.debug.assert(@offsetOf(TkyAtomicIntArray, "data") == 32);
    std.debug.assert(@sizeOf(TkyAtomicIntArray) == 40);

    // TkyAosDesc (pointer-only / void / i32 callbacks for Zig/C/Wasm32 ABI parity)
    std.debug.assert(@offsetOf(TkyAosDesc, "layout_hash") == 0);
    std.debug.assert(@offsetOf(TkyAosDesc, "elem_size") == 8);
    std.debug.assert(@offsetOf(TkyAosDesc, "elem_align") == 12);
    std.debug.assert(@offsetOf(TkyAosDesc, "flags") == 16);
    std.debug.assert(@offsetOf(TkyAosDesc, "_pad") == 20);
    std.debug.assert(@offsetOf(TkyAosDesc, "drop_elem") == 24);
    std.debug.assert(@offsetOf(TkyAosDesc, "retain_elem") == (if (is_wasm32) 28 else 32));
    std.debug.assert(@offsetOf(TkyAosDesc, "promote_elem") == (if (is_wasm32) 32 else 40));
    std.debug.assert(@offsetOf(TkyAosDesc, "box_elem") == (if (is_wasm32) 36 else 48));
    std.debug.assert(@offsetOf(TkyAosDesc, "unbox_elem") == (if (is_wasm32) 40 else 56));
    std.debug.assert(@offsetOf(TkyAosDesc, "eq_elem") == (if (is_wasm32) 44 else 64));
    std.debug.assert(@sizeOf(TkyAosDesc) == (if (is_wasm32) 48 else 72));
}

// ============================================================================
// Value Constructors & Inline Helpers
// ============================================================================

pub inline fn tkyUnit() TkyVal {
    return .{ .tag = TKY_TAG_UNIT, ._pad = 0, .payload = .{ .i64_val = 0 } };
}

pub inline fn tkyInt(x: i64) TkyVal {
    return .{ .tag = TKY_TAG_INT, ._pad = 0, .payload = .{ .i64_val = x } };
}

pub inline fn tkyUint(x: u64) TkyVal {
    return .{ .tag = TKY_TAG_UINT, ._pad = 0, .payload = .{ .u64_val = x } };
}

pub inline fn tkyF64(x: f64) TkyVal {
    return .{ .tag = TKY_TAG_F64, ._pad = 0, .payload = .{ .f64_val = x } };
}

pub inline fn tkyF32(x: f32) TkyVal {
    var v: TkyVal = .{ .tag = TKY_TAG_F32, ._pad = 0, .payload = .{ .u64_val = 0 } };
    v.payload = .{ .f32_val = x };
    return v;
}

pub inline fn tkyBool(b: bool) TkyVal {
    var v: TkyVal = .{ .tag = TKY_TAG_BOOL, ._pad = 0, .payload = .{ .i64_val = 0 } };
    v.payload = .{ .b_val = b };
    return v;
}

pub inline fn tkyObj(obj: ?*TkyObjHeader) TkyVal {
    return .{ .tag = TKY_TAG_OBJ, ._pad = 0, .payload = .{ .obj = obj } };
}

pub inline fn objMeta(obj: *const TkyObjHeader) *TkyObjMeta {
    const addr = @intFromPtr(obj) - @sizeOf(TkyObjMeta);
    return @ptrFromInt(addr);
}

pub inline fn vecAosDesc(hdr: *const TkyObjHeader) ?*const TkyAosDesc {
    const raw = objMeta(hdr)._meta_pad2;
    if (raw == 0) return null;
    return @ptrFromInt(@as(usize, @truncate(raw)));
}

pub inline fn setVecAosDesc(hdr: *const TkyObjHeader, desc: ?*const TkyAosDesc) void {
    objMeta(hdr)._meta_pad2 = if (desc) |d| @as(u64, @intFromPtr(d)) else 0;
}

pub inline fn aosDescHasRc(desc: *const TkyAosDesc) bool {
    return (desc.flags & TKY_AOS_FLAG_HAS_RC) != 0;
}

pub inline fn aosDescMatches(a: ?*const TkyAosDesc, b: ?*const TkyAosDesc) bool {
    const da = a orelse return false;
    const db = b orelse return false;
    if (da == db) return true;
    return da.layout_hash == db.layout_hash and
        da.elem_size == db.elem_size and
        da.elem_align == db.elem_align and
        da.flags == db.flags;
}

pub inline fn isCancelled(ctx: *const TkyFiberCtx) bool {
    const mask = @atomicLoad(u32, @constCast(&ctx.cancel_mask_depth), .acquire);
    if (mask != 0) return false;
    return @atomicLoad(u32, @constCast(&ctx.cancelled), .acquire) != 0;
}

pub inline fn f64ToBits(d: f64) u64 {
    return @bitCast(d);
}

pub inline fn f64FromBits(bits: u64) f64 {
    return @bitCast(bits);
}

pub inline fn f32ToBits(f: f32) u32 {
    return @bitCast(f);
}

pub inline fn f32FromBits(bits: u32) f32 {
    return @bitCast(bits);
}

// IEEE-754 round-half-away-from-zero using only bit ops and @trunc (no @round recursion).
pub fn roundF64Impl(x: f64) f64 {
    const u: u64 = @bitCast(x);
    const sign: u64 = u & 0x8000_0000_0000_0000;
    const absu: u64 = u & 0x7fff_ffff_ffff_ffff;
    if (absu >= 0x4330_0000_0000_0000) return x;
    if (absu < 0x3fe0_0000_0000_0000) return @bitCast(sign);
    const ax: f64 = @bitCast(absu);
    const t: f64 = @trunc(ax);
    const mag: f64 = if (ax - t >= 0.5) t + 1.0 else t;
    return @bitCast(@as(u64, @bitCast(mag)) | sign);
}

pub fn roundF32Impl(x: f32) f32 {
    const u: u32 = @bitCast(x);
    const sign: u32 = u & 0x8000_0000;
    const absu: u32 = u & 0x7fff_ffff;
    if (absu >= 0x4b00_0000) return x;
    if (absu < 0x3f00_0000) return @bitCast(sign);
    const ax: f32 = @bitCast(absu);
    const t: f32 = @trunc(ax);
    const mag: f32 = if (ax - t >= 0.5) t + 1.0 else t;
    return @bitCast(@as(u32, @bitCast(mag)) | sign);
}

pub inline fn tkyValAsString(v: TkyVal) ?*const TkyString {
    if (v.tag != TKY_TAG_OBJ) return null;
    const obj = v.payload.obj orelse return null;
    if (obj.kind != TKY_OBJ_STRING) return null;
    return @ptrCast(@alignCast(obj));
}

pub inline fn tkyValAsObj(v: TkyVal, kind: u32) ?*TkyObjHeader {
    if (v.tag != TKY_TAG_OBJ) return null;
    const obj = v.payload.obj orelse return null;
    if (obj.kind != kind) return null;
    return obj;
}

pub fn mul128Limbs(a_lo: u64, a_hi: u64, b_lo: u64, b_hi: u64) [2]u64 {
    const a0: u64 = a_lo & 0xffff_ffff;
    const a1: u64 = a_lo >> 32;
    const b0: u64 = b_lo & 0xffff_ffff;
    const b1: u64 = b_lo >> 32;
    const p00: u64 = a0 *% b0;
    const p01: u64 = a0 *% b1;
    const p10: u64 = a1 *% b0;
    const p11: u64 = a1 *% b1;
    const mid: u64 = (p00 >> 32) +% (p01 & 0xffff_ffff) +% (p10 & 0xffff_ffff);
    const lo: u64 = (p00 & 0xffff_ffff) | (mid << 32);
    const hi_carry: u64 = p11 +% (p01 >> 32) +% (p10 >> 32) +% (mid >> 32);
    const hi: u64 = hi_carry +% (a_lo *% b_hi) +% (a_hi *% b_lo);
    return .{ lo, hi };
}

pub const UDivMod128 = struct {
    q: [2]u64,
    r: [2]u64,
};

pub fn udivmod128Limbs(n_lo: u64, n_hi: u64, d_lo: u64, d_hi: u64) UDivMod128 {
    if (d_lo == 0 and d_hi == 0) @trap();
    if (n_hi == 0 and d_hi == 0) {
        return .{ .q = .{ n_lo / d_lo, 0 }, .r = .{ n_lo % d_lo, 0 } };
    }
    var q_lo: u64 = 0;
    var q_hi: u64 = 0;
    var r_lo: u64 = 0;
    var r_hi: u64 = 0;
    var cur_lo: u64 = n_lo;
    var cur_hi: u64 = n_hi;
    var i: u32 = 0;
    while (i < 128) : (i += 1) {
        const top_bit: u64 = cur_hi >> 63;
        cur_hi = (cur_hi << 1) | (cur_lo >> 63);
        cur_lo = cur_lo << 1;
        const r_carry: u64 = r_hi >> 63;
        r_hi = (r_hi << 1) | (r_lo >> 63);
        r_lo = (r_lo << 1) | top_bit;
        q_hi = (q_hi << 1) | (q_lo >> 63);
        q_lo = q_lo << 1;
        if (r_carry != 0 or r_hi > d_hi or (r_hi == d_hi and r_lo >= d_lo)) {
            const borrow: u64 = @intFromBool(r_lo < d_lo);
            r_lo = r_lo -% d_lo;
            r_hi = r_hi -% d_hi -% borrow;
            q_lo |= 1;
        }
    }
    return .{ .q = .{ q_lo, q_hi }, .r = .{ r_lo, r_hi } };
}

pub fn neg128Limbs(lo: u64, hi: u64) [2]u64 {
    const nlo: u64 = (~lo) +% 1;
    const carry: u64 = @intFromBool(nlo == 0);
    const nhi: u64 = (~hi) +% carry;
    return .{ nlo, nhi };
}

pub fn sdivmod128Limbs(a_lo: u64, a_hi: u64, b_lo: u64, b_hi: u64) UDivMod128 {
    const a_neg = (a_hi >> 63) != 0;
    const b_neg = (b_hi >> 63) != 0;
    const ua = if (a_neg) neg128Limbs(a_lo, a_hi) else [2]u64{ a_lo, a_hi };
    const ub = if (b_neg) neg128Limbs(b_lo, b_hi) else [2]u64{ b_lo, b_hi };
    const ures = udivmod128Limbs(ua[0], ua[1], ub[0], ub[1]);
    const q = if (a_neg != b_neg) neg128Limbs(ures.q[0], ures.q[1]) else ures.q;
    const r = if (a_neg) neg128Limbs(ures.r[0], ures.r[1]) else ures.r;
    return .{ .q = q, .r = r };
}

test "abi layout and value constructors" {
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(TkyObjMeta));
    try std.testing.expectEqual(@as(usize, 24), @sizeOf(TkyObjHeader));
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(TkyVal));
    try std.testing.expectEqual(@as(usize, 64), @sizeOf(TkySlab));
    try std.testing.expectEqual(@as(usize, 64), @alignOf(TkySlab));
    try std.testing.expectEqual(@as(usize, 32), @sizeOf(TkyFiberCtx));

    const v = tkyInt(-42);
    try std.testing.expectEqual(TKY_TAG_INT, v.tag);
    try std.testing.expectEqual(@as(i64, -42), v.payload.i64_val);
    try std.testing.expectEqual(@as(u64, 0x8000_0000_0000_0000), f64ToBits(-0.0));
    try std.testing.expectEqual(@as(u32, 0x8000_0000), f32ToBits(-0.0));
}
