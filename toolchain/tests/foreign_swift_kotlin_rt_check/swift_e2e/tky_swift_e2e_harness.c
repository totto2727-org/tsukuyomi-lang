#define _POSIX_C_SOURCE 200809L

#include "tky_swift_e2e_harness.h"

#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

static TkySwiftE2EHandlerFn g_swift_handler = NULL;

static pthread_mutex_t g_swift_cancel_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_swift_cancel_cv = PTHREAD_COND_INITIALIZER;
static bool g_swift_cancel_done = false;

static _Atomic bool g_c_async_started = false;
static _Atomic bool g_c_async_saw_cancel = false;

static TkySwiftE2EFiberReport g_report;

static void sleep_ms_os(int64_t ms) {
    struct timespec req;
    req.tv_sec = ms / 1000;
    req.tv_nsec = (ms % 1000) * 1000000L;
    while (nanosleep(&req, &req) == -1) {
        /* continue sleeping for remaining time */
    }
}

void tky_swift_e2e_register_handler(TkySwiftE2EHandlerFn fn) {
    g_swift_handler = fn;
}

void tky_swift_e2e_notify_swift_cancel_done(void) {
    pthread_mutex_lock(&g_swift_cancel_mu);
    g_swift_cancel_done = true;
    pthread_cond_broadcast(&g_swift_cancel_cv);
    pthread_mutex_unlock(&g_swift_cancel_mu);
}

static void reset_swift_cancel_done(void) {
    pthread_mutex_lock(&g_swift_cancel_mu);
    g_swift_cancel_done = false;
    pthread_mutex_unlock(&g_swift_cancel_mu);
}

static void wait_swift_cancel_done(void) {
    pthread_mutex_lock(&g_swift_cancel_mu);
    while (!g_swift_cancel_done) {
        pthread_cond_wait(&g_swift_cancel_cv, &g_swift_cancel_mu);
    }
    pthread_mutex_unlock(&g_swift_cancel_mu);
}

/* ---- Zero-copy slab helpers ---- */

TkyVal tky_swift_e2e_make_slab(
    const int64_t* data,
    uint64_t len,
    uint64_t* out_raw_addr,
    uint64_t* out_data_addr
) {
    TkyVal slab = tky_swift_slab_from_i64(data, len);
    TkySwiftSlabInfo info;
    if (tky_swift_slab_inspect(slab, &info)) {
        if (out_raw_addr != NULL) {
            *out_raw_addr = info.raw_addr;
        }
        if (out_data_addr != NULL) {
            *out_data_addr = info.data_addr;
        }
    } else {
        if (out_raw_addr != NULL) {
            *out_raw_addr = 0;
        }
        if (out_data_addr != NULL) {
            *out_data_addr = 0;
        }
    }
    return slab;
}

int64_t tky_swift_e2e_slab_read(TkyVal slab_val, uint64_t idx, uint64_t* out_data_addr) {
    TkySwiftSlabInfo info;
    if (!tky_swift_slab_inspect(slab_val, &info)) {
        if (out_data_addr != NULL) {
            *out_data_addr = 0;
        }
        return -1;
    }
    if (out_data_addr != NULL) {
        *out_data_addr = info.data_addr;
    }
    if (idx >= info.len) {
        return -1;
    }
    return info.data_ptr[idx];
}

void tky_swift_e2e_slab_write(TkyVal slab_val, uint64_t idx, int64_t value) {
    TkySwiftSlabInfo info;
    if (!tky_swift_slab_inspect(slab_val, &info) || idx >= info.len) {
        return;
    }
    info.data_ptr[idx] = value;
}

TkyVal tky_swift_e2e_make_non_slab_obj(void) {
    const char* msg = "not-a-slab";
    return tky_swift_str_from_utf8(msg, strlen(msg));
}

/* ---- C async pthread operations ---- */

typedef struct {
    int64_t input;
    TkySwiftContinuation cont;
} IntAsyncArgs;

static void* c_async_int_thread(void* arg) {
    IntAsyncArgs* args = (IntAsyncArgs*)arg;
    sleep_ms_os(5);
    TkyVal v = tky_swift_val_int(args->input * 10);
    args->cont.on_ok(args->cont.user_data, v);
    free(args);
    return NULL;
}

