#ifndef TKY_SQLITE_BRIDGE_H
#define TKY_SQLITE_BRIDGE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Length-delimited binary dispatch.
 * Request: version u8 = 1, op u8, payload.
 *   1 open:    string path
 *   2 close:   i64 handle
 *   3 exec:    i64 handle, i64 fiber, string sql, params
 *   4 query:   i64 handle, i64 fiber, string sql, params
 *   5 begin:   i64 handle, i64 fiber
 *   6 commit:  i64 handle, i64 fiber
 *   7 rollback: i64 handle, i64 fiber
 * i64 is a sign byte (0 positive, 1 negative) followed by a little-endian u64 magnitude.
 * string is a little-endian u32 byte length followed by UTF-8 bytes.
 * params is a little-endian u32 count followed by tagged values:
 *   0 null, 1 i64, 2 bool u8, 3 string.
 * Response byte 0 is 0 on success and 1 on error.
 * An error is followed by a string. Success payloads are:
 *   open: i64 handle
 *   exec: i64 rows_affected, i64 last_insert_id
 *   query: u32 columns, column strings, u32 rows, cells (0 null, 1 i64, 3 string)
 * The output slice stays valid on this thread until the next dispatch. */

/* Fiber id that owns the open transaction, or 0 when the connection is idle. */
int64_t tky_sqlite_tx_owner(int64_t raw_handle);

int32_t tky_sqlite_dispatch_bin(
    const uint8_t *req_ptr,
    size_t req_len,
    const uint8_t **out_ptr,
    size_t *out_len);

#ifdef __cplusplus
}
#endif

#endif /* TKY_SQLITE_BRIDGE_H */
