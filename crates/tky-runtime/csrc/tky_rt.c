#define _DARWIN_C_SOURCE 1
#define _POSIX_C_SOURCE 200809L

#include "tky_rt.h"

#include <errno.h>
#include <inttypes.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

#if defined(__has_feature)
#if __has_feature(thread_sanitizer)
#define TKY_TSAN_ENABLED 1
#include <sanitizer/tsan_interface.h>
#endif
#endif

/* ============================================================================
 * 1. Thread-Safe Perceus Reference Counting & Global Allocation Tracking
 * ========================================================================== */

static _Atomic int64_t g_live_allocs = 0;

int64_t tky_live_allocations(void) {
    return atomic_load_explicit(&g_live_allocs, memory_order_acquire);
}

static void* tky_alloc_obj(size_t size, uint32_t kind, uint32_t tag, void (*drop_fn)(TkyObjHeader*)) {
    TkyObjHeader* obj = (TkyObjHeader*)calloc(1, size);
    if (!obj) {
        fprintf(stderr, "tky_rt: out of memory allocating %zu bytes\n", size);
        abort();
    }
    atomic_init(&obj->rc, 1);
    obj->kind = kind;
    obj->tag = tag;
    obj->drop_fn = drop_fn;
    atomic_fetch_add_explicit(&g_live_allocs, 1, memory_order_acq_rel);
    return obj;
}

