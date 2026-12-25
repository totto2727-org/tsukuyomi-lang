#include "tky_swift_bridge.h"
#include <assert.h>
#include <pthread.h>

static void *finish(void *data) {
    TkySwiftContinuation *c = data;
    c->on_ok(c->user_data, tky_int(42));
    return NULL;
}

int main(void) {
    int64_t baseline = tky_live_allocations();
    for (int i = 0; i < 3; ++i) {
        TkySwiftAwaiter* waiter = tky_swift_awaiter_new(NULL);
        TkySwiftContinuation task = tky_swift_awaiter_continuation(waiter);
        tky_swift_awaiter_cancel(waiter);
        TkyOutcome out;
        assert(tky_swift_awaiter_wait(waiter, &out) == TKY_DONE_CANCELLED);
        tky_swift_awaiter_free(waiter);
        assert(tky_swift_cancel_token_is_cancelled(task.cancel_token));
        if (i == 0) task.on_cancel(task.user_data);
        if (i == 1) task.on_ok(task.user_data, tky_str_from_cstr("late"));
        if (i == 2) task.on_err(task.user_data, 1, tky_str_from_cstr("late"));
        assert(tky_live_allocations() == baseline);
    }
    for (int i = 0; i < 256; ++i) {
        TkySwiftAwaiter *a = tky_swift_awaiter_new(NULL);
        TkySwiftContinuation c = tky_swift_awaiter_continuation(a);
        pthread_t callback;
        assert(pthread_create(&callback, NULL, finish, &c) == 0);
        if (i % 2) tky_swift_awaiter_cancel(a);
        TkyOutcome out;
        TkyStatus st = tky_swift_awaiter_wait(a, &out);
        if (st == TKY_DONE_OK) assert(out.value.i64 == 42);
        else assert(i % 2 && st == TKY_DONE_CANCELLED);
        tky_release(out.value);
        assert(tky_swift_awaiter_wait(a, NULL) == TKY_DONE_CANCELLED);
        tky_swift_awaiter_free(a);
        assert(pthread_join(callback, NULL) == 0);
        assert(tky_live_allocations() == baseline);
    }
}
