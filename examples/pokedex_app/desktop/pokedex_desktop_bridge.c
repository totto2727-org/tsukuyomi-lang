#define _POSIX_C_SOURCE 200809L

#include "pokedex_desktop_bridge.h"
#include "pokedex_app_abi.h"

#include <pthread.h>
#include <stdlib.h>
#include <string.h>

static pthread_mutex_t g_runtime_mu = PTHREAD_MUTEX_INITIALIZER;

/* ---- Legacy single-shot smoke entry point ---- */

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
    *out_json_str = tky_unit();
    *out_frame_slab = tky_unit();

    pthread_mutex_lock(&g_runtime_mu);
    g_mode = (mode != NULL && mode[0] != '\0') ? mode : "live";
    g_ok = false;
    g_json_val = tky_unit();
    g_slab_val = tky_unit();

    int rc = tky_runtime_run(desktop_fiber_main);
    bool ok = (rc == 0 && g_ok);
    TkyVal json_out = g_json_val;
    TkyVal slab_out = g_slab_val;
    g_json_val = tky_unit();
    g_slab_val = tky_unit();
    pthread_mutex_unlock(&g_runtime_mu);

    if (!ok) {
        tky_release(json_out);
        tky_release(slab_out);
        return false;
    }

    *out_json_str = json_out;
    *out_frame_slab = slab_out;
    return true;
}

/* ---- Persistent interactive session backed by a single Tsukuyomi runtime thread ---- */

typedef enum {
    SESS_CMD_NONE = 0,
    SESS_CMD_GET_SNAPSHOT = 1,
    SESS_CMD_SELECT_POKEMON = 2,
    SESS_CMD_SET_SEARCH = 3,
    SESS_CMD_SET_TYPE_FILTER = 4,
    SESS_CMD_TOGGLE_LANG = 5,
    SESS_CMD_SET_VIEWPORT = 6,
    SESS_CMD_CLOSE = 7
} SessionCmdKind;

struct TkyPokedexSession {
    pthread_mutex_t call_mu;
    pthread_mutex_t mu;
    pthread_cond_t req_cv;
    pthread_cond_t res_cv;
    pthread_t thread;

    char* init_mode;
    bool init_done;
    bool init_ok;
    bool closed;

    bool has_req;
    SessionCmdKind req_cmd;
    int64_t req_id;
    int64_t req_w;
    int64_t req_h;
    char* req_str;

    bool res_done;
    bool res_ok;
    TkyVal res_json;
    TkyVal res_slab;
};

static TkyPokedexSession* g_active_session = NULL;

static char* copy_cstr(const char* s) {
    const char* src = (s != NULL) ? s : "";
    size_t len = strlen(src);
    char* dst = (char*)malloc(len + 1U);
    if (dst == NULL) {
        return NULL;
    }
    memcpy(dst, src, len + 1U);
    return dst;
}

