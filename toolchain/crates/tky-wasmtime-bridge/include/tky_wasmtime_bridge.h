#ifndef TKY_WASMTIME_BRIDGE_H
#define TKY_WASMTIME_BRIDGE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Tsukuyomi foreign-rust binary TLS-frame API for Component Model check plugins.
 * Returned pointers remain valid on the calling thread until the next call to
 * a binary-frame function on the same thread.
 *
 * Return codes for frame-returning functions:
 *   1: Ok frame written to (*out_ptr, *out_len)
 *   0: Err frame written to (*out_ptr, *out_len)
 *  -1: out_ptr or out_len is NULL
 */

int32_t tky_wasmtime_plugin_open(
    const char* wasm_path,
    int64_t fuel_limit,
    const uint8_t** out_ptr,
    size_t* out_len
);

int32_t tky_wasmtime_plugin_eval(
    int64_t session_handle,
    const uint8_t* file_ptr,
    size_t file_len,
    const uint8_t* source_ptr,
    size_t source_len,
    const uint8_t* ast_arena_ptr,
    size_t ast_arena_len,
    const uint8_t** out_ptr,
    size_t* out_len
);

int64_t tky_wasmtime_plugin_close(int64_t session_handle);

int32_t tky_wasmtime_cache_stats_bin(
    const uint8_t** out_ptr,
    size_t* out_len
);

int64_t tky_wasmtime_cache_clear(void);

#ifdef __cplusplus
}
#endif

#endif /* TKY_WASMTIME_BRIDGE_H */
