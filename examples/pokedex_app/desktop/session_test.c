#include "pokedex_desktop_bridge.h"

#include <stdio.h>
#include <string.h>

static bool snapshot_matches(TkyVal json, TkyVal slab, const char *expected) {
    bool ok = tky_slab_len(slab) > 0 && strstr(tky_str_cstr(json), expected) != NULL;
    if (!ok) fprintf(stderr, "Expected a rendered frame with %s\n", expected);
    tky_release(json);
    tky_release(slab);
    return ok;
}

int main(void) {
    TkyPokedexSession *session = tky_pokedex_session_init("offline");
    if (!session) return 1;

    TkyVal json, slab;
    bool ok = tky_pokedex_session_get_snapshot(session, &json, &slab) &&
              snapshot_matches(json, slab, "\"viewportWidth\":1280") &&
              tky_pokedex_session_select_pokemon(session, 25, &json, &slab) &&
              snapshot_matches(json, slab, "\"selectedId\":25") &&
              tky_pokedex_session_set_search(session, "pika", &json, &slab) &&
              snapshot_matches(json, slab, "\"searchQuery\":\"pika\"") &&
              tky_pokedex_session_set_type_filter(session, "electric", &json, &slab) &&
              snapshot_matches(json, slab, "\"activeType\":\"electric\"") &&
              tky_pokedex_session_toggle_lang(session, &json, &slab) &&
              snapshot_matches(json, slab, "\"lang\":\"EN\"") &&
              tky_pokedex_session_set_viewport(session, 1024, 768, &json, &slab) &&
              snapshot_matches(json, slab, "\"viewportWidth\":1024");
    tky_pokedex_session_close(session);
    return ok ? 0 : 1;
}
