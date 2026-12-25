#ifndef TKY_WASMTIME_BRIDGE_H
#define TKY_WASMTIME_BRIDGE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Tsukuyomi foreign-rust TLS-envelope API.
 * Returned pointers remain valid on the calling thread until the next call
 * to a TLS-envelope function on the same thread. */

const char* tky_wasmtime_eval_check_plugin_cstr(
    const char* wasm_path,
    const char* input_json,
    int64_t fuel_limit
);

const char* tky_wasmtime_run_core_cstr(
    const char* wasm_path,
    const char* entry,
    const char* args_json,
    int64_t fuel_yield_interval,
    int64_t capture_stdio
);

const char* tky_wasmtime_run_component_cstr(
    const char* wasm_path,
    const char* invoke,
    const char* args_json
);

const char* tky_wasmtime_cache_stats_cstr(void);

int64_t tky_wasmtime_cache_clear(void);

void tky_wasmtime_free_string(char* ptr);

#ifdef __cplusplus
}
#endif

#endif /* TKY_WASMTIME_BRIDGE_H */
