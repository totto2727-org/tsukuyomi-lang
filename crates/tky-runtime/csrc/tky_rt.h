#ifndef TKY_RT_H
#define TKY_RT_H

#include <stdint.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdatomic.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef enum {
    TKY_DONE_OK = 0,
    TKY_DONE_ERR = 1,
    TKY_DONE_CANCELLED = 2
} TkyStatus;

typedef enum {
    TKY_TAG_UNIT = 0,
    TKY_TAG_INT  = 1,
    TKY_TAG_BOOL = 2,
    TKY_TAG_OBJ  = 3
} TkyTag;

typedef enum {
    TKY_OBJ_STRING  = 1,
    TKY_OBJ_RECORD  = 2,
    TKY_OBJ_ADT     = 3,
    TKY_OBJ_TUPLE   = 4,
    TKY_OBJ_LIST    = 5,
    TKY_OBJ_CLOSURE = 6,
    TKY_OBJ_SLAB    = 7,
    TKY_OBJ_ERROR   = 8,
    TKY_OBJ_FIBER   = 9,
    TKY_OBJ_LAYER   = 10,
    TKY_OBJ_REF     = 11,
    TKY_OBJ_BUF     = 12,
    TKY_OBJ_VEC     = 13,
    TKY_OBJ_MAP     = 14,
    TKY_OBJ_DEFERRED  = 15,
    TKY_OBJ_QUEUE     = 16,
    TKY_OBJ_SEMAPHORE = 17,
    TKY_OBJ_SCHEDULE  = 18,
    TKY_OBJ_ARRAY     = 19,
    TKY_OBJ_IMAP      = 20,
    TKY_OBJ_SET       = 21,
    TKY_OBJ_MUT_ARRAY = 22,
    TKY_OBJ_MUT_MAP   = 23,
    TKY_OBJ_MUT_SET   = 24,
    TKY_OBJ_MUT_BUF   = 25
} TkyObjKind;

#define TKY_BUILTIN_IO_ERROR_TAG 900002U
#define TKY_BUILTIN_TIMEOUT_ERROR_TAG 900004U

typedef struct TkyObjHeader TkyObjHeader;

struct TkyObjHeader {
    _Atomic uint64_t rc;
    uint32_t kind;
    uint32_t tag;
    void (*drop_fn)(TkyObjHeader* obj);
};

typedef struct {
    uint32_t tag;
    uint32_t _pad;
    union {
        int64_t i64;
        bool b;
        TkyObjHeader* obj;
    };
} TkyVal;

typedef struct {
    TkyVal value;
} TkyOutcome;

#define TKY_MAX_CAPS 64

typedef struct {
    TkyVal caps[TKY_MAX_CAPS];
} TkyEnv;

/* Fiber context exposed to compiled code */
typedef struct TkyFiberCtx {
    int32_t reductions;
    _Atomic uint32_t cancelled;
    int32_t worker_id;
    _Atomic uint32_t cancel_mask_depth;
    void* fiber;
} TkyFiberCtx;

typedef TkyStatus (*TkyClosureFn)(
    TkyFiberCtx* ctx,
    const TkyEnv* env,
    const TkyVal* captures,
    uint32_t argc,
    const TkyVal* argv,
    TkyOutcome* out
);

/* ---- Value Constructors ---- */

static inline TkyVal tky_unit(void) {
    TkyVal v;
    v.tag = TKY_TAG_UNIT;
    v._pad = 0;
    v.i64 = 0;
    return v;
}

static inline TkyVal tky_int(int64_t x) {
    TkyVal v;
    v.tag = TKY_TAG_INT;
    v._pad = 0;
    v.i64 = x;
    return v;
}

static inline TkyVal tky_bool(bool b) {
    TkyVal v;
    v.tag = TKY_TAG_BOOL;
    v._pad = 0;
    v.i64 = 0;
    v.b = b;
    return v;
}

static inline TkyVal tky_obj(TkyObjHeader* obj) {
    TkyVal v;
    v.tag = TKY_TAG_OBJ;
    v._pad = 0;
    v.obj = obj;
    return v;
}

/* ---- Perceus Thread-Safe Reference Counting ---- */

void tky_obj_drop_slow(TkyObjHeader* obj);

static inline TkyVal tky_retain(TkyVal v) {
    if (v.tag == TKY_TAG_OBJ && v.obj != NULL) {
        atomic_fetch_add_explicit(&v.obj->rc, 1, memory_order_relaxed);
    }
    return v;
}

static inline void tky_release(TkyVal v) {
    if (v.tag == TKY_TAG_OBJ && v.obj != NULL) {
        if (atomic_fetch_sub_explicit(&v.obj->rc, 1, memory_order_acq_rel) == 1) {
            tky_obj_drop_slow(v.obj);
        }
    }
}

static inline bool tky_is_unique(TkyVal v) {
    if (v.tag == TKY_TAG_OBJ && v.obj != NULL) {
        return atomic_load_explicit(&v.obj->rc, memory_order_acquire) == 1;
    }
    return false;
}