void tky_obj_drop_slow(TkyObjHeader* obj) {
    if (obj->drop_fn) {
        obj->drop_fn(obj);
    }
    free(obj);
    atomic_fetch_sub_explicit(&g_live_allocs, 1, memory_order_acq_rel);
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

typedef struct {
    TkyObjHeader hdr;
    size_t len;
    char data[];
} TkyString;

TkyVal tky_str_new(const char* data, size_t len) {
    TkyString* s = (TkyString*)tky_alloc_obj(sizeof(TkyString) + len + 1, TKY_OBJ_STRING, 0, NULL);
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

/* Uniform Box for Record, ADT, Tuple, Error, List */
typedef struct {
    TkyObjHeader hdr;
    uint32_t len;
    TkyVal fields[];
} TkyBox;

static void tky_box_drop(TkyObjHeader* obj) {
    TkyBox* b = (TkyBox*)obj;
    for (uint32_t i = 0; i < b->len; i++) {
        tky_release(b->fields[i]);
    }
}

TkyVal tky_box_new(uint32_t kind, uint32_t tag, uint32_t nfields, const TkyVal* fields) {
    TkyBox* b = (TkyBox*)tky_alloc_obj(sizeof(TkyBox) + sizeof(TkyVal) * nfields, kind, tag, tky_box_drop);
    b->len = nfields;
    for (uint32_t i = 0; i < nfields; i++) {
        b->fields[i] = tky_retain(fields[i]);
    }
    return tky_obj(&b->hdr);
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
        case TKY_TAG_BOOL: return a.b == b.b;
        case TKY_TAG_OBJ: {
            if (a.obj == b.obj) return true;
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

TkyStatus tky_list_map(TkyFiberCtx* ctx, const TkyEnv* env, TkyVal fn_val, TkyVal list, TkyOutcome* out) {
    uint32_t n = tky_box_len(list);
    TkyVal* results = n > 0 ? (TkyVal*)calloc(n, sizeof(TkyVal)) : NULL;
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
    TkyClosure* c = (TkyClosure*)tky_alloc_obj(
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

/* Layer (Evidence Passing) */
typedef struct {
    uint32_t cap_slot;
    TkyVal vtable;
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
    }
    for (uint32_t i = 0; i < lb->count; i++) {
        out->entries[la->count + i].cap_slot = lb->entries[i].cap_slot;
        out->entries[la->count + i].vtable = tky_retain(lb->entries[i].vtable);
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

TkyVal tky_env_get_cap_op(const TkyEnv* env, uint32_t cap_slot, uint32_t op_idx) {
    if (cap_slot >= TKY_MAX_CAPS) {
        fprintf(stderr, "tky_rt: invalid capability slot %u\n", cap_slot);
        abort();
    }
    return tky_box_get(env->caps[cap_slot], op_idx);
}

/* Slab (IBSL v1: 64-byte aligned header + 8-byte aligned payload) */
TkyVal tky_slab_from_list(TkyVal list) {
    uint32_t n = tky_box_len(list);
    size_t total = sizeof(TkySlab) + sizeof(int64_t) * n;
    void* mem = NULL;
    if (posix_memalign(&mem, 64, total) != 0 || !mem) {
        fprintf(stderr, "tky_rt: failed to allocate 64-byte aligned IBSL Slab\n");
        abort();
    }
    memset(mem, 0, total);
    TkySlab* slab = (TkySlab*)mem;
    atomic_init(&slab->hdr.rc, 1);
    slab->hdr.kind = TKY_OBJ_SLAB;
    slab->hdr.tag = 0;
    slab->hdr.drop_fn = NULL;
    memcpy(slab->magic, "IBSL", 4);
    slab->version = 1;
    slab->len = n;
    slab->elem_size = sizeof(int64_t);
    for (uint32_t i = 0; i < n; i++) {
        TkyVal elem = tky_box_get(list, i);
        slab->data[i] = elem.i64;
        tky_release(elem);
    }
    atomic_fetch_add_explicit(&g_live_allocs, 1, memory_order_acq_rel);
    return tky_obj(&slab->hdr);
}

TkyVal tky_slab_from_i64_slice(const int64_t* data, uint64_t len) {
    size_t total = sizeof(TkySlab) + sizeof(int64_t) * (size_t)len;
    void* mem = NULL;
    if (posix_memalign(&mem, 64, total) != 0 || !mem) {
        fprintf(stderr, "tky_rt: failed to allocate 64-byte aligned IBSL Slab\n");
        abort();
    }
    memset(mem, 0, total);
    TkySlab* slab = (TkySlab*)mem;
    atomic_init(&slab->hdr.rc, 1);
    slab->hdr.kind = TKY_OBJ_SLAB;
    slab->hdr.tag = 0;
    slab->hdr.drop_fn = NULL;
    memcpy(slab->magic, "IBSL", 4);
    slab->version = 1;
    slab->len = len;
    slab->elem_size = sizeof(int64_t);
    if (data != NULL && len > 0) {
        memcpy(slab->data, data, sizeof(int64_t) * (size_t)len);
    }
    atomic_fetch_add_explicit(&g_live_allocs, 1, memory_order_acq_rel);
    return tky_obj(&slab->hdr);
}

int64_t tky_slab_len(TkyVal slab_val) {
    if (slab_val.tag == TKY_TAG_OBJ && slab_val.obj && slab_val.obj->kind == TKY_OBJ_SLAB) {
        return (int64_t)((TkySlab*)slab_val.obj)->len;
    }
    return 0;
}

int64_t tky_slab_get(TkyVal slab_val, int64_t idx) {
    if (slab_val.tag == TKY_TAG_OBJ && slab_val.obj && slab_val.obj->kind == TKY_OBJ_SLAB) {
        TkySlab* s = (TkySlab*)slab_val.obj;
        if (idx >= 0 && (uint64_t)idx < s->len) {
            return s->data[idx];
        }
    }
    return 0;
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
    PARK_DONE = 4
} TkyParkKind;

typedef struct TkyFiber TkyFiber;
typedef struct TkyZipGroup TkyZipGroup;

struct TkyZipGroup {
    pthread_mutex_t mu;
    _Atomic uint32_t refs;
    uint32_t count;
    TkyFiber** fibers;
};

struct TkyFiber {
    TkyCpuCtx cpu;
    TkyFiberCtx ctx;

    void* stack_mmap;
    size_t stack_total_size;

    /* Execution payload */
    bool is_main;
    TkyMainFn main_fn;
    TkyVal thunk;
    TkyEnv env;

    /* Result */
    TkyStatus status;
    TkyOutcome outcome;

    /* Post-switch park command (executed on worker scheduler stack!) */
    TkyParkKind park_kind;
    int64_t wake_ns;
    TkyFiber* join_target;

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

typedef struct {
    int id;
    TkyCpuCtx sched_ctx;
    TkyFiber* current;
#ifdef TKY_TSAN_ENABLED
    void* tsan_sched_fiber;
#endif
} TkyWorker;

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

static void tky_fiber_unref(TkyFiber* f) {
    if (!f) return;
    if (atomic_fetch_sub_explicit(&f->refs, 1, memory_order_acq_rel) == 1) {
        tky_release(f->outcome.value);
        f->outcome.value = tky_unit();
        pthread_mutex_destroy(&f->join_mu);
#ifdef TKY_TSAN_ENABLED
        if (f->tsan_fiber) {
            __tsan_destroy_fiber(f->tsan_fiber);
            f->tsan_fiber = NULL;
        }
#endif
        if (f->stack_mmap) {
            munmap(f->stack_mmap, f->stack_total_size);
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
        size_t new_cap = g_sched.timer_cap == 0 ? 32 : g_sched.timer_cap * 2;
        g_sched.timers = (TkyTimerItem*)realloc(g_sched.timers, new_cap * sizeof(TkyTimerItem));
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
    size_t page_size = (size_t)sysconf(_SC_PAGESIZE);
    if (page_size == 0) page_size = 4096;
    size_t usable_stack = 256 * 1024;
    size_t total_size = page_size + usable_stack;

    void* mem = mmap(NULL, total_size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (mem == MAP_FAILED) {
        fprintf(stderr, "tky_rt: mmap failed for fiber stack\n");
        abort();
    }
    /* Bottom guard page */
    if (mprotect(mem, page_size, PROT_NONE) != 0) {
        fprintf(stderr, "tky_rt: mprotect guard page failed\n");
        abort();
    }

    TkyFiber* f = (TkyFiber*)calloc(1, sizeof(TkyFiber));
    if (!f) abort();

    f->stack_mmap = mem;
    f->stack_total_size = total_size;
    f->is_main = is_main;
    f->main_fn = main_fn;
    f->thunk = tky_retain(thunk);
    if (env) {
        for (int i = 0; i < TKY_MAX_CAPS; i++) {
            f->env.caps[i] = tky_retain(env->caps[i]);
        }
    }
    f->ctx.reductions = TKY_REDUCTION_BUDGET;
    atomic_init(&f->ctx.cancelled, 0);
    atomic_init(&f->ctx.cancel_mask_depth, 0);
    f->ctx.fiber = f;
    f->status = TKY_DONE_OK;
    f->outcome.value = tky_unit();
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
    f->cpu.regs[6] = (uint64_t)(stack_top - 8);             /* rsp */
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

    /* Structured concurrency: if this fiber failed/cancelled inside a zip group, cancel all siblings! */
    if (f->zip_group && f->status != TKY_DONE_OK) {
        TkyZipGroup* g = f->zip_group;
        pthread_mutex_lock(&g->mu);
        for (uint32_t i = 0; i < g->count; i++) {
            if (g->fibers[i] && g->fibers[i] != f) {
                tky_fiber_cancel(g->fibers[i]);
            }
        }
        pthread_mutex_unlock(&g->mu);
    }
    if (f->zip_group) {
        tky_zip_group_unref(f->zip_group);
        f->zip_group = NULL;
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
                tky_fiber_unref(f); /* drop scheduler's ref */
                break;
            }
            default:
                break;
        }
    }
    return NULL;
}

/* ---- Fiber Primitives ---- */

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

    TkyZipGroup* group = (TkyZipGroup*)calloc(1, sizeof(TkyZipGroup));
    pthread_mutex_init(&group->mu, NULL);
    atomic_init(&group->refs, 2);
    group->count = 2;
    group->fibers = (TkyFiber**)calloc(2, sizeof(TkyFiber*));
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

    TkyZipGroup* group = (TkyZipGroup*)calloc(1, sizeof(TkyZipGroup));
    pthread_mutex_init(&group->mu, NULL);
    atomic_init(&group->refs, n);
    group->count = n;
    group->fibers = (TkyFiber**)calloc(n, sizeof(TkyFiber*));

    TkyFiber** children = (TkyFiber**)calloc(n, sizeof(TkyFiber*));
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
    TkyVal* vals = (TkyVal*)calloc(n, sizeof(TkyVal));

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

/* IO & Test Assertions */
void tky_io_println(TkyVal s) {
    printf("%s\n", tky_str_cstr(s));
    fflush(stdout);
}

void tky_test_assert_eq(TkyVal a, TkyVal b) {
    if (!tky_val_eq(a, b)) {
        fprintf(stderr, "TEST ASSERTION FAILED: values are not equal (tags %u vs %u, i64 %" PRId64 " vs %" PRId64 ")\n",
                a.tag, b.tag, a.i64, b.i64);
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
    const char* env_w = getenv("TKY_WORKERS");
    if (env_w && env_w[0] != '\0') {
        int n = atoi(env_w);
        if (n >= 1 && n <= 128) return n;
    }
    long ncpu = sysconf(_SC_NPROCESSORS_ONLN);
    if (ncpu < 2) return 2;
    if (ncpu > 16) return 16;
    return (int)ncpu;
}

int tky_runtime_run(TkyMainFn entry) {
    pthread_once(&g_worker_key_once, init_worker_key);
    memset(&g_sched, 0, sizeof(g_sched));
    atomic_init(&g_sched.shutdown, false);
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
    TkyWorker* workers = (TkyWorker*)calloc((size_t)nw, sizeof(TkyWorker));
    pthread_t* tids = (pthread_t*)calloc((size_t)nw, sizeof(pthread_t));

    for (int i = 0; i < nw; i++) {
        workers[i].id = i + 1;
        pthread_create(&tids[i], NULL, worker_thread_main, &workers[i]);
    }

    for (int i = 0; i < nw; i++) {
        pthread_join(tids[i], NULL);
    }
    pthread_join(timer_tid, NULL);

    int exit_code = (main_fiber->status == TKY_DONE_OK) ? 0 : 1;
    tky_release(main_fiber->outcome.value);
    main_fiber->outcome.value = tky_unit();
    tky_fiber_unref(main_fiber); /* drop caller's ref */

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

uint8_t tky_cl_val_eq(const TkyVal* a, const TkyVal* b) {
    return tky_val_eq(*a, *b) ? 1 : 0;
}

void tky_cl_box_new(TkyVal* dst, uint32_t kind, uint32_t tag, uint32_t nfields, const TkyVal* fields) {
    tky_cl_store(dst, tky_box_new(kind, tag, nfields, fields));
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

void tky_cl_layer_merge(TkyVal* dst, const TkyVal* base, const TkyVal* other) {
    tky_cl_store(dst, tky_layer_merge(*base, *other));
}

void tky_cl_env_apply_layer(TkyEnv* dst, const TkyEnv* src, const TkyVal* layer) {
    tky_env_apply_layer(dst, src, *layer);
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

TkyStatus tky_cl_scope_acquire_release(TkyFiberCtx* ctx, const TkyEnv* env, const TkyVal* acquire_thunk, const TkyVal* release_fn, const TkyVal* use_fn, TkyOutcome* out) {
    return tky_scope_acquire_release(ctx, env, *acquire_thunk, *release_fn, *use_fn, out);
}

void tky_cl_test_assert_eq(const TkyVal* a, const TkyVal* b) {
    tky_test_assert_eq(*a, *b);
}

void tky_cl_test_assert_true(uint8_t cond) {
    tky_test_assert_true(cond != 0);
}

int tky_cl_main(TkyMainFn entry) {
    int rc = tky_runtime_run(entry);
    int64_t leaks = tky_live_allocations();
    if (rc == 0 && leaks != 0) {
        fprintf(stderr, "PERCEUS RC LEAK DETECTED: %" PRId64 " live allocations remaining\n", leaks);
        return 2;
    }
    return rc;
}
