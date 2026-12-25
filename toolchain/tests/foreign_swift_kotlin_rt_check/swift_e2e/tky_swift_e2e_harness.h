#ifndef TKY_SWIFT_E2E_HARNESS_H
#define TKY_SWIFT_E2E_HARNESS_H

#include "tky_swift_bridge.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef void (*TkySwiftE2EHandlerFn)(int64_t mode, int64_t input, TkySwiftContinuation cont);

typedef struct {
    bool ok;
    bool fiber_ok_passed;
    bool fiber_slab_passed;
    bool fiber_err_passed;
    bool fiber_cancel_passed;
    bool fiber_token_mask_passed;
    bool pthread_awaiter_passed;
    bool dup_callback_passed;
    bool early_free_passed;
    int32_t worker_id;
    int64_t ok_value;
    uint32_t err_tag;
    int64_t slab_first_value;
    char err_msg[128];
} TkySwiftE2EFiberReport;

/* Register the Swift async handler invoked from inside the Tsukuyomi M:N fiber. */
void tky_swift_e2e_register_handler(TkySwiftE2EHandlerFn fn);

/* Notify C that the Swift cancellation handler has finished executing. */
void tky_swift_e2e_notify_swift_cancel_done(void);

/* Zero-copy slab helpers for cross-language mutation checks. */
TkyVal tky_swift_e2e_make_slab(const int64_t* data, uint64_t len, uint64_t* out_raw_addr, uint64_t* out_data_addr);
int64_t tky_swift_e2e_slab_read(TkyVal slab_val, uint64_t idx, uint64_t* out_data_addr);
void tky_swift_e2e_slab_write(TkyVal slab_val, uint64_t idx, int64_t value);

/* Non-slab heap object helper to verify failure-path release. */
TkyVal tky_swift_e2e_make_non_slab_obj(void);

/* C background pthread async operations awaited from Swift async throws. */
void tky_swift_e2e_c_async_int(int64_t input, TkySwiftContinuation cont);
void tky_swift_e2e_c_async_slab(
    int64_t v0,
    int64_t v1,
    int64_t v2,
    uint64_t* out_raw_addr,
    uint64_t* out_data_addr,
    TkySwiftContinuation cont
);
void tky_swift_e2e_c_async_error(uint32_t tag, const char* msg, TkySwiftContinuation cont);
void tky_swift_e2e_c_async_cancellable(TkySwiftContinuation cont);
bool tky_swift_e2e_c_async_worker_started(void);
bool tky_swift_e2e_c_async_saw_cancel(void);
void tky_swift_e2e_c_async_reset_flags(void);

/* Run tky_runtime_run on a detached background pthread (non-blocking for MainActor). */
typedef void (*TkySwiftE2EDoneFn)(void* ctx, int runtime_rc, const TkySwiftE2EFiberReport* report);
bool tky_swift_e2e_start_fiber_suite(void* ctx, TkySwiftE2EDoneFn on_done);

#ifdef __cplusplus
}
#endif

#endif /* TKY_SWIFT_E2E_HARNESS_H */
