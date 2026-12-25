#pragma once
#include <stdbool.h>
#include <stdint.h>
#include <string.h>

#define TKY_IBSL_HEADER_BYTES 64U
#define TKY_IBSL_MAX_LEN ((INT64_MAX - TKY_IBSL_HEADER_BYTES) / 8U)

static inline bool tky_ibsl_fields(const void *magic, uint32_t version, uint64_t count, uint64_t width) {
    return memcmp(magic, "IBSL", 4) == 0 && version == 1 && width == 8 &&
           count <= TKY_IBSL_MAX_LEN && count <= (SIZE_MAX - 64) / 8;
}

static inline uint64_t tky_ibsl_le(const uint8_t *src, unsigned width) {
    uint64_t value = 0;
    while (width) value = (value << 8) | src[--width];
    return value;
}

// External bytes carry no runtime object or reference count.
static inline bool tky_ibsl_bytes(const uint8_t *buf, size_t size, uint64_t *count) {
    if (!buf || size < 64) return false;
    uint64_t n = tky_ibsl_le(buf + 32, 8);
    if (!tky_ibsl_fields(buf + 24, tky_ibsl_le(buf + 28, 4), n, tky_ibsl_le(buf + 40, 8)) ||
        size != 64 + 8 * n) return false;
    *count = n;
    return true;
}
