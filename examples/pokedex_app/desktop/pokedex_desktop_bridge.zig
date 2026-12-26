const std = @import("std");

pub const TKY_SHARED_LOCAL: u8 = 0;
pub const TKY_SHARED_ATOMIC: u8 = 1;

pub const TkyStatus = enum(c_uint) {
    ok = 0,
    err = 1,
    cancelled = 2,
    exit = 3,
};

pub const TkyTag = enum(u32) {
    unit = 0,
    int = 1,
    bool_ = 2,
    obj = 3,
    f64 = 4,
    f32 = 5,
    uint = 6,
};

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
    drop_fn: ?*const fn (*TkyObjHeader) callconv(.c) void = null,
};

pub const TkyValPayload = extern union {
    i64: i64,
    u64: u64,
    f64: f64,
    f32: f32,
    b: bool,
    obj: ?*TkyObjHeader,
};

pub const TkyVal = extern struct {
    tag: u32 = @intFromEnum(TkyTag.unit),
    _pad: u32 = 0,
    payload: TkyValPayload = .{ .i64 = 0 },
};

pub const TkyOutcome = extern struct {
    value: TkyVal = .{},
};

pub const TkyFiberCtx = opaque {};
pub const TkyEnv = opaque {};

comptime {
    if (@sizeOf(TkyObjMeta) != 16) @compileError("TkyObjMeta size mismatch");
    if (@sizeOf(TkyObjHeader) != 24) @compileError("TkyObjHeader size mismatch");
    if (@sizeOf(TkyVal) != 16) @compileError("TkyVal size mismatch");
    if (@sizeOf(TkyOutcome) != 16) @compileError("TkyOutcome size mismatch");
}

const FiberMainFn = *const fn (?*TkyFiberCtx, ?*const TkyEnv, *TkyOutcome) callconv(.c) TkyStatus;

extern "c" fn tky_obj_drop_slow(obj: *TkyObjHeader) void;
extern "c" fn tky_str_from_cstr(s: [*:0]const u8) TkyVal;
extern "c" fn tky_box_len(v: TkyVal) u32;
extern "c" fn tky_box_get(v: TkyVal, idx: u32) TkyVal;
extern "c" fn tky_runtime_run(entry: FiberMainFn) c_int;

extern "c" fn tky_export_buildDesktopSnapshot(ctx: ?*TkyFiberCtx, env: ?*const TkyEnv, mode: TkyVal, out: *TkyOutcome) TkyStatus;
extern "c" fn tky_export_desktopSessionInit(ctx: ?*TkyFiberCtx, env: ?*const TkyEnv, mode: TkyVal, out: *TkyOutcome) TkyStatus;
extern "c" fn tky_export_desktopSessionClose(ctx: ?*TkyFiberCtx, env: ?*const TkyEnv, state: TkyVal, out: *TkyOutcome) TkyStatus;
extern "c" fn tky_export_desktopSessionGetSnapshot(ctx: ?*TkyFiberCtx, env: ?*const TkyEnv, state: TkyVal, out: *TkyOutcome) TkyStatus;
extern "c" fn tky_export_desktopSessionSelect(ctx: ?*TkyFiberCtx, env: ?*const TkyEnv, state: TkyVal, id: TkyVal, out: *TkyOutcome) TkyStatus;
extern "c" fn tky_export_desktopSessionSetSearch(ctx: ?*TkyFiberCtx, env: ?*const TkyEnv, state: TkyVal, q: TkyVal, out: *TkyOutcome) TkyStatus;
extern "c" fn tky_export_desktopSessionSetType(ctx: ?*TkyFiberCtx, env: ?*const TkyEnv, state: TkyVal, t: TkyVal, out: *TkyOutcome) TkyStatus;
extern "c" fn tky_export_desktopSessionToggleLang(ctx: ?*TkyFiberCtx, env: ?*const TkyEnv, state: TkyVal, out: *TkyOutcome) TkyStatus;
extern "c" fn tky_export_desktopSessionSetViewport(ctx: ?*TkyFiberCtx, env: ?*const TkyEnv, state: TkyVal, w: TkyVal, h: TkyVal, out: *TkyOutcome) TkyStatus;

