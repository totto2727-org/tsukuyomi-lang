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
const char* tky_tls_server_add_route(int64_t handle, const char* route_json);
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
