#include "tky_rt.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>

static TkyStatus read_frozen(TkyFiberCtx* ctx, const TkyEnv* env,
                             const TkyVal* captures, uint32_t argc,
                             const TkyVal* argv, TkyOutcome* out) {
    (void)env;
    (void)argc;
    (void)argv;
    assert(tky_obj_meta(captures[0].obj)->shared == TKY_SHARED_ATOMIC);
    for (int i = 0; i < 64; ++i) {
        TkyVal array = tky_retain(captures[0]);
        TkyVal element = tky_array_get(array, 0);
        assert(tky_obj_meta(element.obj)->shared == TKY_SHARED_ATOMIC);
        assert(tky_str_len(element) == 4);
        tky_release(element);
        tky_release(array);
        if (i % 8 == 0) {
            TkyStatus status = tky_fiber_yield_now(ctx);
            assert(status == TKY_DONE_OK);
        }
    }
    out->value = tky_unit();
    return TKY_DONE_OK;
}

static TkyStatus freeze_main(TkyFiberCtx* ctx, const TkyEnv* env, TkyOutcome* out) {
    TkyVal local = tky_mut_array_new();
    TkyVal leaf = tky_str_from_cstr("leaf");
    tky_mut_array_push_inline(local, leaf);
    tky_release(leaf);
    TkyVal frozen = tky_mut_array_to_array(local);
    assert(frozen.obj == local.obj);
    tky_release(local);

    TkyVal readers[24];
    for (int i = 0; i < 24; ++i) readers[i] = tky_closure_new(read_frozen, 1, &frozen);
    tky_release(frozen);
    TkyVal list = tky_list_new(24, readers);
    for (int i = 0; i < 24; ++i) tky_release(readers[i]);
    TkyStatus status = tky_fiber_all(ctx, env, list, out);
    tky_release(list);
    return status;
}

int main(void) {
    setenv("TKY_WORKERS", "6", 1);
    int rc = tky_runtime_run(freeze_main);
    printf("freeze rc=%d live_allocations=%lld\n", rc, (long long)tky_live_allocations());
    return rc != 0 || tky_live_allocations() != 0;
}