int64_t tky_live_allocations(void);
int64_t tky_cow_reuses(void);

/* ---- Safepoint & Cooperative Yield ---- */

#define TKY_REDUCTION_BUDGET 2048

TkyStatus tky_yield_from_safepoint(TkyFiberCtx* ctx);

static inline TkyStatus tky_safepoint(TkyFiberCtx* ctx) {
    if (atomic_load_explicit(&ctx->cancel_mask_depth, memory_order_acquire) == 0 &&
        atomic_load_explicit(&ctx->cancelled, memory_order_acquire) != 0) {
        return TKY_DONE_CANCELLED;
    }
    if (--ctx->reductions <= 0) {
        return tky_yield_from_safepoint(ctx);
    }
    return TKY_DONE_OK;
}

/* ---- Heap Object Constructors & Accessors ---- */

TkyVal tky_str_new(const char* data, size_t len);
TkyVal tky_str_from_cstr(const char* s);
const char* tky_str_cstr(TkyVal v);
size_t tky_str_len(TkyVal v);
TkyVal tky_str_concat(TkyVal a, TkyVal b);
TkyVal tky_int_to_string(int64_t x);
int64_t tky_str_len_i64(TkyVal s);
int64_t tky_str_byte_at(TkyVal s, int64_t idx);
TkyVal tky_str_slice(TkyVal s, int64_t start, int64_t end);
TkyVal tky_str_from_byte(int64_t b);
int64_t tky_str_parse_int(TkyVal s);
bool tky_str_contains(TkyVal hay, TkyVal needle);
bool tky_str_starts_with(TkyVal s, TkyVal prefix);
bool tky_str_ends_with(TkyVal s, TkyVal suffix);
TkyVal tky_str_trim(TkyVal s);
TkyVal tky_str_split(TkyVal s, TkyVal sep);

/* Buf (growable byte & string builder) */
TkyVal tky_buf_new(void);
void tky_buf_push_str(TkyVal buf, TkyVal s);
void tky_buf_push_byte(TkyVal buf, int64_t b);
int64_t tky_buf_len(TkyVal buf);
TkyVal tky_buf_to_string(TkyVal buf);

/* Vec (growable dynamic array with Perceus RC) */
TkyVal tky_vec_new(void);
void tky_vec_push(TkyVal vec, TkyVal val);
TkyVal tky_vec_get(TkyVal vec, int64_t idx);
void tky_vec_set(TkyVal vec, int64_t idx, TkyVal val);
int64_t tky_vec_len(TkyVal vec);
TkyVal tky_vec_to_list(TkyVal vec);

/* Map (legacy string-keyed mutable map with Perceus RC) */
TkyVal tky_map_new(void);
void tky_map_set(TkyVal map, TkyVal key, TkyVal val);
TkyVal tky_map_get_or(TkyVal map, TkyVal key, TkyVal def_val);
bool tky_map_has(TkyVal map, TkyVal key);
void tky_map_remove(TkyVal map, TkyVal key);
TkyVal tky_map_keys(TkyVal map);

/* Immutable Array (Perceus rc == 1 COW in-place reuse) */
TkyVal tky_array_empty(void);
TkyVal tky_array_from_list(TkyVal list);
TkyVal tky_array_to_list(TkyVal arr);
int64_t tky_array_len(TkyVal arr);
TkyVal tky_array_get(TkyVal arr, int64_t idx);
TkyVal tky_array_get_opt(TkyVal arr, int64_t idx);
TkyVal tky_array_push(TkyVal arr, TkyVal val);
TkyVal tky_array_set(TkyVal arr, int64_t idx, TkyVal val);
TkyVal tky_array_slice(TkyVal arr, int64_t start, int64_t end);
TkyVal tky_array_concat(TkyVal a, TkyVal b);
TkyStatus tky_array_map(TkyFiberCtx* ctx, const TkyEnv* env, TkyVal fn_val, TkyVal arr, TkyOutcome* out);
TkyStatus tky_array_fold(TkyFiberCtx* ctx, const TkyEnv* env, TkyVal fn_val, TkyVal init, TkyVal arr, TkyOutcome* out);
TkyStatus tky_array_filter(TkyFiberCtx* ctx, const TkyEnv* env, TkyVal fn_val, TkyVal arr, TkyOutcome* out);

/* Immutable Map k v (Perceus rc == 1 COW in-place reuse, structural keys) */
TkyVal tky_imap_empty(void);
int64_t tky_imap_len(TkyVal map);
bool tky_imap_has(TkyVal map, TkyVal key);
TkyVal tky_imap_get_opt(TkyVal map, TkyVal key);
TkyVal tky_imap_get_or(TkyVal map, TkyVal key, TkyVal def_val);
TkyVal tky_imap_set(TkyVal map, TkyVal key, TkyVal val);
TkyVal tky_imap_remove(TkyVal map, TkyVal key);
TkyVal tky_imap_keys(TkyVal map);
TkyVal tky_imap_values(TkyVal map);
TkyVal tky_imap_entries(TkyVal map);
TkyVal tky_imap_from_list(TkyVal list);
TkyVal tky_imap_to_list(TkyVal map);

