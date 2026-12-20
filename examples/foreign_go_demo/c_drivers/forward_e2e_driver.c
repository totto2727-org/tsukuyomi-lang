#include "tky_go_bridge.h"
#include "tky_go_unified.h"

#include <assert.h>
#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static void assert_zero_leaks(const char *label) {
    uint64_t allocs = tky_go_alloc_count();
    uint64_t frees = tky_go_free_count();
    int64_t live = tky_go_live_allocs();
    uint64_t tracked = tky_go_tracked_results();
    uint64_t freed_res = tky_go_freed_results();
    if (allocs != frees || live != 0 || tracked != freed_res) {
        fprintf(stderr, "LEAK at %s: allocs=%llu frees=%llu live=%lld tracked=%llu freed_res=%llu\n",
                label,
                (unsigned long long)allocs,
                (unsigned long long)frees,
                (long long)live,
                (unsigned long long)tracked,
                (unsigned long long)freed_res);
        exit(1);
    }
}

int main(void) {
    tky_go_reset_counters();

    TkyGoOwnedErr err = {0};
    int64_t iv = 0;
    double fv = 0.0;
    bool bv = false;
    TkyGoOwnedBuf buf = {0};

    /* 1. OkInt64 (pkg_math.Add) */
    assert(tky_go_call_demo_math_goAdd(19, 23, &iv, &err));
    assert(iv == 42);
    tky_go_owned_err_free(&err);

    /* 2. OkInt64 with (T, error) + Err path (pkg_math.SafeDiv) */
    assert(tky_go_call_demo_math_goSafeDiv(100, 4, &iv, &err));
    assert(iv == 25);
    tky_go_owned_err_free(&err);

    assert(!tky_go_call_demo_math_goSafeDiv(10, 0, &iv, &err));
    assert(err.code != NULL && strcmp(err.code, "DIV_ZERO") == 0);
    assert(err.message != NULL && strcmp(err.message, "denominator is zero") == 0);
    tky_go_owned_err_free(&err);

    /* 3. GoSlab + real goroutines (pkg_math.ParallelSum) */
    int64_t elems[8] = {10, 20, 30, 40, -5, 5, 100, 200};
    size_t slab_bytes = 0;
    uint8_t *slab_ptr = tky_go_copy_slab(elems, 8, &slab_bytes);
    assert(slab_ptr != NULL && slab_bytes == 64U + 8U * 8U);
    assert(tky_go_call_demo_math_goParallelSum(slab_ptr, slab_bytes, &iv, &err));
    assert(iv == 400);
    tky_go_free_buf(slab_ptr);
    tky_go_owned_err_free(&err);

    /* Invalid slab rejected cleanly without calling Go panic */
    uint8_t bad_slab[16] = {0};
    assert(!tky_go_call_demo_math_goParallelSum(bad_slab, sizeof(bad_slab), &iv, &err));
    assert(err.code != NULL && strcmp(err.code, "INVALID_SLAB") == 0);
    tky_go_owned_err_free(&err);

    /* 4. Float64, Bool, Unit */
    assert(tky_go_call_demo_math_goScaleFloat(2.5, 4.0, &fv, &err));
    assert(fabs(fv - 10.0) < 1e-9);
    tky_go_owned_err_free(&err);

    assert(tky_go_call_demo_math_goIsEven(42, &bv, &err));
    assert(bv == true);
    assert(tky_go_call_demo_math_goIsEven(43, &bv, &err));
    assert(bv == false);
    tky_go_owned_err_free(&err);

    assert(tky_go_call_demo_math_goNoop(&err));
    tky_go_owned_err_free(&err);

    /* 5. UTF-8 string + error path (pkg_text.FormatGreeting) */
    const char *name = "ヤッチョ";
    assert(tky_go_call_demo_text_goFormatGreeting(name, strlen(name), &buf, &err));
    assert(buf.ptr != NULL);
    assert(strcmp((const char *)buf.ptr, "こんにちは, ヤッチョ!") == 0);
    tky_go_owned_buf_free(&buf);
    tky_go_owned_err_free(&err);

    assert(!tky_go_call_demo_text_goFormatGreeting("   ", 3, &buf, &err));
    assert(err.code != NULL && strcmp(err.code, "EMPTY_NAME") == 0);
    tky_go_owned_buf_free(&buf);
    tky_go_owned_err_free(&err);

    /* 6. Raw bytes with embedded NUL (pkg_text.ReverseBytes) */
    const uint8_t raw_in[5] = {0x00, 0x01, 0x42, 0x00, 0xFF};
    const uint8_t raw_exp[5] = {0xFF, 0x00, 0x42, 0x01, 0x00};
    assert(tky_go_call_demo_text_goReverseBytes(raw_in, sizeof(raw_in), &buf, &err));
    assert(buf.len == sizeof(raw_exp));
    assert(buf.ptr != NULL && memcmp(buf.ptr, raw_exp, sizeof(raw_exp)) == 0);
    tky_go_owned_buf_free(&buf);
    tky_go_owned_err_free(&err);

    /* Empty bytes guard */
    assert(tky_go_call_demo_text_goReverseBytes(NULL, 0, &buf, &err));
    assert(buf.len == 0 && buf.ptr == NULL);
    tky_go_owned_buf_free(&buf);
    tky_go_owned_err_free(&err);

    /* 7. Goroutine fan-out string transform (pkg_text.ParallelTransform) */
    const char *src_txt = "tsukuyomi-foreign-go";
    assert(tky_go_call_demo_text_goParallelTransform(src_txt, strlen(src_txt), &buf, &err));
    assert(buf.ptr != NULL && strcmp((const char *)buf.ptr, "TSUKUYOMI-FOREIGN-GO") == 0);
    tky_go_owned_buf_free(&buf);
    tky_go_owned_err_free(&err);

    assert(!tky_go_call_demo_text_goParallelTransform("", 0, &buf, &err));
    assert(err.code != NULL && strcmp(err.code, "EMPTY_INPUT") == 0);
    tky_go_owned_buf_free(&buf);
    tky_go_owned_err_free(&err);

    /* 8. Direct idempotent double-free test */
    TkyGoResult r = tky_go_result_ok_utf8("double-free-safe", 16);
    tky_go_result_free(&r);
    tky_go_result_free(&r);
    TkyGoResult ri = tky_go_result_ok_i64(77);
    tky_go_result_free(&ri);
    tky_go_result_free(&ri);

    assert_zero_leaks("forward_e2e_end");
    printf("FORWARD_E2E_OK allocs=%llu frees=%llu live=%lld tracked=%llu freed_res=%llu\n",
           (unsigned long long)tky_go_alloc_count(),
           (unsigned long long)tky_go_free_count(),
           (long long)tky_go_live_allocs(),
           (unsigned long long)tky_go_tracked_results(),
           (unsigned long long)tky_go_freed_results());
    return 0;
}