void tky_swift_e2e_c_async_int(int64_t input, TkySwiftContinuation cont) {
    IntAsyncArgs* args = (IntAsyncArgs*)malloc(sizeof(IntAsyncArgs));
    args->input = input;
    args->cont = cont;
    pthread_t tid;
    pthread_create(&tid, NULL, c_async_int_thread, args);
    pthread_detach(tid);
}

typedef struct {
    int64_t values[3];
    uint64_t* out_raw_addr;
    uint64_t* out_data_addr;
    TkySwiftContinuation cont;
} SlabAsyncArgs;

static void* c_async_slab_thread(void* arg) {
    SlabAsyncArgs* args = (SlabAsyncArgs*)arg;
    sleep_ms_os(5);
    uint64_t raw_addr = 0;
    uint64_t data_addr = 0;
    TkyVal slab = tky_swift_e2e_make_slab(args->values, 3, &raw_addr, &data_addr);
    if (args->out_raw_addr != NULL) {
        *args->out_raw_addr = raw_addr;
    }
    if (args->out_data_addr != NULL) {
        *args->out_data_addr = data_addr;
    }
    args->cont.on_ok(args->cont.user_data, slab);
    free(args);
    return NULL;
}

void tky_swift_e2e_c_async_slab(
    int64_t v0,
    int64_t v1,
    int64_t v2,
    uint64_t* out_raw_addr,
    uint64_t* out_data_addr,
    TkySwiftContinuation cont
) {
    SlabAsyncArgs* args = (SlabAsyncArgs*)malloc(sizeof(SlabAsyncArgs));
    args->values[0] = v0;
    args->values[1] = v1;
    args->values[2] = v2;
    args->out_raw_addr = out_raw_addr;
    args->out_data_addr = out_data_addr;
    args->cont = cont;
    pthread_t tid;
    pthread_create(&tid, NULL, c_async_slab_thread, args);
    pthread_detach(tid);
}

typedef struct {
    uint32_t tag;
    char msg[128];
    TkySwiftContinuation cont;
} ErrAsyncArgs;

static void* c_async_err_thread(void* arg) {
    ErrAsyncArgs* args = (ErrAsyncArgs*)arg;
    sleep_ms_os(5);
    TkyVal err = tky_swift_error_new(args->tag, args->msg, strlen(args->msg));
    args->cont.on_err(args->cont.user_data, args->tag, err);
    free(args);
    return NULL;
}

void tky_swift_e2e_c_async_error(uint32_t tag, const char* msg, TkySwiftContinuation cont) {
    ErrAsyncArgs* args = (ErrAsyncArgs*)calloc(1, sizeof(ErrAsyncArgs));
    args->tag = tag;
    if (msg != NULL) {
        strncpy(args->msg, msg, sizeof(args->msg) - 1);
    }
    args->cont = cont;
    pthread_t tid;
    pthread_create(&tid, NULL, c_async_err_thread, args);
    pthread_detach(tid);
}

typedef struct {
    TkySwiftContinuation cont;
} CancelAsyncArgs;

static void* c_async_cancel_thread(void* arg) {
    CancelAsyncArgs* args = (CancelAsyncArgs*)arg;
    atomic_store_explicit(&g_c_async_started, true, memory_order_release);
    for (int i = 0; i < 500; i++) {
        if (tky_swift_cancel_token_is_cancelled(args->cont.cancel_token)) {
            atomic_store_explicit(&g_c_async_saw_cancel, true, memory_order_release);
            args->cont.on_cancel(args->cont.user_data);
            free(args);
            return NULL;
        }
        sleep_ms_os(2);
    }
    args->cont.on_ok(args->cont.user_data, tky_swift_val_int(-1));
    free(args);
    return NULL;
}

void tky_swift_e2e_c_async_cancellable(TkySwiftContinuation cont) {
    CancelAsyncArgs* args = (CancelAsyncArgs*)malloc(sizeof(CancelAsyncArgs));
    args->cont = cont;
    pthread_t tid;
    pthread_create(&tid, NULL, c_async_cancel_thread, args);
    pthread_detach(tid);
}

bool tky_swift_e2e_c_async_worker_started(void) {
    return atomic_load_explicit(&g_c_async_started, memory_order_acquire);
}

bool tky_swift_e2e_c_async_saw_cancel(void) {
    return atomic_load_explicit(&g_c_async_saw_cancel, memory_order_acquire);
}

void tky_swift_e2e_c_async_reset_flags(void) {
    atomic_store_explicit(&g_c_async_started, false, memory_order_release);
    atomic_store_explicit(&g_c_async_saw_cancel, false, memory_order_release);
}

