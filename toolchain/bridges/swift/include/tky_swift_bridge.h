#ifndef TKY_SWIFT_BRIDGE_H
#define TKY_SWIFT_BRIDGE_H

#include "tky_rt.h"

#ifdef __cplusplus
extern "C" {
#endif

#define TKY_BUILTIN_SWIFT_BRIDGE_ERROR_TAG 900005U

/* ---- Perceus RC & Allocation Tracking (non-inline for Swift C-ABI) ---- */

TkyVal tky_swift_retain(TkyVal v);
void tky_swift_release(TkyVal v);
bool tky_swift_is_unique(TkyVal v);
int64_t tky_swift_live_allocations(void);
uint64_t tky_swift_slab_rc(TkyVal slab_val);

/* ---- Values / Strings / Errors ---- */

TkyVal tky_swift_val_unit(void);
TkyVal tky_swift_val_int(int64_t x);
TkyVal tky_swift_val_bool(bool b);
int64_t tky_swift_val_as_int(TkyVal v);
bool tky_swift_val_as_bool(TkyVal v);

TkyVal tky_swift_str_from_utf8(const char* data, size_t len);
const char* tky_swift_str_cstr(TkyVal v);
size_t tky_swift_str_len(TkyVal v);

TkyVal tky_swift_error_new(uint32_t tag, const char* msg, size_t len);
bool tky_swift_error_read(TkyVal err_val, uint32_t* out_tag, TkyVal* out_msg_val);

/* ---- Zero-Copy IBSL v1 Slab ---- */

typedef struct {
    bool valid;
    uint8_t* raw_base;
    int64_t* data_ptr;
    uint64_t len;
    uint64_t byte_len;
    uint64_t elem_size;
    uint32_t version;
    uint64_t raw_addr;
    uint64_t data_addr;
} TkySwiftSlabInfo;

TkyVal tky_swift_slab_alloc(uint64_t len);
TkyVal tky_swift_slab_from_i64(const int64_t* data, uint64_t len);
bool tky_swift_slab_inspect(TkyVal slab_val, TkySwiftSlabInfo* out_info);

/* ---- Bidirectional Continuation & Cancellation C-ABI ---- */

/* Opaque types hide C11 atomics and pthread primitives from Swift's Clang importer. */
typedef struct TkyForeignCancelToken TkySwiftCancelToken;
typedef struct TkyForeignAwaiter TkySwiftAwaiter;

TkySwiftCancelToken* tky_swift_cancel_token_new(void);
TkySwiftCancelToken* tky_swift_cancel_token_from_fiber(TkyFiberCtx* ctx);
void tky_swift_cancel_token_cancel(TkySwiftCancelToken* token);
bool tky_swift_cancel_token_is_cancelled(const TkySwiftCancelToken* token);
void tky_swift_cancel_token_free(TkySwiftCancelToken* token);

typedef void (*TkySwiftOnOkFn)(void* user_data, TkyVal value);
typedef void (*TkySwiftOnErrFn)(void* user_data, uint32_t error_tag, TkyVal error_val);
typedef void (*TkySwiftOnCancelFn)(void* user_data);

/* One-shot continuation contract: invoke exactly one of on_ok/on_err/on_cancel.
 * Do not dereference cancel_token after invoking a completion callback. */
typedef struct {
    void* user_data;
    TkySwiftOnOkFn on_ok;
    TkySwiftOnErrFn on_err;
    TkySwiftOnCancelFn on_cancel;
    TkySwiftCancelToken* cancel_token;
} TkySwiftContinuation;

TkySwiftAwaiter* tky_swift_awaiter_new(TkyFiberCtx* ctx);
TkySwiftContinuation tky_swift_awaiter_continuation(TkySwiftAwaiter* awaiter);
TkyStatus tky_swift_awaiter_wait(TkySwiftAwaiter* awaiter, TkyOutcome* out);
void tky_swift_awaiter_cancel(TkySwiftAwaiter* awaiter);
void tky_swift_awaiter_free(TkySwiftAwaiter* awaiter);

/* ---- OS Thread-0 Main-Thread Trampoline ---- */

typedef void (*TkySwiftMainThreadFn)(void* arg);
int tky_swift_run_on_main_thread(TkySwiftMainThreadFn func, void* arg);
bool tky_swift_is_main_thread(void);

#ifdef __cplusplus
}
#endif

#endif /* TKY_SWIFT_BRIDGE_H */
