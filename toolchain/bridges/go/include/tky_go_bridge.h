#ifndef TKY_GO_BRIDGE_H
#define TKY_GO_BRIDGE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define TKY_BUILTIN_GO_BRIDGE_ERROR_TAG 900008U

#define TKY_GO_STATUS_OK    0U
#define TKY_GO_STATUS_ERR   1U
#define TKY_GO_STATUS_FREED 0xFFFFFFFFU

#define TKY_GO_KIND_UNIT    0U
#define TKY_GO_KIND_INT64   1U
#define TKY_GO_KIND_FLOAT64 2U
#define TKY_GO_KIND_BOOL    3U
#define TKY_GO_KIND_UTF8    4U
#define TKY_GO_KIND_BYTES   5U
#define TKY_GO_KIND_SLAB    6U

#define TKY_GO_SLAB_HEADER_BYTES 64U
#define TKY_GO_SLAB_VERSION      1U
#define TKY_GO_SLAB_ELEM_SIZE    8U

/*
 * Strict C11 ABI envelope for Tsukuyomi <-> Go boundary calls.
 *
 * Pointer isolation invariant (GODEBUG=cgocheck=2 safe):
 *   - data_ptr, err_code, err_msg are always C-heap allocated (malloc /
 *     posix_memalign) when non-NULL; NEVER Go GC pointers.
 *   - Callers MUST release every TkyGoResult exactly once via
 *     tky_go_result_free (which is also idempotent via TKY_GO_STATUS_FREED).
 */
typedef struct TkyGoResult {
    uint32_t status;       /* TKY_GO_STATUS_OK (0) or TKY_GO_STATUS_ERR (1) */
    uint32_t payload_kind; /* TKY_GO_KIND_* */
    int64_t i64_val;
    double f64_val;
    uint8_t *data_ptr;     /* C-heap malloc-allocated when data_len > 0 */
    size_t data_len;
    char *err_code;        /* C-heap malloc-allocated on ERR, NULL on OK */
    char *err_msg;         /* C-heap malloc-allocated on ERR, NULL on OK */
} TkyGoResult;

typedef struct TkyGoOwnedErr {
    char *code;
    char *message;
} TkyGoOwnedErr;

typedef struct TkyGoOwnedBuf {
    uint8_t *ptr;
    size_t len;
} TkyGoOwnedBuf;

typedef struct TkyGoSlabView {
    bool valid;
    const int64_t *data_ptr;
    uint64_t len;
    uint64_t byte_len;
    uint32_t version;
    uint64_t elem_size;
} TkyGoSlabView;

/* ---- C-heap allocation, copy, and IBSL v1 slab helpers ---- */

uint8_t *tky_go_alloc_copy(const uint8_t *src, size_t len);
char *tky_go_strdup(const char *s);
uint8_t *tky_go_copy_slab(const int64_t *elems, size_t count, size_t *out_byte_len);
bool tky_go_slab_inspect(const uint8_t *buf, size_t byte_len, TkyGoSlabView *out_view);
void tky_go_free_buf(void *ptr);
void tky_go_owned_buf_free(TkyGoOwnedBuf *buf);
void tky_go_owned_err_free(TkyGoOwnedErr *err);

/* ---- Deterministic exact-once release & atomic accounting ---- */

void tky_go_result_track_incoming(const TkyGoResult *res);
void tky_go_result_free(TkyGoResult *res);

uint64_t tky_go_alloc_count(void);
uint64_t tky_go_free_count(void);
int64_t tky_go_live_allocs(void);
uint64_t tky_go_tracked_results(void);
uint64_t tky_go_freed_results(void);
void tky_go_reset_counters(void);

/* ---- C-side envelope constructors ---- */

TkyGoResult tky_go_result_ok_unit(void);
TkyGoResult tky_go_result_ok_i64(int64_t v);
TkyGoResult tky_go_result_ok_f64(double v);
TkyGoResult tky_go_result_ok_bool(bool v);
TkyGoResult tky_go_result_ok_utf8(const char *s, size_t len);
TkyGoResult tky_go_result_ok_bytes(const uint8_t *data, size_t len);
TkyGoResult tky_go_result_ok_slab(const int64_t *elems, size_t count);
TkyGoResult tky_go_result_err(const char *code, const char *msg);

/* ---- C-shim decode helpers (copy to caller-owned outputs) ---- */

bool tky_go_decode_unit(const TkyGoResult *res, TkyGoOwnedErr *out_err);
bool tky_go_decode_i64(const TkyGoResult *res, int64_t *out_val, TkyGoOwnedErr *out_err);
bool tky_go_decode_f64(const TkyGoResult *res, double *out_val, TkyGoOwnedErr *out_err);
bool tky_go_decode_bool(const TkyGoResult *res, bool *out_val, TkyGoOwnedErr *out_err);
bool tky_go_decode_utf8(const TkyGoResult *res, TkyGoOwnedBuf *out_buf, TkyGoOwnedErr *out_err);
bool tky_go_decode_bytes(const TkyGoResult *res, TkyGoOwnedBuf *out_buf, TkyGoOwnedErr *out_err);
bool tky_go_decode_slab(const TkyGoResult *res, TkyGoOwnedBuf *out_buf, TkyGoOwnedErr *out_err);

#ifdef __cplusplus
}
#endif

#endif /* TKY_GO_BRIDGE_H */