/* Immutable Set a (Perceus rc == 1 COW in-place reuse, structural elements) */
TkyVal tky_set_empty(void);
int64_t tky_set_len(TkyVal set);
bool tky_set_has(TkyVal set, TkyVal elem);
TkyVal tky_set_add(TkyVal set, TkyVal elem);
TkyVal tky_set_remove(TkyVal set, TkyVal elem);
TkyVal tky_set_union(TkyVal a, TkyVal b);
TkyVal tky_set_diff(TkyVal a, TkyVal b);
TkyVal tky_set_from_list(TkyVal list);
TkyVal tky_set_to_list(TkyVal set);
TkyVal tky_set_to_array(TkyVal set);

/* MutableArray a */
TkyVal tky_mut_array_new(void);
TkyVal tky_mut_array_with_capacity(int64_t cap);
int64_t tky_mut_array_len(TkyVal arr);
TkyVal tky_mut_array_get(TkyVal arr, int64_t idx);
void tky_mut_array_set(TkyVal arr, int64_t idx, TkyVal val);
void tky_mut_array_push(TkyVal arr, TkyVal val);
TkyVal tky_mut_array_pop(TkyVal arr);
void tky_mut_array_clear(TkyVal arr);
TkyVal tky_mut_array_to_array(TkyVal arr);
TkyVal tky_mut_array_from_array(TkyVal arr);
TkyVal tky_mut_array_to_list(TkyVal arr);
TkyVal tky_mut_array_from_list(TkyVal list);

/* MutableMap k v */
TkyVal tky_mut_map_new(void);
int64_t tky_mut_map_len(TkyVal map);
bool tky_mut_map_has(TkyVal map, TkyVal key);
TkyVal tky_mut_map_get_opt(TkyVal map, TkyVal key);
TkyVal tky_mut_map_get_or(TkyVal map, TkyVal key, TkyVal def_val);
void tky_mut_map_set(TkyVal map, TkyVal key, TkyVal val);
void tky_mut_map_remove(TkyVal map, TkyVal key);
void tky_mut_map_clear(TkyVal map);
TkyVal tky_mut_map_keys(TkyVal map);
TkyVal tky_mut_map_values(TkyVal map);
TkyVal tky_mut_map_to_map(TkyVal map);
TkyVal tky_mut_map_from_map(TkyVal map);

/* MutableSet a */
TkyVal tky_mut_set_new(void);
int64_t tky_mut_set_len(TkyVal set);
bool tky_mut_set_has(TkyVal set, TkyVal elem);
void tky_mut_set_add(TkyVal set, TkyVal elem);
void tky_mut_set_remove(TkyVal set, TkyVal elem);
void tky_mut_set_clear(TkyVal set);
TkyVal tky_mut_set_to_set(TkyVal set);
TkyVal tky_mut_set_from_set(TkyVal set);
TkyVal tky_mut_set_to_list(TkyVal set);

/* MutableBuffer */
TkyVal tky_mut_buf_new(void);
TkyVal tky_mut_buf_with_capacity(int64_t cap);
int64_t tky_mut_buf_len(TkyVal buf);
int64_t tky_mut_buf_byte_at(TkyVal buf, int64_t idx);
void tky_mut_buf_push_byte(TkyVal buf, int64_t b);
void tky_mut_buf_push_str(TkyVal buf, TkyVal s);
TkyVal tky_mut_buf_slice(TkyVal buf, int64_t start, int64_t end);
void tky_mut_buf_clear(TkyVal buf);
TkyVal tky_mut_buf_to_string(TkyVal buf);
TkyVal tky_mut_buf_from_string(TkyVal s);

/* Fs, Env, Proc */
void tky_set_args(int argc, char** argv);
TkyStatus tky_fs_read_file(TkyVal path, TkyOutcome* out);
TkyStatus tky_fs_write_file(TkyVal path, TkyVal content, TkyOutcome* out);
TkyStatus tky_fs_write_buf(TkyVal path, TkyVal buf, TkyOutcome* out);
TkyStatus tky_fs_write_buffer(TkyVal path, TkyVal buf, TkyOutcome* out);
TkyStatus tky_fs_list_dir(TkyVal path, TkyOutcome* out);
bool tky_fs_is_dir(TkyVal path);
bool tky_fs_exists(TkyVal path);
TkyStatus tky_fs_mkdir_all(TkyVal path, TkyOutcome* out);
TkyVal tky_env_args(void);
TkyVal tky_env_get_or(TkyVal key, TkyVal def_val);
TkyStatus tky_proc_run(TkyVal prog, TkyVal args_list, TkyOutcome* out);
TkyStatus tky_proc_capture(TkyVal prog, TkyVal args_list, TkyOutcome* out);

bool tky_val_eq(TkyVal a, TkyVal b);

/* Record / ADT / Tuple / Error (all share uniform field-array layout) */
TkyVal tky_box_new(uint32_t kind, uint32_t tag, uint32_t nfields, const TkyVal* fields);
uint32_t tky_box_tag(TkyVal v);
uint32_t tky_box_len(TkyVal v);
TkyVal tky_box_get(TkyVal v, uint32_t idx); /* returns retained value */