extern "c" fn pthread_mutex_init(mu: *std.c.pthread_mutex_t, attr: ?*const anyopaque) c_int;
extern "c" fn pthread_cond_init(cv: *std.c.pthread_cond_t, attr: ?*const anyopaque) c_int;

inline fn tkyUnit() TkyVal {
    return .{ .tag = @intFromEnum(TkyTag.unit), .payload = .{ .i64 = 0 } };
}

inline fn tkyInt(x: i64) TkyVal {
    return .{ .tag = @intFromEnum(TkyTag.int), .payload = .{ .i64 = x } };
}

inline fn tkyObjMeta(obj: *const TkyObjHeader) *TkyObjMeta {
    const base: [*]TkyObjMeta = @ptrFromInt(@intFromPtr(obj));
    return &(base - 1)[0];
}

inline fn tkyRelease(v: TkyVal) void {
    if (v.tag != @intFromEnum(TkyTag.obj)) return;
    const o = v.payload.obj orelse return;
    const sh = tkyObjMeta(o).shared;
    if (sh == TKY_SHARED_LOCAL) {
        o.rc -%= 1;
        if (o.rc == 0) tky_obj_drop_slow(o);
    } else if (sh == TKY_SHARED_ATOMIC) {
        if (@atomicRmw(u64, &o.rc, .Sub, 1, .acq_rel) == 1) {
            tky_obj_drop_slow(o);
        }
    }
}

pub fn copyCstr(s: ?[*:0]const u8) ?[*:0]u8 {
    const src: [*:0]const u8 = s orelse "";
    const len = std.mem.len(src);
    const raw = std.c.malloc(len + 1) orelse return null;
    const dst: [*]u8 = @ptrCast(raw);
    @memcpy(dst[0 .. len + 1], src[0 .. len + 1]);
    return @ptrCast(dst);
}

fn nonEmptyOr(s: ?[*:0]const u8, fallback: [*:0]const u8) [*:0]const u8 {
    if (s) |p| {
        if (p[0] != 0) return p;
    }
    return fallback;
}

var g_runtime_mu: std.c.pthread_mutex_t = std.c.PTHREAD_MUTEX_INITIALIZER;

// ---- Legacy single-shot smoke entry point ----

var g_mode: [*:0]const u8 = "live";
var g_ok: bool = false;
var g_json_val: TkyVal = .{};
var g_slab_val: TkyVal = .{};

fn desktopFiberMain(ctx: ?*TkyFiberCtx, env: ?*const TkyEnv, out: *TkyOutcome) callconv(.c) TkyStatus {
    const mode_val = tky_str_from_cstr(g_mode);
    var tup_out: TkyOutcome = .{ .value = tkyUnit() };
    const st = tky_export_buildDesktopSnapshot(ctx, env, mode_val, &tup_out);
    tkyRelease(mode_val);

    if (st != .ok or tup_out.value.tag != @intFromEnum(TkyTag.obj) or tky_box_len(tup_out.value) < 2) {
        tkyRelease(tup_out.value);
        out.value = tkyUnit();
        g_ok = false;
        return if (st != .ok) st else .err;
    }

    g_json_val = tky_box_get(tup_out.value, 0);
    g_slab_val = tky_box_get(tup_out.value, 1);
    tkyRelease(tup_out.value);
    g_ok = true;
    out.value = tkyUnit();
    return .ok;
}

fn tky_pokedex_desktop_run(
    mode: ?[*:0]const u8,
    out_json_str: ?*TkyVal,
    out_frame_slab: ?*TkyVal,
) callconv(.c) bool {
    const oj = out_json_str orelse return false;
    const os = out_frame_slab orelse return false;
    oj.* = tkyUnit();
    os.* = tkyUnit();

    _ = std.c.pthread_mutex_lock(&g_runtime_mu);
    g_mode = nonEmptyOr(mode, "live");
    g_ok = false;
    g_json_val = tkyUnit();
    g_slab_val = tkyUnit();

    const rc = tky_runtime_run(desktopFiberMain);
    const ok = (rc == 0 and g_ok);
    const json_out = g_json_val;
    const slab_out = g_slab_val;
    g_json_val = tkyUnit();
    g_slab_val = tkyUnit();
    _ = std.c.pthread_mutex_unlock(&g_runtime_mu);

    if (!ok) {
        tkyRelease(json_out);
        tkyRelease(slab_out);
        return false;
    }

    oj.* = json_out;
    os.* = slab_out;
    return true;
}

