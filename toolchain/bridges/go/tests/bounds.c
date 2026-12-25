#include "tky_go_bridge.h"
#include <assert.h>
#include <stdlib.h>
#include <string.h>

int main(void) {
    tky_go_reset_counters();
    int64_t i = 42;
    double d;
    bool b;
    TkyGoOwnedBuf buf = {0};
    TkyGoOwnedErr err = {0};
    TkyGoResult rows[] = {
        tky_go_result_ok_unit(), tky_go_result_ok_i64(i), tky_go_result_ok_f64(1),
        tky_go_result_ok_bool(true), tky_go_result_ok_utf8("a", 1),
        tky_go_result_ok_bytes((uint8_t*)"a", 1), tky_go_result_ok_slab(&i, 1),
        tky_go_result_err(NULL, NULL), tky_go_result_ok_bytes(NULL, 0),
        tky_go_result_ok_utf8(NULL, 0), tky_go_result_ok_slab(NULL, SIZE_MAX)
    };
    for (int k = -1; k < (int)(sizeof rows / sizeof *rows); ++k) {
        TkyGoResult *r = k < 0 ? NULL : &rows[k];
#define CHECK(kind, dst, valid) do { \
    assert(tky_go_decode_##kind(r, dst, &err) == (valid)); \
    tky_go_owned_err_free(&err); tky_go_owned_buf_free(&buf); \
    assert(tky_go_decode_##kind(r, NULL, NULL) == (valid)); \
} while (0)
        assert(tky_go_decode_unit(r, &err) == (k == 0));
        tky_go_owned_err_free(&err);
        CHECK(i64, &i, k == 1);
        CHECK(f64, &d, k == 2);
        CHECK(bool, &b, k == 3);
        CHECK(utf8, &buf, k == 4 || k == 9);
        CHECK(bytes, &buf, k == 5 || k == 8);
        CHECK(slab, &buf, k == 6);
        if (k == 6) {
            r->data_ptr[24] = 0;
            CHECK(slab, &buf, false);
        }
        tky_go_result_free(r);
        tky_go_result_free(r);
        tky_go_result_track_incoming(r);
    }
    TkyGoResult incoming = {.data_ptr = malloc(1), .err_code = malloc(1), .err_msg = malloc(1)};
    tky_go_result_track_incoming(&incoming);
    tky_go_result_free(&incoming);
    tky_go_owned_err_free(NULL);
    tky_go_owned_buf_free(NULL);
    tky_go_free_buf(NULL);
    tky_go_free_buf(tky_go_copy_slab(NULL, 1, NULL));
    assert(!tky_go_slab_inspect(NULL, 0, NULL));
    assert(!tky_go_alloc_copy(NULL, 0));
    assert(tky_go_live_allocs() == 0);
    assert(tky_go_alloc_count() == tky_go_free_count());
    assert(tky_go_tracked_results() == tky_go_freed_results());
}
