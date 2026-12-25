#ifndef MOCK_TKY_SERVER_H
#define MOCK_TKY_SERVER_H

#include "tky_go_bridge.h"

#ifdef __cplusplus
extern "C" {
#endif

TkyGoResult tky_mock_add(int64_t a, int64_t b);
TkyGoResult tky_mock_greet(const char *name_ptr, size_t name_len);
TkyGoResult tky_mock_echo_bytes(const uint8_t *data_ptr, size_t data_len);
TkyGoResult tky_mock_div(int64_t a, int64_t b);
TkyGoResult tky_mock_sum_slab(const uint8_t *slab_ptr, size_t slab_len);

int64_t tky_mock_live_allocs(void);
uint64_t tky_mock_alloc_count(void);
uint64_t tky_mock_free_count(void);
void tky_mock_reset_counters(void);

#ifdef __cplusplus
}
#endif

#endif /* MOCK_TKY_SERVER_H */
