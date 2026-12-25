// Exercise the real completion cell with deterministic resource failures.
#include "tky_rt.h"
#include <pthread.h>
#include <assert.h>
#include <stdlib.h>

static int remaining;
static void *try_alloc(size_t n, size_t size) {
    return --remaining == 0 ? NULL : calloc(n, size);
}
static int try_mutex(pthread_mutex_t *m, const pthread_mutexattr_t *attr) {
    return --remaining == 0 ? 1 : pthread_mutex_init(m, attr);
}
static int try_cond(pthread_cond_t *c, const pthread_condattr_t *attr) {
    return --remaining == 0 ? 1 : pthread_cond_init(c, attr);
}
#define calloc try_alloc
#define pthread_mutex_init try_mutex
#define pthread_cond_init try_cond
#include "tky_foreign.h"

int main(void) {
    for (int i = 1; i <= 5; ++i) {
        remaining = i;
        assert(!tky_foreign_awaiter_new(NULL));
        assert(!remaining);
    }
    remaining = 6;
    TkyForeignAwaiter *a = tky_foreign_awaiter_new(NULL);
    assert(a);
    tky_foreign_awaiter_cancel(a);
    assert(tky_foreign_awaiter_wait(a, NULL) == TKY_DONE_CANCELLED);
    assert(tky_foreign_awaiter_wait(a, NULL) == TKY_DONE_CANCELLED);
    tky_foreign_awaiter_free(a);
}
