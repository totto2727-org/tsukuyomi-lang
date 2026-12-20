#ifndef TKY_POKEDEX_DESKTOP_BRIDGE_H
#define TKY_POKEDEX_DESKTOP_BRIDGE_H

#include "tky_swift_bridge.h"
#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct TkyPokedexSession TkyPokedexSession;

bool tky_pokedex_desktop_run(
    const char* mode,
    TkyVal* out_json_str,
    TkyVal* out_frame_slab
);

TkyPokedexSession* tky_pokedex_session_init(const char* mode);

bool tky_pokedex_session_get_snapshot(
    TkyPokedexSession* session,
    TkyVal* out_json_str,
    TkyVal* out_frame_slab
);

bool tky_pokedex_session_select_pokemon(
    TkyPokedexSession* session,
    int64_t pokemon_id,
    TkyVal* out_json_str,
    TkyVal* out_frame_slab
);

bool tky_pokedex_session_set_search(
    TkyPokedexSession* session,
    const char* query,
    TkyVal* out_json_str,
    TkyVal* out_frame_slab
);

bool tky_pokedex_session_set_type_filter(
    TkyPokedexSession* session,
    const char* type_name,
    TkyVal* out_json_str,
    TkyVal* out_frame_slab
);

bool tky_pokedex_session_toggle_lang(
    TkyPokedexSession* session,
    TkyVal* out_json_str,
    TkyVal* out_frame_slab
);

bool tky_pokedex_session_set_viewport(
    TkyPokedexSession* session,
    int64_t width,
    int64_t height,
    TkyVal* out_json_str,
    TkyVal* out_frame_slab
);

void tky_pokedex_session_close(TkyPokedexSession* session);

#ifdef __cplusplus
}
#endif

#endif
