#define _POSIX_C_SOURCE 200809L

#include "tky_go_bridge.h"

#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

static _Atomic uint64_t g_tky_go_alloc_count = 0;
static _Atomic uint64_t g_tky_go_free_count = 0;
static _Atomic uint64_t g_tky_go_tracked_results = 0;
static _Atomic uint64_t g_tky_go_freed_results = 0;

static void write_u32_le(uint8_t *dst, uint32_t v) {
    uint8_t raw[4];
    raw[0] = (uint8_t)(v & 0xFFU);
    raw[1] = (uint8_t)((v / 256U) & 0xFFU);
    raw[2] = (uint8_t)((v / 65536U) & 0xFFU);
    raw[3] = (uint8_t)((v / 16777216U) & 0xFFU);
    memcpy(dst, raw, sizeof(raw));
}

static uint32_t read_u32_le(const uint8_t *src) {
    uint32_t v = 0;
    v = (uint32_t)src[0]
      + (uint32_t)src[1] * 256U
      + (uint32_t)src[2] * 65536U
      + (uint32_t)src[3] * 16777216U;
    return v;
}

static void write_u64_le(uint8_t *dst, uint64_t v) {
    uint8_t raw[8];
    for (size_t i = 0; i < 8; i++) {
        raw[i] = (uint8_t)(v & 0xFFULL);
        v = v / 256ULL;
    }
    memcpy(dst, raw, sizeof(raw));
}

static uint64_t read_u64_le(const uint8_t *src) {
    uint64_t v = 0;
    uint64_t mul = 1;
    for (size_t i = 0; i < 8; i++) {
        v += (uint64_t)src[i] * mul;
        if (i < 7) {
            mul *= 256ULL;
        }
    }
    return v;
}

static uint8_t *alloc_utf8_nul_copy(const uint8_t *src, size_t len) {
    if (len == 0 || src == NULL) {
        return NULL;
    }
    if (len == SIZE_MAX) {
        return NULL;
    }
    uint8_t *buf = (uint8_t *)malloc(len + 1);
    if (buf == NULL) {
        return NULL;
    }
    memcpy(buf, src, len);
    buf[len] = 0;
    atomic_fetch_add_explicit(&g_tky_go_alloc_count, 1, memory_order_acq_rel);
    return buf;
}

static void set_owned_err(TkyGoOwnedErr *out_err, const char *code, const char *msg) {
    if (out_err == NULL) {
        return;
    }
    const char *eff_code = (code != NULL && code[0] != '\0') ? code : "GO_ERROR";
    const char *eff_msg = (msg != NULL) ? msg : "";
    out_err->code = tky_go_strdup(eff_code);
    out_err->message = tky_go_strdup(eff_msg);
}

static void copy_result_err(const TkyGoResult *res, TkyGoOwnedErr *out_err) {
    if (res == NULL) {
        set_owned_err(out_err, "NULL_RESULT", "TkyGoResult pointer is NULL");
        return;
    }
    set_owned_err(out_err, res->err_code, res->err_msg);
}

/* ---- C-heap allocation, copy, and IBSL v1 slab helpers ---- */

uint8_t *tky_go_alloc_copy(const uint8_t *src, size_t len) {
    if (len == 0) {
        return NULL;
    }
    uint8_t *buf = (uint8_t *)malloc(len);
    if (buf == NULL) {
        return NULL;
    }
    if (src != NULL) {
        memcpy(buf, src, len);
    } else {
        memset(buf, 0, len);
    }
    atomic_fetch_add_explicit(&g_tky_go_alloc_count, 1, memory_order_acq_rel);
    return buf;
}

char *tky_go_strdup(const char *s) {
    const char *src = (s != NULL) ? s : "";
    size_t len = strlen(src);
    char *copy = (char *)malloc(len + 1);
    if (copy == NULL) {
        return NULL;
    }
    memcpy(copy, src, len + 1);
    atomic_fetch_add_explicit(&g_tky_go_alloc_count, 1, memory_order_acq_rel);
    return copy;
}

