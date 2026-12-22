#ifndef TKY_TLS_BRIDGE_H
#define TKY_TLS_BRIDGE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Explicit length-validated out-buffer C API.
 * On success, returns 0 and writes a heap-allocated NUL-terminated JSON string
 * to *out_json. Callers must free *out_json with tky_tls_free_string.
 * On error, returns -1, sets *out_json to NULL (when non-null), and writes a
 * UTF-8-safe NUL-terminated error message into err_buf when provided. */

int32_t tky_tls_http_send_buf(
    const char* req_json,
    size_t req_json_len,
    char** out_json,
    char* err_buf,
    size_t err_buf_len
);
int32_t tky_tls_server_start_buf(
    const char* cfg_json,
    size_t cfg_json_len,
    char** out_json,
    char* err_buf,
    size_t err_buf_len
);
int32_t tky_tls_server_add_route_buf(
    int64_t handle,
    const char* route_json,
    size_t route_json_len,
    char** out_json,
    char* err_buf,
    size_t err_buf_len
);
int32_t tky_tls_server_poll_request_buf(
    int64_t handle,
    int64_t timeout_ms,
    char** out_json,
    char* err_buf,
    size_t err_buf_len
);
int32_t tky_tls_server_respond_buf(
    int64_t handle,
    const char* resp_json,
    size_t resp_json_len,
    char** out_json,
    char* err_buf,
    size_t err_buf_len
);
int32_t tky_tls_server_stats_buf(
    int64_t handle,
    char** out_json,
    char* err_buf,
    size_t err_buf_len
);
int32_t tky_tls_server_close_buf(
    int64_t handle,
    char** out_json,
    char* err_buf,
    size_t err_buf_len
);
int32_t tky_tls_proxy_start_buf(
    const char* cfg_json,
    size_t cfg_json_len,
    char** out_json,
    char* err_buf,
    size_t err_buf_len
);
int32_t tky_tls_proxy_stats_buf(
    int64_t handle,
    char** out_json,
    char* err_buf,
    size_t err_buf_len
);
int32_t tky_tls_proxy_close_buf(
    int64_t handle,
    char** out_json,
    char* err_buf,
    size_t err_buf_len
);
int32_t tky_tls_generate_test_ca_cert_buf(
    const char* san_host,
    size_t san_host_len,
    char** out_json,
    char* err_buf,
    size_t err_buf_len
);
void tky_tls_free_string(char* ptr);

/* Tsukuyomi foreign-rust TLS-envelope API.
 * Returned pointers remain valid on the calling thread until the next call
 * to a TLS-envelope function on the same thread. */

const char* tky_tls_http_send(const char* req_json);
const char* tky_tls_server_start(const char* cfg_json);
const char* tky_tls_server_add_route(int64_t handle, const char* route_json);
const char* tky_tls_server_poll_request(int64_t handle, int64_t timeout_ms);
const char* tky_tls_server_respond(int64_t handle, const char* resp_json);
const char* tky_tls_server_stats(int64_t handle);
const char* tky_tls_server_close(int64_t handle);
const char* tky_tls_proxy_start(const char* cfg_json);
const char* tky_tls_proxy_stats(int64_t handle);
const char* tky_tls_proxy_close(int64_t handle);
const char* tky_tls_generate_test_ca_cert(const char* san_host);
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

#ifdef __cplusplus
}
#endif

#endif /* TKY_TLS_BRIDGE_H */
