#include "tky_rt.h"
#include <stdint.h>

/* Zero-copy IBSL v1 Slab Int checksum in C */
int64_t fast_slab_checksum(const TkySlab* slab) {
    if (slab == NULL) {
        return -1;
    }
    if (slab->magic[0] != 'I' || slab->magic[1] != 'B' ||
        slab->magic[2] != 'S' || slab->magic[3] != 'L' ||
        slab->version != 1) {
        return -2;
    }
    int64_t acc = 0;
    for (uint64_t i = 0; i < slab->len; i++) {
        acc += (int64_t)(i + 1) * slab->data[i];
    }
    return acc;
}