uint8_t *tky_go_copy_slab(const int64_t *elems, size_t count, size_t *out_byte_len) {
    if (out_byte_len != NULL) {
        *out_byte_len = 0;
    }
    if (count > (SIZE_MAX - TKY_GO_SLAB_HEADER_BYTES) / TKY_GO_SLAB_ELEM_SIZE) {
        return NULL;
    }
    size_t data_bytes = count * TKY_GO_SLAB_ELEM_SIZE;
    size_t total = TKY_GO_SLAB_HEADER_BYTES + data_bytes;
    void *raw = NULL;
    if (posix_memalign(&raw, 64U, total) != 0 || raw == NULL) {
        return NULL;
    }
    uint8_t *buf = (uint8_t *)raw;
    memset(buf, 0, TKY_GO_SLAB_HEADER_BYTES);
    memcpy(buf + 24U, "IBSL", 4U);
    write_u32_le(buf + 28U, TKY_GO_SLAB_VERSION);
    write_u64_le(buf + 32U, (uint64_t)count);
    write_u64_le(buf + 40U, (uint64_t)TKY_GO_SLAB_ELEM_SIZE);
    if (data_bytes > 0) {
        if (elems != NULL) {
            memcpy(buf + TKY_GO_SLAB_HEADER_BYTES, elems, data_bytes);
        } else {
            memset(buf + TKY_GO_SLAB_HEADER_BYTES, 0, data_bytes);
        }
    }
    atomic_fetch_add_explicit(&g_tky_go_alloc_count, 1, memory_order_acq_rel);
    if (out_byte_len != NULL) {
        *out_byte_len = total;
    }
    return buf;
}

bool tky_go_slab_inspect(const uint8_t *buf, size_t byte_len, TkyGoSlabView *out_view) {
    if (out_view == NULL) {
        return false;
    }
    memset(out_view, 0, sizeof(*out_view));
    if (buf == NULL || byte_len < TKY_GO_SLAB_HEADER_BYTES) {
        return false;
    }
    if (memcmp(buf + 24U, "IBSL", 4U) != 0) {
        return false;
    }
    uint32_t version = read_u32_le(buf + 28U);
    uint64_t count = read_u64_le(buf + 32U);
    uint64_t elem_size = read_u64_le(buf + 40U);
    if (version != TKY_GO_SLAB_VERSION || elem_size != TKY_GO_SLAB_ELEM_SIZE) {
        return false;
    }
    if (count > (UINT64_MAX - TKY_GO_SLAB_HEADER_BYTES) / TKY_GO_SLAB_ELEM_SIZE) {
        return false;
    }
    uint64_t expected_bytes = (uint64_t)TKY_GO_SLAB_HEADER_BYTES + count * elem_size;
    if ((uint64_t)byte_len < expected_bytes) {
        return false;
    }
    out_view->valid = true;
    out_view->data_ptr = (const int64_t *)(const void *)(buf + TKY_GO_SLAB_HEADER_BYTES);
    out_view->len = count;
    out_view->byte_len = expected_bytes;
    out_view->version = version;
    out_view->elem_size = elem_size;
    return true;
}

void tky_go_free_buf(void *ptr) {
    if (ptr == NULL) {
        return;
    }
    free(ptr);
    atomic_fetch_add_explicit(&g_tky_go_free_count, 1, memory_order_acq_rel);
}

void tky_go_owned_buf_free(TkyGoOwnedBuf *buf) {
    if (buf == NULL) {
        return;
    }
    if (buf->ptr != NULL) {
        tky_go_free_buf(buf->ptr);
        buf->ptr = NULL;
    }
    buf->len = 0;
}

void tky_go_owned_err_free(TkyGoOwnedErr *err) {
    if (err == NULL) {
        return;
    }
    if (err->code != NULL) {
        tky_go_free_buf(err->code);
        err->code = NULL;
    }
    if (err->message != NULL) {
        tky_go_free_buf(err->message);
        err->message = NULL;
    }
}

/* ---- Deterministic exact-once release & atomic accounting ---- */

