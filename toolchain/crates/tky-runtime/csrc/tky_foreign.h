#pragma once
#include "tky_rt.h"
#include "tky_ibsl.h"
#include <pthread.h>
#include <stdlib.h>

// The caller must hold a live runtime reference throughout the borrow.
static inline TkySlab *tky_foreign_slab(void *ptr) {
    if (!ptr || (uintptr_t)ptr % 64) return NULL;
    TkySlab *s = ptr;
    if (s->hdr.kind != TKY_OBJ_SLAB || !atomic_load_explicit(&s->hdr.rc, memory_order_acquire) ||
        (uintptr_t)s->data % 64 || !tky_ibsl_fields(s->magic, s->version, s->len, s->elem_size))
        return NULL;
    return s;
}

typedef struct TkyForeignCancelToken TkyForeignCancelToken;
typedef struct TkyForeignAwaiter TkyForeignAwaiter;
struct TkyForeignCancelToken {
    _Atomic unsigned refs;
    _Atomic bool cancelled;
    pthread_mutex_t mu;
    TkyFiberCtx* fiber_ctx;
};

static inline TkyForeignCancelToken* tky_foreign_cancel_token_init(TkyFiberCtx* ctx) {
    TkyForeignCancelToken* token = (TkyForeignCancelToken*)calloc(1, sizeof(TkyForeignCancelToken));
    if (token == NULL) {
        return NULL;
    }
    atomic_init(&token->refs, 1);
    atomic_init(&token->cancelled, false);
    if (pthread_mutex_init(&token->mu, NULL) != 0) {
        free(token);
        return NULL;
    }
    token->fiber_ctx = ctx;
    return token;
}

