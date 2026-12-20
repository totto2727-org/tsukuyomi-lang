#define _DARWIN_C_SOURCE 1
#define _POSIX_C_SOURCE 200809L

#include "tky_rt.h"

#include <dirent.h>
#include <errno.h>
#include <inttypes.h>
#include <poll.h>
#include <pthread.h>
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

int64_t tky_str_len_i64(TkyVal s) {
    return (int64_t)tky_str_len(s);
}

int64_t tky_str_byte_at(TkyVal s, int64_t idx) {
    size_t len = tky_str_len(s);
    if (idx < 0 || (size_t)idx >= len) return -1;
    const char* data = tky_str_cstr(s);
    return (int64_t)(unsigned char)data[(size_t)idx];
}

TkyVal tky_str_slice(TkyVal s, int64_t start, int64_t end) {
    size_t len = tky_str_len(s);
    const char* data = tky_str_cstr(s);
    if (start < 0) start = 0;
    if (end < 0) end = 0;
    if ((size_t)start > len) start = (int64_t)len;
    if ((size_t)end > len) end = (int64_t)len;
    if (start >= end) return tky_str_new("", 0);
    return tky_str_new(data + (size_t)start, (size_t)(end - start));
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

bool tky_str_contains(TkyVal hay, TkyVal needle) {
    const char* h = tky_str_cstr(hay);
    size_t hlen = tky_str_len(hay);
    const char* n = tky_str_cstr(needle);
    size_t nlen = tky_str_len(needle);
    if (nlen == 0) return true;
    if (nlen > hlen) return false;
    for (size_t i = 0; i <= hlen - nlen; i++) {
        if (memcmp(h + i, n, nlen) == 0) return true;
    }
    return false;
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

TkyVal tky_str_trim(TkyVal s) {
    const char* data = tky_str_cstr(s);
    size_t len = tky_str_len(s);
    size_t start = 0;
    while (start < len && is_ascii_ws(data[start])) start++;
    size_t end = len;
    while (end > start && is_ascii_ws(data[end - 1])) end--;
    return tky_str_new(data + start, end - start);
}

TkyVal tky_str_split(TkyVal s, TkyVal sep) {
    const char* data = tky_str_cstr(s);
    size_t len = tky_str_len(s);
    const char* sp = tky_str_cstr(sep);
    size_t spl = tky_str_len(sep);
    if (spl == 0) {
        TkyVal* elems = len > 0 ? (TkyVal*)calloc(len, sizeof(TkyVal)) : NULL;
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
    TkyVal* elems = (TkyVal*)calloc(cap, sizeof(TkyVal));
    size_t start = 0;
    size_t i = 0;
    while (i + spl <= len) {
        if (memcmp(data + i, sp, spl) == 0) {
            if (count == cap) {
                cap *= 2;
                elems = (TkyVal*)realloc(elems, cap * sizeof(TkyVal));
            }
            elems[count++] = tky_str_new(data + start, i - start);
            i += spl;
            start = i;
        } else {
            i++;
        }
    }
    if (count == cap) {
        cap *= 2;
        elems = (TkyVal*)realloc(elems, cap * sizeof(TkyVal));
    }
    elems[count++] = tky_str_new(data + start, len - start);
    TkyVal list = tky_list_new((uint32_t)count, elems);
    for (size_t j = 0; j < count; j++) tky_release(elems[j]);
    free(elems);
    return list;
}

/* Buf (growable byte & string builder) */
typedef struct {
    TkyObjHeader hdr;
    size_t len;
    size_t cap;
    uint8_t* data;
} TkyBuf;

static void tky_buf_drop(TkyObjHeader* obj) {
    TkyBuf* b = (TkyBuf*)obj;
    free(b->data);
    b->data = NULL;
    b->len = 0;
    b->cap = 0;
}

static void tky_buf_reserve(TkyBuf* b, size_t extra) {
    if (b->len + extra <= b->cap) return;
    size_t ncap = b->cap == 0 ? 64 : b->cap * 2;
    while (ncap < b->len + extra) ncap *= 2;
    b->data = (uint8_t*)realloc(b->data, ncap);
    b->cap = ncap;
}

TkyVal tky_buf_new(void) {
    TkyBuf* b = (TkyBuf*)tky_alloc_obj(sizeof(TkyBuf), TKY_OBJ_BUF, 0, tky_buf_drop);
    b->len = 0;
    b->cap = 0;
    b->data = NULL;
    return tky_obj(&b->hdr);
}

void tky_buf_push_str(TkyVal buf, TkyVal s) {
    if (buf.tag != TKY_TAG_OBJ || !buf.obj || buf.obj->kind != TKY_OBJ_BUF) return;
    TkyBuf* b = (TkyBuf*)buf.obj;
    size_t slen = tky_str_len(s);
    if (slen == 0) return;
    tky_buf_reserve(b, slen);
    memcpy(b->data + b->len, tky_str_cstr(s), slen);
    b->len += slen;
}

void tky_buf_push_byte(TkyVal buf, int64_t byte) {
    if (buf.tag != TKY_TAG_OBJ || !buf.obj || buf.obj->kind != TKY_OBJ_BUF) return;
    TkyBuf* b = (TkyBuf*)buf.obj;
    tky_buf_reserve(b, 1);
    b->data[b->len++] = (uint8_t)(byte & 0xFF);
}

int64_t tky_buf_len(TkyVal buf) {
    if (buf.tag != TKY_TAG_OBJ || !buf.obj || buf.obj->kind != TKY_OBJ_BUF) return 0;
    return (int64_t)((TkyBuf*)buf.obj)->len;
}

TkyVal tky_buf_to_string(TkyVal buf) {
    if (buf.tag != TKY_TAG_OBJ || !buf.obj || buf.obj->kind != TKY_OBJ_BUF) return tky_str_new("", 0);
    TkyBuf* b = (TkyBuf*)buf.obj;
    return tky_str_new((const char*)b->data, b->len);
}

/* Vec (growable dynamic array with Perceus RC) */
typedef struct {
    TkyObjHeader hdr;
    size_t len;
    size_t cap;
    TkyVal* data;
} TkyVec;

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

TkyVal tky_vec_new(void) {
    TkyVec* v = (TkyVec*)tky_alloc_obj(sizeof(TkyVec), TKY_OBJ_VEC, 0, tky_vec_drop);
    v->len = 0;
    v->cap = 0;
    v->data = NULL;
    return tky_obj(&v->hdr);
}

void tky_vec_push(TkyVal vec, TkyVal val) {
    if (vec.tag != TKY_TAG_OBJ || !vec.obj || vec.obj->kind != TKY_OBJ_VEC) return;
    TkyVec* v = (TkyVec*)vec.obj;
    if (v->len == v->cap) {
        size_t ncap = v->cap == 0 ? 8 : v->cap * 2;
        v->data = (TkyVal*)realloc(v->data, ncap * sizeof(TkyVal));
        v->cap = ncap;
    }
    v->data[v->len++] = tky_retain(val);
}

TkyVal tky_vec_get(TkyVal vec, int64_t idx) {
    if (vec.tag != TKY_TAG_OBJ || !vec.obj || vec.obj->kind != TKY_OBJ_VEC) return tky_unit();
    TkyVec* v = (TkyVec*)vec.obj;
    if (idx < 0 || (size_t)idx >= v->len) return tky_unit();
    return tky_retain(v->data[(size_t)idx]);
}

void tky_vec_set(TkyVal vec, int64_t idx, TkyVal val) {
    if (vec.tag != TKY_TAG_OBJ || !vec.obj || vec.obj->kind != TKY_OBJ_VEC) return;
    TkyVec* v = (TkyVec*)vec.obj;
    if (idx < 0 || (size_t)idx >= v->len) return;
    TkyVal nv = tky_retain(val);
    tky_release(v->data[(size_t)idx]);
    v->data[(size_t)idx] = nv;
}

int64_t tky_vec_len(TkyVal vec) {
    if (vec.tag != TKY_TAG_OBJ || !vec.obj || vec.obj->kind != TKY_OBJ_VEC) return 0;
    return (int64_t)((TkyVec*)vec.obj)->len;
}

TkyVal tky_vec_to_list(TkyVal vec) {
    if (vec.tag != TKY_TAG_OBJ || !vec.obj || vec.obj->kind != TKY_OBJ_VEC) return tky_list_new(0, NULL);
    TkyVec* v = (TkyVec*)vec.obj;
    return tky_list_new((uint32_t)v->len, v->data);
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

static bool tky_str_eq_val(TkyVal a, TkyVal b) {
    size_t la = tky_str_len(a);
    size_t lb = tky_str_len(b);
    return la == lb && (la == 0 || memcmp(tky_str_cstr(a), tky_str_cstr(b), la) == 0);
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

static void tky_map_rehash(TkyMap* m, size_t new_cap) {
    TkyMapSlot* nslots = (TkyMapSlot*)calloc(new_cap, sizeof(TkyMapSlot));
    size_t mask = new_cap - 1;
    for (size_t i = 0; i < m->cap; i++) {
        if (m->slots[i].state == 1) {
            uint32_t h = tky_fnv1a(tky_str_cstr(m->slots[i].key), tky_str_len(m->slots[i].key));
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

TkyVal tky_map_new(void) {
    TkyMap* m = (TkyMap*)tky_alloc_obj(sizeof(TkyMap), TKY_OBJ_MAP, 0, tky_map_drop);
    m->len = 0;
    m->used = 0;
    m->cap = 0;
    m->slots = NULL;
    return tky_obj(&m->hdr);
}

void tky_map_set(TkyVal map, TkyVal key, TkyVal val) {
    if (map.tag != TKY_TAG_OBJ || !map.obj || map.obj->kind != TKY_OBJ_MAP) return;
    TkyMap* m = (TkyMap*)map.obj;
    if (m->cap == 0) {
        tky_map_rehash(m, 16);
    } else if ((m->used + 1) * 10 >= m->cap * 7) {
        tky_map_rehash(m, m->cap * 2);
    }
    uint32_t h = tky_fnv1a(tky_str_cstr(key), tky_str_len(key));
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
        } else if (tky_str_eq_val(m->slots[idx].key, key)) {
            TkyVal nv = tky_retain(val);
            tky_release(m->slots[idx].val);
            m->slots[idx].val = nv;
            return;
        }
        idx = (idx + 1) & mask;
    }
}

TkyVal tky_map_get_or(TkyVal map, TkyVal key, TkyVal def_val) {
    if (map.tag != TKY_TAG_OBJ || !map.obj || map.obj->kind != TKY_OBJ_MAP) return tky_retain(def_val);
    TkyMap* m = (TkyMap*)map.obj;
    if (m->cap == 0) return tky_retain(def_val);
    uint32_t h = tky_fnv1a(tky_str_cstr(key), tky_str_len(key));
    size_t mask = m->cap - 1;
    size_t idx = (size_t)h & mask;
    for (;;) {
        if (m->slots[idx].state == 0) return tky_retain(def_val);
        if (m->slots[idx].state == 1 && tky_str_eq_val(m->slots[idx].key, key)) {
            return tky_retain(m->slots[idx].val);
        }
        idx = (idx + 1) & mask;
    }
}

bool tky_map_has(TkyVal map, TkyVal key) {
    if (map.tag != TKY_TAG_OBJ || !map.obj || map.obj->kind != TKY_OBJ_MAP) return false;
    TkyMap* m = (TkyMap*)map.obj;
    if (m->cap == 0) return false;
    uint32_t h = tky_fnv1a(tky_str_cstr(key), tky_str_len(key));
    size_t mask = m->cap - 1;
    size_t idx = (size_t)h & mask;
    for (;;) {
        if (m->slots[idx].state == 0) return false;
        if (m->slots[idx].state == 1 && tky_str_eq_val(m->slots[idx].key, key)) return true;
        idx = (idx + 1) & mask;
    }
}

void tky_map_remove(TkyVal map, TkyVal key) {
    if (map.tag != TKY_TAG_OBJ || !map.obj || map.obj->kind != TKY_OBJ_MAP) return;
    TkyMap* m = (TkyMap*)map.obj;
    if (m->cap == 0) return;
    uint32_t h = tky_fnv1a(tky_str_cstr(key), tky_str_len(key));
    size_t mask = m->cap - 1;
    size_t idx = (size_t)h & mask;
    for (;;) {
        if (m->slots[idx].state == 0) return;
        if (m->slots[idx].state == 1 && tky_str_eq_val(m->slots[idx].key, key)) {
            tky_release(m->slots[idx].key);
            tky_release(m->slots[idx].val);
            m->slots[idx].key = tky_unit();
            m->slots[idx].val = tky_unit();
            m->slots[idx].state = 2;
            m->len--;
            return;
        }
        idx = (idx + 1) & mask;
    }
}

static int cmp_tky_str_val(const void* a, const void* b) {
    const TkyVal* va = (const TkyVal*)a;
    const TkyVal* vb = (const TkyVal*)b;
    return strcmp(tky_str_cstr(*va), tky_str_cstr(*vb));
}

TkyVal tky_map_keys(TkyVal map) {
    if (map.tag != TKY_TAG_OBJ || !map.obj || map.obj->kind != TKY_OBJ_MAP) return tky_list_new(0, NULL);
    TkyMap* m = (TkyMap*)map.obj;
    if (m->len == 0) return tky_list_new(0, NULL);
    TkyVal* keys = (TkyVal*)calloc(m->len, sizeof(TkyVal));
    size_t k = 0;
    for (size_t i = 0; i < m->cap; i++) {
        if (m->slots[i].state == 1) {
            keys[k++] = m->slots[i].key;
        }
    }
    qsort(keys, k, sizeof(TkyVal), cmp_tky_str_val);
    TkyVal list = tky_list_new((uint32_t)k, keys);
    free(keys);
    return list;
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

TkyStatus tky_fs_write_file(TkyVal path, TkyVal content, TkyOutcome* out) {
    const char* p = tky_str_cstr(path);
    FILE* f = fopen(p, "wb");
    if (!f) {
        char buf[512];
        snprintf(buf, sizeof(buf), "failed to write file '%s': %s", p, strerror(errno));
        return tky_make_io_error(buf, out);
    }
    size_t len = tky_str_len(content);
    if (len > 0 && fwrite(tky_str_cstr(content), 1, len, f) != len) {
        fclose(f);
        return tky_make_io_error("fwrite failed", out);
    }
    fclose(f);
    out->value = tky_unit();
    return TKY_DONE_OK;
}

TkyStatus tky_fs_write_buf(TkyVal path, TkyVal buf, TkyOutcome* out) {
    const char* p = tky_str_cstr(path);
    FILE* f = fopen(p, "wb");
    if (!f) {
        char msg[512];
        snprintf(msg, sizeof(msg), "failed to write buf '%s': %s", p, strerror(errno));
        return tky_make_io_error(msg, out);
    }
    if (buf.tag == TKY_TAG_OBJ && buf.obj && buf.obj->kind == TKY_OBJ_BUF) {
        TkyBuf* b = (TkyBuf*)buf.obj;
        if (b->len > 0 && fwrite(b->data, 1, b->len, f) != b->len) {
            fclose(f);
            return tky_make_io_error("fwrite buf failed", out);
        }
    }
    fclose(f);
    out->value = tky_unit();
    return TKY_DONE_OK;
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
    char** names = (char**)calloc(cap, sizeof(char*));
    struct dirent* ent;
    while ((ent = readdir(d)) != NULL) {
        if (strcmp(ent->d_name, ".") == 0 || strcmp(ent->d_name, "..") == 0) continue;
        if (count == cap) {
            cap *= 2;
            names = (char**)realloc(names, cap * sizeof(char*));
        }
        names[count++] = strdup(ent->d_name);
    }
    closedir(d);
    if (count > 1) {
        qsort(names, count, sizeof(char*), cmp_cstr_ptr);
    }
    TkyVal* vals = count > 0 ? (TkyVal*)calloc(count, sizeof(TkyVal)) : NULL;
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
    char* tmp = (char*)malloc(len + 1);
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

TkyVal tky_env_args(void) {
    if (g_argc <= 1 || !g_argv) return tky_list_new(0, NULL);
    uint32_t n = (uint32_t)(g_argc - 1);
    TkyVal* vals = (TkyVal*)calloc(n, sizeof(TkyVal));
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

TkyStatus tky_proc_run(TkyVal prog, TkyVal args_list, TkyOutcome* out) {
    const char* prog_s = tky_str_cstr(prog);
    int64_t argc_extra = tky_list_len(args_list);
    if (argc_extra < 0) argc_extra = 0;
    size_t total = (size_t)argc_extra + 2;
    char** argv = (char**)calloc(total, sizeof(char*));
    TkyVal* retained = argc_extra > 0 ? (TkyVal*)calloc((size_t)argc_extra, sizeof(TkyVal)) : NULL;
    argv[0] = (char*)prog_s;
    for (int64_t i = 0; i < argc_extra; i++) {
        retained[i] = tky_list_get(args_list, i);
        argv[i + 1] = (char*)tky_str_cstr(retained[i]);
    }
    argv[argc_extra + 1] = NULL;

    pid_t pid = 0;
    int rc = posix_spawnp(&pid, prog_s, NULL, NULL, argv, environ);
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
    if (*len + n + 1 > *cap) {
        size_t next = *cap == 0 ? 256 : *cap;
        while (next < *len + n + 1) next *= 2;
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
    if (pipe(stdout_pipe) != 0) {
        return tky_make_io_error("failed to create stdout pipe", out);
    }
    if (pipe(stderr_pipe) != 0) {
        close(stdout_pipe[0]);
        close(stdout_pipe[1]);
        return tky_make_io_error("failed to create stderr pipe", out);
    }

    size_t total = (size_t)argc_extra + 2;
    char** argv = (char**)calloc(total, sizeof(char*));
    TkyVal* retained = argc_extra > 0 ? (TkyVal*)calloc((size_t)argc_extra, sizeof(TkyVal)) : NULL;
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
    int rc = posix_spawnp(&pid, prog_s, &actions, NULL, argv, environ);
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
    TkyVal* prev_caps = (TkyVal*)calloc(n > 0 ? n : 1, sizeof(TkyVal));
    TkyVal* built_vtables = (TkyVal*)calloc(n > 0 ? n : 1, sizeof(TkyVal));
    TkyVal* acquired_res = (TkyVal*)calloc(n > 0 ? n : 1, sizeof(TkyVal));
    TkyVal* acquired_rel = (TkyVal*)calloc(n > 0 ? n : 1, sizeof(TkyVal));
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
    size_t page_size = (size_t)sysconf(_SC_PAGESIZE);
    if (page_size == 0) page_size = 4096;
    size_t usable_stack = is_main ? (8 * 1024 * 1024) : (512 * 1024);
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

    TkyZipGroup* group = (TkyZipGroup*)calloc(1, sizeof(TkyZipGroup));
    pthread_mutex_init(&group->mu, NULL);
    atomic_init(&group->refs, 3); /* left, right, and this caller */
    group->count = 2;
    group->fibers = (TkyFiber**)calloc(2, sizeof(TkyFiber*));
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

    TkyZipGroup* group = (TkyZipGroup*)calloc(1, sizeof(TkyZipGroup));
    pthread_mutex_init(&group->mu, NULL);
    atomic_init(&group->refs, 3);
    group->count = 2;
    group->fibers = (TkyFiber**)calloc(2, sizeof(TkyFiber*));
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
            int64_t shift = attempt < 30 ? attempt : 30;
            delay_ms = s->base_ms * ((int64_t)1 << shift);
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
        size_t nc = wl->cap == 0 ? 4 : wl->cap * 2;
        wl->data = (TkyFiber**)realloc(wl->data, nc * sizeof(TkyFiber*));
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
    q->items = (TkyVal*)calloc(q->buf_cap, sizeof(TkyVal));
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
    TkyQueue* q = (TkyQueue*)qv.obj;
    TkyFiber* self = (TkyFiber*)ctx->fiber;
    for (;;) {
        pthread_mutex_lock(&q->mu);
        if (!q->bounded || q->len < q->max_cap) {
            if (!q->bounded && q->len == q->buf_cap) {
                size_t new_cap = q->buf_cap * 2;
                TkyVal* next = (TkyVal*)calloc(new_cap, sizeof(TkyVal));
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

TkyStatus tky_cl_io_read_line(TkyOutcome* out) {
    return tky_io_read_line(out);
}

TkyStatus tky_cl_io_read_bytes(int64_t n, TkyOutcome* out) {
    return tky_io_read_bytes(n, out);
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

void tky_cl_str_slice(TkyVal* dst, const TkyVal* s, int64_t start, int64_t end) {
    tky_cl_store(dst, tky_str_slice(*s, start, end));
}

void tky_cl_str_from_byte(TkyVal* dst, int64_t b) {
    tky_cl_store(dst, tky_str_from_byte(b));
}

int64_t tky_cl_str_parse_int(const TkyVal* s) {
    return tky_str_parse_int(*s);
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

void tky_cl_buf_new(TkyVal* dst) {
    tky_cl_store(dst, tky_buf_new());
}

void tky_cl_buf_push_str(const TkyVal* buf, const TkyVal* s) {
    tky_buf_push_str(*buf, *s);
}

void tky_cl_buf_push_byte(const TkyVal* buf, int64_t b) {
    tky_buf_push_byte(*buf, b);
}

int64_t tky_cl_buf_len(const TkyVal* buf) {
    return tky_buf_len(*buf);
}

void tky_cl_buf_to_string(TkyVal* dst, const TkyVal* buf) {
    tky_cl_store(dst, tky_buf_to_string(*buf));
}

void tky_cl_vec_new(TkyVal* dst) {
    tky_cl_store(dst, tky_vec_new());
}

void tky_cl_vec_push(const TkyVal* vec, const TkyVal* val) {
    tky_vec_push(*vec, *val);
}

void tky_cl_vec_get(TkyVal* dst, const TkyVal* vec, int64_t idx) {
    tky_cl_store(dst, tky_vec_get(*vec, idx));
}

void tky_cl_vec_set(const TkyVal* vec, int64_t idx, const TkyVal* val) {
    tky_vec_set(*vec, idx, *val);
}

int64_t tky_cl_vec_len(const TkyVal* vec) {
    return tky_vec_len(*vec);
}

void tky_cl_vec_to_list(TkyVal* dst, const TkyVal* vec) {
    tky_cl_store(dst, tky_vec_to_list(*vec));
}

void tky_cl_map_new(TkyVal* dst) {
    tky_cl_store(dst, tky_map_new());
}

void tky_cl_map_set(const TkyVal* map, const TkyVal* key, const TkyVal* val) {
    tky_map_set(*map, *key, *val);
}

void tky_cl_map_get_or(TkyVal* dst, const TkyVal* map, const TkyVal* key, const TkyVal* def_val) {
    tky_cl_store(dst, tky_map_get_or(*map, *key, *def_val));
}

uint8_t tky_cl_map_has(const TkyVal* map, const TkyVal* key) {
    return tky_map_has(*map, *key) ? 1U : 0U;
}

void tky_cl_map_remove(const TkyVal* map, const TkyVal* key) {
    tky_map_remove(*map, *key);
}

void tky_cl_map_keys(TkyVal* dst, const TkyVal* map) {
    tky_cl_store(dst, tky_map_keys(*map));
}

TkyStatus tky_cl_fs_read_file(const TkyVal* path, TkyOutcome* out) {
    return tky_fs_read_file(*path, out);
}

TkyStatus tky_cl_fs_write_file(const TkyVal* path, const TkyVal* content, TkyOutcome* out) {
    return tky_fs_write_file(*path, *content, out);
}

TkyStatus tky_cl_fs_write_buf(const TkyVal* path, const TkyVal* buf, TkyOutcome* out) {
    return tky_fs_write_buf(*path, *buf, out);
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

int tky_cl_main(int argc, char** argv, TkyMainFn entry) {
    tky_set_args(argc, argv);
    int rc = tky_runtime_run(entry);
    int64_t leaks = tky_live_allocations();
    if (rc == 0 && leaks != 0) {
        fprintf(stderr, "PERCEUS RC LEAK DETECTED: %" PRId64 " live allocations remaining\n", leaks);
        return 2;
    }
    return rc;
}
