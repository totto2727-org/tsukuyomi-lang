#define _DARWIN_C_SOURCE 1
#ifdef __linux__
#ifndef _GNU_SOURCE
#define _GNU_SOURCE 1
#endif
#endif
#define _POSIX_C_SOURCE 200809L
#define TKY_RT_IMPL 1

#include "tky_rt.h"

#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#ifdef __APPLE__
#include <crt_externs.h>
#include <mach-o/dyld.h>
#endif
#ifdef __linux__
#include <sys/random.h>
#endif
#include <limits.h>
#include <math.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

extern char** environ;

#if defined(__has_feature)
#if __has_feature(thread_sanitizer)
#define TKY_TSAN_ENABLED 1
#include <sanitizer/tsan_interface.h>
#endif
#endif

/* ============================================================================
 * 1. Fiber-Local / Thread-Safe Perceus RC, Per-Worker Free-Lists & Live Delta
 * ========================================================================== */

#if TKY_RT_STATS
static _Atomic int64_t g_live_allocs = 0;
static _Atomic int64_t g_cow_reuses = 0;
#define TKY_RT_INC_COW_REUSE() atomic_fetch_add_explicit(&g_cow_reuses, 1, memory_order_relaxed)
#else
#define TKY_RT_INC_COW_REUSE() ((void)0)
#endif

#define TKY_POOL_CLASSES 7 /* 0 = heap, 1..6 = small object size classes */
#define TKY_POOL_MAX_PER_CLASS 131072U
#define TKY_SLAB_CHUNK_BYTES 65536U

typedef struct TkyFreeNode {
    struct TkyFreeNode* next;
    uint8_t from_slab;
} TkyFreeNode;

typedef struct TkySlabChunk {
    struct TkySlabChunk* next;
    uint8_t _pad[8];
} TkySlabChunk;

typedef struct TkyTlsState {
    void* freelists[TKY_POOL_CLASSES];
    uint32_t freelist_counts[TKY_POOL_CLASSES];
#if TKY_RT_STATS
    _Atomic int64_t live_delta;
#endif
    struct TkyTlsState* prev;
    struct TkyTlsState* next;
    bool registered;
} TkyTlsState;

static const size_t k_pool_class_sizes[TKY_POOL_CLASSES] = {
    0, 48, 64, 80, 96, 128, 192
};

static pthread_mutex_t g_tls_mu = PTHREAD_MUTEX_INITIALIZER;
static TkyTlsState* g_tls_head = NULL;
static TkySlabChunk* g_slab_chunks = NULL;
static pthread_key_t g_tls_key;
static pthread_once_t g_tls_key_once = PTHREAD_ONCE_INIT;
static _Thread_local TkyTlsState* tky_tl_state = NULL;

static __attribute__((noinline)) void tky_tls_store_raw(TkyTlsState* tls) {
    __asm__ volatile("" : "+r"(tls) : : "memory");
    tky_tl_state = tls;
    __asm__ volatile("" : : : "memory");
}

static __attribute__((noinline)) TkyTlsState* tky_tls_load_raw(void) {
    TkyTlsState* tls = tky_tl_state;
    __asm__ volatile("" : "+r"(tls) : : "memory");
    return tls;
}

static void tky_tls_drain_freelists(TkyTlsState* tls) {
    for (int c = 1; c < TKY_POOL_CLASSES; c++) {
        TkyFreeNode* node = (TkyFreeNode*)tls->freelists[c];
        while (node) {
            TkyFreeNode* next = node->next;
            if (!node->from_slab) {
                free(node);
            }
            node = next;
        }
        tls->freelists[c] = NULL;
        tls->freelist_counts[c] = 0;
    }
}

static void tky_tls_flush_and_unregister(TkyTlsState* tls) {
    if (!tls) return;
    tky_tls_drain_freelists(tls);
    pthread_mutex_lock(&g_tls_mu);
#if TKY_RT_STATS
    int64_t delta = atomic_exchange_explicit(&tls->live_delta, 0, memory_order_acq_rel);
    if (delta != 0) {
        atomic_fetch_add_explicit(&g_live_allocs, delta, memory_order_acq_rel);
    }
#endif
    if (tls->registered) {
        if (tls->prev) tls->prev->next = tls->next;
        else g_tls_head = tls->next;
        if (tls->next) tls->next->prev = tls->prev;
        tls->prev = NULL;
        tls->next = NULL;
        tls->registered = false;
    }
    pthread_mutex_unlock(&g_tls_mu);
}

static void tky_tls_destroy(void* ptr) {
    TkyTlsState* tls = (TkyTlsState*)ptr;
    tky_tls_store_raw(NULL);
    tky_tls_flush_and_unregister(tls);
    free(tls);
}

static void init_tls_key(void) {
    pthread_key_create(&g_tls_key, tky_tls_destroy);
}

static __attribute__((noinline)) TkyTlsState* tky_tls_init_slow(void) {
    pthread_once(&g_tls_key_once, init_tls_key);
    TkyTlsState* tls = (TkyTlsState*)pthread_getspecific(g_tls_key);
    if (tls != NULL) {
        tky_tls_store_raw(tls);
        return tls;
    }
    tls = (TkyTlsState*)calloc(1, sizeof(TkyTlsState));
    if (!tls) {
        fprintf(stderr, "tky_rt: out of memory allocating TLS state\n");
        abort();
    }
#if TKY_RT_STATS
    atomic_init(&tls->live_delta, 0);
#endif
    pthread_mutex_lock(&g_tls_mu);
    tls->next = g_tls_head;
    if (g_tls_head) g_tls_head->prev = tls;
    g_tls_head = tls;
    tls->registered = true;
    pthread_mutex_unlock(&g_tls_mu);
    pthread_setspecific(g_tls_key, tls);
    tky_tls_store_raw(tls);
    return tls;
}

static inline TkyTlsState* tky_tls_get(void) {
    TkyTlsState* tls = tky_tls_load_raw();
    if (__builtin_expect(tls != NULL, 1)) {
        return tls;
    }
    return tky_tls_init_slow();
}

static void tky_tls_cleanup_current_thread(void) {
    TkyTlsState* tls = tky_tls_load_raw();
    if (!tls) return;
    tky_tls_store_raw(NULL);
    pthread_once(&g_tls_key_once, init_tls_key);
    pthread_setspecific(g_tls_key, NULL);
    tky_tls_flush_and_unregister(tls);
    free(tls);
}

static inline void tky_tls_add_live(int64_t delta) {
#if TKY_RT_STATS
    TkyTlsState* tls = tky_tls_get();
    int64_t cur = atomic_load_explicit(&tls->live_delta, memory_order_relaxed);
    atomic_store_explicit(&tls->live_delta, cur + delta, memory_order_relaxed);
#else
    (void)delta;
#endif
}

static inline uint8_t tky_size_to_pool_class(size_t total_bytes) {
    if (total_bytes <= 48) return 1;
    if (total_bytes <= 64) return 2;
    if (total_bytes <= 80) return 3;
    if (total_bytes <= 96) return 4;
    if (total_bytes <= 128) return 5;
    if (total_bytes <= 192) return 6;
    return 0;
}

int64_t tky_live_allocations(void) {
#if TKY_RT_STATS
    pthread_mutex_lock(&g_tls_mu);
    int64_t total = atomic_load_explicit(&g_live_allocs, memory_order_acquire);
    for (TkyTlsState* s = g_tls_head; s != NULL; s = s->next) {
        total += atomic_load_explicit(&s->live_delta, memory_order_acquire);
    }
    pthread_mutex_unlock(&g_tls_mu);
    return total;
#else
    return 0;
#endif
}

int64_t tky_cow_reuses(void) {
#if TKY_RT_STATS
    return atomic_load_explicit(&g_cow_reuses, memory_order_relaxed);
#else
    return 0;
#endif
}

static void* tky_slab_refill(TkyTlsState* tls, uint8_t pc) {
    size_t stride = k_pool_class_sizes[pc];
    size_t count = TKY_SLAB_CHUNK_BYTES / stride;
    TkySlabChunk* chunk = (TkySlabChunk*)malloc(sizeof(TkySlabChunk) + TKY_SLAB_CHUNK_BYTES);
    if (!chunk) {
        fprintf(stderr, "tky_rt: out of memory allocating %u-byte slab chunk\n", (unsigned)TKY_SLAB_CHUNK_BYTES);
        abort();
    }
    pthread_mutex_lock(&g_tls_mu);
    chunk->next = g_slab_chunks;
    g_slab_chunks = chunk;
    pthread_mutex_unlock(&g_tls_mu);

    uint8_t* start = (uint8_t*)(chunk + 1);
    void* head = tls->freelists[pc];
    for (size_t i = count - 1U; i >= 1U; i--) {
        TkyFreeNode* node = (TkyFreeNode*)(start + i * stride);
        node->next = (TkyFreeNode*)head;
        node->from_slab = 1U;
        head = node;
    }
    tls->freelists[pc] = head;
    tls->freelist_counts[pc] += (uint32_t)(count - 1U);
    return start;
}

static void* tky_alloc_obj_inner(size_t size, uint32_t kind, uint32_t tag, void (*drop_fn)(TkyObjHeader*), bool zero_body) {
    if (size > SIZE_MAX - sizeof(TkyObjMeta)) {
        fprintf(stderr, "tky_rt: object allocation size overflow\n");
        abort();
    }
    size_t total = sizeof(TkyObjMeta) + size;
    uint8_t pc = tky_size_to_pool_class(total);
    TkyTlsState* tls = tky_tls_get();
    void* base = NULL;
    uint8_t from_slab = 0U;
    if (__builtin_expect(pc > 0U, 1)) {
        if (__builtin_expect(tls->freelists[pc] != NULL, 1)) {
            TkyFreeNode* node = (TkyFreeNode*)tls->freelists[pc];
            tls->freelists[pc] = node->next;
            from_slab = node->from_slab;
            tls->freelist_counts[pc] -= 1U;
            base = node;
        } else {
            base = tky_slab_refill(tls, pc);
            from_slab = 1U;
        }
        if (zero_body && size > sizeof(TkyObjHeader)) {
            memset((uint8_t*)base + sizeof(TkyObjMeta) + sizeof(TkyObjHeader), 0, size - sizeof(TkyObjHeader));
        }
    } else {
        base = zero_body ? calloc(1, total) : malloc(total);
        if (!base) {
            fprintf(stderr, "tky_rt: out of memory allocating %zu bytes\n", total);
            abort();
        }
    }
    TkyObjMeta* meta = (TkyObjMeta*)base;
    meta->shared = 0U;
    meta->pool_class = pc;
    meta->base_offset = (uint16_t)sizeof(TkyObjMeta);
    meta->_meta_pad = from_slab;
    meta->_meta_pad2 = 0U;

    TkyObjHeader* obj = (TkyObjHeader*)((uint8_t*)base + sizeof(TkyObjMeta));
    obj->rc_local = 1U;
    obj->kind = kind;
    obj->tag = tag;
    obj->drop_fn = drop_fn;

#if TKY_RT_STATS
    int64_t cur = atomic_load_explicit(&tls->live_delta, memory_order_relaxed);
    atomic_store_explicit(&tls->live_delta, cur + 1, memory_order_relaxed);
#endif
    return obj;
}

static void* tky_alloc_obj(size_t size, uint32_t kind, uint32_t tag, void (*drop_fn)(TkyObjHeader*)) {
    return tky_alloc_obj_inner(size, kind, tag, drop_fn, true);
}

static void* tky_alloc_obj_uninit(size_t size, uint32_t kind, uint32_t tag, void (*drop_fn)(TkyObjHeader*)) {
    return tky_alloc_obj_inner(size, kind, tag, drop_fn, false);
}

void tky_box_drop(TkyObjHeader* obj);

void tky_obj_drop_slow(TkyObjHeader* obj) {
    TkyTlsState* tls = NULL;
    while (obj != NULL) {
        TkyObjHeader* tail_next = NULL;
        if (__builtin_expect(obj->drop_fn == tky_box_drop, 1)) {
            TkyBox* b = (TkyBox*)obj;
            uint32_t n = b->len;
            for (uint32_t i = 0; i < n; i++) {
                TkyVal fv = b->fields[i];
                if (fv.tag == TKY_TAG_OBJ && fv.obj != NULL) {
                    TkyObjHeader* child = fv.obj;
                    uint8_t csh = tky_obj_meta(child)->shared;
                    if (__builtin_expect(csh == TKY_SHARED_LOCAL, 1)) {
                        uint64_t next_rc = child->rc_local - 1U;
                        child->rc_local = next_rc;
                        if (next_rc == 0U) {
                            if (tail_next != NULL) {
                                tky_obj_drop_slow(tail_next);
                            }
                            tail_next = child;
                        }
                    } else if (csh == TKY_SHARED_ATOMIC) {
                        if (atomic_fetch_sub_explicit(&child->rc, 1U, memory_order_acq_rel) == 1U) {
                            if (tail_next != NULL) {
                                tky_obj_drop_slow(tail_next);
                            }
                            tail_next = child;
                        }
                    }
                }
            }
        } else if (obj->drop_fn) {
            obj->drop_fn(obj);
        }
        TkyObjMeta* meta = tky_obj_meta(obj);
        uint8_t pc = meta->pool_class;
        uint8_t from_slab = (uint8_t)(meta->_meta_pad & 1U);
        uint16_t base_off = meta->base_offset;
        if (base_off == 0U) {
            base_off = (uint16_t)sizeof(TkyObjMeta);
        }
        void* base = (uint8_t*)obj - base_off;
        if (tls == NULL) {
            tls = tky_tls_get();
        }
#if TKY_RT_STATS
        int64_t cur = atomic_load_explicit(&tls->live_delta, memory_order_relaxed);
        atomic_store_explicit(&tls->live_delta, cur - 1, memory_order_relaxed);
#endif
        if (pc > 0U && pc < TKY_POOL_CLASSES && tls->freelist_counts[pc] < TKY_POOL_MAX_PER_CLASS) {
            TkyFreeNode* node = (TkyFreeNode*)base;
            node->next = (TkyFreeNode*)tls->freelists[pc];
            node->from_slab = from_slab;
            tls->freelists[pc] = node;
            tls->freelist_counts[pc] += 1U;
        } else if (!from_slab) {
            free(base);
        }
        obj = tail_next;
    }
}

void tky_rt_retain_obj_shared(TkyObjHeader* obj) {
    if (obj != NULL && tky_obj_meta(obj)->shared == TKY_SHARED_ATOMIC) {
        atomic_fetch_add_explicit(&obj->rc, 1U, memory_order_relaxed);
    }
}

void tky_rt_release_obj_shared(TkyObjHeader* obj) {
    if (obj != NULL && tky_obj_meta(obj)->shared == TKY_SHARED_ATOMIC) {
        if (atomic_fetch_sub_explicit(&obj->rc, 1U, memory_order_acq_rel) == 1U) {
            tky_obj_drop_slow(obj);
        }
    }
}

_Noreturn void tky_bounds_trap(const char* kind, int64_t idx, int64_t len) {
    fprintf(stderr, "tky_rt: %s index out of bounds (idx=%" PRId64 ", len=%" PRId64 ")\n", kind, idx, len);
    abort();
}

_Noreturn void tky_div_zero_trap(void) {
    fprintf(stderr, "tky_rt: integer division or modulo overflow/by zero\n");
    abort();
}

_Noreturn void tky_oom_abort(const char* context) {
    fprintf(stderr, "tky_rt: out of memory in %s\n", context ? context : "allocation");
    abort();
}

_Noreturn void tky_parse_trap(const char* kind, const char* raw, size_t len) {
    size_t shown = len > 64U ? 64U : len;
    fprintf(
        stderr,
        "tky_rt: failed to parse %s from \"%.*s\"%s\n",
        kind ? kind : "value",
        (int)shown,
        raw ? raw : "",
        len > 64U ? "..." : ""
    );
    abort();
}

static void* tky_xmalloc(size_t size, const char* context) {
    void* p = malloc(size == 0U ? 1U : size);
    if (!p) {
        tky_oom_abort(context);
    }
    return p;
}

static void* tky_xcalloc(size_t count, size_t elem_size, const char* context) {
    if (count == 0U || elem_size == 0U) {
        return NULL;
    }
    if (count > SIZE_MAX / elem_size) {
        tky_oom_abort(context);
    }
    void* p = calloc(count, elem_size);
    if (!p) {
        tky_oom_abort(context);
    }
    return p;
}

static void* tky_xrealloc_array(void* ptr, size_t count, size_t elem_size, const char* context) {
    if (elem_size == 0U || count > SIZE_MAX / elem_size) {
        tky_oom_abort(context);
    }
    size_t bytes = count * elem_size;
    void* p = realloc(ptr, bytes == 0U ? 1U : bytes);
    if (!p) {
        tky_oom_abort(context);
    }
    return p;
}

static char* tky_xstrdup(const char* s, const char* context) {
    char* p = strdup(s);
    if (!p) {
        tky_oom_abort(context);
    }
    return p;
}

static inline int8_t tky_bits_to_i8(uint8_t u) {
    int8_t s;
    memcpy(&s, &u, sizeof(s));
    return s;
}

static inline int16_t tky_bits_to_i16(uint16_t u) {
    int16_t s;
    memcpy(&s, &u, sizeof(s));
    return s;
}

static inline int32_t tky_bits_to_i32(uint32_t u) {
    int32_t s;
    memcpy(&s, &u, sizeof(s));
    return s;
}

static inline int64_t tky_bits_to_i64(uint64_t u) {
    int64_t s;
    memcpy(&s, &u, sizeof(s));
    return s;
}

TkyVal tky_int_unsafe_div(TkyVal a, TkyVal b, int64_t mode) {
    switch (mode) {
        case -8: {
            int8_t x = tky_bits_to_i8((uint8_t)(uint64_t)a.i64);
            int8_t y = tky_bits_to_i8((uint8_t)(uint64_t)b.i64);
            if (y == 0 || (x == INT8_MIN && y == -1)) tky_div_zero_trap();
            return tky_int((int64_t)(int8_t)((int32_t)x / (int32_t)y));
        }
        case -16: {
            int16_t x = tky_bits_to_i16((uint16_t)(uint64_t)a.i64);
            int16_t y = tky_bits_to_i16((uint16_t)(uint64_t)b.i64);
            if (y == 0 || (x == INT16_MIN && y == -1)) tky_div_zero_trap();
            return tky_int((int64_t)(int16_t)((int32_t)x / (int32_t)y));
        }
        case -32: {
            int32_t x = tky_bits_to_i32((uint32_t)(uint64_t)a.i64);
            int32_t y = tky_bits_to_i32((uint32_t)(uint64_t)b.i64);
            if (y == 0 || (x == INT32_MIN && y == -1)) tky_div_zero_trap();
            return tky_int((int64_t)(x / y));
        }
        case 8: {
            uint8_t x = (uint8_t)a.u64;
            uint8_t y = (uint8_t)b.u64;
            if (y == 0U) tky_div_zero_trap();
            return tky_uint((uint64_t)(uint8_t)((uint32_t)x / (uint32_t)y));
        }
        case 16: {
            uint16_t x = (uint16_t)a.u64;
            uint16_t y = (uint16_t)b.u64;
            if (y == 0U) tky_div_zero_trap();
            return tky_uint((uint64_t)(uint16_t)((uint32_t)x / (uint32_t)y));
        }
        case 32: {
            uint32_t x = (uint32_t)a.u64;
            uint32_t y = (uint32_t)b.u64;
            if (y == 0U) tky_div_zero_trap();
            return tky_uint((uint64_t)(x / y));
        }
        case 64: {
            uint64_t x = a.u64;
            uint64_t y = b.u64;
            if (y == 0U) tky_div_zero_trap();
            return tky_uint(x / y);
        }
        case -64:
        default: {
            int64_t x = a.i64;
            int64_t y = b.i64;
            if (y == 0 || (x == INT64_MIN && y == -1)) tky_div_zero_trap();
            return tky_int(x / y);
        }
    }
}

TkyVal tky_int_unsafe_mod(TkyVal a, TkyVal b, int64_t mode) {
    switch (mode) {
        case -8: {
            int8_t x = tky_bits_to_i8((uint8_t)(uint64_t)a.i64);
            int8_t y = tky_bits_to_i8((uint8_t)(uint64_t)b.i64);
            if (y == 0) tky_div_zero_trap();
            if (x == INT8_MIN && y == -1) return tky_int(0);
            return tky_int((int64_t)(int8_t)((int32_t)x % (int32_t)y));
        }
        case -16: {
            int16_t x = tky_bits_to_i16((uint16_t)(uint64_t)a.i64);
            int16_t y = tky_bits_to_i16((uint16_t)(uint64_t)b.i64);
            if (y == 0) tky_div_zero_trap();
            if (x == INT16_MIN && y == -1) return tky_int(0);
            return tky_int((int64_t)(int16_t)((int32_t)x % (int32_t)y));
        }
        case -32: {
            int32_t x = tky_bits_to_i32((uint32_t)(uint64_t)a.i64);
            int32_t y = tky_bits_to_i32((uint32_t)(uint64_t)b.i64);
            if (y == 0) tky_div_zero_trap();
            if (x == INT32_MIN && y == -1) return tky_int(0);
            return tky_int((int64_t)(x % y));
        }
        case 8: {
            uint8_t x = (uint8_t)a.u64;
            uint8_t y = (uint8_t)b.u64;
            if (y == 0U) tky_div_zero_trap();
            return tky_uint((uint64_t)(uint8_t)((uint32_t)x % (uint32_t)y));
        }
        case 16: {
            uint16_t x = (uint16_t)a.u64;
            uint16_t y = (uint16_t)b.u64;
            if (y == 0U) tky_div_zero_trap();
            return tky_uint((uint64_t)(uint16_t)((uint32_t)x % (uint32_t)y));
        }
        case 32: {
            uint32_t x = (uint32_t)a.u64;
            uint32_t y = (uint32_t)b.u64;
            if (y == 0U) tky_div_zero_trap();
            return tky_uint((uint64_t)(x % y));
        }
        case 64: {
            uint64_t x = a.u64;
            uint64_t y = b.u64;
            if (y == 0U) tky_div_zero_trap();
            return tky_uint(x % y);
        }
        case -64:
        default: {
            int64_t x = a.i64;
            int64_t y = b.i64;
            if (y == 0) tky_div_zero_trap();
            if (x == INT64_MIN && y == -1) return tky_int(0);
            return tky_int(x % y);
        }
    }
}

TkyVal tky_int_wrapping_shl(TkyVal a, int64_t shift, int64_t mode) {
    switch (mode) {
        case -8: {
            uint32_t k = (uint32_t)((uint64_t)shift & 7ULL);
            uint32_t u = (uint32_t)(uint8_t)(uint64_t)a.i64;
            uint8_t r = (uint8_t)((u << k) & 0xFFU);
            return tky_int((int64_t)tky_bits_to_i8(r));
        }
        case -16: {
            uint32_t k = (uint32_t)((uint64_t)shift & 15ULL);
            uint32_t u = (uint32_t)(uint16_t)(uint64_t)a.i64;
            uint16_t r = (uint16_t)((u << k) & 0xFFFFU);
            return tky_int((int64_t)tky_bits_to_i16(r));
        }
        case -32: {
            uint32_t k = (uint32_t)((uint64_t)shift & 31ULL);
            uint32_t u = (uint32_t)(uint64_t)a.i64;
            uint32_t r = u << k;
            return tky_int((int64_t)tky_bits_to_i32(r));
        }
        case 8: {
            uint32_t k = (uint32_t)((uint64_t)shift & 7ULL);
            uint32_t u = (uint32_t)(uint8_t)a.u64;
            uint8_t r = (uint8_t)((u << k) & 0xFFU);
            return tky_uint((uint64_t)r);
        }
        case 16: {
            uint32_t k = (uint32_t)((uint64_t)shift & 15ULL);
            uint32_t u = (uint32_t)(uint16_t)a.u64;
            uint16_t r = (uint16_t)((u << k) & 0xFFFFU);
            return tky_uint((uint64_t)r);
        }
        case 32: {
            uint32_t k = (uint32_t)((uint64_t)shift & 31ULL);
            uint32_t u = (uint32_t)a.u64;
            return tky_uint((uint64_t)(u << k));
        }
        case 64: {
            uint32_t k = (uint32_t)((uint64_t)shift & 63ULL);
            return tky_uint(a.u64 << k);
        }
        case -64:
        default: {
            uint32_t k = (uint32_t)((uint64_t)shift & 63ULL);
            uint64_t r = ((uint64_t)a.i64) << k;
            return tky_int(tky_bits_to_i64(r));
        }
    }
}

TkyVal tky_int_wrapping_shr(TkyVal a, int64_t shift, int64_t mode) {
    switch (mode) {
        case -8: {
            uint32_t k = (uint32_t)((uint64_t)shift & 7ULL);
            uint32_t u = (uint32_t)(uint8_t)(uint64_t)a.i64;
            uint32_t r = u >> k;
            if (k > 0U && (u & 0x80U) != 0U) {
                r |= (0xFFU << (8U - k)) & 0xFFU;
            }
            return tky_int((int64_t)tky_bits_to_i8((uint8_t)r));
        }
        case -16: {
            uint32_t k = (uint32_t)((uint64_t)shift & 15ULL);
            uint32_t u = (uint32_t)(uint16_t)(uint64_t)a.i64;
            uint32_t r = u >> k;
            if (k > 0U && (u & 0x8000U) != 0U) {
                r |= (0xFFFFU << (16U - k)) & 0xFFFFU;
            }
            return tky_int((int64_t)tky_bits_to_i16((uint16_t)r));
        }
        case -32: {
            uint32_t k = (uint32_t)((uint64_t)shift & 31ULL);
            uint32_t u = (uint32_t)(uint64_t)a.i64;
            uint32_t r = u >> k;
            if (k > 0U && (u & 0x80000000U) != 0U) {
                r |= (~0U) << (32U - k);
            }
            return tky_int((int64_t)tky_bits_to_i32(r));
        }
        case 8: {
            uint32_t k = (uint32_t)((uint64_t)shift & 7ULL);
            uint32_t u = (uint32_t)(uint8_t)a.u64;
            return tky_uint((uint64_t)(uint8_t)(u >> k));
        }
        case 16: {
            uint32_t k = (uint32_t)((uint64_t)shift & 15ULL);
            uint32_t u = (uint32_t)(uint16_t)a.u64;
            return tky_uint((uint64_t)(uint16_t)(u >> k));
        }
        case 32: {
            uint32_t k = (uint32_t)((uint64_t)shift & 31ULL);
            uint32_t u = (uint32_t)a.u64;
            return tky_uint((uint64_t)(u >> k));
        }
        case 64: {
            uint32_t k = (uint32_t)((uint64_t)shift & 63ULL);
            return tky_uint(a.u64 >> k);
        }
        case -64:
        default: {
            uint32_t k = (uint32_t)((uint64_t)shift & 63ULL);
            uint64_t u = (uint64_t)a.i64;
            uint64_t r = u >> k;
            if (k > 0U && (u & (1ULL << 63)) != 0ULL) {
                r |= (~0ULL) << (64U - k);
            }
            return tky_int(tky_bits_to_i64(r));
        }
    }
}

/* Non-inline FFI entrypoints forwarding directly to the inline Perceus/safepoint primitives */
TkyVal tky_rt_retain(TkyVal v) { return tky_retain(v); }
void tky_rt_release(TkyVal v) { tky_release(v); }
bool tky_rt_is_unique(TkyVal v) { return tky_is_unique(v); }
TkyStatus tky_rt_safepoint(TkyFiberCtx* ctx) { return tky_safepoint(ctx); }

/* ============================================================================
 * 2. Heap Value Types (String, Box/Record/ADT/Tuple/Error, List, Closure,
 *    Layer, Slab IBSL v1, Atomic Ref)
 * ========================================================================== */

/* TkyString struct definition exposed in tky_rt.h */

TkyVal tky_str_new(const char* data, size_t len) {
    TkyString* s = (TkyString*)tky_alloc_obj_uninit(sizeof(TkyString) + len + 1, TKY_OBJ_STRING, 0, NULL);
    s->len = len;
    if (len > 0 && data) {
        memcpy(s->data, data, len);
    }
    s->data[len] = '\0';
    return tky_obj(&s->hdr);
}

TkyVal tky_str_from_cstr(const char* cstr) {
    return tky_str_new(cstr, strlen(cstr));
}

const char* tky_str_cstr(TkyVal v) {
    if (v.tag == TKY_TAG_OBJ && v.obj && v.obj->kind == TKY_OBJ_STRING) {
        return ((TkyString*)v.obj)->data;
    }
    return "";
}

size_t tky_str_len(TkyVal v) {
    if (v.tag == TKY_TAG_OBJ && v.obj && v.obj->kind == TKY_OBJ_STRING) {
        return ((TkyString*)v.obj)->len;
    }
    return 0;
}

TkyVal tky_str_concat(TkyVal a, TkyVal b) {
    const char* sa = tky_str_cstr(a);
    size_t la = tky_str_len(a);
    const char* sb = tky_str_cstr(b);
    size_t lb = tky_str_len(b);
    TkyString* out = (TkyString*)tky_alloc_obj(sizeof(TkyString) + la + lb + 1, TKY_OBJ_STRING, 0, NULL);
    out->len = la + lb;
    if (la > 0) memcpy(out->data, sa, la);
    if (lb > 0) memcpy(out->data + la, sb, lb);
    out->data[la + lb] = '\0';
    return tky_obj(&out->hdr);
}

TkyVal tky_int_to_string(int64_t x) {
    char buf[32];
    int n = snprintf(buf, sizeof(buf), "%" PRId64, x);
    if (n < 0) n = 0;
    return tky_str_new(buf, (size_t)n);
}

int64_t tky_str_len_i64(TkyVal s) {
    return (int64_t)tky_str_len(s);
}

int64_t tky_str_byte_at(TkyVal s, int64_t idx) {
    size_t len = tky_str_len(s);
    if (idx < 0 || (size_t)idx >= len) return -1;
    const char* data = tky_str_cstr(s);
    return (int64_t)(unsigned char)data[(size_t)idx];
}

TkyVal tky_str_byte_at_opt(TkyVal s, int64_t idx) {
    if (s.tag != TKY_TAG_OBJ || !s.obj || s.obj->kind != TKY_OBJ_STRING) {
        return tky_option_none();
    }
    TkyString* str = (TkyString*)s.obj;
    if (idx < 0 || (uint64_t)idx >= (uint64_t)str->len) {
        return tky_option_none();
    }
    return tky_option_some(tky_int((int64_t)(unsigned char)str->data[(size_t)idx]));
}

int64_t tky_str_byte_at_or(TkyVal s, int64_t idx, int64_t def_val) {
    return tky_str_byte_at_or_inline(s, idx, def_val);
}

int64_t tky_str_unsafe_byte_at(TkyVal s, int64_t idx) {
    return tky_str_unsafe_byte_at_inline(s, idx);
}

TkyVal tky_str_slice(TkyVal s, int64_t start, int64_t end) {
    size_t len = tky_str_len(s);
    const char* data = tky_str_cstr(s);
    if (start < 0) start = 0;
    if (end < 0) end = 0;
    if ((size_t)start > len) start = (int64_t)len;
    if ((size_t)end > len) end = (int64_t)len;
    if (start >= end) return tky_str_new("", 0);
    if (start == 0 && (size_t)end == len && s.tag == TKY_TAG_OBJ && s.obj && s.obj->kind == TKY_OBJ_STRING) {
        return tky_retain(s);
    }
    return tky_str_new(data + (size_t)start, (size_t)(end - start));
}

TkyVal tky_str_slice_opt(TkyVal s, int64_t start, int64_t end) {
    if (s.tag != TKY_TAG_OBJ || !s.obj || s.obj->kind != TKY_OBJ_STRING) {
        return tky_option_none();
    }
    TkyString* str = (TkyString*)s.obj;
    if (start < 0 || end < start || (uint64_t)end > (uint64_t)str->len) {
        return tky_option_none();
    }
    TkyVal sub;
    if (start == 0 && (uint64_t)end == (uint64_t)str->len) {
        sub = tky_retain(s);
    } else {
        size_t slen = (size_t)((uint64_t)end - (uint64_t)start);
        sub = tky_str_new(str->data + (size_t)start, slen);
    }
    TkyVal opt = tky_option_some(sub);
    tky_release(sub);
    return opt;
}

TkyVal tky_str_slice_clamped(TkyVal s, int64_t start, int64_t end) {
    return tky_str_slice(s, start, end);
}

TkyVal tky_str_unsafe_slice(TkyVal s, int64_t start, int64_t end) {
    if (s.tag != TKY_TAG_OBJ || !s.obj || s.obj->kind != TKY_OBJ_STRING) {
        tky_bounds_trap("String", start, 0);
    }
    TkyString* str = (TkyString*)s.obj;
    if (start < 0 || end < start || (uint64_t)end > (uint64_t)str->len) {
        tky_bounds_trap("String", start, (int64_t)str->len);
    }
    if (start == 0 && (uint64_t)end == (uint64_t)str->len) {
        return tky_retain(s);
    }
    size_t slen = (size_t)((uint64_t)end - (uint64_t)start);
    return tky_str_new(str->data + (size_t)start, slen);
}

TkyVal tky_str_from_byte(int64_t b) {
    char c = (char)(b & 0xFF);
    return tky_str_new(&c, 1);
}

int64_t tky_str_parse_int(TkyVal s) {
    const char* data = tky_str_cstr(s);
    if (!data || data[0] == '\0') return 0;
    return (int64_t)strtoll(data, NULL, 10);
}

int64_t tky_str_index_of(TkyVal hay, TkyVal needle) {
    const char* h = tky_str_cstr(hay);
    size_t hlen = tky_str_len(hay);
    const char* n = tky_str_cstr(needle);
    size_t nlen = tky_str_len(needle);
    if (nlen == 0) return 0;
    if (nlen > hlen) return -1;
    if (nlen == 1) {
        const void* p = memchr(h, (unsigned char)n[0], hlen);
        return p ? (int64_t)((const char*)p - h) : -1;
    }
    unsigned char first = (unsigned char)n[0];
    unsigned char last = (unsigned char)n[nlen - 1];
    size_t limit = hlen - nlen;
    size_t pos = 0;
    while (pos <= limit) {
        const char* p = (const char*)memchr(h + pos, first, (limit - pos) + 1);
        if (!p) return -1;
        size_t idx = (size_t)(p - h);
        if ((unsigned char)h[idx + nlen - 1] == last &&
            (nlen == 2 || memcmp(p + 1, n + 1, nlen - 2) == 0)) {
            return (int64_t)idx;
        }
        pos = idx + 1;
    }
    return -1;
}

bool tky_str_contains(TkyVal hay, TkyVal needle) {
    return tky_str_index_of(hay, needle) >= 0;
}

bool tky_str_starts_with(TkyVal s, TkyVal prefix) {
    size_t slen = tky_str_len(s);
    size_t plen = tky_str_len(prefix);
    if (plen > slen) return false;
    return plen == 0 || memcmp(tky_str_cstr(s), tky_str_cstr(prefix), plen) == 0;
}

bool tky_str_ends_with(TkyVal s, TkyVal suffix) {
    size_t slen = tky_str_len(s);
    size_t suflen = tky_str_len(suffix);
    if (suflen > slen) return false;
    return suflen == 0 || memcmp(tky_str_cstr(s) + (slen - suflen), tky_str_cstr(suffix), suflen) == 0;
}

static bool is_ascii_ws(char c) {
    return c == ' ' || c == '\t' || c == '\r' || c == '\n';
}

static bool tky_str_parse_int_checked(const char* data, size_t len, int64_t* out) {
    if (!data) return false;
    size_t start = 0;
    while (start < len && is_ascii_ws(data[start])) start++;
    size_t end = len;
    while (end > start && is_ascii_ws(data[end - 1])) end--;
    if (start == end) return false;

    bool neg = false;
    if (data[start] == '-') {
        neg = true;
        start++;
    } else if (data[start] == '+') {
        start++;
    }
    if (start == end) return false;

    uint64_t max_mag = neg ? ((uint64_t)INT64_MAX + 1ULL) : (uint64_t)INT64_MAX;
    uint64_t acc = 0ULL;
    for (size_t i = start; i < end; i++) {
        unsigned char ch = (unsigned char)data[i];
        if (ch < (unsigned char)'0' || ch > (unsigned char)'9') {
            return false;
        }
        uint64_t digit = (uint64_t)(ch - (unsigned char)'0');
        if (acc > (max_mag - digit) / 10ULL) {
            return false;
        }
        acc = acc * 10ULL + digit;
    }

    if (neg) {
        if (acc == (uint64_t)INT64_MAX + 1ULL) {
            *out = INT64_MIN;
        } else {
            *out = -(int64_t)acc;
        }
    } else {
        *out = (int64_t)acc;
    }
    return true;
}

TkyVal tky_str_parse_int_opt(TkyVal s) {
    if (s.tag != TKY_TAG_OBJ || !s.obj || s.obj->kind != TKY_OBJ_STRING) {
        return tky_option_none();
    }
    TkyString* str = (TkyString*)s.obj;
    int64_t val = 0;
    if (!tky_str_parse_int_checked(str->data, str->len, &val)) {
        return tky_option_none();
    }
    return tky_option_some(tky_int(val));
}

int64_t tky_str_parse_int_or(TkyVal s, int64_t def_val) {
    if (s.tag != TKY_TAG_OBJ || !s.obj || s.obj->kind != TKY_OBJ_STRING) {
        return def_val;
    }
    TkyString* str = (TkyString*)s.obj;
    int64_t val = 0;
    if (!tky_str_parse_int_checked(str->data, str->len, &val)) {
        return def_val;
    }
    return val;
}

int64_t tky_str_unsafe_parse_int(TkyVal s) {
    if (s.tag != TKY_TAG_OBJ || !s.obj || s.obj->kind != TKY_OBJ_STRING) {
        tky_parse_trap("Int", "", 0);
    }
    TkyString* str = (TkyString*)s.obj;
    int64_t val = 0;
    if (!tky_str_parse_int_checked(str->data, str->len, &val)) {
        tky_parse_trap("Int", str->data, str->len);
    }
    return val;
}

TkyVal tky_str_trim(TkyVal s) {
    const char* data = tky_str_cstr(s);
    size_t len = tky_str_len(s);
    size_t start = 0;
    while (start < len && is_ascii_ws(data[start])) start++;
    size_t end = len;
    while (end > start && is_ascii_ws(data[end - 1])) end--;
    if (start == 0 && end == len) return tky_retain(s);
    return tky_str_new(data + start, end - start);
}

TkyVal tky_str_split(TkyVal s, TkyVal sep) {
    const char* data = tky_str_cstr(s);
    size_t len = tky_str_len(s);
    const char* sp = tky_str_cstr(sep);
    size_t spl = tky_str_len(sep);
    if (spl == 0) {
        TkyVal* elems = len > 0 ? (TkyVal*)tky_xcalloc(len, sizeof(TkyVal), "tky_str_split") : NULL;
        for (size_t i = 0; i < len; i++) {
            elems[i] = tky_str_new(data + i, 1);
        }
        TkyVal list = tky_list_new((uint32_t)len, elems);
        for (size_t i = 0; i < len; i++) tky_release(elems[i]);
        free(elems);
        return list;
    }
    size_t cap = 8;
    size_t count = 0;
    TkyVal* elems = (TkyVal*)tky_xcalloc(cap, sizeof(TkyVal), "tky_str_split");
    size_t start = 0;
    size_t i = 0;
    if (spl == 1) {
        int sep_ch = (unsigned char)sp[0];
        while (i < len) {
            const char* hit = (const char*)memchr(data + i, sep_ch, len - i);
            if (!hit) break;
            size_t pos = (size_t)(hit - data);
            if (count == cap) {
                if (cap > SIZE_MAX / 2U) tky_oom_abort("tky_str_split");
                cap *= 2U;
                elems = (TkyVal*)tky_xrealloc_array(elems, cap, sizeof(TkyVal), "tky_str_split");
            }
            elems[count++] = tky_str_new(data + start, pos - start);
            i = pos + 1;
            start = i;
        }
    } else {
        while (i + spl <= len) {
            if (memcmp(data + i, sp, spl) == 0) {
                if (count == cap) {
                    if (cap > SIZE_MAX / 2U) tky_oom_abort("tky_str_split");
                    cap *= 2U;
                    elems = (TkyVal*)tky_xrealloc_array(elems, cap, sizeof(TkyVal), "tky_str_split");
                }
                elems[count++] = tky_str_new(data + start, i - start);
                i += spl;
                start = i;
            } else {
                i++;
            }
        }
    }
    if (count == cap) {
        if (cap > SIZE_MAX / 2U) tky_oom_abort("tky_str_split");
        cap *= 2U;
        elems = (TkyVal*)tky_xrealloc_array(elems, cap, sizeof(TkyVal), "tky_str_split");
    }
    elems[count++] = tky_str_new(data + start, len - start);
    TkyVal list = tky_list_new((uint32_t)count, elems);
    for (size_t j = 0; j < count; j++) tky_release(elems[j]);
    free(elems);
    return list;
}

/* Buf (growable byte & string builder) — struct defined in tky_rt.h */
static void tky_buf_drop(TkyObjHeader* obj) {
    TkyBuf* b = (TkyBuf*)obj;
    free(b->data);
    b->data = NULL;
    b->len = 0;
    b->cap = 0;
}

static void* tky_alloc_aligned64(size_t size) {
    if (size == 0) return NULL;
    void* mem = NULL;
    if (posix_memalign(&mem, TKY_SIMD_ALIGN, size) != 0 || !mem) {
        tky_oom_abort("tky_alloc_aligned64");
    }
    return mem;
}

static void tky_buf_reserve(TkyBuf* b, size_t extra) {
    if (extra > SIZE_MAX - b->len) {
        tky_oom_abort("tky_buf_reserve");
    }
    size_t needed = b->len + extra;
    if (needed <= b->cap) return;
    size_t ncap = b->cap == 0 ? 64 : b->cap;
    while (ncap < needed) {
        if (ncap > SIZE_MAX / 2) {
            ncap = needed;
            break;
        }
        ncap *= 2;
    }
    uint8_t* ndata = (uint8_t*)tky_alloc_aligned64(ncap);
    if (!ndata) {
        tky_oom_abort("tky_buf_reserve");
    }
    if (b->data != NULL && b->len > 0) {
        memcpy(ndata, b->data, b->len);
    }
    free(b->data);
    b->data = ndata;
    b->cap = ncap;
}

/* Vec (growable dynamic array with Perceus RC) — struct defined in tky_rt.h */
static void tky_vec_drop(TkyObjHeader* obj) {
    TkyVec* v = (TkyVec*)obj;
    for (size_t i = 0; i < v->len; i++) {
        tky_release(v->data[i]);
    }
    free(v->data);
    v->data = NULL;
    v->len = 0;
    v->cap = 0;
}

/* Map (string-keyed open-addressing hash map with Perceus RC) */
typedef struct {
    uint8_t state; /* 0 = empty, 1 = occupied, 2 = tombstone */
    TkyVal key;
    TkyVal val;
} TkyMapSlot;

typedef struct {
    TkyObjHeader hdr;
    size_t len;
    size_t used;
    size_t cap;
    TkyMapSlot* slots;
} TkyMap;

static uint32_t tky_fnv1a(const char* data, size_t len) {
    uint32_t h = 2166136261U;
    for (size_t i = 0; i < len; i++) {
        h ^= (uint32_t)(unsigned char)data[i];
        h *= 16777619U;
    }
    return h;
}

static void tky_map_drop(TkyObjHeader* obj) {
    TkyMap* m = (TkyMap*)obj;
    for (size_t i = 0; i < m->cap; i++) {
        if (m->slots[i].state == 1) {
            tky_release(m->slots[i].key);
            tky_release(m->slots[i].val);
        }
    }
    free(m->slots);
    m->slots = NULL;
    m->len = 0;
    m->used = 0;
    m->cap = 0;
}

/* Fs, Env, Proc */
static int g_argc = 0;
static char** g_argv = NULL;

void tky_set_args(int argc, char** argv) {
    g_argc = argc;
    g_argv = argv;
}

static TkyStatus tky_make_io_error(const char* msg, TkyOutcome* out) {
    TkyVal s = tky_str_from_cstr(msg ? msg : "io error");
    out->value = tky_box_new(TKY_OBJ_ERROR, TKY_BUILTIN_IO_ERROR_TAG, 1, &s);
    tky_release(s);
    return TKY_DONE_ERR;
}

TkyStatus tky_fs_read_file(TkyVal path, TkyOutcome* out) {
    const char* p = tky_str_cstr(path);
    FILE* f = fopen(p, "rb");
    if (!f) {
        char buf[512];
        snprintf(buf, sizeof(buf), "failed to open file '%s': %s", p, strerror(errno));
        return tky_make_io_error(buf, out);
    }
    if (fseek(f, 0, SEEK_END) != 0) {
        fclose(f);
        return tky_make_io_error("fseek failed", out);
    }
    long sz = ftell(f);
    if (sz < 0) {
        fclose(f);
        return tky_make_io_error("ftell failed", out);
    }
    rewind(f);
    char* data = (char*)malloc((size_t)sz + 1);
    if (!data) {
        fclose(f);
        return tky_make_io_error("out of memory reading file", out);
    }
    size_t nread = sz > 0 ? fread(data, 1, (size_t)sz, f) : 0;
    fclose(f);
    data[nread] = '\0';
    out->value = tky_str_new(data, nread);
    free(data);
    return TKY_DONE_OK;
}

static _Atomic uint64_t g_tmp_seq = 1U;

static void tky_format_tmp_path(const char* p, char* out, size_t cap) {
    uint64_t seq = atomic_fetch_add_explicit(&g_tmp_seq, 1U, memory_order_relaxed);
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    uint64_t mix = ((uint64_t)(uintptr_t)&seq) ^ ((uint64_t)ts.tv_nsec * 2654435761ULL) ^ (seq * 0x9e3779b97f4a7c15ULL);
    snprintf(out, cap, "%s.tmp.%lu.%" PRIu64 ".%08" PRIx64, p, (unsigned long)getpid(), seq, (uint64_t)(mix & 0xffffffffULL));
}

static bool tky_write_all_fd(int fd, const uint8_t* data, size_t len) {
    size_t off = 0;
    while (off < len) {
        ssize_t n = write(fd, data + off, len - off);
        if (n < 0) {
            if (errno == EINTR) continue;
            return false;
        }
        off += (size_t)n;
    }
    return true;
}

static bool tky_fs_write_bytes_atomic(const char* p, const uint8_t* data, size_t len, char* errbuf, size_t errcap) {
    bool preserve_mode = false;
    mode_t existing_mode = 0644;
    struct stat st;
    if (stat(p, &st) == 0) {
        if (!S_ISREG(st.st_mode)) {
            FILE* f = fopen(p, "wb");
            if (!f) {
                snprintf(errbuf, errcap, "failed to write file '%s': %s", p, strerror(errno));
                return false;
            }
            if (len > 0 && fwrite(data, 1, len, f) != len) {
                int saved = errno;
                fclose(f);
                snprintf(errbuf, errcap, "fwrite failed for '%s': %s", p, strerror(saved));
                return false;
            }
            if (fclose(f) != 0) {
                snprintf(errbuf, errcap, "fclose failed for '%s': %s", p, strerror(errno));
                return false;
            }
            return true;
        }
        preserve_mode = true;
        existing_mode = st.st_mode & 0777;
    }

    size_t plen = strlen(p);
    size_t tcap = plen + 96U;
    char* tmp = (char*)malloc(tcap);
    if (!tmp) {
        snprintf(errbuf, errcap, "out of memory allocating temp path for '%s'", p);
        return false;
    }
    int fd = -1;
    for (int attempt = 0; attempt < 16; attempt++) {
        tky_format_tmp_path(p, tmp, tcap);
        fd = open(tmp, O_WRONLY | O_CREAT | O_EXCL, preserve_mode ? existing_mode : 0644);
        if (fd >= 0) break;
        if (errno != EEXIST) break;
    }
    if (fd < 0) {
        int saved = errno;
        snprintf(errbuf, errcap, "failed to create temp file for '%s': %s", p, strerror(saved));
        free(tmp);
        return false;
    }
    if (preserve_mode) {
        (void)fchmod(fd, existing_mode);
    }
    if (len > 0 && !tky_write_all_fd(fd, data, len)) {
        int saved = errno;
        close(fd);
        unlink(tmp);
        snprintf(errbuf, errcap, "write failed for '%s': %s", p, strerror(saved));
        free(tmp);
        return false;
    }
    if (close(fd) != 0) {
        int saved = errno;
        unlink(tmp);
        snprintf(errbuf, errcap, "close failed for '%s': %s", p, strerror(saved));
        free(tmp);
        return false;
    }
    if (rename(tmp, p) != 0) {
        int saved = errno;
        unlink(tmp);
        snprintf(errbuf, errcap, "rename failed for '%s': %s", p, strerror(saved));
        free(tmp);
        return false;
    }
    free(tmp);
    return true;
}

TkyStatus tky_fs_write_file(TkyVal path, TkyVal content, TkyOutcome* out) {
    const char* p = tky_str_cstr(path);
    size_t len = tky_str_len(content);
    const uint8_t* bytes = (const uint8_t*)tky_str_cstr(content);
    char errbuf[512];
    if (!tky_fs_write_bytes_atomic(p, bytes, len, errbuf, sizeof(errbuf))) {
        return tky_make_io_error(errbuf, out);
    }
    out->value = tky_unit();
    return TKY_DONE_OK;
}

TkyStatus tky_fs_write_buffer(TkyVal path, TkyVal buf, TkyOutcome* out) {
    const char* p = tky_str_cstr(path);
    const uint8_t* bytes = NULL;
    size_t len = 0;
    if (buf.tag == TKY_TAG_OBJ && buf.obj && buf.obj->kind == TKY_OBJ_MUT_BUF) {
        TkyBuf* b = (TkyBuf*)buf.obj;
        bytes = b->data;
        len = b->len;
    }
    char errbuf[512];
    if (!tky_fs_write_bytes_atomic(p, bytes, len, errbuf, sizeof(errbuf))) {
        return tky_make_io_error(errbuf, out);
    }
    out->value = tky_unit();
    return TKY_DONE_OK;
}

static TkyVec* tky_arr_alloc(uint32_t kind, size_t cap);

static TkyVal tky_stat_to_array(const struct stat* st, int rc) {
    TkyVec* v = tky_arr_alloc(TKY_OBJ_ARRAY, 9);
    v->len = 9;
    if (rc != 0) {
        for (size_t i = 0; i < 9; i++) {
            v->data[i] = tky_int(0);
        }
        return tky_obj(&v->hdr);
    }
    int64_t kind = 4;
    if (S_ISREG(st->st_mode)) kind = 1;
    else if (S_ISDIR(st->st_mode)) kind = 2;
    else if (S_ISLNK(st->st_mode)) kind = 3;
    int64_t size_bytes = (int64_t)st->st_size;
#if defined(_WIN32)
    int64_t disk_bytes = size_bytes;
    int64_t mtime_ms = (int64_t)st->st_mtime * 1000LL;
#elif defined(__APPLE__)
    int64_t disk_bytes = (int64_t)st->st_blocks * 512LL;
    int64_t mtime_ms = (int64_t)st->st_mtimespec.tv_sec * 1000LL +
                       (int64_t)(st->st_mtimespec.tv_nsec / 1000000L);
#else
    int64_t disk_bytes = (int64_t)st->st_blocks * 512LL;
    int64_t mtime_ms = (int64_t)st->st_mtim.tv_sec * 1000LL +
                       (int64_t)(st->st_mtim.tv_nsec / 1000000L);
#endif
    v->data[0] = tky_int(1);
    v->data[1] = tky_int(kind);
    v->data[2] = tky_int(size_bytes);
    v->data[3] = tky_int(disk_bytes);
    v->data[4] = tky_int((int64_t)st->st_dev);
    v->data[5] = tky_int((int64_t)st->st_ino);
    v->data[6] = tky_int((int64_t)st->st_nlink);
    v->data[7] = tky_int((int64_t)st->st_mode);
    v->data[8] = tky_int(mtime_ms);
    return tky_obj(&v->hdr);
}

TkyVal tky_fs_lstat(TkyVal path) {
    struct stat st;
    int rc = lstat(tky_str_cstr(path), &st);
    return tky_stat_to_array(&st, rc);
}

TkyVal tky_fs_stat(TkyVal path) {
    struct stat st;
    int rc = stat(tky_str_cstr(path), &st);
    return tky_stat_to_array(&st, rc);
}

TkyStatus tky_fs_list_dir_types(TkyVal path, TkyOutcome* out) {
    const char* p = tky_str_cstr(path);
    DIR* d = opendir(p);
    if (!d) {
        char msg[512];
        snprintf(msg, sizeof(msg), "failed to open dir '%s': %s", p, strerror(errno));
        return tky_make_io_error(msg, out);
    }
    TkyVec* v = tky_arr_alloc(TKY_OBJ_ARRAY, 16);
    struct dirent* ent;
    while ((ent = readdir(d)) != NULL) {
        if (strcmp(ent->d_name, ".") == 0 || strcmp(ent->d_name, "..") == 0) continue;
        char kch = '0';
#if defined(DT_REG) && defined(DT_DIR) && defined(DT_LNK)
        switch (ent->d_type) {
            case DT_REG: kch = '1'; break;
            case DT_DIR: kch = '2'; break;
            case DT_LNK: kch = '3'; break;
            case DT_FIFO:
            case DT_CHR:
            case DT_BLK:
            case DT_SOCK: kch = '4'; break;
            default: kch = '0'; break;
        }
#endif
        size_t nlen = strlen(ent->d_name);
        TkyString* s = (TkyString*)tky_alloc_obj_uninit(sizeof(TkyString) + 1 + nlen + 1, TKY_OBJ_STRING, 0, NULL);
        s->len = 1 + nlen;
        s->data[0] = kch;
        if (nlen > 0) memcpy(s->data + 1, ent->d_name, nlen);
        s->data[1 + nlen] = '\0';
        if (v->len == v->cap) {
            if (v->cap > (SIZE_MAX / sizeof(TkyVal)) / 2U) {
                tky_release_obj(&s->hdr);
                tky_release_obj(&v->hdr);
                closedir(d);
                return tky_make_io_error("out of memory in listDirTypes", out);
            }
            size_t ncap = v->cap == 0 ? 16 : v->cap * 2;
            TkyVal* ndata = (TkyVal*)realloc(v->data, ncap * sizeof(TkyVal));
            if (!ndata) {
                tky_release_obj(&s->hdr);
                tky_release_obj(&v->hdr);
                closedir(d);
                return tky_make_io_error("out of memory in listDirTypes", out);
            }
            v->data = ndata;
            v->cap = ncap;
        }
        v->data[v->len++] = tky_obj(&s->hdr);
    }
    closedir(d);
    out->value = tky_obj(&v->hdr);
    return TKY_DONE_OK;
}

static void tky_buf_put_u16_le(TkyBuf* b, uint16_t v) {
    tky_buf_reserve(b, 2);
    b->data[b->len++] = (uint8_t)(v & 0xFFU);
    b->data[b->len++] = (uint8_t)((v >> 8) & 0xFFU);
}

static void tky_buf_put_u32_le(TkyBuf* b, uint32_t v) {
    tky_buf_reserve(b, 4);
    b->data[b->len++] = (uint8_t)(v & 0xFFU);
    b->data[b->len++] = (uint8_t)((v >> 8) & 0xFFU);
    b->data[b->len++] = (uint8_t)((v >> 16) & 0xFFU);
    b->data[b->len++] = (uint8_t)((v >> 24) & 0xFFU);
}

static void tky_buf_put_i64_le(TkyBuf* b, int64_t sv) {
    uint64_t v = (uint64_t)sv;
    tky_buf_reserve(b, 8);
    for (int i = 0; i < 8; i++) {
        b->data[b->len++] = (uint8_t)((v >> (i * 8)) & 0xFFU);
    }
}

TkyStatus tky_fs_list_dir_lstat(TkyVal path, TkyOutcome* out) {
    const char* p = tky_str_cstr(path);
    DIR* d = opendir(p);
    if (!d) {
        char msg[512];
        snprintf(msg, sizeof(msg), "failed to open dir '%s': %s", p, strerror(errno));
        return tky_make_io_error(msg, out);
    }
    int dfd = dirfd(d);
    if (dfd < 0) {
        closedir(d);
        return tky_make_io_error("dirfd failed in listDirLstat", out);
    }
    TkyVal bval = tky_mut_buf_with_capacity(4096);
    TkyBuf* b = (TkyBuf*)bval.obj;
    tky_buf_put_u32_le(b, 0U);
    uint32_t count = 0U;
    struct dirent* ent;
    while ((ent = readdir(d)) != NULL) {
        if (strcmp(ent->d_name, ".") == 0 || strcmp(ent->d_name, "..") == 0) continue;
        size_t nlen = strlen(ent->d_name);
        if (nlen > 65535U) continue;
        struct stat st;
        if (fstatat(dfd, ent->d_name, &st, AT_SYMLINK_NOFOLLOW) != 0) continue;
        uint8_t kind = 4U;
        if (S_ISREG(st.st_mode)) kind = 1U;
        else if (S_ISDIR(st.st_mode)) kind = 2U;
        else if (S_ISLNK(st.st_mode)) kind = 3U;
        int64_t size_bytes = (int64_t)st.st_size;
#if defined(_WIN32)
        int64_t disk_bytes = size_bytes;
        int64_t mtime_ms = (int64_t)st.st_mtime * 1000LL;
#elif defined(__APPLE__)
        int64_t disk_bytes = (int64_t)st.st_blocks * 512LL;
        int64_t mtime_ms = (int64_t)st.st_mtimespec.tv_sec * 1000LL +
                           (int64_t)(st.st_mtimespec.tv_nsec / 1000000L);
#else
        int64_t disk_bytes = (int64_t)st.st_blocks * 512LL;
        int64_t mtime_ms = (int64_t)st.st_mtim.tv_sec * 1000LL +
                           (int64_t)(st.st_mtim.tv_nsec / 1000000L);
#endif
        tky_buf_put_u16_le(b, (uint16_t)nlen);
        if (nlen > 0) {
            tky_buf_reserve(b, nlen);
            memcpy(b->data + b->len, ent->d_name, nlen);
            b->len += nlen;
        }
        tky_buf_reserve(b, 1);
        b->data[b->len++] = kind;
        tky_buf_put_i64_le(b, size_bytes);
        tky_buf_put_i64_le(b, disk_bytes);
        tky_buf_put_i64_le(b, (int64_t)st.st_dev);
        tky_buf_put_i64_le(b, (int64_t)st.st_ino);
        tky_buf_put_i64_le(b, (int64_t)st.st_nlink);
        tky_buf_put_i64_le(b, (int64_t)st.st_mode);
        tky_buf_put_i64_le(b, mtime_ms);
        count++;
    }
    closedir(d);
    b->data[0] = (uint8_t)(count & 0xFFU);
    b->data[1] = (uint8_t)((count >> 8) & 0xFFU);
    b->data[2] = (uint8_t)((count >> 16) & 0xFFU);
    b->data[3] = (uint8_t)((count >> 24) & 0xFFU);
    out->value = bval;
    return TKY_DONE_OK;
}

TkyStatus tky_fs_read_bytes(TkyVal path, TkyOutcome* out) {
    const char* p = tky_str_cstr(path);
    FILE* f = fopen(p, "rb");
    if (!f) {
        char msg[512];
        snprintf(msg, sizeof(msg), "failed to open file '%s': %s", p, strerror(errno));
        return tky_make_io_error(msg, out);
    }
    struct stat st;
    if (fstat(fileno(f), &st) == 0 && S_ISDIR(st.st_mode)) {
        fclose(f);
        char msg[512];
        snprintf(msg, sizeof(msg), "failed to read bytes '%s': is a directory", p);
        return tky_make_io_error(msg, out);
    }
    int64_t hint = (fstat(fileno(f), &st) == 0 && S_ISREG(st.st_mode) && st.st_size > 0)
        ? (int64_t)st.st_size
        : 0;
    TkyVal buf = tky_mut_buf_with_capacity(hint);
    TkyBuf* b = (TkyBuf*)buf.obj;
    const size_t chunk = 65536;
    for (;;) {
        tky_buf_reserve(b, chunk);
        size_t got = fread(b->data + b->len, 1, chunk, f);
        b->len += got;
        if (got < chunk) {
            if (ferror(f)) {
                int err = errno;
                fclose(f);
                tky_release(buf);
                char msg[512];
                snprintf(msg, sizeof(msg), "failed to read file '%s': %s", p, strerror(err));
                return tky_make_io_error(msg, out);
            }
            break;
        }
    }
    fclose(f);
    out->value = buf;
    return TKY_DONE_OK;
}

bool tky_fs_write_bytes(TkyVal path, TkyVal buf) {
    const char* p = tky_str_cstr(path);
    FILE* f = fopen(p, "wb");
    if (!f) return false;
    bool ok = true;
    if (buf.tag == TKY_TAG_OBJ && buf.obj && buf.obj->kind == TKY_OBJ_MUT_BUF) {
        TkyBuf* b = (TkyBuf*)buf.obj;
        if (b->len > 0 && fwrite(b->data, 1, b->len, f) != b->len) {
            ok = false;
        }
    }
    if (fclose(f) != 0) ok = false;
    return ok;
}

bool tky_fs_append_bytes(TkyVal path, TkyVal buf) {
    const char* p = tky_str_cstr(path);
    int fd = open(p, O_WRONLY | O_CREAT | O_APPEND, 0666);
    if (fd < 0) return false;
    bool ok = true;
    if (buf.tag == TKY_TAG_OBJ && buf.obj && buf.obj->kind == TKY_OBJ_MUT_BUF) {
        TkyBuf* b = (TkyBuf*)buf.obj;
        size_t off = 0;
        while (off < b->len) {
            ssize_t w = write(fd, b->data + off, b->len - off);
            if (w > 0) {
                off += (size_t)w;
            } else if (w < 0 && errno == EINTR) {
                continue;
            } else {
                ok = false;
                break;
            }
        }
    }
    if (close(fd) != 0) ok = false;
    return ok;
}

static int cmp_cstr_ptr(const void* a, const void* b) {
    const char* sa = *(const char* const*)a;
    const char* sb = *(const char* const*)b;
    return strcmp(sa, sb);
}

TkyStatus tky_fs_list_dir(TkyVal path, TkyOutcome* out) {
    const char* p = tky_str_cstr(path);
    DIR* d = opendir(p);
    if (!d) {
        char msg[512];
        snprintf(msg, sizeof(msg), "failed to open dir '%s': %s", p, strerror(errno));
        return tky_make_io_error(msg, out);
    }
    size_t cap = 16;
    size_t count = 0;
    char** names = (char**)tky_xcalloc(cap, sizeof(char*), "tky_fs_list_dir");
    struct dirent* ent;
    while ((ent = readdir(d)) != NULL) {
        if (strcmp(ent->d_name, ".") == 0 || strcmp(ent->d_name, "..") == 0) continue;
        if (count == cap) {
            if (cap > SIZE_MAX / 2U) tky_oom_abort("tky_fs_list_dir");
            cap *= 2U;
            names = (char**)tky_xrealloc_array(names, cap, sizeof(char*), "tky_fs_list_dir");
        }
        names[count++] = tky_xstrdup(ent->d_name, "tky_fs_list_dir");
    }
    closedir(d);
    if (count > 1) {
        qsort(names, count, sizeof(char*), cmp_cstr_ptr);
    }
    TkyVal* vals = count > 0 ? (TkyVal*)tky_xcalloc(count, sizeof(TkyVal), "tky_fs_list_dir") : NULL;
    for (size_t i = 0; i < count; i++) {
        vals[i] = tky_str_from_cstr(names[i]);
        free(names[i]);
    }
    free(names);
    out->value = tky_list_new((uint32_t)count, vals);
    for (size_t i = 0; i < count; i++) tky_release(vals[i]);
    free(vals);
    return TKY_DONE_OK;
}

bool tky_fs_is_dir(TkyVal path) {
    struct stat st;
    if (stat(tky_str_cstr(path), &st) != 0) return false;
    return S_ISDIR(st.st_mode);
}

bool tky_fs_exists(TkyVal path) {
    struct stat st;
    return stat(tky_str_cstr(path), &st) == 0;
}

TkyStatus tky_fs_mkdir_all(TkyVal path, TkyOutcome* out) {
    const char* p = tky_str_cstr(path);
    size_t len = strlen(p);
    if (len == 0) {
        out->value = tky_unit();
        return TKY_DONE_OK;
    }
    if (len == SIZE_MAX) tky_oom_abort("tky_fs_mkdir_all");
    char* tmp = (char*)tky_xmalloc(len + 1U, "tky_fs_mkdir_all");
    memcpy(tmp, p, len + 1);
    for (size_t i = 1; i < len; i++) {
        if (tmp[i] == '/') {
            tmp[i] = '\0';
            if (mkdir(tmp, 0755) != 0 && errno != EEXIST) {
                char msg[512];
                snprintf(msg, sizeof(msg), "mkdir '%s' failed: %s", tmp, strerror(errno));
                free(tmp);
                return tky_make_io_error(msg, out);
            }
            tmp[i] = '/';
        }
    }
    if (mkdir(tmp, 0755) != 0 && errno != EEXIST) {
        char msg[512];
        snprintf(msg, sizeof(msg), "mkdir '%s' failed: %s", tmp, strerror(errno));
        free(tmp);
        return tky_make_io_error(msg, out);
    }
    free(tmp);
    out->value = tky_unit();
    return TKY_DONE_OK;
}

static bool tky_fs_is_root(const struct stat* dir, const struct stat* root) {
    return dir->st_dev == root->st_dev && dir->st_ino == root->st_ino;
}

static int tky_fs_remove_all_impl(const char* path, char* err_buf, size_t err_cap) {
    struct stat st;
    if (lstat(path, &st) != 0) {
        if (errno == ENOENT) return 0;
        snprintf(err_buf, err_cap, "lstat '%s' failed: %s", path, strerror(errno));
        return -1;
    }
    if (!S_ISDIR(st.st_mode)) {
        if (unlink(path) != 0 && errno != ENOENT) {
            snprintf(err_buf, err_cap, "unlink '%s' failed: %s", path, strerror(errno));
            return -1;
        }
        return 0;
    }
    DIR* d = opendir(path);
    if (!d) {
        if (errno == ENOENT) return 0;
        snprintf(err_buf, err_cap, "opendir '%s' failed: %s", path, strerror(errno));
        return -1;
    }
    struct stat root;
    if (fstat(dirfd(d), &st) != 0 || stat("/", &root) != 0) {
        snprintf(err_buf, err_cap, "cannot verify directory '%s': %s", path, strerror(errno));
        closedir(d);
        return -1;
    }
    if (tky_fs_is_root(&st, &root)) {
        snprintf(err_buf, err_cap, "refusing to remove root directory: '%s'", path);
        closedir(d);
        return -1;
    }
    size_t plen = strlen(path);
    int rc = 0;
    struct dirent* ent;
    while ((ent = readdir(d)) != NULL) {
        if (strcmp(ent->d_name, ".") == 0 || strcmp(ent->d_name, "..") == 0) continue;
        size_t nlen = strlen(ent->d_name);
        size_t clen = plen + 1 + nlen + 1;
        char* child = (char*)malloc(clen);
        if (!child) {
            snprintf(err_buf, err_cap, "out of memory removing '%s'", path);
            rc = -1;
            break;
        }
        memcpy(child, path, plen);
        child[plen] = '/';
        memcpy(child + plen + 1, ent->d_name, nlen + 1);
        rc = tky_fs_remove_all_impl(child, err_buf, err_cap);
        free(child);
        if (rc != 0) break;
    }
    closedir(d);
    if (rc != 0) return rc;
    if (rmdir(path) != 0 && errno != ENOENT) {
        snprintf(err_buf, err_cap, "rmdir '%s' failed: %s", path, strerror(errno));
        return -1;
    }
    return 0;
}

TkyStatus tky_fs_remove_all(TkyVal path, TkyOutcome* out) {
    const char* p = tky_str_cstr(path);
    if (!p || p[0] == '\0' || strcmp(p, "/") == 0) {
        char msg[256];
        snprintf(msg, sizeof(msg), "refusing to remove empty or root path: '%s'", p ? p : "");
        return tky_make_io_error(msg, out);
    }
    char err_buf[512];
    err_buf[0] = '\0';
    if (tky_fs_remove_all_impl(p, err_buf, sizeof(err_buf)) != 0) {
        return tky_make_io_error(err_buf, out);
    }
    out->value = tky_unit();
    return TKY_DONE_OK;
}

TkyStatus tky_fs_readlink(TkyVal path, TkyOutcome* out) {
    const char* p = tky_str_cstr(path);
    size_t cap = 1024;
    for (;;) {
        char* buf = (char*)malloc(cap);
        if (!buf) {
            return tky_make_io_error("out of memory in readlink", out);
        }
        ssize_t n = readlink(p, buf, cap);
        if (n < 0) {
            int err = errno;
            free(buf);
            char msg[512];
            snprintf(msg, sizeof(msg), "readlink '%s' failed: %s", p, strerror(err));
            return tky_make_io_error(msg, out);
        }
        if ((size_t)n < cap) {
            TkyVal s = tky_str_new(buf, (size_t)n);
            free(buf);
            out->value = s;
            return TKY_DONE_OK;
        }
        free(buf);
        if (cap >= 65536) {
            return tky_make_io_error("readlink target exceeds maximum length", out);
        }
        cap *= 2;
    }
}

TkyStatus tky_fs_chmod(TkyVal path, int64_t mode, TkyOutcome* out) {
    const char* p = tky_str_cstr(path);
    if (mode < 0 || mode > 07777) {
        char msg[256];
        snprintf(msg, sizeof(msg), "invalid chmod mode: %" PRId64, mode);
        return tky_make_io_error(msg, out);
    }
    if (chmod(p, (mode_t)mode) != 0) {
        char msg[512];
        snprintf(msg, sizeof(msg), "chmod '%s' failed: %s", p, strerror(errno));
        return tky_make_io_error(msg, out);
    }
    out->value = tky_unit();
    return TKY_DONE_OK;
}

TkyStatus tky_fs_mkdtemp(TkyVal prefix, TkyOutcome* out) {
    const char* p = tky_str_cstr(prefix);
    size_t plen = strlen(p);
    bool has_xs = plen >= 6 && strcmp(p + plen - 6, "XXXXXX") == 0;
    size_t total = plen + (has_xs ? 0 : 6);
    char* tmpl = (char*)malloc(total + 1);
    if (!tmpl) {
        return tky_make_io_error("out of memory in mkdtemp", out);
    }
    memcpy(tmpl, p, plen);
    if (!has_xs) {
        memcpy(tmpl + plen, "XXXXXX", 6);
    }
    tmpl[total] = '\0';
    if (!mkdtemp(tmpl)) {
        int err = errno;
        free(tmpl);
        char msg[512];
        snprintf(msg, sizeof(msg), "mkdtemp '%s' failed: %s", p, strerror(err));
        return tky_make_io_error(msg, out);
    }
    TkyVal res = tky_str_from_cstr(tmpl);
    free(tmpl);
    out->value = res;
    return TKY_DONE_OK;
}

TkyVal tky_env_args(void) {
    if (g_argc <= 1 || !g_argv) return tky_list_new(0, NULL);
    uint32_t n = (uint32_t)(g_argc - 1);
    TkyVal* vals = (TkyVal*)tky_xcalloc(n, sizeof(TkyVal), "tky_env_args");
    for (uint32_t i = 0; i < n; i++) {
        vals[i] = tky_str_from_cstr(g_argv[i + 1]);
    }
    TkyVal list = tky_list_new(n, vals);
    for (uint32_t i = 0; i < n; i++) tky_release(vals[i]);
    free(vals);
    return list;
}

TkyVal tky_env_get_or(TkyVal key, TkyVal def_val) {
    const char* val = getenv(tky_str_cstr(key));
    if (val != NULL) return tky_str_from_cstr(val);
    return tky_retain(def_val);
}

TkyVal tky_env_entries(void) {
#ifdef __APPLE__
    char*** ep_ptr = _NSGetEnviron();
    char** envp = ep_ptr ? *ep_ptr : NULL;
#else
    char** envp = environ;
#endif
    if (!envp) return tky_list_new(0, NULL);
    uint32_t count = 0;
    while (envp[count] != NULL) count++;
    if (count == 0) return tky_list_new(0, NULL);
    TkyVal* vals = (TkyVal*)calloc(count, sizeof(TkyVal));
    if (!vals) return tky_list_new(0, NULL);
    for (uint32_t i = 0; i < count; i++) {
        vals[i] = tky_str_from_cstr(envp[i]);
    }
    TkyVal list = tky_list_new(count, vals);
    for (uint32_t i = 0; i < count; i++) tky_release(vals[i]);
    free(vals);
    return list;
}

static int tky_fill_os_csprng(uint8_t* buf, size_t len) {
    if (len == 0) return 0;
#if defined(__APPLE__) || defined(__FreeBSD__) || defined(__OpenBSD__) || defined(__NetBSD__)
    arc4random_buf(buf, len);
    return 0;
#else
    size_t done = 0;
#ifdef __linux__
    while (done < len) {
        ssize_t n = getrandom(buf + done, len - done, 0);
        if (n > 0) {
            done += (size_t)n;
            continue;
        }
        if (n < 0 && errno == EINTR) continue;
        if (n < 0 && errno == ENOSYS) break;
        return -1;
    }
    if (done == len) return 0;
#endif
    int fd = open("/dev/urandom", O_RDONLY | O_CLOEXEC);
    if (fd < 0) return -1;
    while (done < len) {
        ssize_t n = read(fd, buf + done, len - done);
        if (n > 0) {
            done += (size_t)n;
            continue;
        }
        if (n < 0 && errno == EINTR) continue;
        close(fd);
        return -1;
    }
    close(fd);
    return 0;
#endif
}

TkyStatus tky_sys_random_bytes(int64_t count, TkyOutcome* out) {
    if (count < 0) {
        return tky_make_io_error("randomBytes count must be non-negative", out);
    }
    if (count == 0) {
        TkyVec* empty = tky_arr_alloc(TKY_OBJ_ARRAY, 0);
        out->value = tky_obj(&empty->hdr);
        return TKY_DONE_OK;
    }
    if (count > 16 * 1024 * 1024) {
        return tky_make_io_error("randomBytes count exceeds maximum allocation", out);
    }
    size_t n = (size_t)count;
    uint8_t* raw = (uint8_t*)malloc(n);
    if (!raw) {
        return tky_make_io_error("out of memory in randomBytes", out);
    }
    if (tky_fill_os_csprng(raw, n) != 0) {
        int err = errno;
        free(raw);
        char msg[256];
        snprintf(msg, sizeof(msg), "OS CSPRNG failed: %s", strerror(err));
        return tky_make_io_error(msg, out);
    }
    TkyVec* v = tky_arr_alloc(TKY_OBJ_ARRAY, n);
    for (size_t i = 0; i < n; i++) {
        v->data[i] = tky_int((int64_t)raw[i]);
    }
    v->len = n;
    memset(raw, 0, n);
    free(raw);
    out->value = tky_obj(&v->hdr);
    return TKY_DONE_OK;
}

static pthread_mutex_t g_tky_umask_mu = PTHREAD_MUTEX_INITIALIZER;

int64_t tky_sys_umask(void) {
    pthread_mutex_lock(&g_tky_umask_mu);
    mode_t m = umask(0);
    umask(m);
    pthread_mutex_unlock(&g_tky_umask_mu);
    return (int64_t)m;
}

int64_t tky_sys_uid(void) {
    return (int64_t)getuid();
}

TkyStatus tky_sys_exit(int64_t code) {
    tky_proc_set_exit_code(code);
    return TKY_DONE_EXIT;
}

/* A sibling command inheriting a capture pipe's writer would delay EOF
 * until the sibling exits. Serialize only descriptor setup and spawn, never
 * I/O or waitpid. This also covers platforms without pipe2(O_CLOEXEC). */
static pthread_mutex_t proc_spawn_mu = PTHREAD_MUTEX_INITIALIZER;

static int capture_pipe(int fds[2]) {
    if (pipe(fds) != 0) return -1;
    if (fcntl(fds[0], F_SETFD, FD_CLOEXEC) == 0 &&
        fcntl(fds[1], F_SETFD, FD_CLOEXEC) == 0) return 0;
    close(fds[0]);
    close(fds[1]);
    return -1;
}

TkyStatus tky_proc_run(TkyVal prog, TkyVal args_list, TkyOutcome* out) {
    const char* prog_s = tky_str_cstr(prog);
    int64_t argc_extra = tky_list_len(args_list);
    if (argc_extra < 0) argc_extra = 0;
    if ((uint64_t)argc_extra > SIZE_MAX - 2U) tky_oom_abort("tky_proc_run");
    size_t total = (size_t)argc_extra + 2U;
    char** argv = (char**)tky_xcalloc(total, sizeof(char*), "tky_proc_run");
    TkyVal* retained = argc_extra > 0 ? (TkyVal*)tky_xcalloc((size_t)argc_extra, sizeof(TkyVal), "tky_proc_run") : NULL;
    argv[0] = (char*)prog_s;
    for (int64_t i = 0; i < argc_extra; i++) {
        retained[i] = tky_list_get(args_list, i);
        argv[i + 1] = (char*)tky_str_cstr(retained[i]);
    }
    argv[argc_extra + 1] = NULL;

    pid_t pid = 0;
    pthread_mutex_lock(&proc_spawn_mu);
    int rc = posix_spawnp(&pid, prog_s, NULL, NULL, argv, environ);
    pthread_mutex_unlock(&proc_spawn_mu);
    for (int64_t i = 0; i < argc_extra; i++) tky_release(retained[i]);
    free(retained);
    free(argv);
    if (rc != 0) {
        char msg[512];
        snprintf(msg, sizeof(msg), "failed to spawn '%s': %s", prog_s, strerror(rc));
        return tky_make_io_error(msg, out);
    }
    int status = 0;
    while (waitpid(pid, &status, 0) < 0) {
        if (errno != EINTR) {
            return tky_make_io_error("waitpid failed", out);
        }
    }
    int exit_code = WIFEXITED(status) ? WEXITSTATUS(status) : 128 + WTERMSIG(status);
    out->value = tky_int((int64_t)exit_code);
    return TKY_DONE_OK;
}

static bool tky_append_bytes(char** buf, size_t* len, size_t* cap, const char* src, size_t n) {
    if (n == 0) return true;
    if (n > SIZE_MAX - *len - 1U) return false;
    size_t needed = *len + n + 1U;
    if (needed > *cap) {
        size_t next = *cap == 0 ? 256U : *cap;
        while (next < needed) {
            if (next > SIZE_MAX / 2U) {
                next = needed;
                break;
            }
            next *= 2U;
        }
        char* grown = (char*)realloc(*buf, next);
        if (!grown) return false;
        *buf = grown;
        *cap = next;
    }
    memcpy(*buf + *len, src, n);
    *len += n;
    (*buf)[*len] = '\0';
    return true;
}

TkyStatus tky_proc_capture(TkyVal prog, TkyVal args_list, TkyOutcome* out) {
    const char* prog_s = tky_str_cstr(prog);
    int64_t argc_extra = tky_list_len(args_list);
    if (argc_extra < 0) argc_extra = 0;

    int stdout_pipe[2] = { -1, -1 };
    int stderr_pipe[2] = { -1, -1 };
    pthread_mutex_lock(&proc_spawn_mu);
    if (capture_pipe(stdout_pipe) != 0) {
        pthread_mutex_unlock(&proc_spawn_mu);
        return tky_make_io_error("failed to create stdout pipe", out);
    }
    if (capture_pipe(stderr_pipe) != 0) {
        pthread_mutex_unlock(&proc_spawn_mu);
        close(stdout_pipe[0]);
        close(stdout_pipe[1]);
        return tky_make_io_error("failed to create stderr pipe", out);
    }

    pthread_mutex_unlock(&proc_spawn_mu);
    if ((uint64_t)argc_extra > SIZE_MAX - 2U) tky_oom_abort("tky_proc_capture");
    size_t total = (size_t)argc_extra + 2U;
    char** argv = (char**)tky_xcalloc(total, sizeof(char*), "tky_proc_capture");
    TkyVal* retained = argc_extra > 0 ? (TkyVal*)tky_xcalloc((size_t)argc_extra, sizeof(TkyVal), "tky_proc_capture") : NULL;
    argv[0] = (char*)prog_s;
    for (int64_t i = 0; i < argc_extra; i++) {
        retained[i] = tky_list_get(args_list, i);
        argv[i + 1] = (char*)tky_str_cstr(retained[i]);
    }
    argv[argc_extra + 1] = NULL;

    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    posix_spawn_file_actions_addclose(&actions, stdout_pipe[0]);
    posix_spawn_file_actions_addclose(&actions, stderr_pipe[0]);
    posix_spawn_file_actions_adddup2(&actions, stdout_pipe[1], STDOUT_FILENO);
    posix_spawn_file_actions_adddup2(&actions, stderr_pipe[1], STDERR_FILENO);
    posix_spawn_file_actions_addclose(&actions, stdout_pipe[1]);
    posix_spawn_file_actions_addclose(&actions, stderr_pipe[1]);

    pid_t pid = 0;
    pthread_mutex_lock(&proc_spawn_mu);
    int rc = posix_spawnp(&pid, prog_s, &actions, NULL, argv, environ);
    pthread_mutex_unlock(&proc_spawn_mu);
    posix_spawn_file_actions_destroy(&actions);
    for (int64_t i = 0; i < argc_extra; i++) tky_release(retained[i]);
    free(retained);
    free(argv);
    close(stdout_pipe[1]);
    close(stderr_pipe[1]);

    if (rc != 0) {
        close(stdout_pipe[0]);
        close(stderr_pipe[0]);
        char msg[512];
        snprintf(msg, sizeof(msg), "failed to spawn '%s': %s", prog_s, strerror(rc));
        return tky_make_io_error(msg, out);
    }

    char* out_buf = NULL;
    size_t out_len = 0, out_cap = 0;
    char* err_buf = NULL;
    size_t err_len = 0, err_cap = 0;
    bool oom = false;

    struct pollfd pfds[2];
    pfds[0].fd = stdout_pipe[0];
    pfds[0].events = POLLIN;
    pfds[1].fd = stderr_pipe[0];
    pfds[1].events = POLLIN;
    int open_fds = 2;
    char chunk[4096];

    while (open_fds > 0) {
        int prc = poll(pfds, 2, -1);
        if (prc < 0) {
            if (errno == EINTR) continue;
            break;
        }
        for (int i = 0; i < 2; i++) {
            if (pfds[i].fd < 0) continue;
            if (pfds[i].revents & (POLLIN | POLLHUP | POLLERR)) {
                ssize_t n = read(pfds[i].fd, chunk, sizeof(chunk));
                if (n > 0) {
                    if (i == 0) {
                        if (!tky_append_bytes(&out_buf, &out_len, &out_cap, chunk, (size_t)n)) oom = true;
                    } else {
                        if (!tky_append_bytes(&err_buf, &err_len, &err_cap, chunk, (size_t)n)) oom = true;
                    }
                } else if (n == 0 || (n < 0 && errno != EINTR)) {
                    close(pfds[i].fd);
                    pfds[i].fd = -1;
                    open_fds--;
                }
            }
        }
    }
    if (pfds[0].fd >= 0) close(pfds[0].fd);
    if (pfds[1].fd >= 0) close(pfds[1].fd);

    int status = 0;
    while (waitpid(pid, &status, 0) < 0) {
        if (errno != EINTR) {
            free(out_buf);
            free(err_buf);
            return tky_make_io_error("waitpid failed", out);
        }
    }
    if (oom) {
        free(out_buf);
        free(err_buf);
        return tky_make_io_error("out of memory capturing process output", out);
    }

    int exit_code = WIFEXITED(status) ? WEXITSTATUS(status) : 128 + WTERMSIG(status);
    TkyVal out_s = tky_str_new(out_buf ? out_buf : "", out_len);
    TkyVal err_s = tky_str_new(err_buf ? err_buf : "", err_len);
    free(out_buf);
    free(err_buf);
    TkyVal fields[3] = { tky_int((int64_t)exit_code), out_s, err_s };
    TkyVal tup = tky_box_new(TKY_OBJ_TUPLE, 0, 3, fields);
    tky_release(out_s);
    tky_release(err_s);
    out->value = tup;
    return TKY_DONE_OK;
}

/* Uniform Box for Record, ADT, Tuple, Error, List — struct defined in tky_rt.h */
void tky_box_drop(TkyObjHeader* obj) {
    TkyBox* b = (TkyBox*)obj;
    for (uint32_t i = 0; i < b->len; i++) {
        tky_release(b->fields[i]);
    }
}

typedef struct {
    TkyObjMeta meta;
    TkyObjHeader hdr;
    uint32_t len;
    uint32_t _pad;
} TkyImmortalAdtUnit;

_Static_assert(offsetof(TkyImmortalAdtUnit, hdr) == sizeof(TkyObjMeta), "immortal ADT hdr offset");
_Static_assert(offsetof(TkyImmortalAdtUnit, len) - offsetof(TkyImmortalAdtUnit, hdr) == offsetof(TkyBox, len), "immortal ADT len offset");

#define TKY_IMMORTAL_ADT_ENTRY(t) \
    { \
        .meta = { TKY_SHARED_IMMORTAL, 0U, (uint16_t)sizeof(TkyObjMeta), 0U, 0ULL }, \
        .hdr = { .rc_local = (1ULL << 60), .kind = TKY_OBJ_ADT, .tag = (t), .drop_fn = NULL }, \
        .len = 0U, \
        ._pad = 0U \
    }

static TkyImmortalAdtUnit k_adt_unit_singletons[TKY_ADT_UNIT_SINGLETON_COUNT] = {
    TKY_IMMORTAL_ADT_ENTRY(0),  TKY_IMMORTAL_ADT_ENTRY(1),  TKY_IMMORTAL_ADT_ENTRY(2),  TKY_IMMORTAL_ADT_ENTRY(3),
    TKY_IMMORTAL_ADT_ENTRY(4),  TKY_IMMORTAL_ADT_ENTRY(5),  TKY_IMMORTAL_ADT_ENTRY(6),  TKY_IMMORTAL_ADT_ENTRY(7),
    TKY_IMMORTAL_ADT_ENTRY(8),  TKY_IMMORTAL_ADT_ENTRY(9),  TKY_IMMORTAL_ADT_ENTRY(10), TKY_IMMORTAL_ADT_ENTRY(11),
    TKY_IMMORTAL_ADT_ENTRY(12), TKY_IMMORTAL_ADT_ENTRY(13), TKY_IMMORTAL_ADT_ENTRY(14), TKY_IMMORTAL_ADT_ENTRY(15),
    TKY_IMMORTAL_ADT_ENTRY(16), TKY_IMMORTAL_ADT_ENTRY(17), TKY_IMMORTAL_ADT_ENTRY(18), TKY_IMMORTAL_ADT_ENTRY(19),
    TKY_IMMORTAL_ADT_ENTRY(20), TKY_IMMORTAL_ADT_ENTRY(21), TKY_IMMORTAL_ADT_ENTRY(22), TKY_IMMORTAL_ADT_ENTRY(23),
    TKY_IMMORTAL_ADT_ENTRY(24), TKY_IMMORTAL_ADT_ENTRY(25), TKY_IMMORTAL_ADT_ENTRY(26), TKY_IMMORTAL_ADT_ENTRY(27),
    TKY_IMMORTAL_ADT_ENTRY(28), TKY_IMMORTAL_ADT_ENTRY(29), TKY_IMMORTAL_ADT_ENTRY(30), TKY_IMMORTAL_ADT_ENTRY(31),
    TKY_IMMORTAL_ADT_ENTRY(32), TKY_IMMORTAL_ADT_ENTRY(33), TKY_IMMORTAL_ADT_ENTRY(34), TKY_IMMORTAL_ADT_ENTRY(35),
    TKY_IMMORTAL_ADT_ENTRY(36), TKY_IMMORTAL_ADT_ENTRY(37), TKY_IMMORTAL_ADT_ENTRY(38), TKY_IMMORTAL_ADT_ENTRY(39),
    TKY_IMMORTAL_ADT_ENTRY(40), TKY_IMMORTAL_ADT_ENTRY(41), TKY_IMMORTAL_ADT_ENTRY(42), TKY_IMMORTAL_ADT_ENTRY(43),
    TKY_IMMORTAL_ADT_ENTRY(44), TKY_IMMORTAL_ADT_ENTRY(45), TKY_IMMORTAL_ADT_ENTRY(46), TKY_IMMORTAL_ADT_ENTRY(47),
    TKY_IMMORTAL_ADT_ENTRY(48), TKY_IMMORTAL_ADT_ENTRY(49), TKY_IMMORTAL_ADT_ENTRY(50), TKY_IMMORTAL_ADT_ENTRY(51),
    TKY_IMMORTAL_ADT_ENTRY(52), TKY_IMMORTAL_ADT_ENTRY(53), TKY_IMMORTAL_ADT_ENTRY(54), TKY_IMMORTAL_ADT_ENTRY(55),
    TKY_IMMORTAL_ADT_ENTRY(56), TKY_IMMORTAL_ADT_ENTRY(57), TKY_IMMORTAL_ADT_ENTRY(58), TKY_IMMORTAL_ADT_ENTRY(59),
    TKY_IMMORTAL_ADT_ENTRY(60), TKY_IMMORTAL_ADT_ENTRY(61), TKY_IMMORTAL_ADT_ENTRY(62), TKY_IMMORTAL_ADT_ENTRY(63)
};

TkyObjHeader* tky_adt_unit_obj(uint32_t tag) {
    if (__builtin_expect(tag < TKY_ADT_UNIT_SINGLETON_COUNT, 1)) {
        return &k_adt_unit_singletons[tag].hdr;
    }
    return tky_box_new_obj(TKY_OBJ_ADT, tag, 0, NULL);
}

TkyObjHeader* tky_box_new_obj(uint32_t kind, uint32_t tag, uint32_t nfields, const TkyVal* fields) {
    TkyBox* b = (TkyBox*)tky_alloc_obj_uninit(sizeof(TkyBox) + sizeof(TkyVal) * nfields, kind, tag, tky_box_drop);
    b->len = nfields;
    for (uint32_t i = 0; i < nfields; i++) {
        b->fields[i] = tky_retain(fields[i]);
    }
    return &b->hdr;
}

TkyVal tky_box_new(uint32_t kind, uint32_t tag, uint32_t nfields, const TkyVal* fields) {
    return tky_obj(tky_box_new_obj(kind, tag, nfields, fields));
}

uint32_t tky_box_tag(TkyVal v) {
    if (v.tag == TKY_TAG_OBJ && v.obj) {
        return v.obj->tag;
    }
    return 0;
}

uint32_t tky_box_len(TkyVal v) {
    if (v.tag == TKY_TAG_OBJ && v.obj) {
        return ((TkyBox*)v.obj)->len;
    }
    return 0;
}

TkyVal tky_box_get(TkyVal v, uint32_t idx) {
    if (v.tag == TKY_TAG_OBJ && v.obj) {
        TkyBox* b = (TkyBox*)v.obj;
        if (idx < b->len) {
            return tky_retain(b->fields[idx]);
        }
    }
    return tky_unit();
}

bool tky_val_eq(TkyVal a, TkyVal b) {
    if (a.tag != b.tag) return false;
    switch (a.tag) {
        case TKY_TAG_UNIT: return true;
        case TKY_TAG_INT:  return a.i64 == b.i64;
        case TKY_TAG_UINT: return a.u64 == b.u64;
        case TKY_TAG_F64:  return a.f64 == b.f64;
        case TKY_TAG_F32:  return a.f32 == b.f32;
        case TKY_TAG_BOOL: return a.b == b.b;
        case TKY_TAG_OBJ: {
            if (a.obj == b.obj && (!a.obj || a.obj->kind != TKY_OBJ_SIMD)) return true;
            if (!a.obj || !b.obj) return false;
            if (a.obj->kind != b.obj->kind || a.obj->tag != b.obj->tag) return false;
            if (a.obj->kind == TKY_OBJ_STRING) {
                TkyString* sa = (TkyString*)a.obj;
                TkyString* sb = (TkyString*)b.obj;
                return sa->len == sb->len && memcmp(sa->data, sb->data, sa->len) == 0;
            }
            if (a.obj->kind == TKY_OBJ_RECORD || a.obj->kind == TKY_OBJ_ADT ||
                a.obj->kind == TKY_OBJ_TUPLE || a.obj->kind == TKY_OBJ_LIST ||
                a.obj->kind == TKY_OBJ_ERROR) {
                TkyBox* ba = (TkyBox*)a.obj;
                TkyBox* bb = (TkyBox*)b.obj;
                if (ba->len != bb->len) return false;
                for (uint32_t i = 0; i < ba->len; i++) {
                    if (!tky_val_eq(ba->fields[i], bb->fields[i])) return false;
                }
                return true;
            }
            if (a.obj->kind == TKY_OBJ_ARRAY) {
                TkyVec* va = (TkyVec*)a.obj;
                TkyVec* vb = (TkyVec*)b.obj;
                if (va->len != vb->len) return false;
                for (size_t i = 0; i < va->len; i++) {
                    if (!tky_val_eq(va->data[i], vb->data[i])) return false;
                }
                return true;
            }
            if (a.obj->kind == TKY_OBJ_SIMD) {
                const uint8_t* pa = (const uint8_t*)a.obj + 24;
                const uint8_t* pb = (const uint8_t*)b.obj + 24;
                uint8_t ea = pa[0], eb = pb[0];
                uint16_t la = 0, lb = 0, ba_len = 0, bb_len = 0;
                memcpy(&la, pa + 2, 2);
                memcpy(&lb, pb + 2, 2);
                memcpy(&ba_len, pa + 4, 2);
                memcpy(&bb_len, pb + 4, 2);
                if (ea != eb || la != lb || ba_len != bb_len) return false;
                const uint8_t* da = (const uint8_t*)a.obj + 32;
                const uint8_t* db = (const uint8_t*)b.obj + 32;
                if (ea == TKY_SIMD_F32) {
                    for (uint16_t i = 0; i < la; i++) {
                        float fa = 0.0f, fb = 0.0f;
                        memcpy(&fa, da + (size_t)i * 4U, 4);
                        memcpy(&fb, db + (size_t)i * 4U, 4);
                        if (!(fa == fb)) return false;
                    }
                    return true;
                }
                if (ea == TKY_SIMD_F64) {
                    for (uint16_t i = 0; i < la; i++) {
                        double fa = 0.0, fb = 0.0;
                        memcpy(&fa, da + (size_t)i * 8U, 8);
                        memcpy(&fb, db + (size_t)i * 8U, 8);
                        if (!(fa == fb)) return false;
                    }
                    return true;
                }
                return memcmp(da, db, ba_len) == 0;
            }
            if (a.obj->kind == TKY_OBJ_IMAP) {
                TkyMap* ma = (TkyMap*)a.obj;
                TkyMap* mb = (TkyMap*)b.obj;
                if (ma->len != mb->len) return false;
                for (size_t i = 0; i < ma->cap; i++) {
                    if (ma->slots[i].state == 1) {
                        if (!tky_imap_has(b, ma->slots[i].key)) return false;
                        TkyVal vb = tky_imap_get_or(b, ma->slots[i].key, tky_unit());
                        bool eq = tky_val_eq(ma->slots[i].val, vb);
                        tky_release(vb);
                        if (!eq) return false;
                    }
                }
                return true;
            }
            if (a.obj->kind == TKY_OBJ_SET) {
                TkyMap* sa = (TkyMap*)a.obj;
                TkyMap* sb = (TkyMap*)b.obj;
                if (sa->len != sb->len) return false;
                for (size_t i = 0; i < sa->cap; i++) {
                    if (sa->slots[i].state == 1) {
                        if (!tky_set_has(b, sa->slots[i].key)) return false;
                    }
                }
                return true;
            }
            return false;
        }
        default: return false;
    }
}

/* List */
TkyVal tky_list_new(uint32_t len, const TkyVal* elems) {
    return tky_box_new(TKY_OBJ_LIST, 0, len, elems);
}

int64_t tky_list_len(TkyVal list) {
    return (int64_t)tky_box_len(list);
}

TkyVal tky_list_get(TkyVal list, int64_t idx) {
    if (idx < 0) return tky_unit();
    return tky_box_get(list, (uint32_t)idx);
}

TkyVal tky_list_get_opt(TkyVal list, int64_t idx) {
    if (list.tag != TKY_TAG_OBJ || !list.obj || list.obj->kind != TKY_OBJ_LIST) {
        return tky_option_none();
    }
    TkyBox* box = (TkyBox*)list.obj;
    if (idx < 0 || (uint64_t)idx >= (uint64_t)box->len) {
        return tky_option_none();
    }
    return tky_option_some(box->fields[(uint32_t)idx]);
}

TkyVal tky_list_get_or(TkyVal list, int64_t idx, TkyVal def_val) {
    if (list.tag != TKY_TAG_OBJ || !list.obj || list.obj->kind != TKY_OBJ_LIST) {
        return tky_retain(def_val);
    }
    TkyBox* box = (TkyBox*)list.obj;
    if (idx < 0 || (uint64_t)idx >= (uint64_t)box->len) {
        return tky_retain(def_val);
    }
    return tky_retain(box->fields[(uint32_t)idx]);
}

TkyVal tky_list_unsafe_get(TkyVal list, int64_t idx) {
    if (list.tag != TKY_TAG_OBJ || !list.obj || list.obj->kind != TKY_OBJ_LIST) {
        tky_bounds_trap("List", idx, 0);
    }
    TkyBox* box = (TkyBox*)list.obj;
    if (idx < 0 || (uint64_t)idx >= (uint64_t)box->len) {
        tky_bounds_trap("List", idx, (int64_t)box->len);
    }
    return tky_retain(box->fields[(uint32_t)idx]);
}

TkyStatus tky_list_map(TkyFiberCtx* ctx, const TkyEnv* env, TkyVal fn_val, TkyVal list, TkyOutcome* out) {
    uint32_t n = tky_box_len(list);
    TkyVal* results = n > 0 ? (TkyVal*)tky_xcalloc(n, sizeof(TkyVal), "tky_list_map") : NULL;
    for (uint32_t i = 0; i < n; i++) {
        TkyStatus st = tky_safepoint(ctx);
        if (st != TKY_DONE_OK) {
            for (uint32_t j = 0; j < i; j++) tky_release(results[j]);
            free(results);
            return st;
        }
        TkyVal elem = tky_box_get(list, i);
        TkyOutcome item_out = { tky_unit() };
        st = tky_closure_call(ctx, env, fn_val, 1, &elem, &item_out);
        tky_release(elem);
        if (st != TKY_DONE_OK) {
            for (uint32_t j = 0; j < i; j++) tky_release(results[j]);
            free(results);
            *out = item_out;
            return st;
        }
        results[i] = item_out.value;
    }
    out->value = tky_list_new(n, results);
    for (uint32_t i = 0; i < n; i++) tky_release(results[i]);
    free(results);
    return TKY_DONE_OK;
}

TkyStatus tky_list_fold(TkyFiberCtx* ctx, const TkyEnv* env, TkyVal fn_val, TkyVal init, TkyVal list, TkyOutcome* out) {
    uint32_t n = tky_box_len(list);
    TkyVal acc = tky_retain(init);
    for (uint32_t i = 0; i < n; i++) {
        TkyStatus st = tky_safepoint(ctx);
        if (st != TKY_DONE_OK) {
            tky_release(acc);
            return st;
        }
        TkyVal elem = tky_box_get(list, i);
        TkyVal args[2] = { acc, elem };
        TkyOutcome next_out = { tky_unit() };
        st = tky_closure_call(ctx, env, fn_val, 2, args, &next_out);
        tky_release(acc);
        tky_release(elem);
        if (st != TKY_DONE_OK) {
            *out = next_out;
            return st;
        }
        acc = next_out.value;
    }
    out->value = acc;
    return TKY_DONE_OK;
}

/* Closure */
typedef struct {
    TkyObjHeader hdr;
    TkyClosureFn fn;
    uint32_t ncaptures;
    TkyVal captures[];
} TkyClosure;

static void tky_closure_drop(TkyObjHeader* obj) {
    TkyClosure* c = (TkyClosure*)obj;
    for (uint32_t i = 0; i < c->ncaptures; i++) {
        tky_release(c->captures[i]);
    }
}

TkyVal tky_closure_new(TkyClosureFn fn, uint32_t ncaptures, const TkyVal* captures) {
    TkyClosure* c = (TkyClosure*)tky_alloc_obj_uninit(
        sizeof(TkyClosure) + sizeof(TkyVal) * ncaptures,
        TKY_OBJ_CLOSURE,
        0,
        tky_closure_drop
    );
    c->fn = fn;
    c->ncaptures = ncaptures;
    for (uint32_t i = 0; i < ncaptures; i++) {
        c->captures[i] = tky_retain(captures[i]);
    }
    return tky_obj(&c->hdr);
}

TkyStatus tky_closure_call(
    TkyFiberCtx* ctx,
    const TkyEnv* env,
    TkyVal closure,
    uint32_t argc,
    const TkyVal* argv,
    TkyOutcome* out
) {
    if (closure.tag != TKY_TAG_OBJ || !closure.obj || closure.obj->kind != TKY_OBJ_CLOSURE) {
        fprintf(stderr, "tky_rt: attempted to call non-closure value\n");
        abort();
    }
    TkyClosure* c = (TkyClosure*)closure.obj;
    return c->fn(ctx, env, c->captures, argc, argv, out);
}

/* Layer (Evidence Passing, Pure + Effectful + Scoped) */
typedef struct {
    uint32_t cap_slot;
    TkyVal vtable;      /* non-unit for pure layer */
    TkyVal build_fn;    /* effect layer: () -> vtable; scoped layer: () -> resource */
    TkyVal release_fn;  /* scoped layer: (resource) -> Unit */
    TkyVal make_fn;     /* scoped layer: (resource) -> vtable */
} TkyLayerEntry;

typedef struct {
    TkyObjHeader hdr;
    uint32_t count;
    TkyLayerEntry entries[];
} TkyLayer;

static void tky_layer_drop(TkyObjHeader* obj) {
    TkyLayer* l = (TkyLayer*)obj;
    for (uint32_t i = 0; i < l->count; i++) {
        tky_release(l->entries[i].vtable);
        tky_release(l->entries[i].build_fn);
        tky_release(l->entries[i].release_fn);
        tky_release(l->entries[i].make_fn);
    }
}

TkyVal tky_layer_single(uint32_t cap_slot, TkyVal vtable) {
    TkyLayer* l = (TkyLayer*)tky_alloc_obj(
        sizeof(TkyLayer) + sizeof(TkyLayerEntry),
        TKY_OBJ_LAYER,
        0,
        tky_layer_drop
    );
    l->count = 1;
    l->entries[0].cap_slot = cap_slot;
    l->entries[0].vtable = tky_retain(vtable);
    l->entries[0].build_fn = tky_unit();
    l->entries[0].release_fn = tky_unit();
    l->entries[0].make_fn = tky_unit();
    return tky_obj(&l->hdr);
}

TkyVal tky_layer_effect(uint32_t cap_slot, TkyVal build_fn) {
    TkyLayer* l = (TkyLayer*)tky_alloc_obj(
        sizeof(TkyLayer) + sizeof(TkyLayerEntry),
        TKY_OBJ_LAYER,
        0,
        tky_layer_drop
    );
    l->count = 1;
    l->entries[0].cap_slot = cap_slot;
    l->entries[0].vtable = tky_unit();
    l->entries[0].build_fn = tky_retain(build_fn);
    l->entries[0].release_fn = tky_unit();
    l->entries[0].make_fn = tky_unit();
    return tky_obj(&l->hdr);
}

TkyVal tky_layer_scoped(uint32_t cap_slot, TkyVal acquire_fn, TkyVal release_fn, TkyVal make_fn) {
    TkyLayer* l = (TkyLayer*)tky_alloc_obj(
        sizeof(TkyLayer) + sizeof(TkyLayerEntry),
        TKY_OBJ_LAYER,
        0,
        tky_layer_drop
    );
    l->count = 1;
    l->entries[0].cap_slot = cap_slot;
    l->entries[0].vtable = tky_unit();
    l->entries[0].build_fn = tky_retain(acquire_fn);
    l->entries[0].release_fn = tky_retain(release_fn);
    l->entries[0].make_fn = tky_retain(make_fn);
    return tky_obj(&l->hdr);
}

TkyVal tky_layer_merge(TkyVal base, TkyVal other) {
    TkyLayer* la = (TkyLayer*)base.obj;
    TkyLayer* lb = (TkyLayer*)other.obj;
    uint32_t total = la->count + lb->count;
    TkyLayer* out = (TkyLayer*)tky_alloc_obj(
        sizeof(TkyLayer) + sizeof(TkyLayerEntry) * total,
        TKY_OBJ_LAYER,
        0,
        tky_layer_drop
    );
    out->count = total;
    for (uint32_t i = 0; i < la->count; i++) {
        out->entries[i].cap_slot = la->entries[i].cap_slot;
        out->entries[i].vtable = tky_retain(la->entries[i].vtable);
        out->entries[i].build_fn = tky_retain(la->entries[i].build_fn);
        out->entries[i].release_fn = tky_retain(la->entries[i].release_fn);
        out->entries[i].make_fn = tky_retain(la->entries[i].make_fn);
    }
    for (uint32_t i = 0; i < lb->count; i++) {
        out->entries[la->count + i].cap_slot = lb->entries[i].cap_slot;
        out->entries[la->count + i].vtable = tky_retain(lb->entries[i].vtable);
        out->entries[la->count + i].build_fn = tky_retain(lb->entries[i].build_fn);
        out->entries[la->count + i].release_fn = tky_retain(lb->entries[i].release_fn);
        out->entries[la->count + i].make_fn = tky_retain(lb->entries[i].make_fn);
    }
    return tky_obj(&out->hdr);
}

void tky_env_apply_layer(TkyEnv* dst, const TkyEnv* src, TkyVal layer) {
    *dst = *src;
    if (layer.tag == TKY_TAG_OBJ && layer.obj && layer.obj->kind == TKY_OBJ_LAYER) {
        TkyLayer* l = (TkyLayer*)layer.obj;
        for (uint32_t i = 0; i < l->count; i++) {
            uint32_t slot = l->entries[i].cap_slot;
            if (slot < TKY_MAX_CAPS) {
                dst->caps[slot] = l->entries[i].vtable;
            }
        }
    }
}

TkyStatus tky_layer_provide(
    TkyFiberCtx* ctx,
    const TkyEnv* env,
    TkyVal layer,
    TkyVal body_thunk,
    TkyOutcome* out
) {
    if (layer.tag != TKY_TAG_OBJ || !layer.obj || layer.obj->kind != TKY_OBJ_LAYER) {
        TkyVal unit_arg = tky_unit();
        return tky_closure_call(ctx, env, body_thunk, 1, &unit_arg, out);
    }
    TkyLayer* l = (TkyLayer*)layer.obj;
    uint32_t n = l->count;
    TkyEnv cur_env = *env;
    size_t alloc_n = n > 0 ? (size_t)n : 1U;
    TkyVal* prev_caps = (TkyVal*)tky_xcalloc(alloc_n, sizeof(TkyVal), "tky_layer_provide");
    TkyVal* built_vtables = (TkyVal*)tky_xcalloc(alloc_n, sizeof(TkyVal), "tky_layer_provide");
    TkyVal* acquired_res = (TkyVal*)tky_xcalloc(alloc_n, sizeof(TkyVal), "tky_layer_provide");
    TkyVal* acquired_rel = (TkyVal*)tky_xcalloc(alloc_n, sizeof(TkyVal), "tky_layer_provide");
    for (uint32_t i = 0; i < n; i++) {
        prev_caps[i] = tky_unit();
        built_vtables[i] = tky_unit();
        acquired_res[i] = tky_unit();
        acquired_rel[i] = tky_unit();
    }

    uint32_t acquired = 0;
    TkyStatus st = TKY_DONE_OK;
    TkyOutcome body_out = { tky_unit() };

    for (uint32_t i = 0; i < n; i++) {
        TkyLayerEntry* e = &l->entries[i];
        uint32_t slot = e->cap_slot;
        if (slot < TKY_MAX_CAPS) {
            prev_caps[i] = cur_env.caps[slot];
        }
        if (e->build_fn.tag == TKY_TAG_UNIT) {
            built_vtables[i] = tky_retain(e->vtable);
        } else if (e->make_fn.tag == TKY_TAG_UNIT) {
            TkyVal unit_arg = tky_unit();
            TkyOutcome step_out = { tky_unit() };
            st = tky_closure_call(ctx, &cur_env, e->build_fn, 1, &unit_arg, &step_out);
            if (st != TKY_DONE_OK) {
                body_out = step_out;
                break;
            }
            built_vtables[i] = step_out.value;
        } else {
            TkyVal unit_arg = tky_unit();
            TkyOutcome acq_out = { tky_unit() };
            st = tky_closure_call(ctx, &cur_env, e->build_fn, 1, &unit_arg, &acq_out);
            if (st != TKY_DONE_OK) {
                body_out = acq_out;
                break;
            }
            TkyVal res = acq_out.value;
            TkyOutcome make_out = { tky_unit() };
            st = tky_closure_call(ctx, &cur_env, e->make_fn, 1, &res, &make_out);
            if (st != TKY_DONE_OK) {
                atomic_fetch_add_explicit(&ctx->cancel_mask_depth, 1, memory_order_acq_rel);
                TkyOutcome rel_out = { tky_unit() };
                (void)tky_closure_call(ctx, &cur_env, e->release_fn, 1, &res, &rel_out);
                tky_release(rel_out.value);
                atomic_fetch_sub_explicit(&ctx->cancel_mask_depth, 1, memory_order_acq_rel);
                tky_release(res);
                body_out = make_out;
                break;
            }
            built_vtables[i] = make_out.value;
            acquired_res[i] = res;
            acquired_rel[i] = tky_retain(e->release_fn);
        }
        if (slot < TKY_MAX_CAPS) {
            cur_env.caps[slot] = built_vtables[i];
        }
        acquired = i + 1;
    }

    if (st == TKY_DONE_OK) {
        TkyVal unit_arg = tky_unit();
        st = tky_closure_call(ctx, &cur_env, body_thunk, 1, &unit_arg, &body_out);
    }

    /* Unwind acquired layers in strict LIFO order with cancellation masked */
    for (uint32_t k = acquired; k > 0; k--) {
        uint32_t j = k - 1;
        uint32_t slot = l->entries[j].cap_slot;
        if (slot < TKY_MAX_CAPS) {
            cur_env.caps[slot] = prev_caps[j];
        }
        if (acquired_rel[j].tag != TKY_TAG_UNIT) {
            atomic_fetch_add_explicit(&ctx->cancel_mask_depth, 1, memory_order_acq_rel);
            TkyOutcome rel_out = { tky_unit() };
            (void)tky_closure_call(ctx, &cur_env, acquired_rel[j], 1, &acquired_res[j], &rel_out);
            tky_release(rel_out.value);
            atomic_fetch_sub_explicit(&ctx->cancel_mask_depth, 1, memory_order_acq_rel);
            tky_release(acquired_rel[j]);
            tky_release(acquired_res[j]);
        }
        tky_release(built_vtables[j]);
    }

    free(prev_caps);
    free(built_vtables);
    free(acquired_res);
    free(acquired_rel);

    *out = body_out;
    return st;
}

TkyVal tky_env_get_cap_op(const TkyEnv* env, uint32_t cap_slot, uint32_t op_idx) {
    if (cap_slot >= TKY_MAX_CAPS) {
        fprintf(stderr, "tky_rt: invalid capability slot %u\n", cap_slot);
        abort();
    }
    if (op_idx == TKY_CAP_OP_IS_PROVIDED) {
        return tky_bool(env->caps[cap_slot].tag != TKY_TAG_UNIT);
    }
    return tky_box_get(env->caps[cap_slot], op_idx);
}

/* Slab (IBSL v1: 64-byte aligned header + 8-byte aligned payload, 64-byte pre-header for TkyObjMeta) */
static TkySlab* tky_slab_alloc_raw(uint64_t len, uint64_t elem_size, size_t payload_bytes) {
    if (payload_bytes > SIZE_MAX - 64U - sizeof(TkySlab)) {
        fprintf(stderr, "tky_rt: IBSL Slab allocation size overflow\n");
        abort();
    }
    size_t total = 64U + sizeof(TkySlab) + payload_bytes;
    void* raw = NULL;
    if (posix_memalign(&raw, 64, total) != 0 || !raw) {
        fprintf(stderr, "tky_rt: failed to allocate 64-byte aligned IBSL Slab\n");
        abort();
    }
    memset(raw, 0, total);
    TkyObjMeta* meta = (TkyObjMeta*)((uint8_t*)raw + 64U - sizeof(TkyObjMeta));
    /* Generated foreign calls can hand off a slab before bridge validation. */
    meta->shared = TKY_SHARED_ATOMIC;
    meta->pool_class = 0U;
    meta->base_offset = 64U;
    meta->_meta_pad = 0U;
    meta->_meta_pad2 = 0U;

    TkySlab* slab = (TkySlab*)((uint8_t*)raw + 64U);
    atomic_init(&slab->hdr.rc, 1U);
    slab->hdr.kind = TKY_OBJ_SLAB;
    slab->hdr.tag = 0;
    slab->hdr.drop_fn = NULL;
    memcpy(slab->magic, "IBSL", 4);
    slab->version = 1;
    slab->len = len;
    slab->elem_size = elem_size;
    tky_tls_add_live(1);
    return slab;
}

TkyVal tky_slab_from_list(TkyVal list) {
    uint32_t n = tky_box_len(list);
    TkySlab* slab = tky_slab_alloc_raw(n, sizeof(int64_t), sizeof(int64_t) * n);
    for (uint32_t i = 0; i < n; i++) {
        TkyVal elem = tky_box_get(list, i);
        slab->data[i] = elem.i64;
        tky_release(elem);
    }
    return tky_obj(&slab->hdr);
}

TkyVal tky_slab_from_i64_slice(const int64_t* data, uint64_t len) {
    if (len > (uint64_t)(SIZE_MAX - 64U - sizeof(TkySlab)) / sizeof(int64_t)) {
        fprintf(stderr, "tky_rt: IBSL Slab i64 slice length overflow\n");
        abort();
    }
    TkySlab* slab = tky_slab_alloc_raw(len, sizeof(int64_t), sizeof(int64_t) * (size_t)len);
    if (data != NULL && len > 0) {
        memcpy(slab->data, data, sizeof(int64_t) * (size_t)len);
    }
    return tky_obj(&slab->hdr);
}

int64_t tky_slab_len(TkyVal slab_val) {
    if (slab_val.tag == TKY_TAG_OBJ && slab_val.obj && slab_val.obj->kind == TKY_OBJ_SLAB) {
        return (int64_t)((TkySlab*)slab_val.obj)->len;
    }
    return 0;
}

int64_t tky_slab_get(TkyVal slab_val, int64_t idx) {
    if (slab_val.tag != TKY_TAG_OBJ || !slab_val.obj || slab_val.obj->kind != TKY_OBJ_SLAB) {
        tky_bounds_trap("Slab", idx, 0);
    }
    TkySlab* s = (TkySlab*)slab_val.obj;
    if (s->elem_size != sizeof(int64_t)) {
        tky_bounds_trap("Slab", idx, 0);
    }
    if (idx < 0 || (uint64_t)idx >= s->len) {
        tky_bounds_trap("Slab", idx, (int64_t)s->len);
    }
    return s->data[(size_t)idx];
}

TkyVal tky_slab_get_opt(TkyVal slab_val, int64_t idx) {
    if (slab_val.tag != TKY_TAG_OBJ || !slab_val.obj || slab_val.obj->kind != TKY_OBJ_SLAB) {
        return tky_option_none();
    }
    TkySlab* s = (TkySlab*)slab_val.obj;
    if (idx < 0 || s->elem_size != sizeof(int64_t) || (uint64_t)idx >= s->len) {
        return tky_option_none();
    }
    return tky_option_some(tky_int(s->data[(size_t)idx]));
}

int64_t tky_slab_get_or(TkyVal slab_val, int64_t idx, int64_t def_val) {
    return tky_slab_get_or_inline(slab_val, idx, def_val);
}

int64_t tky_slab_unsafe_get(TkyVal slab_val, int64_t idx) {
    return tky_slab_get(slab_val, idx);
}

/* Atomic Ref */
typedef struct {
    TkyObjHeader hdr;
    _Atomic int64_t val;
} TkyRef;

TkyVal tky_ref_new(int64_t init) {
    TkyRef* r = (TkyRef*)tky_alloc_obj(sizeof(TkyRef), TKY_OBJ_REF, 0, NULL);
    atomic_init(&r->val, init);
    return tky_obj(&r->hdr);
}

int64_t tky_ref_get(TkyVal r) {
    return atomic_load_explicit(&((TkyRef*)r.obj)->val, memory_order_acquire);
}

void tky_ref_set(TkyVal r, int64_t v) {
    atomic_store_explicit(&((TkyRef*)r.obj)->val, v, memory_order_release);
}

int64_t tky_ref_inc(TkyVal r) {
    return atomic_fetch_add_explicit(&((TkyRef*)r.obj)->val, 1, memory_order_acq_rel) + 1;
}

/* ============================================================================
 * 3. True M:N Multi-Core Stackful Fiber Scheduler
 * ========================================================================== */

typedef struct {
    uint64_t regs[22]; /* 176 bytes: covers aarch64 (168B) and x86_64 (64B) */
} TkyCpuCtx;

extern void tky_ctx_switch(TkyCpuCtx* from, const TkyCpuCtx* to);
extern void tky_fiber_trampoline(void);

typedef enum {
    PARK_NONE = 0,
    PARK_REQUEUE = 1,
    PARK_TIMER = 2,
    PARK_JOIN = 3,
    PARK_DONE = 4,
    PARK_WAIT = 5
} TkyParkKind;

typedef struct TkyFiber TkyFiber;
typedef struct TkyZipGroup TkyZipGroup;

struct TkyZipGroup {
    pthread_mutex_t mu;
    _Atomic uint32_t refs;
    uint32_t count;
    TkyFiber** fibers;
    bool is_race;
    int32_t winner;
};

struct TkyFiber {
    TkyCpuCtx cpu;
    TkyFiberCtx ctx;

    void* stack_mmap;
    size_t stack_total_size;

    /* Execution payload */
    int jobs;
    size_t child_stack_total;
    bool is_main;
    TkyMainFn main_fn;
    TkyStatus (*native_fn)(TkyFiberCtx* ctx, const TkyEnv* env, void* arg, TkyOutcome* out);
    void* native_arg;
    TkyVal thunk;
    TkyEnv env;

    /* Result */
    TkyStatus status;
    TkyOutcome outcome;

    /* Post-switch park command (executed on worker scheduler stack!) */
    TkyParkKind park_kind;
    int64_t wake_ns;
    TkyFiber* join_target;
    void (*park_commit_fn)(TkyFiber* f, void* arg);
    void* park_commit_arg;

    /* Sync-primitive cancellation wake hook */
    pthread_mutex_t wait_mu;
    void (*wait_wake_fn)(TkyFiber* f, void* arg);
    TkyVal wait_wake_obj;

    /* Join synchronization */
    pthread_mutex_t join_mu;
    bool finished;
    TkyFiber* waiter;

    /* Structured concurrency sibling group */
    TkyZipGroup* zip_group;

    /* Intrusive queue link */
    TkyFiber* next;

    /* 2-owner lifetime refcount: scheduler + parent handle */
    _Atomic uint32_t refs;

#ifdef TKY_TSAN_ENABLED
    void* tsan_fiber;
#endif
};

#define TKY_WORKER_STACK_CACHE_CAP 8U
#define TKY_GLOBAL_STACK_POOL_CAP 64U

typedef struct {
    int id;
    TkyCpuCtx sched_ctx;
    TkyFiber* current;
    void* stack_cache[TKY_WORKER_STACK_CACHE_CAP];
    uint32_t stack_cache_len;
#ifdef TKY_TSAN_ENABLED
    void* tsan_sched_fiber;
#endif
} TkyWorker;

static pthread_once_t g_fiber_stack_cfg_once = PTHREAD_ONCE_INIT;
static size_t g_fiber_page_size = 4096;
static size_t g_fiber_default_stack_total = 0;
static int g_fiber_stack_pool_enabled = 1;
static pthread_mutex_t g_stack_pool_mu = PTHREAD_MUTEX_INITIALIZER;
static void* g_stack_pool[TKY_GLOBAL_STACK_POOL_CAP];
static uint32_t g_stack_pool_len = 0U;

static void init_fiber_stack_cfg(void) {
    size_t page_size = (size_t)sysconf(_SC_PAGESIZE);
    if (page_size == 0) page_size = 4096;
    size_t usable = 2ULL * 1024ULL * 1024ULL;
    const char* kb_env = getenv("TKY_FIBER_STACK_KB");
    if (kb_env && kb_env[0] != '\0') {
        long kb = strtol(kb_env, NULL, 10);
        if (kb >= 64 && kb <= 65536) usable = (size_t)kb * 1024ULL;
    }
    const char* pool_env = getenv("TKY_FIBER_STACK_POOL");
    if (pool_env && strcmp(pool_env, "0") == 0) {
        g_fiber_stack_pool_enabled = 0;
    }
    g_fiber_page_size = page_size;
    g_fiber_default_stack_total = page_size + usable;
}

static pthread_key_t g_worker_key;
static pthread_once_t g_worker_key_once = PTHREAD_ONCE_INIT;

static void init_worker_key(void) {
    pthread_key_create(&g_worker_key, NULL);
}

static __attribute__((noinline)) TkyWorker* tky_current_worker(void) {
    return (TkyWorker*)pthread_getspecific(g_worker_key);
}

/* Timer min-heap entry */
typedef struct {
    int64_t wake_ns;
    TkyFiber* fiber;
} TkyTimerItem;

typedef struct {
    /* Runnable FIFO deque */
    pthread_mutex_t run_mu;
    pthread_cond_t run_cv;
    TkyFiber* run_head;
    TkyFiber* run_tail;

    /* Timer min-heap */
    pthread_mutex_t timer_mu;
    pthread_cond_t timer_cv;
    TkyTimerItem* timers;
    size_t timer_len;
    size_t timer_cap;

    _Atomic bool shutdown;
    _Atomic int32_t live_fibers;
    int num_workers;
} TkyScheduler;

static TkyScheduler g_sched;

static int64_t monotonic_now_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t)ts.tv_sec * 1000000000LL + (int64_t)ts.tv_nsec;
}

int64_t tky_clock_now_ms(void) {
    return monotonic_now_ns() / 1000000LL;
}

static void tky_zip_group_unref(TkyZipGroup* g) {
    if (!g) return;
    if (atomic_fetch_sub_explicit(&g->refs, 1, memory_order_acq_rel) == 1) {
        pthread_mutex_destroy(&g->mu);
        free(g->fibers);
        free(g);
    }
}

static void tky_fiber_stack_free(void* mem, size_t total_size) {
    if (!mem) return;
    if (g_fiber_stack_pool_enabled &&
        total_size == g_fiber_default_stack_total &&
        !atomic_load_explicit(&g_sched.shutdown, memory_order_acquire)) {
        TkyWorker* cw = tky_current_worker();
        if (cw && cw->stack_cache_len < TKY_WORKER_STACK_CACHE_CAP) {
            cw->stack_cache[cw->stack_cache_len++] = mem;
            return;
        }
        pthread_mutex_lock(&g_stack_pool_mu);
        if (g_stack_pool_len < TKY_GLOBAL_STACK_POOL_CAP) {
            g_stack_pool[g_stack_pool_len++] = mem;
            pthread_mutex_unlock(&g_stack_pool_mu);
            return;
        }
        pthread_mutex_unlock(&g_stack_pool_mu);
    }
    munmap(mem, total_size);
}

static void* tky_fiber_stack_alloc(size_t total_size, size_t page_size) {
    if (g_fiber_stack_pool_enabled &&
        total_size == g_fiber_default_stack_total) {
        TkyWorker* cw = tky_current_worker();
        if (cw && cw->stack_cache_len > 0U) {
            return cw->stack_cache[--cw->stack_cache_len];
        }
        pthread_mutex_lock(&g_stack_pool_mu);
        if (g_stack_pool_len > 0U) {
            void* pooled = g_stack_pool[--g_stack_pool_len];
            pthread_mutex_unlock(&g_stack_pool_mu);
            return pooled;
        }
        pthread_mutex_unlock(&g_stack_pool_mu);
    }
    void* mem = mmap(NULL, total_size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (mem == MAP_FAILED) {
        fprintf(stderr, "tky_rt: mmap failed for fiber stack\n");
        abort();
    }
    if (mprotect(mem, page_size, PROT_NONE) != 0) {
        fprintf(stderr, "tky_rt: mprotect guard page failed\n");
        abort();
    }
    return mem;
}

static void tky_worker_drain_stack_cache(TkyWorker* w) {
    if (!w) return;
    while (w->stack_cache_len > 0U) {
        void* mem = w->stack_cache[--w->stack_cache_len];
        munmap(mem, g_fiber_default_stack_total);
    }
}

static void tky_global_drain_stack_pool(void) {
    pthread_mutex_lock(&g_stack_pool_mu);
    while (g_stack_pool_len > 0U) {
        void* mem = g_stack_pool[--g_stack_pool_len];
        munmap(mem, g_fiber_default_stack_total);
    }
    pthread_mutex_unlock(&g_stack_pool_mu);
}

static void tky_fiber_unref(TkyFiber* f) {
    if (!f) return;
    if (atomic_fetch_sub_explicit(&f->refs, 1, memory_order_acq_rel) == 1) {
        tky_release(f->outcome.value);
        f->outcome.value = tky_unit();
        tky_release(f->wait_wake_obj);
        f->wait_wake_obj = tky_unit();
        pthread_mutex_destroy(&f->wait_mu);
        pthread_mutex_destroy(&f->join_mu);
#ifdef TKY_TSAN_ENABLED
        if (f->tsan_fiber) {
            __tsan_destroy_fiber(f->tsan_fiber);
            f->tsan_fiber = NULL;
        }
#endif
        if (f->stack_mmap) {
            tky_fiber_stack_free(f->stack_mmap, f->stack_total_size);
        }
        free(f);
    }
}

static void sched_enqueue(TkyFiber* f) {
    pthread_mutex_lock(&g_sched.run_mu);
    f->next = NULL;
    if (g_sched.run_tail) {
        g_sched.run_tail->next = f;
        g_sched.run_tail = f;
    } else {
        g_sched.run_head = f;
        g_sched.run_tail = f;
    }
    pthread_cond_signal(&g_sched.run_cv);
    pthread_mutex_unlock(&g_sched.run_mu);
}

static void timer_heap_push_locked(int64_t wake_ns, TkyFiber* f) {
    if (g_sched.timer_len == g_sched.timer_cap) {
        if (g_sched.timer_cap > SIZE_MAX / 2U) tky_oom_abort("timer_heap_push_locked");
        size_t new_cap = g_sched.timer_cap == 0 ? 32U : g_sched.timer_cap * 2U;
        g_sched.timers = (TkyTimerItem*)tky_xrealloc_array(g_sched.timers, new_cap, sizeof(TkyTimerItem), "timer_heap_push_locked");
        g_sched.timer_cap = new_cap;
    }
    size_t idx = g_sched.timer_len++;
    g_sched.timers[idx].wake_ns = wake_ns;
    g_sched.timers[idx].fiber = f;
    while (idx > 0) {
        size_t parent = (idx - 1) / 2;
        if (g_sched.timers[parent].wake_ns <= g_sched.timers[idx].wake_ns) break;
        TkyTimerItem tmp = g_sched.timers[parent];
        g_sched.timers[parent] = g_sched.timers[idx];
        g_sched.timers[idx] = tmp;
        idx = parent;
    }
}

static TkyTimerItem timer_heap_pop_locked(void) {
    TkyTimerItem top = g_sched.timers[0];
    g_sched.timer_len--;
    if (g_sched.timer_len > 0) {
        g_sched.timers[0] = g_sched.timers[g_sched.timer_len];
        size_t idx = 0;
        for (;;) {
            size_t left = 2 * idx + 1;
            size_t right = 2 * idx + 2;
            size_t smallest = idx;
            if (left < g_sched.timer_len && g_sched.timers[left].wake_ns < g_sched.timers[smallest].wake_ns) {
                smallest = left;
            }
            if (right < g_sched.timer_len && g_sched.timers[right].wake_ns < g_sched.timers[smallest].wake_ns) {
                smallest = right;
            }
            if (smallest == idx) break;
            TkyTimerItem tmp = g_sched.timers[idx];
            g_sched.timers[idx] = g_sched.timers[smallest];
            g_sched.timers[smallest] = tmp;
            idx = smallest;
        }
    }
    return top;
}

static void sched_park_timer(TkyFiber* f, int64_t wake_ns) {
    pthread_mutex_lock(&g_sched.timer_mu);
    if (atomic_load_explicit(&f->ctx.cancel_mask_depth, memory_order_acquire) == 0 &&
        atomic_load_explicit(&f->ctx.cancelled, memory_order_acquire) != 0) {
        pthread_mutex_unlock(&g_sched.timer_mu);
        sched_enqueue(f);
        return;
    }
    timer_heap_push_locked(wake_ns, f);
    pthread_cond_signal(&g_sched.timer_cv);
    pthread_mutex_unlock(&g_sched.timer_mu);
}

static void tky_fiber_cancel(TkyFiber* f) {
    if (!f) return;
    atomic_store_explicit(&f->ctx.cancelled, 1, memory_order_release);
    /* Wake timer thread so sleeping cancelled fibers wake immediately */
    pthread_mutex_lock(&g_sched.timer_mu);
    pthread_cond_signal(&g_sched.timer_cv);
    pthread_mutex_unlock(&g_sched.timer_mu);
    /* Wake sync-primitive waiter if parked */
    pthread_mutex_lock(&f->wait_mu);
    void (*wake_fn)(TkyFiber*, void*) = f->wait_wake_fn;
    TkyVal wake_obj = f->wait_wake_obj;
    f->wait_wake_fn = NULL;
    f->wait_wake_obj = tky_unit();
    pthread_mutex_unlock(&f->wait_mu);
    if (wake_fn) {
        wake_fn(f, wake_obj.obj);
        tky_release(wake_obj);
    }
}

static void* timer_thread_main(void* arg) {
    (void)arg;
    pthread_mutex_lock(&g_sched.timer_mu);
    while (!atomic_load_explicit(&g_sched.shutdown, memory_order_acquire)) {
        int64_t now = monotonic_now_ns();

        /* First wake any unmasked cancelled sleeping fibers immediately */
        for (size_t i = 0; i < g_sched.timer_len; ) {
            TkyFiber* f = g_sched.timers[i].fiber;
            if (atomic_load_explicit(&f->ctx.cancel_mask_depth, memory_order_acquire) == 0 &&
                atomic_load_explicit(&f->ctx.cancelled, memory_order_acquire) != 0) {
                g_sched.timers[i] = g_sched.timers[--g_sched.timer_len];
                sched_enqueue(f);
            } else {
                i++;
            }
        }
        /* Re-heapify if needed (small N, simple bubble-down) */
        for (size_t i = g_sched.timer_len / 2; i > 0; i--) {
            size_t idx = i - 1;
            for (;;) {
                size_t l = 2 * idx + 1, r = 2 * idx + 2, s = idx;
                if (l < g_sched.timer_len && g_sched.timers[l].wake_ns < g_sched.timers[s].wake_ns) s = l;
                if (r < g_sched.timer_len && g_sched.timers[r].wake_ns < g_sched.timers[s].wake_ns) s = r;
                if (s == idx) break;
                TkyTimerItem tmp = g_sched.timers[idx];
                g_sched.timers[idx] = g_sched.timers[s];
                g_sched.timers[s] = tmp;
                idx = s;
            }
        }

        while (g_sched.timer_len > 0 && g_sched.timers[0].wake_ns <= now) {
            TkyTimerItem item = timer_heap_pop_locked();
            sched_enqueue(item.fiber);
        }

        if (atomic_load_explicit(&g_sched.shutdown, memory_order_acquire)) break;

        if (g_sched.timer_len == 0) {
            pthread_cond_wait(&g_sched.timer_cv, &g_sched.timer_mu);
        } else {
            int64_t wait_ns = g_sched.timers[0].wake_ns - now;
            if (wait_ns < 0) wait_ns = 0;
            struct timespec rt;
            clock_gettime(CLOCK_REALTIME, &rt);
            int64_t target_ns = (int64_t)rt.tv_nsec + wait_ns;
            rt.tv_sec += target_ns / 1000000000LL;
            rt.tv_nsec = target_ns % 1000000000LL;
            pthread_cond_timedwait(&g_sched.timer_cv, &g_sched.timer_mu, &rt);
        }
    }
    pthread_mutex_unlock(&g_sched.timer_mu);
    return NULL;
}

static TkyFiber* tky_fiber_create(bool is_main, TkyMainFn main_fn, TkyVal thunk, const TkyEnv* env) {
    pthread_once(&g_fiber_stack_cfg_once, init_fiber_stack_cfg);
    size_t page_size = g_fiber_page_size;
    TkyWorker* parent = is_main ? NULL : tky_current_worker();
    size_t total_size = g_fiber_default_stack_total;
    if (parent && parent->current && parent->current->child_stack_total > total_size) {
        total_size = parent->current->child_stack_total;
    }
    if (is_main) {
        size_t usable_stack = 64ULL * 1024ULL * 1024ULL;
        const char* mb_env = getenv("TKY_MAIN_STACK_MB");
        if (mb_env && mb_env[0] != '\0') {
            long mb = strtol(mb_env, NULL, 10);
            if (mb >= 8 && mb <= 1024) usable_stack = (size_t)mb * 1024ULL * 1024ULL;
        }
        total_size = page_size + usable_stack;
    }

    void* mem = tky_fiber_stack_alloc(total_size, page_size);

    TkyFiber* f = (TkyFiber*)tky_xcalloc(1, sizeof(TkyFiber), "tky_fiber_create");

    f->stack_mmap = mem;
    f->stack_total_size = total_size;
    f->child_stack_total = parent && parent->current ? parent->current->child_stack_total : 0;
    f->jobs = parent && parent->current ? parent->current->jobs : g_sched.num_workers;
    f->is_main = is_main;
    f->main_fn = main_fn;
    tky_promote_shared_val(thunk);
    f->thunk = tky_retain(thunk);
    if (env) {
        for (int i = 0; i < TKY_MAX_CAPS; i++) {
            tky_promote_shared_val(env->caps[i]);
            f->env.caps[i] = tky_retain(env->caps[i]);
        }
    }
    int32_t live_after = atomic_fetch_add_explicit(&g_sched.live_fibers, 1, memory_order_acq_rel) + 1;
    f->ctx.reductions = TKY_REDUCTION_BUDGET;
    f->ctx.fuel = (live_after <= 1) ? TKY_SINGLE_FIBER_FUEL_BUDGET : TKY_FUEL_BUDGET;
    if (live_after > 1) {
        TkyWorker* cw = tky_current_worker();
        if (cw && cw->current && cw->current->ctx.fuel > TKY_FUEL_BUDGET) {
            cw->current->ctx.fuel = TKY_FUEL_BUDGET;
        }
    }
    atomic_init(&f->ctx.cancelled, 0);
    atomic_init(&f->ctx.cancel_mask_depth, 0);
    f->ctx.fiber = f;
    f->status = TKY_DONE_OK;
    f->outcome.value = tky_unit();
    f->wait_wake_obj = tky_unit();
    pthread_mutex_init(&f->wait_mu, NULL);
    pthread_mutex_init(&f->join_mu, NULL);
    atomic_init(&f->refs, 2); /* 1 for scheduler, 1 for parent/caller */
#ifdef TKY_TSAN_ENABLED
    f->tsan_fiber = __tsan_create_fiber(0);
#endif

    uintptr_t stack_top = ((uintptr_t)mem + total_size) & ~(uintptr_t)15;

#if defined(__aarch64__) || defined(_M_ARM64)
    f->cpu.regs[0] = (uint64_t)(uintptr_t)f;                /* x19 = TkyFiber* */
    f->cpu.regs[10] = 0;                                    /* x29 (fp) = 0 */
    f->cpu.regs[11] = (uint64_t)(uintptr_t)tky_fiber_trampoline; /* x30 (lr) */
    f->cpu.regs[12] = (uint64_t)stack_top;                  /* sp (16-byte aligned) */
#elif defined(__x86_64__) || defined(_M_X64)
    /* x86_64 SysV ABI: stack must be 16-byte aligned before `call`, so trampoline jumps directly */
    f->cpu.regs[2] = (uint64_t)(uintptr_t)f;                /* r12 = TkyFiber* */
    f->cpu.regs[1] = 0;                                     /* rbp = 0 */
    f->cpu.regs[6] = (uint64_t)stack_top;                   /* rsp */
    f->cpu.regs[7] = (uint64_t)(uintptr_t)tky_fiber_trampoline; /* rip */
#endif

    return f;
}

static __attribute__((noinline)) void fiber_yield_to_sched(TkyFiber* f, TkyParkKind kind) {
    TkyWorker* w = tky_current_worker();
    f->park_kind = kind;
#ifdef TKY_TSAN_ENABLED
    __tsan_switch_to_fiber(w->tsan_sched_fiber, 0);
#endif
    tky_ctx_switch(&f->cpu, &w->sched_ctx);
    /* Resumed on a (possibly different!) worker thread! */
    f->ctx.worker_id = tky_current_worker()->id;
}

void tky_fiber_entry(TkyFiber* f) {
    f->ctx.worker_id = tky_current_worker()->id;

    if (f->is_main && f->main_fn) {
        f->status = f->main_fn(&f->ctx, &f->env, &f->outcome);
    } else if (f->native_fn) {
        f->status = f->native_fn(&f->ctx, &f->env, f->native_arg, &f->outcome);
    } else {
        TkyVal unit_arg = tky_unit();
        f->status = tky_closure_call(&f->ctx, &f->env, f->thunk, 1, &unit_arg, &f->outcome);
    }

    /* Release fiber's retained thunk and env entries BEFORE parking as DONE */
    tky_release(f->thunk);
    f->thunk = tky_unit();
    for (int i = 0; i < TKY_MAX_CAPS; i++) {
        tky_release(f->env.caps[i]);
        f->env.caps[i] = tky_unit();
    }

    /* Structured concurrency: zip/all cancels siblings on error; race cancels losers on first completion */
    if (f->zip_group) {
        TkyZipGroup* g = f->zip_group;
        if (g->is_race) {
            pthread_mutex_lock(&g->mu);
            if (g->winner < 0) {
                for (uint32_t i = 0; i < g->count; i++) {
                    if (g->fibers[i] == f) {
                        g->winner = (int32_t)i;
                    } else if (g->fibers[i]) {
                        tky_fiber_cancel(g->fibers[i]);
                    }
                }
            }
            pthread_mutex_unlock(&g->mu);
        } else if (f->status != TKY_DONE_OK) {
            pthread_mutex_lock(&g->mu);
            for (uint32_t i = 0; i < g->count; i++) {
                if (g->fibers[i] && g->fibers[i] != f) {
                    tky_fiber_cancel(g->fibers[i]);
                }
            }
            pthread_mutex_unlock(&g->mu);
        }
        tky_zip_group_unref(f->zip_group);
        f->zip_group = NULL;
    }

    if (!f->is_main) {
        tky_promote_shared_val(f->outcome.value);
    }
    fiber_yield_to_sched(f, PARK_DONE);
    /* Never returns */
    abort();
}

static void* worker_thread_main(void* arg) {
    TkyWorker* w = (TkyWorker*)arg;
    pthread_setspecific(g_worker_key, w);
#ifdef TKY_TSAN_ENABLED
    w->tsan_sched_fiber = __tsan_get_current_fiber();
#endif

    for (;;) {
        pthread_mutex_lock(&g_sched.run_mu);
        while (!g_sched.run_head && !atomic_load_explicit(&g_sched.shutdown, memory_order_acquire)) {
            pthread_cond_wait(&g_sched.run_cv, &g_sched.run_mu);
        }
        if (atomic_load_explicit(&g_sched.shutdown, memory_order_acquire) && !g_sched.run_head) {
            pthread_mutex_unlock(&g_sched.run_mu);
            break;
        }
        TkyFiber* f = g_sched.run_head;
        g_sched.run_head = f->next;
        if (!g_sched.run_head) g_sched.run_tail = NULL;
        f->next = NULL;
        pthread_mutex_unlock(&g_sched.run_mu);

        /* Run fiber on its own stack */
        w->current = f;
        f->ctx.worker_id = w->id;
        f->ctx.reductions = TKY_REDUCTION_BUDGET;
        f->ctx.fuel = (atomic_load_explicit(&g_sched.live_fibers, memory_order_acquire) <= 1)
                          ? TKY_SINGLE_FIBER_FUEL_BUDGET
                          : TKY_FUEL_BUDGET;
        f->park_kind = PARK_NONE;

#ifdef TKY_TSAN_ENABLED
        __tsan_switch_to_fiber(f->tsan_fiber, 0);
#endif
        tky_ctx_switch(&w->sched_ctx, &f->cpu);

        /* CRITICAL M:N SAFETY: We are now back on worker's scheduler stack!
         * Only NOW is it safe to expose `f` to other worker threads! */
        w->current = NULL;

        switch (f->park_kind) {
            case PARK_REQUEUE:
                sched_enqueue(f);
                break;
            case PARK_TIMER:
                sched_park_timer(f, f->wake_ns);
                break;
            case PARK_JOIN: {
                TkyFiber* target = f->join_target;
                f->join_target = NULL;
                pthread_mutex_lock(&target->join_mu);
                if (target->finished) {
                    pthread_mutex_unlock(&target->join_mu);
                    sched_enqueue(f);
                } else {
                    target->waiter = f;
                    pthread_mutex_unlock(&target->join_mu);
                }
                break;
            }
            case PARK_WAIT: {
                void (*commit)(TkyFiber*, void*) = f->park_commit_fn;
                void* arg = f->park_commit_arg;
                f->park_commit_fn = NULL;
                f->park_commit_arg = NULL;
                commit(f, arg);
                break;
            }
            case PARK_DONE: {
                pthread_mutex_lock(&f->join_mu);
                f->finished = true;
                TkyFiber* waiter = f->waiter;
                f->waiter = NULL;
                pthread_mutex_unlock(&f->join_mu);

                if (waiter) {
                    sched_enqueue(waiter);
                }
                if (f->is_main) {
                    pthread_mutex_lock(&g_sched.run_mu);
                    atomic_store_explicit(&g_sched.shutdown, true, memory_order_release);
                    pthread_cond_broadcast(&g_sched.run_cv);
                    pthread_mutex_unlock(&g_sched.run_mu);

                    pthread_mutex_lock(&g_sched.timer_mu);
                    pthread_cond_broadcast(&g_sched.timer_cv);
                    pthread_mutex_unlock(&g_sched.timer_mu);
                }
                atomic_fetch_sub_explicit(&g_sched.live_fibers, 1, memory_order_acq_rel);
                tky_fiber_unref(f); /* drop scheduler's ref */
                break;
            }
            default:
                break;
        }
    }
    tky_worker_drain_stack_cache(w);
    tky_tls_cleanup_current_thread();
    return NULL;
}

/* ---- Fiber Primitives ---- */

TkyStatus tky_safepoint_slow(TkyFiberCtx* ctx) {
    if (tky_ctx_is_cancelled(ctx)) {
        ctx->fuel = -1;
        return TKY_DONE_CANCELLED;
    }
    if (ctx->fiber == NULL || atomic_load_explicit(&g_sched.live_fibers, memory_order_relaxed) <= 1) {
        ctx->fuel = TKY_SINGLE_FIBER_FUEL_BUDGET;
        return TKY_DONE_OK;
    }
    ctx->fuel = TKY_FUEL_BUDGET;
    TkyStatus st = tky_yield_from_safepoint(ctx);
    if (st != TKY_DONE_OK) {
        ctx->fuel = -1;
        return st;
    }
    return st;
}

TkyStatus tky_yield_from_safepoint(TkyFiberCtx* ctx) {
    TkyFiber* f = (TkyFiber*)ctx->fiber;
    if (atomic_load_explicit(&ctx->cancel_mask_depth, memory_order_acquire) == 0 &&
        atomic_load_explicit(&ctx->cancelled, memory_order_acquire) != 0) {
        return TKY_DONE_CANCELLED;
    }
    fiber_yield_to_sched(f, PARK_REQUEUE);
    if (atomic_load_explicit(&ctx->cancel_mask_depth, memory_order_acquire) == 0 &&
        atomic_load_explicit(&ctx->cancelled, memory_order_acquire) != 0) {
        return TKY_DONE_CANCELLED;
    }
    return TKY_DONE_OK;
}

TkyStatus tky_fiber_yield_now(TkyFiberCtx* ctx) {
    return tky_yield_from_safepoint(ctx);
}

int64_t tky_fiber_worker_id(TkyFiberCtx* ctx) {
    return (int64_t)ctx->worker_id;
}

TkyStatus tky_clock_sleep_ms(TkyFiberCtx* ctx, int64_t ms) {
    if (atomic_load_explicit(&ctx->cancel_mask_depth, memory_order_acquire) == 0 &&
        atomic_load_explicit(&ctx->cancelled, memory_order_acquire) != 0) {
        return TKY_DONE_CANCELLED;
    }
    if (ms <= 0) {
        return tky_yield_from_safepoint(ctx);
    }
    TkyFiber* f = (TkyFiber*)ctx->fiber;
    f->wake_ns = monotonic_now_ns() + ms * 1000000LL;
    fiber_yield_to_sched(f, PARK_TIMER);
    if (atomic_load_explicit(&ctx->cancel_mask_depth, memory_order_acquire) == 0 &&
        atomic_load_explicit(&ctx->cancelled, memory_order_acquire) != 0) {
        return TKY_DONE_CANCELLED;
    }
    return TKY_DONE_OK;
}

static void tky_fiber_join_raw(TkyFiberCtx* ctx, TkyFiber* target) {
    TkyFiber* self = (TkyFiber*)ctx->fiber;
    pthread_mutex_lock(&target->join_mu);
    bool done = target->finished;
    pthread_mutex_unlock(&target->join_mu);
    if (!done) {
        self->join_target = target;
        fiber_yield_to_sched(self, PARK_JOIN);
    }
}

/* Fiber handle object for @fiber.fork / @fiber.join */
typedef struct {
    TkyObjHeader hdr;
    TkyFiber* fiber;
    bool joined;
} TkyFiberHandle;

static void tky_fiber_handle_drop(TkyObjHeader* obj) {
    TkyFiberHandle* h = (TkyFiberHandle*)obj;
    if (h->fiber) {
        /* Safe for unjoined detached fibers: outcome.value is released in tky_fiber_unref
         * once both scheduler and handle drop their references. */
        tky_fiber_unref(h->fiber);
        h->fiber = NULL;
    }
}

TkyStatus tky_fiber_fork(TkyFiberCtx* ctx, const TkyEnv* env, TkyVal thunk, TkyOutcome* out) {
    (void)ctx;
    TkyFiber* child = tky_fiber_create(false, NULL, thunk, env);
    TkyFiberHandle* h = (TkyFiberHandle*)tky_alloc_obj(
        sizeof(TkyFiberHandle),
        TKY_OBJ_FIBER,
        0,
        tky_fiber_handle_drop
    );
    h->fiber = child;
    h->joined = false;
    sched_enqueue(child);
    out->value = tky_obj(&h->hdr);
    return TKY_DONE_OK;
}

TkyStatus tky_fiber_join(TkyFiberCtx* ctx, TkyVal fiber_val, TkyOutcome* out) {
    TkyFiberHandle* h = (TkyFiberHandle*)fiber_val.obj;
    TkyFiber* target = h->fiber;
    tky_fiber_join_raw(ctx, target);
    h->joined = true;
    out->value = target->outcome.value;
    target->outcome.value = tky_unit();
    return target->status;
}

TkyStatus tky_fiber_zip(
    TkyFiberCtx* ctx,
    const TkyEnv* env,
    TkyVal left_thunk,
    TkyVal right_thunk,
    TkyOutcome* out
) {
    TkyFiber* left = tky_fiber_create(false, NULL, left_thunk, env);
    TkyFiber* right = tky_fiber_create(false, NULL, right_thunk, env);

    TkyZipGroup* group = (TkyZipGroup*)tky_xcalloc(1, sizeof(TkyZipGroup), "tky_fiber_zip");
    pthread_mutex_init(&group->mu, NULL);
    atomic_init(&group->refs, 2);
    group->count = 2;
    group->fibers = (TkyFiber**)tky_xcalloc(2, sizeof(TkyFiber*), "tky_fiber_zip");
    group->fibers[0] = left;
    group->fibers[1] = right;
    left->zip_group = group;
    right->zip_group = group;

    sched_enqueue(left);
    sched_enqueue(right);

    /* Structured concurrency: ALWAYS await BOTH children before returning */
    tky_fiber_join_raw(ctx, left);
    tky_fiber_join_raw(ctx, right);

    TkyStatus ls = left->status;
    TkyStatus rs = right->status;
    TkyVal lv = left->outcome.value;
    TkyVal rv = right->outcome.value;
    left->outcome.value = tky_unit();
    right->outcome.value = tky_unit();

    tky_fiber_unref(left);
    tky_fiber_unref(right);

    if (ls == TKY_DONE_OK && rs == TKY_DONE_OK) {
        TkyVal pair[2] = { lv, rv };
        out->value = tky_box_new(TKY_OBJ_TUPLE, 0, 2, pair);
        tky_release(lv);
        tky_release(rv);
        return TKY_DONE_OK;
    }

    if (ls == TKY_DONE_ERR) {
        tky_release(rv);
        out->value = lv;
        return TKY_DONE_ERR;
    }
    if (rs == TKY_DONE_ERR) {
        tky_release(lv);
        out->value = rv;
        return TKY_DONE_ERR;
    }

    tky_release(lv);
    tky_release(rv);
    out->value = tky_unit();
    return TKY_DONE_CANCELLED;
}

TkyStatus tky_fiber_all(
    TkyFiberCtx* ctx,
    const TkyEnv* env,
    TkyVal thunk_list,
    TkyOutcome* out
) {
    uint32_t n = tky_box_len(thunk_list);
    if (n == 0) {
        out->value = tky_list_new(0, NULL);
        return TKY_DONE_OK;
    }

    TkyZipGroup* group = (TkyZipGroup*)tky_xcalloc(1, sizeof(TkyZipGroup), "tky_fiber_all");
    pthread_mutex_init(&group->mu, NULL);
    atomic_init(&group->refs, n);
    group->count = n;
    group->fibers = (TkyFiber**)tky_xcalloc(n, sizeof(TkyFiber*), "tky_fiber_all");

    TkyFiber** children = (TkyFiber**)tky_xcalloc(n, sizeof(TkyFiber*), "tky_fiber_all");
    for (uint32_t i = 0; i < n; i++) {
        TkyVal thunk = tky_box_get(thunk_list, i);
        children[i] = tky_fiber_create(false, NULL, thunk, env);
        children[i]->zip_group = group;
        group->fibers[i] = children[i];
        tky_release(thunk);
    }
    for (uint32_t i = 0; i < n; i++) {
        sched_enqueue(children[i]);
    }
    for (uint32_t i = 0; i < n; i++) {
        tky_fiber_join_raw(ctx, children[i]);
    }

    TkyStatus final_status = TKY_DONE_OK;
    TkyVal err_val = tky_unit();
    TkyVal* vals = (TkyVal*)tky_xcalloc(n, sizeof(TkyVal), "tky_fiber_all");

    for (uint32_t i = 0; i < n; i++) {
        TkyStatus cs = children[i]->status;
        if (cs == TKY_DONE_ERR && final_status != TKY_DONE_ERR) {
            /* Prioritize TKY_DONE_ERR over TKY_DONE_CANCELLED (matches tky_fiber_zip) */
            tky_release(err_val);
            final_status = TKY_DONE_ERR;
            err_val = children[i]->outcome.value;
            children[i]->outcome.value = tky_unit();
        } else if (final_status == TKY_DONE_OK && cs != TKY_DONE_OK) {
            final_status = cs;
            err_val = children[i]->outcome.value;
            children[i]->outcome.value = tky_unit();
        } else if (cs == TKY_DONE_OK) {
            vals[i] = children[i]->outcome.value;
            children[i]->outcome.value = tky_unit();
        } else {
            tky_release(children[i]->outcome.value);
            children[i]->outcome.value = tky_unit();
        }
        tky_fiber_unref(children[i]);
    }
    free(children);

    if (final_status == TKY_DONE_OK) {
        out->value = tky_list_new(n, vals);
        for (uint32_t i = 0; i < n; i++) tky_release(vals[i]);
        free(vals);
        return TKY_DONE_OK;
    }

    for (uint32_t i = 0; i < n; i++) tky_release(vals[i]);
    free(vals);
    out->value = err_val;
    return final_status;
}

/* Scope.acquireRelease: deterministic LIFO finalizer even on ERR or CANCELLED */
TkyStatus tky_scope_acquire_release(
    TkyFiberCtx* ctx,
    const TkyEnv* env,
    TkyVal acquire_thunk,
    TkyVal release_fn,
    TkyVal use_fn,
    TkyOutcome* out
) {
    TkyVal unit_arg = tky_unit();
    TkyOutcome acq_out = { tky_unit() };
    TkyStatus st = tky_closure_call(ctx, env, acquire_thunk, 1, &unit_arg, &acq_out);
    if (st != TKY_DONE_OK) {
        *out = acq_out;
        return st;
    }

    TkyVal resource = acq_out.value;
    TkyOutcome use_out = { tky_unit() };
    TkyStatus use_st = tky_closure_call(ctx, env, use_fn, 1, &resource, &use_out);

    /* Unconditionally run release_fn(resource) with cancel_mask_depth incremented
     * so concurrent sibling cancellations neither interrupt finalizers nor get lost. */
    atomic_fetch_add_explicit(&ctx->cancel_mask_depth, 1, memory_order_acq_rel);
    TkyOutcome rel_out = { tky_unit() };
    (void)tky_closure_call(ctx, env, release_fn, 1, &resource, &rel_out);
    tky_release(rel_out.value);
    atomic_fetch_sub_explicit(&ctx->cancel_mask_depth, 1, memory_order_acq_rel);

    tky_release(resource);
    *out = use_out;
    return use_st;
}

TkyStatus tky_scope_ensuring(
    TkyFiberCtx* ctx,
    const TkyEnv* env,
    TkyVal body_thunk,
    TkyVal finalizer_thunk,
    TkyOutcome* out
) {
    TkyVal unit_arg = tky_unit();
    TkyOutcome body_out = { tky_unit() };
    TkyStatus body_st = tky_closure_call(ctx, env, body_thunk, 1, &unit_arg, &body_out);

    atomic_fetch_add_explicit(&ctx->cancel_mask_depth, 1, memory_order_acq_rel);
    TkyOutcome fin_out = { tky_unit() };
    (void)tky_closure_call(ctx, env, finalizer_thunk, 1, &unit_arg, &fin_out);
    tky_release(fin_out.value);
    atomic_fetch_sub_explicit(&ctx->cancel_mask_depth, 1, memory_order_acq_rel);

    *out = body_out;
    return body_st;
}

TkyStatus tky_scope_on_interrupt(
    TkyFiberCtx* ctx,
    const TkyEnv* env,
    TkyVal body_thunk,
    TkyVal interrupt_thunk,
    TkyOutcome* out
) {
    TkyVal unit_arg = tky_unit();
    TkyOutcome body_out = { tky_unit() };
    TkyStatus body_st = tky_closure_call(ctx, env, body_thunk, 1, &unit_arg, &body_out);

    if (body_st == TKY_DONE_CANCELLED) {
        atomic_fetch_add_explicit(&ctx->cancel_mask_depth, 1, memory_order_acq_rel);
        TkyOutcome int_out = { tky_unit() };
        (void)tky_closure_call(ctx, env, interrupt_thunk, 1, &unit_arg, &int_out);
        tky_release(int_out.value);
        atomic_fetch_sub_explicit(&ctx->cancel_mask_depth, 1, memory_order_acq_rel);
    }

    *out = body_out;
    return body_st;
}

TkyStatus tky_fiber_race(
    TkyFiberCtx* ctx,
    const TkyEnv* env,
    TkyVal left_thunk,
    TkyVal right_thunk,
    TkyOutcome* out
) {
    TkyFiber* left = tky_fiber_create(false, NULL, left_thunk, env);
    TkyFiber* right = tky_fiber_create(false, NULL, right_thunk, env);

    TkyZipGroup* group = (TkyZipGroup*)tky_xcalloc(1, sizeof(TkyZipGroup), "tky_fiber_race");
    pthread_mutex_init(&group->mu, NULL);
    atomic_init(&group->refs, 3); /* left, right, and this caller */
    group->count = 2;
    group->fibers = (TkyFiber**)tky_xcalloc(2, sizeof(TkyFiber*), "tky_fiber_race");
    group->fibers[0] = left;
    group->fibers[1] = right;
    group->is_race = true;
    group->winner = -1;
    left->zip_group = group;
    right->zip_group = group;

    sched_enqueue(left);
    sched_enqueue(right);

    /* Structured concurrency: ALWAYS await BOTH children so loser finalizers finish */
    tky_fiber_join_raw(ctx, left);
    tky_fiber_join_raw(ctx, right);

    int32_t winner = group->winner;
    tky_zip_group_unref(group);

    TkyStatus ls = left->status;
    TkyStatus rs = right->status;
    TkyVal lv = left->outcome.value;
    TkyVal rv = right->outcome.value;
    left->outcome.value = tky_unit();
    right->outcome.value = tky_unit();

    tky_fiber_unref(left);
    tky_fiber_unref(right);

    if (winner == 1) {
        tky_release(lv);
        out->value = rv;
        return rs;
    }
    tky_release(rv);
    out->value = lv;
    return ls;
}

static TkyStatus tky_timeout_sleep_trampoline(
    TkyFiberCtx* ctx,
    const TkyEnv* env,
    const TkyVal* captures,
    uint32_t argc,
    const TkyVal* argv,
    TkyOutcome* out
) {
    (void)env;
    (void)argc;
    (void)argv;
    TkyStatus st = tky_clock_sleep_ms(ctx, captures[0].i64);
    out->value = tky_unit();
    return st;
}

TkyStatus tky_clock_timeout(
    TkyFiberCtx* ctx,
    const TkyEnv* env,
    int64_t ms,
    TkyVal thunk,
    TkyOutcome* out
) {
    TkyVal ms_val = tky_int(ms);
    TkyVal timer_thunk = tky_closure_new(tky_timeout_sleep_trampoline, 1, &ms_val);

    TkyFiber* work = tky_fiber_create(false, NULL, thunk, env);
    TkyFiber* timer = tky_fiber_create(false, NULL, timer_thunk, env);
    tky_release(timer_thunk);

    TkyZipGroup* group = (TkyZipGroup*)tky_xcalloc(1, sizeof(TkyZipGroup), "tky_clock_timeout");
    pthread_mutex_init(&group->mu, NULL);
    atomic_init(&group->refs, 3);
    group->count = 2;
    group->fibers = (TkyFiber**)tky_xcalloc(2, sizeof(TkyFiber*), "tky_clock_timeout");
    group->fibers[0] = work;
    group->fibers[1] = timer;
    group->is_race = true;
    group->winner = -1;
    work->zip_group = group;
    timer->zip_group = group;

    sched_enqueue(work);
    sched_enqueue(timer);

    tky_fiber_join_raw(ctx, work);
    tky_fiber_join_raw(ctx, timer);

    int32_t winner = group->winner;
    tky_zip_group_unref(group);

    TkyStatus ws = work->status;
    TkyVal wv = work->outcome.value;
    work->outcome.value = tky_unit();
    tky_release(timer->outcome.value);
    timer->outcome.value = tky_unit();

    tky_fiber_unref(work);
    tky_fiber_unref(timer);

    if (winner == 0) {
        out->value = wv;
        return ws;
    }

    tky_release(wv);
    char msg_buf[128];
    snprintf(msg_buf, sizeof(msg_buf), "operation timed out after %" PRId64 "ms", ms);
    TkyVal msg = tky_str_from_cstr(msg_buf);
    out->value = tky_box_new(TKY_OBJ_ERROR, TKY_BUILTIN_TIMEOUT_ERROR_TAG, 1, &msg);
    tky_release(msg);
    return TKY_DONE_ERR;
}

/* ---- Schedule & Retry ---- */

typedef struct {
    TkyObjHeader hdr;
    int64_t delay_kind;  /* 0=none, 1=fixed, 2=exponential */
    int64_t max_retries; /* <0 means unlimited */
    int64_t base_ms;
} TkySchedule;

static TkyVal tky_schedule_new(int64_t delay_kind, int64_t max_retries, int64_t base_ms) {
    TkySchedule* s = (TkySchedule*)tky_alloc_obj(
        sizeof(TkySchedule),
        TKY_OBJ_SCHEDULE,
        0,
        NULL
    );
    s->delay_kind = delay_kind;
    s->max_retries = max_retries;
    s->base_ms = base_ms;
    return tky_obj(&s->hdr);
}

TkyVal tky_schedule_recurs(int64_t n) {
    return tky_schedule_new(0, n < 0 ? 0 : n, 0);
}

TkyVal tky_schedule_spaced(int64_t ms) {
    return tky_schedule_new(1, -1, ms < 0 ? 0 : ms);
}

TkyVal tky_schedule_exponential(int64_t base_ms) {
    return tky_schedule_new(2, -1, base_ms < 0 ? 0 : base_ms);
}

TkyVal tky_schedule_max_retries(int64_t n, TkyVal sched) {
    TkySchedule* old = (TkySchedule*)sched.obj;
    int64_t limit = n < 0 ? 0 : n;
    if (old->max_retries >= 0 && old->max_retries < limit) {
        limit = old->max_retries;
    }
    return tky_schedule_new(old->delay_kind, limit, old->base_ms);
}

TkyStatus tky_schedule_retry(
    TkyFiberCtx* ctx,
    const TkyEnv* env,
    TkyVal sched,
    TkyVal thunk,
    TkyOutcome* out
) {
    TkySchedule* s = (TkySchedule*)sched.obj;
    int64_t attempt = 0;
    TkyVal unit_arg = tky_unit();

    for (;;) {
        TkyOutcome res = { tky_unit() };
        TkyStatus st = tky_closure_call(ctx, env, thunk, 1, &unit_arg, &res);
        if (st == TKY_DONE_OK || st == TKY_DONE_CANCELLED) {
            *out = res;
            return st;
        }
        /* st == TKY_DONE_ERR */
        if (s->max_retries >= 0 && attempt >= s->max_retries) {
            *out = res;
            return TKY_DONE_ERR;
        }
        tky_release(res.value);

        int64_t delay_ms = 0;
        if (s->delay_kind == 1) {
            delay_ms = s->base_ms;
        } else if (s->delay_kind == 2) {
            uint32_t shift = (attempt >= 0 && attempt < 30) ? (uint32_t)attempt : 30U;
            if (s->base_ms <= 0) {
                delay_ms = 0;
            } else if ((uint64_t)s->base_ms > ((uint64_t)INT64_MAX >> shift)) {
                delay_ms = INT64_MAX;
            } else {
                delay_ms = (int64_t)((uint64_t)s->base_ms << shift);
            }
        }

        TkyStatus wait_st = delay_ms > 0
            ? tky_clock_sleep_ms(ctx, delay_ms)
            : tky_safepoint(ctx);
        if (wait_st != TKY_DONE_OK) {
            out->value = tky_unit();
            return wait_st;
        }
        attempt++;
    }
}

/* ---- Fiber-Parking Waiter Helpers ---- */

static bool fiber_is_cancelled_unmasked(TkyFiber* f) {
    return atomic_load_explicit(&f->ctx.cancel_mask_depth, memory_order_acquire) == 0 &&
           atomic_load_explicit(&f->ctx.cancelled, memory_order_acquire) != 0;
}

static void fiber_wait_set(TkyFiber* f, void (*wake_fn)(TkyFiber*, void*), TkyObjHeader* obj) {
    pthread_mutex_lock(&f->wait_mu);
    TkyVal old = f->wait_wake_obj;
    f->wait_wake_fn = wake_fn;
    f->wait_wake_obj = tky_retain(tky_obj(obj));
    pthread_mutex_unlock(&f->wait_mu);
    tky_release(old);
}

static void fiber_wait_clear(TkyFiber* f) {
    pthread_mutex_lock(&f->wait_mu);
    TkyVal old = f->wait_wake_obj;
    f->wait_wake_fn = NULL;
    f->wait_wake_obj = tky_unit();
    pthread_mutex_unlock(&f->wait_mu);
    tky_release(old);
}

typedef struct {
    TkyFiber** data;
    size_t len;
    size_t cap;
} TkyWaitList;

static void waitlist_push(TkyWaitList* wl, TkyFiber* f) {
    if (wl->len == wl->cap) {
        if (wl->cap > SIZE_MAX / 2U) tky_oom_abort("waitlist_push");
        size_t nc = wl->cap == 0 ? 4U : wl->cap * 2U;
        wl->data = (TkyFiber**)tky_xrealloc_array(wl->data, nc, sizeof(TkyFiber*), "waitlist_push");
        wl->cap = nc;
    }
    wl->data[wl->len++] = f;
}

static TkyFiber* waitlist_pop_front(TkyWaitList* wl) {
    if (wl->len == 0) return NULL;
    TkyFiber* f = wl->data[0];
    wl->len--;
    if (wl->len > 0) {
        memmove(&wl->data[0], &wl->data[1], wl->len * sizeof(TkyFiber*));
    }
    return f;
}

static bool waitlist_remove(TkyWaitList* wl, TkyFiber* f) {
    for (size_t i = 0; i < wl->len; i++) {
        if (wl->data[i] == f) {
            wl->len--;
            if (i < wl->len) {
                memmove(&wl->data[i], &wl->data[i + 1], (wl->len - i) * sizeof(TkyFiber*));
            }
            return true;
        }
    }
    return false;
}

/* ---- Deferred a ---- */

typedef struct {
    TkyObjHeader hdr;
    pthread_mutex_t mu;
    bool completed;
    TkyVal value;
    TkyWaitList waiters;
} TkyDeferred;

static void tky_deferred_drop(TkyObjHeader* obj) {
    TkyDeferred* d = (TkyDeferred*)obj;
    tky_release(d->value);
    free(d->waiters.data);
    pthread_mutex_destroy(&d->mu);
}

TkyVal tky_deferred_make(void) {
    TkyDeferred* d = (TkyDeferred*)tky_alloc_obj(
        sizeof(TkyDeferred),
        TKY_OBJ_DEFERRED,
        0,
        tky_deferred_drop
    );
    pthread_mutex_init(&d->mu, NULL);
    d->completed = false;
    d->value = tky_unit();
    d->waiters.data = NULL;
    d->waiters.len = 0;
    d->waiters.cap = 0;
    return tky_obj(&d->hdr);
}

static void deferred_cancel_wake(TkyFiber* f, void* arg) {
    TkyDeferred* d = (TkyDeferred*)arg;
    pthread_mutex_lock(&d->mu);
    bool removed = waitlist_remove(&d->waiters, f);
    pthread_mutex_unlock(&d->mu);
    if (removed) {
        sched_enqueue(f);
    }
}

static void deferred_park_commit(TkyFiber* f, void* arg) {
    TkyDeferred* d = (TkyDeferred*)arg;
    pthread_mutex_lock(&d->mu);
    if (d->completed || fiber_is_cancelled_unmasked(f)) {
        pthread_mutex_unlock(&d->mu);
        sched_enqueue(f);
        return;
    }
    fiber_wait_set(f, deferred_cancel_wake, &d->hdr);
    waitlist_push(&d->waiters, f);
    pthread_mutex_unlock(&d->mu);
}

bool tky_deferred_succeed(TkyVal dv, TkyVal v) {
    tky_promote_shared_val(v);
    TkyDeferred* d = (TkyDeferred*)dv.obj;
    pthread_mutex_lock(&d->mu);
    if (d->completed) {
        pthread_mutex_unlock(&d->mu);
        return false;
    }
    d->completed = true;
    d->value = tky_retain(v);
    TkyFiber** to_wake = d->waiters.data;
    size_t n = d->waiters.len;
    d->waiters.data = NULL;
    d->waiters.len = 0;
    d->waiters.cap = 0;
    for (size_t i = 0; i < n; i++) {
        fiber_wait_clear(to_wake[i]);
    }
    pthread_mutex_unlock(&d->mu);

    for (size_t i = 0; i < n; i++) {
        sched_enqueue(to_wake[i]);
    }
    free(to_wake);
    return true;
}

TkyStatus tky_deferred_await(TkyFiberCtx* ctx, TkyVal dv, TkyOutcome* out) {
    TkyDeferred* d = (TkyDeferred*)dv.obj;
    TkyFiber* self = (TkyFiber*)ctx->fiber;
    for (;;) {
        pthread_mutex_lock(&d->mu);
        if (d->completed) {
            out->value = tky_retain(d->value);
            pthread_mutex_unlock(&d->mu);
            return TKY_DONE_OK;
        }
        bool cancelled = fiber_is_cancelled_unmasked(self);
        pthread_mutex_unlock(&d->mu);
        if (cancelled) {
            out->value = tky_unit();
            return TKY_DONE_CANCELLED;
        }
        self->park_commit_fn = deferred_park_commit;
        self->park_commit_arg = d;
        fiber_yield_to_sched(self, PARK_WAIT);
    }
}

/* ---- Queue a (Bounded + Unbounded) ---- */

typedef struct {
    TkyObjHeader hdr;
    pthread_mutex_t mu;
    bool bounded;
    size_t max_cap;
    TkyVal* items;
    size_t buf_cap;
    size_t head;
    size_t len;
    TkyWaitList take_waiters;
    TkyWaitList offer_waiters;
} TkyQueue;

static void tky_queue_drop(TkyObjHeader* obj) {
    TkyQueue* q = (TkyQueue*)obj;
    for (size_t i = 0; i < q->len; i++) {
        size_t idx = (q->head + i) % q->buf_cap;
        tky_release(q->items[idx]);
    }
    free(q->items);
    free(q->take_waiters.data);
    free(q->offer_waiters.data);
    pthread_mutex_destroy(&q->mu);
}

static TkyVal tky_queue_new(bool bounded, int64_t cap) {
    TkyQueue* q = (TkyQueue*)tky_alloc_obj(
        sizeof(TkyQueue),
        TKY_OBJ_QUEUE,
        0,
        tky_queue_drop
    );
    pthread_mutex_init(&q->mu, NULL);
    q->bounded = bounded;
    q->max_cap = bounded ? (size_t)(cap < 1 ? 1 : cap) : 0;
    q->buf_cap = bounded ? q->max_cap : 8;
    q->items = (TkyVal*)tky_xcalloc(q->buf_cap, sizeof(TkyVal), "tky_queue_new");
    q->head = 0;
    q->len = 0;
    q->take_waiters.data = NULL;
    q->take_waiters.len = 0;
    q->take_waiters.cap = 0;
    q->offer_waiters.data = NULL;
    q->offer_waiters.len = 0;
    q->offer_waiters.cap = 0;
    return tky_obj(&q->hdr);
}

TkyVal tky_queue_bounded(int64_t cap) {
    return tky_queue_new(true, cap);
}

TkyVal tky_queue_unbounded(void) {
    return tky_queue_new(false, 0);
}

static void queue_offer_cancel_wake(TkyFiber* f, void* arg) {
    TkyQueue* q = (TkyQueue*)arg;
    pthread_mutex_lock(&q->mu);
    bool removed = waitlist_remove(&q->offer_waiters, f);
    pthread_mutex_unlock(&q->mu);
    if (removed) sched_enqueue(f);
}

static void queue_take_cancel_wake(TkyFiber* f, void* arg) {
    TkyQueue* q = (TkyQueue*)arg;
    pthread_mutex_lock(&q->mu);
    bool removed = waitlist_remove(&q->take_waiters, f);
    pthread_mutex_unlock(&q->mu);
    if (removed) sched_enqueue(f);
}

static void queue_offer_park_commit(TkyFiber* f, void* arg) {
    TkyQueue* q = (TkyQueue*)arg;
    pthread_mutex_lock(&q->mu);
    if (!q->bounded || q->len < q->max_cap || fiber_is_cancelled_unmasked(f)) {
        pthread_mutex_unlock(&q->mu);
        sched_enqueue(f);
        return;
    }
    fiber_wait_set(f, queue_offer_cancel_wake, &q->hdr);
    waitlist_push(&q->offer_waiters, f);
    pthread_mutex_unlock(&q->mu);
}

static void queue_take_park_commit(TkyFiber* f, void* arg) {
    TkyQueue* q = (TkyQueue*)arg;
    pthread_mutex_lock(&q->mu);
    if (q->len > 0 || fiber_is_cancelled_unmasked(f)) {
        pthread_mutex_unlock(&q->mu);
        sched_enqueue(f);
        return;
    }
    fiber_wait_set(f, queue_take_cancel_wake, &q->hdr);
    waitlist_push(&q->take_waiters, f);
    pthread_mutex_unlock(&q->mu);
}

TkyStatus tky_queue_offer(TkyFiberCtx* ctx, TkyVal qv, TkyVal v) {
    tky_promote_shared_val(v);
    TkyQueue* q = (TkyQueue*)qv.obj;
    TkyFiber* self = (TkyFiber*)ctx->fiber;
    for (;;) {
        pthread_mutex_lock(&q->mu);
        if (!q->bounded || q->len < q->max_cap) {
            if (!q->bounded && q->len == q->buf_cap) {
                if (q->buf_cap > SIZE_MAX / 2U) tky_oom_abort("tky_queue_offer");
                size_t new_cap = q->buf_cap * 2U;
                TkyVal* next = (TkyVal*)tky_xcalloc(new_cap, sizeof(TkyVal), "tky_queue_offer");
                for (size_t i = 0; i < q->len; i++) {
                    next[i] = q->items[(q->head + i) % q->buf_cap];
                }
                free(q->items);
                q->items = next;
                q->head = 0;
                q->buf_cap = new_cap;
            }
            size_t tail = (q->head + q->len) % q->buf_cap;
            q->items[tail] = tky_retain(v);
            q->len++;
            TkyFiber* taker = waitlist_pop_front(&q->take_waiters);
            if (taker) fiber_wait_clear(taker);
            pthread_mutex_unlock(&q->mu);
            if (taker) sched_enqueue(taker);
            return TKY_DONE_OK;
        }
        bool cancelled = fiber_is_cancelled_unmasked(self);
        pthread_mutex_unlock(&q->mu);
        if (cancelled) {
            return TKY_DONE_CANCELLED;
        }
        self->park_commit_fn = queue_offer_park_commit;
        self->park_commit_arg = q;
        fiber_yield_to_sched(self, PARK_WAIT);
    }
}

TkyStatus tky_queue_take(TkyFiberCtx* ctx, TkyVal qv, TkyOutcome* out) {
    TkyQueue* q = (TkyQueue*)qv.obj;
    TkyFiber* self = (TkyFiber*)ctx->fiber;
    for (;;) {
        pthread_mutex_lock(&q->mu);
        if (q->len > 0) {
            TkyVal item = q->items[q->head];
            q->items[q->head] = tky_unit();
            q->head = (q->head + 1) % q->buf_cap;
            q->len--;
            TkyFiber* offerer = waitlist_pop_front(&q->offer_waiters);
            if (offerer) fiber_wait_clear(offerer);
            pthread_mutex_unlock(&q->mu);
            if (offerer) sched_enqueue(offerer);
            out->value = item;
            return TKY_DONE_OK;
        }
        bool cancelled = fiber_is_cancelled_unmasked(self);
        pthread_mutex_unlock(&q->mu);
        if (cancelled) {
            out->value = tky_unit();
            return TKY_DONE_CANCELLED;
        }
        self->park_commit_fn = queue_take_park_commit;
        self->park_commit_arg = q;
        fiber_yield_to_sched(self, PARK_WAIT);
    }
}

int64_t tky_queue_size(TkyVal qv) {
    TkyQueue* q = (TkyQueue*)qv.obj;
    pthread_mutex_lock(&q->mu);
    int64_t n = (int64_t)q->len;
    pthread_mutex_unlock(&q->mu);
    return n;
}

/* ---- Semaphore ---- */

typedef struct {
    TkyObjHeader hdr;
    pthread_mutex_t mu;
    int64_t available;
    TkyWaitList waiters;
} TkySemaphore;

typedef struct {
    TkySemaphore* sem;
    int64_t need;
} TkySemWaitReq;

static void tky_semaphore_drop(TkyObjHeader* obj) {
    TkySemaphore* s = (TkySemaphore*)obj;
    free(s->waiters.data);
    pthread_mutex_destroy(&s->mu);
}

TkyVal tky_semaphore_make(int64_t permits) {
    TkySemaphore* s = (TkySemaphore*)tky_alloc_obj(
        sizeof(TkySemaphore),
        TKY_OBJ_SEMAPHORE,
        0,
        tky_semaphore_drop
    );
    pthread_mutex_init(&s->mu, NULL);
    s->available = permits < 0 ? 0 : permits;
    s->waiters.data = NULL;
    s->waiters.len = 0;
    s->waiters.cap = 0;
    return tky_obj(&s->hdr);
}

static void sem_cancel_wake(TkyFiber* f, void* arg) {
    TkySemaphore* s = (TkySemaphore*)arg;
    pthread_mutex_lock(&s->mu);
    bool removed = waitlist_remove(&s->waiters, f);
    pthread_mutex_unlock(&s->mu);
    if (removed) sched_enqueue(f);
}

static void sem_park_commit(TkyFiber* f, void* arg) {
    TkySemWaitReq* req = (TkySemWaitReq*)arg;
    TkySemaphore* s = req->sem;
    pthread_mutex_lock(&s->mu);
    if (s->available >= req->need || fiber_is_cancelled_unmasked(f)) {
        pthread_mutex_unlock(&s->mu);
        sched_enqueue(f);
        return;
    }
    fiber_wait_set(f, sem_cancel_wake, &s->hdr);
    waitlist_push(&s->waiters, f);
    pthread_mutex_unlock(&s->mu);
}

TkyStatus tky_semaphore_with_permits(
    TkyFiberCtx* ctx,
    const TkyEnv* env,
    TkyVal sem_val,
    int64_t permits,
    TkyVal thunk,
    TkyOutcome* out
) {
    TkyVal unit_arg = tky_unit();
    if (permits <= 0) {
        return tky_closure_call(ctx, env, thunk, 1, &unit_arg, out);
    }
    TkySemaphore* s = (TkySemaphore*)sem_val.obj;
    TkyFiber* self = (TkyFiber*)ctx->fiber;

    for (;;) {
        pthread_mutex_lock(&s->mu);
        if (s->available >= permits) {
            s->available -= permits;
            pthread_mutex_unlock(&s->mu);
            break;
        }
        bool cancelled = fiber_is_cancelled_unmasked(self);
        pthread_mutex_unlock(&s->mu);
        if (cancelled) {
            out->value = tky_unit();
            return TKY_DONE_CANCELLED;
        }
        TkySemWaitReq req = { s, permits };
        self->park_commit_fn = sem_park_commit;
        self->park_commit_arg = &req;
        fiber_yield_to_sched(self, PARK_WAIT);
    }

    TkyOutcome body_out = { tky_unit() };
    TkyStatus body_st = tky_closure_call(ctx, env, thunk, 1, &unit_arg, &body_out);

    atomic_fetch_add_explicit(&ctx->cancel_mask_depth, 1, memory_order_acq_rel);
    pthread_mutex_lock(&s->mu);
    s->available += permits;
    TkyFiber** to_wake = s->waiters.data;
    size_t n = s->waiters.len;
    s->waiters.data = NULL;
    s->waiters.len = 0;
    s->waiters.cap = 0;
    for (size_t i = 0; i < n; i++) {
        fiber_wait_clear(to_wake[i]);
    }
    pthread_mutex_unlock(&s->mu);
    for (size_t i = 0; i < n; i++) {
        sched_enqueue(to_wake[i]);
    }
    free(to_wake);
    atomic_fetch_sub_explicit(&ctx->cancel_mask_depth, 1, memory_order_acq_rel);

    *out = body_out;
    return body_st;
}

/* IO & Test Assertions */
void tky_io_println(TkyVal s) {
    printf("%s\n", tky_str_cstr(s));
    fflush(stdout);
}

void tky_io_print(TkyVal s) {
    size_t len = tky_str_len(s);
    if (len > 0) {
        (void)fwrite(tky_str_cstr(s), 1, len, stdout);
    }
    fflush(stdout);
}

void tky_io_eprintln(TkyVal s) {
    size_t len = tky_str_len(s);
    if (len > 0) {
        (void)fwrite(tky_str_cstr(s), 1, len, stderr);
    }
    fputc('\n', stderr);
    fflush(stderr);
}

void tky_todo_panic(TkyVal msg) {
    size_t len = tky_str_len(msg);
    const char* s = len > 0 ? tky_str_cstr(msg) : "";
    if (len > 0) {
        (void)fwrite(s, 1, len, stderr);
    }
    if (len == 0 || s[len - 1] != '\n') {
        fputc('\n', stderr);
    }
    fflush(stderr);
    exit(1);
}

void tky_contract_panic(TkyVal msg) {
    tky_todo_panic(msg);
}

typedef _Atomic uint64_t TkyCovCounter;
static _Atomic(TkyCovCounter*) g_tky_cov_counts = NULL;
static _Atomic int64_t g_tky_cov_len = 0;

static void tky_cov_mkdirs(const char* path) {
    if (!path || path[0] == '\0') return;
    size_t len = strlen(path);
    char* tmp = (char*)malloc(len + 1U);
    if (!tmp) return;
    memcpy(tmp, path, len + 1U);
    char* slash = strrchr(tmp, '/');
    if (!slash || slash == tmp) {
        free(tmp);
        return;
    }
    *slash = '\0';
    for (char* p = tmp + 1; *p != '\0'; p++) {
        if (*p == '/') {
            *p = '\0';
            (void)mkdir(tmp, 0755);
            *p = '/';
        }
    }
    (void)mkdir(tmp, 0755);
    free(tmp);
}

void tky_cov_init(int64_t num_probes) {
    TkyCovCounter* prev = atomic_exchange_explicit(&g_tky_cov_counts, NULL, memory_order_acq_rel);
    atomic_store_explicit(&g_tky_cov_len, 0, memory_order_release);
    free(prev);
    if (num_probes <= 0) return;
    TkyCovCounter* buf = (TkyCovCounter*)calloc((size_t)num_probes, sizeof(TkyCovCounter));
    if (!buf) return;
    atomic_store_explicit(&g_tky_cov_counts, buf, memory_order_release);
    atomic_store_explicit(&g_tky_cov_len, num_probes, memory_order_release);
}

void tky_cov_hit(int64_t probe_id) {
    int64_t len = atomic_load_explicit(&g_tky_cov_len, memory_order_acquire);
    if (probe_id < 0 || probe_id >= len) return;
    TkyCovCounter* buf = atomic_load_explicit(&g_tky_cov_counts, memory_order_acquire);
    if (!buf) return;
    atomic_fetch_add_explicit(&buf[probe_id], 1U, memory_order_relaxed);
}

void tky_cov_dump(TkyVal path) {
    int64_t len = atomic_load_explicit(&g_tky_cov_len, memory_order_acquire);
    TkyCovCounter* buf = atomic_exchange_explicit(&g_tky_cov_counts, NULL, memory_order_acq_rel);
    atomic_store_explicit(&g_tky_cov_len, 0, memory_order_release);
    const char* p = tky_str_cstr(path);
    if (p && p[0] != '\0') {
        tky_cov_mkdirs(p);
        FILE* fp = fopen(p, "w");
        if (fp) {
            fputs("{\"schema_version\":1,\"records\":[", fp);
            bool first = true;
            if (buf && len > 0) {
                for (int64_t i = 0; i < len; i++) {
                    uint64_t hits = atomic_load_explicit(&buf[i], memory_order_relaxed);
                    if (hits > 0U) {
                        if (!first) fputc(',', fp);
                        first = false;
                        fprintf(fp, "{\"probe_id\":%" PRId64 ",\"file\":\"\",\"line\":0,\"hits\":%" PRIu64 "}", i, hits);
                    }
                }
            }
            fputs("]}\n", fp);
            fclose(fp);
        }
    }
    free(buf);
}

TkyStatus tky_io_read_line(TkyOutcome* out) {
    char* line = NULL;
    size_t cap = 0;
    ssize_t n = getline(&line, &cap, stdin);
    if (n < 0) {
        free(line);
        if (ferror(stdin)) {
            clearerr(stdin);
            return tky_make_io_error("failed to read line from stdin", out);
        }
        out->value = tky_str_new("", 0);
        return TKY_DONE_OK;
    }
    out->value = tky_str_new(line, (size_t)n);
    free(line);
    return TKY_DONE_OK;
}

TkyStatus tky_io_read_bytes(int64_t n, TkyOutcome* out) {
    if (n <= 0) {
        out->value = tky_str_new("", 0);
        return TKY_DONE_OK;
    }
    size_t target = (size_t)n;
    char* buf = (char*)malloc(target + 1);
    if (!buf) {
        return tky_make_io_error("out of memory in readBytes", out);
    }
    size_t total = 0;
    while (total < target) {
        size_t got = fread(buf + total, 1, target - total, stdin);
        if (got == 0) {
            if (ferror(stdin)) {
                clearerr(stdin);
                free(buf);
                return tky_make_io_error("failed to read bytes from stdin", out);
            }
            free(buf);
            return tky_make_io_error("unexpected EOF in readBytes", out);
        }
        total += got;
    }
    buf[total] = '\0';
    out->value = tky_str_new(buf, total);
    free(buf);
    return TKY_DONE_OK;
}

TkyStatus tky_io_read_stdin_bytes(TkyOutcome* out) {
    const size_t chunk = 65536;
    TkyVal buf = tky_mut_buf_with_capacity((int64_t)chunk);
    TkyBuf* b = (TkyBuf*)buf.obj;
    for (;;) {
        tky_buf_reserve(b, chunk);
        ssize_t got = read(STDIN_FILENO, b->data + b->len, chunk);
        if (got > 0) {
            b->len += (size_t)got;
        } else if (got == 0) {
            break;
        } else if (errno == EINTR) {
            continue;
        } else {
            int err = errno;
            tky_release(buf);
            char msg[256];
            snprintf(msg, sizeof(msg), "failed to read stdin bytes: %s", strerror(err));
            return tky_make_io_error(msg, out);
        }
    }
    out->value = buf;
    return TKY_DONE_OK;
}

static _Atomic int g_tky_exit_code = 0;
static _Atomic bool g_tky_main_ok = false;

void tky_proc_set_exit_code(int64_t code) {
    atomic_store_explicit(&g_tky_exit_code, (int)(code & 0xFF), memory_order_relaxed);
}

int tky_proc_get_exit_code(void) {
    return atomic_load_explicit(&g_tky_exit_code, memory_order_relaxed);
}

bool tky_runtime_main_ok(void) {
    return atomic_load_explicit(&g_tky_main_ok, memory_order_relaxed);
}

void tky_io_write_stdout_bytes(TkyVal buf) {
    if (buf.tag == TKY_TAG_OBJ && buf.obj && buf.obj->kind == TKY_OBJ_MUT_BUF) {
        TkyBuf* b = (TkyBuf*)buf.obj;
        if (b->len > 0) {
            (void)fwrite(b->data, 1, b->len, stdout);
        }
    }
}

bool tky_io_is_tty(int64_t fd) {
    if (fd < 0 || fd > (int64_t)INT_MAX) return false;
    return isatty((int)fd) != 0;
}

void tky_test_assert_eq(TkyVal a, TkyVal b) {
    if (!tky_val_eq(a, b)) {
        if (a.tag == TKY_TAG_OBJ && b.tag == TKY_TAG_OBJ &&
            a.obj && b.obj &&
            a.obj->kind == TKY_OBJ_STRING && b.obj->kind == TKY_OBJ_STRING) {
            const TkyString* sa = (const TkyString*)a.obj;
            const TkyString* sb = (const TkyString*)b.obj;
            fprintf(stderr, "TEST ASSERTION FAILED: expected \"%.*s\" != actual \"%.*s\"\n",
                    (int)sa->len, sa->data, (int)sb->len, sb->data);
        } else if (a.tag == TKY_TAG_INT && b.tag == TKY_TAG_INT) {
            fprintf(stderr, "TEST ASSERTION FAILED: expected %" PRId64 " != actual %" PRId64 "\n",
                    a.i64, b.i64);
        } else if (a.tag == TKY_TAG_UINT && b.tag == TKY_TAG_UINT) {
            fprintf(stderr, "TEST ASSERTION FAILED: expected %" PRIu64 " != actual %" PRIu64 "\n",
                    a.u64, b.u64);
        } else if (a.tag == TKY_TAG_F64 && b.tag == TKY_TAG_F64) {
            fprintf(stderr, "TEST ASSERTION FAILED: expected %.17g != actual %.17g\n",
                    a.f64, b.f64);
        } else if (a.tag == TKY_TAG_F32 && b.tag == TKY_TAG_F32) {
            fprintf(stderr, "TEST ASSERTION FAILED: expected %.9g != actual %.9g\n",
                    (double)a.f32, (double)b.f32);
        } else if (a.tag == TKY_TAG_BOOL && b.tag == TKY_TAG_BOOL) {
            fprintf(stderr, "TEST ASSERTION FAILED: expected %s != actual %s\n",
                    a.b ? "true" : "false", b.b ? "true" : "false");
        } else {
            fprintf(stderr, "TEST ASSERTION FAILED: values are not equal (tags %u vs %u, i64 %" PRId64 " vs %" PRId64 ")\n",
                    a.tag, b.tag, a.i64, b.i64);
        }
        exit(1);
    }
}

void tky_test_assert_true(bool cond) {
    if (!cond) {
        fprintf(stderr, "TEST ASSERTION FAILED: expected true, got false\n");
        exit(1);
    }
}

/* ============================================================================
 * 4. Runtime Startup & Shutdown
 * ========================================================================== */

static int detect_worker_count(void) {
    const char* env_w = getenv("TKY_FIBER_WORKERS");
    if (!env_w || env_w[0] == '\0') env_w = getenv("TKY_WORKERS");
    if (env_w && env_w[0] != '\0') {
        int n = atoi(env_w);
        if (n >= 1 && n <= 128) return n;
    }
    long ncpu = sysconf(_SC_NPROCESSORS_ONLN);
    if (ncpu < 4) return 4;
    if (ncpu > 16) return 16;
    return (int)ncpu;
}

int64_t tky_rt_worker_count(void) {
    return g_sched.num_workers > 0 ? g_sched.num_workers : 1;
}

int64_t tky_sys_jobs(void) {
    TkyWorker* worker = tky_current_worker();
    return worker && worker->current ? worker->current->jobs : tky_rt_worker_count();
}

/* A dispatch only changes its own budget. New children inherit it, including
 * when a fiber resumes on another worker. */
void tky_proc_set_jobs(int64_t requested) {
    TkyWorker* worker = tky_current_worker();
    int64_t limit = tky_rt_worker_count();
    if (worker && worker->current) {
        /* Compiler tasks recurse through the same trees as the caller.
         * Reserve its stack size for these jobs, without changing the default
         * stack pool used by ordinary fibers. mmap commits pages on demand. */
        worker->current->child_stack_total = worker->current->stack_total_size;
        worker->current->jobs = requested > 0 && requested < limit ? (int)requested : (int)limit;
    }
}

int tky_runtime_run(TkyMainFn entry) {
#if defined(__unix__) || defined(__APPLE__)
    signal(SIGPIPE, SIG_IGN);
#endif
    atomic_store_explicit(&g_tky_exit_code, 0, memory_order_relaxed);
    atomic_store_explicit(&g_tky_main_ok, false, memory_order_relaxed);
    pthread_once(&g_worker_key_once, init_worker_key);
    memset(&g_sched, 0, sizeof(g_sched));
    atomic_init(&g_sched.shutdown, false);
    atomic_init(&g_sched.live_fibers, 0);
    pthread_mutex_init(&g_sched.run_mu, NULL);
    pthread_cond_init(&g_sched.run_cv, NULL);
    pthread_mutex_init(&g_sched.timer_mu, NULL);
    pthread_cond_init(&g_sched.timer_cv, NULL);

    g_sched.num_workers = detect_worker_count();

    TkyEnv empty_env;
    memset(&empty_env, 0, sizeof(empty_env));
    TkyFiber* main_fiber = tky_fiber_create(true, entry, tky_unit(), &empty_env);
    sched_enqueue(main_fiber);

    pthread_t timer_tid;
    pthread_create(&timer_tid, NULL, timer_thread_main, NULL);

    int nw = g_sched.num_workers;
    TkyWorker* workers = (TkyWorker*)tky_xcalloc((size_t)nw, sizeof(TkyWorker), "tky_runtime_run");
    pthread_t* tids = (pthread_t*)tky_xcalloc((size_t)nw, sizeof(pthread_t), "tky_runtime_run");

    for (int i = 0; i < nw; i++) {
        workers[i].id = i + 1;
        pthread_create(&tids[i], NULL, worker_thread_main, &workers[i]);
    }

    for (int i = 0; i < nw; i++) {
        pthread_join(tids[i], NULL);
    }
    pthread_join(timer_tid, NULL);

    bool main_ok = (main_fiber->status == TKY_DONE_OK || main_fiber->status == TKY_DONE_EXIT);
    atomic_store_explicit(&g_tky_main_ok, main_ok, memory_order_relaxed);
    int exit_code = main_ok ? tky_proc_get_exit_code() : 1;
    tky_release(main_fiber->outcome.value);
    main_fiber->outcome.value = tky_unit();
    tky_fiber_unref(main_fiber); /* drop caller's ref */
    tky_global_drain_stack_pool();

    free(workers);
    free(tids);
    free(g_sched.timers);
    pthread_mutex_destroy(&g_sched.run_mu);
    pthread_cond_destroy(&g_sched.run_cv);
    pthread_mutex_destroy(&g_sched.timer_mu);
    pthread_cond_destroy(&g_sched.timer_cv);

    return exit_code;
}

/* ============================================================================
 * 5. Pointer/Scalar ABI Wrappers for Direct Native Codegen (Cranelift)
 * ========================================================================== */

static inline void tky_cl_store(TkyVal* dst, TkyVal nv) {
    tky_release(*dst);
    *dst = nv;
}

void tky_cl_retain_into(TkyVal* dst, const TkyVal* src) {
    TkyVal nv = tky_retain(*src);
    tky_release(*dst);
    *dst = nv;
}

void tky_cl_move_into(TkyVal* dst, TkyVal* src) {
    if (dst == src) return;
    tky_release(*dst);
    *dst = *src;
    *src = tky_unit();
}

void tky_cl_release(TkyVal* v) {
    tky_release(*v);
    *v = tky_unit();
}

TkyStatus tky_cl_safepoint(TkyFiberCtx* ctx) {
    return tky_safepoint(ctx);
}

void tky_cl_str_new(TkyVal* dst, const char* data, size_t len) {
    tky_cl_store(dst, tky_str_new(data, len));
}

void tky_cl_str_from_cstr(TkyVal* dst, const char* s) {
    tky_cl_store(dst, tky_str_from_cstr(s));
}

const char* tky_cl_str_cstr(const TkyVal* v) {
    return tky_str_cstr(*v);
}

void tky_cl_str_concat(TkyVal* dst, const TkyVal* a, const TkyVal* b) {
    tky_cl_store(dst, tky_str_concat(*a, *b));
}

uint8_t tky_cl_str_eq_lit(const TkyVal* v, const char* lit) {
    return strcmp(tky_str_cstr(*v), lit) == 0 ? 1 : 0;
}

void tky_cl_int_to_string(TkyVal* dst, int64_t x) {
    tky_cl_store(dst, tky_int_to_string(x));
}

void tky_cl_int_unsafe_div(TkyVal* dst, const TkyVal* a, const TkyVal* b, int64_t mode) {
    tky_cl_store(dst, tky_int_unsafe_div(*a, *b, mode));
}

void tky_cl_int_unsafe_mod(TkyVal* dst, const TkyVal* a, const TkyVal* b, int64_t mode) {
    tky_cl_store(dst, tky_int_unsafe_mod(*a, *b, mode));
}

void tky_cl_int_wrapping_shl(TkyVal* dst, const TkyVal* a, int64_t shift, int64_t mode) {
    tky_cl_store(dst, tky_int_wrapping_shl(*a, shift, mode));
}

void tky_cl_int_wrapping_shr(TkyVal* dst, const TkyVal* a, int64_t shift, int64_t mode) {
    tky_cl_store(dst, tky_int_wrapping_shr(*a, shift, mode));
}

uint8_t tky_cl_val_eq(const TkyVal* a, const TkyVal* b) {
    return tky_val_eq(*a, *b) ? 1 : 0;
}

void tky_cl_box_new(TkyVal* dst, uint32_t kind, uint32_t tag, uint32_t nfields, const TkyVal* fields) {
    tky_cl_store(dst, tky_box_new(kind, tag, nfields, fields));
}

void tky_cl_adt_unit_obj(TkyVal* dst, uint32_t tag) {
    tky_cl_store(dst, tky_obj(tky_adt_unit_obj(tag)));
}

void tky_cl_box_get(TkyVal* dst, const TkyVal* target, uint32_t idx) {
    tky_cl_store(dst, tky_box_get(*target, idx));
}

uint32_t tky_cl_box_tag(const TkyVal* target) {
    return tky_box_tag(*target);
}

void tky_cl_list_new(TkyVal* dst, uint32_t len, const TkyVal* elems) {
    tky_cl_store(dst, tky_list_new(len, elems));
}

int64_t tky_cl_list_len(const TkyVal* list) {
    return tky_list_len(*list);
}

void tky_cl_list_get(TkyVal* dst, const TkyVal* list, int64_t idx) {
    tky_cl_store(dst, tky_list_get(*list, idx));
}

void tky_cl_list_get_opt(TkyVal* dst, const TkyVal* list, int64_t idx) {
    tky_cl_store(dst, tky_list_get_opt(*list, idx));
}

void tky_cl_list_get_or(TkyVal* dst, const TkyVal* list, int64_t idx, const TkyVal* def_val) {
    tky_cl_store(dst, tky_list_get_or(*list, idx, *def_val));
}

void tky_cl_list_unsafe_get(TkyVal* dst, const TkyVal* list, int64_t idx) {
    tky_cl_store(dst, tky_list_unsafe_get(*list, idx));
}

TkyStatus tky_cl_list_map(TkyFiberCtx* ctx, const TkyEnv* env, const TkyVal* fn_val, const TkyVal* list, TkyOutcome* out) {
    return tky_list_map(ctx, env, *fn_val, *list, out);
}

TkyStatus tky_cl_list_fold(TkyFiberCtx* ctx, const TkyEnv* env, const TkyVal* fn_val, const TkyVal* init, const TkyVal* list, TkyOutcome* out) {
    return tky_list_fold(ctx, env, *fn_val, *init, *list, out);
}

void tky_cl_closure_new(TkyVal* dst, TkyClosureFn fn, uint32_t ncaptures, const TkyVal* captures) {
    tky_cl_store(dst, tky_closure_new(fn, ncaptures, captures));
}

TkyStatus tky_cl_closure_call(TkyFiberCtx* ctx, const TkyEnv* env, const TkyVal* closure, uint32_t argc, const TkyVal* argv, TkyOutcome* out) {
    return tky_closure_call(ctx, env, *closure, argc, argv, out);
}

void tky_cl_env_get_cap_op(TkyVal* dst, const TkyEnv* env, uint32_t cap_slot, uint32_t op_idx) {
    tky_cl_store(dst, tky_env_get_cap_op(env, cap_slot, op_idx));
}

void tky_cl_layer_single(TkyVal* dst, uint32_t cap_slot, const TkyVal* vtable) {
    tky_cl_store(dst, tky_layer_single(cap_slot, *vtable));
}

void tky_cl_layer_effect(TkyVal* dst, uint32_t cap_slot, const TkyVal* build_fn) {
    tky_cl_store(dst, tky_layer_effect(cap_slot, *build_fn));
}

void tky_cl_layer_scoped(TkyVal* dst, uint32_t cap_slot, const TkyVal* acquire_fn, const TkyVal* release_fn, const TkyVal* make_fn) {
    tky_cl_store(dst, tky_layer_scoped(cap_slot, *acquire_fn, *release_fn, *make_fn));
}

void tky_cl_layer_merge(TkyVal* dst, const TkyVal* base, const TkyVal* other) {
    tky_cl_store(dst, tky_layer_merge(*base, *other));
}

void tky_cl_env_apply_layer(TkyEnv* dst, const TkyEnv* src, const TkyVal* layer) {
    tky_env_apply_layer(dst, src, *layer);
}

TkyStatus tky_cl_layer_provide(TkyFiberCtx* ctx, const TkyEnv* env, const TkyVal* layer, const TkyVal* body_thunk, TkyOutcome* out) {
    return tky_layer_provide(ctx, env, *layer, *body_thunk, out);
}

void tky_cl_slab_from_list(TkyVal* dst, const TkyVal* list) {
    tky_cl_store(dst, tky_slab_from_list(*list));
}

int64_t tky_cl_slab_len(const TkyVal* slab) {
    return tky_slab_len(*slab);
}

int64_t tky_cl_slab_get(const TkyVal* slab, int64_t idx) {
    return tky_slab_get(*slab, idx);
}

void tky_cl_slab_get_opt(TkyVal* dst, const TkyVal* slab, int64_t idx) {
    tky_cl_store(dst, tky_slab_get_opt(*slab, idx));
}

int64_t tky_cl_slab_get_or(const TkyVal* slab, int64_t idx, int64_t def_val) {
    return tky_slab_get_or_inline(*slab, idx, def_val);
}

int64_t tky_cl_slab_unsafe_get(const TkyVal* slab, int64_t idx) {
    return tky_slab_get(*slab, idx);
}

void tky_cl_ref_new(TkyVal* dst, int64_t init) {
    tky_cl_store(dst, tky_ref_new(init));
}

int64_t tky_cl_ref_get(const TkyVal* r) {
    return tky_ref_get(*r);
}

void tky_cl_ref_set(const TkyVal* r, int64_t v) {
    tky_ref_set(*r, v);
}

int64_t tky_cl_ref_inc(const TkyVal* r) {
    return tky_ref_inc(*r);
}

void tky_cl_io_println(const TkyVal* s) {
    tky_io_println(*s);
}

void tky_cl_io_print(const TkyVal* s) {
    tky_io_print(*s);
}

void tky_cl_io_eprintln(const TkyVal* s) {
    tky_io_eprintln(*s);
}

void tky_cl_todo_panic(const TkyVal* msg) {
    tky_todo_panic(*msg);
}

void tky_cl_contract_panic(const TkyVal* msg) {
    tky_contract_panic(*msg);
}

void tky_cl_cov_init(int64_t num_probes) {
    tky_cov_init(num_probes);
}

void tky_cl_cov_hit(int64_t probe_id) {
    tky_cov_hit(probe_id);
}

void tky_cl_cov_dump(const TkyVal* path) {
    tky_cov_dump(*path);
}

TkyStatus tky_cl_io_read_line(TkyOutcome* out) {
    return tky_io_read_line(out);
}

TkyStatus tky_cl_io_read_bytes(int64_t n, TkyOutcome* out) {
    return tky_io_read_bytes(n, out);
}

TkyStatus tky_cl_io_read_stdin_bytes(TkyOutcome* out) {
    return tky_io_read_stdin_bytes(out);
}

void tky_cl_io_write_stdout_bytes(const TkyVal* buf) {
    tky_io_write_stdout_bytes(*buf);
}

uint8_t tky_cl_io_is_tty(int64_t fd) {
    return tky_io_is_tty(fd) ? 1U : 0U;
}

TkyStatus tky_cl_fiber_fork(TkyFiberCtx* ctx, const TkyEnv* env, const TkyVal* thunk, TkyOutcome* out) {
    return tky_fiber_fork(ctx, env, *thunk, out);
}

TkyStatus tky_cl_fiber_join(TkyFiberCtx* ctx, const TkyVal* fiber_val, TkyOutcome* out) {
    return tky_fiber_join(ctx, *fiber_val, out);
}

TkyStatus tky_cl_fiber_zip(TkyFiberCtx* ctx, const TkyEnv* env, const TkyVal* left_thunk, const TkyVal* right_thunk, TkyOutcome* out) {
    return tky_fiber_zip(ctx, env, *left_thunk, *right_thunk, out);
}

TkyStatus tky_cl_fiber_all(TkyFiberCtx* ctx, const TkyEnv* env, const TkyVal* thunk_list, TkyOutcome* out) {
    return tky_fiber_all(ctx, env, *thunk_list, out);
}

TkyStatus tky_cl_fiber_race(TkyFiberCtx* ctx, const TkyEnv* env, const TkyVal* left_thunk, const TkyVal* right_thunk, TkyOutcome* out) {
    return tky_fiber_race(ctx, env, *left_thunk, *right_thunk, out);
}

TkyStatus tky_cl_clock_timeout(TkyFiberCtx* ctx, const TkyEnv* env, int64_t ms, const TkyVal* thunk, TkyOutcome* out) {
    return tky_clock_timeout(ctx, env, ms, *thunk, out);
}

TkyStatus tky_cl_scope_acquire_release(TkyFiberCtx* ctx, const TkyEnv* env, const TkyVal* acquire_thunk, const TkyVal* release_fn, const TkyVal* use_fn, TkyOutcome* out) {
    return tky_scope_acquire_release(ctx, env, *acquire_thunk, *release_fn, *use_fn, out);
}

TkyStatus tky_cl_scope_ensuring(TkyFiberCtx* ctx, const TkyEnv* env, const TkyVal* body_thunk, const TkyVal* finalizer_thunk, TkyOutcome* out) {
    return tky_scope_ensuring(ctx, env, *body_thunk, *finalizer_thunk, out);
}

TkyStatus tky_cl_scope_on_interrupt(TkyFiberCtx* ctx, const TkyEnv* env, const TkyVal* body_thunk, const TkyVal* interrupt_thunk, TkyOutcome* out) {
    return tky_scope_on_interrupt(ctx, env, *body_thunk, *interrupt_thunk, out);
}

void tky_cl_schedule_recurs(TkyVal* dst, int64_t n) {
    tky_cl_store(dst, tky_schedule_recurs(n));
}

void tky_cl_schedule_spaced(TkyVal* dst, int64_t ms) {
    tky_cl_store(dst, tky_schedule_spaced(ms));
}

void tky_cl_schedule_exponential(TkyVal* dst, int64_t base_ms) {
    tky_cl_store(dst, tky_schedule_exponential(base_ms));
}

void tky_cl_schedule_max_retries(TkyVal* dst, int64_t n, const TkyVal* sched) {
    tky_cl_store(dst, tky_schedule_max_retries(n, *sched));
}

TkyStatus tky_cl_schedule_retry(TkyFiberCtx* ctx, const TkyEnv* env, const TkyVal* sched, const TkyVal* thunk, TkyOutcome* out) {
    return tky_schedule_retry(ctx, env, *sched, *thunk, out);
}

void tky_cl_deferred_make(TkyVal* dst) {
    tky_cl_store(dst, tky_deferred_make());
}

uint8_t tky_cl_deferred_succeed(const TkyVal* d, const TkyVal* v) {
    return tky_deferred_succeed(*d, *v) ? 1 : 0;
}

TkyStatus tky_cl_deferred_await(TkyFiberCtx* ctx, const TkyVal* d, TkyOutcome* out) {
    return tky_deferred_await(ctx, *d, out);
}

void tky_cl_queue_bounded(TkyVal* dst, int64_t cap) {
    tky_cl_store(dst, tky_queue_bounded(cap));
}

void tky_cl_queue_unbounded(TkyVal* dst) {
    tky_cl_store(dst, tky_queue_unbounded());
}

TkyStatus tky_cl_queue_offer(TkyFiberCtx* ctx, const TkyVal* q, const TkyVal* v) {
    return tky_queue_offer(ctx, *q, *v);
}

TkyStatus tky_cl_queue_take(TkyFiberCtx* ctx, const TkyVal* q, TkyOutcome* out) {
    return tky_queue_take(ctx, *q, out);
}

int64_t tky_cl_queue_size(const TkyVal* q) {
    return tky_queue_size(*q);
}

void tky_cl_semaphore_make(TkyVal* dst, int64_t permits) {
    tky_cl_store(dst, tky_semaphore_make(permits));
}

TkyStatus tky_cl_semaphore_with_permits(TkyFiberCtx* ctx, const TkyEnv* env, const TkyVal* sem, int64_t permits, const TkyVal* thunk, TkyOutcome* out) {
    return tky_semaphore_with_permits(ctx, env, *sem, permits, *thunk, out);
}

void tky_cl_test_assert_eq(const TkyVal* a, const TkyVal* b) {
    tky_test_assert_eq(*a, *b);
}

void tky_cl_test_assert_true(uint8_t cond) {
    tky_test_assert_true(cond != 0);
}

int64_t tky_cl_str_len_i64(const TkyVal* s) {
    return tky_str_len_i64(*s);
}

int64_t tky_cl_str_byte_at(const TkyVal* s, int64_t idx) {
    return tky_str_byte_at(*s, idx);
}

void tky_cl_str_byte_at_opt(TkyVal* dst, const TkyVal* s, int64_t idx) {
    tky_cl_store(dst, tky_str_byte_at_opt(*s, idx));
}

int64_t tky_cl_str_byte_at_or(const TkyVal* s, int64_t idx, int64_t def_val) {
    return tky_str_byte_at_or_inline(*s, idx, def_val);
}

int64_t tky_cl_str_unsafe_byte_at(const TkyVal* s, int64_t idx) {
    return tky_str_unsafe_byte_at_inline(*s, idx);
}

void tky_cl_str_slice(TkyVal* dst, const TkyVal* s, int64_t start, int64_t end) {
    tky_cl_store(dst, tky_str_slice(*s, start, end));
}

void tky_cl_str_slice_opt(TkyVal* dst, const TkyVal* s, int64_t start, int64_t end) {
    tky_cl_store(dst, tky_str_slice_opt(*s, start, end));
}

void tky_cl_str_slice_clamped(TkyVal* dst, const TkyVal* s, int64_t start, int64_t end) {
    tky_cl_store(dst, tky_str_slice_clamped(*s, start, end));
}

void tky_cl_str_unsafe_slice(TkyVal* dst, const TkyVal* s, int64_t start, int64_t end) {
    tky_cl_store(dst, tky_str_unsafe_slice(*s, start, end));
}

void tky_cl_str_from_byte(TkyVal* dst, int64_t b) {
    tky_cl_store(dst, tky_str_from_byte(b));
}

int64_t tky_cl_str_parse_int(const TkyVal* s) {
    return tky_str_parse_int(*s);
}

void tky_cl_str_parse_int_opt(TkyVal* dst, const TkyVal* s) {
    tky_cl_store(dst, tky_str_parse_int_opt(*s));
}

int64_t tky_cl_str_parse_int_or(const TkyVal* s, int64_t def_val) {
    return tky_str_parse_int_or(*s, def_val);
}

int64_t tky_cl_str_unsafe_parse_int(const TkyVal* s) {
    return tky_str_unsafe_parse_int(*s);
}

uint8_t tky_cl_str_contains(const TkyVal* hay, const TkyVal* needle) {
    return tky_str_contains(*hay, *needle) ? 1U : 0U;
}

uint8_t tky_cl_str_starts_with(const TkyVal* s, const TkyVal* prefix) {
    return tky_str_starts_with(*s, *prefix) ? 1U : 0U;
}

uint8_t tky_cl_str_ends_with(const TkyVal* s, const TkyVal* suffix) {
    return tky_str_ends_with(*s, *suffix) ? 1U : 0U;
}

void tky_cl_str_trim(TkyVal* dst, const TkyVal* s) {
    tky_cl_store(dst, tky_str_trim(*s));
}

void tky_cl_str_split(TkyVal* dst, const TkyVal* s, const TkyVal* sep) {
    tky_cl_store(dst, tky_str_split(*s, *sep));
}

TkyStatus tky_cl_fs_read_file(const TkyVal* path, TkyOutcome* out) {
    return tky_fs_read_file(*path, out);
}

TkyStatus tky_cl_fs_write_file(const TkyVal* path, const TkyVal* content, TkyOutcome* out) {
    return tky_fs_write_file(*path, *content, out);
}

TkyStatus tky_cl_fs_list_dir(const TkyVal* path, TkyOutcome* out) {
    return tky_fs_list_dir(*path, out);
}

uint8_t tky_cl_fs_is_dir(const TkyVal* path) {
    return tky_fs_is_dir(*path) ? 1U : 0U;
}

uint8_t tky_cl_fs_exists(const TkyVal* path) {
    return tky_fs_exists(*path) ? 1U : 0U;
}

TkyStatus tky_cl_fs_mkdir_all(const TkyVal* path, TkyOutcome* out) {
    return tky_fs_mkdir_all(*path, out);
}

void tky_cl_env_args(TkyVal* dst) {
    tky_cl_store(dst, tky_env_args());
}

void tky_cl_env_get_or(TkyVal* dst, const TkyVal* key, const TkyVal* def_val) {
    tky_cl_store(dst, tky_env_get_or(*key, *def_val));
}

TkyStatus tky_cl_proc_run(const TkyVal* prog, const TkyVal* args_list, TkyOutcome* out) {
    return tky_proc_run(*prog, *args_list, out);
}

TkyStatus tky_cl_proc_capture(const TkyVal* prog, const TkyVal* args_list, TkyOutcome* out) {
    return tky_proc_capture(*prog, *args_list, out);
}

void tky_cl_proc_set_exit_code(int64_t code) {
    tky_proc_set_exit_code(code);
}

/* ============================================================================
 * Immutable Collections (Array, Map, Set with Perceus rc == 1 COW) &
 * Mutable Collections (MutableArray, MutableMap, MutableSet, MutableBuffer)
 * ========================================================================== */

TkyVal tky_option_none(void) {
    return tky_obj(tky_adt_unit_obj(0U));
}

TkyVal tky_option_some(TkyVal val) {
    return tky_box_new(TKY_OBJ_ADT, 1, 1, &val);
}

static uint32_t tky_val_hash(TkyVal v) {
    switch (v.tag) {
        case TKY_TAG_UNIT:
            return 0x9e3779b9U;
        case TKY_TAG_INT:
        case TKY_TAG_UINT: {
            uint64_t x = v.u64;
            x = (x ^ (x >> 30)) * 0xbf58476d1ce4e5b9ULL;
            x = (x ^ (x >> 27)) * 0x94d049bb133111ebULL;
            x = x ^ (x >> 31);
            return (uint32_t)(x ^ (x >> 32));
        }
        case TKY_TAG_F64: {
            double d = (v.f64 == 0.0) ? 0.0 : v.f64;
            uint64_t x = tky_f64_to_bits(d);
            x = (x ^ (x >> 30)) * 0xbf58476d1ce4e5b9ULL;
            x = (x ^ (x >> 27)) * 0x94d049bb133111ebULL;
            x = x ^ (x >> 31);
            return (uint32_t)(x ^ (x >> 32));
        }
        case TKY_TAG_F32: {
            float f = (v.f32 == 0.0f) ? 0.0f : v.f32;
            uint64_t x = (uint64_t)tky_f32_to_bits(f);
            x = (x ^ (x >> 30)) * 0xbf58476d1ce4e5b9ULL;
            x = (x ^ (x >> 27)) * 0x94d049bb133111ebULL;
            x = x ^ (x >> 31);
            return (uint32_t)(x ^ (x >> 32));
        }
        case TKY_TAG_BOOL:
            return v.b ? 0x12345679U : 0x12345678U;
        case TKY_TAG_OBJ: {
            if (!v.obj) return 0U;
            if (v.obj->kind == TKY_OBJ_STRING) {
                TkyString* s = (TkyString*)v.obj;
                return tky_fnv1a(s->data, s->len);
            }
            if (v.obj->kind == TKY_OBJ_RECORD || v.obj->kind == TKY_OBJ_ADT ||
                v.obj->kind == TKY_OBJ_TUPLE || v.obj->kind == TKY_OBJ_LIST ||
                v.obj->kind == TKY_OBJ_ERROR) {
                TkyBox* b = (TkyBox*)v.obj;
                uint32_t h = 2166136261U ^ v.obj->kind;
                h = (h * 16777619U) ^ v.obj->tag;
                h = (h * 16777619U) ^ b->len;
                for (uint32_t i = 0; i < b->len; i++) {
                    h = (h * 16777619U) ^ tky_val_hash(b->fields[i]);
                }
                return h;
            }
            if (v.obj->kind == TKY_OBJ_ARRAY) {
                TkyVec* a = (TkyVec*)v.obj;
                uint32_t h = 2166136261U ^ TKY_OBJ_ARRAY;
                h = (h * 16777619U) ^ (uint32_t)a->len;
                for (size_t i = 0; i < a->len; i++) {
                    h = (h * 16777619U) ^ tky_val_hash(a->data[i]);
                }
                return h;
            }
            if (v.obj->kind == TKY_OBJ_SIMD) {
                const uint8_t* p = (const uint8_t*)v.obj + 24;
                uint8_t elem = p[0];
                uint16_t lanes = 0, byte_len = 0;
                memcpy(&lanes, p + 2, 2);
                memcpy(&byte_len, p + 4, 2);
                const uint8_t* data = (const uint8_t*)v.obj + 32;
                uint32_t h = 2166136261U ^ TKY_OBJ_SIMD;
                h = (h * 16777619U) ^ elem;
                h = (h * 16777619U) ^ lanes;
                if (elem == TKY_SIMD_F32) {
                    for (uint16_t i = 0; i < lanes; i++) {
                        float f = 0.0f;
                        memcpy(&f, data + (size_t)i * 4U, 4);
                        if (f == 0.0f) f = 0.0f;
                        uint32_t bits = tky_f32_to_bits(f);
                        h = (h * 16777619U) ^ bits;
                    }
                    return h;
                }
                if (elem == TKY_SIMD_F64) {
                    for (uint16_t i = 0; i < lanes; i++) {
                        double d = 0.0;
                        memcpy(&d, data + (size_t)i * 8U, 8);
                        if (d == 0.0) d = 0.0;
                        uint64_t bits = tky_f64_to_bits(d);
                        h = (h * 16777619U) ^ (uint32_t)(bits ^ (bits >> 32));
                    }
                    return h;
                }
                for (uint16_t i = 0; i < byte_len; i++) {
                    h = (h * 16777619U) ^ data[i];
                }
                return h;
            }
            uintptr_t p = (uintptr_t)v.obj;
            return (uint32_t)(p ^ (p >> 16));
        }
        default:
            return 0U;
    }
}

static int tky_val_cmp_impl(TkyVal a, TkyVal b) {
    if (a.tag != b.tag) return a.tag < b.tag ? -1 : 1;
    switch (a.tag) {
        case TKY_TAG_UNIT:
            return 0;
        case TKY_TAG_INT:
            return a.i64 < b.i64 ? -1 : (a.i64 > b.i64 ? 1 : 0);
        case TKY_TAG_UINT:
            return a.u64 < b.u64 ? -1 : (a.u64 > b.u64 ? 1 : 0);
        case TKY_TAG_F64:
            return a.f64 < b.f64 ? -1 : (a.f64 > b.f64 ? 1 : 0);
        case TKY_TAG_F32:
            return a.f32 < b.f32 ? -1 : (a.f32 > b.f32 ? 1 : 0);
        case TKY_TAG_BOOL:
            return (int)a.b - (int)b.b;
        case TKY_TAG_OBJ: {
            if (a.obj == b.obj) return 0;
            if (!a.obj) return -1;
            if (!b.obj) return 1;
            if (a.obj->kind != b.obj->kind) return a.obj->kind < b.obj->kind ? -1 : 1;
            if (a.obj->tag != b.obj->tag) return a.obj->tag < b.obj->tag ? -1 : 1;
            if (a.obj->kind == TKY_OBJ_STRING) {
                TkyString* sa = (TkyString*)a.obj;
                TkyString* sb = (TkyString*)b.obj;
                size_t mlen = sa->len < sb->len ? sa->len : sb->len;
                int c = mlen > 0 ? memcmp(sa->data, sb->data, mlen) : 0;
                if (c != 0) return c;
                return sa->len < sb->len ? -1 : (sa->len > sb->len ? 1 : 0);
            }
            if (a.obj->kind == TKY_OBJ_RECORD || a.obj->kind == TKY_OBJ_ADT ||
                a.obj->kind == TKY_OBJ_TUPLE || a.obj->kind == TKY_OBJ_LIST ||
                a.obj->kind == TKY_OBJ_ERROR) {
                TkyBox* ba = (TkyBox*)a.obj;
                TkyBox* bb = (TkyBox*)b.obj;
                uint32_t mlen = ba->len < bb->len ? ba->len : bb->len;
                for (uint32_t i = 0; i < mlen; i++) {
                    int c = tky_val_cmp_impl(ba->fields[i], bb->fields[i]);
                    if (c != 0) return c;
                }
                return ba->len < bb->len ? -1 : (ba->len > bb->len ? 1 : 0);
            }
            return (uintptr_t)a.obj < (uintptr_t)b.obj ? -1 : 1;
        }
        default:
            return 0;
    }
}

static int tky_val_cmp_qsort(const void* a, const void* b) {
    return tky_val_cmp_impl(*(const TkyVal*)a, *(const TkyVal*)b);
}

typedef struct {
    TkyVal key;
    TkyVal val;
} TkyKvPair;

static int tky_kv_cmp_qsort(const void* a, const void* b) {
    return tky_val_cmp_impl(((const TkyKvPair*)a)->key, ((const TkyKvPair*)b)->key);
}

/* ---- Array a (immutable, Perceus rc == 1 COW) ---- */

static TkyVec* tky_arr_alloc(uint32_t kind, size_t cap) {
    if (cap > SIZE_MAX / sizeof(TkyVal)) {
        fprintf(stderr, "tky_rt: array capacity overflow\n");
        abort();
    }
    TkyVec* v = (TkyVec*)tky_alloc_obj(sizeof(TkyVec), kind, 0, tky_vec_drop);
    v->len = 0;
    v->cap = cap;
    if (cap > 0) {
        v->data = (TkyVal*)calloc(cap, sizeof(TkyVal));
        if (!v->data) {
            fprintf(stderr, "tky_rt: out of memory allocating array (%zu elements)\n", cap);
            abort();
        }
    } else {
        v->data = NULL;
    }
    return v;
}

static TkyVec* tky_arr_clone(const TkyVec* src, uint32_t kind, size_t min_cap) {
    size_t ncap = src->cap >= min_cap ? src->cap : min_cap;
    if (ncap == 0 && min_cap > 0) ncap = min_cap;
    TkyVec* dst = tky_arr_alloc(kind, ncap);
    dst->len = src->len;
    for (size_t i = 0; i < src->len; i++) {
        dst->data[i] = tky_retain(src->data[i]);
    }
    return dst;
}

TkyVal tky_array_empty(void) {
    return tky_obj(&tky_arr_alloc(TKY_OBJ_ARRAY, 0)->hdr);
}

TkyVal tky_array_from_list(TkyVal list) {
    uint32_t n = tky_box_len(list);
    TkyVec* v = tky_arr_alloc(TKY_OBJ_ARRAY, n);
    v->len = n;
    for (uint32_t i = 0; i < n; i++) {
        v->data[i] = tky_box_get(list, i);
    }
    return tky_obj(&v->hdr);
}

TkyVal tky_array_to_list(TkyVal arr) {
    if (arr.tag != TKY_TAG_OBJ || !arr.obj || arr.obj->kind != TKY_OBJ_ARRAY) return tky_list_new(0, NULL);
    TkyVec* v = (TkyVec*)arr.obj;
    return tky_list_new((uint32_t)v->len, v->data);
}

int64_t tky_array_len(TkyVal arr) {
    if (arr.tag != TKY_TAG_OBJ || !arr.obj || arr.obj->kind != TKY_OBJ_ARRAY) return 0;
    return (int64_t)((TkyVec*)arr.obj)->len;
}

TkyVal tky_array_get(TkyVal arr, int64_t idx) {
    if (arr.tag != TKY_TAG_OBJ || !arr.obj || arr.obj->kind != TKY_OBJ_ARRAY) return tky_unit();
    TkyVec* v = (TkyVec*)arr.obj;
    if (idx < 0 || (size_t)idx >= v->len) return tky_unit();
    return tky_retain(v->data[(size_t)idx]);
}

TkyVal tky_array_get_opt(TkyVal arr, int64_t idx) {
    if (arr.tag != TKY_TAG_OBJ || !arr.obj || arr.obj->kind != TKY_OBJ_ARRAY) return tky_option_none();
    TkyVec* v = (TkyVec*)arr.obj;
    if (idx < 0 || (uint64_t)idx >= (uint64_t)v->len) return tky_option_none();
    return tky_option_some(v->data[(size_t)idx]);
}

TkyVal tky_array_get_or(TkyVal arr, int64_t idx, TkyVal def_val) {
    if (arr.tag != TKY_TAG_OBJ || !arr.obj || arr.obj->kind != TKY_OBJ_ARRAY) return tky_retain(def_val);
    TkyVec* v = (TkyVec*)arr.obj;
    if (idx < 0 || (uint64_t)idx >= (uint64_t)v->len) return tky_retain(def_val);
    return tky_retain(v->data[(size_t)idx]);
}

TkyVal tky_array_unsafe_get(TkyVal arr, int64_t idx) {
    if (arr.tag != TKY_TAG_OBJ || !arr.obj || arr.obj->kind != TKY_OBJ_ARRAY) {
        tky_bounds_trap("Array", idx, 0);
    }
    TkyVec* v = (TkyVec*)arr.obj;
    if (idx < 0 || (uint64_t)idx >= (uint64_t)v->len) {
        tky_bounds_trap("Array", idx, (int64_t)v->len);
    }
    return tky_retain(v->data[(size_t)idx]);
}

TkyVal tky_array_push(TkyVal arr, TkyVal val) {
    if (arr.tag != TKY_TAG_OBJ || !arr.obj || arr.obj->kind != TKY_OBJ_ARRAY) {
        TkyVec* nv = tky_arr_alloc(TKY_OBJ_ARRAY, 8);
        nv->data[0] = tky_retain(val);
        nv->len = 1;
        return tky_obj(&nv->hdr);
    }
    TkyVec* v = (TkyVec*)arr.obj;
    if (tky_is_unique(arr)) {
        if (__builtin_expect(tky_obj_meta(&v->hdr)->shared != 0U, 0)) {
            tky_promote_shared_val(val);
        }
        TKY_RT_INC_COW_REUSE();
        if (v->len == v->cap) {
            if (v->cap > (SIZE_MAX / sizeof(TkyVal)) / 2) {
                fprintf(stderr, "tky_rt: array capacity overflow\n");
                abort();
            }
            size_t ncap = v->cap == 0 ? 8 : v->cap * 2;
            TkyVal* ndata = (TkyVal*)realloc(v->data, ncap * sizeof(TkyVal));
            if (!ndata) {
                fprintf(stderr, "tky_rt: out of memory growing array\n");
                abort();
            }
            v->data = ndata;
            v->cap = ncap;
        }
        v->data[v->len++] = tky_retain(val);
        return tky_retain(arr);
    }
    size_t ncap = v->len + 1;
    if (ncap < 8) ncap = 8;
    TkyVec* nv = tky_arr_clone(v, TKY_OBJ_ARRAY, ncap);
    nv->data[nv->len++] = tky_retain(val);
    return tky_obj(&nv->hdr);
}

TkyVal tky_array_set(TkyVal arr, int64_t idx, TkyVal val) {
    if (arr.tag != TKY_TAG_OBJ || !arr.obj || arr.obj->kind != TKY_OBJ_ARRAY) return tky_array_empty();
    TkyVec* v = (TkyVec*)arr.obj;
    if (idx < 0 || (size_t)idx >= v->len) return tky_retain(arr);
    if (tky_is_unique(arr)) {
        if (__builtin_expect(tky_obj_meta(&v->hdr)->shared != 0U, 0)) {
            tky_promote_shared_val(val);
        }
        TKY_RT_INC_COW_REUSE();
        TkyVal nv = tky_retain(val);
        tky_release(v->data[(size_t)idx]);
        v->data[(size_t)idx] = nv;
        return tky_retain(arr);
    }
    TkyVec* copy = tky_arr_clone(v, TKY_OBJ_ARRAY, v->len);
    TkyVal nv = tky_retain(val);
    tky_release(copy->data[(size_t)idx]);
    copy->data[(size_t)idx] = nv;
    return tky_obj(&copy->hdr);
}

TkyVal tky_array_set_opt(TkyVal arr, int64_t idx, TkyVal val) {
    if (arr.tag != TKY_TAG_OBJ || !arr.obj || arr.obj->kind != TKY_OBJ_ARRAY) return tky_option_none();
    TkyVec* v = (TkyVec*)arr.obj;
    if (idx < 0 || (uint64_t)idx >= (uint64_t)v->len) return tky_option_none();
    TkyVal updated;
    if (tky_is_unique(arr)) {
        if (__builtin_expect(tky_obj_meta(&v->hdr)->shared != 0U, 0)) {
            tky_promote_shared_val(val);
        }
        TKY_RT_INC_COW_REUSE();
        TkyVal nv = tky_retain(val);
        tky_release(v->data[(size_t)idx]);
        v->data[(size_t)idx] = nv;
        updated = tky_retain(arr);
    } else {
        TkyVec* copy = tky_arr_clone(v, TKY_OBJ_ARRAY, v->len);
        TkyVal nv = tky_retain(val);
        tky_release(copy->data[(size_t)idx]);
        copy->data[(size_t)idx] = nv;
        updated = tky_obj(&copy->hdr);
    }
    TkyVal opt = tky_option_some(updated);
    tky_release(updated);
    return opt;
}

TkyVal tky_array_unsafe_set(TkyVal arr, int64_t idx, TkyVal val) {
    if (arr.tag != TKY_TAG_OBJ || !arr.obj || arr.obj->kind != TKY_OBJ_ARRAY) {
        tky_bounds_trap("Array", idx, 0);
    }
    TkyVec* v = (TkyVec*)arr.obj;
    if (idx < 0 || (uint64_t)idx >= (uint64_t)v->len) {
        tky_bounds_trap("Array", idx, (int64_t)v->len);
    }
    return tky_array_set(arr, idx, val);
}

TkyVal tky_array_slice(TkyVal arr, int64_t start, int64_t end) {
    if (arr.tag != TKY_TAG_OBJ || !arr.obj || arr.obj->kind != TKY_OBJ_ARRAY) return tky_array_empty();
    TkyVec* v = (TkyVec*)arr.obj;
    int64_t n = (int64_t)v->len;
    if (start < 0) start = 0;
    if (end > n) end = n;
    if (start >= end) return tky_array_empty();
    size_t slen = (size_t)(end - start);
    TkyVec* out = tky_arr_alloc(TKY_OBJ_ARRAY, slen);
    out->len = slen;
    for (size_t i = 0; i < slen; i++) {
        out->data[i] = tky_retain(v->data[(size_t)start + i]);
    }
    return tky_obj(&out->hdr);
}

TkyVal tky_array_slice_opt(TkyVal arr, int64_t start, int64_t end) {
    if (arr.tag != TKY_TAG_OBJ || !arr.obj || arr.obj->kind != TKY_OBJ_ARRAY) return tky_option_none();
    TkyVec* v = (TkyVec*)arr.obj;
    if (start < 0 || end < start || (uint64_t)end > (uint64_t)v->len) return tky_option_none();
    size_t slen = (size_t)((uint64_t)end - (uint64_t)start);
    TkyVec* out = tky_arr_alloc(TKY_OBJ_ARRAY, slen);
    out->len = slen;
    for (size_t i = 0; i < slen; i++) {
        out->data[i] = tky_retain(v->data[(size_t)start + i]);
    }
    TkyVal out_val = tky_obj(&out->hdr);
    TkyVal opt = tky_option_some(out_val);
    tky_release(out_val);
    return opt;
}

TkyVal tky_array_slice_clamped(TkyVal arr, int64_t start, int64_t end) {
    return tky_array_slice(arr, start, end);
}

TkyVal tky_array_unsafe_slice(TkyVal arr, int64_t start, int64_t end) {
    if (arr.tag != TKY_TAG_OBJ || !arr.obj || arr.obj->kind != TKY_OBJ_ARRAY) {
        tky_bounds_trap("Array.slice", start, 0);
    }
    TkyVec* v = (TkyVec*)arr.obj;
    if (start < 0 || end < start || (uint64_t)end > (uint64_t)v->len) {
        tky_bounds_trap("Array.slice", start, (int64_t)v->len);
    }
    size_t slen = (size_t)((uint64_t)end - (uint64_t)start);
    TkyVec* out = tky_arr_alloc(TKY_OBJ_ARRAY, slen);
    out->len = slen;
    for (size_t i = 0; i < slen; i++) {
        out->data[i] = tky_retain(v->data[(size_t)start + i]);
    }
    return tky_obj(&out->hdr);
}

TkyVal tky_array_concat(TkyVal a, TkyVal b) {
    TkyVec* va = (a.tag == TKY_TAG_OBJ && a.obj && a.obj->kind == TKY_OBJ_ARRAY) ? (TkyVec*)a.obj : NULL;
    TkyVec* vb = (b.tag == TKY_TAG_OBJ && b.obj && b.obj->kind == TKY_OBJ_ARRAY) ? (TkyVec*)b.obj : NULL;
    size_t la = va ? va->len : 0;
    size_t lb = vb ? vb->len : 0;
    if (la == 0 && vb) return tky_retain(b);
    if (lb == 0 && va) return tky_retain(a);
    if (va && tky_is_unique(a) && a.obj != b.obj) {
        if (__builtin_expect(tky_obj_meta(&va->hdr)->shared != 0U, 0) && vb) {
            for (size_t i = 0; i < lb; i++) tky_promote_shared_val(vb->data[i]);
        }
        TKY_RT_INC_COW_REUSE();
        if (lb > SIZE_MAX - la || (la + lb) > SIZE_MAX / sizeof(TkyVal)) {
            fprintf(stderr, "tky_rt: array concat capacity overflow\n");
            abort();
        }
        if (la + lb > va->cap) {
            size_t needed = la + lb;
            size_t ncap = va->cap == 0 ? 8 : va->cap;
            while (ncap < needed) {
                if (ncap > (SIZE_MAX / sizeof(TkyVal)) / 2) {
                    ncap = needed;
                    break;
                }
                ncap *= 2;
            }
            TkyVal* ndata = (TkyVal*)realloc(va->data, ncap * sizeof(TkyVal));
            if (!ndata) {
                fprintf(stderr, "tky_rt: out of memory concatenating array\n");
                abort();
            }
            va->data = ndata;
            va->cap = ncap;
        }
        for (size_t i = 0; i < lb; i++) {
            va->data[la + i] = tky_retain(vb->data[i]);
        }
        va->len = la + lb;
        return tky_retain(a);
    }
    TkyVec* out = tky_arr_alloc(TKY_OBJ_ARRAY, la + lb);
    out->len = la + lb;
    for (size_t i = 0; i < la; i++) out->data[i] = tky_retain(va->data[i]);
    for (size_t i = 0; i < lb; i++) out->data[la + i] = tky_retain(vb->data[i]);
    return tky_obj(&out->hdr);
}

TkyStatus tky_array_map(TkyFiberCtx* ctx, const TkyEnv* env, TkyVal fn_val, TkyVal arr, TkyOutcome* out) {
    if (arr.tag != TKY_TAG_OBJ || !arr.obj || arr.obj->kind != TKY_OBJ_ARRAY) {
        out->value = tky_array_empty();
        return TKY_DONE_OK;
    }
    TkyVec* v = (TkyVec*)arr.obj;
    TkyVec* res = tky_arr_alloc(TKY_OBJ_ARRAY, v->len);
    for (size_t i = 0; i < v->len; i++) {
        TkyStatus st = tky_safepoint(ctx);
        if (st != TKY_DONE_OK) {
            tky_release(tky_obj(&res->hdr));
            return st;
        }
        TkyVal elem = tky_retain(v->data[i]);
        TkyOutcome item_out = { tky_unit() };
        st = tky_closure_call(ctx, env, fn_val, 1, &elem, &item_out);
        tky_release(elem);
        if (st != TKY_DONE_OK) {
            tky_release(tky_obj(&res->hdr));
            *out = item_out;
            return st;
        }
        res->data[res->len++] = item_out.value;
    }
    out->value = tky_obj(&res->hdr);
    return TKY_DONE_OK;
}

TkyStatus tky_array_fold(TkyFiberCtx* ctx, const TkyEnv* env, TkyVal fn_val, TkyVal init, TkyVal arr, TkyOutcome* out) {
    if (arr.tag != TKY_TAG_OBJ || !arr.obj || arr.obj->kind != TKY_OBJ_ARRAY) {
        out->value = tky_retain(init);
        return TKY_DONE_OK;
    }
    TkyVec* v = (TkyVec*)arr.obj;
    TkyVal acc = tky_retain(init);
    for (size_t i = 0; i < v->len; i++) {
        TkyStatus st = tky_safepoint(ctx);
        if (st != TKY_DONE_OK) {
            tky_release(acc);
            return st;
        }
        TkyVal elem = tky_retain(v->data[i]);
        TkyVal args[2] = { acc, elem };
        TkyOutcome next_out = { tky_unit() };
        st = tky_closure_call(ctx, env, fn_val, 2, args, &next_out);
        tky_release(acc);
        tky_release(elem);
        if (st != TKY_DONE_OK) {
            *out = next_out;
            return st;
        }
        acc = next_out.value;
    }
    out->value = acc;
    return TKY_DONE_OK;
}

TkyStatus tky_array_filter(TkyFiberCtx* ctx, const TkyEnv* env, TkyVal fn_val, TkyVal arr, TkyOutcome* out) {
    if (arr.tag != TKY_TAG_OBJ || !arr.obj || arr.obj->kind != TKY_OBJ_ARRAY) {
        out->value = tky_array_empty();
        return TKY_DONE_OK;
    }
    TkyVec* v = (TkyVec*)arr.obj;
    TkyVec* res = tky_arr_alloc(TKY_OBJ_ARRAY, v->len);
    for (size_t i = 0; i < v->len; i++) {
        TkyStatus st = tky_safepoint(ctx);
        if (st != TKY_DONE_OK) {
            tky_release(tky_obj(&res->hdr));
            return st;
        }
        TkyVal elem = tky_retain(v->data[i]);
        TkyOutcome pred_out = { tky_unit() };
        st = tky_closure_call(ctx, env, fn_val, 1, &elem, &pred_out);
        if (st != TKY_DONE_OK) {
            tky_release(elem);
            tky_release(tky_obj(&res->hdr));
            *out = pred_out;
            return st;
        }
        bool keep = (pred_out.value.tag == TKY_TAG_BOOL && pred_out.value.b);
        tky_release(pred_out.value);
        if (keep) {
            res->data[res->len++] = elem;
        } else {
            tky_release(elem);
        }
    }
    out->value = tky_obj(&res->hdr);
    return TKY_DONE_OK;
}

TkyVal tky_array_concat_chunks(TkyVal chunks) {
    if (chunks.tag != TKY_TAG_OBJ || !chunks.obj || chunks.obj->kind != TKY_OBJ_ARRAY) {
        return tky_array_empty();
    }
    TkyVec* outer = (TkyVec*)chunks.obj;
    if (outer->len == 0) return tky_array_empty();
    if (outer->len == 1) {
        TkyVal single = outer->data[0];
        if (single.tag == TKY_TAG_OBJ && single.obj && single.obj->kind == TKY_OBJ_ARRAY) {
            return tky_retain(single);
        }
        return tky_array_empty();
    }
    size_t total_len = 0;
    for (size_t c = 0; c < outer->len; c++) {
        TkyVal cv_val = outer->data[c];
        if (cv_val.tag == TKY_TAG_OBJ && cv_val.obj && cv_val.obj->kind == TKY_OBJ_ARRAY) {
            total_len += ((TkyVec*)cv_val.obj)->len;
        }
    }
    if (total_len == 0) return tky_array_empty();
    TkyVec* res = tky_arr_alloc(TKY_OBJ_ARRAY, total_len);
    res->len = total_len;
    size_t off = 0;
    for (size_t c = 0; c < outer->len; c++) {
        TkyVal cv_val = outer->data[c];
        if (cv_val.tag == TKY_TAG_OBJ && cv_val.obj && cv_val.obj->kind == TKY_OBJ_ARRAY) {
            TkyVec* cv = (TkyVec*)cv_val.obj;
            for (size_t j = 0; j < cv->len; j++) {
                res->data[off++] = tky_retain(cv->data[j]);
            }
        }
    }
    return tky_obj(&res->hdr);
}

TkyStatus tky_array_tabulate(TkyFiberCtx* ctx, const TkyEnv* env, int64_t n, TkyVal fn_val, TkyOutcome* out) {
    if (n <= 0) {
        out->value = tky_array_empty();
        return TKY_DONE_OK;
    }
    size_t count = (size_t)n;
    TkyVec* res = tky_arr_alloc(TKY_OBJ_ARRAY, count);
    for (size_t i = 0; i < count; i++) {
        TkyStatus st = tky_safepoint(ctx);
        if (st != TKY_DONE_OK) {
            tky_release(tky_obj(&res->hdr));
            return st;
        }
        TkyVal idx_val = tky_int((int64_t)i);
        TkyOutcome item_out = { tky_unit() };
        st = tky_closure_call(ctx, env, fn_val, 1, &idx_val, &item_out);
        if (st != TKY_DONE_OK) {
            tky_release(tky_obj(&res->hdr));
            *out = item_out;
            return st;
        }
        res->data[res->len++] = item_out.value;
    }
    out->value = tky_obj(&res->hdr);
    return TKY_DONE_OK;
}

TkyStatus tky_array_map_with_index(TkyFiberCtx* ctx, const TkyEnv* env, TkyVal fn_val, TkyVal arr, TkyOutcome* out) {
    if (arr.tag != TKY_TAG_OBJ || !arr.obj || arr.obj->kind != TKY_OBJ_ARRAY) {
        out->value = tky_array_empty();
        return TKY_DONE_OK;
    }
    TkyVec* v = (TkyVec*)arr.obj;
    if (v->len == 0) {
        out->value = tky_array_empty();
        return TKY_DONE_OK;
    }
    TkyVec* res = tky_arr_alloc(TKY_OBJ_ARRAY, v->len);
    for (size_t i = 0; i < v->len; i++) {
        TkyStatus st = tky_safepoint(ctx);
        if (st != TKY_DONE_OK) {
            tky_release(tky_obj(&res->hdr));
            return st;
        }
        TkyVal elem = tky_retain(v->data[i]);
        TkyVal args[2] = { tky_int((int64_t)i), elem };
        TkyOutcome item_out = { tky_unit() };
        st = tky_closure_call(ctx, env, fn_val, 2, args, &item_out);
        tky_release(elem);
        if (st != TKY_DONE_OK) {
            tky_release(tky_obj(&res->hdr));
            *out = item_out;
            return st;
        }
        res->data[res->len++] = item_out.value;
    }
    out->value = tky_obj(&res->hdr);
    return TKY_DONE_OK;
}

#define TKY_ARRAY_PAR_DEFAULT_THRESHOLD 256

typedef struct {
    int mode; /* 0 = fill, 1 = map, 2 = map_with_index */
    TkyVal fn_val;
    TkyVal src_arr;
    size_t start;
    size_t end;
} TkyParChunkTask;

static TkyStatus tky_par_chunk_worker(TkyFiberCtx* ctx, const TkyEnv* env, void* arg, TkyOutcome* out) {
    TkyParChunkTask* task = (TkyParChunkTask*)arg;
    size_t start = task->start;
    size_t end = task->end;
    size_t len = end - start;
    TkyVec* chunk = tky_arr_alloc(TKY_OBJ_ARRAY, len);
    TkyVec* src = (task->mode != 0 && task->src_arr.tag == TKY_TAG_OBJ && task->src_arr.obj)
                      ? (TkyVec*)task->src_arr.obj
                      : NULL;
    for (size_t i = start; i < end; i++) {
        TkyStatus st = tky_safepoint(ctx);
        if (st != TKY_DONE_OK) {
            tky_release(tky_obj(&chunk->hdr));
            return st;
        }
        TkyOutcome item_out = { tky_unit() };
        if (task->mode == 0) {
            TkyVal idx_val = tky_int((int64_t)i);
            st = tky_closure_call(ctx, env, task->fn_val, 1, &idx_val, &item_out);
        } else if (task->mode == 1) {
            TkyVal elem = tky_retain(src->data[i]);
            st = tky_closure_call(ctx, env, task->fn_val, 1, &elem, &item_out);
            tky_release(elem);
        } else {
            TkyVal elem = tky_retain(src->data[i]);
            TkyVal args[2] = { tky_int((int64_t)i), elem };
            st = tky_closure_call(ctx, env, task->fn_val, 2, args, &item_out);
            tky_release(elem);
        }
        if (st != TKY_DONE_OK) {
            tky_release(tky_obj(&chunk->hdr));
            *out = item_out;
            return st;
        }
        chunk->data[chunk->len++] = item_out.value;
    }
    out->value = tky_obj(&chunk->hdr);
    return TKY_DONE_OK;
}

static TkyStatus tky_array_parallel_exec(
    TkyFiberCtx* ctx,
    const TkyEnv* env,
    int mode,
    int64_t chunk_size_opt,
    int64_t count,
    TkyVal fn_val,
    TkyVal src_arr,
    TkyOutcome* out
) {
    int64_t n = 0;
    if (mode == 0) {
        n = count;
    } else {
        if (src_arr.tag != TKY_TAG_OBJ || !src_arr.obj || src_arr.obj->kind != TKY_OBJ_ARRAY) {
            out->value = tky_array_empty();
            return TKY_DONE_OK;
        }
        n = (int64_t)((TkyVec*)src_arr.obj)->len;
    }
    if (n <= 0) {
        out->value = tky_array_empty();
        return TKY_DONE_OK;
    }

    int nw = (int)tky_sys_jobs();
    bool use_seq = (ctx == NULL || ctx->fiber == NULL || nw <= 1);
    size_t chunk_sz = (size_t)n;
    size_t num_chunks = 1;

    if (!use_seq) {
        if (chunk_size_opt <= 0) {
            if (n < TKY_ARRAY_PAR_DEFAULT_THRESHOLD) {
                use_seq = true;
            } else {
                size_t target_chunks = (size_t)nw * 2;
                if (target_chunks < 2) target_chunks = 2;
                if (target_chunks > 64) target_chunks = 64;
                chunk_sz = ((size_t)n + target_chunks - 1) / target_chunks;
                if (chunk_sz < 64) chunk_sz = 64;
                num_chunks = ((size_t)n + chunk_sz - 1) / chunk_sz;
                if (num_chunks <= 1) use_seq = true;
            }
        } else {
            chunk_sz = (size_t)chunk_size_opt;
            if ((size_t)n <= chunk_sz) {
                use_seq = true;
            } else {
                size_t max_fibers = (size_t)nw;
                if (max_fibers > 64) max_fibers = 64;
                num_chunks = ((size_t)n + chunk_sz - 1) / chunk_sz;
                if (num_chunks > max_fibers) {
                    chunk_sz = ((size_t)n + max_fibers - 1) / max_fibers;
                    num_chunks = ((size_t)n + chunk_sz - 1) / chunk_sz;
                }
                if (num_chunks <= 1) use_seq = true;
            }
        }
    }

    if (use_seq) {
        if (mode == 0) return tky_array_tabulate(ctx, env, n, fn_val, out);
        if (mode == 1) return tky_array_map(ctx, env, fn_val, src_arr, out);
        return tky_array_map_with_index(ctx, env, fn_val, src_arr, out);
    }

    /* Promote shared inputs before exposing to worker fibers on other OS threads */
    tky_promote_shared_val(fn_val);
    if (mode != 0) {
        tky_promote_shared_val(src_arr);
    }

    TkyZipGroup* group = (TkyZipGroup*)tky_xcalloc(1, sizeof(TkyZipGroup), "tky_array_parallel_exec");
    pthread_mutex_init(&group->mu, NULL);
    atomic_init(&group->refs, (uint32_t)num_chunks);
    group->count = (uint32_t)num_chunks;
    group->fibers = (TkyFiber**)tky_xcalloc(num_chunks, sizeof(TkyFiber*), "tky_array_parallel_exec");

    TkyFiber** children = (TkyFiber**)tky_xcalloc(num_chunks, sizeof(TkyFiber*), "tky_array_parallel_exec");
    TkyParChunkTask* tasks = (TkyParChunkTask*)tky_xcalloc(num_chunks, sizeof(TkyParChunkTask), "tky_array_parallel_exec");

    for (size_t c = 0; c < num_chunks; c++) {
        size_t start = c * chunk_sz;
        size_t end = start + chunk_sz;
        if (end > (size_t)n) end = (size_t)n;
        tasks[c].mode = mode;
        tasks[c].fn_val = fn_val;
        tasks[c].src_arr = src_arr;
        tasks[c].start = start;
        tasks[c].end = end;

        TkyFiber* child = tky_fiber_create(false, NULL, tky_unit(), env);
        child->native_fn = tky_par_chunk_worker;
        child->native_arg = &tasks[c];
        child->zip_group = group;
        children[c] = child;
        group->fibers[c] = child;
    }

    for (size_t c = 0; c < num_chunks; c++) {
        sched_enqueue(children[c]);
    }
    for (size_t c = 0; c < num_chunks; c++) {
        tky_fiber_join_raw(ctx, children[c]);
    }

    TkyStatus final_status = TKY_DONE_OK;
    TkyVal err_val = tky_unit();
    TkyVal* chunks = (TkyVal*)tky_xcalloc(num_chunks, sizeof(TkyVal), "tky_array_parallel_exec");
    for (size_t c = 0; c < num_chunks; c++) {
        chunks[c] = tky_unit();
    }

    for (size_t c = 0; c < num_chunks; c++) {
        TkyStatus cs = children[c]->status;
        if (cs == TKY_DONE_ERR && final_status != TKY_DONE_ERR) {
            tky_release(err_val);
            final_status = TKY_DONE_ERR;
            err_val = children[c]->outcome.value;
            children[c]->outcome.value = tky_unit();
        } else if (final_status == TKY_DONE_OK && cs != TKY_DONE_OK) {
            final_status = cs;
            err_val = children[c]->outcome.value;
            children[c]->outcome.value = tky_unit();
        } else if (cs == TKY_DONE_OK) {
            chunks[c] = children[c]->outcome.value;
            children[c]->outcome.value = tky_unit();
        } else {
            tky_release(children[c]->outcome.value);
            children[c]->outcome.value = tky_unit();
        }
        tky_fiber_unref(children[c]);
    }
    free(children);
    free(tasks);

    if (final_status != TKY_DONE_OK) {
        for (size_t c = 0; c < num_chunks; c++) {
            tky_release(chunks[c]);
        }
        free(chunks);
        out->value = err_val;
        return final_status;
    }

    TkyVec* res = tky_arr_alloc(TKY_OBJ_ARRAY, (size_t)n);
    res->len = (size_t)n;
    size_t offset = 0;
    for (size_t c = 0; c < num_chunks; c++) {
        TkyVal cv_val = chunks[c];
        if (cv_val.tag == TKY_TAG_OBJ && cv_val.obj && cv_val.obj->kind == TKY_OBJ_ARRAY) {
            TkyVec* cv = (TkyVec*)cv_val.obj;
            if (tky_is_unique(cv_val)) {
                if (cv->len > 0) {
                    memcpy(&res->data[offset], cv->data, cv->len * sizeof(TkyVal));
                    offset += cv->len;
                    cv->len = 0;
                    TKY_RT_INC_COW_REUSE();
                }
            } else {
                for (size_t j = 0; j < cv->len; j++) {
                    res->data[offset++] = tky_retain(cv->data[j]);
                }
            }
        }
        tky_release(cv_val);
    }
    free(chunks);
    out->value = tky_obj(&res->hdr);
    return TKY_DONE_OK;
}

TkyStatus tky_array_parallel_fill(TkyFiberCtx* ctx, const TkyEnv* env, int64_t n, TkyVal fn_val, TkyOutcome* out) {
    return tky_array_parallel_exec(ctx, env, 0, 0, n, fn_val, tky_unit(), out);
}

TkyStatus tky_array_parallel_map(TkyFiberCtx* ctx, const TkyEnv* env, TkyVal fn_val, TkyVal arr, TkyOutcome* out) {
    return tky_array_parallel_exec(ctx, env, 1, 0, 0, fn_val, arr, out);
}

TkyStatus tky_array_parallel_map_with_index(TkyFiberCtx* ctx, const TkyEnv* env, TkyVal fn_val, TkyVal arr, TkyOutcome* out) {
    return tky_array_parallel_exec(ctx, env, 2, 0, 0, fn_val, arr, out);
}

TkyStatus tky_array_parallel_fill_chunked(TkyFiberCtx* ctx, const TkyEnv* env, int64_t chunk_size, int64_t n, TkyVal fn_val, TkyOutcome* out) {
    int64_t clamped = chunk_size < 1 ? 1 : chunk_size;
    return tky_array_parallel_exec(ctx, env, 0, clamped, n, fn_val, tky_unit(), out);
}

TkyStatus tky_array_parallel_map_chunked(TkyFiberCtx* ctx, const TkyEnv* env, int64_t chunk_size, TkyVal fn_val, TkyVal arr, TkyOutcome* out) {
    int64_t clamped = chunk_size < 1 ? 1 : chunk_size;
    return tky_array_parallel_exec(ctx, env, 1, clamped, 0, fn_val, arr, out);
}

TkyStatus tky_array_parallel_map_with_index_chunked(TkyFiberCtx* ctx, const TkyEnv* env, int64_t chunk_size, TkyVal fn_val, TkyVal arr, TkyOutcome* out) {
    int64_t clamped = chunk_size < 1 ? 1 : chunk_size;
    return tky_array_parallel_exec(ctx, env, 2, clamped, 0, fn_val, arr, out);
}

/* ---- Generic Hash Table Helpers (shared by Map, Set, MutableMap, MutableSet) ---- */

static TkyMap* tky_ht_alloc(uint32_t kind) {
    TkyMap* m = (TkyMap*)tky_alloc_obj(sizeof(TkyMap), kind, 0, tky_map_drop);
    m->len = 0;
    m->used = 0;
    m->cap = 0;
    m->slots = NULL;
    return m;
}

/* Match lowerCapacity in compiler/mir/lower_totality.tky, including direct
   ABI clients. A reservation hint never changes the collection contents. */
static size_t tky_capacity_hint(int64_t cap) {
    return cap > 0 && cap <= 16777216 ? (size_t)cap : 0;
}

static TkyMap* tky_ht_alloc_cap(uint32_t kind, int64_t cap) {
    TkyMap* m = tky_ht_alloc(kind);
    uint64_t req = tky_capacity_hint(cap);
    if (!req) return m;
    size_t max_slots = SIZE_MAX / sizeof(TkyMapSlot);
    if (req > (uint64_t)(max_slots / 2U)) return m;
    size_t target = (size_t)req * 2U;
    size_t ncap = 8U;
    while (ncap < target) {
        if (ncap > max_slots / 2U) return m;
        ncap *= 2U;
    }
    m->slots = (TkyMapSlot*)tky_xcalloc(ncap, sizeof(TkyMapSlot), "tky_ht_alloc_cap");
    m->cap = ncap;
    return m;
}

static void tky_ht_rehash(TkyMap* m, size_t new_cap) {
    TkyMapSlot* nslots = (TkyMapSlot*)tky_xcalloc(new_cap, sizeof(TkyMapSlot), "tky_ht_rehash");
    size_t mask = new_cap - 1;
    for (size_t i = 0; i < m->cap; i++) {
        if (m->slots[i].state == 1) {
            uint32_t h = tky_val_hash(m->slots[i].key);
            size_t idx = (size_t)h & mask;
            while (nslots[idx].state == 1) {
                idx = (idx + 1) & mask;
            }
            nslots[idx] = m->slots[i];
        }
    }
    free(m->slots);
    m->slots = nslots;
    m->cap = new_cap;
    m->used = m->len;
}

static void tky_ht_set_inplace(TkyMap* m, TkyVal key, TkyVal val) {
    if (m->cap == 0) {
        tky_ht_rehash(m, 16);
    } else if ((m->used + 1) * 10 >= m->cap * 7) {
        if (m->cap > (SIZE_MAX / sizeof(TkyMapSlot)) / 2U) {
            tky_oom_abort("tky_ht_set_inplace");
        }
        tky_ht_rehash(m, m->cap * 2);
    }
    uint32_t h = tky_val_hash(key);
    size_t mask = m->cap - 1;
    size_t idx = (size_t)h & mask;
    size_t first_tomb = (size_t)-1;
    for (;;) {
        if (m->slots[idx].state == 0) {
            size_t target = (first_tomb != (size_t)-1) ? first_tomb : idx;
            if (m->slots[target].state == 0) m->used++;
            m->slots[target].state = 1;
            m->slots[target].key = tky_retain(key);
            m->slots[target].val = tky_retain(val);
            m->len++;
            return;
        }
        if (m->slots[idx].state == 2) {
            if (first_tomb == (size_t)-1) first_tomb = idx;
        } else if (tky_val_eq(m->slots[idx].key, key)) {
            TkyVal nv = tky_retain(val);
            tky_release(m->slots[idx].val);
            m->slots[idx].val = nv;
            return;
        }
        idx = (idx + 1) & mask;
    }
}

static bool tky_ht_remove_inplace(TkyMap* m, TkyVal key) {
    if (m->cap == 0) return false;
    uint32_t h = tky_val_hash(key);
    size_t mask = m->cap - 1;
    size_t idx = (size_t)h & mask;
    for (;;) {
        if (m->slots[idx].state == 0) return false;
        if (m->slots[idx].state == 1 && tky_val_eq(m->slots[idx].key, key)) {
            tky_release(m->slots[idx].key);
            tky_release(m->slots[idx].val);
            m->slots[idx].key = tky_unit();
            m->slots[idx].val = tky_unit();
            m->slots[idx].state = 2;
            m->len--;
            return true;
        }
        idx = (idx + 1) & mask;
    }
}

static bool tky_ht_find(const TkyMap* m, TkyVal key, TkyVal* out_val) {
    if (m->cap == 0) return false;
    uint32_t h = tky_val_hash(key);
    size_t mask = m->cap - 1;
    size_t idx = (size_t)h & mask;
    for (;;) {
        if (m->slots[idx].state == 0) return false;
        if (m->slots[idx].state == 1 && tky_val_eq(m->slots[idx].key, key)) {
            if (out_val) *out_val = m->slots[idx].val;
            return true;
        }
        idx = (idx + 1) & mask;
    }
}

static TkyMap* tky_ht_clone(const TkyMap* src, uint32_t kind) {
    TkyMap* dst = tky_ht_alloc(kind);
    if (src->len == 0) return dst;
    size_t max_slots = SIZE_MAX / sizeof(TkyMapSlot);
    size_t ncap = 16;
    while ((src->len + 1) * 10 >= ncap * 7) {
        if (ncap > max_slots / 2U) tky_oom_abort("tky_ht_clone");
        ncap *= 2;
    }
    dst->slots = (TkyMapSlot*)tky_xcalloc(ncap, sizeof(TkyMapSlot), "tky_ht_clone");
    dst->cap = ncap;
    size_t mask = ncap - 1;
    for (size_t i = 0; i < src->cap; i++) {
        if (src->slots[i].state == 1) {
            uint32_t h = tky_val_hash(src->slots[i].key);
            size_t idx = (size_t)h & mask;
            while (dst->slots[idx].state == 1) idx = (idx + 1) & mask;
            dst->slots[idx].state = 1;
            dst->slots[idx].key = tky_retain(src->slots[i].key);
            dst->slots[idx].val = tky_retain(src->slots[i].val);
            dst->len++;
            dst->used++;
        }
    }
    return dst;
}

static void tky_ht_clear(TkyMap* m) {
    for (size_t i = 0; i < m->cap; i++) {
        if (m->slots[i].state == 1) {
            tky_release(m->slots[i].key);
            tky_release(m->slots[i].val);
        }
    }
    free(m->slots);
    m->slots = NULL;
    m->len = 0;
    m->used = 0;
    m->cap = 0;
}

static TkyVal tky_ht_keys_list(const TkyMap* m) {
    if (m->len == 0) return tky_list_new(0, NULL);
    TkyVal* keys = (TkyVal*)tky_xcalloc(m->len, sizeof(TkyVal), "tky_ht_keys_list");
    size_t k = 0;
    for (size_t i = 0; i < m->cap; i++) {
        if (m->slots[i].state == 1) keys[k++] = m->slots[i].key;
    }
    qsort(keys, k, sizeof(TkyVal), tky_val_cmp_qsort);
    TkyVal list = tky_list_new((uint32_t)k, keys);
    free(keys);
    return list;
}

static TkyVal tky_ht_values_list(const TkyMap* m) {
    if (m->len == 0) return tky_list_new(0, NULL);
    TkyKvPair* kvs = (TkyKvPair*)tky_xcalloc(m->len, sizeof(TkyKvPair), "tky_ht_values_list");
    size_t k = 0;
    for (size_t i = 0; i < m->cap; i++) {
        if (m->slots[i].state == 1) {
            kvs[k].key = m->slots[i].key;
            kvs[k].val = m->slots[i].val;
            k++;
        }
    }
    qsort(kvs, k, sizeof(TkyKvPair), tky_kv_cmp_qsort);
    TkyVal* vals = (TkyVal*)tky_xcalloc(k, sizeof(TkyVal), "tky_ht_values_list");
    for (size_t i = 0; i < k; i++) vals[i] = kvs[i].val;
    TkyVal list = tky_list_new((uint32_t)k, vals);
    free(vals);
    free(kvs);
    return list;
}

static TkyVal tky_ht_entries_list(const TkyMap* m) {
    if (m->len == 0) return tky_list_new(0, NULL);
    TkyKvPair* kvs = (TkyKvPair*)tky_xcalloc(m->len, sizeof(TkyKvPair), "tky_ht_entries_list");
    size_t k = 0;
    for (size_t i = 0; i < m->cap; i++) {
        if (m->slots[i].state == 1) {
            kvs[k].key = m->slots[i].key;
            kvs[k].val = m->slots[i].val;
            k++;
        }
    }
    qsort(kvs, k, sizeof(TkyKvPair), tky_kv_cmp_qsort);
    TkyVal* pairs = (TkyVal*)tky_xcalloc(k, sizeof(TkyVal), "tky_ht_entries_list");
    for (size_t i = 0; i < k; i++) {
        TkyVal fs[2] = { kvs[i].key, kvs[i].val };
        pairs[i] = tky_box_new(TKY_OBJ_TUPLE, 0, 2, fs);
    }
    TkyVal list = tky_list_new((uint32_t)k, pairs);
    for (size_t i = 0; i < k; i++) tky_release(pairs[i]);
    free(pairs);
    free(kvs);
    return list;
}

/* ---- Immutable Map k v (Perceus rc == 1 COW) ---- */

TkyVal tky_imap_empty(void) {
    return tky_obj(&tky_ht_alloc(TKY_OBJ_IMAP)->hdr);
}

int64_t tky_imap_len(TkyVal map) {
    if (map.tag != TKY_TAG_OBJ || !map.obj || map.obj->kind != TKY_OBJ_IMAP) return 0;
    return (int64_t)((TkyMap*)map.obj)->len;
}

bool tky_imap_has(TkyVal map, TkyVal key) {
    if (map.tag != TKY_TAG_OBJ || !map.obj || map.obj->kind != TKY_OBJ_IMAP) return false;
    return tky_ht_find((const TkyMap*)map.obj, key, NULL);
}

TkyVal tky_imap_get_opt(TkyVal map, TkyVal key) {
    if (map.tag != TKY_TAG_OBJ || !map.obj || map.obj->kind != TKY_OBJ_IMAP) return tky_option_none();
    TkyVal found = tky_unit();
    if (tky_ht_find((const TkyMap*)map.obj, key, &found)) {
        return tky_option_some(found);
    }
    return tky_option_none();
}

TkyVal tky_imap_get_or(TkyVal map, TkyVal key, TkyVal def_val) {
    if (map.tag != TKY_TAG_OBJ || !map.obj || map.obj->kind != TKY_OBJ_IMAP) return tky_retain(def_val);
    TkyVal found = tky_unit();
    if (tky_ht_find((const TkyMap*)map.obj, key, &found)) {
        return tky_retain(found);
    }
    return tky_retain(def_val);
}

TkyVal tky_imap_set(TkyVal map, TkyVal key, TkyVal val) {
    if (map.tag != TKY_TAG_OBJ || !map.obj || map.obj->kind != TKY_OBJ_IMAP) {
        TkyMap* nm = tky_ht_alloc(TKY_OBJ_IMAP);
        tky_ht_set_inplace(nm, key, val);
        return tky_obj(&nm->hdr);
    }
    if (tky_is_unique(map)) {
        if (__builtin_expect(tky_obj_meta(map.obj)->shared != 0U, 0)) {
            tky_promote_shared_val(key);
            tky_promote_shared_val(val);
        }
        TKY_RT_INC_COW_REUSE();
        tky_ht_set_inplace((TkyMap*)map.obj, key, val);
        return tky_retain(map);
    }
    TkyMap* copy = tky_ht_clone((const TkyMap*)map.obj, TKY_OBJ_IMAP);
    tky_ht_set_inplace(copy, key, val);
    return tky_obj(&copy->hdr);
}

TkyVal tky_imap_remove(TkyVal map, TkyVal key) {
    if (map.tag != TKY_TAG_OBJ || !map.obj || map.obj->kind != TKY_OBJ_IMAP) return tky_imap_empty();
    if (!tky_ht_find((const TkyMap*)map.obj, key, NULL)) {
        return tky_retain(map);
    }
    if (tky_is_unique(map)) {
        TKY_RT_INC_COW_REUSE();
        tky_ht_remove_inplace((TkyMap*)map.obj, key);
        return tky_retain(map);
    }
    TkyMap* copy = tky_ht_clone((const TkyMap*)map.obj, TKY_OBJ_IMAP);
    tky_ht_remove_inplace(copy, key);
    return tky_obj(&copy->hdr);
}

TkyVal tky_imap_keys(TkyVal map) {
    if (map.tag != TKY_TAG_OBJ || !map.obj || map.obj->kind != TKY_OBJ_IMAP) return tky_list_new(0, NULL);
    return tky_ht_keys_list((const TkyMap*)map.obj);
}

TkyVal tky_imap_values(TkyVal map) {
    if (map.tag != TKY_TAG_OBJ || !map.obj || map.obj->kind != TKY_OBJ_IMAP) return tky_list_new(0, NULL);
    return tky_ht_values_list((const TkyMap*)map.obj);
}

TkyVal tky_imap_entries(TkyVal map) {
    if (map.tag != TKY_TAG_OBJ || !map.obj || map.obj->kind != TKY_OBJ_IMAP) return tky_list_new(0, NULL);
    return tky_ht_entries_list((const TkyMap*)map.obj);
}

TkyVal tky_imap_to_list(TkyVal map) {
    return tky_imap_entries(map);
}

TkyVal tky_imap_from_list(TkyVal list) {
    TkyMap* m = tky_ht_alloc(TKY_OBJ_IMAP);
    uint32_t n = tky_box_len(list);
    for (uint32_t i = 0; i < n; i++) {
        TkyVal pair = tky_box_get(list, i);
        TkyVal k = tky_box_get(pair, 0);
        TkyVal v = tky_box_get(pair, 1);
        tky_ht_set_inplace(m, k, v);
        tky_release(k);
        tky_release(v);
        tky_release(pair);
    }
    return tky_obj(&m->hdr);
}

/* ---- Immutable Set a (Perceus rc == 1 COW) ---- */

TkyVal tky_set_empty(void) {
    return tky_obj(&tky_ht_alloc(TKY_OBJ_SET)->hdr);
}

int64_t tky_set_len(TkyVal set) {
    if (set.tag != TKY_TAG_OBJ || !set.obj || set.obj->kind != TKY_OBJ_SET) return 0;
    return (int64_t)((TkyMap*)set.obj)->len;
}

bool tky_set_has(TkyVal set, TkyVal elem) {
    if (set.tag != TKY_TAG_OBJ || !set.obj || set.obj->kind != TKY_OBJ_SET) return false;
    return tky_ht_find((const TkyMap*)set.obj, elem, NULL);
}

TkyVal tky_set_add(TkyVal set, TkyVal elem) {
    if (set.tag != TKY_TAG_OBJ || !set.obj || set.obj->kind != TKY_OBJ_SET) {
        TkyMap* ns = tky_ht_alloc(TKY_OBJ_SET);
        tky_ht_set_inplace(ns, elem, tky_unit());
        return tky_obj(&ns->hdr);
    }
    if (tky_is_unique(set)) {
        if (__builtin_expect(tky_obj_meta(set.obj)->shared != 0U, 0)) {
            tky_promote_shared_val(elem);
        }
        TKY_RT_INC_COW_REUSE();
        tky_ht_set_inplace((TkyMap*)set.obj, elem, tky_unit());
        return tky_retain(set);
    }
    TkyMap* copy = tky_ht_clone((const TkyMap*)set.obj, TKY_OBJ_SET);
    tky_ht_set_inplace(copy, elem, tky_unit());
    return tky_obj(&copy->hdr);
}

TkyVal tky_set_remove(TkyVal set, TkyVal elem) {
    if (set.tag != TKY_TAG_OBJ || !set.obj || set.obj->kind != TKY_OBJ_SET) return tky_set_empty();
    if (!tky_ht_find((const TkyMap*)set.obj, elem, NULL)) {
        return tky_retain(set);
    }
    if (tky_is_unique(set)) {
        TKY_RT_INC_COW_REUSE();
        tky_ht_remove_inplace((TkyMap*)set.obj, elem);
        return tky_retain(set);
    }
    TkyMap* copy = tky_ht_clone((const TkyMap*)set.obj, TKY_OBJ_SET);
    tky_ht_remove_inplace(copy, elem);
    return tky_obj(&copy->hdr);
}

TkyVal tky_set_union(TkyVal a, TkyVal b) {
    TkyMap* ma = (a.tag == TKY_TAG_OBJ && a.obj && a.obj->kind == TKY_OBJ_SET) ? (TkyMap*)a.obj : NULL;
    TkyMap* mb = (b.tag == TKY_TAG_OBJ && b.obj && b.obj->kind == TKY_OBJ_SET) ? (TkyMap*)b.obj : NULL;
    if (!ma && !mb) return tky_set_empty();
    if (!ma || ma->len == 0) return tky_retain(b);
    if (!mb || mb->len == 0) return tky_retain(a);
    TkyMap* dst = NULL;
    if (tky_is_unique(a) && a.obj != b.obj) {
        if (__builtin_expect(tky_obj_meta(&ma->hdr)->shared != 0U, 0)) {
            for (size_t i = 0; i < mb->cap; i++) {
                if (mb->slots[i].state == 1) tky_promote_shared_val(mb->slots[i].key);
            }
        }
        TKY_RT_INC_COW_REUSE();
        dst = ma;
        for (size_t i = 0; i < mb->cap; i++) {
            if (mb->slots[i].state == 1) tky_ht_set_inplace(dst, mb->slots[i].key, tky_unit());
        }
        return tky_retain(a);
    }
    dst = tky_ht_clone(ma, TKY_OBJ_SET);
    for (size_t i = 0; i < mb->cap; i++) {
        if (mb->slots[i].state == 1) tky_ht_set_inplace(dst, mb->slots[i].key, tky_unit());
    }
    return tky_obj(&dst->hdr);
}

TkyVal tky_set_diff(TkyVal a, TkyVal b) {
    TkyMap* ma = (a.tag == TKY_TAG_OBJ && a.obj && a.obj->kind == TKY_OBJ_SET) ? (TkyMap*)a.obj : NULL;
    TkyMap* mb = (b.tag == TKY_TAG_OBJ && b.obj && b.obj->kind == TKY_OBJ_SET) ? (TkyMap*)b.obj : NULL;
    if (!ma || ma->len == 0) return tky_set_empty();
    if (!mb || mb->len == 0) return tky_retain(a);
    TkyMap* dst = tky_ht_alloc(TKY_OBJ_SET);
    for (size_t i = 0; i < ma->cap; i++) {
        if (ma->slots[i].state == 1 && !tky_ht_find(mb, ma->slots[i].key, NULL)) {
            tky_ht_set_inplace(dst, ma->slots[i].key, tky_unit());
        }
    }
    return tky_obj(&dst->hdr);
}

TkyVal tky_set_from_list(TkyVal list) {
    TkyMap* s = tky_ht_alloc(TKY_OBJ_SET);
    uint32_t n = tky_box_len(list);
    for (uint32_t i = 0; i < n; i++) {
        TkyVal elem = tky_box_get(list, i);
        tky_ht_set_inplace(s, elem, tky_unit());
        tky_release(elem);
    }
    return tky_obj(&s->hdr);
}

TkyVal tky_set_to_list(TkyVal set) {
    if (set.tag != TKY_TAG_OBJ || !set.obj || set.obj->kind != TKY_OBJ_SET) return tky_list_new(0, NULL);
    return tky_ht_keys_list((const TkyMap*)set.obj);
}

TkyVal tky_set_to_array(TkyVal set) {
    TkyVal list = tky_set_to_list(set);
    TkyVal arr = tky_array_from_list(list);
    tky_release(list);
    return arr;
}

/* ---- MutableArray a ---- */

TkyVal tky_mut_array_new(void) {
    return tky_obj(&tky_arr_alloc(TKY_OBJ_MUT_ARRAY, 0)->hdr);
}

TkyVal tky_mut_array_with_capacity(int64_t cap) {
    size_t c = tky_capacity_hint(cap);
    return tky_obj(&tky_arr_alloc(TKY_OBJ_MUT_ARRAY, c)->hdr);
}

int64_t tky_mut_array_len(TkyVal arr) {
    if (arr.tag != TKY_TAG_OBJ || !arr.obj || arr.obj->kind != TKY_OBJ_MUT_ARRAY) return 0;
    return (int64_t)((TkyVec*)arr.obj)->len;
}

TkyVal tky_mut_array_get(TkyVal arr, int64_t idx) {
    if (arr.tag != TKY_TAG_OBJ || !arr.obj || arr.obj->kind != TKY_OBJ_MUT_ARRAY) return tky_unit();
    TkyVec* v = (TkyVec*)arr.obj;
    if (idx < 0 || (size_t)idx >= v->len) return tky_unit();
    return tky_retain(v->data[(size_t)idx]);
}

TkyVal tky_mut_array_get_opt(TkyVal arr, int64_t idx) {
    if (arr.tag != TKY_TAG_OBJ || !arr.obj || arr.obj->kind != TKY_OBJ_MUT_ARRAY) return tky_option_none();
    TkyVec* v = (TkyVec*)arr.obj;
    if (idx < 0 || (uint64_t)idx >= (uint64_t)v->len) return tky_option_none();
    return tky_option_some(v->data[(size_t)idx]);
}

TkyVal tky_mut_array_get_or(TkyVal arr, int64_t idx, TkyVal def_val) {
    if (arr.tag != TKY_TAG_OBJ || !arr.obj || arr.obj->kind != TKY_OBJ_MUT_ARRAY) return tky_retain(def_val);
    TkyVec* v = (TkyVec*)arr.obj;
    if (idx < 0 || (uint64_t)idx >= (uint64_t)v->len) return tky_retain(def_val);
    return tky_retain(v->data[(size_t)idx]);
}

TkyVal tky_mut_array_unsafe_get(TkyVal arr, int64_t idx) {
    if (arr.tag != TKY_TAG_OBJ || !arr.obj || arr.obj->kind != TKY_OBJ_MUT_ARRAY) {
        tky_bounds_trap("MutableArray", idx, 0);
    }
    TkyVec* v = (TkyVec*)arr.obj;
    if (idx < 0 || (uint64_t)idx >= (uint64_t)v->len) {
        tky_bounds_trap("MutableArray", idx, (int64_t)v->len);
    }
    return tky_retain(v->data[(size_t)idx]);
}

void tky_mut_array_set(TkyVal arr, int64_t idx, TkyVal val) {
    if (arr.tag != TKY_TAG_OBJ || !arr.obj || arr.obj->kind != TKY_OBJ_MUT_ARRAY) return;
    TkyVec* v = (TkyVec*)arr.obj;
    if (idx < 0 || (size_t)idx >= v->len) return;
    if (__builtin_expect(tky_obj_meta(&v->hdr)->shared != 0U, 0)) {
        tky_promote_shared_val(val);
    }
    TkyVal nv = tky_retain(val);
    tky_release(v->data[(size_t)idx]);
    v->data[(size_t)idx] = nv;
}

TkyVal tky_mut_array_set_opt(TkyVal arr, int64_t idx, TkyVal val) {
    if (arr.tag != TKY_TAG_OBJ || !arr.obj || arr.obj->kind != TKY_OBJ_MUT_ARRAY) return tky_option_none();
    TkyVec* v = (TkyVec*)arr.obj;
    if (idx < 0 || (uint64_t)idx >= (uint64_t)v->len) return tky_option_none();
    if (__builtin_expect(tky_obj_meta(&v->hdr)->shared != 0U, 0)) {
        tky_promote_shared_val(val);
    }
    TkyVal nv = tky_retain(val);
    tky_release(v->data[(size_t)idx]);
    v->data[(size_t)idx] = nv;
    return tky_option_some(tky_unit());
}

void tky_mut_array_unsafe_set(TkyVal arr, int64_t idx, TkyVal val) {
    if (arr.tag != TKY_TAG_OBJ || !arr.obj || arr.obj->kind != TKY_OBJ_MUT_ARRAY) {
        tky_bounds_trap("MutableArray", idx, 0);
    }
    TkyVec* v = (TkyVec*)arr.obj;
    if (idx < 0 || (uint64_t)idx >= (uint64_t)v->len) {
        tky_bounds_trap("MutableArray", idx, (int64_t)v->len);
    }
    tky_mut_array_set_obj_unchecked(arr.obj, idx, val);
}

void tky_mut_array_push_slow(TkyVec* v, TkyVal val) {
    if (__builtin_expect(tky_obj_meta(&v->hdr)->shared != 0U, 0)) {
        tky_promote_shared_val(val);
    }
    if (v->len == v->cap) {
        if (v->cap > (SIZE_MAX / sizeof(TkyVal)) / 2) {
            fprintf(stderr, "tky_rt: mutable array capacity overflow\n");
            abort();
        }
        size_t ncap = v->cap == 0 ? 8 : v->cap * 2;
        TkyVal* ndata = (TkyVal*)realloc(v->data, ncap * sizeof(TkyVal));
        if (!ndata) {
            fprintf(stderr, "tky_rt: out of memory growing mutable array\n");
            abort();
        }
        v->data = ndata;
        v->cap = ncap;
    }
    v->data[v->len++] = tky_retain(val);
}

void tky_mut_array_push(TkyVal arr, TkyVal val) {
    if (arr.tag != TKY_TAG_OBJ || !arr.obj || arr.obj->kind != TKY_OBJ_MUT_ARRAY) return;
    tky_mut_array_push_slow((TkyVec*)arr.obj, val);
}

TkyVal tky_mut_array_pop(TkyVal arr) {
    if (arr.tag != TKY_TAG_OBJ || !arr.obj || arr.obj->kind != TKY_OBJ_MUT_ARRAY) return tky_option_none();
    TkyVec* v = (TkyVec*)arr.obj;
    if (v->len == 0) return tky_option_none();
    TkyVal last = v->data[--v->len];
    TkyVal opt = tky_option_some(last);
    tky_release(last);
    return opt;
}

void tky_mut_array_clear(TkyVal arr) {
    if (arr.tag != TKY_TAG_OBJ || !arr.obj || arr.obj->kind != TKY_OBJ_MUT_ARRAY) return;
    TkyVec* v = (TkyVec*)arr.obj;
    for (size_t i = 0; i < v->len; i++) {
        tky_release(v->data[i]);
    }
    v->len = 0;
}

TkyVal tky_mut_array_to_array(TkyVal arr) {
    if (arr.tag != TKY_TAG_OBJ || !arr.obj || arr.obj->kind != TKY_OBJ_MUT_ARRAY) return tky_array_empty();
    if (tky_is_unique_obj(arr.obj)) {
        arr.obj->kind = TKY_OBJ_ARRAY;
        TKY_RT_INC_COW_REUSE();
        return tky_retain(arr);
    }
    TkyVec* v = (TkyVec*)arr.obj;
    return tky_obj(&tky_arr_clone(v, TKY_OBJ_ARRAY, v->len)->hdr);
}

TkyVal tky_mut_array_from_array(TkyVal arr) {
    if (arr.tag != TKY_TAG_OBJ || !arr.obj || arr.obj->kind != TKY_OBJ_ARRAY) return tky_mut_array_new();
    if (tky_is_unique_obj(arr.obj)) {
        arr.obj->kind = TKY_OBJ_MUT_ARRAY;
        TKY_RT_INC_COW_REUSE();
        return tky_retain(arr);
    }
    TkyVec* v = (TkyVec*)arr.obj;
    return tky_obj(&tky_arr_clone(v, TKY_OBJ_MUT_ARRAY, v->len)->hdr);
}

TkyVal tky_mut_array_to_list(TkyVal arr) {
    if (arr.tag != TKY_TAG_OBJ || !arr.obj || arr.obj->kind != TKY_OBJ_MUT_ARRAY) return tky_list_new(0, NULL);
    TkyVec* v = (TkyVec*)arr.obj;
    return tky_list_new((uint32_t)v->len, v->data);
}

TkyVal tky_mut_array_from_list(TkyVal list) {
    uint32_t n = tky_box_len(list);
    TkyVec* v = tky_arr_alloc(TKY_OBJ_MUT_ARRAY, n);
    v->len = n;
    for (uint32_t i = 0; i < n; i++) {
        v->data[i] = tky_box_get(list, i);
    }
    return tky_obj(&v->hdr);
}

/* ---- MutableMap k v ---- */

TkyVal tky_mut_map_new(void) {
    return tky_obj(&tky_ht_alloc(TKY_OBJ_MUT_MAP)->hdr);
}

TkyVal tky_mut_map_with_capacity(int64_t cap) {
    return tky_obj(&tky_ht_alloc_cap(TKY_OBJ_MUT_MAP, cap)->hdr);
}

int64_t tky_mut_map_len(TkyVal map) {
    if (map.tag != TKY_TAG_OBJ || !map.obj || map.obj->kind != TKY_OBJ_MUT_MAP) return 0;
    return (int64_t)((TkyMap*)map.obj)->len;
}

bool tky_mut_map_has(TkyVal map, TkyVal key) {
    if (map.tag != TKY_TAG_OBJ || !map.obj || map.obj->kind != TKY_OBJ_MUT_MAP) return false;
    return tky_ht_find((const TkyMap*)map.obj, key, NULL);
}

TkyVal tky_mut_map_get_opt(TkyVal map, TkyVal key) {
    if (map.tag != TKY_TAG_OBJ || !map.obj || map.obj->kind != TKY_OBJ_MUT_MAP) return tky_option_none();
    TkyVal found = tky_unit();
    if (tky_ht_find((const TkyMap*)map.obj, key, &found)) {
        return tky_option_some(found);
    }
    return tky_option_none();
}

TkyVal tky_mut_map_get_or(TkyVal map, TkyVal key, TkyVal def_val) {
    if (map.tag != TKY_TAG_OBJ || !map.obj || map.obj->kind != TKY_OBJ_MUT_MAP) return tky_retain(def_val);
    TkyVal found = tky_unit();
    if (tky_ht_find((const TkyMap*)map.obj, key, &found)) {
        return tky_retain(found);
    }
    return tky_retain(def_val);
}

void tky_mut_map_set(TkyVal map, TkyVal key, TkyVal val) {
    if (map.tag != TKY_TAG_OBJ || !map.obj || map.obj->kind != TKY_OBJ_MUT_MAP) return;
    if (__builtin_expect(tky_obj_meta(map.obj)->shared != 0U, 0)) {
        tky_promote_shared_val(key);
        tky_promote_shared_val(val);
    }
    tky_ht_set_inplace((TkyMap*)map.obj, key, val);
}

void tky_mut_map_remove(TkyVal map, TkyVal key) {
    if (map.tag != TKY_TAG_OBJ || !map.obj || map.obj->kind != TKY_OBJ_MUT_MAP) return;
    tky_ht_remove_inplace((TkyMap*)map.obj, key);
}

void tky_mut_map_clear(TkyVal map) {
    if (map.tag != TKY_TAG_OBJ || !map.obj || map.obj->kind != TKY_OBJ_MUT_MAP) return;
    tky_ht_clear((TkyMap*)map.obj);
}

TkyVal tky_mut_map_keys(TkyVal map) {
    if (map.tag != TKY_TAG_OBJ || !map.obj || map.obj->kind != TKY_OBJ_MUT_MAP) return tky_list_new(0, NULL);
    return tky_ht_keys_list((const TkyMap*)map.obj);
}

TkyVal tky_mut_map_values(TkyVal map) {
    if (map.tag != TKY_TAG_OBJ || !map.obj || map.obj->kind != TKY_OBJ_MUT_MAP) return tky_list_new(0, NULL);
    return tky_ht_values_list((const TkyMap*)map.obj);
}

TkyVal tky_mut_map_to_map(TkyVal map) {
    if (map.tag != TKY_TAG_OBJ || !map.obj || map.obj->kind != TKY_OBJ_MUT_MAP) return tky_imap_empty();
    if (tky_is_unique_obj(map.obj)) {
        map.obj->kind = TKY_OBJ_IMAP;
        TKY_RT_INC_COW_REUSE();
        return tky_retain(map);
    }
    return tky_obj(&tky_ht_clone((const TkyMap*)map.obj, TKY_OBJ_IMAP)->hdr);
}

TkyVal tky_mut_map_from_map(TkyVal map) {
    if (map.tag != TKY_TAG_OBJ || !map.obj || map.obj->kind != TKY_OBJ_IMAP) return tky_mut_map_new();
    if (tky_is_unique_obj(map.obj)) {
        map.obj->kind = TKY_OBJ_MUT_MAP;
        TKY_RT_INC_COW_REUSE();
        return tky_retain(map);
    }
    return tky_obj(&tky_ht_clone((const TkyMap*)map.obj, TKY_OBJ_MUT_MAP)->hdr);
}

/* ---- MutableSet a ---- */

TkyVal tky_mut_set_new(void) {
    return tky_obj(&tky_ht_alloc(TKY_OBJ_MUT_SET)->hdr);
}

TkyVal tky_mut_set_with_capacity(int64_t cap) {
    return tky_obj(&tky_ht_alloc_cap(TKY_OBJ_MUT_SET, cap)->hdr);
}

int64_t tky_mut_set_len(TkyVal set) {
    if (set.tag != TKY_TAG_OBJ || !set.obj || set.obj->kind != TKY_OBJ_MUT_SET) return 0;
    return (int64_t)((TkyMap*)set.obj)->len;
}

bool tky_mut_set_has(TkyVal set, TkyVal elem) {
    if (set.tag != TKY_TAG_OBJ || !set.obj || set.obj->kind != TKY_OBJ_MUT_SET) return false;
    return tky_ht_find((const TkyMap*)set.obj, elem, NULL);
}

void tky_mut_set_add(TkyVal set, TkyVal elem) {
    if (set.tag != TKY_TAG_OBJ || !set.obj || set.obj->kind != TKY_OBJ_MUT_SET) return;
    if (__builtin_expect(tky_obj_meta(set.obj)->shared != 0U, 0)) {
        tky_promote_shared_val(elem);
    }
    tky_ht_set_inplace((TkyMap*)set.obj, elem, tky_unit());
}

void tky_mut_set_remove(TkyVal set, TkyVal elem) {
    if (set.tag != TKY_TAG_OBJ || !set.obj || set.obj->kind != TKY_OBJ_MUT_SET) return;
    tky_ht_remove_inplace((TkyMap*)set.obj, elem);
}

void tky_mut_set_clear(TkyVal set) {
    if (set.tag != TKY_TAG_OBJ || !set.obj || set.obj->kind != TKY_OBJ_MUT_SET) return;
    tky_ht_clear((TkyMap*)set.obj);
}

TkyVal tky_mut_set_to_set(TkyVal set) {
    if (set.tag != TKY_TAG_OBJ || !set.obj || set.obj->kind != TKY_OBJ_MUT_SET) return tky_set_empty();
    if (tky_is_unique_obj(set.obj)) {
        set.obj->kind = TKY_OBJ_SET;
        TKY_RT_INC_COW_REUSE();
        return tky_retain(set);
    }
    return tky_obj(&tky_ht_clone((const TkyMap*)set.obj, TKY_OBJ_SET)->hdr);
}

TkyVal tky_mut_set_from_set(TkyVal set) {
    if (set.tag != TKY_TAG_OBJ || !set.obj || set.obj->kind != TKY_OBJ_SET) return tky_mut_set_new();
    if (tky_is_unique_obj(set.obj)) {
        set.obj->kind = TKY_OBJ_MUT_SET;
        TKY_RT_INC_COW_REUSE();
        return tky_retain(set);
    }
    return tky_obj(&tky_ht_clone((const TkyMap*)set.obj, TKY_OBJ_MUT_SET)->hdr);
}

TkyVal tky_mut_set_to_list(TkyVal set) {
    if (set.tag != TKY_TAG_OBJ || !set.obj || set.obj->kind != TKY_OBJ_MUT_SET) return tky_list_new(0, NULL);
    return tky_ht_keys_list((const TkyMap*)set.obj);
}

/* ---- MutableBuffer ---- */

TkyVal tky_mut_buf_new(void) {
    TkyBuf* b = (TkyBuf*)tky_alloc_obj(sizeof(TkyBuf), TKY_OBJ_MUT_BUF, 0, tky_buf_drop);
    b->len = 0;
    b->cap = 0;
    b->data = NULL;
    return tky_obj(&b->hdr);
}

TkyVal tky_mut_buf_with_capacity(int64_t cap) {
    TkyBuf* b = (TkyBuf*)tky_alloc_obj(sizeof(TkyBuf), TKY_OBJ_MUT_BUF, 0, tky_buf_drop);
    b->len = 0;
    b->cap = tky_capacity_hint(cap);
    b->data = b->cap > 0 ? (uint8_t*)tky_alloc_aligned64(b->cap) : NULL;
    return tky_obj(&b->hdr);
}

int64_t tky_mut_buf_len(TkyVal buf) {
    if (buf.tag != TKY_TAG_OBJ || !buf.obj || buf.obj->kind != TKY_OBJ_MUT_BUF) return 0;
    return (int64_t)((TkyBuf*)buf.obj)->len;
}

int64_t tky_mut_buf_byte_at(TkyVal buf, int64_t idx) {
    if (buf.tag != TKY_TAG_OBJ || !buf.obj || buf.obj->kind != TKY_OBJ_MUT_BUF) return 0;
    TkyBuf* b = (TkyBuf*)buf.obj;
    if (idx < 0 || (size_t)idx >= b->len) return 0;
    return (int64_t)b->data[(size_t)idx];
}

TkyVal tky_mut_buf_byte_at_opt(TkyVal buf, int64_t idx) {
    if (buf.tag != TKY_TAG_OBJ || !buf.obj || buf.obj->kind != TKY_OBJ_MUT_BUF) return tky_option_none();
    TkyBuf* b = (TkyBuf*)buf.obj;
    if (idx < 0 || (uint64_t)idx >= (uint64_t)b->len) return tky_option_none();
    return tky_option_some(tky_int((int64_t)b->data[(size_t)idx]));
}

int64_t tky_mut_buf_byte_at_or(TkyVal buf, int64_t idx, int64_t def_val) {
    return tky_mut_buf_byte_at_or_inline(buf, idx, def_val);
}

int64_t tky_mut_buf_unsafe_byte_at(TkyVal buf, int64_t idx) {
    return tky_mut_buf_unsafe_byte_at_inline(buf, idx);
}

void tky_mut_buf_set_byte(TkyVal buf, int64_t idx, int64_t val) {
    if (buf.tag != TKY_TAG_OBJ || !buf.obj || buf.obj->kind != TKY_OBJ_MUT_BUF) return;
    tky_mut_buf_set_byte_obj_inline(buf.obj, idx, val);
}

TkyVal tky_mut_buf_set_byte_opt(TkyVal buf, int64_t idx, int64_t val) {
    if (buf.tag != TKY_TAG_OBJ || !buf.obj || buf.obj->kind != TKY_OBJ_MUT_BUF) return tky_option_none();
    TkyBuf* b = (TkyBuf*)buf.obj;
    if (idx < 0 || (uint64_t)idx >= (uint64_t)b->len) return tky_option_none();
    b->data[(size_t)idx] = (uint8_t)(val & 0xFF);
    return tky_option_some(tky_unit());
}

void tky_mut_buf_unsafe_set_byte(TkyVal buf, int64_t idx, int64_t val) {
    tky_mut_buf_unsafe_set_byte_inline(buf, idx, val);
}

void tky_mut_buf_push_byte_slow(TkyBuf* b, int64_t byte) {
    tky_buf_reserve(b, 1);
    b->data[b->len++] = (uint8_t)(byte & 0xFF);
}

void tky_mut_buf_push_byte(TkyVal buf, int64_t byte) {
    if (buf.tag != TKY_TAG_OBJ || !buf.obj || buf.obj->kind != TKY_OBJ_MUT_BUF) return;
    tky_mut_buf_push_byte_slow((TkyBuf*)buf.obj, byte);
}

void tky_mut_buf_push_str(TkyVal buf, TkyVal s) {
    if (buf.tag != TKY_TAG_OBJ || !buf.obj || buf.obj->kind != TKY_OBJ_MUT_BUF) return;
    TkyBuf* b = (TkyBuf*)buf.obj;
    size_t slen = tky_str_len(s);
    if (slen == 0) return;
    tky_buf_reserve(b, slen);
    memcpy(b->data + b->len, tky_str_cstr(s), slen);
    b->len += slen;
}

void tky_mut_buf_push_str_slice(TkyVal buf, TkyVal s, int64_t start, int64_t end) {
    if (buf.tag != TKY_TAG_OBJ || !buf.obj || buf.obj->kind != TKY_OBJ_MUT_BUF) return;
    TkyBuf* b = (TkyBuf*)buf.obj;
    int64_t slen = (int64_t)tky_str_len(s);
    if (start < 0) start = 0;
    if (end > slen) end = slen;
    if (start >= end) return;
    size_t take = (size_t)(end - start);
    tky_buf_reserve(b, take);
    memcpy(b->data + b->len, tky_str_cstr(s) + start, take);
    b->len += take;
}

void tky_mut_buf_push_int(TkyVal buf, int64_t n) {
    if (buf.tag != TKY_TAG_OBJ || !buf.obj || buf.obj->kind != TKY_OBJ_MUT_BUF) return;
    TkyBuf* b = (TkyBuf*)buf.obj;
    char tmp[24];
    size_t pos = sizeof(tmp);
    bool neg = n < 0;
    uint64_t mag = neg ? (0ULL - (uint64_t)n) : (uint64_t)n;
    do {
        tmp[--pos] = (char)('0' + (mag % 10ULL));
        mag /= 10ULL;
    } while (mag != 0ULL);
    if (neg) tmp[--pos] = '-';
    size_t dlen = sizeof(tmp) - pos;
    tky_buf_reserve(b, dlen);
    memcpy(b->data + b->len, tmp + pos, dlen);
    b->len += dlen;
}

TkyVal tky_mut_buf_from_raw(const uint8_t* ptr, size_t len) {
    TkyVal bval = tky_mut_buf_with_capacity((int64_t)len);
    if (len > 0 && ptr != NULL) {
        TkyBuf* b = (TkyBuf*)bval.obj;
        tky_buf_reserve(b, len);
        memcpy(b->data, ptr, len);
        b->len = len;
    }
    return bval;
}

TkyVal tky_mut_buf_slice(TkyVal buf, int64_t start, int64_t end) {
    if (buf.tag != TKY_TAG_OBJ || !buf.obj || buf.obj->kind != TKY_OBJ_MUT_BUF) return tky_str_new("", 0);
    TkyBuf* b = (TkyBuf*)buf.obj;
    int64_t n = (int64_t)b->len;
    if (start < 0) start = 0;
    if (end > n) end = n;
    if (start >= end) return tky_str_new("", 0);
    return tky_str_new((const char*)(b->data + start), (size_t)(end - start));
}

TkyVal tky_mut_buf_slice_opt(TkyVal buf, int64_t start, int64_t end) {
    if (buf.tag != TKY_TAG_OBJ || !buf.obj || buf.obj->kind != TKY_OBJ_MUT_BUF) return tky_option_none();
    TkyBuf* b = (TkyBuf*)buf.obj;
    if (start < 0 || end < start || (uint64_t)end > (uint64_t)b->len) return tky_option_none();
    size_t slen = (size_t)((uint64_t)end - (uint64_t)start);
    TkyVal s = slen == 0 ? tky_str_new("", 0) : tky_str_new((const char*)(b->data + (size_t)start), slen);
    TkyVal opt = tky_option_some(s);
    tky_release(s);
    return opt;
}

TkyVal tky_mut_buf_slice_clamped(TkyVal buf, int64_t start, int64_t end) {
    return tky_mut_buf_slice(buf, start, end);
}

TkyVal tky_mut_buf_unsafe_slice(TkyVal buf, int64_t start, int64_t end) {
    if (buf.tag != TKY_TAG_OBJ || !buf.obj || buf.obj->kind != TKY_OBJ_MUT_BUF) {
        tky_bounds_trap("MutableBuffer", start, 0);
    }
    TkyBuf* b = (TkyBuf*)buf.obj;
    if (start < 0 || end < start || (uint64_t)end > (uint64_t)b->len) {
        tky_bounds_trap("MutableBuffer", start, (int64_t)b->len);
    }
    size_t slen = (size_t)((uint64_t)end - (uint64_t)start);
    if (slen == 0) return tky_str_new("", 0);
    return tky_str_new((const char*)(b->data + (size_t)start), slen);
}

int64_t tky_mut_buf_index_of_byte(TkyVal buf, int64_t byte_val, int64_t from) {
    if (buf.tag != TKY_TAG_OBJ || !buf.obj || buf.obj->kind != TKY_OBJ_MUT_BUF) return -1;
    return tky_mut_buf_index_of_byte_obj_inline(buf.obj, byte_val, from);
}

void tky_mut_buf_clear(TkyVal buf) {
    if (buf.tag != TKY_TAG_OBJ || !buf.obj || buf.obj->kind != TKY_OBJ_MUT_BUF) return;
    ((TkyBuf*)buf.obj)->len = 0;
}

TkyVal tky_mut_buf_to_string(TkyVal buf) {
    if (buf.tag != TKY_TAG_OBJ || !buf.obj || buf.obj->kind != TKY_OBJ_MUT_BUF) return tky_str_new("", 0);
    TkyBuf* b = (TkyBuf*)buf.obj;
    return tky_str_new((const char*)b->data, b->len);
}

TkyVal tky_mut_buf_from_string(TkyVal s) {
    TkyVal b = tky_mut_buf_with_capacity((int64_t)tky_str_len(s));
    tky_mut_buf_push_str(b, s);
    return b;
}

/* ---- Cranelift Pointer/Scalar ABI Wrappers for Collections ---- */

TkyStatus tky_cl_fs_write_buffer(const TkyVal* path, const TkyVal* buf, TkyOutcome* out) {
    return tky_fs_write_buffer(*path, *buf, out);
}

void tky_cl_fs_lstat(TkyVal* dst, const TkyVal* path) {
    tky_cl_store(dst, tky_fs_lstat(*path));
}

void tky_cl_fs_stat(TkyVal* dst, const TkyVal* path) {
    tky_cl_store(dst, tky_fs_stat(*path));
}

TkyStatus tky_cl_fs_list_dir_types(const TkyVal* path, TkyOutcome* out) {
    return tky_fs_list_dir_types(*path, out);
}

TkyStatus tky_cl_fs_list_dir_lstat(const TkyVal* path, TkyOutcome* out) {
    return tky_fs_list_dir_lstat(*path, out);
}

void tky_cl_mut_buf_push_str_slice(const TkyVal* buf, const TkyVal* s, int64_t start, int64_t end) {
    tky_mut_buf_push_str_slice(*buf, *s, start, end);
}

void tky_cl_mut_buf_push_int(const TkyVal* buf, int64_t n) {
    tky_mut_buf_push_int(*buf, n);
}

void tky_cl_mut_buf_from_raw(TkyVal* dst, const uint8_t* ptr, size_t len) {
    tky_cl_store(dst, tky_mut_buf_from_raw(ptr, len));
}

TkyStatus tky_cl_fs_read_bytes(const TkyVal* path, TkyOutcome* out) {
    return tky_fs_read_bytes(*path, out);
}

uint8_t tky_cl_fs_write_bytes(const TkyVal* path, const TkyVal* buf) {
    return tky_fs_write_bytes(*path, *buf) ? 1U : 0U;
}

uint8_t tky_cl_fs_append_bytes(const TkyVal* path, const TkyVal* buf) {
    return tky_fs_append_bytes(*path, *buf) ? 1U : 0U;
}

TkyStatus tky_cl_fs_remove_all(const TkyVal* path, TkyOutcome* out) {
    return tky_fs_remove_all(*path, out);
}

TkyStatus tky_cl_fs_readlink(const TkyVal* path, TkyOutcome* out) {
    return tky_fs_readlink(*path, out);
}

TkyStatus tky_cl_fs_chmod(const TkyVal* path, int64_t mode, TkyOutcome* out) {
    return tky_fs_chmod(*path, mode, out);
}

TkyStatus tky_cl_fs_mkdtemp(const TkyVal* prefix, TkyOutcome* out) {
    return tky_fs_mkdtemp(*prefix, out);
}

void tky_cl_env_entries(TkyVal* dst) {
    tky_cl_store(dst, tky_env_entries());
}

TkyStatus tky_cl_sys_random_bytes(int64_t count, TkyOutcome* out) {
    return tky_sys_random_bytes(count, out);
}

int64_t tky_cl_sys_umask(void) {
    return tky_sys_umask();
}

int64_t tky_cl_sys_uid(void) {
    return tky_sys_uid();
}

int32_t tky_cl_sys_exit(int64_t code) {
    return (int32_t)tky_sys_exit(code);
}

int64_t tky_cl_cow_reuses(void) {
    return tky_cow_reuses();
}

void tky_cl_array_empty(TkyVal* dst) { tky_cl_store(dst, tky_array_empty()); }
void tky_cl_array_from_list(TkyVal* dst, const TkyVal* list) { tky_cl_store(dst, tky_array_from_list(*list)); }
void tky_cl_array_to_list(TkyVal* dst, const TkyVal* arr) { tky_cl_store(dst, tky_array_to_list(*arr)); }
int64_t tky_cl_array_len(const TkyVal* arr) { return tky_array_len(*arr); }
void tky_cl_array_get(TkyVal* dst, const TkyVal* arr, int64_t idx) { tky_cl_store(dst, tky_array_get(*arr, idx)); }
void tky_cl_array_get_opt(TkyVal* dst, const TkyVal* arr, int64_t idx) { tky_cl_store(dst, tky_array_get_opt(*arr, idx)); }
void tky_cl_array_get_or(TkyVal* dst, const TkyVal* arr, int64_t idx, const TkyVal* def_val) { tky_cl_store(dst, tky_array_get_or(*arr, idx, *def_val)); }
void tky_cl_array_unsafe_get(TkyVal* dst, const TkyVal* arr, int64_t idx) { tky_cl_store(dst, tky_array_unsafe_get(*arr, idx)); }
void tky_cl_array_push(TkyVal* dst, const TkyVal* arr, const TkyVal* val) { tky_cl_store(dst, tky_array_push(*arr, *val)); }
void tky_cl_array_set(TkyVal* dst, const TkyVal* arr, int64_t idx, const TkyVal* val) { tky_cl_store(dst, tky_array_set(*arr, idx, *val)); }
void tky_cl_array_set_opt(TkyVal* dst, const TkyVal* arr, int64_t idx, const TkyVal* val) { tky_cl_store(dst, tky_array_set_opt(*arr, idx, *val)); }
void tky_cl_array_unsafe_set(TkyVal* dst, const TkyVal* arr, int64_t idx, const TkyVal* val) { tky_cl_store(dst, tky_array_unsafe_set(*arr, idx, *val)); }
void tky_cl_array_slice(TkyVal* dst, const TkyVal* arr, int64_t start, int64_t end) { tky_cl_store(dst, tky_array_slice(*arr, start, end)); }
void tky_cl_array_slice_opt(TkyVal* dst, const TkyVal* arr, int64_t start, int64_t end) { tky_cl_store(dst, tky_array_slice_opt(*arr, start, end)); }
void tky_cl_array_slice_clamped(TkyVal* dst, const TkyVal* arr, int64_t start, int64_t end) { tky_cl_store(dst, tky_array_slice_clamped(*arr, start, end)); }
void tky_cl_array_unsafe_slice(TkyVal* dst, const TkyVal* arr, int64_t start, int64_t end) { tky_cl_store(dst, tky_array_unsafe_slice(*arr, start, end)); }
void tky_cl_array_concat(TkyVal* dst, const TkyVal* a, const TkyVal* b) { tky_cl_store(dst, tky_array_concat(*a, *b)); }
void tky_cl_array_concat_chunks(TkyVal* dst, const TkyVal* chunks) { tky_cl_store(dst, tky_array_concat_chunks(*chunks)); }
TkyStatus tky_cl_array_map(TkyFiberCtx* ctx, const TkyEnv* env, const TkyVal* fn_val, const TkyVal* arr, TkyOutcome* out) {
    return tky_array_map(ctx, env, *fn_val, *arr, out);
}
TkyStatus tky_cl_array_fold(TkyFiberCtx* ctx, const TkyEnv* env, const TkyVal* fn_val, const TkyVal* init, const TkyVal* arr, TkyOutcome* out) {
    return tky_array_fold(ctx, env, *fn_val, *init, *arr, out);
}
TkyStatus tky_cl_array_filter(TkyFiberCtx* ctx, const TkyEnv* env, const TkyVal* fn_val, const TkyVal* arr, TkyOutcome* out) {
    return tky_array_filter(ctx, env, *fn_val, *arr, out);
}
TkyStatus tky_cl_array_tabulate(TkyFiberCtx* ctx, const TkyEnv* env, int64_t n, const TkyVal* fn_val, TkyOutcome* out) {
    return tky_array_tabulate(ctx, env, n, *fn_val, out);
}
TkyStatus tky_cl_array_map_with_index(TkyFiberCtx* ctx, const TkyEnv* env, const TkyVal* fn_val, const TkyVal* arr, TkyOutcome* out) {
    return tky_array_map_with_index(ctx, env, *fn_val, *arr, out);
}
TkyStatus tky_cl_array_parallel_fill(TkyFiberCtx* ctx, const TkyEnv* env, int64_t n, const TkyVal* fn_val, TkyOutcome* out) {
    return tky_array_parallel_fill(ctx, env, n, *fn_val, out);
}
TkyStatus tky_cl_array_parallel_map(TkyFiberCtx* ctx, const TkyEnv* env, const TkyVal* fn_val, const TkyVal* arr, TkyOutcome* out) {
    return tky_array_parallel_map(ctx, env, *fn_val, *arr, out);
}
TkyStatus tky_cl_array_parallel_map_with_index(TkyFiberCtx* ctx, const TkyEnv* env, const TkyVal* fn_val, const TkyVal* arr, TkyOutcome* out) {
    return tky_array_parallel_map_with_index(ctx, env, *fn_val, *arr, out);
}
TkyStatus tky_cl_array_parallel_fill_chunked(TkyFiberCtx* ctx, const TkyEnv* env, int64_t chunk_size, int64_t n, const TkyVal* fn_val, TkyOutcome* out) {
    return tky_array_parallel_fill_chunked(ctx, env, chunk_size, n, *fn_val, out);
}
TkyStatus tky_cl_array_parallel_map_chunked(TkyFiberCtx* ctx, const TkyEnv* env, int64_t chunk_size, const TkyVal* fn_val, const TkyVal* arr, TkyOutcome* out) {
    return tky_array_parallel_map_chunked(ctx, env, chunk_size, *fn_val, *arr, out);
}
TkyStatus tky_cl_array_parallel_map_with_index_chunked(TkyFiberCtx* ctx, const TkyEnv* env, int64_t chunk_size, const TkyVal* fn_val, const TkyVal* arr, TkyOutcome* out) {
    return tky_array_parallel_map_with_index_chunked(ctx, env, chunk_size, *fn_val, *arr, out);
}

void tky_cl_imap_empty(TkyVal* dst) { tky_cl_store(dst, tky_imap_empty()); }
int64_t tky_cl_imap_len(const TkyVal* map) { return tky_imap_len(*map); }
uint8_t tky_cl_imap_has(const TkyVal* map, const TkyVal* key) { return tky_imap_has(*map, *key) ? 1U : 0U; }
void tky_cl_imap_get_opt(TkyVal* dst, const TkyVal* map, const TkyVal* key) { tky_cl_store(dst, tky_imap_get_opt(*map, *key)); }
void tky_cl_imap_get_or(TkyVal* dst, const TkyVal* map, const TkyVal* key, const TkyVal* def_val) { tky_cl_store(dst, tky_imap_get_or(*map, *key, *def_val)); }
void tky_cl_imap_set(TkyVal* dst, const TkyVal* map, const TkyVal* key, const TkyVal* val) { tky_cl_store(dst, tky_imap_set(*map, *key, *val)); }
void tky_cl_imap_remove(TkyVal* dst, const TkyVal* map, const TkyVal* key) { tky_cl_store(dst, tky_imap_remove(*map, *key)); }
void tky_cl_imap_keys(TkyVal* dst, const TkyVal* map) { tky_cl_store(dst, tky_imap_keys(*map)); }
void tky_cl_imap_values(TkyVal* dst, const TkyVal* map) { tky_cl_store(dst, tky_imap_values(*map)); }
void tky_cl_imap_entries(TkyVal* dst, const TkyVal* map) { tky_cl_store(dst, tky_imap_entries(*map)); }
void tky_cl_imap_from_list(TkyVal* dst, const TkyVal* list) { tky_cl_store(dst, tky_imap_from_list(*list)); }
void tky_cl_imap_to_list(TkyVal* dst, const TkyVal* map) { tky_cl_store(dst, tky_imap_to_list(*map)); }

void tky_cl_set_empty(TkyVal* dst) { tky_cl_store(dst, tky_set_empty()); }
int64_t tky_cl_set_len(const TkyVal* set) { return tky_set_len(*set); }
uint8_t tky_cl_set_has(const TkyVal* set, const TkyVal* elem) { return tky_set_has(*set, *elem) ? 1U : 0U; }
void tky_cl_set_add(TkyVal* dst, const TkyVal* set, const TkyVal* elem) { tky_cl_store(dst, tky_set_add(*set, *elem)); }
void tky_cl_set_remove(TkyVal* dst, const TkyVal* set, const TkyVal* elem) { tky_cl_store(dst, tky_set_remove(*set, *elem)); }
void tky_cl_set_union(TkyVal* dst, const TkyVal* a, const TkyVal* b) { tky_cl_store(dst, tky_set_union(*a, *b)); }
void tky_cl_set_diff(TkyVal* dst, const TkyVal* a, const TkyVal* b) { tky_cl_store(dst, tky_set_diff(*a, *b)); }
void tky_cl_set_from_list(TkyVal* dst, const TkyVal* list) { tky_cl_store(dst, tky_set_from_list(*list)); }
void tky_cl_set_to_list(TkyVal* dst, const TkyVal* set) { tky_cl_store(dst, tky_set_to_list(*set)); }
void tky_cl_set_to_array(TkyVal* dst, const TkyVal* set) { tky_cl_store(dst, tky_set_to_array(*set)); }

void tky_cl_mut_array_new(TkyVal* dst) { tky_cl_store(dst, tky_mut_array_new()); }
void tky_cl_mut_array_with_capacity(TkyVal* dst, int64_t cap) { tky_cl_store(dst, tky_mut_array_with_capacity(cap)); }
int64_t tky_cl_mut_array_len(const TkyVal* arr) { return tky_mut_array_len(*arr); }
void tky_cl_mut_array_get(TkyVal* dst, const TkyVal* arr, int64_t idx) { tky_cl_store(dst, tky_mut_array_get(*arr, idx)); }
void tky_cl_mut_array_get_opt(TkyVal* dst, const TkyVal* arr, int64_t idx) { tky_cl_store(dst, tky_mut_array_get_opt(*arr, idx)); }
void tky_cl_mut_array_get_or(TkyVal* dst, const TkyVal* arr, int64_t idx, const TkyVal* def_val) { tky_cl_store(dst, tky_mut_array_get_or(*arr, idx, *def_val)); }
void tky_cl_mut_array_unsafe_get(TkyVal* dst, const TkyVal* arr, int64_t idx) { tky_cl_store(dst, tky_mut_array_unsafe_get(*arr, idx)); }
void tky_cl_mut_array_set(const TkyVal* arr, int64_t idx, const TkyVal* val) { tky_mut_array_set(*arr, idx, *val); }
void tky_cl_mut_array_set_opt(TkyVal* dst, const TkyVal* arr, int64_t idx, const TkyVal* val) { tky_cl_store(dst, tky_mut_array_set_opt(*arr, idx, *val)); }
void tky_cl_mut_array_unsafe_set(const TkyVal* arr, int64_t idx, const TkyVal* val) { tky_mut_array_unsafe_set(*arr, idx, *val); }
void tky_cl_mut_array_push(const TkyVal* arr, const TkyVal* val) { tky_mut_array_push(*arr, *val); }
void tky_cl_mut_array_pop(TkyVal* dst, const TkyVal* arr) { tky_cl_store(dst, tky_mut_array_pop(*arr)); }
void tky_cl_mut_array_clear(const TkyVal* arr) { tky_mut_array_clear(*arr); }
void tky_cl_mut_array_to_array(TkyVal* dst, const TkyVal* arr) { tky_cl_store(dst, tky_mut_array_to_array(*arr)); }
void tky_cl_mut_array_from_array(TkyVal* dst, const TkyVal* arr) { tky_cl_store(dst, tky_mut_array_from_array(*arr)); }
void tky_cl_mut_array_to_list(TkyVal* dst, const TkyVal* arr) { tky_cl_store(dst, tky_mut_array_to_list(*arr)); }
void tky_cl_mut_array_from_list(TkyVal* dst, const TkyVal* list) { tky_cl_store(dst, tky_mut_array_from_list(*list)); }

void tky_cl_mut_map_new(TkyVal* dst) { tky_cl_store(dst, tky_mut_map_new()); }
void tky_cl_mut_map_with_capacity(TkyVal* dst, int64_t cap) { tky_cl_store(dst, tky_mut_map_with_capacity(cap)); }
int64_t tky_cl_mut_map_len(const TkyVal* map) { return tky_mut_map_len(*map); }
uint8_t tky_cl_mut_map_has(const TkyVal* map, const TkyVal* key) { return tky_mut_map_has(*map, *key) ? 1U : 0U; }
void tky_cl_mut_map_get_opt(TkyVal* dst, const TkyVal* map, const TkyVal* key) { tky_cl_store(dst, tky_mut_map_get_opt(*map, *key)); }
void tky_cl_mut_map_get_or(TkyVal* dst, const TkyVal* map, const TkyVal* key, const TkyVal* def_val) { tky_cl_store(dst, tky_mut_map_get_or(*map, *key, *def_val)); }
void tky_cl_mut_map_set(const TkyVal* map, const TkyVal* key, const TkyVal* val) { tky_mut_map_set(*map, *key, *val); }
void tky_cl_mut_map_remove(const TkyVal* map, const TkyVal* key) { tky_mut_map_remove(*map, *key); }
void tky_cl_mut_map_clear(const TkyVal* map) { tky_mut_map_clear(*map); }
void tky_cl_mut_map_keys(TkyVal* dst, const TkyVal* map) { tky_cl_store(dst, tky_mut_map_keys(*map)); }
void tky_cl_mut_map_values(TkyVal* dst, const TkyVal* map) { tky_cl_store(dst, tky_mut_map_values(*map)); }
void tky_cl_mut_map_to_map(TkyVal* dst, const TkyVal* map) { tky_cl_store(dst, tky_mut_map_to_map(*map)); }
void tky_cl_mut_map_from_map(TkyVal* dst, const TkyVal* map) { tky_cl_store(dst, tky_mut_map_from_map(*map)); }

void tky_cl_mut_set_new(TkyVal* dst) { tky_cl_store(dst, tky_mut_set_new()); }
void tky_cl_mut_set_with_capacity(TkyVal* dst, int64_t cap) { tky_cl_store(dst, tky_mut_set_with_capacity(cap)); }
int64_t tky_cl_mut_set_len(const TkyVal* set) { return tky_mut_set_len(*set); }
uint8_t tky_cl_mut_set_has(const TkyVal* set, const TkyVal* elem) { return tky_mut_set_has(*set, *elem) ? 1U : 0U; }
void tky_cl_mut_set_add(const TkyVal* set, const TkyVal* elem) { tky_mut_set_add(*set, *elem); }
void tky_cl_mut_set_remove(const TkyVal* set, const TkyVal* elem) { tky_mut_set_remove(*set, *elem); }
void tky_cl_mut_set_clear(const TkyVal* set) { tky_mut_set_clear(*set); }
void tky_cl_mut_set_to_set(TkyVal* dst, const TkyVal* set) { tky_cl_store(dst, tky_mut_set_to_set(*set)); }
void tky_cl_mut_set_from_set(TkyVal* dst, const TkyVal* set) { tky_cl_store(dst, tky_mut_set_from_set(*set)); }
void tky_cl_mut_set_to_list(TkyVal* dst, const TkyVal* set) { tky_cl_store(dst, tky_mut_set_to_list(*set)); }

void tky_cl_mut_buf_new(TkyVal* dst) { tky_cl_store(dst, tky_mut_buf_new()); }
void tky_cl_mut_buf_with_capacity(TkyVal* dst, int64_t cap) { tky_cl_store(dst, tky_mut_buf_with_capacity(cap)); }
int64_t tky_cl_mut_buf_len(const TkyVal* buf) { return tky_mut_buf_len(*buf); }
int64_t tky_cl_mut_buf_byte_at(const TkyVal* buf, int64_t idx) { return tky_mut_buf_byte_at(*buf, idx); }
void tky_cl_mut_buf_byte_at_opt(TkyVal* dst, const TkyVal* buf, int64_t idx) { tky_cl_store(dst, tky_mut_buf_byte_at_opt(*buf, idx)); }
int64_t tky_cl_mut_buf_byte_at_or(const TkyVal* buf, int64_t idx, int64_t def_val) { return tky_mut_buf_byte_at_or_inline(*buf, idx, def_val); }
int64_t tky_cl_mut_buf_unsafe_byte_at(const TkyVal* buf, int64_t idx) { return tky_mut_buf_unsafe_byte_at_inline(*buf, idx); }
void tky_cl_mut_buf_set_byte(const TkyVal* buf, int64_t idx, int64_t val) { tky_mut_buf_set_byte(*buf, idx, val); }
void tky_cl_mut_buf_set_byte_opt(TkyVal* dst, const TkyVal* buf, int64_t idx, int64_t val) { tky_cl_store(dst, tky_mut_buf_set_byte_opt(*buf, idx, val)); }
void tky_cl_mut_buf_unsafe_set_byte(const TkyVal* buf, int64_t idx, int64_t val) { tky_mut_buf_unsafe_set_byte_inline(*buf, idx, val); }
void tky_cl_mut_buf_push_byte(const TkyVal* buf, int64_t b) { tky_mut_buf_push_byte(*buf, b); }
void tky_cl_mut_buf_push_str(const TkyVal* buf, const TkyVal* s) { tky_mut_buf_push_str(*buf, *s); }
void tky_cl_mut_buf_slice(TkyVal* dst, const TkyVal* buf, int64_t start, int64_t end) { tky_cl_store(dst, tky_mut_buf_slice(*buf, start, end)); }
void tky_cl_mut_buf_slice_opt(TkyVal* dst, const TkyVal* buf, int64_t start, int64_t end) { tky_cl_store(dst, tky_mut_buf_slice_opt(*buf, start, end)); }
void tky_cl_mut_buf_slice_clamped(TkyVal* dst, const TkyVal* buf, int64_t start, int64_t end) { tky_cl_store(dst, tky_mut_buf_slice_clamped(*buf, start, end)); }
void tky_cl_mut_buf_unsafe_slice(TkyVal* dst, const TkyVal* buf, int64_t start, int64_t end) { tky_cl_store(dst, tky_mut_buf_unsafe_slice(*buf, start, end)); }
int64_t tky_cl_mut_buf_index_of_byte(const TkyVal* buf, int64_t byte_val, int64_t from) { return tky_mut_buf_index_of_byte(*buf, byte_val, from); }
int64_t tky_cl_mut_buf_index_of_byte_obj(const TkyObjHeader* obj, int64_t byte_val, int64_t from) { return tky_mut_buf_index_of_byte_obj_inline(obj, byte_val, from); }
void tky_cl_mut_buf_clear(const TkyVal* buf) { tky_mut_buf_clear(*buf); }
void tky_cl_mut_buf_to_string(TkyVal* dst, const TkyVal* buf) { tky_cl_store(dst, tky_mut_buf_to_string(*buf)); }
void tky_cl_mut_buf_from_string(TkyVal* dst, const TkyVal* s) { tky_cl_store(dst, tky_mut_buf_from_string(*s)); }

/* ---- SIMD Alignment, Overlap, and Buffer Helpers (ABI-Additive) ---- */

bool tky_ptr_is_aligned(const void* ptr, size_t align) {
    if (align == 0 || (align & (align - 1)) != 0) return false;
    return ((uintptr_t)ptr & (align - 1)) == 0;
}

bool tky_ranges_overlap(const void* ptr_a, size_t len_a, const void* ptr_b, size_t len_b) {
    if (len_a == 0 || len_b == 0 || ptr_a == NULL || ptr_b == NULL) return false;
    uintptr_t a = (uintptr_t)ptr_a;
    uintptr_t b = (uintptr_t)ptr_b;
    return a <= b ? (b - a) < (uintptr_t)len_a : (a - b) < (uintptr_t)len_b;
}

bool tky_slab_is_aligned64(TkyVal slab) {
    if (slab.tag != TKY_TAG_OBJ || !slab.obj || slab.obj->kind != TKY_OBJ_SLAB) return false;
    TkySlab* s = (TkySlab*)slab.obj;
    return tky_ptr_is_aligned(s->data, TKY_SIMD_ALIGN);
}

bool tky_mut_buf_is_aligned64(TkyVal buf) {
    if (buf.tag != TKY_TAG_OBJ || !buf.obj || buf.obj->kind != TKY_OBJ_MUT_BUF) return false;
    TkyBuf* b = (TkyBuf*)buf.obj;
    if (b->data == NULL && b->len == 0) return true;
    return tky_ptr_is_aligned(b->data, TKY_SIMD_ALIGN);
}

TkyVal tky_slab_alloc_bytes(int64_t byte_len) {
    uint64_t n = byte_len > 0 ? (uint64_t)byte_len : 0;
    TkySlab* slab = tky_slab_alloc_raw(n, 1, (size_t)n);
    return tky_obj(&slab->hdr);
}

TkyVal tky_slab_alloc_i64(int64_t len) {
    uint64_t n = len > 0 ? (uint64_t)len : 0;
    if (n > (uint64_t)(SIZE_MAX - 64U - sizeof(TkySlab)) / sizeof(int64_t)) {
        fprintf(stderr, "tky_rt: IBSL Slab i64 length overflow\n");
        abort();
    }
    TkySlab* slab = tky_slab_alloc_raw(n, sizeof(int64_t), sizeof(int64_t) * (size_t)n);
    return tky_obj(&slab->hdr);
}

uint8_t* tky_slab_bytes_ptr(TkyVal slab) {
    if (slab.tag != TKY_TAG_OBJ || !slab.obj || slab.obj->kind != TKY_OBJ_SLAB) return NULL;
    return (uint8_t*)((TkySlab*)slab.obj)->data;
}

int64_t tky_slab_byte_len(TkyVal slab) {
    if (slab.tag != TKY_TAG_OBJ || !slab.obj || slab.obj->kind != TKY_OBJ_SLAB) return 0;
    TkySlab* s = (TkySlab*)slab.obj;
    return (int64_t)(s->len * s->elem_size);
}

uint8_t* tky_mut_buf_bytes_ptr(TkyVal buf) {
    if (buf.tag != TKY_TAG_OBJ || !buf.obj || buf.obj->kind != TKY_OBJ_MUT_BUF) return NULL;
    return ((TkyBuf*)buf.obj)->data;
}

void tky_mut_buf_resize_zero(TkyVal buf, int64_t new_len) {
    if (buf.tag != TKY_TAG_OBJ || !buf.obj || buf.obj->kind != TKY_OBJ_MUT_BUF) return;
    TkyBuf* b = (TkyBuf*)buf.obj;
    size_t target = new_len > 0 ? (size_t)new_len : 0;
    if (target > b->len) {
        tky_buf_reserve(b, target - b->len);
        memset(b->data + b->len, 0, target - b->len);
    }
    b->len = target;
}

TkyStatus tky_simd_bounds_error(TkyOutcome* out, int64_t byte_offset, int64_t access_bytes, int64_t buf_bytes) {
    char msg_buf[160];
    snprintf(
        msg_buf,
        sizeof(msg_buf),
        "simd bounds error: offset %" PRId64 " with width %" PRId64 " exceeds buffer length %" PRId64,
        byte_offset,
        access_bytes,
        buf_bytes
    );
    TkyVal msg = tky_str_from_cstr(msg_buf);
    out->value = tky_box_new(TKY_OBJ_ERROR, TKY_BUILTIN_SIMD_BOUNDS_ERROR_TAG, 1, &msg);
    tky_release(msg);
    return TKY_DONE_ERR;
}

uint8_t tky_cl_ranges_overlap(const void* ptr_a, int64_t len_a, const void* ptr_b, int64_t len_b) {
    size_t la = len_a > 0 ? (size_t)len_a : 0;
    size_t lb = len_b > 0 ? (size_t)len_b : 0;
    return tky_ranges_overlap(ptr_a, la, ptr_b, lb) ? 1U : 0U;
}

void tky_cl_slab_alloc_bytes(TkyVal* dst, int64_t byte_len) {
    tky_cl_store(dst, tky_slab_alloc_bytes(byte_len));
}

void tky_cl_slab_alloc_i64(TkyVal* dst, int64_t len) {
    tky_cl_store(dst, tky_slab_alloc_i64(len));
}

uint8_t* tky_cl_slab_bytes_ptr(const TkyVal* slab) {
    return tky_slab_bytes_ptr(*slab);
}

int64_t tky_cl_slab_byte_len(const TkyVal* slab) {
    return tky_slab_byte_len(*slab);
}

uint8_t tky_cl_slab_is_aligned64(const TkyVal* slab) {
    return tky_slab_is_aligned64(*slab) ? 1U : 0U;
}

uint8_t* tky_cl_mut_buf_bytes_ptr(const TkyVal* buf) {
    return tky_mut_buf_bytes_ptr(*buf);
}

int64_t tky_cl_mut_buf_byte_len(const TkyVal* buf) {
    return tky_mut_buf_len(*buf);
}

void tky_cl_mut_buf_resize_zero(const TkyVal* buf, int64_t new_len) {
    tky_mut_buf_resize_zero(*buf, new_len);
}

uint8_t tky_cl_mut_buf_is_aligned64(const TkyVal* buf) {
    return tky_mut_buf_is_aligned64(*buf) ? 1U : 0U;
}

TkyStatus tky_cl_simd_bounds_error(TkyOutcome* out, int64_t byte_offset, int64_t access_bytes, int64_t buf_bytes) {
    return tky_simd_bounds_error(out, byte_offset, access_bytes, buf_bytes);
}

static uint16_t tky_simd_elem_size(uint8_t elem) {
    switch (elem) {
        case TKY_SIMD_I8:
        case TKY_SIMD_U8: return 1U;
        case TKY_SIMD_I16:
        case TKY_SIMD_U16: return 2U;
        case TKY_SIMD_I32:
        case TKY_SIMD_U32:
        case TKY_SIMD_F32: return 4U;
        default: return 8U;
    }
}

TkyVal tky_simd_box(uint8_t elem, uint16_t lanes, const void* data, uint16_t byte_len) {
    size_t total = 64U + 32U + (size_t)byte_len;
    void* raw = NULL;
    if (posix_memalign(&raw, 64, total) != 0 || !raw) {
        fprintf(stderr, "tky_rt: failed to allocate SIMD object\n");
        abort();
    }
    memset(raw, 0, total);
    TkyObjMeta* meta = (TkyObjMeta*)((uint8_t*)raw + 64U - sizeof(TkyObjMeta));
    meta->shared = 0U;
    meta->pool_class = 0U;
    meta->base_offset = 64U;
    TkyObjHeader* hdr = (TkyObjHeader*)((uint8_t*)raw + 64U);
    hdr->rc_local = 1U;
    hdr->kind = TKY_OBJ_SIMD;
    hdr->tag = ((uint32_t)elem << 16) | (uint32_t)lanes;
    hdr->drop_fn = NULL;
    uint8_t* meta_bytes = (uint8_t*)hdr + 24U;
    meta_bytes[0] = elem;
    memcpy(meta_bytes + 2U, &lanes, 2);
    memcpy(meta_bytes + 4U, &byte_len, 2);
    if (data != NULL && byte_len > 0U) {
        memcpy((uint8_t*)hdr + 32U, data, byte_len);
    }
    tky_tls_add_live(1);
    return tky_obj(hdr);
}

const uint8_t* tky_simd_unbox_ptr(TkyVal v, uint8_t elem, uint16_t lanes, uint16_t byte_len) {
    if (v.tag != TKY_TAG_OBJ || !v.obj || v.obj->kind != TKY_OBJ_SIMD) {
        fprintf(stderr, "tky_rt: expected boxed Simd object (tag=%u)\n", v.tag);
        abort();
    }
    const uint8_t* meta_bytes = (const uint8_t*)v.obj + 24U;
    uint16_t got_lanes = 0, got_len = 0;
    memcpy(&got_lanes, meta_bytes + 2U, 2);
    memcpy(&got_len, meta_bytes + 4U, 2);
    if (meta_bytes[0] != elem || got_lanes != lanes || got_len != byte_len) {
        fprintf(stderr, "tky_rt: Simd shape mismatch (expected %u/%u/%u, got %u/%u/%u)\n",
                elem, lanes, byte_len, meta_bytes[0], got_lanes, got_len);
        abort();
    }
    return (const uint8_t*)v.obj + 32U;
}

static void tky_simd_write_lane_from_val(uint8_t* out_bytes, uint8_t elem, uint16_t lane, TkyVal v) {
    switch (elem) {
        case TKY_SIMD_I8: {
            int8_t x = (int8_t)v.i64;
            memcpy(out_bytes + (size_t)lane, &x, 1);
            break;
        }
        case TKY_SIMD_U8: {
            uint8_t x = (uint8_t)(v.tag == TKY_TAG_UINT ? v.u64 : (uint64_t)v.i64);
            memcpy(out_bytes + (size_t)lane, &x, 1);
            break;
        }
        case TKY_SIMD_I16: {
            int16_t x = (int16_t)v.i64;
            memcpy(out_bytes + (size_t)lane * 2U, &x, 2);
            break;
        }
        case TKY_SIMD_U16: {
            uint16_t x = (uint16_t)(v.tag == TKY_TAG_UINT ? v.u64 : (uint64_t)v.i64);
            memcpy(out_bytes + (size_t)lane * 2U, &x, 2);
            break;
        }
        case TKY_SIMD_I32: {
            int32_t x = (int32_t)v.i64;
            memcpy(out_bytes + (size_t)lane * 4U, &x, 4);
            break;
        }
        case TKY_SIMD_U32: {
            uint32_t x = (uint32_t)(v.tag == TKY_TAG_UINT ? v.u64 : (uint64_t)v.i64);
            memcpy(out_bytes + (size_t)lane * 4U, &x, 4);
            break;
        }
        case TKY_SIMD_I64: {
            int64_t x = v.i64;
            memcpy(out_bytes + (size_t)lane * 8U, &x, 8);
            break;
        }
        case TKY_SIMD_U64: {
            uint64_t x = (v.tag == TKY_TAG_UINT ? v.u64 : (uint64_t)v.i64);
            memcpy(out_bytes + (size_t)lane * 8U, &x, 8);
            break;
        }
        case TKY_SIMD_F32: {
            float x = (v.tag == TKY_TAG_F32) ? v.f32 : (v.tag == TKY_TAG_F64 ? (float)v.f64 : (float)v.i64);
            memcpy(out_bytes + (size_t)lane * 4U, &x, 4);
            break;
        }
        default: {
            double x = (v.tag == TKY_TAG_F64) ? v.f64 : (v.tag == TKY_TAG_F32 ? (double)v.f32 : (double)v.i64);
            memcpy(out_bytes + (size_t)lane * 8U, &x, 8);
            break;
        }
    }
}

static TkyVal tky_simd_read_lane_to_val(const uint8_t* in_bytes, uint8_t elem, uint16_t lane) {
    switch (elem) {
        case TKY_SIMD_I8: {
            int8_t x = 0;
            memcpy(&x, in_bytes + (size_t)lane, 1);
            return tky_int((int64_t)x);
        }
        case TKY_SIMD_U8: {
            uint8_t x = 0;
            memcpy(&x, in_bytes + (size_t)lane, 1);
            return tky_uint((uint64_t)x);
        }
        case TKY_SIMD_I16: {
            int16_t x = 0;
            memcpy(&x, in_bytes + (size_t)lane * 2U, 2);
            return tky_int((int64_t)x);
        }
        case TKY_SIMD_U16: {
            uint16_t x = 0;
            memcpy(&x, in_bytes + (size_t)lane * 2U, 2);
            return tky_uint((uint64_t)x);
        }
        case TKY_SIMD_I32: {
            int32_t x = 0;
            memcpy(&x, in_bytes + (size_t)lane * 4U, 4);
            return tky_int((int64_t)x);
        }
        case TKY_SIMD_U32: {
            uint32_t x = 0;
            memcpy(&x, in_bytes + (size_t)lane * 4U, 4);
            return tky_uint((uint64_t)x);
        }
        case TKY_SIMD_I64: {
            int64_t x = 0;
            memcpy(&x, in_bytes + (size_t)lane * 8U, 8);
            return tky_int(x);
        }
        case TKY_SIMD_U64: {
            uint64_t x = 0;
            memcpy(&x, in_bytes + (size_t)lane * 8U, 8);
            return tky_uint(x);
        }
        case TKY_SIMD_F32: {
            float x = 0.0f;
            memcpy(&x, in_bytes + (size_t)lane * 4U, 4);
            return tky_f32(x);
        }
        default: {
            double x = 0.0;
            memcpy(&x, in_bytes + (size_t)lane * 8U, 8);
            return tky_f64(x);
        }
    }
}

void tky_simd_from_array(TkyVal arr, uint8_t elem, uint16_t lanes, void* out_bytes) {
    size_t byte_len = (size_t)tky_simd_elem_size(elem) * (size_t)lanes;
    memset(out_bytes, 0, byte_len);
    if (arr.tag != TKY_TAG_OBJ || !arr.obj || arr.obj->kind != TKY_OBJ_ARRAY) {
        fprintf(stderr, "tky_rt: simd.fromArray expects Array\n");
        abort();
    }
    TkyVec* v = (TkyVec*)arr.obj;
    if (v->len < (size_t)lanes) {
        fprintf(stderr, "tky_rt: simd.fromArray expected at least %u elements, got %zu\n", lanes, v->len);
        abort();
    }
    for (uint16_t i = 0; i < lanes; i++) {
        tky_simd_write_lane_from_val((uint8_t*)out_bytes, elem, i, v->data[i]);
    }
}

void tky_simd_from_list(TkyVal list, uint8_t elem, uint16_t lanes, void* out_bytes) {
    size_t byte_len = (size_t)tky_simd_elem_size(elem) * (size_t)lanes;
    memset(out_bytes, 0, byte_len);
    uint32_t n = tky_box_len(list);
    if (n < (uint32_t)lanes) {
        fprintf(stderr, "tky_rt: simd.fromList expected at least %u elements, got %u\n", lanes, n);
        abort();
    }
    for (uint16_t i = 0; i < lanes; i++) {
        TkyVal ev = tky_box_get(list, i);
        tky_simd_write_lane_from_val((uint8_t*)out_bytes, elem, i, ev);
        tky_release(ev);
    }
}

TkyVal tky_simd_to_array(const void* in_bytes, uint8_t elem, uint16_t lanes) {
    TkyVec* v = (TkyVec*)tky_alloc_obj(sizeof(TkyVec), TKY_OBJ_ARRAY, 0, tky_vec_drop);
    v->len = (size_t)lanes;
    v->cap = (size_t)lanes;
    v->data = (lanes > 0U) ? (TkyVal*)malloc(sizeof(TkyVal) * (size_t)lanes) : NULL;
    for (uint16_t i = 0; i < lanes; i++) {
        v->data[i] = tky_simd_read_lane_to_val((const uint8_t*)in_bytes, elem, i);
    }
    return tky_obj(&v->hdr);
}

void tky_simd_check_bounds(int64_t byte_off, int64_t width, int64_t total_bytes, bool aligned) {
    int64_t align_req = width <= 64 ? width : 64;
    if (byte_off < 0 || width < 0 || byte_off > total_bytes - width) {
        fprintf(stderr, "tky_rt: simd access out of bounds (off=%" PRId64 ", width=%" PRId64 ", len=%" PRId64 ")\n",
                byte_off, width, total_bytes);
        abort();
    }
    if (aligned && align_req > 0 && (byte_off % align_req) != 0) {
        fprintf(stderr, "tky_rt: simd aligned access requires %" PRId64 "-byte alignment, got %" PRId64 "\n",
                align_req, byte_off);
        abort();
    }
}

TkyVal tky_simd_store_slab(TkyVal slab, int64_t byte_off, const void* in_bytes, uint16_t byte_len, bool aligned) {
    if (slab.tag != TKY_TAG_OBJ || !slab.obj || slab.obj->kind != TKY_OBJ_SLAB) {
        fprintf(stderr, "tky_rt: simd.storeSlab expects Slab\n");
        abort();
    }
    TkySlab* src = (TkySlab*)slab.obj;
    size_t total_bytes = src->len * src->elem_size;
    tky_simd_check_bounds(byte_off, (int64_t)byte_len, (int64_t)total_bytes, aligned);
    if (tky_is_unique(slab)) {
        memcpy((uint8_t*)src->data + (size_t)byte_off, in_bytes, byte_len);
        return tky_retain(slab);
    }
    TkySlab* dst = tky_slab_alloc_raw(src->len, src->elem_size, total_bytes);
    if (total_bytes > 0U) {
        memcpy(dst->data, src->data, total_bytes);
    }
    memcpy((uint8_t*)dst->data + (size_t)byte_off, in_bytes, byte_len);
    return tky_obj(&dst->hdr);
}

int64_t tky_val_hash_i64(TkyVal v) {
    return (int64_t)(uint64_t)tky_val_hash(v);
}

void tky_cl_simd_box(TkyVal* dst, uint32_t elem, uint32_t lanes, const uint8_t* data, uint32_t byte_len) {
    tky_cl_store(dst, tky_simd_box((uint8_t)elem, (uint16_t)lanes, data, (uint16_t)byte_len));
}

const uint8_t* tky_cl_simd_unbox_ptr(const TkyVal* v, uint32_t elem, uint32_t lanes, uint32_t byte_len) {
    return tky_simd_unbox_ptr(*v, (uint8_t)elem, (uint16_t)lanes, (uint16_t)byte_len);
}

void tky_cl_simd_from_array(const TkyVal* arr, uint32_t elem, uint32_t lanes, uint8_t* out_bytes) {
    tky_simd_from_array(*arr, (uint8_t)elem, (uint16_t)lanes, out_bytes);
}

void tky_cl_simd_from_list(const TkyVal* list, uint32_t elem, uint32_t lanes, uint8_t* out_bytes) {
    tky_simd_from_list(*list, (uint8_t)elem, (uint16_t)lanes, out_bytes);
}

void tky_cl_simd_to_array(TkyVal* dst, const uint8_t* in_bytes, uint32_t elem, uint32_t lanes) {
    tky_cl_store(dst, tky_simd_to_array(in_bytes, (uint8_t)elem, (uint16_t)lanes));
}

void tky_cl_simd_store_slab(TkyVal* dst, const TkyVal* slab, int64_t byte_off, const uint8_t* in_bytes, uint32_t byte_len, uint8_t aligned) {
    tky_cl_store(dst, tky_simd_store_slab(*slab, byte_off, in_bytes, (uint16_t)byte_len, aligned != 0U));
}

void tky_cl_simd_check_bounds(int64_t byte_off, int64_t width, int64_t total_bytes, uint8_t aligned) {
    tky_simd_check_bounds(byte_off, width, total_bytes, aligned != 0U);
}

int64_t tky_cl_val_hash(const TkyVal* v) {
    return tky_val_hash_i64(*v);
}

void tky_promote_shared_val(TkyVal v) {
    if (v.tag == TKY_TAG_OBJ && v.obj != NULL) {
        tky_promote_shared_obj(v.obj);
    }
}

void tky_promote_shared_obj(TkyObjHeader* obj) {
    if (!obj) return;
    TkyObjMeta* meta = tky_obj_meta(obj);
    if (__builtin_expect(meta->shared != 0U, 1)) {
        return;
    }
    uint64_t cur_rc = obj->rc_local;
    meta->shared = 1U;
    atomic_store_explicit(&obj->rc, cur_rc, memory_order_relaxed);

    switch (obj->kind) {
        case TKY_OBJ_RECORD:
        case TKY_OBJ_ADT:
        case TKY_OBJ_TUPLE:
        case TKY_OBJ_LIST:
        case TKY_OBJ_ERROR: {
            TkyBox* b = (TkyBox*)obj;
            for (uint32_t i = 0; i < b->len; i++) {
                tky_promote_shared_val(b->fields[i]);
            }
            break;
        }
        case TKY_OBJ_CLOSURE: {
            TkyClosure* c = (TkyClosure*)obj;
            for (uint32_t i = 0; i < c->ncaptures; i++) {
                tky_promote_shared_val(c->captures[i]);
            }
            break;
        }
        case TKY_OBJ_LAYER: {
            TkyLayer* l = (TkyLayer*)obj;
            for (uint32_t i = 0; i < l->count; i++) {
                tky_promote_shared_val(l->entries[i].vtable);
                tky_promote_shared_val(l->entries[i].build_fn);
                tky_promote_shared_val(l->entries[i].release_fn);
                tky_promote_shared_val(l->entries[i].make_fn);
            }
            break;
        }
        case TKY_OBJ_ARRAY:
        case TKY_OBJ_MUT_ARRAY: {
            TkyVec* v = (TkyVec*)obj;
            for (size_t i = 0; i < v->len; i++) {
                tky_promote_shared_val(v->data[i]);
            }
            break;
        }
        case TKY_OBJ_IMAP:
        case TKY_OBJ_SET:
        case TKY_OBJ_MUT_MAP:
        case TKY_OBJ_MUT_SET: {
            TkyMap* m = (TkyMap*)obj;
            for (size_t i = 0; i < m->cap; i++) {
                if (m->slots[i].state == 1) {
                    tky_promote_shared_val(m->slots[i].key);
                    tky_promote_shared_val(m->slots[i].val);
                }
            }
            break;
        }
        case TKY_OBJ_DEFERRED: {
            TkyDeferred* d = (TkyDeferred*)obj;
            pthread_mutex_lock(&d->mu);
            if (d->completed) {
                tky_promote_shared_val(d->value);
            }
            pthread_mutex_unlock(&d->mu);
            break;
        }
        case TKY_OBJ_QUEUE: {
            TkyQueue* q = (TkyQueue*)obj;
            pthread_mutex_lock(&q->mu);
            for (size_t i = 0; i < q->len; i++) {
                tky_promote_shared_val(q->items[(q->head + i) % q->buf_cap]);
            }
            pthread_mutex_unlock(&q->mu);
            break;
        }
        default:
            break;
    }
}

/* ---- Atomic Cache, Content-Digest & Prune Primitives (Pure POSIX) ---- */

static _Thread_local char tl_cache_path_buf[4096];
static _Thread_local char tl_cache_sig_buf[160];
static _Thread_local char tl_cache_stats_buf[96];

static uint32_t tky_rotr32(uint32_t x, uint32_t n) {
    return (x >> n) | (x << (32U - n));
}

typedef struct {
    uint32_t state[8];
    uint64_t bitlen;
    uint8_t data[64];
    size_t datalen;
} TkySha256Ctx;

static const uint32_t k_sha256_k[64] = {
    0x428a2f98U,0x71374491U,0xb5c0fbcfU,0xe9b5dba5U,0x3956c25bU,0x59f111f1U,0x923f82a4U,0xab1c5ed5U,
    0xd807aa98U,0x12835b01U,0x243185beU,0x550c7dc3U,0x72be5d74U,0x80deb1feU,0x9bdc06a7U,0xc19bf174U,
    0xe49b69c1U,0xefbe4786U,0x0fc19dc6U,0x240ca1ccU,0x2de92c6fU,0x4a7484aaU,0x5cb0a9dcU,0x76f988daU,
    0x983e5152U,0xa831c66dU,0xb00327c8U,0xbf597fc7U,0xc6e00bf3U,0xd5a79147U,0x06ca6351U,0x14292967U,
    0x27b70a85U,0x2e1b2138U,0x4d2c6dfcU,0x53380d13U,0x650a7354U,0x766a0abbU,0x81c2c92eU,0x92722c85U,
    0xa2bfe8a1U,0xa81a664bU,0xc24b8b70U,0xc76c51a3U,0xd192e819U,0xd6990624U,0xf40e3585U,0x106aa070U,
    0x19a4c116U,0x1e376c08U,0x2748774cU,0x34b0bcb5U,0x391c0cb3U,0x4ed8aa4aU,0x5b9cca4fU,0x682e6ff3U,
    0x748f82eeU,0x78a5636fU,0x84c87814U,0x8cc70208U,0x90befffaU,0xa4506cebU,0xbef9a3f7U,0xc67178f2U
};

static void tky_sha256_init(TkySha256Ctx* ctx) {
    ctx->datalen = 0;
    ctx->bitlen = 0;
    ctx->state[0] = 0x6a09e667U;
    ctx->state[1] = 0xbb67ae85U;
    ctx->state[2] = 0x3c6ef372U;
    ctx->state[3] = 0xa54ff53aU;
    ctx->state[4] = 0x510e527fU;
    ctx->state[5] = 0x9b05688cU;
    ctx->state[6] = 0x1f83d9abU;
    ctx->state[7] = 0x5be0cd19U;
}

static void tky_sha256_transform(TkySha256Ctx* ctx, const uint8_t data[64]) {
    uint32_t m[64];
    for (size_t i = 0, j = 0; i < 16; i++, j += 4) {
        m[i] = ((uint32_t)data[j] << 24) | ((uint32_t)data[j + 1] << 16) |
               ((uint32_t)data[j + 2] << 8) | ((uint32_t)data[j + 3]);
    }
    for (size_t i = 16; i < 64; i++) {
        uint32_t s0 = tky_rotr32(m[i - 15], 7U) ^ tky_rotr32(m[i - 15], 18U) ^ (m[i - 15] >> 3);
        uint32_t s1 = tky_rotr32(m[i - 2], 17U) ^ tky_rotr32(m[i - 2], 19U) ^ (m[i - 2] >> 10);
        m[i] = m[i - 16] + s0 + m[i - 7] + s1;
    }
    uint32_t a = ctx->state[0], b = ctx->state[1], c = ctx->state[2], d = ctx->state[3];
    uint32_t e = ctx->state[4], f = ctx->state[5], g = ctx->state[6], h = ctx->state[7];
    for (size_t i = 0; i < 64; i++) {
        uint32_t S1 = tky_rotr32(e, 6U) ^ tky_rotr32(e, 11U) ^ tky_rotr32(e, 25U);
        uint32_t ch = (e & f) ^ ((~e) & g);
        uint32_t t1 = h + S1 + ch + k_sha256_k[i] + m[i];
        uint32_t S0 = tky_rotr32(a, 2U) ^ tky_rotr32(a, 13U) ^ tky_rotr32(a, 22U);
        uint32_t maj = (a & b) ^ (a & c) ^ (b & c);
        uint32_t t2 = S0 + maj;
        h = g; g = f; f = e; e = d + t1;
        d = c; c = b; b = a; a = t1 + t2;
    }
    ctx->state[0] += a; ctx->state[1] += b; ctx->state[2] += c; ctx->state[3] += d;
    ctx->state[4] += e; ctx->state[5] += f; ctx->state[6] += g; ctx->state[7] += h;
}

static void tky_sha256_update(TkySha256Ctx* ctx, const uint8_t* data, size_t len) {
    for (size_t i = 0; i < len; i++) {
        ctx->data[ctx->datalen++] = data[i];
        if (ctx->datalen == 64U) {
            tky_sha256_transform(ctx, ctx->data);
            ctx->bitlen += 512U;
            ctx->datalen = 0;
        }
    }
}

static void tky_sha256_final_hex(TkySha256Ctx* ctx, char out_hex[65]) {
    size_t i = ctx->datalen;
    ctx->data[i++] = 0x80U;
    if (i > 56U) {
        while (i < 64U) ctx->data[i++] = 0x00U;
        tky_sha256_transform(ctx, ctx->data);
        i = 0;
    }
    while (i < 56U) ctx->data[i++] = 0x00U;
    ctx->bitlen += (uint64_t)ctx->datalen * 8U;
    for (int shift = 56, idx = 56; shift >= 0; shift -= 8, idx++) {
        ctx->data[idx] = (uint8_t)((ctx->bitlen >> shift) & 0xffU);
    }
    tky_sha256_transform(ctx, ctx->data);
    static const char hex[] = "0123456789abcdef";
    for (size_t s = 0; s < 8; s++) {
        uint32_t w = ctx->state[s];
        out_hex[s * 8 + 0] = hex[(w >> 28) & 0xfU];
        out_hex[s * 8 + 1] = hex[(w >> 24) & 0xfU];
        out_hex[s * 8 + 2] = hex[(w >> 20) & 0xfU];
        out_hex[s * 8 + 3] = hex[(w >> 16) & 0xfU];
        out_hex[s * 8 + 4] = hex[(w >> 12) & 0xfU];
        out_hex[s * 8 + 5] = hex[(w >> 8) & 0xfU];
        out_hex[s * 8 + 6] = hex[(w >> 4) & 0xfU];
        out_hex[s * 8 + 7] = hex[w & 0xfU];
    }
    out_hex[64] = '\0';
}

static bool tky_mkdir_p_c(const char* p) {
    if (!p || p[0] == '\0') return false;
    size_t len = strlen(p);
    char* tmp = (char*)malloc(len + 1U);
    if (!tmp) return false;
    memcpy(tmp, p, len + 1U);
    for (size_t i = 1; i < len; i++) {
        if (tmp[i] == '/') {
            tmp[i] = '\0';
            if (mkdir(tmp, 0755) != 0 && errno != EEXIST) {
                free(tmp);
                return false;
            }
            tmp[i] = '/';
        }
    }
    bool ok = (mkdir(tmp, 0755) == 0 || errno == EEXIST);
    free(tmp);
    return ok;
}

static int64_t tky_stat_mtime_sec(const struct stat* st) {
#ifdef __APPLE__
    return (int64_t)st->st_mtimespec.tv_sec;
#else
    return (int64_t)st->st_mtim.tv_sec;
#endif
}

static int64_t tky_stat_mtime_nsec(const struct stat* st) {
#ifdef __APPLE__
    return (int64_t)st->st_mtimespec.tv_nsec;
#else
    return (int64_t)st->st_mtim.tv_nsec;
#endif
}

const char* tky_rt_self_exe_path(void) {
    tl_cache_path_buf[0] = '\0';
#ifdef __APPLE__
    uint32_t sz = (uint32_t)sizeof(tl_cache_path_buf);
    char raw[4096];
    if (_NSGetExecutablePath(raw, &sz) == 0) {
        if (realpath(raw, tl_cache_path_buf) == NULL) {
            snprintf(tl_cache_path_buf, sizeof(tl_cache_path_buf), "%s", raw);
        }
    }
#else
    ssize_t n = readlink("/proc/self/exe", tl_cache_path_buf, sizeof(tl_cache_path_buf) - 1U);
    if (n > 0) {
        tl_cache_path_buf[n] = '\0';
    }
#endif
    return tl_cache_path_buf;
}

const char* tky_rt_tmp_path(const char* target) {
    if (!target || target[0] == '\0') {
        tl_cache_path_buf[0] = '\0';
        return tl_cache_path_buf;
    }
    tky_format_tmp_path(target, tl_cache_path_buf, sizeof(tl_cache_path_buf));
    return tl_cache_path_buf;
}

int64_t tky_rt_atomic_rename(const char* src, const char* dst) {
    if (!src || !dst) return -1;
    return rename(src, dst) == 0 ? 0 : -1;
}

int64_t tky_rt_unlink_file(const char* path) {
    if (!path || path[0] == '\0') return 0;
    if (unlink(path) == 0 || errno == ENOENT) return 0;
    return -1;
}

int64_t tky_rt_copy_atomic(const char* src, const char* dst) {
    if (!src || !dst) return -1;
    struct stat st;
    if (stat(src, &st) != 0) return -1;
    int in_fd = open(src, O_RDONLY);
    if (in_fd < 0) return -1;

    size_t dlen = strlen(dst);
    size_t tcap = dlen + 96U;
    char* tmp = (char*)malloc(tcap);
    if (!tmp) {
        close(in_fd);
        return -1;
    }
    int out_fd = -1;
    for (int attempt = 0; attempt < 16; attempt++) {
        tky_format_tmp_path(dst, tmp, tcap);
        out_fd = open(tmp, O_WRONLY | O_CREAT | O_EXCL, 0644);
        if (out_fd >= 0) break;
        if (errno != EEXIST) break;
    }
    if (out_fd < 0) {
        free(tmp);
        close(in_fd);
        return -1;
    }
    uint8_t buf[65536];
    bool ok = true;
    for (;;) {
        ssize_t n = read(in_fd, buf, sizeof(buf));
        if (n == 0) break;
        if (n < 0) {
            if (errno == EINTR) continue;
            ok = false;
            break;
        }
        if (!tky_write_all_fd(out_fd, buf, (size_t)n)) {
            ok = false;
            break;
        }
    }
    if (ok) {
        (void)fchmod(out_fd, st.st_mode & 0777);
    }
    close(in_fd);
    if (close(out_fd) != 0) ok = false;
    if (!ok || rename(tmp, dst) != 0) {
        unlink(tmp);
        free(tmp);
        return -1;
    }
    free(tmp);
    return 0;
}

const char* tky_rt_file_content_sig(const char* path, const char* memo_dir) {
    tl_cache_sig_buf[0] = '\0';
    if (!path || path[0] == '\0') return tl_cache_sig_buf;
    struct stat st;
    if (stat(path, &st) != 0 || !S_ISREG(st.st_mode)) return tl_cache_sig_buf;

    char memo_path[4096];
    bool has_memo = (memo_dir != NULL && memo_dir[0] != '\0');
    if (has_memo) {
        int written = snprintf(
            memo_path,
            sizeof(memo_path),
            "%s/%llu_%llu_%" PRId64 "_%" PRId64 "_%" PRId64 ".sig",
            memo_dir,
            (unsigned long long)st.st_dev,
            (unsigned long long)st.st_ino,
            (int64_t)st.st_size,
            tky_stat_mtime_sec(&st),
            tky_stat_mtime_nsec(&st)
        );
        if (written > 0 && (size_t)written < sizeof(memo_path)) {
            FILE* mf = fopen(memo_path, "rb");
            if (mf) {
                size_t nr = fread(tl_cache_sig_buf, 1, sizeof(tl_cache_sig_buf) - 1U, mf);
                fclose(mf);
                tl_cache_sig_buf[nr] = '\0';
                if (nr > 0) return tl_cache_sig_buf;
            }
        } else {
            has_memo = false;
        }
    }

    int fd = open(path, O_RDONLY);
    if (fd < 0) return tl_cache_sig_buf;
    TkySha256Ctx sha;
    tky_sha256_init(&sha);
    uint8_t buf[65536];
    uint64_t total = 0;
    for (;;) {
        ssize_t n = read(fd, buf, sizeof(buf));
        if (n == 0) break;
        if (n < 0) {
            if (errno == EINTR) continue;
            close(fd);
            tl_cache_sig_buf[0] = '\0';
            return tl_cache_sig_buf;
        }
        tky_sha256_update(&sha, buf, (size_t)n);
        total += (uint64_t)n;
    }
    close(fd);
    char hex[65];
    tky_sha256_final_hex(&sha, hex);
    int sig_len = snprintf(tl_cache_sig_buf, sizeof(tl_cache_sig_buf), "%" PRIu64 ":%s", total, hex);
    if (has_memo && sig_len > 0 && tky_mkdir_p_c(memo_dir)) {
        char errbuf[256];
        (void)tky_fs_write_bytes_atomic(memo_path, (const uint8_t*)tl_cache_sig_buf, (size_t)sig_len, errbuf, sizeof(errbuf));
    }
    return tl_cache_sig_buf;
}

static void tky_dir_stats_walk(const char* dir, int64_t* files_out, int64_t* bytes_out) {
    DIR* d = opendir(dir);
    if (!d) return;
    struct dirent* ent;
    while ((ent = readdir(d)) != NULL) {
        if (strcmp(ent->d_name, ".") == 0 || strcmp(ent->d_name, "..") == 0) continue;
        if (strcmp(ent->d_name, ".last_prune") == 0) continue;
        size_t full_cap = strlen(dir) + strlen(ent->d_name) + 2U;
        char* full = (char*)malloc(full_cap);
        if (!full) continue;
        snprintf(full, full_cap, "%s/%s", dir, ent->d_name);
        struct stat st;
        if (lstat(full, &st) == 0) {
            if (S_ISDIR(st.st_mode)) {
                tky_dir_stats_walk(full, files_out, bytes_out);
            } else if (S_ISREG(st.st_mode)) {
                *files_out += 1;
                *bytes_out += (int64_t)st.st_size;
            }
        }
        free(full);
    }
    closedir(d);
}

const char* tky_rt_dir_stats(const char* root) {
    int64_t files = 0;
    int64_t bytes = 0;
    if (root && root[0] != '\0') {
        tky_dir_stats_walk(root, &files, &bytes);
    }
    snprintf(tl_cache_stats_buf, sizeof(tl_cache_stats_buf), "%" PRId64 ":%" PRId64, files, bytes);
    return tl_cache_stats_buf;
}

typedef struct {
    char* path;
    int64_t size;
    int64_t mtime_sec;
    int64_t mtime_nsec;
} TkyCacheFileEnt;

typedef struct {
    TkyCacheFileEnt* items;
    size_t len;
    size_t cap;
} TkyCacheFileList;

static void tky_cache_list_push(TkyCacheFileList* list, char* path, int64_t size, int64_t msec, int64_t mnsec) {
    if (list->len == list->cap) {
        size_t next = list->cap == 0 ? 64U : list->cap * 2U;
        TkyCacheFileEnt* grown = (TkyCacheFileEnt*)realloc(list->items, next * sizeof(TkyCacheFileEnt));
        if (!grown) {
            free(path);
            return;
        }
        list->items = grown;
        list->cap = next;
    }
    list->items[list->len].path = path;
    list->items[list->len].size = size;
    list->items[list->len].mtime_sec = msec;
    list->items[list->len].mtime_nsec = mnsec;
    list->len++;
}

static int tky_cmp_cache_file_ent(const void* a, const void* b) {
    const TkyCacheFileEnt* ea = (const TkyCacheFileEnt*)a;
    const TkyCacheFileEnt* eb = (const TkyCacheFileEnt*)b;
    if (ea->mtime_sec < eb->mtime_sec) return -1;
    if (ea->mtime_sec > eb->mtime_sec) return 1;
    if (ea->mtime_nsec < eb->mtime_nsec) return -1;
    if (ea->mtime_nsec > eb->mtime_nsec) return 1;
    return strcmp(ea->path, eb->path);
}

static void tky_prune_walk(
    const char* dir,
    int64_t now_sec,
    int64_t max_age_secs,
    int64_t tmp_min_age_secs,
    TkyCacheFileList* kept,
    int64_t* removed_files,
    int64_t* removed_bytes
) {
    DIR* d = opendir(dir);
    if (!d) return;
    struct dirent* ent;
    while ((ent = readdir(d)) != NULL) {
        if (strcmp(ent->d_name, ".") == 0 || strcmp(ent->d_name, "..") == 0) continue;
        if (strcmp(ent->d_name, ".last_prune") == 0) continue;
        size_t full_cap = strlen(dir) + strlen(ent->d_name) + 2U;
        char* full = (char*)malloc(full_cap);
        if (!full) continue;
        snprintf(full, full_cap, "%s/%s", dir, ent->d_name);
        struct stat st;
        if (lstat(full, &st) == 0) {
            if (S_ISDIR(st.st_mode)) {
                tky_prune_walk(full, now_sec, max_age_secs, tmp_min_age_secs, kept, removed_files, removed_bytes);
                free(full);
            } else if (S_ISREG(st.st_mode)) {
                int64_t msec = tky_stat_mtime_sec(&st);
                int64_t mnsec = tky_stat_mtime_nsec(&st);
                int64_t age = now_sec - msec;
                if (age < 0) age = 0;
                bool is_tmp = strstr(ent->d_name, ".tmp.") != NULL;
                if (is_tmp && tmp_min_age_secs >= 0 && age >= tmp_min_age_secs) {
                    if (unlink(full) == 0) {
                        *removed_files += 1;
                        *removed_bytes += (int64_t)st.st_size;
                    }
                    free(full);
                } else if (max_age_secs > 0 && age >= max_age_secs) {
                    if (unlink(full) == 0) {
                        *removed_files += 1;
                        *removed_bytes += (int64_t)st.st_size;
                    }
                    free(full);
                } else {
                    tky_cache_list_push(kept, full, (int64_t)st.st_size, msec, mnsec);
                }
            } else {
                free(full);
            }
        } else {
            free(full);
        }
    }
    closedir(d);
}

const char* tky_rt_prune_cache(const char* root, int64_t max_bytes, int64_t max_age_secs, int64_t tmp_min_age_secs) {
    int64_t removed_files = 0;
    int64_t removed_bytes = 0;
    if (root && root[0] != '\0') {
        TkyCacheFileList kept = { NULL, 0, 0 };
        time_t now = time(NULL);
        tky_prune_walk(root, (int64_t)now, max_age_secs, tmp_min_age_secs, &kept, &removed_files, &removed_bytes);
        if (max_bytes >= 0 && kept.len > 0) {
            int64_t total = 0;
            for (size_t i = 0; i < kept.len; i++) total += kept.items[i].size;
            if (total > max_bytes) {
                qsort(kept.items, kept.len, sizeof(TkyCacheFileEnt), tky_cmp_cache_file_ent);
                for (size_t i = 0; i < kept.len && total > max_bytes; i++) {
                    if (unlink(kept.items[i].path) == 0) {
                        total -= kept.items[i].size;
                        removed_files += 1;
                        removed_bytes += kept.items[i].size;
                    }
                }
            }
        }
        for (size_t i = 0; i < kept.len; i++) free(kept.items[i].path);
        free(kept.items);
    }
    snprintf(tl_cache_stats_buf, sizeof(tl_cache_stats_buf), "%" PRId64 ":%" PRId64, removed_files, removed_bytes);
    return tl_cache_stats_buf;
}

int64_t tky_rt_maybe_auto_prune(const char* root, int64_t max_bytes, int64_t tmp_min_age_secs, int64_t min_interval_secs) {
    if (!root || root[0] == '\0') return 0;
    size_t cap = strlen(root) + 32U;
    char* stamp = (char*)malloc(cap);
    if (!stamp) return 0;
    snprintf(stamp, cap, "%s/.last_prune", root);
    time_t now = time(NULL);
    struct stat st;
    if (stat(stamp, &st) == 0) {
        int64_t age = (int64_t)now - tky_stat_mtime_sec(&st);
        if (age >= 0 && age < min_interval_secs) {
            free(stamp);
            return 0;
        }
    }
    if (!tky_mkdir_p_c(root)) {
        free(stamp);
        return 0;
    }
    char ts_buf[32];
    int ts_len = snprintf(ts_buf, sizeof(ts_buf), "%" PRId64 "\n", (int64_t)now);
    char errbuf[256];
    if (ts_len > 0) {
        (void)tky_fs_write_bytes_atomic(stamp, (const uint8_t*)ts_buf, (size_t)ts_len, errbuf, sizeof(errbuf));
    }
    free(stamp);
    (void)tky_rt_prune_cache(root, max_bytes, 0, tmp_min_age_secs);
    return 1;
}

/* ---- Numeric Conversions, IEEE 754 Math & Formatting Helpers ---- */

int64_t tky_f64_to_i64_sat(double x) {
    if (isnan(x)) return 0;
    if (x >= 9223372036854775808.0) return INT64_MAX;
    if (x <= -9223372036854775808.0) return INT64_MIN;
    return (int64_t)x;
}

uint64_t tky_f64_to_u64_sat(double x) {
    if (isnan(x) || x <= 0.0) return 0U;
    if (x >= 18446744073709551616.0) return UINT64_MAX;
    return (uint64_t)x;
}

int32_t tky_f64_to_i32_sat(double x) {
    if (isnan(x)) return 0;
    if (x >= 2147483647.0) return INT32_MAX;
    if (x <= -2147483648.0) return INT32_MIN;
    return (int32_t)x;
}

uint32_t tky_f64_to_u32_sat(double x) {
    if (isnan(x) || x <= 0.0) return 0U;
    if (x >= 4294967295.0) return UINT32_MAX;
    return (uint32_t)x;
}

int64_t tky_f32_to_i64_sat(float x) {
    return tky_f64_to_i64_sat((double)x);
}

uint64_t tky_f32_to_u64_sat(float x) {
    return tky_f64_to_u64_sat((double)x);
}

int32_t tky_f32_to_i32_sat(float x) {
    return tky_f64_to_i32_sat((double)x);
}

uint32_t tky_f32_to_u32_sat(float x) {
    return tky_f64_to_u32_sat((double)x);
}

double tky_f64_floor(double x) { return floor(x); }
double tky_f64_ceil(double x) { return ceil(x); }
double tky_f64_round(double x) { return round(x); }
double tky_f64_trunc(double x) { return trunc(x); }
double tky_f64_abs(double x) { return fabs(x); }
double tky_f64_sqrt(double x) { return sqrt(x); }
double tky_f64_min(double a, double b) {
    if (isnan(a) || isnan(b)) return NAN;
    if (a == 0.0 && b == 0.0) {
        return ((tky_f64_to_bits(a) | tky_f64_to_bits(b)) >> 63) ? -0.0 : 0.0;
    }
    return a < b ? a : b;
}
double tky_f64_max(double a, double b) {
    if (isnan(a) || isnan(b)) return NAN;
    if (a == 0.0 && b == 0.0) {
        return ((tky_f64_to_bits(a) & tky_f64_to_bits(b)) >> 63) ? -0.0 : 0.0;
    }
    return a > b ? a : b;
}
bool tky_f64_is_nan(double x) { return isnan(x) != 0; }
bool tky_f64_is_inf(double x) { return isinf(x) != 0; }
bool tky_f64_is_finite(double x) { return isfinite(x) != 0; }

float tky_f32_floor(float x) { return floorf(x); }
float tky_f32_ceil(float x) { return ceilf(x); }
float tky_f32_round(float x) { return roundf(x); }
float tky_f32_trunc(float x) { return truncf(x); }
float tky_f32_abs(float x) { return fabsf(x); }
float tky_f32_sqrt(float x) { return sqrtf(x); }
float tky_f32_min(float a, float b) {
    if (isnan(a) || isnan(b)) return (float)NAN;
    if (a == 0.0f && b == 0.0f) {
        return ((tky_f32_to_bits(a) | tky_f32_to_bits(b)) >> 31) ? -0.0f : 0.0f;
    }
    return a < b ? a : b;
}
float tky_f32_max(float a, float b) {
    if (isnan(a) || isnan(b)) return (float)NAN;
    if (a == 0.0f && b == 0.0f) {
        return ((tky_f32_to_bits(a) & tky_f32_to_bits(b)) >> 31) ? -0.0f : 0.0f;
    }
    return a > b ? a : b;
}
bool tky_f32_is_nan(float x) { return isnan(x) != 0; }
bool tky_f32_is_inf(float x) { return isinf(x) != 0; }
bool tky_f32_is_finite(float x) { return isfinite(x) != 0; }

TkyVal tky_u64_to_string(uint64_t x) {
    char buf[32];
    int n = snprintf(buf, sizeof(buf), "%" PRIu64, x);
    return tky_str_new(buf, n > 0 ? (size_t)n : 0U);
}

TkyVal tky_f64_to_string(double x) {
    if (isnan(x)) return tky_str_from_cstr("NaN");
    if (isinf(x)) return tky_str_from_cstr(x < 0.0 ? "-Infinity" : "Infinity");
    if (x == 0.0) {
        return tky_str_from_cstr((tky_f64_to_bits(x) >> 63) ? "-0.0" : "0.0");
    }
    char buf[64];
    int n = snprintf(buf, sizeof(buf), "%.17g", x);
    return tky_str_new(buf, n > 0 ? (size_t)n : 0U);
}

TkyVal tky_f64_to_json_string(double x) {
    if (isnan(x) || isinf(x)) return tky_str_from_cstr("null");
    if (x == 0.0) return tky_str_from_cstr("0");
    char buf[64];
    int n = snprintf(buf, sizeof(buf), "%.17g", x);
    return tky_str_new(buf, n > 0 ? (size_t)n : 0U);
}

static bool tky_f64_parse_checked(const char* data, size_t len, double* out) {
    if (!data) return false;
    if (len > 0 && memchr(data, '\0', len) != NULL) return false;
    size_t start = 0;
    while (start < len && is_ascii_ws(data[start])) start++;
    size_t end = len;
    while (end > start && is_ascii_ws(data[end - 1])) end--;
    if (start == end) return false;
    if (data[start] == '\v' || data[start] == '\f') return false;
    errno = 0;
    char* endptr = NULL;
    double v = strtod(data + start, &endptr);
    if (endptr == data + start || endptr != data + end) return false;
    if (errno == ERANGE && isinf(v)) return false;
    *out = v;
    return true;
}

static bool tky_f32_parse_checked(const char* data, size_t len, float* out) {
    if (!data) return false;
    if (len > 0 && memchr(data, '\0', len) != NULL) return false;
    size_t start = 0;
    while (start < len && is_ascii_ws(data[start])) start++;
    size_t end = len;
    while (end > start && is_ascii_ws(data[end - 1])) end--;
    if (start == end) return false;
    if (data[start] == '\v' || data[start] == '\f') return false;
    errno = 0;
    char* endptr = NULL;
    float v = strtof(data + start, &endptr);
    if (endptr == data + start || endptr != data + end) return false;
    if (errno == ERANGE && isinf(v)) return false;
    *out = v;
    return true;
}

double tky_f64_parse(TkyVal s) {
    const char* c = tky_str_cstr(s);
    if (!c) return NAN;
    char* end = NULL;
    double v = strtod(c, &end);
    if (end == c || *end != '\0') return NAN;
    return v;
}

TkyVal tky_f64_parse_opt(TkyVal s) {
    if (s.tag != TKY_TAG_OBJ || !s.obj || s.obj->kind != TKY_OBJ_STRING) {
        return tky_option_none();
    }
    TkyString* str = (TkyString*)s.obj;
    double val = 0.0;
    if (!tky_f64_parse_checked(str->data, str->len, &val)) {
        return tky_option_none();
    }
    return tky_option_some(tky_f64(val));
}

double tky_f64_unsafe_parse(TkyVal s) {
    if (s.tag != TKY_TAG_OBJ || !s.obj || s.obj->kind != TKY_OBJ_STRING) {
        tky_parse_trap("F64", "", 0);
    }
    TkyString* str = (TkyString*)s.obj;
    double val = 0.0;
    if (!tky_f64_parse_checked(str->data, str->len, &val)) {
        tky_parse_trap("F64", str->data, str->len);
    }
    return val;
}

TkyVal tky_f32_to_string(float x) {
    if (isnan(x)) return tky_str_from_cstr("NaN");
    if (isinf(x)) return tky_str_from_cstr(x < 0.0f ? "-Infinity" : "Infinity");
    if (x == 0.0f) {
        return tky_str_from_cstr((tky_f32_to_bits(x) >> 31) ? "-0.0" : "0.0");
    }
    char buf[64];
    int n = snprintf(buf, sizeof(buf), "%.9g", (double)x);
    return tky_str_new(buf, n > 0 ? (size_t)n : 0U);
}

TkyVal tky_f32_to_json_string(float x) {
    if (isnan(x) || isinf(x)) return tky_str_from_cstr("null");
    if (x == 0.0f) return tky_str_from_cstr("0");
    char buf[64];
    int n = snprintf(buf, sizeof(buf), "%.9g", (double)x);
    return tky_str_new(buf, n > 0 ? (size_t)n : 0U);
}

float tky_f32_parse(TkyVal s) {
    const char* c = tky_str_cstr(s);
    if (!c) return (float)NAN;
    char* end = NULL;
    float v = strtof(c, &end);
    if (end == c || *end != '\0') return (float)NAN;
    return v;
}

TkyVal tky_f32_parse_opt(TkyVal s) {
    if (s.tag != TKY_TAG_OBJ || !s.obj || s.obj->kind != TKY_OBJ_STRING) {
        return tky_option_none();
    }
    TkyString* str = (TkyString*)s.obj;
    float val = 0.0f;
    if (!tky_f32_parse_checked(str->data, str->len, &val)) {
        return tky_option_none();
    }
    return tky_option_some(tky_f32(val));
}

float tky_f32_unsafe_parse(TkyVal s) {
    if (s.tag != TKY_TAG_OBJ || !s.obj || s.obj->kind != TKY_OBJ_STRING) {
        tky_parse_trap("F32", "", 0);
    }
    TkyString* str = (TkyString*)s.obj;
    float val = 0.0f;
    if (!tky_f32_parse_checked(str->data, str->len, &val)) {
        tky_parse_trap("F32", str->data, str->len);
    }
    return val;
}

void tky_cl_u64_to_string(TkyVal* dst, uint64_t x) {
    tky_cl_store(dst, tky_u64_to_string(x));
}
void tky_cl_f64_to_string(TkyVal* dst, double x) {
    tky_cl_store(dst, tky_f64_to_string(x));
}
void tky_cl_f64_to_json_string(TkyVal* dst, double x) {
    tky_cl_store(dst, tky_f64_to_json_string(x));
}
double tky_cl_f64_parse(const TkyVal* s) {
    return tky_f64_parse(*s);
}
void tky_cl_f64_parse_opt(TkyVal* dst, const TkyVal* s) {
    tky_cl_store(dst, tky_f64_parse_opt(*s));
}
double tky_cl_f64_unsafe_parse(const TkyVal* s) {
    return tky_f64_unsafe_parse(*s);
}
void tky_cl_f32_to_string(TkyVal* dst, float x) {
    tky_cl_store(dst, tky_f32_to_string(x));
}
void tky_cl_f32_to_json_string(TkyVal* dst, float x) {
    tky_cl_store(dst, tky_f32_to_json_string(x));
}
float tky_cl_f32_parse(const TkyVal* s) {
    return tky_f32_parse(*s);
}
void tky_cl_f32_parse_opt(TkyVal* dst, const TkyVal* s) {
    tky_cl_store(dst, tky_f32_parse_opt(*s));
}
float tky_cl_f32_unsafe_parse(const TkyVal* s) {
    return tky_f32_unsafe_parse(*s);
}
int64_t tky_cl_f64_to_i64_sat(double x) { return tky_f64_to_i64_sat(x); }
uint64_t tky_cl_f64_to_u64_sat(double x) { return tky_f64_to_u64_sat(x); }
int32_t tky_cl_f64_to_i32_sat(double x) { return tky_f64_to_i32_sat(x); }
uint32_t tky_cl_f64_to_u32_sat(double x) { return tky_f64_to_u32_sat(x); }
int64_t tky_cl_f32_to_i64_sat(float x) { return tky_f32_to_i64_sat(x); }
uint64_t tky_cl_f32_to_u64_sat(float x) { return tky_f32_to_u64_sat(x); }
int32_t tky_cl_f32_to_i32_sat(float x) { return tky_f32_to_i32_sat(x); }
uint32_t tky_cl_f32_to_u32_sat(float x) { return tky_f32_to_u32_sat(x); }

int tky_cl_main(int argc, char** argv, TkyMainFn entry) {
    tky_set_args(argc, argv);
    int rc = tky_runtime_run(entry);
    int64_t leaks = tky_live_allocations();
    if (tky_runtime_main_ok() && leaks != 0) {
        fprintf(stderr, "PERCEUS RC LEAK DETECTED: %" PRId64 " live allocations remaining\n", leaks);
        return 2;
    }
    return rc;
}
