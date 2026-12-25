#include "mock_tky_server.h"

#include <stdlib.h>
#include <string.h>

TkyGoResult tky_mock_add(int64_t a, int64_t b) {
    return tky_go_result_ok_i64(a + b);
}

TkyGoResult tky_mock_greet(const char *name_ptr, size_t name_len) {
    if (name_ptr == NULL || name_len == 0) {
        return tky_go_result_err("EMPTY_NAME", "name must not be empty");
    }
    const char *prefix = "hello from tsukuyomi, ";
    const char *suffix = "!";
    size_t plen = strlen(prefix);
    size_t slen = strlen(suffix);
    size_t total = plen + name_len + slen;
    char *tmp = (char *)malloc(total);
    if (tmp == NULL) {
        return tky_go_result_err("OOM", "allocation failed");
    }
    memcpy(tmp, prefix, plen);
    memcpy(tmp + plen, name_ptr, name_len);
    memcpy(tmp + plen + name_len, suffix, slen);
    TkyGoResult res = tky_go_result_ok_utf8(tmp, total);
    free(tmp);
    return res;
}

TkyGoResult tky_mock_echo_bytes(const uint8_t *data_ptr, size_t data_len) {
    if (data_ptr == NULL || data_len == 0) {
        return tky_go_result_ok_bytes(NULL, 0);
    }
    return tky_go_result_ok_bytes(data_ptr, data_len);
}

TkyGoResult tky_mock_div(int64_t a, int64_t b) {
    if (b == 0) {
        return tky_go_result_err("DIV_ZERO", "cannot divide by zero");
    }
    return tky_go_result_ok_i64(a / b);
}

TkyGoResult tky_mock_sum_slab(const uint8_t *slab_ptr, size_t slab_len) {
    TkyGoSlabView view;
    if (!tky_go_slab_inspect(slab_ptr, slab_len, &view)) {
        return tky_go_result_err("INVALID_SLAB", "expected valid IBSL v1 slab");
    }
    int64_t total = 0;
    for (uint64_t i = 0; i < view.len; i++) {
        total += view.data_ptr[i];
    }
    return tky_go_result_ok_i64(total);
}

int64_t tky_mock_live_allocs(void) {
    return tky_go_live_allocs();
}

uint64_t tky_mock_alloc_count(void) {
    return tky_go_alloc_count();
}

uint64_t tky_mock_free_count(void) {
    return tky_go_free_count();
}

void tky_mock_reset_counters(void) {
    tky_go_reset_counters();
}