static inline void tky_foreign_cancel_token_detach_fiber(TkyForeignCancelToken* token, bool mark_cancelled) {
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

static inline TkyForeignCancelToken* tky_foreign_cancel_token_new(void) {
    return tky_foreign_cancel_token_init(NULL);
}

static inline TkyForeignCancelToken* tky_foreign_cancel_token_from_fiber(TkyFiberCtx* ctx) {
    return tky_foreign_cancel_token_init(ctx);
}

static inline void tky_foreign_cancel_token_cancel(TkyForeignCancelToken* token) {
    if (token == NULL) {
        return;
    }
    atomic_store_explicit(&token->cancelled, true, memory_order_release);
}

static inline bool tky_foreign_cancel_token_is_cancelled(const TkyForeignCancelToken* token) {
    if (token == NULL) {
        return false;
    }
    if (atomic_load_explicit(&token->cancelled, memory_order_acquire)) {
        return true;
    }
    TkyForeignCancelToken* mutable_token = (TkyForeignCancelToken*)token;
    pthread_mutex_lock(&mutable_token->mu);
    if (atomic_load_explicit(&token->cancelled, memory_order_acquire)) {
        pthread_mutex_unlock(&mutable_token->mu);
        return true;
    }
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

static inline void tky_foreign_cancel_token_free(TkyForeignCancelToken* token) {
    if (token == NULL) {
        return;
    }
    if (atomic_fetch_sub(&token->refs, 1) != 1) return;
    pthread_mutex_destroy(&token->mu);
    free(token);
}

struct TkyForeignAwaiter {
    TkyFiberCtx* fiber_ctx;
    bool use_deferred;
    TkyVal deferred;
    TkyForeignCancelToken* cancel_token;

    // The waiter and the one-shot continuation can finish in either order.
    _Atomic unsigned refs;
    _Atomic bool callback_pending;

    pthread_mutex_t mu;
    pthread_cond_t cv;
    bool has_result;
    bool consumed;
    TkyStatus status;
    uint32_t error_tag;
    TkyVal result_val;
};

static inline void tky_foreign_awaiter_release(TkyForeignAwaiter* awaiter);

static inline void tky_foreign_awaiter_arm_callback(TkyForeignAwaiter* awaiter) {
    if (awaiter == NULL) {
        return;
    }
    if (!atomic_exchange_explicit(&awaiter->callback_pending, true, memory_order_acq_rel)) {
        atomic_fetch_add_explicit(&awaiter->refs, 1, memory_order_acq_rel);
    }
}

static inline void tky_foreign_awaiter_finish_impl(
    TkyForeignAwaiter* awaiter,
    TkyStatus status,
    uint32_t error_tag,
    TkyVal value,
    bool is_callback
) {
    if (awaiter == NULL) {
        tky_release(value);
        return;
    }
    // Keep the awaiter alive across mutex unlock, wakeup, and callback teardown.
    atomic_fetch_add_explicit(&awaiter->refs, 1, memory_order_acq_rel);
    pthread_mutex_lock(&awaiter->mu);
    if (awaiter->has_result) {
        pthread_mutex_unlock(&awaiter->mu);
        tky_release(value);
    } else {
        if (status == TKY_DONE_CANCELLED) tky_foreign_cancel_token_cancel(awaiter->cancel_token);
        tky_promote_shared_val(value);
        awaiter->status = status;
        awaiter->error_tag = error_tag;
        awaiter->result_val = value;
        awaiter->has_result = true;
        if (awaiter->use_deferred) {
            TkyVal deferred = tky_retain(awaiter->deferred);
            pthread_mutex_unlock(&awaiter->mu);
            (void)tky_deferred_succeed(deferred, tky_unit());
            tky_release(deferred);
        } else {
            pthread_cond_broadcast(&awaiter->cv);
            pthread_mutex_unlock(&awaiter->mu);
        }
    }
    if (is_callback && atomic_exchange_explicit(&awaiter->callback_pending, false, memory_order_acq_rel)) {
        tky_foreign_awaiter_release(awaiter);
    }
    tky_foreign_awaiter_release(awaiter);
}

static inline void tky_foreign_awaiter_finish(
    TkyForeignAwaiter* awaiter,
    TkyStatus status,
    uint32_t error_tag,
    TkyVal value
) {
    tky_foreign_awaiter_finish_impl(awaiter, status, error_tag, value, false);
}

static inline void tky_foreign_awaiter_callback_done(TkyForeignAwaiter* awaiter) {
    if (awaiter != NULL && atomic_exchange_explicit(&awaiter->callback_pending, false, memory_order_acq_rel)) {
        tky_foreign_awaiter_release(awaiter);
    }
}

static inline void tky_foreign_awaiter_on_ok(void* user_data, TkyVal value) {
    tky_foreign_awaiter_finish_impl((TkyForeignAwaiter*)user_data, TKY_DONE_OK, 0U, value, true);
}

static inline void tky_foreign_awaiter_on_err(void* user_data, uint32_t error_tag, TkyVal error_val) {
    tky_foreign_awaiter_finish_impl((TkyForeignAwaiter*)user_data, TKY_DONE_ERR, error_tag, error_val, true);
}

static inline void tky_foreign_awaiter_on_cancel(void* user_data) {
    tky_foreign_awaiter_finish_impl((TkyForeignAwaiter*)user_data, TKY_DONE_CANCELLED, 0U, tky_unit(), true);
}

static inline TkyForeignAwaiter* tky_foreign_awaiter_new(TkyFiberCtx* ctx) {
    TkyForeignAwaiter* awaiter = (TkyForeignAwaiter*)calloc(1, sizeof(TkyForeignAwaiter));
    if (awaiter == NULL) {
        return NULL;
    }
    awaiter->cancel_token = tky_foreign_cancel_token_init(ctx);
    if (awaiter->cancel_token == NULL) {
        free(awaiter);
        return NULL;
    }
    if (pthread_mutex_init(&awaiter->mu, NULL) != 0) {
        tky_foreign_cancel_token_free(awaiter->cancel_token);
        free(awaiter);
        return NULL;
    }
    if (pthread_cond_init(&awaiter->cv, NULL) != 0) {
        pthread_mutex_destroy(&awaiter->mu);
        tky_foreign_cancel_token_free(awaiter->cancel_token);
        free(awaiter);
        return NULL;
    }

    atomic_init(&awaiter->refs, 1);
    atomic_init(&awaiter->callback_pending, false);
    awaiter->fiber_ctx = ctx;
    awaiter->use_deferred = (ctx != NULL && ctx->fiber != NULL);
    awaiter->deferred = awaiter->use_deferred ? tky_deferred_make() : tky_unit();
    if (awaiter->use_deferred) {
        tky_promote_shared_val(awaiter->deferred);
    }
    awaiter->has_result = false;
    awaiter->consumed = false;
    awaiter->status = TKY_DONE_CANCELLED;
    awaiter->error_tag = 0U;
    awaiter->result_val = tky_unit();
    return awaiter;
}

static inline TkyStatus tky_foreign_awaiter_wait(TkyForeignAwaiter* awaiter, TkyOutcome* out) {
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
            tky_foreign_cancel_token_detach_fiber(awaiter->cancel_token, true);
            tky_foreign_awaiter_finish(awaiter, TKY_DONE_CANCELLED, 0U, tky_unit());
        }
    } else {
        pthread_mutex_lock(&awaiter->mu);
        while (!awaiter->has_result) {
            pthread_cond_wait(&awaiter->cv, &awaiter->mu);
        }
        pthread_mutex_unlock(&awaiter->mu);
    }

    tky_foreign_cancel_token_detach_fiber(awaiter->cancel_token, false);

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

static inline void tky_foreign_awaiter_cancel(TkyForeignAwaiter* awaiter) {
    if (awaiter == NULL) {
        return;
    }
    tky_foreign_cancel_token_cancel(awaiter->cancel_token);
    tky_foreign_awaiter_finish(awaiter, TKY_DONE_CANCELLED, 0U, tky_unit());
}

static inline void tky_foreign_awaiter_free(TkyForeignAwaiter* awaiter) {
    if (awaiter == NULL) {
        return;
    }
    tky_foreign_cancel_token_detach_fiber(awaiter->cancel_token, true);
    tky_foreign_awaiter_release(awaiter);
}

static inline void tky_foreign_awaiter_release(TkyForeignAwaiter* awaiter) {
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

    tky_foreign_cancel_token_free(awaiter->cancel_token);
    pthread_cond_destroy(&awaiter->cv);
    pthread_mutex_destroy(&awaiter->mu);
    free(awaiter);
}
