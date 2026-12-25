#define _POSIX_C_SOURCE 200809L

#include "tky_swift_bridge.h"

#include "tky_foreign.h"
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

/* ---- Perceus RC & Allocation Tracking ---- */

TkyVal tky_swift_retain(TkyVal v) {
    return tky_retain(v);
}

void tky_swift_release(TkyVal v) {
    tky_release(v);
}

bool tky_swift_is_unique(TkyVal v) {
    return tky_is_unique(v);
}

int64_t tky_swift_live_allocations(void) {
    return tky_live_allocations();
}

uint64_t tky_swift_slab_rc(TkyVal slab_val) {
    if (slab_val.tag == TKY_TAG_OBJ && slab_val.obj != NULL && slab_val.obj->kind == TKY_OBJ_SLAB) {
        return atomic_load_explicit(&slab_val.obj->rc, memory_order_acquire);
    }
    return 0;
}

/* ---- Values / Strings / Errors ---- */

TkyVal tky_swift_val_unit(void) {
    return tky_unit();
}

TkyVal tky_swift_val_int(int64_t x) {
    return tky_int(x);
}

TkyVal tky_swift_val_bool(bool b) {
    return tky_bool(b);
}

int64_t tky_swift_val_as_int(TkyVal v) {
    if (v.tag == TKY_TAG_INT) {
        return v.i64;
    }
    return 0;
}

bool tky_swift_val_as_bool(TkyVal v) {
    if (v.tag == TKY_TAG_BOOL) {
        return v.b;
    }
    return false;
}

TkyVal tky_swift_str_from_utf8(const char* data, size_t len) {
    if (data == NULL || len == 0) {
        return tky_str_new("", 0);
    }
    return tky_str_new(data, len);
}

const char* tky_swift_str_cstr(TkyVal v) {
    return tky_str_cstr(v);
}

size_t tky_swift_str_len(TkyVal v) {
    return tky_str_len(v);
}

TkyVal tky_swift_error_new(uint32_t tag, const char* msg, size_t len) {
    TkyVal msg_val = tky_swift_str_from_utf8(msg, len);
    TkyVal err = tky_box_new(TKY_OBJ_ERROR, tag, 1, &msg_val);
    tky_release(msg_val);
    return err;
}

bool tky_swift_error_read(TkyVal err_val, uint32_t* out_tag, TkyVal* out_msg_val) {
    if (out_tag != NULL) {
        *out_tag = 0;
    }
    if (out_msg_val != NULL) {
        *out_msg_val = tky_unit();
    }
    if (err_val.tag != TKY_TAG_OBJ || err_val.obj == NULL || err_val.obj->kind != TKY_OBJ_ERROR) {
        return false;
    }
    if (out_tag != NULL) {
        *out_tag = tky_box_tag(err_val);
    }
    if (out_msg_val != NULL && tky_box_len(err_val) >= 1) {
        *out_msg_val = tky_box_get(err_val, 0);
    }
    return true;
}

/* ---- Zero-Copy IBSL v1 Slab ---- */

TkyVal tky_swift_slab_alloc(uint64_t len) {
    return tky_slab_from_i64_slice(NULL, len);
}

TkyVal tky_swift_slab_from_i64(const int64_t* data, uint64_t len) {
    return tky_slab_from_i64_slice(data, len);
}

bool tky_swift_slab_inspect(TkyVal slab_val, TkySwiftSlabInfo* out_info) {
    if (out_info == NULL) {
        return false;
    }
    memset(out_info, 0, sizeof(*out_info));

    TkySlab* slab = slab_val.tag == TKY_TAG_OBJ ? tky_foreign_slab(slab_val.obj) : NULL;
    if (!slab) return false;
    uintptr_t raw_addr = (uintptr_t)slab;
    uint64_t byte_len = slab->len * sizeof(int64_t);
    uintptr_t data_addr = (uintptr_t)&slab->data[0];

    out_info->valid = true;
    out_info->raw_base = (uint8_t*)slab;
    out_info->data_ptr = &slab->data[0];
    out_info->len = slab->len;
    out_info->byte_len = byte_len;
    out_info->elem_size = slab->elem_size;
    out_info->version = slab->version;
    out_info->raw_addr = (uint64_t)raw_addr;
    out_info->data_addr = (uint64_t)data_addr;
    return true;
}

/* ---- Bidirectional Continuation & Cancellation C-ABI ---- */

TkySwiftCancelToken* tky_swift_cancel_token_new(void) {
    return tky_foreign_cancel_token_new();
}

TkySwiftCancelToken* tky_swift_cancel_token_from_fiber(TkyFiberCtx* ctx) {
    return tky_foreign_cancel_token_from_fiber(ctx);
}

void tky_swift_cancel_token_cancel(TkySwiftCancelToken* token) {
    tky_foreign_cancel_token_cancel(token);
}

bool tky_swift_cancel_token_is_cancelled(const TkySwiftCancelToken* token) {
    return tky_foreign_cancel_token_is_cancelled(token);
}

void tky_swift_cancel_token_free(TkySwiftCancelToken* token) {
    tky_foreign_cancel_token_free(token);
}

TkySwiftAwaiter* tky_swift_awaiter_new(TkyFiberCtx* ctx) {
    return tky_foreign_awaiter_new(ctx);
}

TkyStatus tky_swift_awaiter_wait(TkySwiftAwaiter* awaiter, TkyOutcome* out) {
    return tky_foreign_awaiter_wait(awaiter, out);
}

void tky_swift_awaiter_cancel(TkySwiftAwaiter* awaiter) {
    tky_foreign_awaiter_cancel(awaiter);
}

void tky_swift_awaiter_free(TkySwiftAwaiter* awaiter) {
    tky_foreign_awaiter_free(awaiter);
}

TkySwiftContinuation tky_swift_awaiter_continuation(TkySwiftAwaiter* awaiter) {
    TkySwiftContinuation cont;
    if (awaiter != NULL && !atomic_exchange(&awaiter->callback_pending, true)) {
        atomic_fetch_add_explicit(&awaiter->refs, 1, memory_order_relaxed);
    }
    cont.user_data = awaiter;
    cont.on_ok = tky_foreign_awaiter_on_ok;
    cont.on_err = tky_foreign_awaiter_on_err;
    cont.on_cancel = tky_foreign_awaiter_on_cancel;
    cont.cancel_token = (awaiter != NULL) ? awaiter->cancel_token : NULL;
    return cont;
}
