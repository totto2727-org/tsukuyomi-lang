#ifndef TKY_COMPRESS_BRIDGE_H
#define TKY_COMPRESS_BRIDGE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Status codes returned by tky_compress_dispatch_raw. */
#define TKY_COMPRESS_OK 0
#define TKY_COMPRESS_ERR_UNEXPECTED_EOF 1
#define TKY_COMPRESS_ERR_INVALID_MAGIC 2
#define TKY_COMPRESS_ERR_INVALID_HEADER 3
#define TKY_COMPRESS_ERR_CHECKSUM_MISMATCH 4
#define TKY_COMPRESS_ERR_LENGTH_MISMATCH 5
#define TKY_COMPRESS_ERR_LIMIT_EXCEEDED 6
#define TKY_COMPRESS_ERR_UNSUPPORTED_ALGORITHM 7
#define TKY_COMPRESS_ERR_CORRUPT_STREAM 8
#define TKY_COMPRESS_ERR_BACKEND_FAILURE 9
#define TKY_COMPRESS_ERR_INVALID_LEVEL 10

/* Operation codes accepted by tky_compress_dispatch_raw. */
#define TKY_COMPRESS_OP_GZIP_COMPRESS 1
#define TKY_COMPRESS_OP_GZIP_DECOMPRESS 2
#define TKY_COMPRESS_OP_DEFLATE_COMPRESS 3
#define TKY_COMPRESS_OP_DEFLATE_DECOMPRESS 4
#define TKY_COMPRESS_OP_DEFLATE_RAW_COMPRESS 5
#define TKY_COMPRESS_OP_DEFLATE_RAW_DECOMPRESS 6
#define TKY_COMPRESS_OP_ZSTD_COMPRESS 7
#define TKY_COMPRESS_OP_ZSTD_DECOMPRESS 8
#define TKY_COMPRESS_OP_BROTLI_COMPRESS 9
#define TKY_COMPRESS_OP_BROTLI_DECOMPRESS 10

/*
 * Run a compression or bounded decompression operation.
 *
 * For compression ops (odd op codes), `limit` encodes an optional compression
 * level: 0 selects the codec default; values > 0 select `level = limit - 1`,
 * validated per algorithm (Gzip/Deflate/DeflateRaw: 1..9, Brotli: 0..11,
 * Zstd: 1..22). Negative values or out-of-range levels return
 * TKY_COMPRESS_ERR_INVALID_LEVEL (10).
 *
 * For decompression ops (even op codes), `limit` is the maximum output byte
 * count; negative values return TKY_COMPRESS_ERR_LIMIT_EXCEEDED (6).
 *
 * On TKY_COMPRESS_OK (0), writes an allocated buffer (or NULL when *out_len == 0)
 * to *out_ptr and its byte length to *out_len. Non-empty buffers must be released
 * with tky_compress_free(*out_ptr, *out_len).
 * On error, sets *out_ptr = NULL and *out_len = 0 and returns a non-zero status.
 */
int32_t tky_compress_dispatch_raw(
    int64_t op,
    const uint8_t* input,
    size_t input_len,
    int64_t limit,
    uint8_t** out_ptr,
    size_t* out_len
);

/* Split codec-family entrypoints enabling linker GC of unused codecs. */
int32_t tky_compress_flate_raw(
    int64_t op,
    const uint8_t* input,
    size_t input_len,
    int64_t limit,
    uint8_t** out_ptr,
    size_t* out_len
);

int32_t tky_compress_zstd_raw(
    int64_t op,
    const uint8_t* input,
    size_t input_len,
    int64_t limit,
    uint8_t** out_ptr,
    size_t* out_len
);

int32_t tky_compress_brotli_raw(
    int64_t op,
    const uint8_t* input,
    size_t input_len,
    int64_t limit,
    uint8_t** out_ptr,
    size_t* out_len
);

/* Release a buffer returned by tky_compress_dispatch_raw. NULL / len 0 is a no-op. */
void tky_compress_free(uint8_t* ptr, size_t len);

#ifdef __cplusplus
}
#endif

#endif /* TKY_COMPRESS_BRIDGE_H */