static TkyStatus session_fiber_main(TkyFiberCtx* ctx, const TkyEnv* env, TkyOutcome* out) {
    TkyPokedexSession* s = g_active_session;
    if (s == NULL) {
        out->value = tky_unit();
        return TKY_DONE_ERR;
    }

    TkyVal mode_val = tky_str_from_cstr(s->init_mode != NULL ? s->init_mode : "live");
    TkyOutcome init_out = { .value = tky_unit() };
    TkyStatus st = tky_export_desktopSessionInit(ctx, env, mode_val, &init_out);
    tky_release(mode_val);

    if (st != TKY_DONE_OK || init_out.value.tag != TKY_TAG_OBJ) {
        tky_release(init_out.value);
        pthread_mutex_lock(&s->mu);
        s->init_ok = false;
        s->init_done = true;
        pthread_cond_signal(&s->res_cv);
        pthread_mutex_unlock(&s->mu);
        out->value = tky_unit();
        return st != TKY_DONE_OK ? st : TKY_DONE_ERR;
    }

    TkyVal state = init_out.value;

    pthread_mutex_lock(&s->mu);
    s->init_ok = true;
    s->init_done = true;
    pthread_cond_signal(&s->res_cv);
    pthread_mutex_unlock(&s->mu);

    for (;;) {
        pthread_mutex_lock(&s->mu);
        while (!s->has_req) {
            pthread_cond_wait(&s->req_cv, &s->mu);
        }
        SessionCmdKind cmd = s->req_cmd;
        int64_t arg_id = s->req_id;
        int64_t arg_w = s->req_w;
        int64_t arg_h = s->req_h;
        const char* arg_str = (s->req_str != NULL) ? s->req_str : "";
        pthread_mutex_unlock(&s->mu);

        if (cmd == SESS_CMD_CLOSE) {
            TkyOutcome close_out = { .value = tky_unit() };
            TkyStatus cst = tky_export_desktopSessionClose(ctx, env, state, &close_out);
            tky_release(close_out.value);
            tky_release(state);
            state = tky_unit();

            pthread_mutex_lock(&s->mu);
            s->has_req = false;
            s->req_cmd = SESS_CMD_NONE;
            s->res_ok = (cst == TKY_DONE_OK);
            s->res_json = tky_unit();
            s->res_slab = tky_unit();
            s->res_done = true;
            pthread_cond_signal(&s->res_cv);
            pthread_mutex_unlock(&s->mu);
            break;
        }

        bool ok = false;
        TkyVal next_json = tky_unit();
        TkyVal next_slab = tky_unit();
        TkyOutcome res_out = { .value = tky_unit() };
        TkyStatus rst = TKY_DONE_ERR;

        switch (cmd) {
            case SESS_CMD_GET_SNAPSHOT:
                rst = tky_export_desktopSessionGetSnapshot(ctx, env, state, &res_out);
                if (rst == TKY_DONE_OK && res_out.value.tag == TKY_TAG_OBJ && tky_box_len(res_out.value) >= 2) {
                    next_json = tky_box_get(res_out.value, 0);
                    next_slab = tky_box_get(res_out.value, 1);
                    ok = true;
                }
                tky_release(res_out.value);
                break;

            case SESS_CMD_SELECT_POKEMON:
                rst = tky_export_desktopSessionSelect(ctx, env, state, tky_int(arg_id), &res_out);
                if (rst == TKY_DONE_OK && res_out.value.tag == TKY_TAG_OBJ && tky_box_len(res_out.value) >= 3) {
                    TkyVal next_state = tky_box_get(res_out.value, 0);
                    next_json = tky_box_get(res_out.value, 1);
                    next_slab = tky_box_get(res_out.value, 2);
                    tky_release(state);
                    state = next_state;
                    ok = true;
                }
                tky_release(res_out.value);
                break;

            case SESS_CMD_SET_SEARCH: {
                TkyVal q_val = tky_str_from_cstr(arg_str);
                rst = tky_export_desktopSessionSetSearch(ctx, env, state, q_val, &res_out);
                tky_release(q_val);
                if (rst == TKY_DONE_OK && res_out.value.tag == TKY_TAG_OBJ && tky_box_len(res_out.value) >= 3) {
                    TkyVal next_state = tky_box_get(res_out.value, 0);
                    next_json = tky_box_get(res_out.value, 1);
                    next_slab = tky_box_get(res_out.value, 2);
                    tky_release(state);
                    state = next_state;
                    ok = true;
                }
                tky_release(res_out.value);
                break;
            }

            case SESS_CMD_SET_TYPE_FILTER: {
                TkyVal t_val = tky_str_from_cstr(arg_str);
                rst = tky_export_desktopSessionSetType(ctx, env, state, t_val, &res_out);
                tky_release(t_val);
                if (rst == TKY_DONE_OK && res_out.value.tag == TKY_TAG_OBJ && tky_box_len(res_out.value) >= 3) {
                    TkyVal next_state = tky_box_get(res_out.value, 0);
                    next_json = tky_box_get(res_out.value, 1);
                    next_slab = tky_box_get(res_out.value, 2);
                    tky_release(state);
                    state = next_state;
                    ok = true;
                }
                tky_release(res_out.value);
                break;
            }

            case SESS_CMD_TOGGLE_LANG:
                rst = tky_export_desktopSessionToggleLang(ctx, env, state, &res_out);
                if (rst == TKY_DONE_OK && res_out.value.tag == TKY_TAG_OBJ && tky_box_len(res_out.value) >= 3) {
                    TkyVal next_state = tky_box_get(res_out.value, 0);
                    next_json = tky_box_get(res_out.value, 1);
                    next_slab = tky_box_get(res_out.value, 2);
                    tky_release(state);
                    state = next_state;
                    ok = true;
                }
                tky_release(res_out.value);
                break;

            case SESS_CMD_SET_VIEWPORT:
                rst = tky_export_desktopSessionSetViewport(
                    ctx, env, state, tky_int(arg_w), tky_int(arg_h), &res_out
                );
                if (rst == TKY_DONE_OK && res_out.value.tag == TKY_TAG_OBJ && tky_box_len(res_out.value) >= 3) {
                    TkyVal next_state = tky_box_get(res_out.value, 0);
                    next_json = tky_box_get(res_out.value, 1);
                    next_slab = tky_box_get(res_out.value, 2);
                    tky_release(state);
                    state = next_state;
                    ok = true;
                }
                tky_release(res_out.value);
                break;

            case SESS_CMD_NONE:
            case SESS_CMD_CLOSE:
            default:
                break;
        }

        pthread_mutex_lock(&s->mu);
        s->has_req = false;
        s->req_cmd = SESS_CMD_NONE;
        s->res_ok = ok;
        s->res_json = next_json;
        s->res_slab = next_slab;
        s->res_done = true;
        pthread_cond_signal(&s->res_cv);
        pthread_mutex_unlock(&s->mu);
    }

    out->value = tky_unit();
    return TKY_DONE_OK;
}

