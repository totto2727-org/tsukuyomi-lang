#define _POSIX_C_SOURCE 200809L

#include "tky_swift_bridge.h"

#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

/* ---- Perceus RC & Allocation Tracking ---- */

TkyVal tky_swift_retain(TkyVal v) {
    return tky_retain(v);
}

void tky_swift_release(TkyVal v) {
    tky_release(v);
}

bool tky_swift_is_unique(TkyVal v) {
    return tky_is_unique(v);
}

int64_t tky_swift_live_allocations(void) {
    return tky_live_allocations();
}

uint64_t tky_swift_slab_rc(TkyVal slab_val) {
    if (slab_val.tag == TKY_TAG_OBJ && slab_val.obj != NULL && slab_val.obj->kind == TKY_OBJ_SLAB) {
        return atomic_load_explicit(&slab_val.obj->rc, memory_order_acquire);
    }
    return 0;
}

/* ---- Values / Strings / Errors ---- */

TkyVal tky_swift_val_unit(void) {
    return tky_unit();
}

TkyVal tky_swift_val_int(int64_t x) {
    return tky_int(x);
}

TkyVal tky_swift_val_bool(bool b) {
    return tky_bool(b);
}

int64_t tky_swift_val_as_int(TkyVal v) {
    if (v.tag == TKY_TAG_INT) {
        return v.i64;
    }
    return 0;
}

bool tky_swift_val_as_bool(TkyVal v) {
    if (v.tag == TKY_TAG_BOOL) {
        return v.b;
    }
    return false;
}

TkyVal tky_swift_str_from_utf8(const char* data, size_t len) {
    if (data == NULL || len == 0) {
        return tky_str_new("", 0);
    }
    return tky_str_new(data, len);
}

const char* tky_swift_str_cstr(TkyVal v) {
    return tky_str_cstr(v);
}

size_t tky_swift_str_len(TkyVal v) {
    return tky_str_len(v);
}

TkyVal tky_swift_error_new(uint32_t tag, const char* msg, size_t len) {
    TkyVal msg_val = tky_swift_str_from_utf8(msg, len);
    TkyVal err = tky_box_new(TKY_OBJ_ERROR, tag, 1, &msg_val);
    tky_release(msg_val);
    return err;
}

bool tky_swift_error_read(TkyVal err_val, uint32_t* out_tag, TkyVal* out_msg_val) {
    if (out_tag != NULL) {
        *out_tag = 0;
    }
    if (out_msg_val != NULL) {
        *out_msg_val = tky_unit();
    }
    if (err_val.tag != TKY_TAG_OBJ || err_val.obj == NULL || err_val.obj->kind != TKY_OBJ_ERROR) {
        return false;
    }
    if (out_tag != NULL) {
        *out_tag = tky_box_tag(err_val);
    }
    if (out_msg_val != NULL && tky_box_len(err_val) >= 1) {
        *out_msg_val = tky_box_get(err_val, 0);
    }
    return true;
}

/* ---- Zero-Copy IBSL v1 Slab ---- */

TkyVal tky_swift_slab_alloc(uint64_t len) {
    return tky_slab_from_i64_slice(NULL, len);
}

TkyVal tky_swift_slab_from_i64(const int64_t* data, uint64_t len) {
    return tky_slab_from_i64_slice(data, len);
}