// ---- Persistent interactive session backed by a single Tsukuyomi runtime thread ----

const SessionCmdKind = enum(c_int) {
    none = 0,
    get_snapshot = 1,
    select_pokemon = 2,
    set_search = 3,
    set_type_filter = 4,
    toggle_lang = 5,
    set_viewport = 6,
    close = 7,
};

pub const TkyPokedexSession = extern struct {
    call_mu: std.c.pthread_mutex_t = std.c.PTHREAD_MUTEX_INITIALIZER,
    mu: std.c.pthread_mutex_t = std.c.PTHREAD_MUTEX_INITIALIZER,
    req_cv: std.c.pthread_cond_t = std.c.PTHREAD_COND_INITIALIZER,
    res_cv: std.c.pthread_cond_t = std.c.PTHREAD_COND_INITIALIZER,
    thread: std.c.pthread_t = undefined,

    init_mode: ?[*:0]u8 = null,
    init_done: bool = false,
    init_ok: bool = false,
    closed: bool = false,

    has_req: bool = false,
    req_cmd: SessionCmdKind = .none,
    req_id: i64 = 0,
    req_w: i64 = 0,
    req_h: i64 = 0,
    req_str: ?[*:0]u8 = null,

    res_done: bool = false,
    res_ok: bool = false,
    res_json: TkyVal = .{},
    res_slab: TkyVal = .{},
};

var g_active_session: ?*TkyPokedexSession = null;

fn stepState(
    res_out: TkyOutcome,
    rst: TkyStatus,
    state: *TkyVal,
    next_json: *TkyVal,
    next_slab: *TkyVal,
) bool {
    defer tkyRelease(res_out.value);
    if (rst == .ok and res_out.value.tag == @intFromEnum(TkyTag.obj) and tky_box_len(res_out.value) >= 3) {
        const next_state = tky_box_get(res_out.value, 0);
        next_json.* = tky_box_get(res_out.value, 1);
        next_slab.* = tky_box_get(res_out.value, 2);
        tkyRelease(state.*);
        state.* = next_state;
        return true;
    }
    return false;
}

