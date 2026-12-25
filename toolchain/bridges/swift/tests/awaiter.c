#include "tky_swift_bridge.h"
#include <assert.h>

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
}