/* List */
TkyVal tky_list_new(uint32_t len, const TkyVal* elems);
int64_t tky_list_len(TkyVal list);
TkyVal tky_list_get(TkyVal list, int64_t idx); /* returns retained value */
TkyStatus tky_list_map(TkyFiberCtx* ctx, const TkyEnv* env, TkyVal fn_val, TkyVal list, TkyOutcome* out);
TkyStatus tky_list_fold(TkyFiberCtx* ctx, const TkyEnv* env, TkyVal fn_val, TkyVal init, TkyVal list, TkyOutcome* out);

/* Closure */
TkyVal tky_closure_new(TkyClosureFn fn, uint32_t ncaptures, const TkyVal* captures);
TkyStatus tky_closure_call(
    TkyFiberCtx* ctx,
    const TkyEnv* env,
    TkyVal closure,
    uint32_t argc,
    const TkyVal* argv,
    TkyOutcome* out
);

/* Layer & Evidence Passing */
TkyVal tky_layer_single(uint32_t cap_slot, TkyVal vtable);
TkyVal tky_layer_effect(uint32_t cap_slot, TkyVal build_fn);
TkyVal tky_layer_scoped(uint32_t cap_slot, TkyVal acquire_fn, TkyVal release_fn, TkyVal make_fn);
TkyVal tky_layer_merge(TkyVal base, TkyVal other);
void tky_env_apply_layer(TkyEnv* dst, const TkyEnv* src, TkyVal layer);
TkyStatus tky_layer_provide(TkyFiberCtx* ctx, const TkyEnv* env, TkyVal layer, TkyVal body_thunk, TkyOutcome* out);
TkyVal tky_env_get_cap_op(const TkyEnv* env, uint32_t cap_slot, uint32_t op_idx);

/* Slab (IBSL v1: 64-byte aligned header + 8-byte aligned payload) */
typedef struct __attribute__((aligned(64))) {
    TkyObjHeader hdr;
    char magic[4];
    uint32_t version;
    uint64_t len;
    uint64_t elem_size;
    uint8_t _pad[16];
    int64_t data[];
} TkySlab;

_Static_assert(sizeof(TkySlab) == 64, "IBSL v1 header must be 64 bytes");

TkyVal tky_slab_from_list(TkyVal list);
TkyVal tky_slab_from_i64_slice(const int64_t* data, uint64_t len);
int64_t tky_slab_len(TkyVal slab);
int64_t tky_slab_get(TkyVal slab, int64_t idx);

/* Atomic Ref (for safe cross-fiber counters/tests) */
TkyVal tky_ref_new(int64_t init);
int64_t tky_ref_get(TkyVal r);
void tky_ref_set(TkyVal r, int64_t v);
int64_t tky_ref_inc(TkyVal r);

/* ---- Builtin IO, Clock, Fibers, Scope, Test ---- */

void tky_io_println(TkyVal s);
void tky_io_print(TkyVal s);
void tky_io_eprintln(TkyVal s);
TkyStatus tky_io_read_line(TkyOutcome* out);
TkyStatus tky_io_read_bytes(int64_t n, TkyOutcome* out);
int64_t tky_clock_now_ms(void);
TkyStatus tky_clock_sleep_ms(TkyFiberCtx* ctx, int64_t ms);
TkyStatus tky_fiber_yield_now(TkyFiberCtx* ctx);
int64_t tky_fiber_worker_id(TkyFiberCtx* ctx);

TkyStatus tky_fiber_fork(TkyFiberCtx* ctx, const TkyEnv* env, TkyVal thunk, TkyOutcome* out);
TkyStatus tky_fiber_join(TkyFiberCtx* ctx, TkyVal fiber_val, TkyOutcome* out);
TkyStatus tky_fiber_zip(TkyFiberCtx* ctx, const TkyEnv* env, TkyVal left_thunk, TkyVal right_thunk, TkyOutcome* out);
TkyStatus tky_fiber_all(TkyFiberCtx* ctx, const TkyEnv* env, TkyVal thunk_list, TkyOutcome* out);
TkyStatus tky_fiber_race(TkyFiberCtx* ctx, const TkyEnv* env, TkyVal left_thunk, TkyVal right_thunk, TkyOutcome* out);
TkyStatus tky_clock_timeout(TkyFiberCtx* ctx, const TkyEnv* env, int64_t ms, TkyVal thunk, TkyOutcome* out);

TkyStatus tky_scope_acquire_release(
    TkyFiberCtx* ctx,
    const TkyEnv* env,
    TkyVal acquire_thunk,
    TkyVal release_fn,
    TkyVal use_fn,
    TkyOutcome* out
);
TkyStatus tky_scope_ensuring(
    TkyFiberCtx* ctx,
    const TkyEnv* env,
    TkyVal body_thunk,
    TkyVal finalizer_thunk,
    TkyOutcome* out
);
TkyStatus tky_scope_on_interrupt(
    TkyFiberCtx* ctx,
    const TkyEnv* env,
    TkyVal body_thunk,
    TkyVal interrupt_thunk,
    TkyOutcome* out
);

