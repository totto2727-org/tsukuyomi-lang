#include "tky_swift_bridge.h"
#include "tky_jni_bridge.h"
#include "tky_go_bridge.h"
#include <assert.h>
#include <stdio.h>
#include <string.h>

static void replay(const char *trace, int winner, bool jni) {
    int64_t baseline = tky_live_allocations();
    TkySwiftAwaiter *a = jni ? tky_jni_awaiter_new(NULL) : tky_swift_awaiter_new(NULL);
    TkySwiftContinuation c;
    if (jni) {
        TkyJniContinuation j = tky_jni_awaiter_continuation(a);
        c = (TkySwiftContinuation){.user_data = j.user_data, .on_ok = j.on_ok,
            .on_err = j.on_err, .on_cancel = j.on_cancel, .cancel_token = j.cancel_token};
    } else {
        c = tky_swift_awaiter_continuation(a);
    }
    for (const char *p = trace; *p; ++p) {
        if (*p == 's') c.on_ok(a, tky_int(42));
        if (*p == 'f') c.on_err(a, 123, tky_str_from_cstr("failed"));
        if (*p == 'c') {
            if (jni) tky_jni_awaiter_cancel(a);
            else tky_swift_awaiter_cancel(a);
        }
        if (*p == 'w') {
            TkyOutcome out;
            TkyStatus st = jni ? tky_jni_awaiter_wait(a, &out) : tky_swift_awaiter_wait(a, &out);
            assert(st == winner - 1);
            if (winner == 1) assert(out.value.i64 == 42);
            if (winner == 2 && jni) assert(out.value.obj->tag == 123);
            tky_release(out.value);
        }
    }
    if (!strchr(trace, 'w')) {
        TkyStatus st = jni ? tky_jni_awaiter_wait(a, NULL) : tky_swift_awaiter_wait(a, NULL);
        assert(st == winner - 1);
    }
    if (jni) tky_jni_awaiter_free(a);
    else tky_swift_awaiter_free(a);
    if (!strpbrk(trace, "sf")) c.on_cancel(a);
    assert(tky_live_allocations() == baseline);
}

static void slabs(void) {
    int64_t x = -17;
    size_t size;
    uint8_t *bytes = tky_go_copy_slab(&x, 1, &size);
    TkyGoSlabView view;
    assert(bytes && tky_go_slab_inspect(bytes, size, &view));
    assert(view.len == 1 && view.data_ptr[0] == x);
    assert(!tky_go_slab_inspect(bytes, size - 1, &view));
    assert(!tky_go_slab_inspect(bytes, 63, &view));
    bytes[39] = 255;
    assert(!tky_go_slab_inspect(bytes, size, &view));
    tky_go_free_buf(bytes);

    TkyVal v = tky_swift_slab_from_i64(&x, 1);
    TkySwiftSlabInfo info;
    jlong handle = (jlong)(uintptr_t)v.obj;
    assert(tky_swift_slab_inspect(v, &info));
    assert(tky_jni_validate_slab_handle(handle) == (TkySlab*)v.obj);
    assert(!tky_jni_validate_slab_handle(handle + 1));
    assert(!tky_swift_slab_inspect(tky_unit(), &info));
    TkySlab *slab = (TkySlab*)v.obj;
    slab->version++;
    assert(!tky_swift_slab_inspect(v, &info));
    assert(!tky_jni_validate_slab_handle(handle));
    slab->version--;
    tky_release(v);
}

int main(void) {
    slabs();
    char trace[16];
    int winner;
    while (scanf("%15s %d", trace, &winner) == 2) {
        replay(trace, winner, false);
        replay(trace, winner, true);
    }
}
