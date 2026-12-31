#ifndef TKY_GIT_BRIDGE_H
#define TKY_GIT_BRIDGE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Status codes returned by tky_git_dispatch_bin and tky_git_dispatch_alloc. */
#define TKY_GIT_STATUS_OK 0
#define TKY_GIT_STATUS_INVALID_ARG 1
#define TKY_GIT_STATUS_PANIC 2

/*
 * Dispatch a length-delimited binary @git request frame using pure-Rust gix.
 *
 * Writes a pointer to a thread-local response buffer into *out_ptr and its byte
 * length into *out_len. The slice remains valid on the calling thread until the
 * next tky_git_dispatch_bin or tky_git_tls_clear call on that thread.
 * All panics are caught inside Rust and converted into TKY_GIT_STATUS_PANIC or
 * an error envelope.
 */
int32_t tky_git_dispatch_bin(
    const uint8_t* req_ptr,
    size_t req_len,
    const uint8_t** out_ptr,
    size_t* out_len
);

/*
 * Dispatch a length-delimited binary @git request frame and return a newly
 * heap-allocated response buffer owned by the caller.
 *
 * On TKY_GIT_STATUS_OK, release non-empty buffers with tky_git_free(*out_ptr, *out_len).
 * On error, sets *out_ptr = NULL and *out_len = 0.
 */
int32_t tky_git_dispatch_alloc(
    const uint8_t* req_ptr,
    size_t req_len,
    uint8_t** out_ptr,
    size_t* out_len
);

/* Release a buffer allocated by tky_git_dispatch_alloc. NULL / len 0 is a no-op. */
void tky_git_free(uint8_t* ptr, size_t len);

/* Release cached memory in the calling thread's TLS response buffer. */
void tky_git_tls_clear(void);

#ifdef __cplusplus
}
#endif

#endif /* TKY_GIT_BRIDGE_H */
