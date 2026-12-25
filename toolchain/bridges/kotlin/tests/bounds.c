#include "tky_jni_bridge.h"
#include <assert.h>

#define N(name, ...) Java_dev_tsukuyomi_bridge_TkyNative_native##name(NULL, NULL, __VA_ARGS__)

int main(void) {
    int64_t live = tky_live_allocations();
    assert(!N(SlabAlloc, -1));
    assert(!N(SlabFromLongArray, NULL));
    N(SlabRetain, 0);
    N(SlabRelease, 0);
    assert(!N(SlabRc, 0));
    assert(!N(SlabLength, 0));
    assert(!N(SlabDataAddress, 0));
    assert(!N(SlabDirectBuffer, 0));
    assert(!N(SlabHeaderDirectBuffer, 0));
    assert(!N(SlabGetElement, 0, 0));
    N(SlabSetElement, 0, 0, 1);
    jlong slab = N(SlabAlloc, 1);
    assert(slab);
    N(SlabSetElement, slab, 0, 42);
    assert(N(SlabGetElement, slab, 0) == 42);
    for (int i = -1; i <= 1; i += 2) {
        N(SlabSetElement, slab, i, 0);
        assert(!N(SlabGetElement, slab, i));
    }
    N(CancelTokenCancel, 0);
    N(CancelTokenFree, 0);
    assert(!N(CancelTokenIsCancelled, 0));
    assert(!N(IsContinuationCancelled, 0));
    N(CompleteContinuationOkInt, 0, 1);
    N(CompleteContinuationOkString, 0, NULL);
    N(CompleteContinuationOkSlab, 0, 0);
    N(CompleteContinuationErr, 0, 1, NULL);
    N(CompleteContinuationCancel, 0);
    for (int i = 0; i < 6; ++i) {
        TkyJniAwaiter *a = tky_jni_awaiter_new(NULL);
        TkyJniContinuation c = tky_jni_awaiter_continuation(a);
        jlong h = (jlong)(uintptr_t)tky_jni_cont_handle_new(c);
        assert(h && !N(IsContinuationCancelled, h));
        switch (i) {
        case 0: N(CompleteContinuationOkInt, h, 7); break;
        case 1: N(CompleteContinuationOkString, h, NULL); break;
        case 2: N(CompleteContinuationOkSlab, h, slab); break;
        case 3: N(CompleteContinuationOkSlab, h, 0); break;
        case 4: N(CompleteContinuationErr, h, 2, NULL); break;
        case 5: N(CompleteContinuationCancel, h); break;
        }
        TkyOutcome out;
        assert(tky_jni_awaiter_wait(a, &out) ==
               (i < 3 ? TKY_DONE_OK : i == 5 ? TKY_DONE_CANCELLED : TKY_DONE_ERR));
        tky_release(out.value);
        tky_jni_awaiter_free(a);
    }
    TkyJniContinuation empty = {0};
    N(CompleteContinuationOkString, (jlong)(uintptr_t)tky_jni_cont_handle_new(empty), NULL);
    N(CompleteContinuationOkSlab, (jlong)(uintptr_t)tky_jni_cont_handle_new(empty), slab);
    N(CompleteContinuationErr, (jlong)(uintptr_t)tky_jni_cont_handle_new(empty), 1, NULL);
    N(CompleteContinuationCancel, (jlong)(uintptr_t)tky_jni_cont_handle_new(empty));
    jlong token = Java_dev_tsukuyomi_bridge_TkyNative_nativeCancelTokenNew(NULL, NULL);
    N(CancelTokenCancel, token);
    assert(N(CancelTokenIsCancelled, token));
    N(CancelTokenFree, token);
    N(SlabRelease, slab);
    tky_jni_cont_handle_free(NULL);
    tky_jni_cancel_token_retain(NULL);
    tky_jni_cancel_token_detach_fiber(NULL);
    assert(!tky_jni_awaiter_continuation(NULL).user_data);
    assert(!tky_jni_attach_callback(NULL, NULL, NULL).user_data);
    assert(tky_live_allocations() == live);
}
