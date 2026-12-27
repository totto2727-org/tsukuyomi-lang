#ifndef TKY_RT_H
#define TKY_RT_H

#ifndef TKY_RT_STATS
#define TKY_RT_STATS 1
#endif

#include <stdint.h>
#include <stdlib.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdatomic.h>
#include <string.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef enum {
    TKY_DONE_OK = 0,
    TKY_DONE_ERR = 1,
    TKY_DONE_CANCELLED = 2,
    TKY_DONE_EXIT = 3
} TkyStatus;

typedef enum {
    TKY_TAG_UNIT = 0,
    TKY_TAG_INT  = 1,
    TKY_TAG_BOOL = 2,
    TKY_TAG_OBJ  = 3,
    TKY_TAG_F64  = 4,
    TKY_TAG_F32  = 5,
    TKY_TAG_UINT = 6
} TkyTag;

typedef enum {
    TKY_OBJ_STRING  = 1,
    TKY_OBJ_RECORD  = 2,
    TKY_OBJ_ADT     = 3,
    TKY_OBJ_TUPLE   = 4,
    TKY_OBJ_CLOSURE = 6,
    TKY_OBJ_SLAB    = 7,
    TKY_OBJ_ERROR   = 8,
    TKY_OBJ_FIBER   = 9,
    TKY_OBJ_LAYER   = 10,
    TKY_OBJ_REF     = 11,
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
    TKY_OBJ_MUT_BUF   = 25,
    TKY_OBJ_SIMD      = 26
} TkyObjKind;

typedef enum {
    TKY_SIMD_I8  = 0,
    TKY_SIMD_U8  = 1,
    TKY_SIMD_I16 = 2,
    TKY_SIMD_U16 = 3,
    TKY_SIMD_I32 = 4,
    TKY_SIMD_U32 = 5,
    TKY_SIMD_I64 = 6,
    TKY_SIMD_U64 = 7,
    TKY_SIMD_F32 = 8,
    TKY_SIMD_F64 = 9
} TkySimdElem;

#define TKY_BUILTIN_IO_ERROR_TAG 900002U
#define TKY_BUILTIN_TIMEOUT_ERROR_TAG 900004U
#define TKY_BUILTIN_SIMD_BOUNDS_ERROR_TAG 900007U
#define TKY_SIMD_ALIGN 64U

typedef struct TkyObjMeta {
    uint8_t shared;      /* 0 = fiber-local non-atomic RC, 1 = shared atomic RC, 2 = immortal singleton */
    uint8_t pool_class;  /* 0 = heap/aligned, 1..6 = per-worker small-object free-list */
    uint16_t base_offset;/* bytes from allocation base to TkyObjHeader (16 or 64) */
    uint32_t _meta_pad;
    uint64_t _meta_pad2;
} TkyObjMeta;

#define TKY_SHARED_LOCAL 0U
#define TKY_SHARED_ATOMIC 1U
#define TKY_SHARED_IMMORTAL 2U
#define TKY_ADT_UNIT_SINGLETON_COUNT 64U

_Static_assert(sizeof(TkyObjMeta) == 16, "TkyObjMeta must be 16 bytes");

typedef struct TkyObjHeader TkyObjHeader;

struct TkyObjHeader {
    union {
        _Atomic uint64_t rc;
        uint64_t rc_local;
    };
    uint32_t kind;
    uint32_t tag;
    void (*drop_fn)(TkyObjHeader* obj);
};

_Static_assert(sizeof(TkyObjHeader) == 24, "TkyObjHeader must remain 24 bytes");
_Static_assert(offsetof(TkyObjHeader, kind) == 8, "TkyObjHeader.kind offset must be 8");
_Static_assert(offsetof(TkyObjHeader, tag) == 12, "TkyObjHeader.tag offset must be 12");
_Static_assert(offsetof(TkyObjHeader, drop_fn) == 16, "TkyObjHeader.drop_fn offset must be 16");

typedef struct {
    uint32_t tag;
    uint32_t _pad;
    union {
        int64_t i64;
        uint64_t u64;
        double f64;
        float f32;
        bool b;
        TkyObjHeader* obj;
    };
} TkyVal;

_Static_assert(sizeof(TkyVal) == 16, "TkyVal must remain 16 bytes");

/* Uniform Box, Vec (Array / MutableArray), and Buf (MutableBuffer) layouts exposed for inline fast paths */
typedef struct {
    TkyObjHeader hdr;
    uint32_t len;
    TkyVal fields[];
} TkyBox;

_Static_assert(offsetof(TkyBox, len) == 24, "TkyBox.len offset must be 24");
_Static_assert(offsetof(TkyBox, fields) == 32, "TkyBox.fields offset must be 32");

typedef struct {
    TkyObjHeader hdr;
    size_t len;
    char data[];
} TkyString;

_Static_assert(offsetof(TkyString, len) == 24, "TkyString.len offset must be 24");
_Static_assert(offsetof(TkyString, data) == 32, "TkyString.data offset must be 32");

#define TKY_ARRAY_LAYOUT_VAL 0U
#define TKY_ARRAY_LAYOUT_I64 1U
#define TKY_ARRAY_LAYOUT_F64 2U
#define TKY_ARRAY_LAYOUT_I8 3U
#define TKY_ARRAY_LAYOUT_U8 4U
#define TKY_ARRAY_LAYOUT_BOOL 5U
#define TKY_ARRAY_LAYOUT_I16 6U
#define TKY_ARRAY_LAYOUT_U16 7U
#define TKY_ARRAY_LAYOUT_I32 8U
#define TKY_ARRAY_LAYOUT_U32 9U
#define TKY_ARRAY_LAYOUT_F32 10U
#define TKY_ARRAY_LAYOUT_U64 11U
#define TKY_ARRAY_LAYOUT_AOS 12U

#define TKY_AOS_FLAG_HAS_RC 1U

typedef struct TkyAosDesc {
    uint64_t layout_hash;
    uint32_t elem_size;
    uint32_t elem_align;
    uint32_t flags;
    uint32_t _pad;
    void (*drop_elem)(void* elem);
    void (*retain_elem)(const void* elem);
    void (*promote_elem)(void* elem);
    void (*box_elem)(const void* elem, TkyVal* out);
    int32_t (*unbox_elem)(const TkyVal* val, void* out_elem);
    int32_t (*eq_elem)(const void* a, const void* b);
} TkyAosDesc;

_Static_assert(offsetof(TkyAosDesc, layout_hash) == 0, "TkyAosDesc.layout_hash offset must be 0");
_Static_assert(offsetof(TkyAosDesc, elem_size) == 8, "TkyAosDesc.elem_size offset must be 8");
_Static_assert(offsetof(TkyAosDesc, elem_align) == 12, "TkyAosDesc.elem_align offset must be 12");
_Static_assert(offsetof(TkyAosDesc, flags) == 16, "TkyAosDesc.flags offset must be 16");
_Static_assert(offsetof(TkyAosDesc, drop_elem) == 24, "TkyAosDesc.drop_elem offset must be 24");
#if UINTPTR_MAX == 0xffffffffU
_Static_assert(sizeof(TkyAosDesc) == 48, "TkyAosDesc must be 48 bytes on 32-bit");
#else
_Static_assert(sizeof(TkyAosDesc) == 72, "TkyAosDesc must be 72 bytes on 64-bit");
#endif

typedef struct {
    TkyObjHeader hdr;
    size_t len;
    size_t cap;
    TkyVal* data;
} TkyVec;

_Static_assert(offsetof(TkyVec, len) == 24, "TkyVec.len offset must be 24");
_Static_assert(offsetof(TkyVec, cap) == 32, "TkyVec.cap offset must be 32");
_Static_assert(offsetof(TkyVec, data) == 40, "TkyVec.data offset must be 40");

typedef struct {
    TkyObjHeader hdr;
    size_t len;
    size_t cap;
    uint8_t* data;
} TkyBuf;

_Static_assert(offsetof(TkyBuf, len) == 24, "TkyBuf.len offset must be 24");
_Static_assert(offsetof(TkyBuf, cap) == 32, "TkyBuf.cap offset must be 32");
_Static_assert(offsetof(TkyBuf, data) == 40, "TkyBuf.data offset must be 40");

typedef struct {
    TkyVal value;
} TkyOutcome;

#define TKY_MAX_CAPS 256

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
    int32_t fuel;
    int32_t _fuel_pad;
} TkyFiberCtx;

_Static_assert(sizeof(TkyFiberCtx) == 32, "TkyFiberCtx size must be 32");
_Static_assert(offsetof(TkyFiberCtx, cancelled) == 4, "TkyFiberCtx.cancelled offset must be 4");
_Static_assert(offsetof(TkyFiberCtx, worker_id) == 8, "TkyFiberCtx.worker_id offset must be 8");
_Static_assert(offsetof(TkyFiberCtx, cancel_mask_depth) == 12, "TkyFiberCtx.cancel_mask_depth offset must be 12");
_Static_assert(offsetof(TkyFiberCtx, fiber) == 16, "TkyFiberCtx.fiber offset must be 16");
_Static_assert(offsetof(TkyFiberCtx, fuel) == 24, "TkyFiberCtx.fuel offset must be 24");
_Static_assert(offsetof(TkyFiberCtx, _fuel_pad) == 28, "TkyFiberCtx._fuel_pad offset must be 28");

extern _Atomic uint32_t g_tky_ffi_monitor;
void tky_rt_enter_ffi_slow(TkyFiberCtx* ctx);
void tky_rt_exit_ffi_slow(TkyFiberCtx* ctx);
int64_t tky_rt_ffi_handoffs(void);

static inline uint32_t tky_rt_enter_ffi(TkyFiberCtx* ctx) {
    if (__builtin_expect(atomic_load_explicit(&g_tky_ffi_monitor, memory_order_relaxed) == 0U, 1)) {
        return 0U;
    }
    tky_rt_enter_ffi_slow(ctx);
    return 1U;
}

static inline void tky_rt_exit_ffi(TkyFiberCtx* ctx, uint32_t token) {
    if (__builtin_expect(token == 0U, 1)) {
        return;
    }
    tky_rt_exit_ffi_slow(ctx);
}

typedef TkyStatus (*TkyClosureFn)(
    TkyFiberCtx* ctx,
    const TkyEnv* env,
    const TkyVal* captures,
    uint32_t argc,
    const TkyVal* argv,
    TkyOutcome* out
);

/* ---- Hybrid Stackless Coroutine Frame ABI (strictly additive) ---- */

typedef enum {
    TKY_CORO_READY = 0,
    TKY_CORO_SUSPENDED = 1,
    TKY_CORO_TAIL_CALL = 2
} TkyCoroPoll;

typedef struct TkySharedEnv TkySharedEnv;
typedef struct TkyCoroFrame TkyCoroFrame;

typedef TkyCoroPoll (*TkyCoroPollFn)(
    TkyFiberCtx* ctx,
    const TkyEnv* env,
    TkyCoroFrame* frame,
    TkyStatus resume_status,
    TkyVal resume_val,
    TkyStatus* out_status,
    TkyOutcome* out_val
);

typedef void (*TkyCoroDropFn)(TkyCoroFrame* frame);

typedef TkyCoroFrame* (*TkyCoroClosureCreateFn)(
    const TkyVal* captures,
    uint32_t argc,
    const TkyVal* argv
);

struct TkyCoroFrame {
    TkyCoroPollFn resume_fn;
    TkyCoroDropFn drop_fn;
    TkyCoroFrame* parent;
    TkySharedEnv* owned_env;
    int32_t state;
    uint32_t flags;
};

_Static_assert(sizeof(TkyCoroFrame) == 40, "TkyCoroFrame size must be 40");
_Static_assert(offsetof(TkyCoroFrame, resume_fn) == 0, "TkyCoroFrame.resume_fn offset must be 0");
_Static_assert(offsetof(TkyCoroFrame, drop_fn) == 8, "TkyCoroFrame.drop_fn offset must be 8");
_Static_assert(offsetof(TkyCoroFrame, parent) == 16, "TkyCoroFrame.parent offset must be 16");
_Static_assert(offsetof(TkyCoroFrame, owned_env) == 24, "TkyCoroFrame.owned_env offset must be 24");
_Static_assert(offsetof(TkyCoroFrame, state) == 32, "TkyCoroFrame.state offset must be 32");
_Static_assert(offsetof(TkyCoroFrame, flags) == 36, "TkyCoroFrame.flags offset must be 36");

#define TKY_CLOS_FLAG_NONE 0U
#define TKY_CLOS_FLAG_SYNC_SAFE 2U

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

static inline TkyVal tky_uint(uint64_t x) {
    TkyVal v;
    v.tag = TKY_TAG_UINT;
    v._pad = 0;
    v.u64 = x;
    return v;
}

static inline TkyVal tky_f64(double x) {
    TkyVal v;
    v.tag = TKY_TAG_F64;
    v._pad = 0;
    v.f64 = x;
    return v;
}

static inline TkyVal tky_f32(float x) {
    TkyVal v;
    v.tag = TKY_TAG_F32;
    v._pad = 0;
    v.u64 = 0;
    v.f32 = x;
    return v;
}

static inline double tky_f64_from_bits(uint64_t bits) {
    double d;
    memcpy(&d, &bits, sizeof(d));
    return d;
}

static inline uint64_t tky_f64_to_bits(double d) {
    uint64_t bits;
    memcpy(&bits, &d, sizeof(bits));
    return bits;
}

static inline float tky_f32_from_bits(uint32_t bits) {
    float f;
    memcpy(&f, &bits, sizeof(f));
    return f;
}