/* Schedule & Retry */
TkyVal tky_schedule_recurs(int64_t n);
TkyVal tky_schedule_spaced(int64_t ms);
TkyVal tky_schedule_exponential(int64_t base_ms);
TkyVal tky_schedule_max_retries(int64_t n, TkyVal sched);
TkyStatus tky_schedule_retry(TkyFiberCtx* ctx, const TkyEnv* env, TkyVal sched, TkyVal thunk, TkyOutcome* out);

/* Fiber-parking Synchronization Primitives */
TkyVal tky_deferred_make(void);
bool tky_deferred_succeed(TkyVal d, TkyVal v);
TkyStatus tky_deferred_await(TkyFiberCtx* ctx, TkyVal d, TkyOutcome* out);

TkyVal tky_queue_bounded(int64_t cap);
TkyVal tky_queue_unbounded(void);
TkyStatus tky_queue_offer(TkyFiberCtx* ctx, TkyVal q, TkyVal v);
TkyStatus tky_queue_take(TkyFiberCtx* ctx, TkyVal q, TkyOutcome* out);
int64_t tky_queue_size(TkyVal q);

TkyVal tky_semaphore_make(int64_t permits);
TkyStatus tky_semaphore_with_permits(
    TkyFiberCtx* ctx,
    const TkyEnv* env,
    TkyVal sem,
    int64_t permits,
    TkyVal thunk,
    TkyOutcome* out
);

void tky_test_assert_eq(TkyVal a, TkyVal b);
void tky_test_assert_true(bool cond);

/* ---- Runtime Entry Point ---- */
typedef TkyStatus (*TkyMainFn)(TkyFiberCtx* ctx, const TkyEnv* env, TkyOutcome* out);
int tky_runtime_run(TkyMainFn entry);