void tky_go_result_track_incoming(const TkyGoResult *res) {
    if (res == NULL || res->status == TKY_GO_STATUS_FREED) {
        return;
    }
    uint64_t ptrs = 0;
    if (res->data_ptr != NULL) {
        ptrs += 1;
    }
    if (res->err_code != NULL) {
        ptrs += 1;
    }
    if (res->err_msg != NULL) {
        ptrs += 1;
    }
    if (ptrs > 0) {
        atomic_fetch_add_explicit(&g_tky_go_alloc_count, ptrs, memory_order_acq_rel);
    }
    atomic_fetch_add_explicit(&g_tky_go_tracked_results, 1, memory_order_acq_rel);
}

void tky_go_result_free(TkyGoResult *res) {
    if (res == NULL || res->status == TKY_GO_STATUS_FREED) {
        return;
    }
    if (res->data_ptr != NULL) {
        tky_go_free_buf(res->data_ptr);
        res->data_ptr = NULL;
    }
    res->data_len = 0;
    if (res->err_code != NULL) {
        tky_go_free_buf(res->err_code);
        res->err_code = NULL;
    }
    if (res->err_msg != NULL) {
        tky_go_free_buf(res->err_msg);
        res->err_msg = NULL;
    }
    res->i64_val = 0;
    res->f64_val = 0.0;
    res->status = TKY_GO_STATUS_FREED;
    atomic_fetch_add_explicit(&g_tky_go_freed_results, 1, memory_order_acq_rel);
}

uint64_t tky_go_alloc_count(void) {
    return atomic_load_explicit(&g_tky_go_alloc_count, memory_order_acquire);
}

uint64_t tky_go_free_count(void) {
    return atomic_load_explicit(&g_tky_go_free_count, memory_order_acquire);
}

int64_t tky_go_live_allocs(void) {
    uint64_t allocs = atomic_load_explicit(&g_tky_go_alloc_count, memory_order_acquire);
    uint64_t frees = atomic_load_explicit(&g_tky_go_free_count, memory_order_acquire);
    return (int64_t)allocs - (int64_t)frees;
}

uint64_t tky_go_tracked_results(void) {
    return atomic_load_explicit(&g_tky_go_tracked_results, memory_order_acquire);
}

uint64_t tky_go_freed_results(void) {
    return atomic_load_explicit(&g_tky_go_freed_results, memory_order_acquire);
}

void tky_go_reset_counters(void) {
    atomic_store_explicit(&g_tky_go_alloc_count, 0, memory_order_release);
    atomic_store_explicit(&g_tky_go_free_count, 0, memory_order_release);
    atomic_store_explicit(&g_tky_go_tracked_results, 0, memory_order_release);
    atomic_store_explicit(&g_tky_go_freed_results, 0, memory_order_release);
}

/* ---- C-side envelope constructors ---- */

static TkyGoResult zero_result(uint32_t status, uint32_t kind) {
    TkyGoResult r;
    memset(&r, 0, sizeof(r));
    r.status = status;
    r.payload_kind = kind;
    atomic_fetch_add_explicit(&g_tky_go_tracked_results, 1, memory_order_acq_rel);
    return r;
}

TkyGoResult tky_go_result_ok_unit(void) {
    return zero_result(TKY_GO_STATUS_OK, TKY_GO_KIND_UNIT);
}

TkyGoResult tky_go_result_ok_i64(int64_t v) {
    TkyGoResult r = zero_result(TKY_GO_STATUS_OK, TKY_GO_KIND_INT64);
    r.i64_val = v;
    return r;
}

TkyGoResult tky_go_result_ok_f64(double v) {
    TkyGoResult r = zero_result(TKY_GO_STATUS_OK, TKY_GO_KIND_FLOAT64);
    r.f64_val = v;
    return r;
}

TkyGoResult tky_go_result_ok_bool(bool v) {
    TkyGoResult r = zero_result(TKY_GO_STATUS_OK, TKY_GO_KIND_BOOL);
    r.i64_val = v ? 1 : 0;
    return r;
}

TkyGoResult tky_go_result_ok_utf8(const char *s, size_t len) {
    TkyGoResult r = zero_result(TKY_GO_STATUS_OK, TKY_GO_KIND_UTF8);
    if (s != NULL && len > 0) {
        r.data_ptr = tky_go_alloc_copy((const uint8_t *)s, len);
        r.data_len = (r.data_ptr != NULL) ? len : 0;
    }
    return r;
}

