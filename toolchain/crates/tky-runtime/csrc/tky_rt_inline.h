#ifndef TKY_RT_INLINE_H
#define TKY_RT_INLINE_H

#include "tky_rt.h"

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

/* Enforces Perceus uniqueness (rc == 1) before mutating an IBSL slab in place. */
static inline void tky_slab_set_obj_unchecked(TkyObjHeader* obj, int64_t idx, int64_t val) {
    if (__builtin_expect(obj == NULL || obj->kind != TKY_OBJ_SLAB || !tky_is_unique_obj(obj), 0)) {
        tky_bounds_trap("Slab", idx, 0);
    }
    if (__builtin_expect(((const TkySlab*)obj)->elem_size != sizeof(int64_t), 0)) {
        tky_bounds_trap("Slab", idx, 0);
    }
    int64_t* restrict data = (int64_t*)((uint8_t*)obj + 64);
    data[idx] = val;
}

static inline void tky_slab_set_obj_inline(TkyObjHeader* obj, int64_t idx, int64_t val) {
    if (__builtin_expect(obj == NULL || obj->kind != TKY_OBJ_SLAB || !tky_is_unique_obj(obj), 0)) {
        tky_bounds_trap("Slab", idx, 0);
    }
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

#endif
