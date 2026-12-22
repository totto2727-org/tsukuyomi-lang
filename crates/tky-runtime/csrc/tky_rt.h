#ifndef TKY_RT_H
#define TKY_RT_H

#ifndef TKY_RT_STATS
#define TKY_RT_STATS 1
#endif

#include <stdint.h>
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
    TKY_OBJ_LIST    = 5,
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

_Static_assert(offsetof(TkyFiberCtx, cancelled) == 4, "TkyFiberCtx.cancelled offset must be 4");
_Static_assert(offsetof(TkyFiberCtx, worker_id) == 8, "TkyFiberCtx.worker_id offset must be 8");
_Static_assert(offsetof(TkyFiberCtx, cancel_mask_depth) == 12, "TkyFiberCtx.cancel_mask_depth offset must be 12");
_Static_assert(offsetof(TkyFiberCtx, fiber) == 16, "TkyFiberCtx.fiber offset must be 16");
_Static_assert(offsetof(TkyFiberCtx, fuel) == 24, "TkyFiberCtx.fuel offset must be 24");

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

static inline TkyObjHeader* tky_retain_obj(TkyObjHeader* obj) {
    if (obj != NULL) {
        uint8_t sh = tky_obj_meta(obj)->shared;
        if (__builtin_expect(sh == TKY_SHARED_LOCAL, 1)) {
            obj->rc_local += 1U;
        } else if (__builtin_expect(sh == TKY_SHARED_ATOMIC, 1)) {
            atomic_fetch_add_explicit(&obj->rc, 1U, memory_order_relaxed);
        }
    }
    return obj;
}

