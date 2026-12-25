#include "tky_swift_bridge.h"
#include <assert.h>

int main(void) {
    TkyVal u = tky_unit();
    assert(!tky_swift_slab_rc(u));
    assert(!tky_swift_val_as_int(u));
    assert(!tky_swift_val_as_bool(u));
    assert(tky_swift_val_as_bool(tky_swift_val_bool(true)));
    TkyVal s = tky_swift_str_from_utf8(NULL, 0);
    assert(!tky_swift_str_len(s));
    tky_release(s);
    assert(!tky_swift_error_read(u, NULL, NULL));
    TkyVal slab = tky_swift_slab_alloc(1);
    assert(tky_swift_is_unique(slab));
    assert(!tky_swift_slab_inspect(slab, NULL));
    tky_release(slab);
    tky_swift_cancel_token_free(NULL);
    tky_swift_cancel_token_cancel(NULL);
    tky_swift_awaiter_free(NULL);
    tky_swift_awaiter_cancel(NULL);
    assert(tky_swift_awaiter_wait(NULL, NULL) == TKY_DONE_CANCELLED);
    TkySwiftContinuation c = tky_swift_awaiter_continuation(NULL);
    c.on_ok(NULL, tky_str_from_cstr("discard"));
}
