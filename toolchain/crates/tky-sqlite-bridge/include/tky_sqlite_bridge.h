#ifndef TKY_SQLITE_BRIDGE_H
#define TKY_SQLITE_BRIDGE_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Tsukuyomi foreign-rust TLS-envelope API.
 * Returned pointers remain valid on the calling thread until the next call
 * to a TLS-envelope function on the same thread. */

const char* tky_sqlite_open(const char* path);
const char* tky_sqlite_close(int64_t handle);
const char* tky_sqlite_exec(int64_t handle, const char* sql, const char* params_json);
const char* tky_sqlite_query(int64_t handle, const char* sql, const char* params_json);
const char* tky_sqlite_begin_immediate(int64_t handle);
const char* tky_sqlite_commit(int64_t handle);
const char* tky_sqlite_rollback(int64_t handle);

#ifdef __cplusplus
}
#endif

#endif /* TKY_SQLITE_BRIDGE_H */