static inline void tky_release_obj(TkyObjHeader* obj) {
    if (obj != NULL) {
        uint8_t sh = tky_obj_meta(obj)->shared;
        if (__builtin_expect(sh == TKY_SHARED_LOCAL, 1)) {
            uint64_t next = obj->rc_local - 1U;
            obj->rc_local = next;
            if (__builtin_expect(next == 0U, 0)) {
                tky_obj_drop_slow(obj);
            }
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
        (void)tky_retain_obj(v.obj);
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
void tky_mut_buf_push_byte_slow(TkyBuf* b, int64_t byte);
TkyObjHeader* tky_box_new_obj(uint32_t kind, uint32_t tag, uint32_t nfields, const TkyVal* fields);
TkyObjHeader* tky_adt_unit_obj(uint32_t tag);
TkyVal tky_option_none(void);
TkyVal tky_option_some(TkyVal val);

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
void tky_cl_int_unsafe_div(TkyVal* dst, const TkyVal* a, const TkyVal* b, int64_t mode);
void tky_cl_int_unsafe_mod(TkyVal* dst, const TkyVal* a, const TkyVal* b, int64_t mode);
void tky_cl_int_wrapping_shl(TkyVal* dst, const TkyVal* a, int64_t shift, int64_t mode);
void tky_cl_int_wrapping_shr(TkyVal* dst, const TkyVal* a, int64_t shift, int64_t mode);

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
void tky_cl_u64_to_string(TkyVal* dst, uint64_t x);
void tky_cl_f64_to_string(TkyVal* dst, double x);
void tky_cl_f64_to_json_string(TkyVal* dst, double x);
double tky_cl_f64_parse(const TkyVal* s);
void tky_cl_f64_parse_opt(TkyVal* dst, const TkyVal* s);
double tky_cl_f64_unsafe_parse(const TkyVal* s);
void tky_cl_f32_to_string(TkyVal* dst, float x);
void tky_cl_f32_to_json_string(TkyVal* dst, float x);
float tky_cl_f32_parse(const TkyVal* s);
void tky_cl_f32_parse_opt(TkyVal* dst, const TkyVal* s);
float tky_cl_f32_unsafe_parse(const TkyVal* s);
int64_t tky_cl_f64_to_i64_sat(double x);
uint64_t tky_cl_f64_to_u64_sat(double x);
int32_t tky_cl_f64_to_i32_sat(double x);
uint32_t tky_cl_f64_to_u32_sat(double x);
int64_t tky_cl_f32_to_i64_sat(float x);
uint64_t tky_cl_f32_to_u64_sat(float x);
int32_t tky_cl_f32_to_i32_sat(float x);
uint32_t tky_cl_f32_to_u32_sat(float x);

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
bool tky_str_starts_with(TkyVal s, TkyVal prefix);
bool tky_str_ends_with(TkyVal s, TkyVal suffix);
TkyVal tky_str_trim(TkyVal s);
TkyVal tky_str_split(TkyVal s, TkyVal sep);

/* Immutable Array (Perceus rc == 1 COW in-place reuse) */
TkyVal tky_array_empty(void);
TkyVal tky_array_from_list(TkyVal list);
TkyVal tky_array_to_list(TkyVal arr);
int64_t tky_array_len(TkyVal arr);
TkyVal tky_array_get(TkyVal arr, int64_t idx);
TkyVal tky_array_get_opt(TkyVal arr, int64_t idx);
TkyVal tky_array_get_or(TkyVal arr, int64_t idx, TkyVal def_val);
TkyVal tky_array_unsafe_get(TkyVal arr, int64_t idx);
TkyVal tky_array_push(TkyVal arr, TkyVal val);
TkyVal tky_array_set(TkyVal arr, int64_t idx, TkyVal val);
TkyVal tky_array_set_opt(TkyVal arr, int64_t idx, TkyVal val);
TkyVal tky_array_unsafe_set(TkyVal arr, int64_t idx, TkyVal val);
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
TkyVal tky_mut_array_to_list(TkyVal arr);
TkyVal tky_mut_array_from_list(TkyVal list);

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
TkyVal tky_mut_map_keys(TkyVal map);
TkyVal tky_mut_map_values(TkyVal map);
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
TkyVal tky_mut_set_to_list(TkyVal set);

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
void tky_cl_mut_buf_push_str_slice(const TkyVal* buf, const TkyVal* s, int64_t start, int64_t end);
void tky_cl_mut_buf_push_int(const TkyVal* buf, int64_t n);
void tky_cl_mut_buf_from_raw(TkyVal* dst, const uint8_t* ptr, size_t len);
TkyStatus tky_cl_fs_list_dir_lstat(const TkyVal* path, TkyOutcome* out);
TkyStatus tky_fs_read_bytes(TkyVal path, TkyOutcome* out);
bool tky_fs_write_bytes(TkyVal path, TkyVal buf);
bool tky_fs_append_bytes(TkyVal path, TkyVal buf);
TkyStatus tky_fs_list_dir(TkyVal path, TkyOutcome* out);
bool tky_fs_is_dir(TkyVal path);
bool tky_fs_exists(TkyVal path);
TkyStatus tky_fs_mkdir_all(TkyVal path, TkyOutcome* out);
TkyStatus tky_fs_remove_all(TkyVal path, TkyOutcome* out);
TkyStatus tky_fs_readlink(TkyVal path, TkyOutcome* out);
TkyStatus tky_fs_chmod(TkyVal path, int64_t mode, TkyOutcome* out);
TkyStatus tky_fs_mkdtemp(TkyVal prefix, TkyOutcome* out);
TkyVal tky_env_args(void);
TkyVal tky_env_get_or(TkyVal key, TkyVal def_val);
TkyVal tky_env_entries(void);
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

/* List */
TkyVal tky_list_new(uint32_t len, const TkyVal* elems);
int64_t tky_list_len(TkyVal list);
TkyVal tky_list_get(TkyVal list, int64_t idx); /* returns retained value */
TkyVal tky_list_get_opt(TkyVal list, int64_t idx);
TkyVal tky_list_get_or(TkyVal list, int64_t idx, TkyVal def_val);
TkyVal tky_list_unsafe_get(TkyVal list, int64_t idx);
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

TkyVal tky_slab_from_list(TkyVal list);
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
    const int64_t* restrict data = (const int64_t*)((const uint8_t*)obj + 64);
    return data[idx];
}

static inline int64_t tky_slab_get_obj_inline(const TkyObjHeader* obj, int64_t idx) {
    const TkySlab* s = (const TkySlab*)obj;
    if (__builtin_expect((uint64_t)idx >= s->len, 0)) {
        tky_bounds_trap("Slab", idx, (int64_t)s->len);
    }
    return tky_slab_get_obj_unchecked(obj, idx);
}

static inline void tky_slab_set_obj_unchecked(TkyObjHeader* obj, int64_t idx, int64_t val) {
    int64_t* restrict data = (int64_t*)((uint8_t*)obj + 64);
    data[idx] = val;
}

static inline void tky_slab_set_obj_inline(TkyObjHeader* obj, int64_t idx, int64_t val) {
    TkySlab* s = (TkySlab*)obj;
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

static inline TkyVal tky_list_get_obj_unchecked(const TkyObjHeader* obj, int64_t idx) {
    const TkyBox* b = (const TkyBox*)obj;
    return tky_retain(b->fields[(size_t)idx]);
}

static inline TkyVal tky_list_get_unchecked(TkyVal list, int64_t idx) {
    return tky_list_get_obj_unchecked(list.obj, idx);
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
    if (__builtin_expect(b->len < b->cap, 1)) {
        b->data[b->len++] = (uint8_t)(val & 0xFF);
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
    const TkyVal* restrict data = ((const TkyVec*)obj)->data;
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
    const TkyVal* restrict data = ((const TkyVec*)obj)->data;
    return data[idx].i64;
}

static inline int64_t tky_array_get_i64_obj_inline(const TkyObjHeader* obj, int64_t idx) {
    const TkyVec* v = (const TkyVec*)obj;
    if (__builtin_expect((uint64_t)idx >= (uint64_t)v->len, 0)) {
        return 0;
    }
    return tky_array_get_i64_obj_unchecked(obj, idx);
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
    const TkyVal* restrict data = ((const TkyVec*)obj)->data;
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
    const TkyVal* restrict data = ((const TkyVec*)obj)->data;
    return data[idx].i64;
}

static inline int64_t tky_mut_array_get_i64_obj_inline(const TkyObjHeader* obj, int64_t idx) {
    const TkyVec* v = (const TkyVec*)obj;
    if (__builtin_expect((uint64_t)idx >= (uint64_t)v->len, 0)) {
        return 0;
    }
    return tky_mut_array_get_i64_obj_unchecked(obj, idx);
}

static inline void tky_mut_array_set_obj_unchecked(TkyObjHeader* obj, int64_t idx, TkyVal val) {
    TkyVec* v = (TkyVec*)obj;
    if (__builtin_expect(tky_obj_meta(obj)->shared != 0U, 0)) {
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
    TkyVal old = v->data[idx];
    v->data[idx] = tky_int(val);
    if (__builtin_expect(old.tag == TKY_TAG_OBJ, 0)) {
        tky_release_obj(old.obj);
    }
}

static inline void tky_mut_array_set_i64_obj_inline(TkyObjHeader* obj, int64_t idx, int64_t val) {
    TkyVec* v = (TkyVec*)obj;
    if (__builtin_expect((uint64_t)idx >= (uint64_t)v->len, 0)) {
        return;
    }
    tky_mut_array_set_i64_obj_unchecked(obj, idx, val);
}

static inline void tky_mut_array_push_obj_inline(TkyObjHeader* obj, TkyVal val) {
    TkyVec* v = (TkyVec*)obj;
    if (__builtin_expect(v->len < v->cap && tky_obj_meta(obj)->shared == 0U, 1)) {
        v->data[v->len++] = tky_retain(val);
    } else {
        tky_mut_array_push_slow(v, val);
    }
}

static inline void tky_mut_array_push_i64_obj_inline(TkyObjHeader* obj, int64_t val) {
    TkyVec* v = (TkyVec*)obj;
    if (__builtin_expect(v->len < v->cap, 1)) {
        v->data[v->len++] = tky_int(val);
    } else {
        tky_mut_array_push_slow(v, tky_int(val));
    }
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
void tky_cl_str_byte_at_opt(TkyVal* dst, const TkyVal* s, int64_t idx);
int64_t tky_cl_str_byte_at_or(const TkyVal* s, int64_t idx, int64_t def_val);
int64_t tky_cl_str_unsafe_byte_at(const TkyVal* s, int64_t idx);
void tky_cl_str_slice(TkyVal* dst, const TkyVal* s, int64_t start, int64_t end);
void tky_cl_str_slice_opt(TkyVal* dst, const TkyVal* s, int64_t start, int64_t end);
void tky_cl_str_slice_clamped(TkyVal* dst, const TkyVal* s, int64_t start, int64_t end);
void tky_cl_str_unsafe_slice(TkyVal* dst, const TkyVal* s, int64_t start, int64_t end);
void tky_cl_str_from_byte(TkyVal* dst, int64_t b);
int64_t tky_cl_str_parse_int(const TkyVal* s);
void tky_cl_str_parse_int_opt(TkyVal* dst, const TkyVal* s);
int64_t tky_cl_str_parse_int_or(const TkyVal* s, int64_t def_val);
int64_t tky_cl_str_unsafe_parse_int(const TkyVal* s);
uint8_t tky_cl_str_contains(const TkyVal* hay, const TkyVal* needle);
uint8_t tky_cl_str_starts_with(const TkyVal* s, const TkyVal* prefix);
uint8_t tky_cl_str_ends_with(const TkyVal* s, const TkyVal* suffix);
void tky_cl_str_trim(TkyVal* dst, const TkyVal* s);
void tky_cl_str_split(TkyVal* dst, const TkyVal* s, const TkyVal* sep);
TkyStatus tky_cl_fs_read_file(const TkyVal* path, TkyOutcome* out);
TkyStatus tky_cl_fs_write_file(const TkyVal* path, const TkyVal* content, TkyOutcome* out);
TkyStatus tky_cl_fs_write_buffer(const TkyVal* path, const TkyVal* buf, TkyOutcome* out);
void tky_cl_fs_lstat(TkyVal* dst, const TkyVal* path);
void tky_cl_fs_stat(TkyVal* dst, const TkyVal* path);
TkyStatus tky_cl_fs_list_dir_types(const TkyVal* path, TkyOutcome* out);
TkyStatus tky_cl_fs_read_bytes(const TkyVal* path, TkyOutcome* out);
uint8_t tky_cl_fs_write_bytes(const TkyVal* path, const TkyVal* buf);
uint8_t tky_cl_fs_append_bytes(const TkyVal* path, const TkyVal* buf);
TkyStatus tky_cl_fs_remove_all(const TkyVal* path, TkyOutcome* out);
TkyStatus tky_cl_fs_readlink(const TkyVal* path, TkyOutcome* out);
TkyStatus tky_cl_fs_chmod(const TkyVal* path, int64_t mode, TkyOutcome* out);
TkyStatus tky_cl_fs_mkdtemp(const TkyVal* prefix, TkyOutcome* out);
void tky_cl_env_entries(TkyVal* dst);
TkyStatus tky_cl_sys_random_bytes(int64_t count, TkyOutcome* out);
int64_t tky_cl_sys_umask(void);
int64_t tky_cl_sys_uid(void);
int32_t tky_cl_sys_exit(int64_t code);
int64_t tky_cl_cow_reuses(void);
void tky_cl_array_empty(TkyVal* dst);
void tky_cl_array_from_list(TkyVal* dst, const TkyVal* list);
void tky_cl_array_to_list(TkyVal* dst, const TkyVal* arr);
int64_t tky_cl_array_len(const TkyVal* arr);
void tky_cl_array_get(TkyVal* dst, const TkyVal* arr, int64_t idx);
void tky_cl_array_get_opt(TkyVal* dst, const TkyVal* arr, int64_t idx);
void tky_cl_array_get_or(TkyVal* dst, const TkyVal* arr, int64_t idx, const TkyVal* def_val);
void tky_cl_array_unsafe_get(TkyVal* dst, const TkyVal* arr, int64_t idx);
void tky_cl_array_push(TkyVal* dst, const TkyVal* arr, const TkyVal* val);
void tky_cl_array_set(TkyVal* dst, const TkyVal* arr, int64_t idx, const TkyVal* val);
void tky_cl_array_set_opt(TkyVal* dst, const TkyVal* arr, int64_t idx, const TkyVal* val);
void tky_cl_array_unsafe_set(TkyVal* dst, const TkyVal* arr, int64_t idx, const TkyVal* val);
void tky_cl_array_slice(TkyVal* dst, const TkyVal* arr, int64_t start, int64_t end);
void tky_cl_array_slice_opt(TkyVal* dst, const TkyVal* arr, int64_t start, int64_t end);
void tky_cl_array_slice_clamped(TkyVal* dst, const TkyVal* arr, int64_t start, int64_t end);
void tky_cl_array_unsafe_slice(TkyVal* dst, const TkyVal* arr, int64_t start, int64_t end);
void tky_cl_array_concat(TkyVal* dst, const TkyVal* a, const TkyVal* b);
void tky_cl_array_concat_chunks(TkyVal* dst, const TkyVal* chunks);
TkyStatus tky_cl_array_map(TkyFiberCtx* ctx, const TkyEnv* env, const TkyVal* fn_val, const TkyVal* arr, TkyOutcome* out);
TkyStatus tky_cl_array_fold(TkyFiberCtx* ctx, const TkyEnv* env, const TkyVal* fn_val, const TkyVal* init, const TkyVal* arr, TkyOutcome* out);
TkyStatus tky_cl_array_filter(TkyFiberCtx* ctx, const TkyEnv* env, const TkyVal* fn_val, const TkyVal* arr, TkyOutcome* out);
TkyStatus tky_cl_array_tabulate(TkyFiberCtx* ctx, const TkyEnv* env, int64_t n, const TkyVal* fn_val, TkyOutcome* out);
TkyStatus tky_cl_array_map_with_index(TkyFiberCtx* ctx, const TkyEnv* env, const TkyVal* fn_val, const TkyVal* arr, TkyOutcome* out);
TkyStatus tky_cl_array_parallel_fill(TkyFiberCtx* ctx, const TkyEnv* env, int64_t n, const TkyVal* fn_val, TkyOutcome* out);
TkyStatus tky_cl_array_parallel_map(TkyFiberCtx* ctx, const TkyEnv* env, const TkyVal* fn_val, const TkyVal* arr, TkyOutcome* out);
TkyStatus tky_cl_array_parallel_map_with_index(TkyFiberCtx* ctx, const TkyEnv* env, const TkyVal* fn_val, const TkyVal* arr, TkyOutcome* out);
TkyStatus tky_cl_array_parallel_fill_chunked(TkyFiberCtx* ctx, const TkyEnv* env, int64_t chunk_size, int64_t n, const TkyVal* fn_val, TkyOutcome* out);
TkyStatus tky_cl_array_parallel_map_chunked(TkyFiberCtx* ctx, const TkyEnv* env, int64_t chunk_size, const TkyVal* fn_val, const TkyVal* arr, TkyOutcome* out);
TkyStatus tky_cl_array_parallel_map_with_index_chunked(TkyFiberCtx* ctx, const TkyEnv* env, int64_t chunk_size, const TkyVal* fn_val, const TkyVal* arr, TkyOutcome* out);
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
void tky_cl_mut_array_get_opt(TkyVal* dst, const TkyVal* arr, int64_t idx);
void tky_cl_mut_array_get_or(TkyVal* dst, const TkyVal* arr, int64_t idx, const TkyVal* def_val);
void tky_cl_mut_array_unsafe_get(TkyVal* dst, const TkyVal* arr, int64_t idx);
void tky_cl_mut_array_set(const TkyVal* arr, int64_t idx, const TkyVal* val);
void tky_cl_mut_array_set_opt(TkyVal* dst, const TkyVal* arr, int64_t idx, const TkyVal* val);
void tky_cl_mut_array_unsafe_set(const TkyVal* arr, int64_t idx, const TkyVal* val);
void tky_cl_mut_array_push(const TkyVal* arr, const TkyVal* val);
void tky_cl_mut_array_pop(TkyVal* dst, const TkyVal* arr);
void tky_cl_mut_array_clear(const TkyVal* arr);
void tky_cl_mut_array_to_array(TkyVal* dst, const TkyVal* arr);
void tky_cl_mut_array_from_array(TkyVal* dst, const TkyVal* arr);
void tky_cl_mut_array_to_list(TkyVal* dst, const TkyVal* arr);
void tky_cl_mut_array_from_list(TkyVal* dst, const TkyVal* list);
void tky_cl_mut_map_new(TkyVal* dst);
void tky_cl_mut_map_with_capacity(TkyVal* dst, int64_t cap);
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
void tky_cl_mut_set_with_capacity(TkyVal* dst, int64_t cap);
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
void tky_cl_mut_buf_byte_at_opt(TkyVal* dst, const TkyVal* buf, int64_t idx);
int64_t tky_cl_mut_buf_byte_at_or(const TkyVal* buf, int64_t idx, int64_t def_val);
int64_t tky_cl_mut_buf_unsafe_byte_at(const TkyVal* buf, int64_t idx);
void tky_cl_mut_buf_set_byte(const TkyVal* buf, int64_t idx, int64_t val);
void tky_cl_mut_buf_set_byte_opt(TkyVal* dst, const TkyVal* buf, int64_t idx, int64_t val);
void tky_cl_mut_buf_unsafe_set_byte(const TkyVal* buf, int64_t idx, int64_t val);
void tky_cl_mut_buf_push_byte(const TkyVal* buf, int64_t b);
void tky_cl_mut_buf_push_str(const TkyVal* buf, const TkyVal* s);
void tky_cl_mut_buf_slice(TkyVal* dst, const TkyVal* buf, int64_t start, int64_t end);
void tky_cl_mut_buf_slice_opt(TkyVal* dst, const TkyVal* buf, int64_t start, int64_t end);
void tky_cl_mut_buf_slice_clamped(TkyVal* dst, const TkyVal* buf, int64_t start, int64_t end);
void tky_cl_mut_buf_unsafe_slice(TkyVal* dst, const TkyVal* buf, int64_t start, int64_t end);
int64_t tky_cl_mut_buf_index_of_byte(const TkyVal* buf, int64_t byte_val, int64_t from);
int64_t tky_cl_mut_buf_index_of_byte_obj(const TkyObjHeader* obj, int64_t byte_val, int64_t from);
void tky_cl_mut_buf_clear(const TkyVal* buf);
void tky_cl_mut_buf_to_string(TkyVal* dst, const TkyVal* buf);
void tky_cl_mut_buf_from_string(TkyVal* dst, const TkyVal* s);
uint8_t tky_cl_ranges_overlap(const void* ptr_a, int64_t len_a, const void* ptr_b, int64_t len_b);
void tky_cl_slab_alloc_bytes(TkyVal* dst, int64_t byte_len);
void tky_cl_slab_alloc_i64(TkyVal* dst, int64_t len);
uint8_t* tky_cl_slab_bytes_ptr(const TkyVal* slab);
int64_t tky_cl_slab_byte_len(const TkyVal* slab);
uint8_t tky_cl_slab_is_aligned64(const TkyVal* slab);
uint8_t* tky_cl_mut_buf_bytes_ptr(const TkyVal* buf);
int64_t tky_cl_mut_buf_byte_len(const TkyVal* buf);
void tky_cl_mut_buf_resize_zero(const TkyVal* buf, int64_t new_len);
uint8_t tky_cl_mut_buf_is_aligned64(const TkyVal* buf);
TkyStatus tky_cl_simd_bounds_error(TkyOutcome* out, int64_t byte_offset, int64_t access_bytes, int64_t buf_bytes);
TkyStatus tky_cl_fs_list_dir(const TkyVal* path, TkyOutcome* out);
uint8_t tky_cl_fs_is_dir(const TkyVal* path);
uint8_t tky_cl_fs_exists(const TkyVal* path);
TkyStatus tky_cl_fs_mkdir_all(const TkyVal* path, TkyOutcome* out);
void tky_cl_env_args(TkyVal* dst);
void tky_cl_env_get_or(TkyVal* dst, const TkyVal* key, const TkyVal* def_val);
TkyStatus tky_cl_proc_run(const TkyVal* prog, const TkyVal* args_list, TkyOutcome* out);
TkyStatus tky_cl_proc_capture(const TkyVal* prog, const TkyVal* args_list, TkyOutcome* out);
void tky_cl_proc_set_exit_code(int64_t code);
uint8_t tky_cl_str_eq_lit(const TkyVal* v, const char* lit);
void tky_cl_int_to_string(TkyVal* dst, int64_t x);
uint8_t tky_cl_val_eq(const TkyVal* a, const TkyVal* b);
void tky_cl_box_new(TkyVal* dst, uint32_t kind, uint32_t tag, uint32_t nfields, const TkyVal* fields);
void tky_cl_adt_unit_obj(TkyVal* dst, uint32_t tag);
void tky_cl_box_get(TkyVal* dst, const TkyVal* target, uint32_t idx);
uint32_t tky_cl_box_tag(const TkyVal* target);
void tky_cl_list_new(TkyVal* dst, uint32_t len, const TkyVal* elems);
int64_t tky_cl_list_len(const TkyVal* list);
void tky_cl_list_get(TkyVal* dst, const TkyVal* list, int64_t idx);
void tky_cl_list_get_opt(TkyVal* dst, const TkyVal* list, int64_t idx);
void tky_cl_list_get_or(TkyVal* dst, const TkyVal* list, int64_t idx, const TkyVal* def_val);
void tky_cl_list_unsafe_get(TkyVal* dst, const TkyVal* list, int64_t idx);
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
void tky_cl_slab_get_opt(TkyVal* dst, const TkyVal* slab, int64_t idx);
int64_t tky_cl_slab_get_or(const TkyVal* slab, int64_t idx, int64_t def_val);
int64_t tky_cl_slab_unsafe_get(const TkyVal* slab, int64_t idx);
void tky_cl_ref_new(TkyVal* dst, int64_t init);
int64_t tky_cl_ref_get(const TkyVal* r);
void tky_cl_ref_set(const TkyVal* r, int64_t v);
int64_t tky_cl_ref_inc(const TkyVal* r);
void tky_cl_io_println(const TkyVal* s);
void tky_cl_io_print(const TkyVal* s);
void tky_cl_io_eprintln(const TkyVal* s);
void tky_cl_todo_panic(const TkyVal* msg);
TkyStatus tky_cl_io_read_line(TkyOutcome* out);
TkyStatus tky_cl_io_read_bytes(int64_t n, TkyOutcome* out);
TkyStatus tky_cl_io_read_stdin_bytes(TkyOutcome* out);
void tky_cl_io_write_stdout_bytes(const TkyVal* buf);
uint8_t tky_cl_io_is_tty(int64_t fd);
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
TkyVal tky_simd_box(uint8_t elem, uint16_t lanes, const void* data, uint16_t byte_len);
const uint8_t* tky_simd_unbox_ptr(TkyVal v, uint8_t elem, uint16_t lanes, uint16_t byte_len);
void tky_simd_from_array(TkyVal arr, uint8_t elem, uint16_t lanes, void* out_bytes);
void tky_simd_from_list(TkyVal list, uint8_t elem, uint16_t lanes, void* out_bytes);
TkyVal tky_simd_to_array(const void* in_bytes, uint8_t elem, uint16_t lanes);
TkyVal tky_simd_store_slab(TkyVal slab, int64_t byte_off, const void* in_bytes, uint16_t byte_len, bool aligned);
void tky_simd_check_bounds(int64_t byte_off, int64_t width, int64_t total_bytes, bool aligned);
int64_t tky_val_hash_i64(TkyVal v);
void tky_cl_simd_box(TkyVal* dst, uint32_t elem, uint32_t lanes, const uint8_t* data, uint32_t byte_len);
const uint8_t* tky_cl_simd_unbox_ptr(const TkyVal* v, uint32_t elem, uint32_t lanes, uint32_t byte_len);
void tky_cl_simd_from_array(const TkyVal* arr, uint32_t elem, uint32_t lanes, uint8_t* out_bytes);
void tky_cl_simd_from_list(const TkyVal* list, uint32_t elem, uint32_t lanes, uint8_t* out_bytes);
void tky_cl_simd_to_array(TkyVal* dst, const uint8_t* in_bytes, uint32_t elem, uint32_t lanes);
void tky_cl_simd_store_slab(TkyVal* dst, const TkyVal* slab, int64_t byte_off, const uint8_t* in_bytes, uint32_t byte_len, uint8_t aligned);
void tky_cl_simd_check_bounds(int64_t byte_off, int64_t width, int64_t total_bytes, uint8_t aligned);
int64_t tky_cl_val_hash(const TkyVal* v);

int tky_cl_main(int argc, char** argv, TkyMainFn entry);

/* ---- Atomic Cache, Content-Digest & Prune Primitives (Pure POSIX) ---- */
const char* tky_rt_self_exe_path(void);
const char* tky_rt_tmp_path(const char* target);
int64_t tky_rt_atomic_rename(const char* src, const char* dst);
int64_t tky_rt_unlink_file(const char* path);
int64_t tky_rt_copy_atomic(const char* src, const char* dst);
const char* tky_rt_file_content_sig(const char* path, const char* memo_dir);
const char* tky_rt_dir_stats(const char* root);
/* max_bytes >= 0 enforces size cap (0 evicts all regular files); max_bytes < 0 disables size cap. */
const char* tky_rt_prune_cache(const char* root, int64_t max_bytes, int64_t max_age_secs, int64_t tmp_min_age_secs);
int64_t tky_rt_maybe_auto_prune(const char* root, int64_t max_bytes, int64_t tmp_min_age_secs, int64_t min_interval_secs);

#ifdef __cplusplus
}
#endif

#endif /* TKY_RT_H */