fn sessionFiberMain(ctx: ?*TkyFiberCtx, env: ?*const TkyEnv, out: *TkyOutcome) callconv(.c) TkyStatus {
    const s = g_active_session orelse {
        out.value = tkyUnit();
        return .err;
    };

    const mode_val = tky_str_from_cstr(s.init_mode orelse "live");
    var init_out: TkyOutcome = .{ .value = tkyUnit() };
    const st = tky_export_desktopSessionInit(ctx, env, mode_val, &init_out);
    tkyRelease(mode_val);

    if (st != .ok or init_out.value.tag != @intFromEnum(TkyTag.obj)) {
        tkyRelease(init_out.value);
        _ = std.c.pthread_mutex_lock(&s.mu);
        s.init_ok = false;
        s.init_done = true;
        _ = std.c.pthread_cond_signal(&s.res_cv);
        _ = std.c.pthread_mutex_unlock(&s.mu);
        out.value = tkyUnit();
        return if (st != .ok) st else .err;
    }

    var state = init_out.value;

    _ = std.c.pthread_mutex_lock(&s.mu);
    s.init_ok = true;
    s.init_done = true;
    _ = std.c.pthread_cond_signal(&s.res_cv);
    _ = std.c.pthread_mutex_unlock(&s.mu);

    while (true) {
        _ = std.c.pthread_mutex_lock(&s.mu);
        while (!s.has_req) {
            _ = std.c.pthread_cond_wait(&s.req_cv, &s.mu);
        }
        const cmd = s.req_cmd;
        const arg_id = s.req_id;
        const arg_w = s.req_w;
        const arg_h = s.req_h;
        const arg_str: [*:0]const u8 = s.req_str orelse "";
        _ = std.c.pthread_mutex_unlock(&s.mu);

        if (cmd == .close) {
            var close_out: TkyOutcome = .{ .value = tkyUnit() };
            const cst = tky_export_desktopSessionClose(ctx, env, state, &close_out);
            tkyRelease(close_out.value);
            tkyRelease(state);
            state = tkyUnit();

            _ = std.c.pthread_mutex_lock(&s.mu);
            s.has_req = false;
            s.req_cmd = .none;
            s.res_ok = (cst == .ok);
            s.res_json = tkyUnit();
            s.res_slab = tkyUnit();
            s.res_done = true;
            _ = std.c.pthread_cond_signal(&s.res_cv);
            _ = std.c.pthread_mutex_unlock(&s.mu);
            break;
        }

        var ok = false;
        var next_json = tkyUnit();
        var next_slab = tkyUnit();
        var res_out: TkyOutcome = .{ .value = tkyUnit() };

        switch (cmd) {
            .get_snapshot => {
                const rst = tky_export_desktopSessionGetSnapshot(ctx, env, state, &res_out);
                if (rst == .ok and res_out.value.tag == @intFromEnum(TkyTag.obj) and tky_box_len(res_out.value) >= 2) {
                    next_json = tky_box_get(res_out.value, 0);
                    next_slab = tky_box_get(res_out.value, 1);
                    ok = true;
                }
                tkyRelease(res_out.value);
            },
            .select_pokemon => {
                const rst = tky_export_desktopSessionSelect(ctx, env, state, tkyInt(arg_id), &res_out);
                ok = stepState(res_out, rst, &state, &next_json, &next_slab);
            },
            .set_search => {
                const q_val = tky_str_from_cstr(arg_str);
                const rst = tky_export_desktopSessionSetSearch(ctx, env, state, q_val, &res_out);
                tkyRelease(q_val);
                ok = stepState(res_out, rst, &state, &next_json, &next_slab);
            },
            .set_type_filter => {
                const t_val = tky_str_from_cstr(arg_str);
                const rst = tky_export_desktopSessionSetType(ctx, env, state, t_val, &res_out);
                tkyRelease(t_val);
                ok = stepState(res_out, rst, &state, &next_json, &next_slab);
            },
            .toggle_lang => {
                const rst = tky_export_desktopSessionToggleLang(ctx, env, state, &res_out);
                ok = stepState(res_out, rst, &state, &next_json, &next_slab);
            },
            .set_viewport => {
                const rst = tky_export_desktopSessionSetViewport(ctx, env, state, tkyInt(arg_w), tkyInt(arg_h), &res_out);
                ok = stepState(res_out, rst, &state, &next_json, &next_slab);
            },
            .none, .close => {},
        }

        _ = std.c.pthread_mutex_lock(&s.mu);
        s.has_req = false;
        s.req_cmd = .none;
        s.res_ok = ok;
        s.res_json = next_json;
        s.res_slab = next_slab;
        s.res_done = true;
        _ = std.c.pthread_cond_signal(&s.res_cv);
        _ = std.c.pthread_mutex_unlock(&s.mu);
    }

    out.value = tkyUnit();
    return .ok;
}

fn sessionThreadMain(arg: ?*anyopaque) callconv(.c) ?*anyopaque {
    const s: *TkyPokedexSession = @ptrCast(@alignCast(arg.?));
    _ = std.c.pthread_mutex_lock(&g_runtime_mu);
    g_active_session = s;
    const rc = tky_runtime_run(sessionFiberMain);
    g_active_session = null;
    _ = std.c.pthread_mutex_unlock(&g_runtime_mu);

    if (rc != 0) {
        _ = std.c.pthread_mutex_lock(&s.mu);
        if (!s.init_done) {
            s.init_ok = false;
            s.init_done = true;
            _ = std.c.pthread_cond_signal(&s.res_cv);
        } else if (s.has_req and !s.res_done) {
            s.has_req = false;
            s.res_ok = false;
            s.res_done = true;
            _ = std.c.pthread_cond_signal(&s.res_cv);
        }
        _ = std.c.pthread_mutex_unlock(&s.mu);
    }
    return null;
}

fn sessionDestroySync(s: *TkyPokedexSession) void {
    std.c.free(s.init_mode);
    std.c.free(s.req_str);
    _ = std.c.pthread_cond_destroy(&s.res_cv);
    _ = std.c.pthread_cond_destroy(&s.req_cv);
    _ = std.c.pthread_mutex_destroy(&s.mu);
    _ = std.c.pthread_mutex_destroy(&s.call_mu);
    std.c.free(s);
}