static void* session_thread_main(void* arg) {
    TkyPokedexSession* s = (TkyPokedexSession*)arg;
    pthread_mutex_lock(&g_runtime_mu);
    g_active_session = s;
    int rc = tky_runtime_run(session_fiber_main);
    g_active_session = NULL;
    pthread_mutex_unlock(&g_runtime_mu);

    if (rc != 0) {
        pthread_mutex_lock(&s->mu);
        if (!s->init_done) {
            s->init_ok = false;
            s->init_done = true;
            pthread_cond_signal(&s->res_cv);
        } else if (s->has_req && !s->res_done) {
            s->has_req = false;
            s->res_ok = false;
            s->res_done = true;
            pthread_cond_signal(&s->res_cv);
        }
        pthread_mutex_unlock(&s->mu);
    }
    return NULL;
}

static void session_destroy_sync(TkyPokedexSession* s) {
    free(s->init_mode);
    free(s->req_str);
    pthread_cond_destroy(&s->res_cv);
    pthread_cond_destroy(&s->req_cv);
    pthread_mutex_destroy(&s->mu);
    pthread_mutex_destroy(&s->call_mu);
    free(s);
}

TkyPokedexSession* tky_pokedex_session_init(const char* mode) {
    TkyPokedexSession* s = (TkyPokedexSession*)calloc(1, sizeof(TkyPokedexSession));
    if (s == NULL) {
        return NULL;
    }
    s->res_json = tky_unit();
    s->res_slab = tky_unit();
    s->init_mode = copy_cstr((mode != NULL && mode[0] != '\0') ? mode : "live");
    if (s->init_mode == NULL) {
        free(s);
        return NULL;
    }
    if (pthread_mutex_init(&s->call_mu, NULL) != 0) {
        free(s->init_mode);
        free(s);
        return NULL;
    }
    if (pthread_mutex_init(&s->mu, NULL) != 0) {
        pthread_mutex_destroy(&s->call_mu);
        free(s->init_mode);
        free(s);
        return NULL;
    }
    if (pthread_cond_init(&s->req_cv, NULL) != 0) {
        pthread_mutex_destroy(&s->mu);
        pthread_mutex_destroy(&s->call_mu);
        free(s->init_mode);
        free(s);
        return NULL;
    }
    if (pthread_cond_init(&s->res_cv, NULL) != 0) {
        pthread_cond_destroy(&s->req_cv);
        pthread_mutex_destroy(&s->mu);
        pthread_mutex_destroy(&s->call_mu);
        free(s->init_mode);
        free(s);
        return NULL;
    }

    if (pthread_create(&s->thread, NULL, session_thread_main, s) != 0) {
        session_destroy_sync(s);
        return NULL;
    }

    pthread_mutex_lock(&s->mu);
    while (!s->init_done) {
        pthread_cond_wait(&s->res_cv, &s->mu);
    }
    bool ok = s->init_ok;
    pthread_mutex_unlock(&s->mu);

    if (!ok) {
        pthread_join(s->thread, NULL);
        session_destroy_sync(s);
        return NULL;
    }
    return s;
}

