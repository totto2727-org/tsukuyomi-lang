const std = @import("std");

const TkyVal = extern struct {
    tag: u32 = 0,
    _pad: u32 = 0,
    payload: extern union {
        i64: i64,
        obj: ?*anyopaque,
    } = .{ .i64 = 0 },
};

const TkyPokedexSession = opaque {};

comptime {
    if (@sizeOf(TkyVal) != 16) @compileError("TkyVal size mismatch");
}

extern "c" fn tky_pokedex_session_init(mode: [*:0]const u8) ?*TkyPokedexSession;
extern "c" fn tky_pokedex_session_get_snapshot(session: *TkyPokedexSession, out_json: *TkyVal, out_slab: *TkyVal) bool;
extern "c" fn tky_pokedex_session_select_pokemon(session: *TkyPokedexSession, id: i64, out_json: *TkyVal, out_slab: *TkyVal) bool;
extern "c" fn tky_pokedex_session_set_search(session: *TkyPokedexSession, query: [*:0]const u8, out_json: *TkyVal, out_slab: *TkyVal) bool;
extern "c" fn tky_pokedex_session_set_type_filter(session: *TkyPokedexSession, type_name: [*:0]const u8, out_json: *TkyVal, out_slab: *TkyVal) bool;
extern "c" fn tky_pokedex_session_toggle_lang(session: *TkyPokedexSession, out_json: *TkyVal, out_slab: *TkyVal) bool;
extern "c" fn tky_pokedex_session_set_viewport(session: *TkyPokedexSession, width: i64, height: i64, out_json: *TkyVal, out_slab: *TkyVal) bool;
extern "c" fn tky_pokedex_session_close(session: *TkyPokedexSession) void;

extern "c" fn tky_slab_len(slab: TkyVal) i64;
extern "c" fn tky_str_cstr(v: TkyVal) ?[*:0]const u8;
extern "c" fn tky_swift_release(v: TkyVal) void;

pub fn containsNeedle(haystack: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, haystack, needle) != null;
}

fn snapshotMatches(json: TkyVal, slab: TkyVal, expected: []const u8) bool {
    defer {
        tky_swift_release(json);
        tky_swift_release(slab);
    }
    const cstr = tky_str_cstr(json) orelse {
        std.debug.print("Expected a rendered frame with {s}\n", .{expected});
        return false;
    };
    const ok = tky_slab_len(slab) > 0 and containsNeedle(std.mem.span(cstr), expected);
    if (!ok) {
        std.debug.print("Expected a rendered frame with {s}\n", .{expected});
    }
    return ok;
}

pub fn main() callconv(.c) c_int {
    const session = tky_pokedex_session_init("offline") orelse return 1;
    defer tky_pokedex_session_close(session);

    var json: TkyVal = .{};
    var slab: TkyVal = .{};
    const ok =
        tky_pokedex_session_get_snapshot(session, &json, &slab) and
        snapshotMatches(json, slab, "\"viewportWidth\":1280") and
        tky_pokedex_session_select_pokemon(session, 25, &json, &slab) and
        snapshotMatches(json, slab, "\"selectedId\":25") and
        tky_pokedex_session_set_search(session, "pika", &json, &slab) and
        snapshotMatches(json, slab, "\"searchQuery\":\"pika\"") and
        tky_pokedex_session_set_type_filter(session, "electric", &json, &slab) and
        snapshotMatches(json, slab, "\"activeType\":\"electric\"") and
        tky_pokedex_session_toggle_lang(session, &json, &slab) and
        snapshotMatches(json, slab, "\"lang\":\"EN\"") and
        tky_pokedex_session_set_viewport(session, 1024, 768, &json, &slab) and
        snapshotMatches(json, slab, "\"viewportWidth\":1024");
    return if (ok) 0 else 1;
}

comptime {
    if (!@import("builtin").is_test) {
        @export(&main, .{ .name = "main" });
    }
}

test "containsNeedle helper" {
    try std.testing.expect(containsNeedle("{\"selectedId\":25}", "\"selectedId\":25"));
    try std.testing.expect(!containsNeedle("{\"selectedId\":1}", "\"selectedId\":25"));
}