bool tky_swift_slab_inspect(TkyVal slab_val, TkySwiftSlabInfo* out_info) {
    if (out_info == NULL) {
        return false;
    }
    memset(out_info, 0, sizeof(*out_info));

    if (slab_val.tag != TKY_TAG_OBJ || slab_val.obj == NULL || slab_val.obj->kind != TKY_OBJ_SLAB) {
        return false;
    }

    TkySlab* slab = (TkySlab*)slab_val.obj;
    uintptr_t raw_addr = (uintptr_t)slab;
    if ((raw_addr % 64U) != 0U) {
        return false;
    }
    if (memcmp(slab->magic, "IBSL", 4) != 0) {
        return false;
    }
    if (slab->version != 1U || slab->elem_size != sizeof(int64_t)) {
        return false;
    }
    if (slab->len > UINT64_MAX / sizeof(int64_t)) {
        return false;
    }

    uint64_t byte_len = slab->len * sizeof(int64_t);
    uintptr_t data_addr = (uintptr_t)&slab->data[0];

    out_info->valid = true;
    out_info->raw_base = (uint8_t*)slab;
    out_info->data_ptr = &slab->data[0];
    out_info->len = slab->len;
    out_info->byte_len = byte_len;
    out_info->elem_size = slab->elem_size;
    out_info->version = slab->version;
    out_info->raw_addr = (uint64_t)raw_addr;
    out_info->data_addr = (uint64_t)data_addr;
    return true;
}

/* ---- Bidirectional Continuation & Cancellation C-ABI ---- */

struct TkySwiftCancelToken {
    _Atomic bool cancelled;
    pthread_mutex_t mu;
    TkyFiberCtx* fiber_ctx;
};

static TkySwiftCancelToken* tky_swift_cancel_token_init(TkyFiberCtx* ctx) {
    TkySwiftCancelToken* token = (TkySwiftCancelToken*)calloc(1, sizeof(TkySwiftCancelToken));
    if (token == NULL) {
        return NULL;
    }
    atomic_init(&token->cancelled, false);
    if (pthread_mutex_init(&token->mu, NULL) != 0) {
        free(token);
        return NULL;
    }
    token->fiber_ctx = ctx;
    return token;
}

static void tky_swift_cancel_token_detach_fiber(TkySwiftCancelToken* token, bool mark_cancelled) {
    if (token == NULL) {
        return;
    }
    if (mark_cancelled) {
        atomic_store_explicit(&token->cancelled, true, memory_order_release);
    }
    pthread_mutex_lock(&token->mu);
    token->fiber_ctx = NULL;
    pthread_mutex_unlock(&token->mu);
}

TkySwiftCancelToken* tky_swift_cancel_token_new(void) {
    return tky_swift_cancel_token_init(NULL);
}

TkySwiftCancelToken* tky_swift_cancel_token_from_fiber(TkyFiberCtx* ctx) {
    return tky_swift_cancel_token_init(ctx);
}

void tky_swift_cancel_token_cancel(TkySwiftCancelToken* token) {
    if (token == NULL) {
        return;
    }
    atomic_store_explicit(&token->cancelled, true, memory_order_release);
}

bool tky_swift_cancel_token_is_cancelled(const TkySwiftCancelToken* token) {
    if (token == NULL) {
        return false;
    }
    if (atomic_load_explicit(&token->cancelled, memory_order_acquire)) {
        return true;
    }
    TkySwiftCancelToken* mutable_token = (TkySwiftCancelToken*)token;
    pthread_mutex_lock(&mutable_token->mu);
    TkyFiberCtx* ctx = mutable_token->fiber_ctx;
    bool fiber_cancelled = false;
    if (ctx != NULL) {
        uint32_t mask_depth = atomic_load_explicit(&ctx->cancel_mask_depth, memory_order_acquire);
        uint32_t cancelled = atomic_load_explicit(&ctx->cancelled, memory_order_acquire);
        fiber_cancelled = (mask_depth == 0U && cancelled != 0U);
    }
    pthread_mutex_unlock(&mutable_token->mu);
    return fiber_cancelled;
}

void tky_swift_cancel_token_free(TkySwiftCancelToken* token) {
    if (token == NULL) {
        return;
    }
    pthread_mutex_destroy(&token->mu);
    free(token);
}

struct TkySwiftAwaiter {
    TkyFiberCtx* fiber_ctx;
    bool use_deferred;
    TkyVal deferred;
    TkySwiftCancelToken* cancel_token;

    // The waiter and the one-shot continuation can finish in either order.
    _Atomic unsigned refs;
    _Atomic bool callback_pending;
    _Atomic bool completed;