TkyGoResult tky_go_result_ok_bytes(const uint8_t *data, size_t len) {
    TkyGoResult r = zero_result(TKY_GO_STATUS_OK, TKY_GO_KIND_BYTES);
    if (data != NULL && len > 0) {
        r.data_ptr = tky_go_alloc_copy(data, len);
        r.data_len = (r.data_ptr != NULL) ? len : 0;
    }
    return r;
}

TkyGoResult tky_go_result_ok_slab(const int64_t *elems, size_t count) {
    TkyGoResult r = zero_result(TKY_GO_STATUS_OK, TKY_GO_KIND_SLAB);
    size_t byte_len = 0;
    uint8_t *buf = tky_go_copy_slab(elems, count, &byte_len);
    r.data_ptr = buf;
    r.data_len = byte_len;
    return r;
}

TkyGoResult tky_go_result_err(const char *code, const char *msg) {
    TkyGoResult r = zero_result(TKY_GO_STATUS_ERR, TKY_GO_KIND_UNIT);
    const char *eff_code = (code != NULL && code[0] != '\0') ? code : "GO_ERROR";
    const char *eff_msg = (msg != NULL) ? msg : "";
    r.err_code = tky_go_strdup(eff_code);
    r.err_msg = tky_go_strdup(eff_msg);
    return r;
}

/* ---- C-shim decode helpers (copy to caller-owned outputs) ---- */

bool tky_go_decode_unit(const TkyGoResult *res, TkyGoOwnedErr *out_err) {
    if (out_err != NULL) {
        memset(out_err, 0, sizeof(*out_err));
    }
    if (res == NULL) {
        set_owned_err(out_err, "NULL_RESULT", "TkyGoResult pointer is NULL");
        return false;
    }
    if (res->status != TKY_GO_STATUS_OK) {
        copy_result_err(res, out_err);
        return false;
    }
    if (res->payload_kind != TKY_GO_KIND_UNIT) {
        set_owned_err(out_err, "TYPE_MISMATCH", "expected Go UNIT payload");
        return false;
    }
    return true;
}

bool tky_go_decode_i64(const TkyGoResult *res, int64_t *out_val, TkyGoOwnedErr *out_err) {
    if (out_err != NULL) {
        memset(out_err, 0, sizeof(*out_err));
    }
    if (res == NULL) {
        set_owned_err(out_err, "NULL_RESULT", "TkyGoResult pointer is NULL");
        return false;
    }
    if (res->status != TKY_GO_STATUS_OK) {
        copy_result_err(res, out_err);
        return false;
    }
    if (res->payload_kind != TKY_GO_KIND_INT64) {
        set_owned_err(out_err, "TYPE_MISMATCH", "expected Go INT64 payload");
        return false;
    }
    if (out_val != NULL) {
        *out_val = res->i64_val;
    }
    return true;
}

bool tky_go_decode_f64(const TkyGoResult *res, double *out_val, TkyGoOwnedErr *out_err) {
    if (out_err != NULL) {
        memset(out_err, 0, sizeof(*out_err));
    }
    if (res == NULL) {
        set_owned_err(out_err, "NULL_RESULT", "TkyGoResult pointer is NULL");
        return false;
    }
    if (res->status != TKY_GO_STATUS_OK) {
        copy_result_err(res, out_err);
        return false;
    }
    if (res->payload_kind != TKY_GO_KIND_FLOAT64) {
        set_owned_err(out_err, "TYPE_MISMATCH", "expected Go FLOAT64 payload");
        return false;
    }
    if (out_val != NULL) {
        *out_val = res->f64_val;
    }
    return true;
}

bool tky_go_decode_bool(const TkyGoResult *res, bool *out_val, TkyGoOwnedErr *out_err) {
    if (out_err != NULL) {
        memset(out_err, 0, sizeof(*out_err));
    }
    if (res == NULL) {
        set_owned_err(out_err, "NULL_RESULT", "TkyGoResult pointer is NULL");
        return false;
    }
    if (res->status != TKY_GO_STATUS_OK) {
        copy_result_err(res, out_err);
        return false;
    }
    if (res->payload_kind != TKY_GO_KIND_BOOL) {
        set_owned_err(out_err, "TYPE_MISMATCH", "expected Go BOOL payload");
        return false;
    }
    if (out_val != NULL) {
        *out_val = (res->i64_val != 0);
    }
    return true;
}

