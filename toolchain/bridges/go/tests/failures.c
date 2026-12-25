#define _POSIX_C_SOURCE 200809L
#include <stdlib.h>
#include <assert.h>
static int fail;
static void *try_alloc(size_t size) {
    return fail ? NULL : malloc(size);
}
static int try_aligned(void **out, size_t alignment, size_t size) {
    return fail ? 1 : posix_memalign(out, alignment, size);
}
#define malloc try_alloc
#define posix_memalign try_aligned
#include "../csrc/tky_go_bridge.c"

int main(void) {
    TkyGoResult text = tky_go_result_ok_utf8("x", 1);
    TkyGoResult bytes = tky_go_result_ok_bytes((uint8_t*)"x", 1);
    TkyGoResult slab = tky_go_result_ok_slab(NULL, 1);
    TkyGoOwnedBuf out;
    TkyGoOwnedErr err;
    copy_result_err(NULL, &err);
    tky_go_owned_err_free(&err);
    tky_go_free_buf(tky_go_alloc_copy(NULL, 1));
    tky_go_free_buf(tky_go_strdup(NULL));
    assert(!alloc_utf8_nul_copy(NULL, 1));
    assert(!alloc_utf8_nul_copy(bytes.data_ptr, SIZE_MAX));
    TkyGoResult custom = tky_go_result_err("TEST", "message");
    copy_result_err(&custom, &err);
    tky_go_owned_err_free(&err);
    tky_go_result_free(&custom);
    uint8_t raw[64] = {0};
    uint64_t n;
    assert(!tky_ibsl_bytes(NULL, 64, &n));
    memcpy(raw + 24, "IBSL", 4);
    raw[28] = 1;
    assert(!tky_ibsl_bytes(raw, 64, &n));
    raw[40] = 8;
    assert(tky_ibsl_bytes(raw, 64, &n) && !n);
    set_owned_err(&err, "", NULL);
    tky_go_owned_err_free(&err);
    TkyGoResult boolean = tky_go_result_ok_bool(false);
    tky_go_result_free(&boolean);
    fail = 1;
    TkyGoResult no_text = tky_go_result_ok_utf8("x", 1);
    TkyGoResult no_bytes = tky_go_result_ok_bytes((uint8_t*)"x", 1);
    assert(!no_text.data_len && !no_bytes.data_len);
    tky_go_result_free(&no_text);
    tky_go_result_free(&no_bytes);
    assert(!tky_go_decode_utf8(&text, &out, NULL));
    assert(!tky_go_decode_bytes(&bytes, &out, NULL));
    assert(!tky_go_decode_slab(&slab, &out, NULL));
    assert(!tky_go_strdup("x"));
    fail = 0;
    tky_go_result_free(&text);
    tky_go_result_free(&bytes);
    tky_go_result_free(&slab);
    assert(!tky_go_live_allocs());
}
