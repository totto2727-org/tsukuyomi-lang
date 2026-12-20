#include "pokedex_desktop_bridge.h"
#include "pokedex_app_abi.h"

#include <string.h>

static const char* g_mode = "live";
static bool g_ok = false;
static TkyVal g_json_val;
static TkyVal g_slab_val;

static TkyStatus desktop_fiber_main(TkyFiberCtx* ctx, const TkyEnv* env, TkyOutcome* out) {
    TkyVal mode_val = tky_str_from_cstr(g_mode);
    TkyOutcome tup_out = { .value = tky_unit() };
    TkyStatus st = tky_export_buildDesktopSnapshot(ctx, env, mode_val, &tup_out);
    tky_release(mode_val);

    if (st != TKY_DONE_OK || tup_out.value.tag != TKY_TAG_OBJ || tky_box_len(tup_out.value) < 2) {
        tky_release(tup_out.value);
        out->value = tky_unit();
        g_ok = false;
        return st != TKY_DONE_OK ? st : TKY_DONE_ERR;
    }

    g_json_val = tky_box_get(tup_out.value, 0);
    g_slab_val = tky_box_get(tup_out.value, 1);
    tky_release(tup_out.value);
    g_ok = true;
    out->value = tky_unit();
    return TKY_DONE_OK;
}

bool tky_pokedex_desktop_run(
    const char* mode,
    TkyVal* out_json_str,
    TkyVal* out_frame_slab
) {
    if (out_json_str == NULL || out_frame_slab == NULL) {
        return false;
    }
    g_mode = (mode != NULL && mode[0] != '\0') ? mode : "live";
    g_ok = false;
    g_json_val = tky_unit();
    g_slab_val = tky_unit();

    int rc = tky_runtime_run(desktop_fiber_main);
    if (rc != 0 || !g_ok) {
        tky_release(g_json_val);
        tky_release(g_slab_val);
        *out_json_str = tky_unit();
        *out_frame_slab = tky_unit();
        return false;
    }

    *out_json_str = g_json_val;
    *out_frame_slab = g_slab_val;
    g_json_val = tky_unit();
    g_slab_val = tky_unit();
    return true;
}
