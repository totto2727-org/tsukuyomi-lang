#ifndef TKY_TLS_BRIDGE_H
#define TKY_TLS_BRIDGE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Tsukuyomi foreign-rust TLS-envelope API.
 * Returned pointers remain valid on the calling thread until the next call
 * to a TLS-envelope function on the same thread. */

const char* tky_tls_server_start(const char* cfg_json);
const char* tky_tls_server_stats(int64_t handle);
const char* tky_tls_server_close(int64_t handle);
const char* tky_tls_client_pool_clear(void);

/* Compact binary wire-frame API (zero JSON escaping/parsing).
 * Returned (*out_ptr, *out_len) remains valid on the calling thread until the
 * next *_bin call on the same thread. */
int32_t tky_tls_http_send_bin(
    const uint8_t* in_ptr,
    size_t in_len,
    const uint8_t** out_ptr,
    size_t* out_len
);
int32_t tky_tls_server_poll_bin(
    int64_t handle,
    int64_t worker_id,
    int64_t timeout_ms,
    const uint8_t** out_ptr,
    size_t* out_len
);
int32_t tky_tls_server_respond_bin(
    int64_t handle,
    const uint8_t* in_ptr,
    size_t in_len,
    const uint8_t** out_ptr,
    size_t* out_len
);

/* Cooperative cancellation handles for streaming HTTP and file downloads. */
int64_t tky_tls_cancel_new(void);
int64_t tky_tls_cancel_trigger(int64_t cancel_handle);
int64_t tky_tls_cancel_is_cancelled(int64_t cancel_handle);
int64_t tky_tls_cancel_free(int64_t cancel_handle);

/* Live progress tracking handles for resumable HTTP/HTTPS file downloads. */
int64_t tky_tls_progress_new(void);
int32_t tky_tls_progress_read_bin(
    int64_t progress_handle,
    const uint8_t** out_ptr,
    size_t* out_len
);
int64_t tky_tls_progress_free(int64_t progress_handle);

/* Streaming HTTP response handles (zero full-body RAM buffering). */
int32_t tky_tls_stream_open_bin(
    const uint8_t* in_ptr,
    size_t in_len,
    const uint8_t** out_ptr,
    size_t* out_len
);
int32_t tky_tls_stream_read_chunk_bin(
    int64_t handle,
    int64_t max_bytes,
    const uint8_t** out_ptr,
    size_t* out_len
);
int64_t tky_tls_stream_close(int64_t handle);
int64_t tky_tls_stream_abort(int64_t handle);

/* Streaming resumable HTTP/HTTPS file download (zero full-file RAM buffering). */
int32_t tky_tls_download_bin(
    const uint8_t* in_ptr,
    size_t in_len,
    const uint8_t** out_ptr,
    size_t* out_len
);

#ifdef __cplusplus
}
#endif

#endif /* TKY_TLS_BRIDGE_H */