    pthread_mutex_t mu;
    pthread_cond_t cv;
    bool has_result;
    bool consumed;
    TkyStatus status;
    uint32_t error_tag;
    TkyVal result_val;
};

static void tky_swift_awaiter_finish(
    TkySwiftAwaiter* awaiter,
    TkyStatus status,
    uint32_t error_tag,
    TkyVal value
) {
    if (awaiter == NULL) {
        tky_release(value);
        return;
    }
    if (atomic_exchange_explicit(&awaiter->completed, true, memory_order_acq_rel)) {
        tky_release(value);
        return;
    }

    pthread_mutex_lock(&awaiter->mu);
    awaiter->status = status;
    awaiter->error_tag = error_tag;
    awaiter->result_val = value;
    awaiter->has_result = true;
    bool use_deferred = awaiter->use_deferred;
    TkyVal deferred = awaiter->deferred;
    pthread_mutex_unlock(&awaiter->mu);

    if (use_deferred) {
        (void)tky_deferred_succeed(deferred, tky_unit());
    } else {
        pthread_mutex_lock(&awaiter->mu);
        pthread_cond_broadcast(&awaiter->cv);
        pthread_mutex_unlock(&awaiter->mu);
    }
}

static void tky_swift_awaiter_release(TkySwiftAwaiter* awaiter);

static void tky_swift_awaiter_callback_done(TkySwiftAwaiter* awaiter) {
    if (awaiter != NULL && atomic_exchange(&awaiter->callback_pending, false)) {
        tky_swift_awaiter_release(awaiter);
    }
}

static void tky_swift_awaiter_on_ok(void* user_data, TkyVal value) {
    tky_swift_awaiter_finish((TkySwiftAwaiter*)user_data, TKY_DONE_OK, 0U, value);
    tky_swift_awaiter_callback_done(user_data);
}

static void tky_swift_awaiter_on_err(void* user_data, uint32_t error_tag, TkyVal error_val) {
    tky_swift_awaiter_finish((TkySwiftAwaiter*)user_data, TKY_DONE_ERR, error_tag, error_val);
    tky_swift_awaiter_callback_done(user_data);
}

static void tky_swift_awaiter_on_cancel(void* user_data) {
    tky_swift_awaiter_finish((TkySwiftAwaiter*)user_data, TKY_DONE_CANCELLED, 0U, tky_unit());
    tky_swift_awaiter_callback_done(user_data);
}

TkySwiftAwaiter* tky_swift_awaiter_new(TkyFiberCtx* ctx) {
    TkySwiftAwaiter* awaiter = (TkySwiftAwaiter*)calloc(1, sizeof(TkySwiftAwaiter));
    if (awaiter == NULL) {
        return NULL;
    }
    awaiter->cancel_token = tky_swift_cancel_token_init(ctx);
    if (awaiter->cancel_token == NULL) {
        free(awaiter);
        return NULL;
    }
    if (pthread_mutex_init(&awaiter->mu, NULL) != 0) {
        tky_swift_cancel_token_free(awaiter->cancel_token);
        free(awaiter);
        return NULL;
    }
    if (pthread_cond_init(&awaiter->cv, NULL) != 0) {
        pthread_mutex_destroy(&awaiter->mu);
        tky_swift_cancel_token_free(awaiter->cancel_token);
        free(awaiter);
        return NULL;
    }

    atomic_init(&awaiter->refs, 1);
    atomic_init(&awaiter->callback_pending, false);
    atomic_init(&awaiter->completed, false);
    awaiter->fiber_ctx = ctx;
    awaiter->use_deferred = (ctx != NULL && ctx->fiber != NULL);
    awaiter->deferred = awaiter->use_deferred ? tky_deferred_make() : tky_unit();
    awaiter->has_result = false;
    awaiter->consumed = false;
    awaiter->status = TKY_DONE_CANCELLED;
    awaiter->error_tag = 0U;
    awaiter->result_val = tky_unit();
    return awaiter;
}