fn tky_pokedex_session_init(mode: ?[*:0]const u8) callconv(.c) ?*TkyPokedexSession {
    const raw = std.c.calloc(1, @sizeOf(TkyPokedexSession)) orelse return null;
    const s: *TkyPokedexSession = @ptrCast(@alignCast(raw));
    s.res_json = tkyUnit();
    s.res_slab = tkyUnit();
    s.init_mode = copyCstr(nonEmptyOr(mode, "live")) orelse {
        std.c.free(s);
        return null;
    };
    if (pthread_mutex_init(&s.call_mu, null) != 0) {
        std.c.free(s.init_mode);
        std.c.free(s);
        return null;
    }
    if (pthread_mutex_init(&s.mu, null) != 0) {
        _ = std.c.pthread_mutex_destroy(&s.call_mu);
        std.c.free(s.init_mode);
        std.c.free(s);
        return null;
    }
    if (pthread_cond_init(&s.req_cv, null) != 0) {
        _ = std.c.pthread_mutex_destroy(&s.mu);
        _ = std.c.pthread_mutex_destroy(&s.call_mu);
        std.c.free(s.init_mode);
        std.c.free(s);
        return null;
    }
    if (pthread_cond_init(&s.res_cv, null) != 0) {
        _ = std.c.pthread_cond_destroy(&s.req_cv);
        _ = std.c.pthread_mutex_destroy(&s.mu);
        _ = std.c.pthread_mutex_destroy(&s.call_mu);
        std.c.free(s.init_mode);
        std.c.free(s);
        return null;
    }

    if (std.c.pthread_create(&s.thread, null, sessionThreadMain, s) != .SUCCESS) {
        sessionDestroySync(s);
        return null;
    }

    _ = std.c.pthread_mutex_lock(&s.mu);
    while (!s.init_done) {
        _ = std.c.pthread_cond_wait(&s.res_cv, &s.mu);
    }
    const ok = s.init_ok;
    _ = std.c.pthread_mutex_unlock(&s.mu);

    if (!ok) {
        _ = std.c.pthread_join(s.thread, null);
        sessionDestroySync(s);
        return null;
    }
    return s;
}

fn sessionCall(
    session: ?*TkyPokedexSession,
    cmd: SessionCmdKind,
    arg_id: i64,
    arg_w: i64,
    arg_h: i64,
    arg_str: ?[*:0]const u8,
    out_json_str: ?*TkyVal,
    out_frame_slab: ?*TkyVal,
) bool {
    if (out_json_str) |oj| oj.* = tkyUnit();
    if (out_frame_slab) |os| os.* = tkyUnit();
    const s = session orelse return false;

    _ = std.c.pthread_mutex_lock(&s.call_mu);
    if (s.closed) {
        _ = std.c.pthread_mutex_unlock(&s.call_mu);
        return false;
    }

    const owned_str: ?[*:0]u8 = if (arg_str) |p|
        copyCstr(p) orelse {
            _ = std.c.pthread_mutex_unlock(&s.call_mu);
            return false;
        }
    else
        null;

    _ = std.c.pthread_mutex_lock(&s.mu);
    std.c.free(s.req_str);
    s.req_str = owned_str;
    s.req_cmd = cmd;
    s.req_id = arg_id;
    s.req_w = arg_w;
    s.req_h = arg_h;
    s.res_done = false;
    s.res_ok = false;
    s.res_json = tkyUnit();
    s.res_slab = tkyUnit();
    s.has_req = true;
    _ = std.c.pthread_cond_signal(&s.req_cv);

    while (!s.res_done) {
        _ = std.c.pthread_cond_wait(&s.res_cv, &s.mu);
    }
    const ok = s.res_ok;
    const json_val = s.res_json;
    const slab_val = s.res_slab;
    s.res_json = tkyUnit();
    s.res_slab = tkyUnit();
    std.c.free(s.req_str);
    s.req_str = null;
    _ = std.c.pthread_mutex_unlock(&s.mu);

    if (cmd == .close) s.closed = true;
    _ = std.c.pthread_mutex_unlock(&s.call_mu);

    if (!ok or out_json_str == null or out_frame_slab == null) {
        tkyRelease(json_val);
        tkyRelease(slab_val);
        return ok;
    }
    out_json_str.?.* = json_val;
    out_frame_slab.?.* = slab_val;
    return true;
}