static inline uint32_t tky_f32_to_bits(float f) {
    uint32_t bits;
    memcpy(&bits, &f, sizeof(bits));
    return bits;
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

/* ---- Perceus Fiber-Local / Atomic Thread-Safe Reference Counting ---- */

void tky_obj_drop_slow(TkyObjHeader* obj);
void tky_rt_retain_obj_shared(TkyObjHeader* obj);
void tky_rt_release_obj_shared(TkyObjHeader* obj);
void tky_promote_shared_obj(TkyObjHeader* obj);
void tky_promote_shared_val(TkyVal v);

static inline TkyObjMeta* tky_obj_meta(const TkyObjHeader* obj) {
    return ((TkyObjMeta*)(uintptr_t)obj) - 1;
}

/* Only for non-null objects known to be local. Never carry this proof
 * across publication, freeze, or an arbitrary callback. */
static inline TkyObjHeader* tky_local_retain_obj(TkyObjHeader* obj) {
    obj->rc_local += 1U;
    return obj;
}

static inline void tky_local_release_obj(TkyObjHeader* obj) {
    if (__builtin_expect(--obj->rc_local == 0U, 0)) {
        tky_obj_drop_slow(obj);
    }
}

#define TKY_HAS_RETAIN_OBJ_VOID 1

static inline void tky_retain_obj_void(TkyObjHeader* obj) {
    if (obj != NULL) {
        uint8_t sh = tky_obj_meta(obj)->shared;
        if (__builtin_expect(sh == TKY_SHARED_LOCAL, 1)) {
            obj->rc_local++;
        } else if (__builtin_expect(sh == TKY_SHARED_ATOMIC, 1)) {
            atomic_fetch_add_explicit(&obj->rc, 1U, memory_order_relaxed);
        }
    }
}

static inline TkyObjHeader* tky_retain_obj(TkyObjHeader* obj) {
    tky_retain_obj_void(obj);
    return obj;
}

static inline void tky_release_obj(TkyObjHeader* obj) {
    if (obj != NULL) {
        uint8_t sh = tky_obj_meta(obj)->shared;
        if (__builtin_expect(sh == TKY_SHARED_LOCAL, 1)) {
            tky_local_release_obj(obj);
        } else if (__builtin_expect(sh == TKY_SHARED_ATOMIC, 1)) {
            if (atomic_fetch_sub_explicit(&obj->rc, 1U, memory_order_acq_rel) == 1U) {
                tky_obj_drop_slow(obj);
            }
        }
    }
}

static inline bool tky_is_unique_obj(const TkyObjHeader* obj) {
    if (obj == NULL) return false;
    uint8_t sh = tky_obj_meta(obj)->shared;
    if (__builtin_expect(sh == TKY_SHARED_LOCAL, 1)) {
        return obj->rc_local == 1U;
    }
    if (__builtin_expect(sh == TKY_SHARED_ATOMIC, 1)) {
        return atomic_load_explicit(&((TkyObjHeader*)(uintptr_t)obj)->rc, memory_order_acquire) == 1U;
    }
    return false;
}

static inline TkyVal tky_retain(TkyVal v) {
    if (v.tag == TKY_TAG_OBJ && v.obj != NULL) {
        tky_retain_obj_void(v.obj);
    }
    return v;
}

static inline void tky_release(TkyVal v) {
    if (v.tag == TKY_TAG_OBJ && v.obj != NULL) {
        tky_release_obj(v.obj);
    }
}

static inline bool tky_is_unique(TkyVal v) {
    if (v.tag == TKY_TAG_OBJ && v.obj != NULL) {
        return tky_is_unique_obj(v.obj);
    }
    return false;
}

int64_t tky_live_allocations(void);
int64_t tky_cow_reuses(void);

/* ---- Safepoint & Cooperative Yield ---- */

#define TKY_REDUCTION_BUDGET 2048
#define TKY_FUEL_BUDGET 4096
#define TKY_SINGLE_FIBER_FUEL_BUDGET 1048576

TkyStatus tky_yield_from_safepoint(TkyFiberCtx* ctx);
TkyStatus tky_safepoint_slow(TkyFiberCtx* ctx);

static inline bool tky_ctx_is_cancelled(const TkyFiberCtx* ctx) {
    return atomic_load_explicit(&((TkyFiberCtx*)(uintptr_t)ctx)->cancel_mask_depth, memory_order_acquire) == 0U &&
           atomic_load_explicit(&((TkyFiberCtx*)(uintptr_t)ctx)->cancelled, memory_order_acquire) != 0U;
}

static inline TkyStatus tky_safepoint_inline(TkyFiberCtx* ctx) {
    if (__builtin_expect(--ctx->fuel <= 0, 0)) {
        return tky_safepoint_slow(ctx);
    }
    return TKY_DONE_OK;
}

static inline TkyStatus tky_safepoint(TkyFiberCtx* ctx) {
    if (tky_ctx_is_cancelled(ctx)) {
        return TKY_DONE_CANCELLED;
    }
    if (--ctx->reductions <= 0) {
        return tky_yield_from_safepoint(ctx);
    }
    return TKY_DONE_OK;
}

/* ---- Trap & Slow-Path Helpers for Inline Checked Ops ---- */

_Noreturn void tky_bounds_trap(const char* kind, int64_t idx, int64_t len);
_Noreturn void tky_div_zero_trap(void);
_Noreturn void tky_oom_abort(const char* context);
_Noreturn void tky_parse_trap(const char* kind, const char* raw, size_t len);
void tky_mut_array_push_slow(TkyVec* v, TkyVal val);
void tky_mut_array_push_i64_slow(TkyVec* v, int64_t val);
void tky_mut_array_push_f64_slow(TkyVec* v, double val);
void tky_mut_buf_push_byte_slow(TkyBuf* b, int64_t byte);
TkyObjHeader* tky_box_new_obj(uint32_t kind, uint32_t tag, uint32_t nfields, const TkyVal* fields);
TkyObjHeader* tky_adt_unit_obj(uint32_t tag);
TkyVal tky_option_none(void);
TkyVal tky_option_some(TkyVal val);

/* ---- Unboxed Option Int (16 B, zero heap allocation when None/Some stays unboxed) ---- */
typedef struct {
    int64_t val;
    uint8_t is_some;
    uint8_t _pad[7];
} TkyOptI64;

_Static_assert(sizeof(TkyOptI64) == 16, "TkyOptI64 must be 16 bytes");

static inline TkyOptI64 tky_opt_i64_none(void) {
    TkyOptI64 o = {0, 0, {0, 0, 0, 0, 0, 0, 0}};
    return o;
}

static inline TkyOptI64 tky_opt_i64_some(int64_t x) {
    TkyOptI64 o = {x, 1, {0, 0, 0, 0, 0, 0, 0}};
    return o;
}

static inline TkyObjHeader* tky_opt_i64_to_obj(TkyOptI64 o) {
    if (!o.is_some) {
        return tky_adt_unit_obj(0U);
    }
    TkyVal field = tky_int(o.val);
    return tky_box_new_obj(TKY_OBJ_ADT, 1U, 1U, &field);
}

static inline TkyVal tky_opt_i64_to_val(TkyOptI64 o) {
    return tky_obj(tky_opt_i64_to_obj(o));
}

static inline TkyOptI64 tky_opt_i64_from_obj(const TkyObjHeader* obj) {
    if (obj != NULL && obj->kind == TKY_OBJ_ADT && obj->tag == 1U) {
        const TkyBox* b = (const TkyBox*)obj;
        if (b->len >= 1U && b->fields[0].tag == TKY_TAG_INT) {
            return tky_opt_i64_some(b->fields[0].i64);
        }
    }
    return tky_opt_i64_none();
}

static inline TkyOptI64 tky_opt_i64_from_val(TkyVal v) {
    if (v.tag == TKY_TAG_OBJ) {
        return tky_opt_i64_from_obj(v.obj);
    }
    return tky_opt_i64_none();
}

static inline bool tky_opt_i64_eq(TkyOptI64 a, TkyOptI64 b) {
    if (a.is_some != b.is_some) {
        return false;
    }
    return !a.is_some || a.val == b.val;
}

static inline int64_t tky_div_i64_checked(int64_t a, int64_t b) {
    if (__builtin_expect(b == 0, 0)) {
        tky_div_zero_trap();
    }
    if (__builtin_expect(a == INT64_MIN && b == -1, 0)) {
        return INT64_MIN;
    }
    return a / b;
}

static inline int64_t tky_mod_i64_checked(int64_t a, int64_t b) {
    if (__builtin_expect(b == 0, 0)) {
        tky_div_zero_trap();
    }
    if (__builtin_expect(a == INT64_MIN && b == -1, 0)) {
        return 0;
    }
    return a % b;
}

static inline int64_t tky_div_i64_nonzero(int64_t a, int64_t b) {
    if (__builtin_expect(a == INT64_MIN && b == -1, 0)) {
        return INT64_MIN;
    }
    return a / b;
}

static inline int64_t tky_mod_i64_nonzero(int64_t a, int64_t b) {
    if (__builtin_expect(a == INT64_MIN && b == -1, 0)) {
        return 0;
    }
    return a % b;
}

static inline int32_t tky_div_i32_checked(int32_t a, int32_t b) {
    if (__builtin_expect(b == 0, 0)) {
        tky_div_zero_trap();
    }
    if (__builtin_expect(a == INT32_MIN && b == -1, 0)) {
        return INT32_MIN;
    }
    return a / b;
}

static inline int32_t tky_mod_i32_checked(int32_t a, int32_t b) {
    if (__builtin_expect(b == 0, 0)) {
        tky_div_zero_trap();
    }
    if (__builtin_expect(a == INT32_MIN && b == -1, 0)) {
        return 0;
    }
    return a % b;
}

static inline int16_t tky_div_i16_checked(int16_t a, int16_t b) {
    if (__builtin_expect(b == 0, 0)) {
        tky_div_zero_trap();
    }
    if (__builtin_expect(a == INT16_MIN && b == -1, 0)) {
        return INT16_MIN;
    }
    return (int16_t)((int32_t)a / (int32_t)b);
}

static inline int16_t tky_mod_i16_checked(int16_t a, int16_t b) {
    if (__builtin_expect(b == 0, 0)) {
        tky_div_zero_trap();
    }
    if (__builtin_expect(a == INT16_MIN && b == -1, 0)) {
        return 0;
    }
    return (int16_t)((int32_t)a % (int32_t)b);
}

static inline int8_t tky_div_i8_checked(int8_t a, int8_t b) {
    if (__builtin_expect(b == 0, 0)) {
        tky_div_zero_trap();
    }
    if (__builtin_expect(a == INT8_MIN && b == -1, 0)) {
        return INT8_MIN;
    }
    return (int8_t)((int32_t)a / (int32_t)b);
}

static inline int8_t tky_mod_i8_checked(int8_t a, int8_t b) {
    if (__builtin_expect(b == 0, 0)) {
        tky_div_zero_trap();
    }
    if (__builtin_expect(a == INT8_MIN && b == -1, 0)) {
        return 0;
    }
    return (int8_t)((int32_t)a % (int32_t)b);
}

static inline uint64_t tky_div_u64_checked(uint64_t a, uint64_t b) {
    if (__builtin_expect(b == 0U, 0)) {
        tky_div_zero_trap();
    }
    return a / b;
}

static inline uint64_t tky_mod_u64_checked(uint64_t a, uint64_t b) {
    if (__builtin_expect(b == 0U, 0)) {
        tky_div_zero_trap();
    }
    return a % b;
}

static inline uint32_t tky_div_u32_checked(uint32_t a, uint32_t b) {
    if (__builtin_expect(b == 0U, 0)) {
        tky_div_zero_trap();
    }
    return a / b;
}

static inline uint32_t tky_mod_u32_checked(uint32_t a, uint32_t b) {
    if (__builtin_expect(b == 0U, 0)) {
        tky_div_zero_trap();
    }
    return a % b;
}

static inline uint16_t tky_div_u16_checked(uint16_t a, uint16_t b) {
    if (__builtin_expect(b == 0U, 0)) {
        tky_div_zero_trap();
    }
    return (uint16_t)((uint32_t)a / (uint32_t)b);
}

static inline uint16_t tky_mod_u16_checked(uint16_t a, uint16_t b) {
    if (__builtin_expect(b == 0U, 0)) {
        tky_div_zero_trap();
    }
    return (uint16_t)((uint32_t)a % (uint32_t)b);
}

static inline uint8_t tky_div_u8_checked(uint8_t a, uint8_t b) {
    if (__builtin_expect(b == 0U, 0)) {
        tky_div_zero_trap();
    }
    return (uint8_t)((uint32_t)a / (uint32_t)b);
}

static inline uint8_t tky_mod_u8_checked(uint8_t a, uint8_t b) {
    if (__builtin_expect(b == 0U, 0)) {
        tky_div_zero_trap();
    }
    return (uint8_t)((uint32_t)a % (uint32_t)b);
}

TkyVal tky_int_unsafe_div(TkyVal a, TkyVal b, int64_t mode);
TkyVal tky_int_unsafe_mod(TkyVal a, TkyVal b, int64_t mode);
TkyVal tky_int_wrapping_shl(TkyVal a, int64_t shift, int64_t mode);
TkyVal tky_int_wrapping_shr(TkyVal a, int64_t shift, int64_t mode);

/* ---- Saturating Float <-> Int Conversions & IEEE 754 Math Helpers ---- */

int64_t tky_f64_to_i64_sat(double x);
uint64_t tky_f64_to_u64_sat(double x);
int32_t tky_f64_to_i32_sat(double x);
uint32_t tky_f64_to_u32_sat(double x);
int64_t tky_f32_to_i64_sat(float x);
uint64_t tky_f32_to_u64_sat(float x);
int32_t tky_f32_to_i32_sat(float x);
uint32_t tky_f32_to_u32_sat(float x);
double tky_f64_floor(double x);
double tky_f64_ceil(double x);
double tky_f64_round(double x);
double tky_f64_trunc(double x);
double tky_f64_abs(double x);
double tky_f64_sqrt(double x);
double tky_f64_min(double a, double b);
double tky_f64_max(double a, double b);
bool tky_f64_is_nan(double x);
bool tky_f64_is_inf(double x);
bool tky_f64_is_finite(double x);
float tky_f32_floor(float x);
float tky_f32_ceil(float x);
float tky_f32_round(float x);
float tky_f32_trunc(float x);
float tky_f32_abs(float x);
float tky_f32_sqrt(float x);
float tky_f32_min(float a, float b);
float tky_f32_max(float a, float b);
bool tky_f32_is_nan(float x);
bool tky_f32_is_inf(float x);
bool tky_f32_is_finite(float x);
TkyVal tky_u64_to_string(uint64_t x);
TkyVal tky_f64_to_string(double x);
TkyVal tky_f64_to_json_string(double x);
double tky_f64_parse(TkyVal s);
TkyVal tky_f64_parse_opt(TkyVal s);
double tky_f64_unsafe_parse(TkyVal s);
TkyVal tky_f32_to_string(float x);
TkyVal tky_f32_to_json_string(float x);
float tky_f32_parse(TkyVal s);
TkyVal tky_f32_parse_opt(TkyVal s);
float tky_f32_unsafe_parse(TkyVal s);

/* ---- Heap Object Constructors & Accessors ---- */

TkyVal tky_str_new(const char* data, size_t len);
TkyVal tky_str_from_cstr(const char* s);
const char* tky_str_cstr(TkyVal v);
size_t tky_str_len(TkyVal v);
TkyVal tky_str_concat(TkyVal a, TkyVal b);
TkyVal tky_int_to_string(int64_t x);
int64_t tky_str_len_i64(TkyVal s);
int64_t tky_str_byte_at(TkyVal s, int64_t idx);
TkyVal tky_str_byte_at_opt(TkyVal s, int64_t idx);
int64_t tky_str_byte_at_or(TkyVal s, int64_t idx, int64_t def_val);
int64_t tky_str_unsafe_byte_at(TkyVal s, int64_t idx);
int64_t tky_str_index_of(TkyVal hay, TkyVal needle);
TkyVal tky_str_slice(TkyVal s, int64_t start, int64_t end);
TkyVal tky_str_slice_opt(TkyVal s, int64_t start, int64_t end);
TkyVal tky_str_slice_clamped(TkyVal s, int64_t start, int64_t end);
TkyVal tky_str_unsafe_slice(TkyVal s, int64_t start, int64_t end);
TkyVal tky_str_from_byte(int64_t b);
int64_t tky_str_parse_int(TkyVal s);
TkyVal tky_str_parse_int_opt(TkyVal s);
int64_t tky_str_parse_int_or(TkyVal s, int64_t def_val);
int64_t tky_str_unsafe_parse_int(TkyVal s);
bool tky_str_contains(TkyVal hay, TkyVal needle);
int64_t tky_str_compare(TkyVal a, TkyVal b);
bool tky_str_starts_with(TkyVal s, TkyVal prefix);
bool tky_str_ends_with(TkyVal s, TkyVal suffix);
TkyVal tky_str_trim(TkyVal s);
TkyVal tky_str_split_array(TkyVal s, TkyVal sep);

/* Immutable Array (Perceus rc == 1 COW in-place reuse) */
TkyVal tky_array_empty(void);
TkyVal tky_array_new(uint32_t len, const TkyVal* elems);
TkyVal tky_array_new_layout(uint32_t len, const TkyVal* elems, uint32_t layout);
TkyVal tky_array_empty_i64(void);
TkyVal tky_array_empty_f64(void);
int64_t tky_array_len(TkyVal arr);
TkyVal tky_array_get(TkyVal arr, int64_t idx);
TkyVal tky_array_get_opt(TkyVal arr, int64_t idx);
TkyVal tky_array_get_or(TkyVal arr, int64_t idx, TkyVal def_val);
TkyVal tky_array_unsafe_get(TkyVal arr, int64_t idx);
TkyVal tky_array_push(TkyVal arr, TkyVal val);
TkyObjHeader* tky_array_push_i64_obj(TkyObjHeader* obj, int64_t val);
TkyObjHeader* tky_array_push_f64_obj(TkyObjHeader* obj, double val);
TkyVal tky_array_push_i64(TkyVal arr, int64_t val);
TkyVal tky_array_push_f64(TkyVal arr, double val);

TkyVal tky_array_set(TkyVal arr, int64_t idx, TkyVal val);
TkyVal tky_array_set_opt(TkyVal arr, int64_t idx, TkyVal val);
TkyVal tky_array_unsafe_set(TkyVal arr, int64_t idx, TkyVal val);
TkyObjHeader* tky_array_unsafe_set_i64_obj(TkyObjHeader* obj, int64_t idx, int64_t val);
TkyObjHeader* tky_array_unsafe_set_f64_obj(TkyObjHeader* obj, int64_t idx, double val);
TkyVal tky_array_unsafe_set_i64(TkyVal arr, int64_t idx, int64_t val);
TkyVal tky_array_unsafe_set_f64(TkyVal arr, int64_t idx, double val);
TkyVal tky_array_set_i64_obj(TkyObjHeader* obj, int64_t idx, int64_t val);
TkyVal tky_array_set_f64_obj(TkyObjHeader* obj, int64_t idx, double val);
TkyVal tky_array_set_i64(TkyVal arr, int64_t idx, int64_t val);
TkyVal tky_array_set_f64(TkyVal arr, int64_t idx, double val);
TkyVal tky_array_empty_aos(const TkyAosDesc* desc);
TkyVal tky_mut_array_new_aos(const TkyAosDesc* desc);
TkyVal tky_mut_array_with_capacity_aos(int64_t cap, const TkyAosDesc* desc);
TkyVal tky_mut_array_from_array_aos(TkyVal arr, const TkyAosDesc* desc);
void tky_mut_array_push_aos_slow(TkyVec* v, const void* elem, const TkyAosDesc* desc);
void tky_mut_array_set_aos_slow(TkyVec* v, int64_t idx, const void* elem, const TkyAosDesc* desc);
TkyObjHeader* tky_array_push_aos_obj(TkyObjHeader* obj, const void* elem, const TkyAosDesc* desc);
TkyVal tky_array_push_aos(TkyVal arr, const void* elem, const TkyAosDesc* desc);
TkyObjHeader* tky_array_unsafe_set_aos_obj(TkyObjHeader* obj, int64_t idx, const void* elem, const TkyAosDesc* desc);
TkyVal tky_array_unsafe_set_aos(TkyVal arr, int64_t idx, const void* elem, const TkyAosDesc* desc);
TkyVal tky_array_set_aos_obj(TkyObjHeader* obj, int64_t idx, const void* elem, const TkyAosDesc* desc);
TkyVal tky_array_set_aos(TkyVal arr, int64_t idx, const void* elem, const TkyAosDesc* desc);
TkyObjHeader* tky_array_ensure_layout_aos_obj(TkyObjHeader* obj, const TkyAosDesc* desc);
TkyVal tky_array_ensure_layout_aos(TkyVal arr, const TkyAosDesc* desc);
void tky_mut_array_ensure_layout_aos_obj_inplace(TkyObjHeader* obj, const TkyAosDesc* desc);
void tky_mut_array_ensure_layout_aos_inplace(TkyVal arr, const TkyAosDesc* desc);
int32_t tky_vec_get_aos_slow_obj(const TkyObjHeader* obj, int64_t idx, void* out_elem, const TkyAosDesc* desc);
void tky_vec_read_val_obj_out(const TkyObjHeader* obj, int64_t idx, TkyVal* out);
TkyVal tky_array_slice(TkyVal arr, int64_t start, int64_t end);
TkyVal tky_array_slice_opt(TkyVal arr, int64_t start, int64_t end);
TkyVal tky_array_slice_clamped(TkyVal arr, int64_t start, int64_t end);
TkyVal tky_array_unsafe_slice(TkyVal arr, int64_t start, int64_t end);
TkyVal tky_array_concat(TkyVal a, TkyVal b);
TkyVal tky_array_concat_chunks(TkyVal chunks);
TkyStatus tky_array_map(TkyFiberCtx* ctx, const TkyEnv* env, TkyVal fn_val, TkyVal arr, TkyOutcome* out);
TkyStatus tky_array_fold(TkyFiberCtx* ctx, const TkyEnv* env, TkyVal fn_val, TkyVal init, TkyVal arr, TkyOutcome* out);
TkyStatus tky_array_filter(TkyFiberCtx* ctx, const TkyEnv* env, TkyVal fn_val, TkyVal arr, TkyOutcome* out);
TkyStatus tky_array_tabulate(TkyFiberCtx* ctx, const TkyEnv* env, int64_t n, TkyVal fn_val, TkyOutcome* out);
TkyStatus tky_array_map_with_index(TkyFiberCtx* ctx, const TkyEnv* env, TkyVal fn_val, TkyVal arr, TkyOutcome* out);
TkyStatus tky_array_parallel_fill(TkyFiberCtx* ctx, const TkyEnv* env, int64_t n, TkyVal fn_val, TkyOutcome* out);
TkyStatus tky_array_parallel_map(TkyFiberCtx* ctx, const TkyEnv* env, TkyVal fn_val, TkyVal arr, TkyOutcome* out);
TkyStatus tky_array_parallel_map_with_index(TkyFiberCtx* ctx, const TkyEnv* env, TkyVal fn_val, TkyVal arr, TkyOutcome* out);
TkyStatus tky_array_parallel_fill_chunked(TkyFiberCtx* ctx, const TkyEnv* env, int64_t chunk_size, int64_t n, TkyVal fn_val, TkyOutcome* out);
TkyStatus tky_array_parallel_map_chunked(TkyFiberCtx* ctx, const TkyEnv* env, int64_t chunk_size, TkyVal fn_val, TkyVal arr, TkyOutcome* out);
TkyStatus tky_array_parallel_map_with_index_chunked(TkyFiberCtx* ctx, const TkyEnv* env, int64_t chunk_size, TkyVal fn_val, TkyVal arr, TkyOutcome* out);

/* Immutable Map k v (Perceus rc == 1 COW in-place reuse, structural keys) */
TkyVal tky_imap_empty(void);
int64_t tky_imap_len(TkyVal map);
bool tky_imap_has(TkyVal map, TkyVal key);
TkyVal tky_imap_get_opt(TkyVal map, TkyVal key);
TkyVal tky_imap_get_or(TkyVal map, TkyVal key, TkyVal def_val);
TkyVal tky_imap_set(TkyVal map, TkyVal key, TkyVal val);
TkyVal tky_imap_remove(TkyVal map, TkyVal key);
TkyVal tky_imap_keys_array(TkyVal map);
TkyVal tky_imap_values_array(TkyVal map);
TkyVal tky_imap_entries_array(TkyVal map);
TkyVal tky_imap_from_array(TkyVal arr);
TkyVal tky_imap_to_array(TkyVal map);

/* Immutable Set a (Perceus rc == 1 COW in-place reuse, structural elements) */
TkyVal tky_set_empty(void);
int64_t tky_set_len(TkyVal set);
bool tky_set_has(TkyVal set, TkyVal elem);
TkyVal tky_set_add(TkyVal set, TkyVal elem);
TkyVal tky_set_remove(TkyVal set, TkyVal elem);
TkyVal tky_set_union(TkyVal a, TkyVal b);
TkyVal tky_set_diff(TkyVal a, TkyVal b);
TkyVal tky_set_from_array(TkyVal arr);
TkyVal tky_set_to_array(TkyVal set);

/* MutableArray a */
TkyVal tky_mut_array_new(void);
TkyVal tky_mut_array_new_i64(void);
TkyVal tky_mut_array_new_f64(void);
TkyVal tky_mut_array_with_capacity(int64_t cap);
TkyVal tky_mut_array_with_capacity_i64(int64_t cap);
TkyVal tky_mut_array_with_capacity_f64(int64_t cap);
int64_t tky_mut_array_len(TkyVal arr);
TkyVal tky_mut_array_get(TkyVal arr, int64_t idx);
TkyVal tky_mut_array_get_opt(TkyVal arr, int64_t idx);
TkyVal tky_mut_array_get_or(TkyVal arr, int64_t idx, TkyVal def_val);
TkyVal tky_mut_array_unsafe_get(TkyVal arr, int64_t idx);
void tky_mut_array_set(TkyVal arr, int64_t idx, TkyVal val);
TkyVal tky_mut_array_set_opt(TkyVal arr, int64_t idx, TkyVal val);
void tky_mut_array_unsafe_set(TkyVal arr, int64_t idx, TkyVal val);
void tky_mut_array_push(TkyVal arr, TkyVal val);
TkyVal tky_mut_array_pop(TkyVal arr);
void tky_mut_array_clear(TkyVal arr);
TkyVal tky_mut_array_to_array(TkyVal arr);
TkyVal tky_mut_array_from_array(TkyVal arr);
TkyVal tky_mut_array_from_array_layout(TkyVal arr, uint32_t layout);

/* MutableMap k v */
TkyVal tky_mut_map_new(void);
TkyVal tky_mut_map_with_capacity(int64_t cap);
int64_t tky_mut_map_len(TkyVal map);
bool tky_mut_map_has(TkyVal map, TkyVal key);
TkyVal tky_mut_map_get_opt(TkyVal map, TkyVal key);
TkyVal tky_mut_map_get_or(TkyVal map, TkyVal key, TkyVal def_val);
void tky_mut_map_set(TkyVal map, TkyVal key, TkyVal val);
void tky_mut_map_remove(TkyVal map, TkyVal key);
void tky_mut_map_clear(TkyVal map);
TkyVal tky_mut_map_keys_array(TkyVal map);
TkyVal tky_mut_map_values_array(TkyVal map);
TkyVal tky_mut_map_to_map(TkyVal map);
TkyVal tky_mut_map_from_map(TkyVal map);

/* MutableSet a */
TkyVal tky_mut_set_new(void);
TkyVal tky_mut_set_with_capacity(int64_t cap);
int64_t tky_mut_set_len(TkyVal set);
bool tky_mut_set_has(TkyVal set, TkyVal elem);
void tky_mut_set_add(TkyVal set, TkyVal elem);
void tky_mut_set_remove(TkyVal set, TkyVal elem);
void tky_mut_set_clear(TkyVal set);
TkyVal tky_mut_set_to_set(TkyVal set);
TkyVal tky_mut_set_from_set(TkyVal set);
TkyVal tky_mut_set_to_array(TkyVal set);

/* MutableBuffer */
TkyVal tky_mut_buf_new(void);
TkyVal tky_mut_buf_with_capacity(int64_t cap);
int64_t tky_mut_buf_len(TkyVal buf);
int64_t tky_mut_buf_byte_at(TkyVal buf, int64_t idx);
TkyVal tky_mut_buf_byte_at_opt(TkyVal buf, int64_t idx);
int64_t tky_mut_buf_byte_at_or(TkyVal buf, int64_t idx, int64_t def_val);
int64_t tky_mut_buf_unsafe_byte_at(TkyVal buf, int64_t idx);
void tky_mut_buf_set_byte(TkyVal buf, int64_t idx, int64_t val);
TkyVal tky_mut_buf_set_byte_opt(TkyVal buf, int64_t idx, int64_t val);
void tky_mut_buf_unsafe_set_byte(TkyVal buf, int64_t idx, int64_t val);
void tky_mut_buf_push_byte(TkyVal buf, int64_t b);
void tky_mut_buf_push_str(TkyVal buf, TkyVal s);
void tky_mut_buf_push_str_slice(TkyVal buf, TkyVal s, int64_t start, int64_t end);
void tky_mut_buf_push_buf_slice(TkyVal buf, TkyVal src, int64_t start, int64_t len);
void tky_mut_buf_push_u32_be(TkyVal buf, int64_t value);
void tky_mut_buf_push_int(TkyVal buf, int64_t n);
TkyVal tky_mut_buf_from_raw(const uint8_t* ptr, size_t len);
TkyVal tky_mut_buf_slice(TkyVal buf, int64_t start, int64_t end);
TkyVal tky_mut_buf_slice_opt(TkyVal buf, int64_t start, int64_t end);
TkyVal tky_mut_buf_slice_clamped(TkyVal buf, int64_t start, int64_t end);
TkyVal tky_mut_buf_unsafe_slice(TkyVal buf, int64_t start, int64_t end);
int64_t tky_mut_buf_index_of_byte(TkyVal buf, int64_t byte_val, int64_t from);
void tky_mut_buf_clear(TkyVal buf);
TkyVal tky_mut_buf_to_string(TkyVal buf);
TkyVal tky_mut_buf_from_string(TkyVal s);

/* Fs, Env, Proc */
void tky_set_args(int argc, char** argv);
TkyStatus tky_fs_read_file(TkyVal path, TkyOutcome* out);
TkyStatus tky_fs_write_file(TkyVal path, TkyVal content, TkyOutcome* out);
TkyStatus tky_fs_write_buffer(TkyVal path, TkyVal buf, TkyOutcome* out);
TkyVal tky_fs_lstat(TkyVal path);
TkyVal tky_fs_stat(TkyVal path);
TkyStatus tky_fs_list_dir_types(TkyVal path, TkyOutcome* out);
TkyStatus tky_fs_list_dir_lstat(TkyVal path, TkyOutcome* out);
TkyStatus tky_fs_read_bytes(TkyVal path, TkyOutcome* out);
bool tky_fs_write_bytes(TkyVal path, TkyVal buf);
bool tky_fs_append_bytes(TkyVal path, TkyVal buf);
TkyStatus tky_fs_list_dir_array(TkyVal path, TkyOutcome* out);
bool tky_fs_is_dir(TkyVal path);
bool tky_fs_exists(TkyVal path);
TkyStatus tky_fs_mkdir_all(TkyVal path, TkyOutcome* out);
TkyStatus tky_fs_remove_all(TkyVal path, TkyOutcome* out);
TkyStatus tky_fs_readlink(TkyVal path, TkyOutcome* out);
TkyStatus tky_fs_chmod(TkyVal path, int64_t mode, TkyOutcome* out);
TkyStatus tky_fs_mkdtemp(TkyVal prefix, TkyOutcome* out);
TkyVal tky_env_args_array(void);
TkyVal tky_env_get_or(TkyVal key, TkyVal def_val);
TkyVal tky_env_entries_array(void);
TkyStatus tky_sys_random_bytes(int64_t count, TkyOutcome* out);
int64_t tky_sys_umask(void);
int64_t tky_sys_uid(void);
int64_t tky_rt_worker_count(void);
int64_t tky_sys_jobs(void);
void tky_proc_set_jobs(int64_t requested);
TkyStatus tky_sys_exit(int64_t code);
TkyStatus tky_proc_run(TkyVal prog, TkyVal args_list, TkyOutcome* out);
TkyStatus tky_proc_capture(TkyVal prog, TkyVal args_list, TkyOutcome* out);
void tky_proc_set_exit_code(int64_t code);
int tky_proc_get_exit_code(void);
bool tky_runtime_main_ok(void);

bool tky_val_eq(TkyVal a, TkyVal b);

/* Record / ADT / Tuple / Error (all share uniform field-array layout) */
TkyVal tky_box_new(uint32_t kind, uint32_t tag, uint32_t nfields, const TkyVal* fields);
uint32_t tky_box_tag(TkyVal v);
uint32_t tky_box_len(TkyVal v);
TkyVal tky_box_get(TkyVal v, uint32_t idx); /* returns retained value */

/* ---- Optional Crypto & Compress Dispatch Helpers ---- */
/* Only generated callers reference the optional crypto archive. */
size_t tky_crypto_bytes(int64_t op, const uint8_t* a, size_t al,
    const uint8_t* b, size_t bl, const uint8_t* c, size_t cl,
    int64_t n, uint8_t* out, size_t cap);

static inline void tky_raw_bytes_view(TkyVal v, const uint8_t** out_ptr, size_t* out_len) {
    TkyVal cur = v;
    for (int depth = 0; depth < 8; ++depth) {
        if (cur.tag != TKY_TAG_OBJ || cur.obj == NULL) {
            break;
        }
        if (cur.obj->kind == TKY_OBJ_STRING) {
            const TkyString* s = (const TkyString*)cur.obj;
            *out_ptr = (const uint8_t*)s->data;
            *out_len = s->len;
            return;
        }
        if (cur.obj->kind == TKY_OBJ_MUT_BUF) {
            const TkyBuf* b = (const TkyBuf*)cur.obj;
            if (b->data == NULL) {
                break;
            }
            *out_ptr = b->data;
            *out_len = b->len;
            return;
        }
        if (cur.obj->kind == TKY_OBJ_RECORD && ((const TkyBox*)cur.obj)->len >= 1U) {
            cur = ((const TkyBox*)cur.obj)->fields[0];
            continue;
        }
        break;
    }
    *out_ptr = (const uint8_t*)"";
    *out_len = 0U;
}

static inline void tky_vec_bytes_read(
    TkyVal arr,
    uint8_t* stack_buf,
    size_t stack_cap,
    uint8_t** out_buf,
    size_t* out_len,
    bool* out_heap
) {
    if (arr.tag != TKY_TAG_OBJ || arr.obj == NULL || arr.obj->kind != TKY_OBJ_ARRAY) {
        *out_buf = stack_buf;
        *out_len = 0U;
        *out_heap = false;
        return;
    }
    const uint8_t layout = arr.obj->tag;
    if (layout != TKY_ARRAY_LAYOUT_I64 && layout != TKY_ARRAY_LAYOUT_VAL) {
        *out_buf = stack_buf;
        *out_len = 0U;
        *out_heap = false;
        return;
    }
    const TkyVec* v = (const TkyVec*)arr.obj;
    const size_t len = v->len;
    if (len > 0U && v->data == NULL) {
        *out_buf = stack_buf;
        *out_len = 0U;
        *out_heap = false;
        return;
    }
    uint8_t* dst = stack_buf;
    bool heap = false;
    if (len > stack_cap) {
        dst = (uint8_t*)malloc(len);
        if (!dst) abort();
        heap = true;
    }
    if (len > 0U) {
        if (layout == TKY_ARRAY_LAYOUT_I64) {
            const int64_t* src = (const int64_t*)v->data;
            for (size_t j = 0U; j < len; ++j) {
                dst[j] = (uint8_t)src[j];
            }
        } else {
            const TkyVal* src = v->data;
            for (size_t j = 0U; j < len; ++j) {
                dst[j] = (src[j].tag == TKY_TAG_INT) ? (uint8_t)src[j].i64 : 0U;
            }
        }
    }
    *out_buf = dst;
    *out_len = len;
    *out_heap = heap;
}

static inline TkyVal tky_bytes_to_array_fast(const uint8_t* src, size_t len) {
    if (len == 0U || src == NULL) {
        return tky_array_empty();
    }
    if (len > (size_t)INT64_MAX) abort();
    TkyVal m = tky_mut_array_with_capacity((int64_t)len);
    TkyVec* vec = (m.tag == TKY_TAG_OBJ && m.obj != NULL && m.obj->kind == TKY_OBJ_MUT_ARRAY)
        ? (TkyVec*)m.obj : NULL;
    if (vec != NULL && vec->hdr.tag == TKY_ARRAY_LAYOUT_VAL && vec->cap >= len && vec->data != NULL) {
        for (size_t i = 0U; i < len; ++i) {
            vec->data[i] = tky_int((int64_t)src[i]);
        }
        vec->len = len;
    } else {
        for (size_t i = 0U; i < len; ++i) {
            tky_mut_array_push(m, tky_int((int64_t)src[i]));
        }
    }
    TkyVal res = tky_mut_array_to_array(m);
    tky_release(m);
    return res;
}

static inline TkyVal tky_crypto_dispatch(int64_t op, TkyVal a, TkyVal b, TkyVal c, int64_t n) {
    const TkyVal args[3] = {a, b, c};
    uint8_t stack_in[3][256];
    size_t lens[3];
    uint8_t* data[3];
    bool heap[3];
    for (size_t i = 0U; i < 3U; ++i) {
        tky_vec_bytes_read(args[i], stack_in[i], sizeof(stack_in[i]), &data[i], &lens[i], &heap[i]);
    }
    const size_t cap = op == 9 ? 8160U : op == 13 ? 1024U : 64U;
    uint8_t out_stack[1024];
    bool out_heap = cap > sizeof(out_stack);
    uint8_t* out = out_heap ? (uint8_t*)malloc(cap) : out_stack;
    if (!out) abort();
    size_t len = tky_crypto_bytes(op, data[0], lens[0], data[1], lens[1],
                                  data[2], lens[2], n, out, cap);
    for (size_t i = 0U; i < 3U; ++i) {
        if (heap[i]) free(data[i]);
    }
    static const size_t required[] = {0, 32, 64, 32, 64, 1, 0, 64, 1, 0, 16, 20, 64};
    if (len > cap || (op >= 1 && op <= 12 && required[op] && len != required[op])) abort();
    TkyVal result = tky_bytes_to_array_fast(out, len);
    if (out_heap) free(out);
    return result;
}

static inline TkyVal tky_crypto_dispatch_raw(int64_t op, TkyVal a, TkyVal b, TkyVal c, int64_t n) {
    const uint8_t* p[3];
    size_t l[3];
    tky_raw_bytes_view(a, &p[0], &l[0]);
    tky_raw_bytes_view(b, &p[1], &l[1]);
    tky_raw_bytes_view(c, &p[2], &l[2]);
    const size_t cap = op == 9 ? 8160U : op == 13 ? 1024U : 64U;
    uint8_t out_stack[1024];
    bool out_heap = cap > sizeof(out_stack);
    uint8_t* out = out_heap ? (uint8_t*)malloc(cap) : out_stack;
    if (!out) abort();
    size_t len = tky_crypto_bytes(op, p[0], l[0], p[1], l[1], p[2], l[2], n, out, cap);
    static const size_t required[] = {0, 32, 64, 32, 64, 1, 0, 64, 1, 0, 16, 20, 64};
    if (len > cap || (op >= 1 && op <= 12 && required[op] && len != required[op])) abort();
    TkyVal s = tky_str_new((const char*)out, len);
    if (out_heap) free(out);
    TkyVal rec = tky_box_new(TKY_OBJ_RECORD, 0U, 1U, &s);
    tky_release(s);
    return rec;
}

/* Only generated callers reference the optional compress archive. */
int32_t tky_compress_dispatch_raw(int64_t op, const uint8_t* input, size_t input_len,
    int64_t limit, uint8_t** out_ptr, size_t* out_len);
void tky_compress_free(uint8_t* ptr, size_t len);

static inline TkyVal tky_compress_dispatch(int64_t op, TkyVal data, int64_t limit) {
    uint8_t stack_in[512];
    uint8_t* in_buf = stack_in;
    size_t in_len = 0U;
    bool in_heap = false;
    tky_vec_bytes_read(data, stack_in, sizeof(stack_in), &in_buf, &in_len, &in_heap);
    uint8_t* out_ptr = NULL;
    size_t out_len = 0U;
    int32_t status = tky_compress_dispatch_raw(op, in_buf, in_len, limit, &out_ptr, &out_len);
    if (in_heap) free(in_buf);
    const size_t payload_len = (status == 0 && out_ptr != NULL) ? out_len : 0U;
    if (payload_len >= (size_t)INT64_MAX) abort();
    const size_t needed = payload_len + 1U;
    TkyVal m = tky_mut_array_with_capacity((int64_t)needed);
    TkyVec* vec = (m.tag == TKY_TAG_OBJ && m.obj != NULL && m.obj->kind == TKY_OBJ_MUT_ARRAY)
        ? (TkyVec*)m.obj : NULL;
    if (vec != NULL && vec->hdr.tag == TKY_ARRAY_LAYOUT_VAL && vec->cap >= needed && vec->data != NULL) {
        vec->data[0] = tky_int((int64_t)status);
        for (size_t i = 0U; i < payload_len; ++i) {
            vec->data[i + 1U] = tky_int((int64_t)out_ptr[i]);
        }
        vec->len = needed;
    } else {
        tky_mut_array_push(m, tky_int((int64_t)status));
        for (size_t i = 0U; i < payload_len; ++i) {
            tky_mut_array_push(m, tky_int((int64_t)out_ptr[i]));
        }
    }
    tky_compress_free(out_ptr, out_len);
    TkyVal result = tky_mut_array_to_array(m);
    tky_release(m);
    return result;
}

static inline TkyVal tky_compress_dispatch_raw_bytes(int64_t op, TkyVal data, int64_t limit) {
    const uint8_t* in_ptr = NULL;
    size_t in_len = 0U;
    tky_raw_bytes_view(data, &in_ptr, &in_len);
    uint8_t* out_ptr = NULL;
    size_t out_len = 0U;
    int32_t status = tky_compress_dispatch_raw(op, in_ptr, in_len, limit, &out_ptr, &out_len);
    TkyVal out_s = (status == 0 && out_ptr != NULL && out_len > 0U)
        ? tky_str_new((const char*)out_ptr, out_len)
        : tky_str_new("", 0U);
    tky_compress_free(out_ptr, out_len);
    TkyVal fields[2] = { tky_int((int64_t)status), out_s };
    TkyVal tup = tky_box_new(TKY_OBJ_TUPLE, 0U, 2U, fields);
    tky_release(out_s);
    return tup;
}

/* Closure */
TkyVal tky_closure_new(TkyClosureFn fn, uint32_t ncaptures, const TkyVal* captures);
TkyVal tky_closure_new_coro(
    TkyClosureFn fn,
    TkyCoroClosureCreateFn coro_create_fn,
    uint32_t flags,
    uint32_t ncaptures,
    const TkyVal* captures
);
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
/* MIR uses this reserved index to test whether an optional layer is present. */
#define TKY_CAP_OP_IS_PROVIDED INT32_MAX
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
_Static_assert(offsetof(TkySlab, len) == 32, "TkySlab.len offset must be 32");
_Static_assert(offsetof(TkySlab, data) == 64, "TkySlab.data offset must be 64");

TkyVal tky_slab_from_array(TkyVal arr);
TkyVal tky_slab_from_i64_slice(const int64_t* data, uint64_t len);
int64_t tky_slab_len(TkyVal slab);
int64_t tky_slab_get(TkyVal slab, int64_t idx);
TkyVal tky_slab_get_opt(TkyVal slab, int64_t idx);
int64_t tky_slab_get_or(TkyVal slab, int64_t idx, int64_t def_val);
int64_t tky_slab_unsafe_get(TkyVal slab, int64_t idx);

/* ---- Inline Fast-Path Accessors (Slab, MutableBuffer, Array, MutableArray, Box) ---- */

static inline int64_t tky_slab_len_obj_inline(const TkyObjHeader* obj) {
    return (int64_t)((const TkySlab*)obj)->len;
}

static inline int64_t tky_slab_get_obj_unchecked(const TkyObjHeader* obj, int64_t idx) {
    if (__builtin_expect(((const TkySlab*)obj)->elem_size != sizeof(int64_t), 0)) {
        tky_bounds_trap("Slab", idx, 0);
    }
    const int64_t* restrict data = (const int64_t*)((const uint8_t*)obj + 64);
    return data[idx];
}

static inline int64_t tky_slab_get_obj_inline(const TkyObjHeader* obj, int64_t idx) {
    const TkySlab* s = (const TkySlab*)obj;
    if (__builtin_expect(s->elem_size != sizeof(int64_t), 0)) {
        tky_bounds_trap("Slab", idx, 0);
    }
    if (__builtin_expect((uint64_t)idx >= s->len, 0)) {
        tky_bounds_trap("Slab", idx, (int64_t)s->len);
    }
    return tky_slab_get_obj_unchecked(obj, idx);
}

static inline void tky_slab_set_obj_unchecked(TkyObjHeader* obj, int64_t idx, int64_t val) {
    if (__builtin_expect(((const TkySlab*)obj)->elem_size != sizeof(int64_t), 0)) {
        tky_bounds_trap("Slab", idx, 0);
    }
    int64_t* restrict data = (int64_t*)((uint8_t*)obj + 64);
    data[idx] = val;
}

static inline void tky_slab_set_obj_inline(TkyObjHeader* obj, int64_t idx, int64_t val) {
    TkySlab* s = (TkySlab*)obj;
    if (__builtin_expect(s->elem_size != sizeof(int64_t), 0)) {
        tky_bounds_trap("Slab", idx, 0);
    }
    if (__builtin_expect((uint64_t)idx >= s->len, 0)) {
        tky_bounds_trap("Slab", idx, (int64_t)s->len);
    }
    tky_slab_set_obj_unchecked(obj, idx, val);
}

static inline int64_t tky_slab_len_inline(TkyVal slab) {
    return tky_slab_len_obj_inline(slab.obj);
}

static inline int64_t tky_slab_get_inline(TkyVal slab, int64_t idx) {
    return tky_slab_get_obj_inline(slab.obj, idx);
}

static inline int64_t tky_slab_get_unchecked(TkyVal slab, int64_t idx) {
    return tky_slab_get_obj_unchecked(slab.obj, idx);
}

static inline int64_t tky_slab_get_or_obj_inline(const TkyObjHeader* obj, int64_t idx, int64_t def_val) {
    if (__builtin_expect(obj == NULL || obj->kind != TKY_OBJ_SLAB, 0)) {
        return def_val;
    }
    const TkySlab* s = (const TkySlab*)obj;
    if (__builtin_expect(idx < 0 || s->elem_size != sizeof(int64_t) || (uint64_t)idx >= s->len, 0)) {
        return def_val;
    }
    return tky_slab_get_obj_unchecked(obj, idx);
}

static inline int64_t tky_slab_get_or_inline(TkyVal slab, int64_t idx, int64_t def_val) {
    if (__builtin_expect(slab.tag != TKY_TAG_OBJ || slab.obj == NULL, 0)) {
        return def_val;
    }
    return tky_slab_get_or_obj_inline(slab.obj, idx, def_val);
}

static inline int64_t tky_slab_unsafe_get_obj_inline(const TkyObjHeader* obj, int64_t idx) {
    if (__builtin_expect(obj == NULL || obj->kind != TKY_OBJ_SLAB, 0)) {
        tky_bounds_trap("Slab", idx, 0);
    }
    return tky_slab_get_obj_inline(obj, idx);
}

static inline int64_t tky_slab_unsafe_get_inline(TkyVal slab, int64_t idx) {
    if (__builtin_expect(slab.tag != TKY_TAG_OBJ || slab.obj == NULL || slab.obj->kind != TKY_OBJ_SLAB, 0)) {
        tky_bounds_trap("Slab", idx, 0);
    }
    return tky_slab_get_inline(slab, idx);
}

static inline void tky_slab_set_inline(TkyVal slab, int64_t idx, int64_t val) {
    tky_slab_set_obj_inline(slab.obj, idx, val);
}

static inline void tky_slab_set_unchecked(TkyVal slab, int64_t idx, int64_t val) {
    tky_slab_set_obj_unchecked(slab.obj, idx, val);
}

static inline int64_t tky_str_len_obj_inline(const TkyObjHeader* obj) {
    return obj ? (int64_t)((const TkyString*)obj)->len : 0;
}

static inline int64_t tky_str_byte_at_obj_unchecked(const TkyObjHeader* obj, int64_t idx) {
    const char* restrict data = ((const TkyString*)obj)->data;
    return (int64_t)(unsigned char)data[idx];
}

static inline int64_t tky_str_byte_at_unchecked(TkyVal s, int64_t idx) {
    return tky_str_byte_at_obj_unchecked(s.obj, idx);
}

static inline int64_t tky_str_byte_at_obj_inline(const TkyObjHeader* obj, int64_t idx) {
    if (__builtin_expect(obj == NULL, 0)) {
        return -1;
    }
    const TkyString* s = (const TkyString*)obj;
    if (__builtin_expect((uint64_t)idx >= (uint64_t)s->len, 0)) {
        return -1;
    }
    return tky_str_byte_at_obj_unchecked(obj, idx);
}

static inline int64_t tky_str_byte_at_or_obj_inline(const TkyObjHeader* obj, int64_t idx, int64_t def_val) {
    if (__builtin_expect(obj == NULL || obj->kind != TKY_OBJ_STRING, 0)) {
        return def_val;
    }
    const TkyString* s = (const TkyString*)obj;
    if (__builtin_expect(idx < 0 || (uint64_t)idx >= (uint64_t)s->len, 0)) {
        return def_val;
    }
    return tky_str_byte_at_obj_unchecked(obj, idx);
}

static inline int64_t tky_str_byte_at_or_inline(TkyVal s, int64_t idx, int64_t def_val) {
    if (__builtin_expect(s.tag != TKY_TAG_OBJ || s.obj == NULL, 0)) {
        return def_val;
    }
    return tky_str_byte_at_or_obj_inline(s.obj, idx, def_val);
}

static inline int64_t tky_str_unsafe_byte_at_obj_inline(const TkyObjHeader* obj, int64_t idx) {
    if (__builtin_expect(obj == NULL || obj->kind != TKY_OBJ_STRING, 0)) {
        tky_bounds_trap("String", idx, 0);
    }
    const TkyString* s = (const TkyString*)obj;
    if (__builtin_expect(idx < 0 || (uint64_t)idx >= (uint64_t)s->len, 0)) {
        tky_bounds_trap("String", idx, (int64_t)s->len);
    }
    return tky_str_byte_at_obj_unchecked(obj, idx);
}

static inline int64_t tky_str_unsafe_byte_at_inline(TkyVal s, int64_t idx) {
    if (__builtin_expect(s.tag != TKY_TAG_OBJ || s.obj == NULL, 0)) {
        tky_bounds_trap("String", idx, 0);
    }
    return tky_str_unsafe_byte_at_obj_inline(s.obj, idx);
}

static inline int64_t tky_str_len_inline(TkyVal s) {
    return (s.tag == TKY_TAG_OBJ && s.obj != NULL) ? tky_str_len_obj_inline(s.obj) : 0;
}

static inline int64_t tky_str_byte_at_inline(TkyVal s, int64_t idx) {
    return (s.tag == TKY_TAG_OBJ && s.obj != NULL) ? tky_str_byte_at_obj_inline(s.obj, idx) : -1;
}

static inline int64_t tky_mut_buf_len_obj_inline(const TkyObjHeader* obj) {
    return (int64_t)((const TkyBuf*)obj)->len;
}

static inline int64_t tky_mut_buf_byte_at_obj_unchecked(const TkyObjHeader* obj, int64_t idx) {
    const uint8_t* restrict data = ((const TkyBuf*)obj)->data;
    return (int64_t)data[idx];
}

static inline int64_t tky_mut_buf_byte_at_obj_inline(const TkyObjHeader* obj, int64_t idx) {
    const TkyBuf* b = (const TkyBuf*)obj;
    if (__builtin_expect((uint64_t)idx >= (uint64_t)b->len, 0)) {
        return 0;
    }
    return tky_mut_buf_byte_at_obj_unchecked(obj, idx);
}

static inline int64_t tky_mut_buf_byte_at_or_obj_inline(const TkyObjHeader* obj, int64_t idx, int64_t def_val) {
    if (__builtin_expect(obj == NULL || obj->kind != TKY_OBJ_MUT_BUF, 0)) {
        return def_val;
    }
    const TkyBuf* b = (const TkyBuf*)obj;
    if (__builtin_expect(idx < 0 || (uint64_t)idx >= (uint64_t)b->len, 0)) {
        return def_val;
    }
    return tky_mut_buf_byte_at_obj_unchecked(obj, idx);
}

static inline int64_t tky_mut_buf_byte_at_or_inline(TkyVal buf, int64_t idx, int64_t def_val) {
    if (__builtin_expect(buf.tag != TKY_TAG_OBJ || buf.obj == NULL, 0)) {
        return def_val;
    }
    return tky_mut_buf_byte_at_or_obj_inline(buf.obj, idx, def_val);
}

static inline int64_t tky_mut_buf_unsafe_byte_at_obj_inline(const TkyObjHeader* obj, int64_t idx) {
    if (__builtin_expect(obj == NULL || obj->kind != TKY_OBJ_MUT_BUF, 0)) {
        tky_bounds_trap("MutableBuffer", idx, 0);
    }
    const TkyBuf* b = (const TkyBuf*)obj;
    if (__builtin_expect(idx < 0 || (uint64_t)idx >= (uint64_t)b->len, 0)) {
        tky_bounds_trap("MutableBuffer", idx, (int64_t)b->len);
    }
    return tky_mut_buf_byte_at_obj_unchecked(obj, idx);
}

static inline int64_t tky_mut_buf_unsafe_byte_at_inline(TkyVal buf, int64_t idx) {
    if (__builtin_expect(buf.tag != TKY_TAG_OBJ || buf.obj == NULL, 0)) {
        tky_bounds_trap("MutableBuffer", idx, 0);
    }
    return tky_mut_buf_unsafe_byte_at_obj_inline(buf.obj, idx);
}

static inline void tky_mut_buf_set_byte_obj_unchecked(TkyObjHeader* obj, int64_t idx, int64_t val) {
    uint8_t* restrict data = ((TkyBuf*)obj)->data;
    data[idx] = (uint8_t)(val & 0xFF);
}

static inline void tky_mut_buf_set_byte_obj_inline(TkyObjHeader* obj, int64_t idx, int64_t val) {
    TkyBuf* b = (TkyBuf*)obj;
    if (__builtin_expect((uint64_t)idx >= (uint64_t)b->len, 0)) {
        return;
    }
    tky_mut_buf_set_byte_obj_unchecked(obj, idx, val);
}

static inline void tky_mut_buf_unsafe_set_byte_obj_inline(TkyObjHeader* obj, int64_t idx, int64_t val) {
    if (__builtin_expect(obj == NULL || obj->kind != TKY_OBJ_MUT_BUF, 0)) {
        tky_bounds_trap("MutableBuffer", idx, 0);
    }
    TkyBuf* b = (TkyBuf*)obj;
    if (__builtin_expect(idx < 0 || (uint64_t)idx >= (uint64_t)b->len, 0)) {
        tky_bounds_trap("MutableBuffer", idx, (int64_t)b->len);
    }
    tky_mut_buf_set_byte_obj_unchecked(obj, idx, val);
}

static inline void tky_mut_buf_unsafe_set_byte_inline(TkyVal buf, int64_t idx, int64_t val) {
    if (__builtin_expect(buf.tag != TKY_TAG_OBJ || buf.obj == NULL, 0)) {
        tky_bounds_trap("MutableBuffer", idx, 0);
    }
    tky_mut_buf_unsafe_set_byte_obj_inline(buf.obj, idx, val);
}

static inline void tky_mut_buf_push_byte_obj_inline(TkyObjHeader* obj, int64_t val) {
    TkyBuf* b = (TkyBuf*)obj;
    const size_t len = b->len;
    if (__builtin_expect(len < b->cap, 1)) {
        b->data[len] = (uint8_t)(val & 0xFF);
        b->len = len + 1;
    } else {
        tky_mut_buf_push_byte_slow(b, val);
    }
}

static inline int64_t tky_mut_buf_len_inline(TkyVal buf) {
    return tky_mut_buf_len_obj_inline(buf.obj);
}

static inline int64_t tky_mut_buf_byte_at_inline(TkyVal buf, int64_t idx) {
    return tky_mut_buf_byte_at_obj_inline(buf.obj, idx);
}

static inline int64_t tky_mut_buf_byte_at_unchecked(TkyVal buf, int64_t idx) {
    return tky_mut_buf_byte_at_obj_unchecked(buf.obj, idx);
}

static inline void tky_mut_buf_set_byte_inline(TkyVal buf, int64_t idx, int64_t val) {
    tky_mut_buf_set_byte_obj_inline(buf.obj, idx, val);
}

static inline void tky_mut_buf_set_byte_unchecked(TkyVal buf, int64_t idx, int64_t val) {
    tky_mut_buf_set_byte_obj_unchecked(buf.obj, idx, val);
}

static inline int64_t tky_mut_buf_index_of_byte_obj_inline(const TkyObjHeader* obj, int64_t byte_val, int64_t from) {
    if (__builtin_expect(obj == NULL, 0)) {
        return -1;
    }
    const TkyBuf* b = (const TkyBuf*)obj;
    int64_t n = (int64_t)b->len;
    int64_t start = from < 0 ? 0 : from;
    if (start >= n) {
        return -1;
    }
    int64_t target = byte_val % 256;
    if (target < 0) target += 256;
    const void* hit = memchr(b->data + start, (int)target, (size_t)(n - start));
    return hit ? (int64_t)((const uint8_t*)hit - b->data) : -1;
}

static inline void tky_mut_buf_push_byte_inline(TkyVal buf, int64_t val) {
    tky_mut_buf_push_byte_obj_inline(buf.obj, val);
}

static inline int64_t tky_array_len_obj_inline(const TkyObjHeader* obj) {
    return (int64_t)((const TkyVec*)obj)->len;
}

static inline TkyVal tky_array_get_obj_unchecked(const TkyObjHeader* obj, int64_t idx) {
    const TkyVec* v = (const TkyVec*)obj;
    if (__builtin_expect(obj->tag == TKY_ARRAY_LAYOUT_I64, 0)) {
        const int64_t* restrict data = (const int64_t*)v->data;
        return tky_int(data[idx]);
    }
    if (__builtin_expect(obj->tag == TKY_ARRAY_LAYOUT_F64, 0)) {
        const double* restrict data = (const double*)v->data;
        return tky_f64(data[idx]);
    }
    const TkyVal* restrict data = v->data;
    return tky_retain(data[idx]);
}

static inline TkyVal tky_array_get_obj_inline(const TkyObjHeader* obj, int64_t idx) {
    const TkyVec* v = (const TkyVec*)obj;
    if (__builtin_expect((uint64_t)idx >= (uint64_t)v->len, 0)) {
        return tky_unit();
    }
    return tky_array_get_obj_unchecked(obj, idx);
}

static inline int64_t tky_array_get_i64_obj_unchecked(const TkyObjHeader* obj, int64_t idx) {
    const TkyVec* v = (const TkyVec*)obj;
    if (__builtin_expect(obj->tag == TKY_ARRAY_LAYOUT_I64, 1)) {
        const int64_t* restrict data = (const int64_t*)v->data;
        return data[idx];
    }
    if (__builtin_expect(obj->tag == TKY_ARRAY_LAYOUT_VAL, 1)) {
        const TkyVal* restrict data = v->data;
        return data[idx].i64;
    }
    return 0;
}

static inline int64_t tky_array_get_i64_obj_inline(const TkyObjHeader* obj, int64_t idx) {
    const TkyVec* v = (const TkyVec*)obj;
    if (__builtin_expect((uint64_t)idx >= (uint64_t)v->len, 0)) {
        return 0;
    }
    return tky_array_get_i64_obj_unchecked(obj, idx);
}

static inline double tky_array_get_f64_obj_unchecked(const TkyObjHeader* obj, int64_t idx) {
    const TkyVec* v = (const TkyVec*)obj;
    if (__builtin_expect(obj->tag == TKY_ARRAY_LAYOUT_F64, 1)) {
        const double* restrict data = (const double*)v->data;
        return data[idx];
    }
    if (__builtin_expect(obj->tag == TKY_ARRAY_LAYOUT_VAL, 1)) {
        const TkyVal* restrict data = v->data;
        return data[idx].f64;
    }
    return 0.0;
}

static inline double tky_array_get_f64_obj_inline(const TkyObjHeader* obj, int64_t idx) {
    const TkyVec* v = (const TkyVec*)obj;
    if (__builtin_expect((uint64_t)idx >= (uint64_t)v->len, 0)) {
        return 0.0;
    }
    return tky_array_get_f64_obj_unchecked(obj, idx);
}

static inline TkyOptI64 tky_array_get_i64_opt_obj_inline(const TkyObjHeader* obj, int64_t idx) {
    if (__builtin_expect(obj == NULL || obj->kind != TKY_OBJ_ARRAY, 0)) {
        return tky_opt_i64_none();
    }
    const TkyVec* v = (const TkyVec*)obj;
    if (__builtin_expect(idx < 0 || (uint64_t)idx >= (uint64_t)v->len, 0)) {
        return tky_opt_i64_none();
    }
    return tky_opt_i64_some(tky_array_get_i64_obj_unchecked(obj, idx));
}

static inline TkyVal tky_array_get_f64_opt_obj_inline(const TkyObjHeader* obj, int64_t idx) {
    if (__builtin_expect(obj == NULL || obj->kind != TKY_OBJ_ARRAY, 0)) {
        return tky_option_none();
    }
    const TkyVec* v = (const TkyVec*)obj;
    if (__builtin_expect(idx < 0 || (uint64_t)idx >= (uint64_t)v->len, 0)) {
        return tky_option_none();
    }
    return tky_option_some(tky_f64(tky_array_get_f64_obj_unchecked(obj, idx)));
}

static inline int64_t tky_array_len_inline(TkyVal arr) {
    return tky_array_len_obj_inline(arr.obj);
}

static inline TkyVal tky_array_get_inline(TkyVal arr, int64_t idx) {
    return tky_array_get_obj_inline(arr.obj, idx);
}

static inline TkyVal tky_array_get_unchecked(TkyVal arr, int64_t idx) {
    return tky_array_get_obj_unchecked(arr.obj, idx);
}

static inline TkyVal tky_array_get_or_obj_inline(const TkyObjHeader* obj, int64_t idx, TkyVal def_val) {
    if (__builtin_expect(obj == NULL || obj->kind != TKY_OBJ_ARRAY, 0)) {
        return tky_retain(def_val);
    }
    const TkyVec* v = (const TkyVec*)obj;
    if (__builtin_expect(idx < 0 || (uint64_t)idx >= (uint64_t)v->len, 0)) {
        return tky_retain(def_val);
    }
    return tky_array_get_obj_unchecked(obj, idx);
}

static inline TkyVal tky_array_get_or_inline(TkyVal arr, int64_t idx, TkyVal def_val) {
    if (__builtin_expect(arr.tag != TKY_TAG_OBJ || arr.obj == NULL, 0)) {
        return tky_retain(def_val);
    }
    return tky_array_get_or_obj_inline(arr.obj, idx, def_val);
}

static inline int64_t tky_array_get_or_i64_obj_inline(const TkyObjHeader* obj, int64_t idx, int64_t def_val) {
    if (__builtin_expect(obj == NULL || obj->kind != TKY_OBJ_ARRAY, 0)) {
        return def_val;
    }
    const TkyVec* v = (const TkyVec*)obj;
    if (__builtin_expect(idx < 0 || (uint64_t)idx >= (uint64_t)v->len, 0)) {
        return def_val;
    }
    return tky_array_get_i64_obj_unchecked(obj, idx);
}

static inline double tky_array_get_or_f64_obj_inline(const TkyObjHeader* obj, int64_t idx, double def_val) {
    if (__builtin_expect(obj == NULL || obj->kind != TKY_OBJ_ARRAY, 0)) {
        return def_val;
    }
    const TkyVec* v = (const TkyVec*)obj;
    if (__builtin_expect(idx < 0 || (uint64_t)idx >= (uint64_t)v->len, 0)) {
        return def_val;
    }
    return tky_array_get_f64_obj_unchecked(obj, idx);
}

static inline TkyVal tky_array_unsafe_get_obj_inline(const TkyObjHeader* obj, int64_t idx) {
    if (__builtin_expect(obj == NULL || obj->kind != TKY_OBJ_ARRAY, 0)) {
        tky_bounds_trap("Array", idx, 0);
    }
    const TkyVec* v = (const TkyVec*)obj;
    if (__builtin_expect(idx < 0 || (uint64_t)idx >= (uint64_t)v->len, 0)) {
        tky_bounds_trap("Array", idx, (int64_t)v->len);
    }
    return tky_array_get_obj_unchecked(obj, idx);
}

static inline int64_t tky_array_unsafe_get_i64_obj_inline(const TkyObjHeader* obj, int64_t idx) {
    if (__builtin_expect(obj == NULL || obj->kind != TKY_OBJ_ARRAY, 0)) {
        tky_bounds_trap("Array", idx, 0);
    }
    const TkyVec* v = (const TkyVec*)obj;
    if (__builtin_expect(idx < 0 || (uint64_t)idx >= (uint64_t)v->len, 0)) {
        tky_bounds_trap("Array", idx, (int64_t)v->len);
    }
    return tky_array_get_i64_obj_unchecked(obj, idx);
}

static inline double tky_array_unsafe_get_f64_obj_inline(const TkyObjHeader* obj, int64_t idx) {
    if (__builtin_expect(obj == NULL || obj->kind != TKY_OBJ_ARRAY, 0)) {
        tky_bounds_trap("Array", idx, 0);
    }
    const TkyVec* v = (const TkyVec*)obj;
    if (__builtin_expect(idx < 0 || (uint64_t)idx >= (uint64_t)v->len, 0)) {
        tky_bounds_trap("Array", idx, (int64_t)v->len);
    }
    return tky_array_get_f64_obj_unchecked(obj, idx);
}

static inline TkyVal tky_array_unsafe_get_inline(TkyVal arr, int64_t idx) {
    if (__builtin_expect(arr.tag != TKY_TAG_OBJ || arr.obj == NULL, 0)) {
        tky_bounds_trap("Array", idx, 0);
    }
    return tky_array_unsafe_get_obj_inline(arr.obj, idx);
}

static inline int64_t tky_mut_array_len_obj_inline(const TkyObjHeader* obj) {
    return (int64_t)((const TkyVec*)obj)->len;
}

static inline TkyVal tky_mut_array_get_obj_unchecked(const TkyObjHeader* obj, int64_t idx) {
    const TkyVec* v = (const TkyVec*)obj;
    if (__builtin_expect(obj->tag == TKY_ARRAY_LAYOUT_I64, 0)) {
        const int64_t* restrict data = (const int64_t*)v->data;
        return tky_int(data[idx]);
    }
    if (__builtin_expect(obj->tag == TKY_ARRAY_LAYOUT_F64, 0)) {
        const double* restrict data = (const double*)v->data;
        return tky_f64(data[idx]);
    }
    const TkyVal* restrict data = v->data;
    return tky_retain(data[idx]);
}

static inline TkyVal tky_mut_array_get_obj_inline(const TkyObjHeader* obj, int64_t idx) {
    const TkyVec* v = (const TkyVec*)obj;
    if (__builtin_expect((uint64_t)idx >= (uint64_t)v->len, 0)) {
        return tky_unit();
    }
    return tky_mut_array_get_obj_unchecked(obj, idx);
}

static inline int64_t tky_mut_array_get_i64_obj_unchecked(const TkyObjHeader* obj, int64_t idx) {
    const TkyVec* v = (const TkyVec*)obj;
    if (__builtin_expect(obj->tag == TKY_ARRAY_LAYOUT_I64, 1)) {
        const int64_t* restrict data = (const int64_t*)v->data;
        return data[idx];
    }
    if (__builtin_expect(obj->tag == TKY_ARRAY_LAYOUT_VAL, 1)) {
        const TkyVal* restrict data = v->data;
        return data[idx].i64;
    }
    return 0;
}

static inline int64_t tky_mut_array_get_i64_obj_inline(const TkyObjHeader* obj, int64_t idx) {
    const TkyVec* v = (const TkyVec*)obj;
    if (__builtin_expect((uint64_t)idx >= (uint64_t)v->len, 0)) {
        return 0;
    }
    return tky_mut_array_get_i64_obj_unchecked(obj, idx);
}

static inline double tky_mut_array_get_f64_obj_unchecked(const TkyObjHeader* obj, int64_t idx) {
    const TkyVec* v = (const TkyVec*)obj;
    if (__builtin_expect(obj->tag == TKY_ARRAY_LAYOUT_F64, 1)) {
        const double* restrict data = (const double*)v->data;
        return data[idx];
    }
    if (__builtin_expect(obj->tag == TKY_ARRAY_LAYOUT_VAL, 1)) {
        const TkyVal* restrict data = v->data;
        return data[idx].f64;
    }
    return 0.0;
}

static inline double tky_mut_array_get_f64_obj_inline(const TkyObjHeader* obj, int64_t idx) {
    const TkyVec* v = (const TkyVec*)obj;
    if (__builtin_expect((uint64_t)idx >= (uint64_t)v->len, 0)) {
        return 0.0;
    }
    return tky_mut_array_get_f64_obj_unchecked(obj, idx);
}

static inline TkyOptI64 tky_mut_array_get_i64_opt_obj_inline(const TkyObjHeader* obj, int64_t idx) {
    if (__builtin_expect(obj == NULL || obj->kind != TKY_OBJ_MUT_ARRAY, 0)) {
        return tky_opt_i64_none();
    }
    const TkyVec* v = (const TkyVec*)obj;
    if (__builtin_expect(idx < 0 || (uint64_t)idx >= (uint64_t)v->len, 0)) {
        return tky_opt_i64_none();
    }
    return tky_opt_i64_some(tky_mut_array_get_i64_obj_unchecked(obj, idx));
}

static inline TkyVal tky_mut_array_get_f64_opt_obj_inline(const TkyObjHeader* obj, int64_t idx) {
    if (__builtin_expect(obj == NULL || obj->kind != TKY_OBJ_MUT_ARRAY, 0)) {
        return tky_option_none();
    }
    const TkyVec* v = (const TkyVec*)obj;
    if (__builtin_expect(idx < 0 || (uint64_t)idx >= (uint64_t)v->len, 0)) {
        return tky_option_none();
    }
    return tky_option_some(tky_f64(tky_mut_array_get_f64_obj_unchecked(obj, idx)));
}

static inline void tky_mut_array_set_obj_unchecked(TkyObjHeader* obj, int64_t idx, TkyVal val) {
    TkyVec* v = (TkyVec*)obj;
    if (__builtin_expect(obj->tag != TKY_ARRAY_LAYOUT_VAL, 0)) {
        if (obj->tag == TKY_ARRAY_LAYOUT_I64 && val.tag == TKY_TAG_INT) {
            ((int64_t*)v->data)[idx] = val.i64;
            return;
        }
        if (obj->tag == TKY_ARRAY_LAYOUT_F64 && val.tag == TKY_TAG_F64) {
            ((double*)v->data)[idx] = val.f64;
            return;
        }
        tky_mut_array_set(tky_obj(obj), idx, val);
        return;
    }
    if (val.tag == TKY_TAG_OBJ && __builtin_expect(tky_obj_meta(obj)->shared != TKY_SHARED_LOCAL, 0)) {
        tky_promote_shared_val(val);
    }
    TkyVal nv = tky_retain(val);
    tky_release(v->data[idx]);
    v->data[idx] = nv;
}

static inline void tky_mut_array_set_obj_inline(TkyObjHeader* obj, int64_t idx, TkyVal val) {
    TkyVec* v = (TkyVec*)obj;
    if (__builtin_expect((uint64_t)idx >= (uint64_t)v->len, 0)) {
        return;
    }
    tky_mut_array_set_obj_unchecked(obj, idx, val);
}

static inline void tky_mut_array_set_i64_obj_unchecked(TkyObjHeader* obj, int64_t idx, int64_t val) {
    TkyVec* v = (TkyVec*)obj;
    if (__builtin_expect(obj->tag == TKY_ARRAY_LAYOUT_I64, 1)) {
        int64_t* restrict data = (int64_t*)v->data;
        data[idx] = val;
        return;
    }
    if (__builtin_expect(obj->tag == TKY_ARRAY_LAYOUT_VAL, 1)) {
        TkyVal old = v->data[idx];
        v->data[idx] = tky_int(val);
        if (__builtin_expect(old.tag == TKY_TAG_OBJ, 0)) {
            tky_release_obj(old.obj);
        }
        return;
    }
    tky_mut_array_set(tky_obj(obj), idx, tky_int(val));
}

static inline void tky_mut_array_set_i64_obj_inline(TkyObjHeader* obj, int64_t idx, int64_t val) {
    TkyVec* v = (TkyVec*)obj;
    if (__builtin_expect((uint64_t)idx >= (uint64_t)v->len, 0)) {
        return;
    }
    tky_mut_array_set_i64_obj_unchecked(obj, idx, val);
}

static inline void tky_mut_array_set_f64_obj_unchecked(TkyObjHeader* obj, int64_t idx, double val) {
    TkyVec* v = (TkyVec*)obj;
    if (__builtin_expect(obj->tag == TKY_ARRAY_LAYOUT_F64, 1)) {
        double* restrict data = (double*)v->data;
        data[idx] = val;
        return;
    }
    if (__builtin_expect(obj->tag == TKY_ARRAY_LAYOUT_VAL, 1)) {
        TkyVal old = v->data[idx];
        v->data[idx] = tky_f64(val);
        if (__builtin_expect(old.tag == TKY_TAG_OBJ, 0)) {
            tky_release_obj(old.obj);
        }
        return;
    }
    tky_mut_array_set(tky_obj(obj), idx, tky_f64(val));
}

static inline void tky_mut_array_set_f64_obj_inline(TkyObjHeader* obj, int64_t idx, double val) {
    TkyVec* v = (TkyVec*)obj;
    if (__builtin_expect((uint64_t)idx >= (uint64_t)v->len, 0)) {
        return;
    }
    tky_mut_array_set_f64_obj_unchecked(obj, idx, val);
}

static inline void tky_mut_array_push_obj_inline(TkyObjHeader* obj, TkyVal val) {
    TkyVec* v = (TkyVec*)obj;
    const size_t len = v->len;
    if (__builtin_expect(obj->tag == TKY_ARRAY_LAYOUT_VAL && len < v->cap &&
                         (val.tag != TKY_TAG_OBJ || tky_obj_meta(obj)->shared == TKY_SHARED_LOCAL), 1)) {
        v->data[len] = tky_retain(val);
        v->len = len + 1;
    } else {
        tky_mut_array_push_slow(v, val);
    }
}

static inline void tky_mut_array_push_i64_obj_inline(TkyObjHeader* obj, int64_t val) {
    TkyVec* v = (TkyVec*)obj;
    if (__builtin_expect(obj->tag == TKY_ARRAY_LAYOUT_I64 && v->len < v->cap, 1)) {
        int64_t* restrict data = (int64_t*)v->data;
        data[v->len++] = val;
        return;
    }
    if (__builtin_expect(obj->tag == TKY_ARRAY_LAYOUT_VAL && v->len < v->cap, 0)) {
        v->data[v->len++] = tky_int(val);
        return;
    }
    tky_mut_array_push_i64_slow(v, val);
}

static inline void tky_mut_array_push_f64_obj_inline(TkyObjHeader* obj, double val) {
    TkyVec* v = (TkyVec*)obj;
    if (__builtin_expect(obj->tag == TKY_ARRAY_LAYOUT_F64 && v->len < v->cap, 1)) {
        double* restrict data = (double*)v->data;
        data[v->len++] = val;
        return;
    }
    if (__builtin_expect(obj->tag == TKY_ARRAY_LAYOUT_VAL && v->len < v->cap, 0)) {
        v->data[v->len++] = tky_f64(val);
        return;
    }
    tky_mut_array_push_f64_slow(v, val);
}

static inline int64_t tky_mut_array_len_inline(TkyVal arr) {
    return tky_mut_array_len_obj_inline(arr.obj);
}

static inline TkyVal tky_mut_array_get_inline(TkyVal arr, int64_t idx) {
    return tky_mut_array_get_obj_inline(arr.obj, idx);
}

static inline TkyVal tky_mut_array_get_unchecked(TkyVal arr, int64_t idx) {
    return tky_mut_array_get_obj_unchecked(arr.obj, idx);
}

static inline void tky_mut_array_set_inline(TkyVal arr, int64_t idx, TkyVal val) {
    tky_mut_array_set_obj_inline(arr.obj, idx, val);
}

static inline void tky_mut_array_set_unchecked(TkyVal arr, int64_t idx, TkyVal val) {
    tky_mut_array_set_obj_unchecked(arr.obj, idx, val);
}

static inline void tky_mut_array_push_inline(TkyVal arr, TkyVal val) {
    tky_mut_array_push_obj_inline(arr.obj, val);
}

static inline TkyVal tky_mut_array_get_or_obj_inline(const TkyObjHeader* obj, int64_t idx, TkyVal def_val) {
    if (__builtin_expect(obj == NULL || obj->kind != TKY_OBJ_MUT_ARRAY, 0)) {
        return tky_retain(def_val);
    }
    const TkyVec* v = (const TkyVec*)obj;
    if (__builtin_expect(idx < 0 || (uint64_t)idx >= (uint64_t)v->len, 0)) {
        return tky_retain(def_val);
    }
    return tky_mut_array_get_obj_unchecked(obj, idx);
}

static inline TkyVal tky_mut_array_get_or_inline(TkyVal arr, int64_t idx, TkyVal def_val) {
    if (__builtin_expect(arr.tag != TKY_TAG_OBJ || arr.obj == NULL, 0)) {
        return tky_retain(def_val);
    }
    return tky_mut_array_get_or_obj_inline(arr.obj, idx, def_val);
}

static inline int64_t tky_mut_array_get_or_i64_obj_inline(const TkyObjHeader* obj, int64_t idx, int64_t def_val) {
    if (__builtin_expect(obj == NULL || obj->kind != TKY_OBJ_MUT_ARRAY, 0)) {
        return def_val;
    }
    const TkyVec* v = (const TkyVec*)obj;
    if (__builtin_expect(idx < 0 || (uint64_t)idx >= (uint64_t)v->len, 0)) {
        return def_val;
    }
    return tky_mut_array_get_i64_obj_unchecked(obj, idx);
}

static inline double tky_mut_array_get_or_f64_obj_inline(const TkyObjHeader* obj, int64_t idx, double def_val) {
    if (__builtin_expect(obj == NULL || obj->kind != TKY_OBJ_MUT_ARRAY, 0)) {
        return def_val;
    }
    const TkyVec* v = (const TkyVec*)obj;
    if (__builtin_expect(idx < 0 || (uint64_t)idx >= (uint64_t)v->len, 0)) {
        return def_val;
    }
    return tky_mut_array_get_f64_obj_unchecked(obj, idx);
}

static inline TkyVal tky_mut_array_unsafe_get_obj_inline(const TkyObjHeader* obj, int64_t idx) {
    if (__builtin_expect(obj == NULL || obj->kind != TKY_OBJ_MUT_ARRAY, 0)) {
        tky_bounds_trap("MutableArray", idx, 0);
    }
    const TkyVec* v = (const TkyVec*)obj;
    if (__builtin_expect(idx < 0 || (uint64_t)idx >= (uint64_t)v->len, 0)) {
        tky_bounds_trap("MutableArray", idx, (int64_t)v->len);
    }
    return tky_mut_array_get_obj_unchecked(obj, idx);
}

static inline int64_t tky_mut_array_unsafe_get_i64_obj_inline(const TkyObjHeader* obj, int64_t idx) {
    if (__builtin_expect(obj == NULL || obj->kind != TKY_OBJ_MUT_ARRAY, 0)) {
        tky_bounds_trap("MutableArray", idx, 0);
    }
    const TkyVec* v = (const TkyVec*)obj;
    if (__builtin_expect(idx < 0 || (uint64_t)idx >= (uint64_t)v->len, 0)) {
        tky_bounds_trap("MutableArray", idx, (int64_t)v->len);
    }
    return tky_mut_array_get_i64_obj_unchecked(obj, idx);
}

static inline double tky_mut_array_unsafe_get_f64_obj_inline(const TkyObjHeader* obj, int64_t idx) {
    if (__builtin_expect(obj == NULL || obj->kind != TKY_OBJ_MUT_ARRAY, 0)) {
        tky_bounds_trap("MutableArray", idx, 0);
    }
    const TkyVec* v = (const TkyVec*)obj;
    if (__builtin_expect(idx < 0 || (uint64_t)idx >= (uint64_t)v->len, 0)) {
        tky_bounds_trap("MutableArray", idx, (int64_t)v->len);
    }
    return tky_mut_array_get_f64_obj_unchecked(obj, idx);
}

static inline TkyVal tky_mut_array_unsafe_get_inline(TkyVal arr, int64_t idx) {
    if (__builtin_expect(arr.tag != TKY_TAG_OBJ || arr.obj == NULL, 0)) {
        tky_bounds_trap("MutableArray", idx, 0);
    }
    return tky_mut_array_unsafe_get_obj_inline(arr.obj, idx);
}

static inline void tky_mut_array_unsafe_set_obj_inline(TkyObjHeader* obj, int64_t idx, TkyVal val) {
    if (__builtin_expect(obj == NULL || obj->kind != TKY_OBJ_MUT_ARRAY, 0)) {
        tky_bounds_trap("MutableArray", idx, 0);
    }
    TkyVec* v = (TkyVec*)obj;
    if (__builtin_expect(idx < 0 || (uint64_t)idx >= (uint64_t)v->len, 0)) {
        tky_bounds_trap("MutableArray", idx, (int64_t)v->len);
    }
    tky_mut_array_set_obj_unchecked(obj, idx, val);
}

static inline void tky_mut_array_unsafe_set_i64_obj_inline(TkyObjHeader* obj, int64_t idx, int64_t val) {
    if (__builtin_expect(obj == NULL || obj->kind != TKY_OBJ_MUT_ARRAY, 0)) {
        tky_bounds_trap("MutableArray", idx, 0);
    }
    TkyVec* v = (TkyVec*)obj;
    if (__builtin_expect(idx < 0 || (uint64_t)idx >= (uint64_t)v->len, 0)) {
        tky_bounds_trap("MutableArray", idx, (int64_t)v->len);
    }
    tky_mut_array_set_i64_obj_unchecked(obj, idx, val);
}

static inline void tky_mut_array_unsafe_set_f64_obj_inline(TkyObjHeader* obj, int64_t idx, double val) {
    if (__builtin_expect(obj == NULL || obj->kind != TKY_OBJ_MUT_ARRAY, 0)) {
        tky_bounds_trap("MutableArray", idx, 0);
    }
    TkyVec* v = (TkyVec*)obj;
    if (__builtin_expect(idx < 0 || (uint64_t)idx >= (uint64_t)v->len, 0)) {
        tky_bounds_trap("MutableArray", idx, (int64_t)v->len);
    }
    tky_mut_array_set_f64_obj_unchecked(obj, idx, val);
}

static inline void tky_mut_array_unsafe_set_inline(TkyVal arr, int64_t idx, TkyVal val) {
    if (__builtin_expect(arr.tag != TKY_TAG_OBJ || arr.obj == NULL, 0)) {
        tky_bounds_trap("MutableArray", idx, 0);
    }
    tky_mut_array_unsafe_set_obj_inline(arr.obj, idx, val);
}

static inline uint32_t tky_box_tag_obj_inline(const TkyObjHeader* obj) {
    return obj ? obj->tag : 0U;
}

static inline TkyVal tky_box_get_obj_inline(const TkyObjHeader* obj, uint32_t idx) {
    const TkyBox* b = (const TkyBox*)obj;
    if (__builtin_expect(obj == NULL || idx >= b->len, 0)) {
        return tky_unit();
    }
    return tky_retain(b->fields[idx]);
}

static inline int64_t tky_box_get_i64_obj_inline(const TkyObjHeader* obj, uint32_t idx) {
    return ((const TkyBox*)obj)->fields[idx].i64;
}

static inline TkyObjHeader* tky_box_get_hdr_obj_inline(const TkyObjHeader* obj, uint32_t idx) {
    const TkyBox* b = (const TkyBox*)obj;
    if (__builtin_expect(obj == NULL || idx >= b->len, 0)) {
        return NULL;
    }
    return tky_retain_obj(b->fields[idx].obj);
}

static inline uint32_t tky_box_tag_inline(TkyVal v) {
    return (v.tag == TKY_TAG_OBJ && v.obj != NULL) ? v.obj->tag : 0U;
}

static inline TkyVal tky_box_get_inline(TkyVal v, uint32_t idx) {
    return (v.tag == TKY_TAG_OBJ) ? tky_box_get_obj_inline(v.obj, idx) : tky_unit();
}

/* ---- SIMD Alignment, Overlap, and Buffer Helpers (ABI-Additive) ---- */
bool tky_ptr_is_aligned(const void* ptr, size_t align);
bool tky_ranges_overlap(const void* ptr_a, size_t len_a, const void* ptr_b, size_t len_b);
bool tky_slab_is_aligned64(TkyVal slab);
bool tky_mut_buf_is_aligned64(TkyVal buf);
TkyVal tky_slab_alloc_bytes(int64_t byte_len);
TkyVal tky_slab_alloc_i64(int64_t len);
uint8_t* tky_slab_bytes_ptr(TkyVal slab);
int64_t tky_slab_byte_len(TkyVal slab);
uint8_t* tky_mut_buf_bytes_ptr(TkyVal buf);
void tky_mut_buf_resize_zero(TkyVal buf, int64_t new_len);
TkyStatus tky_simd_bounds_error(TkyOutcome* out, int64_t byte_offset, int64_t access_bytes, int64_t buf_bytes);

/* Atomic Ref (for safe cross-fiber counters/tests) */
TkyVal tky_ref_new(int64_t init);
int64_t tky_ref_get(TkyVal r);
void tky_ref_set(TkyVal r, int64_t v);
int64_t tky_ref_inc(TkyVal r);

/* ---- AtomicIntArray (C11 <stdatomic.h> backing for std/concurrent) ---- */
#define TKY_ATOMIC_INT_ARRAY_MAX_LEN 16777216
#define TKY_ATOMIC_INT_ARRAY_MAGIC INT64_C(0x544B5941544D4152)

typedef struct {
    int64_t len;
    _Atomic uint64_t* data;
} TkyAtomicIntArrayData;

_Static_assert(sizeof(_Atomic uint64_t) == sizeof(uint64_t), "atomic uint64_t must be 8 bytes");
_Static_assert(sizeof(void*) <= sizeof(int64_t), "pointer must fit in int64_t");

static inline memory_order tky_atomic_load_order(int64_t ord) {
    if (ord == 0) return memory_order_relaxed;
    if (ord == 1) return memory_order_acquire;
    return memory_order_seq_cst;
}

static inline memory_order tky_atomic_store_order(int64_t ord) {
    if (ord == 0) return memory_order_relaxed;
    if (ord == 2) return memory_order_release;
    return memory_order_seq_cst;
}

static inline memory_order tky_atomic_rmw_order(int64_t ord) {
    switch (ord) {
        case 0: return memory_order_relaxed;
        case 1: return memory_order_acquire;
        case 2: return memory_order_release;
        case 3: return memory_order_acq_rel;
        default: return memory_order_seq_cst;
    }
}

static inline memory_order tky_atomic_cas_fail_order(int64_t ord) {
    switch (ord) {
        case 0: return memory_order_relaxed;
        case 1: return memory_order_acquire;
        case 2: return memory_order_relaxed;
        case 3: return memory_order_acquire;
        default: return memory_order_seq_cst;
    }
}

static inline void tky_atomic_int_array_drop(TkyObjHeader* obj) {
    if (obj == NULL || obj->kind != TKY_OBJ_RECORD) return;
    TkyBox* b = (TkyBox*)obj;
    if (b->len != 2U ||
        b->fields[0].tag != TKY_TAG_INT ||
        b->fields[1].tag != TKY_TAG_INT ||
        b->fields[1].i64 != TKY_ATOMIC_INT_ARRAY_MAGIC) {
        return;
    }
    TkyAtomicIntArrayData* st = (TkyAtomicIntArrayData*)(intptr_t)b->fields[0].i64;
    if (st != NULL) {
        free(st->data);
        free(st);
    }
}

static inline TkyAtomicIntArrayData* tky_atomic_int_array_unpack(TkyVal handle) {
    if (handle.tag != TKY_TAG_OBJ || handle.obj == NULL ||
        handle.obj->kind != TKY_OBJ_RECORD || handle.obj->tag != 0U) {
        return NULL;
    }
    const TkyBox* b = (const TkyBox*)handle.obj;
    if (b->len != 2U ||
        b->fields[0].tag != TKY_TAG_INT ||
        b->fields[1].tag != TKY_TAG_INT ||
        b->fields[1].i64 != TKY_ATOMIC_INT_ARRAY_MAGIC) {
        return NULL;
    }
    return (TkyAtomicIntArrayData*)(intptr_t)b->fields[0].i64;
}

static inline TkyVal tky_atomic_int_array_new(int64_t len, int64_t init_val) {
    if (len < 0) {
        len = 0;
    } else if (len > TKY_ATOMIC_INT_ARRAY_MAX_LEN) {
        len = TKY_ATOMIC_INT_ARRAY_MAX_LEN;
    }
    TkyAtomicIntArrayData* st = (TkyAtomicIntArrayData*)malloc(sizeof(TkyAtomicIntArrayData));
    if (st == NULL) abort();
    st->len = len;
    st->data = NULL;
    if (len > 0) {
        size_t raw_bytes = (size_t)len * sizeof(_Atomic uint64_t);
        size_t padded = (raw_bytes + 63U) & ~(size_t)63U;
        st->data = (_Atomic uint64_t*)aligned_alloc(64U, padded);
        if (st->data == NULL) abort();
        for (int64_t i = 0; i < len; ++i) {
            atomic_init(&st->data[i], (uint64_t)init_val);
        }
    }
    TkyVal fields[2] = { tky_int((int64_t)(intptr_t)st), tky_int(TKY_ATOMIC_INT_ARRAY_MAGIC) };
    TkyObjHeader* obj = tky_box_new_obj(TKY_OBJ_RECORD, 0U, 2U, fields);
    obj->drop_fn = tky_atomic_int_array_drop;
    tky_promote_shared_obj(obj);
    return tky_obj(obj);
}

static inline int64_t tky_atomic_int_array_len(TkyVal handle) {
    const TkyAtomicIntArrayData* st = tky_atomic_int_array_unpack(handle);
    return st != NULL ? st->len : 0;
}

static inline int64_t tky_atomic_int_array_load(TkyVal handle, int64_t idx, int64_t ord) {
    TkyAtomicIntArrayData* st = tky_atomic_int_array_unpack(handle);
    if (st == NULL || st->data == NULL || idx < 0 || idx >= st->len) return 0;
    return (int64_t)atomic_load_explicit(&st->data[idx], tky_atomic_load_order(ord));
}

static inline bool tky_atomic_int_array_store(TkyVal handle, int64_t idx, int64_t val, int64_t ord) {
    TkyAtomicIntArrayData* st = tky_atomic_int_array_unpack(handle);
    if (st == NULL || st->data == NULL || idx < 0 || idx >= st->len) return false;
    atomic_store_explicit(&st->data[idx], (uint64_t)val, tky_atomic_store_order(ord));
    return true;
}

static inline int64_t tky_atomic_int_array_fetch_add(TkyVal handle, int64_t idx, int64_t delta, int64_t ord) {
    TkyAtomicIntArrayData* st = tky_atomic_int_array_unpack(handle);
    if (st == NULL || st->data == NULL || idx < 0 || idx >= st->len) return 0;
    return (int64_t)atomic_fetch_add_explicit(&st->data[idx], (uint64_t)delta, tky_atomic_rmw_order(ord));
}

static inline int64_t tky_atomic_int_array_fetch_sub(TkyVal handle, int64_t idx, int64_t delta, int64_t ord) {
    TkyAtomicIntArrayData* st = tky_atomic_int_array_unpack(handle);
    if (st == NULL || st->data == NULL || idx < 0 || idx >= st->len) return 0;
    return (int64_t)atomic_fetch_sub_explicit(&st->data[idx], (uint64_t)delta, tky_atomic_rmw_order(ord));
}

static inline bool tky_atomic_int_array_cas(
    TkyVal handle,
    int64_t idx,
    int64_t expected,
    int64_t desired,
    int64_t ord
) {
    TkyAtomicIntArrayData* st = tky_atomic_int_array_unpack(handle);
    if (st == NULL || st->data == NULL || idx < 0 || idx >= st->len) return false;
    uint64_t exp = (uint64_t)expected;
    return atomic_compare_exchange_strong_explicit(
        &st->data[idx],
        &exp,
        (uint64_t)desired,
        tky_atomic_rmw_order(ord),
        tky_atomic_cas_fail_order(ord)
    );
}

/* ---- Builtin IO, Clock, Fibers, Scope, Test ---- */

void tky_io_println(TkyVal s);
void tky_io_print(TkyVal s);
void tky_io_eprintln(TkyVal s);
void tky_todo_panic(TkyVal msg);
void tky_contract_panic(TkyVal msg);
void tky_cov_init(int64_t num_probes);
void tky_cov_hit(int64_t probe_id);
void tky_cov_dump(TkyVal path);
TkyStatus tky_io_read_line(TkyOutcome* out);
TkyStatus tky_io_read_bytes(int64_t n, TkyOutcome* out);
TkyStatus tky_io_read_stdin_bytes(TkyOutcome* out);
void tky_io_write_stdout_bytes(TkyVal buf);
bool tky_io_is_tty(int64_t fd);
int64_t tky_clock_now_ms(void);
TkyStatus tky_clock_sleep_ms(TkyFiberCtx* ctx, int64_t ms);
TkyStatus tky_fiber_yield_now(TkyFiberCtx* ctx);
int64_t tky_fiber_worker_id(TkyFiberCtx* ctx);

TkyStatus tky_fiber_fork(TkyFiberCtx* ctx, const TkyEnv* env, TkyVal thunk, TkyOutcome* out);
TkyStatus tky_fiber_join(TkyFiberCtx* ctx, TkyVal fiber_val, TkyOutcome* out);
TkyStatus tky_fiber_zip(TkyFiberCtx* ctx, const TkyEnv* env, TkyVal left_thunk, TkyVal right_thunk, TkyOutcome* out);
TkyStatus tky_fiber_all_array(TkyFiberCtx* ctx, const TkyEnv* env, TkyVal thunk_arr, TkyOutcome* out);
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

/* ---- Hybrid Stackless Coroutine Runtime API ---- */

/* Coroutine allocation & refcounted shared capability environment helpers */
void* tky_coro_alloc(size_t size);
void tky_coro_free(void* ptr, size_t size);
TkySharedEnv* tky_shared_env_apply(const TkyEnv* base_env, TkyVal layer);
void tky_shared_env_retain(TkySharedEnv* env);
void tky_shared_env_unref(TkySharedEnv* env);
const TkyEnv* tky_shared_env_ptr(const TkySharedEnv* env);

/* Frame creation, push/tail-call, synchronous driver, and parking helpers.
 * Wakeup contracts:
 * - tky_coro_park_yield and tky_coro_park_sleep_ms advance frame->state to resume_state
 *   before returning TKY_CORO_SUSPENDED; on resume, resume_status is TKY_DONE_CANCELLED
 *   if unmasked cancellation occurred, else TKY_DONE_OK (resume_val is unit).
 * - tky_coro_park_join, tky_coro_park_deferred_await, tky_coro_park_queue_offer, and
 *   tky_coro_park_queue_take do NOT advance frame->state when returning TKY_CORO_SUSPENDED
 *   so spurious wakeups retry cleanly in the same state. On completion or unmasked
 *   cancellation they fill out_status/out_val and return TKY_CORO_READY.
 *   For queue_offer, the caller must keep v retained in its frame across suspension. */
TkyCoroFrame* tky_coro_from_closure(TkyVal closure, uint32_t argc, const TkyVal* argv);
TkyCoroPoll tky_coro_push_frame(TkyFiberCtx* ctx, TkyCoroFrame* child, int32_t resume_state, TkyCoroFrame* parent);
TkyCoroPoll tky_coro_replace_frame(TkyFiberCtx* ctx, TkyCoroFrame* next, TkyCoroFrame* current);
TkyStatus tky_coro_drive_sync(TkyFiberCtx* ctx, const TkyEnv* env, TkyCoroFrame* root, TkyOutcome* out);
TkyCoroPoll tky_coro_park_yield(TkyFiberCtx* ctx, int32_t resume_state, TkyCoroFrame* frame);
TkyCoroPoll tky_coro_park_sleep_ms(TkyFiberCtx* ctx, int64_t ms, int32_t resume_state, TkyCoroFrame* frame, TkyStatus* out_status, TkyOutcome* out_val);
TkyCoroPoll tky_coro_park_join(TkyFiberCtx* ctx, TkyVal fiber_val, int32_t resume_state, TkyCoroFrame* frame, TkyStatus* out_status, TkyOutcome* out_val);
TkyCoroPoll tky_coro_park_deferred_await(TkyFiberCtx* ctx, TkyVal d, int32_t resume_state, TkyCoroFrame* frame, TkyStatus* out_status, TkyOutcome* out_val);
TkyCoroPoll tky_coro_park_queue_offer(TkyFiberCtx* ctx, TkyVal q, TkyVal v, int32_t resume_state, TkyCoroFrame* frame, TkyStatus* out_status, TkyOutcome* out_val);
TkyCoroPoll tky_coro_park_queue_take(TkyFiberCtx* ctx, TkyVal q, int32_t resume_state, TkyCoroFrame* frame, TkyStatus* out_status, TkyOutcome* out_val);

/* Built-in stackless combinator frame constructors */
TkyCoroFrame* tky_coro_new_fiber_zip(const TkyEnv* env, TkyVal left_thunk, TkyVal right_thunk);
TkyCoroFrame* tky_coro_new_fiber_all_array(const TkyEnv* env, TkyVal thunk_arr);
TkyCoroFrame* tky_coro_new_fiber_race(const TkyEnv* env, TkyVal left_thunk, TkyVal right_thunk);
TkyCoroFrame* tky_coro_new_fiber_blocking(const TkyEnv* env, TkyVal thunk);
TkyCoroFrame* tky_coro_new_array_parallel(const TkyEnv* env, int32_t mode, int64_t chunk_size, int64_t count_arg, TkyVal fn_val, TkyVal src_arr);
TkyCoroFrame* tky_coro_new_hof(const TkyEnv* env, int32_t op, uint32_t argc, const TkyVal* argv);
TkyCoroFrame* tky_coro_new_clock_timeout(const TkyEnv* env, int64_t ms, TkyVal thunk);
TkyCoroFrame* tky_coro_new_schedule_retry(const TkyEnv* env, TkyVal sched, TkyVal thunk);
TkyCoroFrame* tky_coro_new_sem_with_permits(const TkyEnv* env, TkyVal sem, int64_t permits, TkyVal thunk);
TkyCoroFrame* tky_coro_new_scope_acquire_release(const TkyEnv* env, TkyVal acq_thunk, TkyVal rel_fn, TkyVal use_fn);
TkyCoroFrame* tky_coro_new_scope_ensuring(const TkyEnv* env, TkyVal body_thunk, TkyVal fin_thunk);
TkyCoroFrame* tky_coro_new_scope_on_interrupt(const TkyEnv* env, TkyVal body_thunk, TkyVal int_thunk);
TkyCoroFrame* tky_coro_new_layer_provide(const TkyEnv* env, TkyVal layer, TkyVal body_thunk);
TkyStatus tky_fiber_blocking(TkyFiberCtx* ctx, const TkyEnv* env, TkyVal thunk, TkyOutcome* out);

/* Stackless runtime telemetry */
int64_t tky_rt_stackless_fibers_spawned(void);

/* ---- Runtime Entry Point ---- */
typedef TkyStatus (*TkyMainFn)(TkyFiberCtx* ctx, const TkyEnv* env, TkyOutcome* out);
typedef TkyCoroFrame* (*TkyMainCoroCreateFn)(void);
int tky_runtime_run(TkyMainFn entry);
int tky_runtime_run_coro(TkyMainCoroCreateFn entry_create);

TkyVal tky_simd_box(uint8_t elem, uint16_t lanes, const void* data, uint16_t byte_len);
const uint8_t* tky_simd_unbox_ptr(TkyVal v, uint8_t elem, uint16_t lanes, uint16_t byte_len);
void tky_simd_from_array(TkyVal arr, uint8_t elem, uint16_t lanes, void* out_bytes);
TkyVal tky_simd_to_array(const void* in_bytes, uint8_t elem, uint16_t lanes);
TkyVal tky_simd_store_slab(TkyVal slab, int64_t byte_off, const void* in_bytes, uint16_t byte_len, bool aligned);
void tky_simd_check_bounds(int64_t byte_off, int64_t width, int64_t total_bytes, bool aligned);
int64_t tky_val_hash_i64(TkyVal v);

/* ---- Atomic Cache, Content-Digest & Prune Primitives (Pure POSIX) ---- */
const char* tky_rt_self_exe_path(void);
const char* tky_rt_tmp_path(const char* target);
int64_t tky_rt_atomic_rename(const char* src, const char* dst);
int64_t tky_rt_unlink_file(const char* path);
int64_t tky_rt_copy_atomic(const char* src, const char* dst);
typedef bool (*TkyFileDigest)(int fd, uint8_t* hash, uint64_t* total);
bool tky_crypto_file_digest(int fd, uint8_t* hash, uint64_t* total);
const char* tky_rt_file_content_sig_with(const char* path, const char* memo_dir, TkyFileDigest digest);
static inline const char* tky_rt_file_content_sig(const char* path, const char* memo_dir) {
    return tky_rt_file_content_sig_with(path, memo_dir, tky_crypto_file_digest);
}
const char* tky_rt_dir_stats(const char* root);
/* max_bytes >= 0 enforces size cap (0 evicts all regular files); max_bytes < 0 disables size cap. */
const char* tky_rt_prune_cache(const char* root, int64_t max_bytes, int64_t max_age_secs, int64_t tmp_min_age_secs);
int64_t tky_rt_maybe_auto_prune(const char* root, int64_t max_bytes, int64_t tmp_min_age_secs, int64_t min_interval_secs);

#ifdef __cplusplus
}
#endif

#endif /* TKY_RT_H */
