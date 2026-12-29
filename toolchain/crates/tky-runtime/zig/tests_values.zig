const strEqBytes = shared_state.strEqBytes;
const shared_state = @import("tests_runtime.zig");
const c = shared_state.c;
const string = @import("string.zig");
const collections = @import("collections.zig");
const buffer = @import("buffer.zig");
const rc = @import("rc.zig");
const abi = @import("abi.zig");
const std = @import("std");

test "byte slab rejects elem_size == 1 indexed reads" {
    _ = c.pthread_mutex_lock(&shared_state.g_rt_test_mu);
    defer _ = c.pthread_mutex_unlock(&shared_state.g_rt_test_mu);

    const base = rc.tky_live_allocations();

    const sb = buffer.tky_slab_alloc_bytes(16);
    const opt = buffer.tky_slab_get_opt(sb, 0);
    try std.testing.expectEqual(@as(u32, 0), rc.tky_box_tag(opt));

    rc.release(opt);
    rc.release(sb);
    try std.testing.expectEqual(base, rc.tky_live_allocations());
}

test "buffer slice and search safely handle oversized i64 bounds" {
    _ = c.pthread_mutex_lock(&shared_state.g_rt_test_mu);
    defer _ = c.pthread_mutex_unlock(&shared_state.g_rt_test_mu);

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

test "AoS arrays (POD and low-RC): push, get, set, self-overwrite, COW, slice, concat, pop, clear, eq/hash/cmp, ensure_layout, demotion" {
    _ = c.pthread_mutex_lock(&shared_state.g_rt_test_mu);
    defer _ = c.pthread_mutex_unlock(&shared_state.g_rt_test_mu);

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

test "tky_box_new_move_obj transfers ownership with leak-0 drop and sizeToBucket formula matches power-of-two buckets" {
    _ = c.pthread_mutex_lock(&shared_state.g_rt_test_mu);
    defer _ = c.pthread_mutex_unlock(&shared_state.g_rt_test_mu);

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

test "fast-path eq/cmp/hash match compound worklist paths and map/set hooks" {
    _ = c.pthread_mutex_lock(&shared_state.g_rt_test_mu);
    defer _ = c.pthread_mutex_unlock(&shared_state.g_rt_test_mu);

    const base = rc.tky_live_allocations();
    {
        // Verify SipHash-1-3 fast paths on scalars and strings are deterministic and match compound keys.
        const k_str = string.tky_str_from_cstr("alpha-key");
        const k_str2 = string.tky_str_from_cstr("alpha-key");
        const k_diff = string.tky_str_from_cstr("beta-key");
        defer {
            rc.release(k_str);
            rc.release(k_str2);
            rc.release(k_diff);
        }
        try std.testing.expectEqual(rc.valHashKeyedU32(k_str), rc.valHashKeyedU32(k_str2));
        try std.testing.expectEqual(rc.valHashU32(k_str), rc.valHashU32(k_str2));
        try std.testing.expectEqual(rc.valHashKeyedU32(abi.tkyF64(0.0)), rc.valHashKeyedU32(abi.tkyF64(-0.0)));
        try std.testing.expectEqual(rc.valHashKeyedU32(abi.tkyF32(0.0)), rc.valHashKeyedU32(abi.tkyF32(-0.0)));
        try std.testing.expect(rc.tky_val_eq(k_str, k_str2));
        try std.testing.expect(!rc.tky_val_eq(k_str, k_diff));
        try std.testing.expectEqual(@as(c_int, 0), rc.valCmpImpl(k_str, k_str2));
        try std.testing.expectEqual(@as(c_int, -1), rc.valCmpImpl(k_str, k_diff));

        // Verify Map/Set equality through registered hooks (empty, equal, unequal val, unequal key, nested).
        var m1 = collections.tky_imap_empty();
        var m2 = collections.tky_imap_empty();
        try std.testing.expect(rc.tky_val_eq(m1, m2));
        const m1a = collections.tky_imap_set(m1, k_str, abi.tkyInt(1));
        rc.release(m1);
        m1 = m1a;
        const m2a = collections.tky_imap_set(m2, k_str2, abi.tkyInt(1));
        rc.release(m2);
        m2 = m2a;
        try std.testing.expect(rc.tky_val_eq(m1, m2));
        try std.testing.expectEqual(rc.valHashKeyedU32(m1), rc.valHashKeyedU32(m2));
        const box1_fs = [_]abi.TkyVal{m1};
        const box2_fs = [_]abi.TkyVal{m2};
        const box1 = rc.tky_box_new(abi.TKY_OBJ_RECORD, 0, 1, &box1_fs);
        const box2 = rc.tky_box_new(abi.TKY_OBJ_RECORD, 0, 1, &box2_fs);
        try std.testing.expect(rc.tky_val_eq(box1, box2));
        const m2b = collections.tky_imap_set(m2, k_str2, abi.tkyInt(2));
        try std.testing.expect(!rc.tky_val_eq(m1, m2b));
        const m2c = collections.tky_imap_set(m2, k_diff, abi.tkyInt(1));
        try std.testing.expect(!rc.tky_val_eq(m1, m2c));
        rc.release(box2);
        rc.release(box1);
        rc.release(m2c);
        rc.release(m2b);
        rc.release(m2);
        rc.release(m1);

        var s1 = collections.tky_set_empty();
        var s2 = collections.tky_set_empty();
        try std.testing.expect(rc.tky_val_eq(s1, s2));
        const s1a = collections.tky_set_add(s1, k_str);
        rc.release(s1);
        s1 = s1a;
        const s2a = collections.tky_set_add(s2, k_str2);
        rc.release(s2);
        s2 = s2a;
        try std.testing.expect(rc.tky_val_eq(s1, s2));
        const s2_keep = rc.retain(s2);
        const s2b = collections.tky_set_add(s2, k_diff);
        rc.release(s2_keep);
        try std.testing.expect(!rc.tky_val_eq(s1, s2b));
        rc.release(s2b);
        rc.release(s2);
        rc.release(s1);

        // Promote leaf string directly (drop_fn == null fast path) and drop cleanly.
        const leaf = string.tky_str_from_cstr("promote-leaf");
        rc.tky_promote_shared_val(leaf);
        try std.testing.expectEqual(abi.SHARED_ATOMIC, abi.objMeta(leaf.payload.obj.?).shared);
        rc.tky_rt_release_obj_shared(leaf.payload.obj);
    }
    try std.testing.expectEqual(base, rc.tky_live_allocations());
}

test "direct SipHash-1-3 parity, shallow/deep drop & promote, and cached map slot hash + clear reuse" {
    _ = c.pthread_mutex_lock(&shared_state.g_rt_test_mu);
    defer _ = c.pthread_mutex_unlock(&shared_state.g_rt_test_mu);

    // 1. Direct SipHash-1-3 parity with std.crypto.auth.siphash.SipHash64(1, 3)
    const SipRef = std.crypto.auth.siphash.SipHash64(1, 3);
    const key = [16]u8{ 0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0a, 0x0b, 0x0c, 0x0d, 0x0e, 0x0f };
    const k0 = std.mem.readInt(u64, key[0..8], .little);
    const k1 = std.mem.readInt(u64, key[8..16], .little);
    const domain: u64 = 0x0000_0001_0000_0000;
    const rc_values = @import("rc_values.zig");

    var dom_bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &dom_bytes, domain, .little);
    var val_bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &val_bytes, 0xdead_beef_cafe_babe, .little);
    var ref_u64 = SipRef.init(&key);
    ref_u64.update(&dom_bytes);
    ref_u64.update(&val_bytes);
    const exp_u64_full = ref_u64.finalInt();
    const exp_u64: u32 = @truncate(exp_u64_full ^ (exp_u64_full >> 32));
    try std.testing.expectEqual(exp_u64, rc_values.sipHash13U64(k0, k1, domain, 0xdead_beef_cafe_babe));

    const sample = "0123456789abcdefXYZ!";
    for (0..sample.len + 1) |len| {
        var ref_b = SipRef.init(&key);
        ref_b.update(&dom_bytes);
        ref_b.update(sample[0..len]);
        const full = ref_b.finalInt();
        const exp: u32 = @truncate(full ^ (full >> 32));
        try std.testing.expectEqual(exp, rc_values.sipHash13Bytes(k0, k1, domain, sample[0..len]));
    }

    const base = rc.tky_live_allocations();

    // 2. Shallow (multi-leaf + 1 deep child) and deep binary-tree drop & promote, plus val-arrays len <= 8 and > 8
    const s1 = string.tky_str_from_cstr("leaf-a");
    const s2 = string.tky_str_from_cstr("leaf-b");
    const arr_small_elems = [_]abi.TkyVal{ s1, s2, abi.tkyInt(1), abi.tkyInt(2) };
    const arr_small = collections.tky_array_new(4, &arr_small_elems);
    const arr_large_elems = [_]abi.TkyVal{ s1, s2, s1, s2, s1, s2, s1, s2, s1, s2 };
    const arr_large = collections.tky_array_new(10, &arr_large_elems);
    rc.release(s1);
    rc.release(s2);
    rc.tky_promote_shared_val(arr_small);
    rc.tky_promote_shared_val(arr_large);
    try std.testing.expectEqual(abi.SHARED_ATOMIC, abi.objMeta(arr_small.payload.obj.?).shared);
    try std.testing.expectEqual(abi.SHARED_ATOMIC, abi.objMeta(arr_large.payload.obj.?).shared);
    rc.release(arr_small);
    rc.release(arr_large);

    // Binary tree of depth 7 (127 boxes, every internal node has 2 non-leaf children -> hits remainder slow paths)
    const TreeBuilder = struct {
        fn build(depth: usize) abi.TkyVal {
            if (depth == 0) {
                const lf = string.tky_str_from_cstr("tree-leaf");
                const fs = [_]abi.TkyVal{ lf, abi.tkyInt(1) };
                const node = rc.tky_box_new(abi.TKY_OBJ_TUPLE, 0, 2, &fs);
                rc.release(lf);
                return node;
            }
            const left = build(depth - 1);
            const right = build(depth - 1);
            const fs = [_]abi.TkyVal{ left, right };
            const node = rc.tky_box_new(abi.TKY_OBJ_TUPLE, 0, 2, &fs);
            rc.release(left);
            rc.release(right);
            return node;
        }
    };
    const tree = TreeBuilder.build(7);
    rc.tky_promote_shared_val(tree);
    rc.release(tree);

    // 3. Cached TkyMapSlot hash across rehash, clone, remove, and clear-reuse (cap <= 256 keeps buffer)
    const mm = collections.tky_mut_map_new();
    const mm_obj: *abi.TkyMap = @ptrCast(@alignCast(mm.payload.obj.?));
    var key_buf: [16]u8 = undefined;
    for (0..40) |i| {
        const ks = std.fmt.bufPrint(&key_buf, "k-{d}", .{i}) catch unreachable;
        const kv = string.tky_str_new(ks.ptr, ks.len);
        collections.tky_mut_map_set(mm, kv, abi.tkyInt(@intCast(i * 3)));
        rc.release(kv);
    }
    try std.testing.expectEqual(@as(i64, 40), collections.tky_mut_map_len(mm));
    const slots_before_clear = mm_obj.slots;
    const cap_before_clear = mm_obj.cap;
    try std.testing.expect(cap_before_clear > 0 and cap_before_clear <= 256);

    // Clone (via immutable conversion on shared ref) and verify every entry's cached hash works
    const keep_mm = rc.retain(mm);
    const imm = collections.tky_mut_map_to_map(mm);
    rc.release(keep_mm);
    for (0..40) |i| {
        const ks = std.fmt.bufPrint(&key_buf, "k-{d}", .{i}) catch unreachable;
        const kv = string.tky_str_new(ks.ptr, ks.len);
        const got = collections.tky_imap_get_or(imm, kv, abi.tkyInt(-1));
        rc.release(kv);
        try std.testing.expectEqual(@as(i64, @intCast(i * 3)), got.payload.i64_val);
    }
    rc.release(imm);

    collections.tky_mut_map_clear(mm);
    try std.testing.expectEqual(@as(i64, 0), collections.tky_mut_map_len(mm));
    try std.testing.expectEqual(slots_before_clear, mm_obj.slots);
    try std.testing.expectEqual(cap_before_clear, mm_obj.cap);

    // Re-insert and remove after clear reuse
    const k0_str = string.tky_str_from_cstr("k-0");
    collections.tky_mut_map_set(mm, k0_str, abi.tkyInt(999));
    try std.testing.expectEqual(@as(i64, 999), collections.tky_mut_map_get_or(mm, k0_str, abi.tkyInt(-1)).payload.i64_val);
    collections.tky_mut_map_remove(mm, k0_str);
    try std.testing.expect(!collections.tky_mut_map_has(mm, k0_str));
    rc.release(k0_str);
    rc.release(mm);

    // MutableSet clear-reuse
    const ms = collections.tky_mut_set_new();
    const s_el = string.tky_str_from_cstr("elem-1");
    collections.tky_mut_set_add(ms, s_el);
    try std.testing.expect(collections.tky_mut_set_has(ms, s_el));
    collections.tky_mut_set_clear(ms);
    try std.testing.expect(!collections.tky_mut_set_has(ms, s_el));
    collections.tky_mut_set_add(ms, s_el);
    try std.testing.expect(collections.tky_mut_set_has(ms, s_el));
    rc.release(s_el);
    rc.release(ms);

    try std.testing.expectEqual(base, rc.tky_live_allocations());
}

test "unified RC drop/promote handles deep chains, wide WorkStack spill, small vec remainder, empty cap, and diamond promote" {
    _ = c.pthread_mutex_lock(&shared_state.g_rt_test_mu);
    defer _ = c.pthread_mutex_unlock(&shared_state.g_rt_test_mu);

    const base = rc.tky_live_allocations();

    // 1. Deep linked list (5,000 nested boxes) — O(1) stack iterative drop & promote
    var chain = string.tky_str_from_cstr("tail-leaf");
    for (0..5000) |i| {
        const fs = [_]abi.TkyVal{ abi.tkyInt(@intCast(i)), chain };
        const node = rc.tky_box_new(abi.TKY_OBJ_ADT, 1, 2, &fs);
        rc.release(chain);
        chain = node;
    }
    rc.tky_promote_shared_val(chain);
    try std.testing.expectEqual(abi.SHARED_ATOMIC, abi.objMeta(chain.payload.obj.?).shared);
    rc.release(chain);

    // 2. Wide branching array (> 64 non-leaf children) — exercises WorkStack.growSlow heap spill & deinit
    var wide_elems: [80]abi.TkyVal = undefined;
    for (0..wide_elems.len) |i| {
        const lf = string.tky_str_from_cstr("w-leaf");
        const fs = [_]abi.TkyVal{ lf, abi.tkyInt(@intCast(i)) };
        wide_elems[i] = rc.tky_box_new(abi.TKY_OBJ_TUPLE, 0, 2, &fs);
        rc.release(lf);
    }
    const wide_arr = collections.tky_array_new(wide_elems.len, &wide_elems);
    for (wide_elems) |el| rc.release(el);
    rc.tky_promote_shared_val(wide_arr);
    try std.testing.expectEqual(abi.SHARED_ATOMIC, abi.objMeta(wide_arr.payload.obj.?).shared);
    rc.release(wide_arr);

    // Also test non-promoted wide drop directly from dropObjWorklistSlow
    var wide_local: [80]abi.TkyVal = undefined;
    for (0..wide_local.len) |i| {
        const lf = string.tky_str_from_cstr("wl-leaf");
        const fs = [_]abi.TkyVal{ lf, abi.tkyInt(@intCast(i)) };
        wide_local[i] = rc.tky_box_new(abi.TKY_OBJ_TUPLE, 0, 2, &fs);
        rc.release(lf);
    }
    const wide_local_arr = collections.tky_array_new(wide_local.len, &wide_local);
    for (wide_local) |el| rc.release(el);
    rc.release(wide_local_arr);

    // 3. Small val-array (len <= 8) with >= 2 non-leaf children + trailing leaf children
    const lf_a = string.tky_str_from_cstr("rem-leaf-a");
    const lf_b = string.tky_str_from_cstr("rem-leaf-b");
    const b1_fs = [_]abi.TkyVal{ lf_a, abi.tkyInt(1) };
    const b2_fs = [_]abi.TkyVal{ lf_b, abi.tkyInt(2) };
    const b1 = rc.tky_box_new(abi.TKY_OBJ_TUPLE, 0, 2, &b1_fs);
    const b2 = rc.tky_box_new(abi.TKY_OBJ_TUPLE, 0, 2, &b2_fs);
    const lf_tail1 = string.tky_str_from_cstr("rem-tail-1");
    const lf_tail2 = string.tky_str_from_cstr("rem-tail-2");
    const small_elems = [_]abi.TkyVal{ b1, b2, lf_tail1, lf_tail2, abi.tkyInt(9) };
    const small_arr = collections.tky_array_new(small_elems.len, &small_elems);
    rc.release(b1);
    rc.release(b2);
    rc.release(lf_a);
    rc.release(lf_b);
    rc.release(lf_tail1);
    rc.release(lf_tail2);
    rc.release(small_arr);

    // Same shape exercised through promote remainder path
    const p_lf_a = string.tky_str_from_cstr("prem-leaf-a");
    const p_lf_b = string.tky_str_from_cstr("prem-leaf-b");
    const pb1_fs = [_]abi.TkyVal{ p_lf_a, abi.tkyInt(1) };
    const pb2_fs = [_]abi.TkyVal{ p_lf_b, abi.tkyInt(2) };
    const pb1 = rc.tky_box_new(abi.TKY_OBJ_TUPLE, 0, 2, &pb1_fs);
    const pb2 = rc.tky_box_new(abi.TKY_OBJ_TUPLE, 0, 2, &pb2_fs);
    const p_tail = string.tky_str_from_cstr("prem-tail");
    const p_elems = [_]abi.TkyVal{ pb1, pb2, p_tail, abi.tkyInt(7) };
    const p_arr = collections.tky_array_new(p_elems.len, &p_elems);
    rc.release(pb1);
    rc.release(pb2);
    rc.release(p_lf_a);
    rc.release(p_lf_b);
    rc.release(p_tail);
    rc.tky_promote_shared_val(p_arr);
    try std.testing.expectEqual(abi.SHARED_ATOMIC, abi.objMeta(p_arr.payload.obj.?).shared);
    try std.testing.expectEqual(abi.SHARED_ATOMIC, abi.objMeta(p_tail.payload.obj.?).shared);
    rc.release(p_arr);

    // 4. Empty pre-allocated MutableArray (len == 0, cap > 0, data != null)
    const empty_cap = collections.tky_mut_array_with_capacity(16);
    const empty_vec: *abi.TkyVec = @ptrCast(@alignCast(empty_cap.payload.obj.?));
    try std.testing.expect(empty_vec.data != null and empty_vec.len == 0 and empty_vec.cap >= 16);
    rc.release(empty_cap);

    // 5. Diamond shared reference (x, x) promote
    const d_leaf = string.tky_str_from_cstr("diamond-leaf");
    const x_fs = [_]abi.TkyVal{ d_leaf, abi.tkyInt(42) };
    const x_box = rc.tky_box_new(abi.TKY_OBJ_TUPLE, 0, 2, &x_fs);
    const diamond_fs = [_]abi.TkyVal{ x_box, x_box };
    const diamond = rc.tky_box_new(abi.TKY_OBJ_TUPLE, 0, 2, &diamond_fs);
    rc.release(d_leaf);
    rc.release(x_box);
    rc.tky_promote_shared_val(diamond);
    try std.testing.expectEqual(abi.SHARED_ATOMIC, abi.objMeta(diamond.payload.obj.?).shared);
    try std.testing.expectEqual(abi.SHARED_ATOMIC, abi.objMeta(x_box.payload.obj.?).shared);
    try std.testing.expectEqual(abi.SHARED_ATOMIC, abi.objMeta(d_leaf.payload.obj.?).shared);
    rc.release(diamond);

    try std.testing.expectEqual(base, rc.tky_live_allocations());
}