static bool session_call(
    TkyPokedexSession* s,
    SessionCmdKind cmd,
    int64_t arg_id,
    int64_t arg_w,
    int64_t arg_h,
    const char* arg_str,
    TkyVal* out_json_str,
    TkyVal* out_frame_slab
) {
    if (out_json_str != NULL) {
        *out_json_str = tky_unit();
    }
    if (out_frame_slab != NULL) {
        *out_frame_slab = tky_unit();
    }
    if (s == NULL) {
        return false;
    }

    pthread_mutex_lock(&s->call_mu);
    if (s->closed) {
        pthread_mutex_unlock(&s->call_mu);
        return false;
    }

    char* owned_str = (arg_str != NULL) ? copy_cstr(arg_str) : NULL;
    if (arg_str != NULL && owned_str == NULL) {
        pthread_mutex_unlock(&s->call_mu);
        return false;
    }

    pthread_mutex_lock(&s->mu);
    free(s->req_str);
    s->req_str = owned_str;
    s->req_cmd = cmd;
    s->req_id = arg_id;
    s->req_w = arg_w;
    s->req_h = arg_h;
    s->res_done = false;
    s->res_ok = false;
    s->res_json = tky_unit();
    s->res_slab = tky_unit();
    s->has_req = true;
    pthread_cond_signal(&s->req_cv);

    while (!s->res_done) {
        pthread_cond_wait(&s->res_cv, &s->mu);
    }
    bool ok = s->res_ok;
    TkyVal json_val = s->res_json;
    TkyVal slab_val = s->res_slab;
    s->res_json = tky_unit();
    s->res_slab = tky_unit();
    free(s->req_str);
    s->req_str = NULL;
    pthread_mutex_unlock(&s->mu);

    if (cmd == SESS_CMD_CLOSE) {
        s->closed = true;
    }
    pthread_mutex_unlock(&s->call_mu);

    if (!ok || out_json_str == NULL || out_frame_slab == NULL) {
        tky_release(json_val);
        tky_release(slab_val);
        return ok;
    }

    *out_json_str = json_val;
    *out_frame_slab = slab_val;
    return true;
}

bool tky_pokedex_session_get_snapshot(
    TkyPokedexSession* session,
    TkyVal* out_json_str,
    TkyVal* out_frame_slab
) {
    return session_call(session, SESS_CMD_GET_SNAPSHOT, 0, 0, 0, NULL, out_json_str, out_frame_slab);
}

bool tky_pokedex_session_select_pokemon(
    TkyPokedexSession* session,
    int64_t pokemon_id,
    TkyVal* out_json_str,
    TkyVal* out_frame_slab
) {
    return session_call(session, SESS_CMD_SELECT_POKEMON, pokemon_id, 0, 0, NULL, out_json_str, out_frame_slab);
}

bool tky_pokedex_session_set_search(
    TkyPokedexSession* session,
    const char* query,
    TkyVal* out_json_str,
    TkyVal* out_frame_slab
) {
    return session_call(session, SESS_CMD_SET_SEARCH, 0, 0, 0, query != NULL ? query : "", out_json_str, out_frame_slab);
}

bool tky_pokedex_session_set_type_filter(
    TkyPokedexSession* session,
    const char* type_name,
    TkyVal* out_json_str,
    TkyVal* out_frame_slab
) {
    return session_call(session, SESS_CMD_SET_TYPE_FILTER, 0, 0, 0, type_name != NULL ? type_name : "all", out_json_str, out_frame_slab);
}

bool tky_pokedex_session_toggle_lang(
    TkyPokedexSession* session,
    TkyVal* out_json_str,
    TkyVal* out_frame_slab
) {
    return session_call(session, SESS_CMD_TOGGLE_LANG, 0, 0, 0, NULL, out_json_str, out_frame_slab);
}

bool tky_pokedex_session_set_viewport(
    TkyPokedexSession* session,
    int64_t width,
    int64_t height,
    TkyVal* out_json_str,
    TkyVal* out_frame_slab
) {
    return session_call(session, SESS_CMD_SET_VIEWPORT, 0, width, height, NULL, out_json_str, out_frame_slab);
}

void tky_pokedex_session_close(TkyPokedexSession* session) {
    if (session == NULL) {
        return;
    }
    (void)session_call(session, SESS_CMD_CLOSE, 0, 0, 0, NULL, NULL, NULL);
    pthread_join(session->thread, NULL);
    session_destroy_sync(session);
}
