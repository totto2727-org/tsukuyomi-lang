#ifndef TKY_POKEDEX_DESKTOP_BRIDGE_H
#define TKY_POKEDEX_DESKTOP_BRIDGE_H

#include "tky_swift_bridge.h"
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

bool tky_pokedex_desktop_run(
    const char* mode,
    TkyVal* out_json_str,
    TkyVal* out_frame_slab
);

#ifdef __cplusplus
}
#endif

#endif
