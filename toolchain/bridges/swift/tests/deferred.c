#include "tky_swift_bridge.h"
#include <assert.h>
#include <pthread.h>

static void *publish(void *arg) {
    TkySwiftContinuation *c = arg;
    c->on_ok(c->user_data, tky_int(42));
    return NULL;
}

static TkyStatus run(TkyFiberCtx *ctx, const TkyEnv *env, TkyOutcome *out) {
    (void)env;
    out->value = tky_unit();
    assert(ctx && ctx->fiber);
    for (unsigned i = 0; i < 128; ++i) {
        TkySwiftAwaiter *a = tky_swift_awaiter_new(ctx);
        assert(a);
        TkySwiftContinuation c = tky_swift_awaiter_continuation(a);
        pthread_t thread;
        assert(pthread_create(&thread, NULL, publish, &c) == 0);
        if (i & 1) tky_swift_awaiter_cancel(a);
        TkyOutcome result;
        TkyStatus status = tky_swift_awaiter_wait(a, &result);
        if (status == TKY_DONE_OK) assert(result.value.i64 == 42);
        else assert((i & 1) && status == TKY_DONE_CANCELLED);
        tky_release(result.value);
        tky_swift_awaiter_free(a);
        assert(pthread_join(thread, NULL) == 0);
    }
    TkySwiftAwaiter *a = tky_swift_awaiter_new(ctx);
    TkySwiftContinuation c = tky_swift_awaiter_continuation(a);
    atomic_store(&ctx->cancelled, 1);
    assert(tky_swift_awaiter_wait(a, NULL) == TKY_DONE_CANCELLED);
    atomic_store(&ctx->cancelled, 0);
    assert(tky_swift_cancel_token_is_cancelled(c.cancel_token));
    tky_swift_awaiter_free(a);
    c.on_cancel(c.user_data);
    return TKY_DONE_OK;
}

int main(void) {
    return tky_runtime_run(run);
}