fn tky_pokedex_session_get_snapshot(
    session: ?*TkyPokedexSession,
    out_json_str: ?*TkyVal,
    out_frame_slab: ?*TkyVal,
) callconv(.c) bool {
    return sessionCall(session, .get_snapshot, 0, 0, 0, null, out_json_str, out_frame_slab);
}

fn tky_pokedex_session_select_pokemon(
    session: ?*TkyPokedexSession,
    pokemon_id: i64,
    out_json_str: ?*TkyVal,
    out_frame_slab: ?*TkyVal,
) callconv(.c) bool {
    return sessionCall(session, .select_pokemon, pokemon_id, 0, 0, null, out_json_str, out_frame_slab);
}

fn tky_pokedex_session_set_search(
    session: ?*TkyPokedexSession,
    query: ?[*:0]const u8,
    out_json_str: ?*TkyVal,
    out_frame_slab: ?*TkyVal,
) callconv(.c) bool {
    return sessionCall(session, .set_search, 0, 0, 0, query orelse "", out_json_str, out_frame_slab);
}

fn tky_pokedex_session_set_type_filter(
    session: ?*TkyPokedexSession,
    type_name: ?[*:0]const u8,
    out_json_str: ?*TkyVal,
    out_frame_slab: ?*TkyVal,
) callconv(.c) bool {
    return sessionCall(session, .set_type_filter, 0, 0, 0, type_name orelse "all", out_json_str, out_frame_slab);
}

fn tky_pokedex_session_toggle_lang(
    session: ?*TkyPokedexSession,
    out_json_str: ?*TkyVal,
    out_frame_slab: ?*TkyVal,
) callconv(.c) bool {
    return sessionCall(session, .toggle_lang, 0, 0, 0, null, out_json_str, out_frame_slab);
}

fn tky_pokedex_session_set_viewport(
    session: ?*TkyPokedexSession,
    width: i64,
    height: i64,
    out_json_str: ?*TkyVal,
    out_frame_slab: ?*TkyVal,
) callconv(.c) bool {
    return sessionCall(session, .set_viewport, 0, width, height, null, out_json_str, out_frame_slab);
}

fn tky_pokedex_session_close(session: ?*TkyPokedexSession) callconv(.c) void {
    const s = session orelse return;
    _ = sessionCall(s, .close, 0, 0, 0, null, null, null);
    _ = std.c.pthread_join(s.thread, null);
    sessionDestroySync(s);
}

comptime {
    if (!@import("builtin").is_test) {
        @export(&tky_pokedex_desktop_run, .{ .name = "tky_pokedex_desktop_run" });
        @export(&tky_pokedex_session_init, .{ .name = "tky_pokedex_session_init" });
        @export(&tky_pokedex_session_get_snapshot, .{ .name = "tky_pokedex_session_get_snapshot" });
        @export(&tky_pokedex_session_select_pokemon, .{ .name = "tky_pokedex_session_select_pokemon" });
        @export(&tky_pokedex_session_set_search, .{ .name = "tky_pokedex_session_set_search" });
        @export(&tky_pokedex_session_set_type_filter, .{ .name = "tky_pokedex_session_set_type_filter" });
        @export(&tky_pokedex_session_toggle_lang, .{ .name = "tky_pokedex_session_toggle_lang" });
        @export(&tky_pokedex_session_set_viewport, .{ .name = "tky_pokedex_session_set_viewport" });
        @export(&tky_pokedex_session_close, .{ .name = "tky_pokedex_session_close" });
    }
}

test "pokedex_desktop_bridge helpers and ABI layout" {
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(TkyVal));
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(TkyOutcome));
    const dup = copyCstr("offline") orelse return error.OutOfMemory;
    defer std.c.free(dup);
    try std.testing.expectEqualStrings("offline", std.mem.span(dup));
    const empty = copyCstr(null) orelse return error.OutOfMemory;
    defer std.c.free(empty);
    try std.testing.expectEqualStrings("", std.mem.span(empty));
}