/* ---- Pointer/Scalar ABI Wrappers for Direct Native Codegen (Cranelift) ---- */
void tky_cl_retain_into(TkyVal* dst, const TkyVal* src);
void tky_cl_move_into(TkyVal* dst, TkyVal* src);
void tky_cl_release(TkyVal* v);
TkyStatus tky_cl_safepoint(TkyFiberCtx* ctx);
void tky_cl_str_new(TkyVal* dst, const char* data, size_t len);
void tky_cl_str_from_cstr(TkyVal* dst, const char* s);
const char* tky_cl_str_cstr(const TkyVal* v);
void tky_cl_str_concat(TkyVal* dst, const TkyVal* a, const TkyVal* b);
int64_t tky_cl_str_len_i64(const TkyVal* s);
int64_t tky_cl_str_byte_at(const TkyVal* s, int64_t idx);
void tky_cl_str_slice(TkyVal* dst, const TkyVal* s, int64_t start, int64_t end);
void tky_cl_str_from_byte(TkyVal* dst, int64_t b);
int64_t tky_cl_str_parse_int(const TkyVal* s);
uint8_t tky_cl_str_contains(const TkyVal* hay, const TkyVal* needle);
uint8_t tky_cl_str_starts_with(const TkyVal* s, const TkyVal* prefix);
uint8_t tky_cl_str_ends_with(const TkyVal* s, const TkyVal* suffix);
void tky_cl_str_trim(TkyVal* dst, const TkyVal* s);
void tky_cl_str_split(TkyVal* dst, const TkyVal* s, const TkyVal* sep);
void tky_cl_buf_new(TkyVal* dst);
void tky_cl_buf_push_str(const TkyVal* buf, const TkyVal* s);
void tky_cl_buf_push_byte(const TkyVal* buf, int64_t b);
int64_t tky_cl_buf_len(const TkyVal* buf);
void tky_cl_buf_to_string(TkyVal* dst, const TkyVal* buf);
void tky_cl_vec_new(TkyVal* dst);
void tky_cl_vec_push(const TkyVal* vec, const TkyVal* val);
void tky_cl_vec_get(TkyVal* dst, const TkyVal* vec, int64_t idx);
void tky_cl_vec_set(const TkyVal* vec, int64_t idx, const TkyVal* val);
int64_t tky_cl_vec_len(const TkyVal* vec);
void tky_cl_vec_to_list(TkyVal* dst, const TkyVal* vec);
void tky_cl_map_new(TkyVal* dst);
void tky_cl_map_set(const TkyVal* map, const TkyVal* key, const TkyVal* val);
void tky_cl_map_get_or(TkyVal* dst, const TkyVal* map, const TkyVal* key, const TkyVal* def_val);
uint8_t tky_cl_map_has(const TkyVal* map, const TkyVal* key);
void tky_cl_map_remove(const TkyVal* map, const TkyVal* key);
void tky_cl_map_keys(TkyVal* dst, const TkyVal* map);
TkyStatus tky_cl_fs_read_file(const TkyVal* path, TkyOutcome* out);
TkyStatus tky_cl_fs_write_file(const TkyVal* path, const TkyVal* content, TkyOutcome* out);
TkyStatus tky_cl_fs_write_buf(const TkyVal* path, const TkyVal* buf, TkyOutcome* out);
TkyStatus tky_cl_fs_write_buffer(const TkyVal* path, const TkyVal* buf, TkyOutcome* out);
int64_t tky_cl_cow_reuses(void);
void tky_cl_array_empty(TkyVal* dst);
void tky_cl_array_from_list(TkyVal* dst, const TkyVal* list);
void tky_cl_array_to_list(TkyVal* dst, const TkyVal* arr);
int64_t tky_cl_array_len(const TkyVal* arr);
void tky_cl_array_get(TkyVal* dst, const TkyVal* arr, int64_t idx);
void tky_cl_array_get_opt(TkyVal* dst, const TkyVal* arr, int64_t idx);
void tky_cl_array_push(TkyVal* dst, const TkyVal* arr, const TkyVal* val);
void tky_cl_array_set(TkyVal* dst, const TkyVal* arr, int64_t idx, const TkyVal* val);
void tky_cl_array_slice(TkyVal* dst, const TkyVal* arr, int64_t start, int64_t end);
void tky_cl_array_concat(TkyVal* dst, const TkyVal* a, const TkyVal* b);
TkyStatus tky_cl_array_map(TkyFiberCtx* ctx, const TkyEnv* env, const TkyVal* fn_val, const TkyVal* arr, TkyOutcome* out);
TkyStatus tky_cl_array_fold(TkyFiberCtx* ctx, const TkyEnv* env, const TkyVal* fn_val, const TkyVal* init, const TkyVal* arr, TkyOutcome* out);
TkyStatus tky_cl_array_filter(TkyFiberCtx* ctx, const TkyEnv* env, const TkyVal* fn_val, const TkyVal* arr, TkyOutcome* out);
void tky_cl_imap_empty(TkyVal* dst);
int64_t tky_cl_imap_len(const TkyVal* map);
uint8_t tky_cl_imap_has(const TkyVal* map, const TkyVal* key);
void tky_cl_imap_get_opt(TkyVal* dst, const TkyVal* map, const TkyVal* key);
void tky_cl_imap_get_or(TkyVal* dst, const TkyVal* map, const TkyVal* key, const TkyVal* def_val);
void tky_cl_imap_set(TkyVal* dst, const TkyVal* map, const TkyVal* key, const TkyVal* val);
void tky_cl_imap_remove(TkyVal* dst, const TkyVal* map, const TkyVal* key);
void tky_cl_imap_keys(TkyVal* dst, const TkyVal* map);
void tky_cl_imap_values(TkyVal* dst, const TkyVal* map);
void tky_cl_imap_entries(TkyVal* dst, const TkyVal* map);
void tky_cl_imap_from_list(TkyVal* dst, const TkyVal* list);
void tky_cl_imap_to_list(TkyVal* dst, const TkyVal* map);
void tky_cl_set_empty(TkyVal* dst);
int64_t tky_cl_set_len(const TkyVal* set);
uint8_t tky_cl_set_has(const TkyVal* set, const TkyVal* elem);
void tky_cl_set_add(TkyVal* dst, const TkyVal* set, const TkyVal* elem);
void tky_cl_set_remove(TkyVal* dst, const TkyVal* set, const TkyVal* elem);
void tky_cl_set_union(TkyVal* dst, const TkyVal* a, const TkyVal* b);
void tky_cl_set_diff(TkyVal* dst, const TkyVal* a, const TkyVal* b);
void tky_cl_set_from_list(TkyVal* dst, const TkyVal* list);
void tky_cl_set_to_list(TkyVal* dst, const TkyVal* set);
void tky_cl_set_to_array(TkyVal* dst, const TkyVal* set);
void tky_cl_mut_array_new(TkyVal* dst);
void tky_cl_mut_array_with_capacity(TkyVal* dst, int64_t cap);
int64_t tky_cl_mut_array_len(const TkyVal* arr);
void tky_cl_mut_array_get(TkyVal* dst, const TkyVal* arr, int64_t idx);
void tky_cl_mut_array_set(const TkyVal* arr, int64_t idx, const TkyVal* val);
void tky_cl_mut_array_push(const TkyVal* arr, const TkyVal* val);
void tky_cl_mut_array_pop(TkyVal* dst, const TkyVal* arr);
void tky_cl_mut_array_clear(const TkyVal* arr);
void tky_cl_mut_array_to_array(TkyVal* dst, const TkyVal* arr);
void tky_cl_mut_array_from_array(TkyVal* dst, const TkyVal* arr);
void tky_cl_mut_array_to_list(TkyVal* dst, const TkyVal* arr);
void tky_cl_mut_array_from_list(TkyVal* dst, const TkyVal* list);
void tky_cl_mut_map_new(TkyVal* dst);
int64_t tky_cl_mut_map_len(const TkyVal* map);
uint8_t tky_cl_mut_map_has(const TkyVal* map, const TkyVal* key);
void tky_cl_mut_map_get_opt(TkyVal* dst, const TkyVal* map, const TkyVal* key);
void tky_cl_mut_map_get_or(TkyVal* dst, const TkyVal* map, const TkyVal* key, const TkyVal* def_val);
void tky_cl_mut_map_set(const TkyVal* map, const TkyVal* key, const TkyVal* val);
void tky_cl_mut_map_remove(const TkyVal* map, const TkyVal* key);
void tky_cl_mut_map_clear(const TkyVal* map);
void tky_cl_mut_map_keys(TkyVal* dst, const TkyVal* map);
void tky_cl_mut_map_values(TkyVal* dst, const TkyVal* map);
void tky_cl_mut_map_to_map(TkyVal* dst, const TkyVal* map);
void tky_cl_mut_map_from_map(TkyVal* dst, const TkyVal* map);
void tky_cl_mut_set_new(TkyVal* dst);
int64_t tky_cl_mut_set_len(const TkyVal* set);
uint8_t tky_cl_mut_set_has(const TkyVal* set, const TkyVal* elem);
void tky_cl_mut_set_add(const TkyVal* set, const TkyVal* elem);
void tky_cl_mut_set_remove(const TkyVal* set, const TkyVal* elem);
void tky_cl_mut_set_clear(const TkyVal* set);
void tky_cl_mut_set_to_set(TkyVal* dst, const TkyVal* set);
void tky_cl_mut_set_from_set(TkyVal* dst, const TkyVal* set);
void tky_cl_mut_set_to_list(TkyVal* dst, const TkyVal* set);
void tky_cl_mut_buf_new(TkyVal* dst);
void tky_cl_mut_buf_with_capacity(TkyVal* dst, int64_t cap);
int64_t tky_cl_mut_buf_len(const TkyVal* buf);
int64_t tky_cl_mut_buf_byte_at(const TkyVal* buf, int64_t idx);
void tky_cl_mut_buf_push_byte(const TkyVal* buf, int64_t b);
void tky_cl_mut_buf_push_str(const TkyVal* buf, const TkyVal* s);
void tky_cl_mut_buf_slice(TkyVal* dst, const TkyVal* buf, int64_t start, int64_t end);
void tky_cl_mut_buf_clear(const TkyVal* buf);
void tky_cl_mut_buf_to_string(TkyVal* dst, const TkyVal* buf);
void tky_cl_mut_buf_from_string(TkyVal* dst, const TkyVal* s);
TkyStatus tky_cl_fs_list_dir(const TkyVal* path, TkyOutcome* out);
uint8_t tky_cl_fs_is_dir(const TkyVal* path);
uint8_t tky_cl_fs_exists(const TkyVal* path);
TkyStatus tky_cl_fs_mkdir_all(const TkyVal* path, TkyOutcome* out);
void tky_cl_env_args(TkyVal* dst);
void tky_cl_env_get_or(TkyVal* dst, const TkyVal* key, const TkyVal* def_val);
TkyStatus tky_cl_proc_run(const TkyVal* prog, const TkyVal* args_list, TkyOutcome* out);
TkyStatus tky_cl_proc_capture(const TkyVal* prog, const TkyVal* args_list, TkyOutcome* out);
uint8_t tky_cl_str_eq_lit(const TkyVal* v, const char* lit);
void tky_cl_int_to_string(TkyVal* dst, int64_t x);
uint8_t tky_cl_val_eq(const TkyVal* a, const TkyVal* b);
void tky_cl_box_new(TkyVal* dst, uint32_t kind, uint32_t tag, uint32_t nfields, const TkyVal* fields);
void tky_cl_box_get(TkyVal* dst, const TkyVal* target, uint32_t idx);
uint32_t tky_cl_box_tag(const TkyVal* target);
void tky_cl_list_new(TkyVal* dst, uint32_t len, const TkyVal* elems);
int64_t tky_cl_list_len(const TkyVal* list);
void tky_cl_list_get(TkyVal* dst, const TkyVal* list, int64_t idx);
TkyStatus tky_cl_list_map(TkyFiberCtx* ctx, const TkyEnv* env, const TkyVal* fn_val, const TkyVal* list, TkyOutcome* out);
TkyStatus tky_cl_list_fold(TkyFiberCtx* ctx, const TkyEnv* env, const TkyVal* fn_val, const TkyVal* init, const TkyVal* list, TkyOutcome* out);
void tky_cl_closure_new(TkyVal* dst, TkyClosureFn fn, uint32_t ncaptures, const TkyVal* captures);
TkyStatus tky_cl_closure_call(TkyFiberCtx* ctx, const TkyEnv* env, const TkyVal* closure, uint32_t argc, const TkyVal* argv, TkyOutcome* out);
void tky_cl_env_get_cap_op(TkyVal* dst, const TkyEnv* env, uint32_t cap_slot, uint32_t op_idx);
void tky_cl_layer_single(TkyVal* dst, uint32_t cap_slot, const TkyVal* vtable);
void tky_cl_layer_effect(TkyVal* dst, uint32_t cap_slot, const TkyVal* build_fn);
void tky_cl_layer_scoped(TkyVal* dst, uint32_t cap_slot, const TkyVal* acquire_fn, const TkyVal* release_fn, const TkyVal* make_fn);
void tky_cl_layer_merge(TkyVal* dst, const TkyVal* base, const TkyVal* other);
void tky_cl_env_apply_layer(TkyEnv* dst, const TkyEnv* src, const TkyVal* layer);
TkyStatus tky_cl_layer_provide(TkyFiberCtx* ctx, const TkyEnv* env, const TkyVal* layer, const TkyVal* body_thunk, TkyOutcome* out);
void tky_cl_slab_from_list(TkyVal* dst, const TkyVal* list);
int64_t tky_cl_slab_len(const TkyVal* slab);
int64_t tky_cl_slab_get(const TkyVal* slab, int64_t idx);
void tky_cl_ref_new(TkyVal* dst, int64_t init);
int64_t tky_cl_ref_get(const TkyVal* r);
void tky_cl_ref_set(const TkyVal* r, int64_t v);
int64_t tky_cl_ref_inc(const TkyVal* r);
void tky_cl_io_println(const TkyVal* s);
void tky_cl_io_print(const TkyVal* s);
void tky_cl_io_eprintln(const TkyVal* s);
TkyStatus tky_cl_io_read_line(TkyOutcome* out);
TkyStatus tky_cl_io_read_bytes(int64_t n, TkyOutcome* out);
TkyStatus tky_cl_fiber_fork(TkyFiberCtx* ctx, const TkyEnv* env, const TkyVal* thunk, TkyOutcome* out);
TkyStatus tky_cl_fiber_join(TkyFiberCtx* ctx, const TkyVal* fiber_val, TkyOutcome* out);
TkyStatus tky_cl_fiber_zip(TkyFiberCtx* ctx, const TkyEnv* env, const TkyVal* left_thunk, const TkyVal* right_thunk, TkyOutcome* out);
TkyStatus tky_cl_fiber_all(TkyFiberCtx* ctx, const TkyEnv* env, const TkyVal* thunk_list, TkyOutcome* out);
TkyStatus tky_cl_fiber_race(TkyFiberCtx* ctx, const TkyEnv* env, const TkyVal* left_thunk, const TkyVal* right_thunk, TkyOutcome* out);
TkyStatus tky_cl_clock_timeout(TkyFiberCtx* ctx, const TkyEnv* env, int64_t ms, const TkyVal* thunk, TkyOutcome* out);
TkyStatus tky_cl_scope_acquire_release(TkyFiberCtx* ctx, const TkyEnv* env, const TkyVal* acquire_thunk, const TkyVal* release_fn, const TkyVal* use_fn, TkyOutcome* out);
TkyStatus tky_cl_scope_ensuring(TkyFiberCtx* ctx, const TkyEnv* env, const TkyVal* body_thunk, const TkyVal* finalizer_thunk, TkyOutcome* out);
TkyStatus tky_cl_scope_on_interrupt(TkyFiberCtx* ctx, const TkyEnv* env, const TkyVal* body_thunk, const TkyVal* interrupt_thunk, TkyOutcome* out);
void tky_cl_schedule_recurs(TkyVal* dst, int64_t n);
void tky_cl_schedule_spaced(TkyVal* dst, int64_t ms);
void tky_cl_schedule_exponential(TkyVal* dst, int64_t base_ms);
void tky_cl_schedule_max_retries(TkyVal* dst, int64_t n, const TkyVal* sched);
TkyStatus tky_cl_schedule_retry(TkyFiberCtx* ctx, const TkyEnv* env, const TkyVal* sched, const TkyVal* thunk, TkyOutcome* out);
void tky_cl_deferred_make(TkyVal* dst);
uint8_t tky_cl_deferred_succeed(const TkyVal* d, const TkyVal* v);
TkyStatus tky_cl_deferred_await(TkyFiberCtx* ctx, const TkyVal* d, TkyOutcome* out);
void tky_cl_queue_bounded(TkyVal* dst, int64_t cap);
void tky_cl_queue_unbounded(TkyVal* dst);
TkyStatus tky_cl_queue_offer(TkyFiberCtx* ctx, const TkyVal* q, const TkyVal* v);
TkyStatus tky_cl_queue_take(TkyFiberCtx* ctx, const TkyVal* q, TkyOutcome* out);
int64_t tky_cl_queue_size(const TkyVal* q);
void tky_cl_semaphore_make(TkyVal* dst, int64_t permits);
TkyStatus tky_cl_semaphore_with_permits(TkyFiberCtx* ctx, const TkyEnv* env, const TkyVal* sem, int64_t permits, const TkyVal* thunk, TkyOutcome* out);
void tky_cl_test_assert_eq(const TkyVal* a, const TkyVal* b);
void tky_cl_test_assert_true(uint8_t cond);
int tky_cl_main(int argc, char** argv, TkyMainFn entry);

#ifdef __cplusplus
}
#endif

#endif /* TKY_RT_H */