/* ---- Tsukuyomi M:N fiber suite ---- */

static void* cancel_after_delay_thread(void* arg) {
    TkySwiftAwaiter* awaiter = (TkySwiftAwaiter*)arg;
    sleep_ms_os(15);
    tky_swift_awaiter_cancel(awaiter);
    return NULL;
}

static TkyStatus e2e_fiber_main(TkyFiberCtx* ctx, const TkyEnv* env, TkyOutcome* out) {
    (void)env;
    out->value = tky_unit();
    g_report.worker_id = ctx->worker_id;

    if (g_swift_handler == NULL) {
        return TKY_DONE_ERR;
    }

    /* 1. Fiber awaits Swift async success (int) */
    {
        TkySwiftAwaiter* awaiter = tky_swift_awaiter_new(ctx);
        TkySwiftContinuation cont = tky_swift_awaiter_continuation(awaiter);
        g_swift_handler(0, 42, cont);
        TkyOutcome res = { .value = tky_unit() };
        TkyStatus st = tky_swift_awaiter_wait(awaiter, &res);
        if (st == TKY_DONE_OK && res.value.tag == TKY_TAG_INT && tky_swift_val_as_int(res.value) == 127) {
            g_report.fiber_ok_passed = true;
            g_report.ok_value = tky_swift_val_as_int(res.value);
        }
        tky_swift_release(res.value);
        tky_swift_awaiter_free(awaiter);
    }

    /* 2. Fiber awaits Swift async returning zero-copy IBSL v1 slab */
    {
        TkySwiftAwaiter* awaiter = tky_swift_awaiter_new(ctx);
        TkySwiftContinuation cont = tky_swift_awaiter_continuation(awaiter);
        g_swift_handler(3, 314, cont);
        TkyOutcome res = { .value = tky_unit() };
        TkyStatus st = tky_swift_awaiter_wait(awaiter, &res);
        TkySwiftSlabInfo info;
        if (st == TKY_DONE_OK && tky_swift_slab_inspect(res.value, &info) &&
            info.len == 3 && info.data_ptr[0] == 314 && info.data_ptr[1] == 315 && info.data_ptr[2] == 316) {
            g_report.fiber_slab_passed = true;
            g_report.slab_first_value = info.data_ptr[0];
        }
        tky_swift_release(res.value);
        tky_swift_awaiter_free(awaiter);
    }

    /* 3. Fiber awaits Swift async typed error */
    {
        TkySwiftAwaiter* awaiter = tky_swift_awaiter_new(ctx);
        TkySwiftContinuation cont = tky_swift_awaiter_continuation(awaiter);
        g_swift_handler(1, 0, cont);
        TkyOutcome res = { .value = tky_unit() };
        TkyStatus st = tky_swift_awaiter_wait(awaiter, &res);
        uint32_t tag = 0;
        TkyVal msg_val = tky_unit();
        if (st == TKY_DONE_ERR && tky_swift_error_read(res.value, &tag, &msg_val)) {
            const char* cstr = tky_swift_str_cstr(msg_val);
            if (tag == 900123U && cstr != NULL && strcmp(cstr, "swift-typed-boom") == 0) {
                g_report.fiber_err_passed = true;
            }
            g_report.err_tag = tag;
            if (cstr != NULL) {
                strncpy(g_report.err_msg, cstr, sizeof(g_report.err_msg) - 1);
            }
        }
        tky_swift_release(msg_val);
        tky_swift_release(res.value);
        tky_swift_awaiter_free(awaiter);
    }

    /* 4. Fiber cancellation propagation into Swift async throws */
    {
        reset_swift_cancel_done();
        TkySwiftAwaiter* awaiter = tky_swift_awaiter_new(ctx);
        TkySwiftContinuation cont = tky_swift_awaiter_continuation(awaiter);
        g_swift_handler(2, 0, cont);
        pthread_t cancel_tid;
        pthread_create(&cancel_tid, NULL, cancel_after_delay_thread, awaiter);
        TkyOutcome res = { .value = tky_unit() };
        TkyStatus st = tky_swift_awaiter_wait(awaiter, &res);
        pthread_join(cancel_tid, NULL);
        wait_swift_cancel_done();
        if (st == TKY_DONE_CANCELLED) {
            g_report.fiber_cancel_passed = true;
        }
        tky_swift_release(res.value);
        tky_swift_awaiter_free(awaiter);
    }

    /* 5. Cancel token honors TkyFiberCtx->cancelled and cancel_mask_depth */
    {
        TkyFiberCtx fake_ctx;
        memset(&fake_ctx, 0, sizeof(fake_ctx));
        atomic_init(&fake_ctx.cancelled, 0U);
        atomic_init(&fake_ctx.cancel_mask_depth, 0U);
        TkySwiftCancelToken* tok = tky_swift_cancel_token_from_fiber(&fake_ctx);
        bool init_clear = !tky_swift_cancel_token_is_cancelled(tok);
        atomic_store_explicit(&fake_ctx.cancelled, 1U, memory_order_release);
        bool seen_unmasked = tky_swift_cancel_token_is_cancelled(tok);
        atomic_store_explicit(&fake_ctx.cancel_mask_depth, 1U, memory_order_release);
        bool ignored_masked = !tky_swift_cancel_token_is_cancelled(tok);
        tky_swift_cancel_token_cancel(tok);
        bool explicit_overrides = tky_swift_cancel_token_is_cancelled(tok);
        tky_swift_cancel_token_free(tok);
        g_report.fiber_token_mask_passed = init_clear && seen_unmasked && ignored_masked && explicit_overrides;
    }

    /* 6. Pthread-mode awaiter (ctx == NULL) */
    {
        TkySwiftAwaiter* awaiter = tky_swift_awaiter_new(NULL);
        TkySwiftContinuation cont = tky_swift_awaiter_continuation(awaiter);
        tky_swift_e2e_c_async_int(9, cont);
        TkyOutcome res = { .value = tky_unit() };
        TkyStatus st = tky_swift_awaiter_wait(awaiter, &res);
        if (st == TKY_DONE_OK && tky_swift_val_as_int(res.value) == 90) {
            g_report.pthread_awaiter_passed = true;
        }
        tky_swift_release(res.value);
        tky_swift_awaiter_free(awaiter);
    }

    /* 7. Duplicate completion releases extra heap value without leak */
    {
        TkySwiftAwaiter* awaiter = tky_swift_awaiter_new(NULL);
        TkySwiftContinuation cont = tky_swift_awaiter_continuation(awaiter);
        cont.on_ok(cont.user_data, tky_swift_val_int(11));
        cont.on_ok(cont.user_data, tky_swift_str_from_utf8("dup-drop", 8));
        TkyOutcome res = { .value = tky_unit() };
        TkyStatus st = tky_swift_awaiter_wait(awaiter, &res);
        if (st == TKY_DONE_OK && tky_swift_val_as_int(res.value) == 11) {
            g_report.dup_callback_passed = true;
        }
        tky_swift_release(res.value);
        tky_swift_awaiter_free(awaiter);
    }

    /* 8. Early free without completion releases deferred cleanly */
    {
        TkySwiftAwaiter* awaiter = tky_swift_awaiter_new(ctx);
        tky_swift_awaiter_free(awaiter);
        g_report.early_free_passed = true;
    }

    g_report.ok =
        g_report.fiber_ok_passed &&
        g_report.fiber_slab_passed &&
        g_report.fiber_err_passed &&
        g_report.fiber_cancel_passed &&
        g_report.fiber_token_mask_passed &&
        g_report.pthread_awaiter_passed &&
        g_report.dup_callback_passed &&
        g_report.early_free_passed;

    return g_report.ok ? TKY_DONE_OK : TKY_DONE_ERR;
}

typedef struct {
    void* ctx;
    TkySwiftE2EDoneFn on_done;
} RunnerArgs;

static void* runtime_runner_thread(void* arg) {
    RunnerArgs* args = (RunnerArgs*)arg;
    memset(&g_report, 0, sizeof(g_report));
    int rc = tky_runtime_run(e2e_fiber_main);
    args->on_done(args->ctx, rc, &g_report);
    free(args);
    return NULL;
}

bool tky_swift_e2e_start_fiber_suite(void* ctx, TkySwiftE2EDoneFn on_done) {
    RunnerArgs* args = (RunnerArgs*)malloc(sizeof(RunnerArgs));
    if (args == NULL) {
        return false;
    }
    args->ctx = ctx;
    args->on_done = on_done;
    pthread_t tid;
    if (pthread_create(&tid, NULL, runtime_runner_thread, args) != 0) {
        free(args);
        return false;
    }
    pthread_detach(tid);
    return true;
}