TkySwiftContinuation tky_swift_awaiter_continuation(TkySwiftAwaiter* awaiter) {
    TkySwiftContinuation cont;
    if (awaiter != NULL && !atomic_exchange(&awaiter->callback_pending, true)) {
        atomic_fetch_add_explicit(&awaiter->refs, 1, memory_order_relaxed);
    }
    cont.user_data = awaiter;
    cont.on_ok = tky_swift_awaiter_on_ok;
    cont.on_err = tky_swift_awaiter_on_err;
    cont.on_cancel = tky_swift_awaiter_on_cancel;
    cont.cancel_token = (awaiter != NULL) ? awaiter->cancel_token : NULL;
    return cont;
}

TkyStatus tky_swift_awaiter_wait(TkySwiftAwaiter* awaiter, TkyOutcome* out) {
    if (out != NULL) {
        out->value = tky_unit();
    }
    if (awaiter == NULL) {
        return TKY_DONE_CANCELLED;
    }

    if (awaiter->use_deferred) {
        TkyOutcome wake_out;
        wake_out.value = tky_unit();
        TkyStatus wait_status = tky_deferred_await(awaiter->fiber_ctx, awaiter->deferred, &wake_out);
        tky_release(wake_out.value);
        if (wait_status == TKY_DONE_CANCELLED) {
            tky_swift_cancel_token_detach_fiber(awaiter->cancel_token, true);
            tky_swift_awaiter_finish(awaiter, TKY_DONE_CANCELLED, 0U, tky_unit());
            return TKY_DONE_CANCELLED;
        }
    } else {
        pthread_mutex_lock(&awaiter->mu);
        while (!awaiter->has_result) {
            pthread_cond_wait(&awaiter->cv, &awaiter->mu);
        }
        pthread_mutex_unlock(&awaiter->mu);
    }

    tky_swift_cancel_token_detach_fiber(awaiter->cancel_token, false);

    pthread_mutex_lock(&awaiter->mu);
    if (!awaiter->has_result || awaiter->consumed) {
        pthread_mutex_unlock(&awaiter->mu);
        return TKY_DONE_CANCELLED;
    }
    TkyStatus status = awaiter->status;
    TkyVal result_val = awaiter->result_val;
    awaiter->result_val = tky_unit();
    awaiter->consumed = true;
    pthread_mutex_unlock(&awaiter->mu);

    if (out != NULL) {
        out->value = result_val;
    } else {
        tky_release(result_val);
    }
    return status;
}

void tky_swift_awaiter_cancel(TkySwiftAwaiter* awaiter) {
    if (awaiter == NULL) {
        return;
    }
    tky_swift_cancel_token_cancel(awaiter->cancel_token);
    tky_swift_awaiter_finish(awaiter, TKY_DONE_CANCELLED, 0U, tky_unit());
}

void tky_swift_awaiter_free(TkySwiftAwaiter* awaiter) {
    if (awaiter == NULL) {
        return;
    }
    tky_swift_cancel_token_detach_fiber(awaiter->cancel_token, true);
    tky_swift_awaiter_release(awaiter);
}

static void tky_swift_awaiter_release(TkySwiftAwaiter* awaiter) {
    if (awaiter == NULL || atomic_fetch_sub_explicit(&awaiter->refs, 1, memory_order_acq_rel) != 1) {
        return;
    }

    pthread_mutex_lock(&awaiter->mu);
    TkyVal unconsumed = awaiter->result_val;
    awaiter->result_val = tky_unit();
    awaiter->consumed = true;
    TkyVal deferred = awaiter->deferred;
    awaiter->deferred = tky_unit();
    awaiter->use_deferred = false;
    pthread_mutex_unlock(&awaiter->mu);

    tky_release(unconsumed);
    tky_release(deferred);

    tky_swift_cancel_token_free(awaiter->cancel_token);
    pthread_cond_destroy(&awaiter->cv);
    pthread_mutex_destroy(&awaiter->mu);
    free(awaiter);
}