bool tky_go_decode_utf8(const TkyGoResult *res, TkyGoOwnedBuf *out_buf, TkyGoOwnedErr *out_err) {
    if (out_buf != NULL) {
        memset(out_buf, 0, sizeof(*out_buf));
    }
    if (out_err != NULL) {
        memset(out_err, 0, sizeof(*out_err));
    }
    if (res == NULL) {
        set_owned_err(out_err, "NULL_RESULT", "TkyGoResult pointer is NULL");
        return false;
    }
    if (res->status != TKY_GO_STATUS_OK) {
        copy_result_err(res, out_err);
        return false;
    }
    if (res->payload_kind != TKY_GO_KIND_UTF8) {
        set_owned_err(out_err, "TYPE_MISMATCH", "expected Go UTF8 payload");
        return false;
    }
    if (out_buf != NULL && res->data_len > 0 && res->data_ptr != NULL) {
        out_buf->ptr = alloc_utf8_nul_copy(res->data_ptr, res->data_len);
        out_buf->len = (out_buf->ptr != NULL) ? res->data_len : 0;
        if (out_buf->ptr == NULL) {
            set_owned_err(out_err, "OOM", "failed to allocate UTF-8 copy buffer");
            return false;
        }
    }
    return true;
}

bool tky_go_decode_bytes(const TkyGoResult *res, TkyGoOwnedBuf *out_buf, TkyGoOwnedErr *out_err) {
    if (out_buf != NULL) {
        memset(out_buf, 0, sizeof(*out_buf));
    }
    if (out_err != NULL) {
        memset(out_err, 0, sizeof(*out_err));
    }
    if (res == NULL) {
        set_owned_err(out_err, "NULL_RESULT", "TkyGoResult pointer is NULL");
        return false;
    }
    if (res->status != TKY_GO_STATUS_OK) {
        copy_result_err(res, out_err);
        return false;
    }
    if (res->payload_kind != TKY_GO_KIND_BYTES) {
        set_owned_err(out_err, "TYPE_MISMATCH", "expected Go BYTES payload");
        return false;
    }
    if (out_buf != NULL && res->data_len > 0 && res->data_ptr != NULL) {
        out_buf->ptr = tky_go_alloc_copy(res->data_ptr, res->data_len);
        out_buf->len = (out_buf->ptr != NULL) ? res->data_len : 0;
        if (out_buf->ptr == NULL) {
            set_owned_err(out_err, "OOM", "failed to allocate bytes copy buffer");
            return false;
        }
    }
    return true;
}

bool tky_go_decode_slab(const TkyGoResult *res, TkyGoOwnedBuf *out_buf, TkyGoOwnedErr *out_err) {
    if (out_buf != NULL) {
        memset(out_buf, 0, sizeof(*out_buf));
    }
    if (out_err != NULL) {
        memset(out_err, 0, sizeof(*out_err));
    }
    if (res == NULL) {
        set_owned_err(out_err, "NULL_RESULT", "TkyGoResult pointer is NULL");
        return false;
    }
    if (res->status != TKY_GO_STATUS_OK) {
        copy_result_err(res, out_err);
        return false;
    }
    if (res->payload_kind != TKY_GO_KIND_SLAB) {
        set_owned_err(out_err, "TYPE_MISMATCH", "expected Go SLAB payload");
        return false;
    }
    TkyGoSlabView view;
    if (!tky_go_slab_inspect(res->data_ptr, res->data_len, &view)) {
        set_owned_err(out_err, "INVALID_SLAB", "invalid IBSL v1 slab header");
        return false;
    }
    if (out_buf != NULL) {
        size_t copied_len = 0;
        uint8_t *copy = tky_go_copy_slab(view.data_ptr, (size_t)view.len, &copied_len);
        if (copy == NULL) {
            set_owned_err(out_err, "OOM", "failed to allocate IBSL slab copy");
            return false;
        }
        out_buf->ptr = copy;
        out_buf->len = copied_len;
    }
    return true;
}
