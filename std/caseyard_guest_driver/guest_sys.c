#ifndef _GNU_SOURCE
#define _GNU_SOURCE 1
#endif

#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <limits.h>
#include <math.h>
#include <poll.h>
#include <signal.h>
#include <spawn.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>

#ifdef __APPLE__
#include <mach-o/dyld.h>
#endif

#ifdef __linux__
#ifndef BOTHER
#define BOTHER 0010000
#endif
#ifndef IBSHIFT
#define IBSHIFT 16
#endif
#endif

extern char** environ;

#define GUEST_MAX_JSON_DEPTH 32
#define GUEST_MAX_LINE_BYTES (64U * 1024U * 1024U)
#define GUEST_DIR_PREFIX "/tmp/caseyard-pty-"
#define GUEST_DIR_PREFIX_LEN (sizeof(GUEST_DIR_PREFIX) - 1)
#define GUEST_POST_EXIT_DRAIN_NS 200000000LL
#define GUEST_NS_PER_SEC 1000000000LL

/* ============================================================================
 * 1. Dynamic Byte Buffer & Thread-Local Return Slot
 * ========================================================================== */

typedef struct {
    char* data;
    size_t len;
    size_t cap;
} ByteBuf;

static void buf_init(ByteBuf* b) {
    b->data = NULL;
    b->len = 0;
    b->cap = 0;
}

static void buf_free(ByteBuf* b) {
    free(b->data);
    b->data = NULL;
    b->len = 0;
    b->cap = 0;
}

static void buf_clear(ByteBuf* b) {
    b->len = 0;
    if (b->data && b->cap > 0) {
        b->data[0] = '\0';
    }
}

static bool buf_reserve(ByteBuf* b, size_t extra) {
    if (extra > SIZE_MAX - b->len - 1) return false;
    size_t need = b->len + extra + 1;
    if (need <= b->cap) return true;
    size_t ncap = b->cap == 0 ? 128 : b->cap;
    while (ncap < need) {
        if (ncap > SIZE_MAX / 2) {
            ncap = need;
            break;
        }
        ncap *= 2;
    }
    char* nd = (char*)realloc(b->data, ncap);
    if (!nd) return false;
    b->data = nd;
    b->cap = ncap;
    return true;
}

static bool buf_append(ByteBuf* b, const char* s, size_t n) {
    if (!buf_reserve(b, n)) return false;
    if (n > 0) memcpy(b->data + b->len, s, n);
    b->len += n;
    b->data[b->len] = '\0';
    return true;
}

static bool buf_append_cstr(ByteBuf* b, const char* s) {
    return buf_append(b, s, strlen(s));
}

static bool buf_append_ch(ByteBuf* b, char c) {
    return buf_reserve(b, 1) && ((b->data[b->len++] = c), (b->data[b->len] = '\0'), true);
}

static bool buf_append_u64(ByteBuf* b, uint64_t v) {
    char tmp[32];
    int n = snprintf(tmp, sizeof(tmp), "%" PRIu64, v);
    if (n <= 0) return false;
    return buf_append(b, tmp, (size_t)n);
}

static bool buf_append_i64(ByteBuf* b, int64_t v) {
    char tmp[32];
    int n = snprintf(tmp, sizeof(tmp), "%" PRId64, v);
    if (n <= 0) return false;
    return buf_append(b, tmp, (size_t)n);
}

static bool buf_append_double(ByteBuf* b, double v) {
    char tmp[64];
    int n = snprintf(tmp, sizeof(tmp), "%.17g", v);
    if (n <= 0) return false;
    return buf_append(b, tmp, (size_t)n);
}

static _Thread_local ByteBuf g_tls_ret = { NULL, 0, 0 };

static const char* tls_return_buf(const ByteBuf* b) {
    buf_clear(&g_tls_ret);
    if (!b->data || b->len == 0) {
        if (!buf_append_cstr(&g_tls_ret, "")) return "";
        return g_tls_ret.data;
    }
    if (!buf_append(&g_tls_ret, b->data, b->len)) {
        return "{\"ok\":false,\"error\":\"out of memory\",\"observation\":null}";
    }
    return g_tls_ret.data;
}

static const char* tls_return_cstr(const char* s) {
    buf_clear(&g_tls_ret);
    if (!s || !buf_append_cstr(&g_tls_ret, s)) {
        return "{\"ok\":false,\"error\":\"out of memory\",\"observation\":null}";
    }
    return g_tls_ret.data;
}

/* ============================================================================
 * 2. JSON Writer & Strict RFC 8259 JSON Parser
 * ========================================================================== */

static bool json_append_str(ByteBuf* b, const char* s, size_t n) {
    static const char hex[] = "0123456789abcdef";
    if (!buf_append_ch(b, '"')) return false;
    for (size_t i = 0; i < n; i++) {
        unsigned char c = (unsigned char)s[i];
        switch (c) {
            case '"':
                if (!buf_append(b, "\\\"", 2)) return false;
                break;
            case '\\':
                if (!buf_append(b, "\\\\", 2)) return false;
                break;
            case '\b':
                if (!buf_append(b, "\\b", 2)) return false;
                break;
            case '\f':
                if (!buf_append(b, "\\f", 2)) return false;
                break;
            case '\n':
                if (!buf_append(b, "\\n", 2)) return false;
                break;
            case '\r':
                if (!buf_append(b, "\\r", 2)) return false;
                break;
            case '\t':
                if (!buf_append(b, "\\t", 2)) return false;
                break;
            default:
                if (c < 0x20) {
                    char esc[6] = { '\\', 'u', '0', '0', hex[(c >> 4) & 0xF], hex[c & 0xF] };
                    if (!buf_append(b, esc, 6)) return false;
                } else {
                    if (!buf_append_ch(b, (char)c)) return false;
                }
                break;
        }
    }
    return buf_append_ch(b, '"');
}

static bool json_append_cstr(ByteBuf* b, const char* s) {
    return json_append_str(b, s, strlen(s));
}

static bool json_append_bytes(ByteBuf* b, const uint8_t* data, size_t len) {
    if (!buf_append_ch(b, '[')) return false;
    for (size_t i = 0; i < len; i++) {
        if (i > 0 && !buf_append_ch(b, ',')) return false;
        unsigned int v = (unsigned int)data[i];
        char tmp[4];
        size_t tn = 0;
        if (v >= 100) {
            tmp[tn++] = (char)('0' + (v / 100));
            tmp[tn++] = (char)('0' + ((v / 10) % 10));
            tmp[tn++] = (char)('0' + (v % 10));
        } else if (v >= 10) {
            tmp[tn++] = (char)('0' + (v / 10));
            tmp[tn++] = (char)('0' + (v % 10));
        } else {
            tmp[tn++] = (char)('0' + v);
        }
        if (!buf_append(b, tmp, tn)) return false;
    }
    return buf_append_ch(b, ']');
}

static bool build_err_envelope(ByteBuf* out, const char* msg) {
    buf_clear(out);
    return buf_append_cstr(out, "{\"ok\":false,\"error\":") &&
           json_append_cstr(out, msg) &&
           buf_append_cstr(out, ",\"observation\":null}");
}

static const char* tls_return_err(const char* msg) {
    ByteBuf b;
    buf_init(&b);
    if (!build_err_envelope(&b, msg)) {
        buf_free(&b);
        return "{\"ok\":false,\"error\":\"out of memory\",\"observation\":null}";
    }
    const char* res = tls_return_buf(&b);
    buf_free(&b);
    return res;
}

typedef enum {
    JV_NULL = 0,
    JV_BOOL,
    JV_NUM,
    JV_STR,
    JV_ARR,
    JV_OBJ
} JsonKind;

typedef struct JsonVal JsonVal;

typedef struct {
    char* key;
    size_t key_len;
    JsonVal* val;
} JsonMember;

struct JsonVal {
    JsonKind kind;
    union {
        bool b;
        struct {
            bool is_int;
            int64_t i;
            double d;
        } num;
        struct {
            char* s;
            size_t len;
        } str;
        struct {
            JsonVal** items;
            size_t len;
            size_t cap;
        } arr;
        struct {
            JsonMember* members;
            size_t len;
            size_t cap;
        } obj;
    } u;
};

static void json_free(JsonVal* v) {
    if (!v) return;
    switch (v->kind) {
        case JV_STR:
            free(v->u.str.s);
            break;
        case JV_ARR:
            for (size_t i = 0; i < v->u.arr.len; i++) json_free(v->u.arr.items[i]);
            free(v->u.arr.items);
            break;
        case JV_OBJ:
            for (size_t i = 0; i < v->u.obj.len; i++) {
                free(v->u.obj.members[i].key);
                json_free(v->u.obj.members[i].val);
            }
            free(v->u.obj.members);
            break;
        default:
            break;
    }
    free(v);
}

typedef struct {
    const char* s;
    size_t len;
    size_t pos;
    int depth;
    char err[256];
} JsonParser;

static void jp_set_err(JsonParser* p, const char* msg) {
    if (p->err[0] == '\0') {
        snprintf(p->err, sizeof(p->err), "%s", msg);
    }
}

static void jp_skip_ws(JsonParser* p) {
    while (p->pos < p->len) {
        char c = p->s[p->pos];
        if (c == ' ' || c == '\t' || c == '\n' || c == '\r') p->pos++;
        else break;
    }
}

static int hex_val(char c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return 10 + (c - 'a');
    if (c >= 'A' && c <= 'F') return 10 + (c - 'A');
    return -1;
}

static bool jp_parse_hex4(JsonParser* p, uint32_t* out) {
    if (p->pos + 4 > p->len) {
        jp_set_err(p, "truncated unicode escape");
        return false;
    }
    uint32_t v = 0;
    for (int i = 0; i < 4; i++) {
        int d = hex_val(p->s[p->pos + (size_t)i]);
        if (d < 0) {
            jp_set_err(p, "invalid hex digit in unicode escape");
            return false;
        }
        v = (v << 4) | (uint32_t)d;
    }
    p->pos += 4;
    *out = v;
    return true;
}

static bool buf_append_utf8(ByteBuf* b, uint32_t cp) {
    char tmp[4];
    size_t n = 0;
    if (cp <= 0x7FU) {
        tmp[n++] = (char)cp;
    } else if (cp <= 0x7FFU) {
        tmp[n++] = (char)(0xC0U | (cp >> 6));
        tmp[n++] = (char)(0x80U | (cp & 0x3FU));
    } else if (cp <= 0xFFFFU) {
        tmp[n++] = (char)(0xE0U | (cp >> 12));
        tmp[n++] = (char)(0x80U | ((cp >> 6) & 0x3FU));
        tmp[n++] = (char)(0x80U | (cp & 0x3FU));
    } else if (cp <= 0x10FFFFU) {
        tmp[n++] = (char)(0xF0U | (cp >> 18));
        tmp[n++] = (char)(0x80U | ((cp >> 12) & 0x3FU));
        tmp[n++] = (char)(0x80U | ((cp >> 6) & 0x3FU));
        tmp[n++] = (char)(0x80U | (cp & 0x3FU));
    } else {
        return false;
    }
    return buf_append(b, tmp, n);
}

static bool jp_parse_raw_string(JsonParser* p, char** out_s, size_t* out_len) {
    if (p->pos >= p->len || p->s[p->pos] != '"') {
        jp_set_err(p, "expected JSON string");
        return false;
    }
    p->pos++;
    ByteBuf b;
    buf_init(&b);
    while (p->pos < p->len) {
        unsigned char c = (unsigned char)p->s[p->pos++];
        if (c == '"') {
            if (!b.data && !buf_append(&b, "", 0)) {
                buf_free(&b);
                jp_set_err(p, "out of memory");
                return false;
            }
            *out_s = b.data;
            *out_len = b.len;
            return true;
        }
        if (c < 0x20) {
            buf_free(&b);
            jp_set_err(p, "unescaped control character in JSON string");
            return false;
        }
        if (c != '\\') {
            if (!buf_append_ch(&b, (char)c)) {
                buf_free(&b);
                jp_set_err(p, "out of memory");
                return false;
            }
            continue;
        }
        if (p->pos >= p->len) {
            buf_free(&b);
            jp_set_err(p, "unterminated escape sequence");
            return false;
        }
        char e = p->s[p->pos++];
        switch (e) {
            case '"':
            case '\\':
            case '/':
                if (!buf_append_ch(&b, e)) {
                    buf_free(&b);
                    jp_set_err(p, "out of memory");
                    return false;
                }
                break;
            case 'b':
                if (!buf_append_ch(&b, '\b')) {
                    buf_free(&b);
                    jp_set_err(p, "out of memory");
                    return false;
                }
                break;
            case 'f':
                if (!buf_append_ch(&b, '\f')) {
                    buf_free(&b);
                    jp_set_err(p, "out of memory");
                    return false;
                }
                break;
            case 'n':
                if (!buf_append_ch(&b, '\n')) {
                    buf_free(&b);
                    jp_set_err(p, "out of memory");
                    return false;
                }
                break;
            case 'r':
                if (!buf_append_ch(&b, '\r')) {
                    buf_free(&b);
                    jp_set_err(p, "out of memory");
                    return false;
                }
                break;
            case 't':
                if (!buf_append_ch(&b, '\t')) {
                    buf_free(&b);
                    jp_set_err(p, "out of memory");
                    return false;
                }
                break;
            case 'u': {
                uint32_t u1 = 0;
                if (!jp_parse_hex4(p, &u1)) {
                    buf_free(&b);
                    return false;
                }
                uint32_t cp = u1;
                if (u1 >= 0xD800U && u1 <= 0xDBFFU) {
                    if (p->pos + 2 > p->len || p->s[p->pos] != '\\' || p->s[p->pos + 1] != 'u') {
                        buf_free(&b);
                        jp_set_err(p, "unpaired high surrogate in JSON string");
                        return false;
                    }
                    p->pos += 2;
                    uint32_t u2 = 0;
                    if (!jp_parse_hex4(p, &u2) || u2 < 0xDC00U || u2 > 0xDFFFU) {
                        buf_free(&b);
                        jp_set_err(p, "invalid low surrogate in JSON string");
                        return false;
                    }
                    cp = 0x10000U + ((u1 - 0xD800U) << 10) + (u2 - 0xDC00U);
                } else if (u1 >= 0xDC00U && u1 <= 0xDFFFU) {
                    buf_free(&b);
                    jp_set_err(p, "unpaired low surrogate in JSON string");
                    return false;
                }
                if (!buf_append_utf8(&b, cp)) {
                    buf_free(&b);
                    jp_set_err(p, "out of memory");
                    return false;
                }
                break;
            }
            default:
                buf_free(&b);
                jp_set_err(p, "invalid escape sequence in JSON string");
                return false;
        }
    }
    buf_free(&b);
    jp_set_err(p, "unterminated JSON string");
    return false;
}

static JsonVal* jp_parse_value(JsonParser* p);

static JsonVal* jp_parse_number(JsonParser* p) {
    size_t start = p->pos;
    if (p->pos < p->len && p->s[p->pos] == '-') p->pos++;
    if (p->pos >= p->len || !isdigit((unsigned char)p->s[p->pos])) {
        jp_set_err(p, "invalid JSON number");
        return NULL;
    }
    if (p->s[p->pos] == '0') {
        p->pos++;
        if (p->pos < p->len && isdigit((unsigned char)p->s[p->pos])) {
            jp_set_err(p, "leading zero in JSON number");
            return NULL;
        }
    } else {
        while (p->pos < p->len && isdigit((unsigned char)p->s[p->pos])) p->pos++;
    }
    bool is_int = true;
    if (p->pos < p->len && p->s[p->pos] == '.') {
        is_int = false;
        p->pos++;
        if (p->pos >= p->len || !isdigit((unsigned char)p->s[p->pos])) {
            jp_set_err(p, "invalid fraction in JSON number");
            return NULL;
        }
        while (p->pos < p->len && isdigit((unsigned char)p->s[p->pos])) p->pos++;
    }
    if (p->pos < p->len && (p->s[p->pos] == 'e' || p->s[p->pos] == 'E')) {
        is_int = false;
        p->pos++;
        if (p->pos < p->len && (p->s[p->pos] == '+' || p->s[p->pos] == '-')) p->pos++;
        if (p->pos >= p->len || !isdigit((unsigned char)p->s[p->pos])) {
            jp_set_err(p, "invalid exponent in JSON number");
            return NULL;
        }
        while (p->pos < p->len && isdigit((unsigned char)p->s[p->pos])) p->pos++;
    }
    size_t n = p->pos - start;
    if (n >= 128) {
        jp_set_err(p, "JSON number too long");
        return NULL;
    }
    char tmp[128];
    memcpy(tmp, p->s + start, n);
    tmp[n] = '\0';

    JsonVal* v = (JsonVal*)calloc(1, sizeof(JsonVal));
    if (!v) {
        jp_set_err(p, "out of memory");
        return NULL;
    }
    v->kind = JV_NUM;
    errno = 0;
    char* endp = NULL;
    double d = strtod(tmp, &endp);
    if (errno == ERANGE || !endp || *endp != '\0' || !isfinite(d)) {
        free(v);
        jp_set_err(p, "JSON number out of finite range");
        return NULL;
    }
    v->u.num.d = d;
    if (is_int) {
        errno = 0;
        char* iend = NULL;
        long long iv = strtoll(tmp, &iend, 10);
        if (errno == 0 && iend && *iend == '\0') {
            v->u.num.is_int = true;
            v->u.num.i = (int64_t)iv;
        } else {
            v->u.num.is_int = false;
        }
    } else {
        v->u.num.is_int = false;
    }
    return v;
}

static JsonVal* jp_parse_array(JsonParser* p) {
    if (++p->depth > GUEST_MAX_JSON_DEPTH) {
        jp_set_err(p, "JSON nesting too deep");
        return NULL;
    }
    p->pos++; /* '[' */
    JsonVal* v = (JsonVal*)calloc(1, sizeof(JsonVal));
    if (!v) {
        jp_set_err(p, "out of memory");
        return NULL;
    }
    v->kind = JV_ARR;
    jp_skip_ws(p);
    if (p->pos < p->len && p->s[p->pos] == ']') {
        p->pos++;
        p->depth--;
        return v;
    }
    for (;;) {
        jp_skip_ws(p);
        JsonVal* item = jp_parse_value(p);
        if (!item) {
            json_free(v);
            return NULL;
        }
        if (v->u.arr.len == v->u.arr.cap) {
            size_t ncap = v->u.arr.cap == 0 ? 16 : v->u.arr.cap * 2;
            JsonVal** ni = (JsonVal**)realloc(v->u.arr.items, ncap * sizeof(JsonVal*));
            if (!ni) {
                json_free(item);
                json_free(v);
                jp_set_err(p, "out of memory");
                return NULL;
            }
            v->u.arr.items = ni;
            v->u.arr.cap = ncap;
        }
        v->u.arr.items[v->u.arr.len++] = item;
        jp_skip_ws(p);
        if (p->pos >= p->len) {
            json_free(v);
            jp_set_err(p, "unterminated JSON array");
            return NULL;
        }
        if (p->s[p->pos] == ',') {
            p->pos++;
            continue;
        }
        if (p->s[p->pos] == ']') {
            p->pos++;
            p->depth--;
            return v;
        }
        json_free(v);
        jp_set_err(p, "expected ',' or ']' in JSON array");
        return NULL;
    }
}

static JsonVal* jp_parse_object(JsonParser* p) {
    if (++p->depth > GUEST_MAX_JSON_DEPTH) {
        jp_set_err(p, "JSON nesting too deep");
        return NULL;
    }
    p->pos++; /* '{' */
    JsonVal* v = (JsonVal*)calloc(1, sizeof(JsonVal));
    if (!v) {
        jp_set_err(p, "out of memory");
        return NULL;
    }
    v->kind = JV_OBJ;
    jp_skip_ws(p);
    if (p->pos < p->len && p->s[p->pos] == '}') {
        p->pos++;
        p->depth--;
        return v;
    }
    for (;;) {
        jp_skip_ws(p);
        char* key = NULL;
        size_t key_len = 0;
        if (!jp_parse_raw_string(p, &key, &key_len)) {
            json_free(v);
            return NULL;
        }
        for (size_t i = 0; i < v->u.obj.len; i++) {
            if (v->u.obj.members[i].key_len == key_len &&
                memcmp(v->u.obj.members[i].key, key, key_len) == 0) {
                free(key);
                json_free(v);
                jp_set_err(p, "duplicate key in JSON object");
                return NULL;
            }
        }
        jp_skip_ws(p);
        if (p->pos >= p->len || p->s[p->pos] != ':') {
            free(key);
            json_free(v);
            jp_set_err(p, "expected ':' in JSON object");
            return NULL;
        }
        p->pos++;
        jp_skip_ws(p);
        JsonVal* val = jp_parse_value(p);
        if (!val) {
            free(key);
            json_free(v);
            return NULL;
        }
        if (v->u.obj.len == v->u.obj.cap) {
            size_t ncap = v->u.obj.cap == 0 ? 8 : v->u.obj.cap * 2;
            JsonMember* nm = (JsonMember*)realloc(v->u.obj.members, ncap * sizeof(JsonMember));
            if (!nm) {
                free(key);
                json_free(val);
                json_free(v);
                jp_set_err(p, "out of memory");
                return NULL;
            }
            v->u.obj.members = nm;
            v->u.obj.cap = ncap;
        }
        v->u.obj.members[v->u.obj.len].key = key;
        v->u.obj.members[v->u.obj.len].key_len = key_len;
        v->u.obj.members[v->u.obj.len].val = val;
        v->u.obj.len++;

        jp_skip_ws(p);
        if (p->pos >= p->len) {
            json_free(v);
            jp_set_err(p, "unterminated JSON object");
            return NULL;
        }
        if (p->s[p->pos] == ',') {
            p->pos++;
            continue;
        }
        if (p->s[p->pos] == '}') {
            p->pos++;
            p->depth--;
            return v;
        }
        json_free(v);
        jp_set_err(p, "expected ',' or '}' in JSON object");
        return NULL;
    }
}

static JsonVal* jp_parse_value(JsonParser* p) {
    jp_skip_ws(p);
    if (p->pos >= p->len) {
        jp_set_err(p, "unexpected end of JSON input");
        return NULL;
    }
    char c = p->s[p->pos];
    if (c == '{') return jp_parse_object(p);
    if (c == '[') return jp_parse_array(p);
    if (c == '"') {
        char* s = NULL;
        size_t slen = 0;
        if (!jp_parse_raw_string(p, &s, &slen)) return NULL;
        JsonVal* v = (JsonVal*)calloc(1, sizeof(JsonVal));
        if (!v) {
            free(s);
            jp_set_err(p, "out of memory");
            return NULL;
        }
        v->kind = JV_STR;
        v->u.str.s = s;
        v->u.str.len = slen;
        return v;
    }
    if (c == 't' && p->pos + 4 <= p->len && memcmp(p->s + p->pos, "true", 4) == 0) {
        p->pos += 4;
        JsonVal* v = (JsonVal*)calloc(1, sizeof(JsonVal));
        if (!v) {
            jp_set_err(p, "out of memory");
            return NULL;
        }
        v->kind = JV_BOOL;
        v->u.b = true;
        return v;
    }
    if (c == 'f' && p->pos + 5 <= p->len && memcmp(p->s + p->pos, "false", 5) == 0) {
        p->pos += 5;
        JsonVal* v = (JsonVal*)calloc(1, sizeof(JsonVal));
        if (!v) {
            jp_set_err(p, "out of memory");
            return NULL;
        }
        v->kind = JV_BOOL;
        v->u.b = false;
        return v;
    }
    if (c == 'n' && p->pos + 4 <= p->len && memcmp(p->s + p->pos, "null", 4) == 0) {
        p->pos += 4;
        JsonVal* v = (JsonVal*)calloc(1, sizeof(JsonVal));
        if (!v) {
            jp_set_err(p, "out of memory");
            return NULL;
        }
        v->kind = JV_NULL;
        return v;
    }
    if (c == '-' || isdigit((unsigned char)c)) {
        return jp_parse_number(p);
    }
    jp_set_err(p, "invalid token in JSON input");
    return NULL;
}

static JsonVal* json_parse(const char* s, size_t len, char* err_out, size_t err_cap) {
    JsonParser p;
    memset(&p, 0, sizeof(p));
    p.s = s;
    p.len = len;
    JsonVal* v = jp_parse_value(&p);
    if (!v) {
        snprintf(err_out, err_cap, "%s", p.err[0] ? p.err : "invalid JSON");
        return NULL;
    }
    jp_skip_ws(&p);
    if (p.pos != p.len) {
        json_free(v);
        snprintf(err_out, err_cap, "unexpected trailing data in JSON input");
        return NULL;
    }
    return v;
}

static bool json_write_val(ByteBuf* b, const JsonVal* v) {
    switch (v->kind) {
        case JV_NULL:
            return buf_append(b, "null", 4);
        case JV_BOOL:
            return buf_append_cstr(b, v->u.b ? "true" : "false");
        case JV_NUM:
            return v->u.num.is_int ? buf_append_i64(b, v->u.num.i) : buf_append_double(b, v->u.num.d);
        case JV_STR:
            return json_append_str(b, v->u.str.s, v->u.str.len);
        case JV_ARR:
            if (!buf_append_ch(b, '[')) return false;
            for (size_t i = 0; i < v->u.arr.len; i++) {
                if (i > 0 && !buf_append_ch(b, ',')) return false;
                if (!json_write_val(b, v->u.arr.items[i])) return false;
            }
            return buf_append_ch(b, ']');
        case JV_OBJ:
            if (!buf_append_ch(b, '{')) return false;
            for (size_t i = 0; i < v->u.obj.len; i++) {
                if (i > 0 && !buf_append_ch(b, ',')) return false;
                if (!json_append_str(b, v->u.obj.members[i].key, v->u.obj.members[i].key_len)) return false;
                if (!buf_append_ch(b, ':')) return false;
                if (!json_write_val(b, v->u.obj.members[i].val)) return false;
            }
            return buf_append_ch(b, '}');
    }
    return false;
}

static const JsonVal* json_obj_get(const JsonVal* obj, const char* key) {
    if (!obj || obj->kind != JV_OBJ) return NULL;
    size_t klen = strlen(key);
    for (size_t i = 0; i < obj->u.obj.len; i++) {
        if (obj->u.obj.members[i].key_len == klen &&
            memcmp(obj->u.obj.members[i].key, key, klen) == 0) {
            return obj->u.obj.members[i].val;
        }
    }
    return NULL;
}

static bool json_has_nul(const JsonVal* v) {
    return v->kind == JV_STR && v->u.str.len > 0 && memchr(v->u.str.s, '\0', v->u.str.len) != NULL;
}

static bool json_parse_byte_array(const JsonVal* arr, uint8_t** out_data, size_t* out_len, bool require_nonempty, char* err, size_t err_cap) {
    if (!arr || arr->kind != JV_ARR) {
        snprintf(err, err_cap, "expected byte array");
        return false;
    }
    size_t n = arr->u.arr.len;
    if (require_nonempty && n == 0) {
        snprintf(err, err_cap, "expected nonempty byte array");
        return false;
    }
    uint8_t* data = n > 0 ? (uint8_t*)malloc(n) : NULL;
    if (n > 0 && !data) {
        snprintf(err, err_cap, "out of memory");
        return false;
    }
    for (size_t i = 0; i < n; i++) {
        const JsonVal* el = arr->u.arr.items[i];
        if (!el || el->kind != JV_NUM || !el->u.num.is_int || el->u.num.i < 0 || el->u.num.i > 255) {
            free(data);
            snprintf(err, err_cap, "byte array element must be an integer in 0..255");
            return false;
        }
        data[i] = (uint8_t)el->u.num.i;
    }
    *out_data = data;
    *out_len = n;
    return true;
}

static bool json_parse_dim(const JsonVal* v, const char* name, int* out, char* err, size_t err_cap) {
    if (!v || v->kind != JV_NUM || !v->u.num.is_int || v->u.num.i < 1 || v->u.num.i > 65535) {
        snprintf(err, err_cap, "%s must be an integer in 1..65535", name);
        return false;
    }
    *out = (int)v->u.num.i;
    return true;
}

static bool json_parse_timeout(const JsonVal* v, const char* name, double max_sec, bool enforce_max, double* out, char* err, size_t err_cap) {
    if (!v || v->kind != JV_NUM) {
        snprintf(err, err_cap, "%s must be a finite positive number", name);
        return false;
    }
    double d = v->u.num.is_int ? (double)v->u.num.i : v->u.num.d;
    if (!isfinite(d) || d <= 0.0 || (enforce_max && d > max_sec)) {
        if (enforce_max) {
            snprintf(err, err_cap, "%s must be finite in (0, %g]", name, max_sec);
        } else {
            snprintf(err, err_cap, "%s must be finite and > 0", name);
        }
        return false;
    }
    *out = d;
    return true;
}

/* ============================================================================
 * 3. Time, FD, Path & Executable Utilities
 * ========================================================================== */

static int64_t now_mono_ns(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) return 0;
    return (int64_t)ts.tv_sec * GUEST_NS_PER_SEC + (int64_t)ts.tv_nsec;
}

static int64_t sec_to_ns_clamped(double sec) {
    if (!isfinite(sec) || sec <= 0.0) return 0;
    double max_sec = 86400.0;
    if (sec > max_sec) sec = max_sec;
    return (int64_t)(sec * (double)GUEST_NS_PER_SEC + 0.5);
}

static void sleep_ms(int ms) {
    struct timespec req;
    req.tv_sec = ms / 1000;
    req.tv_nsec = (long)(ms % 1000) * 1000000L;
    while (nanosleep(&req, &req) == -1 && errno == EINTR) {}
}

static bool set_cloexec(int fd) {
    int flags = fcntl(fd, F_GETFD);
    if (flags < 0) return false;
    return fcntl(fd, F_SETFD, flags | FD_CLOEXEC) == 0;
}

static bool set_nonblock(int fd) {
    int flags = fcntl(fd, F_GETFL);
    if (flags < 0) return false;
    return fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0;
}

static bool make_pipe_cloexec(int fds[2]) {
#ifdef __linux__
    return pipe2(fds, O_CLOEXEC) == 0;
#else
    if (pipe(fds) != 0) return false;
    if (!set_cloexec(fds[0]) || !set_cloexec(fds[1])) {
        close(fds[0]);
        close(fds[1]);
        return false;
    }
    return true;
#endif
}

static int make_unix_stream_cloexec(void) {
#ifdef __linux__
    return socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
#else
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    if (!set_cloexec(fd)) {
        close(fd);
        return -1;
    }
    return fd;
#endif
}

static bool write_all_fd(int fd, const char* data, size_t len) {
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

static bool get_pts_slave_name(int master_fd, char* out, size_t cap) {
#ifdef __linux__
    return ptsname_r(master_fd, out, cap) == 0;
#else
    const char* name = ptsname(master_fd);
    if (!name) return false;
    size_t n = strlen(name);
    if (n + 1 > cap) return false;
    memcpy(out, name, n + 1);
    return true;
#endif
}

static bool read_self_exe(ByteBuf* out) {
    buf_clear(out);
#ifdef __linux__
    size_t cap = 256;
    for (;;) {
        char* tmp = (char*)malloc(cap);
        if (!tmp) return false;
        ssize_t n = readlink("/proc/self/exe", tmp, cap);
        if (n < 0) {
            free(tmp);
            return false;
        }
        if ((size_t)n < cap) {
            bool ok = buf_append(out, tmp, (size_t)n);
            free(tmp);
            return ok;
        }
        free(tmp);
        if (cap > (1U << 20)) return false;
        cap *= 2;
    }
#elif defined(__APPLE__)
    uint32_t sz = 0;
    _NSGetExecutablePath(NULL, &sz);
    if (sz == 0) return false;
    char* tmp = (char*)malloc(sz + 1);
    if (!tmp) return false;
    if (_NSGetExecutablePath(tmp, &sz) != 0) {
        free(tmp);
        return false;
    }
    bool ok = buf_append_cstr(out, tmp);
    free(tmp);
    return ok;
#else
    return false;
#endif
}

static bool validate_private_dir_path(const char* dir) {
    if (!dir) return false;
    if (strncmp(dir, GUEST_DIR_PREFIX, GUEST_DIR_PREFIX_LEN) != 0) return false;
    const char* suffix = dir + GUEST_DIR_PREFIX_LEN;
    if (suffix[0] == '\0') return false;
    if (strchr(suffix, '/') != NULL) return false;
    return true;
}

static bool validate_owned_private_dir(const char* dir, char* err, size_t err_cap) {
    if (!validate_private_dir_path(dir)) {
        snprintf(err, err_cap, "invalid session directory path");
        return false;
    }
    struct stat st;
    if (lstat(dir, &st) != 0) {
        snprintf(err, err_cap, "lstat session directory: %s", strerror(errno));
        return false;
    }
    if (!S_ISDIR(st.st_mode)) {
        snprintf(err, err_cap, "session directory is not a directory");
        return false;
    }
    if (st.st_uid != geteuid()) {
        snprintf(err, err_cap, "session directory is not owned by current user");
        return false;
    }
    if ((st.st_mode & 0777) != 0700) {
        snprintf(err, err_cap, "session directory must have mode 0700");
        return false;
    }
    return true;
}

static void cleanup_private_dir(const char* dir) {
    if (!validate_private_dir_path(dir)) return;
    char sock_path[PATH_MAX];
    int n = snprintf(sock_path, sizeof(sock_path), "%s/socket", dir);
    if (n > 0 && (size_t)n < sizeof(sock_path)) {
        unlink(sock_path);
    }
    rmdir(dir);
}

static char* resolve_executable(const char* prog, int* err_out) {
    *err_out = ENOENT;
    if (!prog || prog[0] == '\0') return NULL;
    if (strchr(prog, '/') != NULL) {
        char* dup = (char*)malloc(strlen(prog) + 1);
        if (!dup) {
            *err_out = ENOMEM;
            return NULL;
        }
        strcpy(dup, prog);
        *err_out = 0;
        return dup;
    }
    const char* path_env = getenv("PATH");
    if (!path_env) path_env = "/bin:/usr/bin";
    if (path_env[0] == '\0') {
        *err_out = ENOENT;
        return NULL;
    }
    int saved_err = ENOENT;
    size_t prog_len = strlen(prog);
    const char* p = path_env;
    for (;;) {
        const char* colon = strchr(p, ':');
        size_t dir_len = colon ? (size_t)(colon - p) : strlen(p);
        const char* dir = dir_len == 0 ? "." : p;
        size_t use_len = dir_len == 0 ? 1 : dir_len;
        bool need_slash = (dir[use_len - 1] != '/');
        size_t full_len = use_len + (need_slash ? 1 : 0) + prog_len;
        char* cand = (char*)malloc(full_len + 1);
        if (!cand) {
            *err_out = ENOMEM;
            return NULL;
        }
        memcpy(cand, dir, use_len);
        size_t pos = use_len;
        if (need_slash) cand[pos++] = '/';
        memcpy(cand + pos, prog, prog_len);
        cand[pos + prog_len] = '\0';

        struct stat st;
        if (stat(cand, &st) == 0 && !S_ISDIR(st.st_mode)) {
            if (access(cand, X_OK) == 0) {
                *err_out = 0;
                return cand;
            }
            if (errno == EACCES || errno == EPERM) saved_err = errno;
        } else if (errno == EACCES || errno == EPERM) {
            saved_err = errno;
        }
        free(cand);
        if (!colon) break;
        p = colon + 1;
    }
    *err_out = saved_err;
    return NULL;
}

static size_t find_bytes(const uint8_t* hay, size_t hay_len, const uint8_t* needle, size_t needle_len) {
    if (needle_len == 0) return 0;
    if (needle_len > hay_len) return SIZE_MAX;
    size_t limit = hay_len - needle_len;
    for (size_t i = 0; i <= limit; i++) {
        if (hay[i] == needle[0] && memcmp(hay + i, needle, needle_len) == 0) {
            return i;
        }
    }
    return SIZE_MAX;
}

/* ============================================================================
 * 4. Normalized Termios Snapshot & Comparison
 * ========================================================================== */

typedef struct {
    uint64_t iflag;
    uint64_t oflag;
    uint64_t cflag;
    uint64_t lflag;
    uint64_t ispeed;
    uint64_t ospeed;
    uint8_t cc[32];
} GuestTermios;

static bool capture_termios(int fd, GuestTermios* out) {
    memset(out, 0, sizeof(*out));
    struct termios t;
    memset(&t, 0, sizeof(t));
#ifdef __linux__
    if (ioctl(fd, TCGETS, &t) != 0) return false;
    uint64_t lflag = (uint64_t)t.c_lflag & ~(uint64_t)PENDIN;
    uint64_t cflag = (uint64_t)t.c_cflag;
    uint64_t out_baud = cflag & (uint64_t)CBAUD;
    uint64_t in_baud = (cflag & (uint64_t)CIBAUD) >> IBSHIFT;
    if (in_baud == out_baud && out_baud != (uint64_t)BOTHER) {
        cflag &= ~(uint64_t)CIBAUD;
    }
    out->iflag = (uint64_t)t.c_iflag;
    out->oflag = (uint64_t)t.c_oflag;
    out->cflag = cflag;
    out->lflag = lflag;
    out->ispeed = (in_baud == 0 && out_baud != (uint64_t)BOTHER) ? out_baud : in_baud;
    out->ospeed = out_baud;
#else
    if (tcgetattr(fd, &t) != 0) return false;
    uint64_t lflag = (uint64_t)t.c_lflag;
#ifdef PENDIN
    lflag &= ~(uint64_t)PENDIN;
#endif
    out->iflag = (uint64_t)t.c_iflag;
    out->oflag = (uint64_t)t.c_oflag;
    out->cflag = (uint64_t)t.c_cflag;
    out->lflag = lflag;
    out->ispeed = (uint64_t)cfgetispeed(&t);
    out->ospeed = (uint64_t)cfgetospeed(&t);
#endif
    for (size_t i = 0; i < 32; i++) {
        out->cc[i] = (i < (size_t)NCCS) ? (uint8_t)t.c_cc[i] : 0;
    }
    return true;
}

static bool guest_termios_eq(const GuestTermios* a, const GuestTermios* b) {
    return a->iflag == b->iflag &&
           a->oflag == b->oflag &&
           a->cflag == b->cflag &&
           a->lflag == b->lflag &&
           a->ispeed == b->ispeed &&
           a->ospeed == b->ospeed &&
           memcmp(a->cc, b->cc, sizeof(a->cc)) == 0;
}

static bool json_append_termios(ByteBuf* b, const GuestTermios* t) {
    return buf_append_ch(b, '[') &&
           buf_append_u64(b, t->iflag) && buf_append_ch(b, ',') &&
           buf_append_u64(b, t->oflag) && buf_append_ch(b, ',') &&
           buf_append_u64(b, t->cflag) && buf_append_ch(b, ',') &&
           buf_append_u64(b, t->lflag) && buf_append_ch(b, ',') &&
           buf_append_u64(b, t->ispeed) && buf_append_ch(b, ',') &&
           buf_append_u64(b, t->ospeed) && buf_append_ch(b, ',') &&
           json_append_bytes(b, t->cc, 32) &&
           buf_append_ch(b, ']');
}

/* ============================================================================
 * 5. Parsed Start / Serve Request Structure
 * ========================================================================== */

typedef struct {
    char* dir;
    char** argv;
    size_t argc;
    int rows;
    int cols;
    bool has_input;
    uint8_t* input;
    size_t input_len;
    double timeout_sec;
} StartReq;

static void start_req_free(StartReq* r) {
    free(r->dir);
    if (r->argv) {
        for (size_t i = 0; i < r->argc; i++) free(r->argv[i]);
        free(r->argv);
    }
    free(r->input);
    memset(r, 0, sizeof(*r));
}

static bool parse_start_req_json(const char* raw, bool expect_dir, StartReq* out, char* err, size_t err_cap) {
    memset(out, 0, sizeof(*out));
    JsonVal* root = json_parse(raw, strlen(raw), err, err_cap);
    if (!root) return false;
    if (root->kind != JV_OBJ) {
        snprintf(err, err_cap, "expected JSON object");
        json_free(root);
        return false;
    }

    for (size_t i = 0; i < root->u.obj.len; i++) {
        const char* k = root->u.obj.members[i].key;
        if (strcmp(k, "argv") != 0 &&
            strcmp(k, "rows") != 0 &&
            strcmp(k, "columns") != 0 &&
            strcmp(k, "input") != 0 &&
            strcmp(k, "timeout") != 0 &&
            (!expect_dir || strcmp(k, "dir") != 0)) {
            snprintf(err, err_cap, "unknown request field: %s", k);
            json_free(root);
            return false;
        }
    }

    if (expect_dir) {
        const JsonVal* dv = json_obj_get(root, "dir");
        if (!dv || dv->kind != JV_STR || dv->u.str.len == 0 || json_has_nul(dv)) {
            snprintf(err, err_cap, "dir must be a nonempty NUL-free string");
            goto fail;
        }
        out->dir = (char*)malloc(dv->u.str.len + 1);
        if (!out->dir) {
            snprintf(err, err_cap, "out of memory");
            goto fail;
        }
        memcpy(out->dir, dv->u.str.s, dv->u.str.len + 1);
    }

    const JsonVal* av = json_obj_get(root, "argv");
    if (!av || av->kind != JV_ARR || av->u.arr.len == 0) {
        snprintf(err, err_cap, "argv must be a nonempty array of strings");
        goto fail;
    }
    out->argc = av->u.arr.len;
    out->argv = (char**)calloc(out->argc + 1, sizeof(char*));
    if (!out->argv) {
        snprintf(err, err_cap, "out of memory");
        goto fail;
    }
    for (size_t i = 0; i < out->argc; i++) {
        const JsonVal* el = av->u.arr.items[i];
        if (!el || el->kind != JV_STR || json_has_nul(el)) {
            snprintf(err, err_cap, "argv entries must be NUL-free strings");
            goto fail;
        }
        if (i == 0 && el->u.str.len == 0) {
            snprintf(err, err_cap, "argv[0] must not be empty");
            goto fail;
        }
        out->argv[i] = (char*)malloc(el->u.str.len + 1);
        if (!out->argv[i]) {
            snprintf(err, err_cap, "out of memory");
            goto fail;
        }
        memcpy(out->argv[i], el->u.str.s, el->u.str.len + 1);
    }

    if (!json_parse_dim(json_obj_get(root, "rows"), "rows", &out->rows, err, err_cap)) goto fail;
    if (!json_parse_dim(json_obj_get(root, "columns"), "columns", &out->cols, err, err_cap)) goto fail;
    if (!json_parse_timeout(json_obj_get(root, "timeout"), "timeout", 60.0, true, &out->timeout_sec, err, err_cap)) goto fail;

    const JsonVal* iv = json_obj_get(root, "input");
    if (iv && iv->kind != JV_NULL) {
        out->has_input = true;
        if (!json_parse_byte_array(iv, &out->input, &out->input_len, false, err, err_cap)) goto fail;
    } else {
        out->has_input = false;
    }

    json_free(root);
    return true;

fail:
    json_free(root);
    start_req_free(out);
    return false;
}

static bool serialize_serve_req(ByteBuf* out, const StartReq* req, const char* dir) {
    buf_clear(out);
    if (!buf_append_cstr(out, "{\"dir\":") || !json_append_cstr(out, dir)) return false;
    if (!buf_append_cstr(out, ",\"argv\":[")) return false;
    for (size_t i = 0; i < req->argc; i++) {
        if (i > 0 && !buf_append_ch(out, ',')) return false;
        if (!json_append_cstr(out, req->argv[i])) return false;
    }
    if (!buf_append_cstr(out, "],\"rows\":") || !buf_append_i64(out, (int64_t)req->rows)) return false;
    if (!buf_append_cstr(out, ",\"columns\":") || !buf_append_i64(out, (int64_t)req->cols)) return false;
    if (!buf_append_cstr(out, ",\"input\":")) return false;
    if (req->has_input) {
        if (!json_append_bytes(out, req->input, req->input_len)) return false;
    } else {
        if (!buf_append_cstr(out, "null")) return false;
    }
    if (!buf_append_cstr(out, ",\"timeout\":") || !buf_append_double(out, req->timeout_sec)) return false;
    return buf_append_ch(out, '}');
}

/* ============================================================================
 * 6. Snapshot Entry Helper (Physical lstat)
 * ========================================================================== */

const char* tky_guest_self_exe(void) {
    ByteBuf b;
    buf_init(&b);
    if (!read_self_exe(&b)) {
        buf_free(&b);
        return tls_return_cstr("");
    }
    const char* res = tls_return_buf(&b);
    buf_free(&b);
    return res;
}

const char* tky_guest_lstat_entry(const char* path) {
    if (!path || path[0] == '\0') {
        return tls_return_cstr("ERR:snapshot path must not be empty");
    }

    ByteBuf out;
    buf_init(&out);
    struct stat st;
    if (lstat(path, &st) != 0) {
        int e = errno;
        if (e == ENOENT) {
            bool ok = buf_append_cstr(&out, "OK:{\"path\":") &&
                      json_append_cstr(&out, path) &&
                      buf_append_cstr(&out, ",\"kind\":\"missing\",\"data\":[],\"target\":[]}");
            const char* res = ok ? tls_return_buf(&out) : tls_return_cstr("ERR:out of memory");
            buf_free(&out);
            return res;
        }
        char msg[PATH_MAX + 128];
        snprintf(msg, sizeof(msg), "ERR:lstat %s: %s", path, strerror(e));
        buf_free(&out);
        return tls_return_cstr(msg);
    }

    if (S_ISREG(st.st_mode)) {
        int fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
        if (fd < 0) {
            char msg[PATH_MAX + 128];
            snprintf(msg, sizeof(msg), "ERR:open %s: %s", path, strerror(errno));
            buf_free(&out);
            return tls_return_cstr(msg);
        }
        struct stat fst;
        if (fstat(fd, &fst) != 0 || !S_ISREG(fst.st_mode)) {
            int e = errno;
            close(fd);
            char msg[PATH_MAX + 128];
            snprintf(msg, sizeof(msg), "ERR:file changed or unsupported during read %s: %s",
                     path, e ? strerror(e) : "not a regular file");
            buf_free(&out);
            return tls_return_cstr(msg);
        }
        ByteBuf data;
        buf_init(&data);
        char chunk[16384];
        for (;;) {
            ssize_t n = read(fd, chunk, sizeof(chunk));
            if (n < 0) {
                if (errno == EINTR) continue;
                int e = errno;
                close(fd);
                buf_free(&data);
                buf_free(&out);
                char msg[PATH_MAX + 128];
                snprintf(msg, sizeof(msg), "ERR:read %s: %s", path, strerror(e));
                return tls_return_cstr(msg);
            }
            if (n == 0) break;
            if (!buf_append(&data, chunk, (size_t)n)) {
                close(fd);
                buf_free(&data);
                buf_free(&out);
                return tls_return_cstr("ERR:out of memory reading file");
            }
        }
        close(fd);
        bool ok = buf_append_cstr(&out, "OK:{\"path\":") &&
                  json_append_cstr(&out, path) &&
                  buf_append_cstr(&out, ",\"kind\":\"file\",\"data\":") &&
                  json_append_bytes(&out, (const uint8_t*)data.data, data.len) &&
                  buf_append_cstr(&out, ",\"target\":[]}");
        buf_free(&data);
        const char* res = ok ? tls_return_buf(&out) : tls_return_cstr("ERR:out of memory");
        buf_free(&out);
        return res;
    }

    if (S_ISDIR(st.st_mode)) {
        bool ok = buf_append_cstr(&out, "OK:{\"path\":") &&
                  json_append_cstr(&out, path) &&
                  buf_append_cstr(&out, ",\"kind\":\"directory\",\"data\":[],\"target\":[]}");
        const char* res = ok ? tls_return_buf(&out) : tls_return_cstr("ERR:out of memory");
        buf_free(&out);
        return res;
    }

    if (S_ISLNK(st.st_mode)) {
        size_t cap = 256;
        char* target = NULL;
        ssize_t n = -1;
        for (;;) {
            target = (char*)malloc(cap);
            if (!target) {
                buf_free(&out);
                return tls_return_cstr("ERR:out of memory");
            }
            n = readlink(path, target, cap);
            if (n < 0) {
                int e = errno;
                free(target);
                buf_free(&out);
                char msg[PATH_MAX + 128];
                snprintf(msg, sizeof(msg), "ERR:readlink %s: %s", path, strerror(e));
                return tls_return_cstr(msg);
            }
            if ((size_t)n < cap) break;
            free(target);
            if (cap > (1U << 20)) {
                buf_free(&out);
                return tls_return_cstr("ERR:symlink target too large");
            }
            cap *= 2;
        }
        bool ok = buf_append_cstr(&out, "OK:{\"path\":") &&
                  json_append_cstr(&out, path) &&
                  buf_append_cstr(&out, ",\"kind\":\"symlink\",\"data\":[],\"target\":") &&
                  json_append_bytes(&out, (const uint8_t*)target, (size_t)n) &&
                  buf_append_ch(&out, '}');
        free(target);
        const char* res = ok ? tls_return_buf(&out) : tls_return_cstr("ERR:out of memory");
        buf_free(&out);
        return res;
    }

    buf_free(&out);
    char msg[PATH_MAX + 128];
    snprintf(msg, sizeof(msg), "ERR:unsupported special file type for %s", path);
    return tls_return_cstr(msg);
}

/* ============================================================================
 * 7. PTY Start (posix_spawn with readiness pipe fd 3)
 * ========================================================================== */

const char* tky_guest_pty_start(const char* req_json) {
    if (!req_json) return tls_return_err("missing start request JSON");
    StartReq req;
    char err[256];
    if (!parse_start_req_json(req_json, false, &req, err, sizeof(err))) {
        return tls_return_err(err);
    }

    ByteBuf self_exe;
    buf_init(&self_exe);
    if (!read_self_exe(&self_exe) || self_exe.len == 0) {
        buf_free(&self_exe);
        start_req_free(&req);
        return tls_return_err("unable to resolve self executable path");
    }

    char dir_tmpl[] = "/tmp/caseyard-pty-XXXXXX";
    if (!mkdtemp(dir_tmpl)) {
        snprintf(err, sizeof(err), "mkdtemp: %s", strerror(errno));
        buf_free(&self_exe);
        start_req_free(&req);
        return tls_return_err(err);
    }
    if (chmod(dir_tmpl, 0700) != 0) {
        snprintf(err, sizeof(err), "chmod session directory: %s", strerror(errno));
        cleanup_private_dir(dir_tmpl);
        buf_free(&self_exe);
        start_req_free(&req);
        return tls_return_err(err);
    }

    struct sockaddr_un check_addr;
    if (strlen(dir_tmpl) + sizeof("/socket") > sizeof(check_addr.sun_path)) {
        cleanup_private_dir(dir_tmpl);
        buf_free(&self_exe);
        start_req_free(&req);
        return tls_return_err("socket path exceeds sun_path limit");
    }

    ByteBuf serve_json;
    buf_init(&serve_json);
    if (!serialize_serve_req(&serve_json, &req, dir_tmpl)) {
        buf_free(&serve_json);
        cleanup_private_dir(dir_tmpl);
        buf_free(&self_exe);
        start_req_free(&req);
        return tls_return_err("out of memory building serve request");
    }

    int ready_pipe[2] = { -1, -1 };
    if (!make_pipe_cloexec(ready_pipe)) {
        snprintf(err, sizeof(err), "pipe: %s", strerror(errno));
        buf_free(&serve_json);
        cleanup_private_dir(dir_tmpl);
        buf_free(&self_exe);
        start_req_free(&req);
        return tls_return_err(err);
    }

    int write_fd = ready_pipe[1];
    if (write_fd <= 3) {
        int dupfd = fcntl(write_fd, F_DUPFD_CLOEXEC, 4);
        if (dupfd < 0) {
            snprintf(err, sizeof(err), "fcntl F_DUPFD_CLOEXEC: %s", strerror(errno));
            close(ready_pipe[0]);
            close(ready_pipe[1]);
            buf_free(&serve_json);
            cleanup_private_dir(dir_tmpl);
            buf_free(&self_exe);
            start_req_free(&req);
            return tls_return_err(err);
        }
        close(write_fd);
        write_fd = dupfd;
    }

    int devnull = open("/dev/null", O_RDWR | O_CLOEXEC);
    if (devnull < 0) {
        snprintf(err, sizeof(err), "open /dev/null: %s", strerror(errno));
        close(ready_pipe[0]);
        close(write_fd);
        buf_free(&serve_json);
        cleanup_private_dir(dir_tmpl);
        buf_free(&self_exe);
        start_req_free(&req);
        return tls_return_err(err);
    }

    posix_spawn_file_actions_t fa;
    posix_spawn_file_actions_init(&fa);
    posix_spawn_file_actions_adddup2(&fa, devnull, STDIN_FILENO);
    posix_spawn_file_actions_adddup2(&fa, devnull, STDOUT_FILENO);
    posix_spawn_file_actions_adddup2(&fa, devnull, STDERR_FILENO);
    posix_spawn_file_actions_adddup2(&fa, write_fd, 3);

    posix_spawnattr_t attr;
    posix_spawnattr_init(&attr);
#ifdef POSIX_SPAWN_SETSID
    posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETSID);
#endif

    char* spawn_argv[4] = {
        self_exe.data,
        "serve",
        serve_json.data,
        NULL
    };
    pid_t pid = -1;
    int sp_rc = posix_spawn(&pid, self_exe.data, &fa, &attr, spawn_argv, environ);

    posix_spawnattr_destroy(&attr);
    posix_spawn_file_actions_destroy(&fa);
    close(devnull);
    close(write_fd);
    buf_free(&serve_json);
    buf_free(&self_exe);

    if (sp_rc != 0) {
        close(ready_pipe[0]);
        cleanup_private_dir(dir_tmpl);
        start_req_free(&req);
        snprintf(err, sizeof(err), "posix_spawn serve: %s", strerror(sp_rc));
        return tls_return_err(err);
    }

    double wait_budget = req.timeout_sec + 5.0;
    if (wait_budget > 65.0) wait_budget = 65.0;
    int64_t deadline_ns = now_mono_ns() + sec_to_ns_clamped(wait_budget);
    start_req_free(&req);

    ByteBuf reply;
    buf_init(&reply);
    bool got_line = false;
    bool timed_out = false;
    for (;;) {
        int64_t rem_ns = deadline_ns - now_mono_ns();
        if (rem_ns <= 0) {
            timed_out = true;
            break;
        }
        int timeout_ms = (int)((rem_ns + 999999LL) / 1000000LL);
        if (timeout_ms < 1) timeout_ms = 1;
        struct pollfd pfd;
        pfd.fd = ready_pipe[0];
        pfd.events = POLLIN;
        pfd.revents = 0;
        int prc = poll(&pfd, 1, timeout_ms);
        if (prc < 0) {
            if (errno == EINTR) continue;
            break;
        }
        if (prc == 0) {
            timed_out = true;
            break;
        }
        char chunk[4096];
        ssize_t n = read(ready_pipe[0], chunk, sizeof(chunk));
        if (n < 0) {
            if (errno == EINTR) continue;
            break;
        }
        if (n == 0) break;
        char* nl = (char*)memchr(chunk, '\n', (size_t)n);
        size_t take = nl ? (size_t)(nl - chunk) : (size_t)n;
        if (reply.len + take > GUEST_MAX_LINE_BYTES) break;
        if (!buf_append(&reply, chunk, take)) break;
        if (nl) {
            got_line = true;
            break;
        }
    }
    close(ready_pipe[0]);

    if (timed_out) {
        kill(-pid, SIGKILL);
        kill(pid, SIGKILL);
        int st = 0;
        while (waitpid(pid, &st, 0) < 0 && errno == EINTR) {}
        cleanup_private_dir(dir_tmpl);
        buf_free(&reply);
        return tls_return_err("timed out waiting for PTY session server readiness");
    }

    if (got_line && reply.len > 0 && reply.data[0] == '{') {
        char jerr[128];
        JsonVal* parsed = json_parse(reply.data, reply.len, jerr, sizeof(jerr));
        if (parsed && parsed->kind == JV_OBJ) {
            const JsonVal* okv = json_obj_get(parsed, "ok");
            if (okv && okv->kind == JV_BOOL && okv->u.b) {
                json_free(parsed);
                const char* res = tls_return_buf(&reply);
                buf_free(&reply);
                return res;
            }
            if (okv && okv->kind == JV_BOOL && !okv->u.b) {
                json_free(parsed);
                int st = 0;
                while (waitpid(pid, &st, 0) < 0 && errno == EINTR) {}
                cleanup_private_dir(dir_tmpl);
                const char* res = tls_return_buf(&reply);
                buf_free(&reply);
                return res;
            }
        }
        json_free(parsed);
    }

    int st = 0;
    while (waitpid(pid, &st, 0) < 0 && errno == EINTR) {}
    cleanup_private_dir(dir_tmpl);
    buf_free(&reply);
    return tls_return_err("PTY session server failed before becoming ready");
}

/* ============================================================================
 * 8. PTY Session Server (single-threaded poll loop)
 * ========================================================================== */

typedef enum {
    REQ_NONE = 0,
    REQ_EXPECT,
    REQ_WAIT,
    REQ_SEND
} ActiveReqKind;

typedef struct {
    int master_fd;
    int stdout_fd;
    int stdin_fd;
    int listen_fd;
    int client_fd;
    pid_t child_pid;
    bool child_exited;
    int exit_code;
    bool signaled;
    int term_signal;
    bool watchdog_fired;
    int64_t watchdog_ns;
    bool drain_timer_set;
    int64_t drain_deadline_ns;
    bool io_drained;

    ByteBuf stdout_buf;
    size_t stdout_cursor;
    ByteBuf term_buf;
    size_t term_cursor;

    bool has_input;
    uint8_t* input_bytes;
    size_t input_len;
    size_t input_off;
    bool unread_captured;
    ByteBuf unread_buf;

    GuestTermios initial_termios;
    GuestTermios current_termios;

    ByteBuf req_line;
    ByteBuf reply_buf;
    size_t reply_off;
    bool has_reply;
    bool closing_after_reply;

    ActiveReqKind active_req;
    int64_t req_deadline_ns;
    bool expect_stdout;
    uint8_t* expect_bytes;
    size_t expect_len;
    uint8_t* send_bytes;
    size_t send_len;
    size_t send_off;
} ServeState;

static void clear_active_req(ServeState* st) {
    free(st->expect_bytes);
    st->expect_bytes = NULL;
    st->expect_len = 0;
    free(st->send_bytes);
    st->send_bytes = NULL;
    st->send_len = 0;
    st->send_off = 0;
    st->active_req = REQ_NONE;
    st->req_deadline_ns = 0;
}

static void refresh_termios(ServeState* st) {
    if (st->master_fd < 0) return;
    GuestTermios cur;
    if (capture_termios(st->master_fd, &cur)) {
        st->current_termios = cur;
    }
}

static void capture_unread_on_exit(ServeState* st) {
    if (!st->has_input || st->unread_captured) return;
    st->unread_captured = true;
    buf_clear(&st->unread_buf);

    size_t pending = 0;
    if (st->stdin_fd >= 0) {
        int q = 0;
        if (ioctl(st->stdin_fd, FIONREAD, &q) == 0 && q > 0) {
            pending = (size_t)q;
            if (pending > st->input_off) pending = st->input_off;
        }
        close(st->stdin_fd);
        st->stdin_fd = -1;
    }
    size_t start = st->input_off - pending;
    if (start < st->input_len) {
        buf_append(&st->unread_buf, (const char*)(st->input_bytes + start), st->input_len - start);
    }
}

static void reap_child(ServeState* st) {
    if (st->child_exited || st->child_pid <= 0) return;
    int wstatus = 0;
    pid_t r = waitpid(st->child_pid, &wstatus, WNOHANG);
    if (r == st->child_pid) {
        st->child_exited = true;
        if (WIFEXITED(wstatus)) {
            st->signaled = false;
            st->exit_code = WEXITSTATUS(wstatus);
        } else if (WIFSIGNALED(wstatus)) {
            st->signaled = true;
            st->term_signal = WTERMSIG(wstatus);
        } else {
            st->signaled = false;
            st->exit_code = 0;
        }
        capture_unread_on_exit(st);
        if (!st->drain_timer_set) {
            st->drain_timer_set = true;
            st->drain_deadline_ns = now_mono_ns() + GUEST_POST_EXIT_DRAIN_NS;
        }
    }
}

static bool append_observation_json(ServeState* st, ByteBuf* out) {
    refresh_termios(st);
    bool restored = guest_termios_eq(&st->initial_termios, &st->current_termios);
    if (!buf_append_cstr(out, "{\"stdout\":")) return false;
    if (!json_append_bytes(out, (const uint8_t*)st->stdout_buf.data, st->stdout_buf.len)) return false;
    if (!buf_append_cstr(out, ",\"terminal\":")) return false;
    if (!json_append_bytes(out, (const uint8_t*)st->term_buf.data, st->term_buf.len)) return false;
    if (!buf_append_cstr(out, ",\"unreadInput\":")) return false;
    if (st->child_exited && st->has_input) {
        if (!json_append_bytes(out, (const uint8_t*)st->unread_buf.data, st->unread_buf.len)) return false;
    } else {
        if (!buf_append_cstr(out, "[]")) return false;
    }
    if (!buf_append_cstr(out, ",\"status\":")) return false;
    if (!st->child_exited) {
        if (!buf_append_cstr(out, "{\"kind\":\"running\"}")) return false;
    } else if (st->signaled) {
        if (!buf_append_cstr(out, "{\"kind\":\"signaled\",\"signal\":") ||
            !buf_append_i64(out, (int64_t)st->term_signal) ||
            !buf_append_ch(out, '}')) return false;
    } else {
        if (!buf_append_cstr(out, "{\"kind\":\"exited\",\"code\":") ||
            !buf_append_i64(out, (int64_t)st->exit_code) ||
            !buf_append_ch(out, '}')) return false;
    }
    if (!buf_append_cstr(out, ",\"termiosRestored\":")) return false;
    if (!buf_append_cstr(out, restored ? "true" : "false")) return false;
    if (!buf_append_cstr(out, ",\"initialTermios\":")) return false;
    if (!json_append_termios(out, &st->initial_termios)) return false;
    if (!buf_append_cstr(out, ",\"currentTermios\":")) return false;
    if (!json_append_termios(out, &st->current_termios)) return false;
    return buf_append_ch(out, '}');
}

static void queue_reply_ok_obs(ServeState* st) {
    buf_clear(&st->reply_buf);
    buf_append_cstr(&st->reply_buf, "{\"ok\":true,\"value\":");
    append_observation_json(st, &st->reply_buf);
    buf_append_cstr(&st->reply_buf, "}\n");
    st->reply_off = 0;
    st->has_reply = true;
}

static void queue_reply_ok_null(ServeState* st) {
    buf_clear(&st->reply_buf);
    buf_append_cstr(&st->reply_buf, "{\"ok\":true,\"value\":null}\n");
    st->reply_off = 0;
    st->has_reply = true;
}

static void queue_reply_err_obs(ServeState* st, const char* msg) {
    buf_clear(&st->reply_buf);
    buf_append_cstr(&st->reply_buf, "{\"ok\":false,\"error\":");
    json_append_cstr(&st->reply_buf, msg);
    buf_append_cstr(&st->reply_buf, ",\"observation\":");
    append_observation_json(st, &st->reply_buf);
    buf_append_cstr(&st->reply_buf, "}\n");
    st->reply_off = 0;
    st->has_reply = true;
}

static void queue_reply_err_null(ServeState* st, const char* msg) {
    buf_clear(&st->reply_buf);
    buf_append_cstr(&st->reply_buf, "{\"ok\":false,\"error\":");
    json_append_cstr(&st->reply_buf, msg);
    buf_append_cstr(&st->reply_buf, ",\"observation\":null}\n");
    st->reply_off = 0;
    st->has_reply = true;
}

static bool format_expect_error(ByteBuf* out, const char* reason, const char* chan, const uint8_t* bytes, size_t len) {
    buf_clear(out);
    if (!buf_append_cstr(out, reason) ||
        !buf_append_cstr(out, " waiting for ") ||
        !buf_append_cstr(out, chan) ||
        !buf_append_cstr(out, " bytes ")) return false;
    size_t show = len > 1024 ? 1024 : len;
    if (!json_append_bytes(out, bytes, show)) return false;
    if (len > show) {
        if (!buf_append_cstr(out, " (total ") ||
            !buf_append_u64(out, (uint64_t)len) ||
            !buf_append_cstr(out, " bytes)")) return false;
    }
    return true;
}

static bool check_expect_match(ServeState* st) {
    ByteBuf* ch = st->expect_stdout ? &st->stdout_buf : &st->term_buf;
    size_t* cur = st->expect_stdout ? &st->stdout_cursor : &st->term_cursor;
    if (*cur > ch->len) return false;
    size_t avail = ch->len - *cur;
    size_t pos = find_bytes((const uint8_t*)(ch->data + *cur), avail, st->expect_bytes, st->expect_len);
    if (pos == SIZE_MAX) return false;
    *cur += pos + st->expect_len;
    return true;
}

static void drain_fd_into_buf(int* fd_ptr, ByteBuf* dst) {
    if (*fd_ptr < 0) return;
    char chunk[16384];
    for (;;) {
        ssize_t n = read(*fd_ptr, chunk, sizeof(chunk));
        if (n > 0) {
            buf_append(dst, chunk, (size_t)n);
            continue;
        }
        if (n == 0) {
            close(*fd_ptr);
            *fd_ptr = -1;
            return;
        }
        if (errno == EINTR) continue;
        if (errno == EAGAIN || errno == EWOULDBLOCK) return;
        close(*fd_ptr);
        *fd_ptr = -1;
        return;
    }
}

static void pump_stdin_pipe(ServeState* st) {
    if (!st->has_input || st->stdin_fd < 0) return;
    while (st->input_off < st->input_len) {
        ssize_t n = write(st->stdin_fd, st->input_bytes + st->input_off, st->input_len - st->input_off);
        if (n > 0) {
            st->input_off += (size_t)n;
            continue;
        }
        if (n < 0 && errno == EINTR) continue;
        if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) return;
        /* EPIPE or error: child stopped reading stdin */
        capture_unread_on_exit(st);
        return;
    }
    close(st->stdin_fd);
    st->stdin_fd = -1;
}

static void pump_pty_send(ServeState* st) {
    if (st->active_req != REQ_SEND) return;
    if (st->send_off >= st->send_len) {
        clear_active_req(st);
        queue_reply_ok_obs(st);
        return;
    }
    if (st->master_fd < 0) {
        clear_active_req(st);
        queue_reply_err_obs(st, "send failed: PTY master is closed");
        return;
    }
    while (st->send_off < st->send_len) {
        ssize_t n = write(st->master_fd, st->send_bytes + st->send_off, st->send_len - st->send_off);
        if (n > 0) {
            st->send_off += (size_t)n;
            continue;
        }
        if (n < 0 && errno == EINTR) continue;
        if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) return;
        int e = errno;
        clear_active_req(st);
        char msg[128];
        snprintf(msg, sizeof(msg), "send failed writing to PTY: %s", strerror(e));
        queue_reply_err_obs(st, msg);
        return;
    }
    clear_active_req(st);
    queue_reply_ok_obs(st);
}

static int parse_signal_name(const char* name) {
    if (strcmp(name, "SIGINT") == 0) return SIGINT;
    if (strcmp(name, "SIGTERM") == 0) return SIGTERM;
    if (strcmp(name, "SIGHUP") == 0) return SIGHUP;
    if (strcmp(name, "SIGQUIT") == 0) return SIGQUIT;
    if (strcmp(name, "SIGKILL") == 0) return SIGKILL;
    if (strcmp(name, "SIGUSR1") == 0) return SIGUSR1;
    if (strcmp(name, "SIGUSR2") == 0) return SIGUSR2;
    return -1;
}

static void terminate_and_reap_child(ServeState* st) {
    if (st->child_exited || st->child_pid <= 0) return;
    if (kill(-st->child_pid, SIGTERM) == 0 || errno != ESRCH) {
        for (int i = 0; i < 50; i++) {
            reap_child(st);
            if (st->child_exited) return;
            sleep_ms(10);
        }
    }
    reap_child(st);
    if (st->child_exited) return;
    kill(-st->child_pid, SIGKILL);
    for (int i = 0; i < 100; i++) {
        reap_child(st);
        if (st->child_exited) return;
        sleep_ms(10);
    }
}

static void handle_client_request(ServeState* st) {
    char err[256];
    JsonVal* root = json_parse(st->req_line.data, st->req_line.len, err, sizeof(err));
    if (!root) {
        queue_reply_err_null(st, err);
        return;
    }
    if (root->kind != JV_OBJ) {
        json_free(root);
        queue_reply_err_null(st, "request must be a JSON object");
        return;
    }

    const JsonVal* opv = json_obj_get(root, "operation");
    if (!opv || opv->kind != JV_STR || opv->u.str.len == 0 || json_has_nul(opv)) {
        json_free(root);
        queue_reply_err_null(st, "operation must be a nonempty string");
        return;
    }
    const char* op = opv->u.str.s;

    if (strcmp(op, "observe") == 0) {
        json_free(root);
        queue_reply_ok_obs(st);
        return;
    }

    if (strcmp(op, "expect") == 0) {
        const JsonVal* chv = json_obj_get(root, "channel");
        if (!chv || chv->kind != JV_STR ||
            (strcmp(chv->u.str.s, "stdout") != 0 && strcmp(chv->u.str.s, "terminal") != 0)) {
            json_free(root);
            queue_reply_err_obs(st, "expect channel must be 'stdout' or 'terminal'");
            return;
        }
        bool is_stdout = strcmp(chv->u.str.s, "stdout") == 0;
        uint8_t* data = NULL;
        size_t data_len = 0;
        if (!json_parse_byte_array(json_obj_get(root, "data"), &data, &data_len, true, err, sizeof(err))) {
            json_free(root);
            queue_reply_err_obs(st, err);
            return;
        }
        double req_timeout = 0.0;
        if (!json_parse_timeout(json_obj_get(root, "timeout"), "timeout", 0.0, false, &req_timeout, err, sizeof(err))) {
            free(data);
            json_free(root);
            queue_reply_err_obs(st, err);
            return;
        }
        json_free(root);

        st->active_req = REQ_EXPECT;
        st->expect_stdout = is_stdout;
        st->expect_bytes = data;
        st->expect_len = data_len;
        int64_t dl = now_mono_ns() + sec_to_ns_clamped(req_timeout);
        st->req_deadline_ns = dl < st->watchdog_ns ? dl : st->watchdog_ns;

        if (check_expect_match(st)) {
            clear_active_req(st);
            queue_reply_ok_obs(st);
        } else if (st->io_drained) {
            ByteBuf emsg;
            buf_init(&emsg);
            format_expect_error(&emsg, "expect failed: process exited before matching",
                                is_stdout ? "stdout" : "terminal", data, data_len);
            clear_active_req(st);
            queue_reply_err_obs(st, emsg.data ? emsg.data : "expect failed");
            buf_free(&emsg);
        }
        return;
    }

    if (strcmp(op, "send") == 0) {
        if (st->has_input) {
            json_free(root);
            queue_reply_err_obs(st, "send is rejected when finite pipe input was selected");
            return;
        }
        uint8_t* data = NULL;
        size_t data_len = 0;
        if (!json_parse_byte_array(json_obj_get(root, "data"), &data, &data_len, false, err, sizeof(err))) {
            json_free(root);
            queue_reply_err_obs(st, err);
            return;
        }
        json_free(root);
        if (data_len == 0) {
            free(data);
            queue_reply_ok_obs(st);
            return;
        }
        st->active_req = REQ_SEND;
        st->send_bytes = data;
        st->send_len = data_len;
        st->send_off = 0;
        st->req_deadline_ns = st->watchdog_ns;
        pump_pty_send(st);
        return;
    }

    if (strcmp(op, "resize") == 0) {
        int rows = 0;
        int cols = 0;
        if (!json_parse_dim(json_obj_get(root, "rows"), "rows", &rows, err, sizeof(err)) ||
            !json_parse_dim(json_obj_get(root, "columns"), "columns", &cols, err, sizeof(err))) {
            json_free(root);
            queue_reply_err_obs(st, err);
            return;
        }
        json_free(root);
        if (st->master_fd < 0) {
            queue_reply_err_obs(st, "resize failed: PTY master is closed");
            return;
        }
        struct winsize ws;
        memset(&ws, 0, sizeof(ws));
        ws.ws_row = (unsigned short)rows;
        ws.ws_col = (unsigned short)cols;
        if (ioctl(st->master_fd, TIOCSWINSZ, &ws) != 0) {
            snprintf(err, sizeof(err), "resize TIOCSWINSZ: %s", strerror(errno));
            queue_reply_err_obs(st, err);
            return;
        }
        if (!st->child_exited && kill(-st->child_pid, SIGWINCH) != 0 && errno != ESRCH) {
            snprintf(err, sizeof(err), "resize SIGWINCH: %s", strerror(errno));
            queue_reply_err_obs(st, err);
            return;
        }
        queue_reply_ok_obs(st);
        return;
    }

    if (strcmp(op, "signal") == 0) {
        const JsonVal* nv = json_obj_get(root, "name");
        if (!nv || nv->kind != JV_STR || json_has_nul(nv)) {
            json_free(root);
            queue_reply_err_obs(st, "signal name must be a string");
            return;
        }
        int sig = parse_signal_name(nv->u.str.s);
        if (sig < 0) {
            snprintf(err, sizeof(err), "unsupported signal name: %s", nv->u.str.s);
            json_free(root);
            queue_reply_err_obs(st, err);
            return;
        }
        json_free(root);
        if (!st->child_exited && kill(-st->child_pid, sig) != 0 && errno != ESRCH) {
            snprintf(err, sizeof(err), "kill: %s", strerror(errno));
            queue_reply_err_obs(st, err);
            return;
        }
        reap_child(st);
        queue_reply_ok_obs(st);
        return;
    }

    if (strcmp(op, "wait") == 0) {
        const JsonVal* tv = json_obj_get(root, "timeout");
        int64_t dl = st->watchdog_ns;
        if (tv && tv->kind != JV_NULL) {
            double req_timeout = 0.0;
            if (!json_parse_timeout(tv, "timeout", 0.0, false, &req_timeout, err, sizeof(err))) {
                json_free(root);
                queue_reply_err_obs(st, err);
                return;
            }
            int64_t cand = now_mono_ns() + sec_to_ns_clamped(req_timeout);
            if (cand < dl) dl = cand;
        }
        json_free(root);
        if (st->io_drained) {
            queue_reply_ok_obs(st);
            return;
        }
        st->active_req = REQ_WAIT;
        st->req_deadline_ns = dl;
        return;
    }

    if (strcmp(op, "close") == 0) {
        json_free(root);
        terminate_and_reap_child(st);
        st->closing_after_reply = true;
        queue_reply_ok_null(st);
        return;
    }

    snprintf(err, sizeof(err), "unknown operation: %s", op);
    json_free(root);
    queue_reply_err_obs(st, err);
}

static void fail_ready_pipe(int ready_fd, const char* msg) {
    ByteBuf b;
    buf_init(&b);
    if (build_err_envelope(&b, msg) && buf_append_ch(&b, '\n')) {
        write_all_fd(ready_fd, b.data, b.len);
    }
    buf_free(&b);
    close(ready_fd);
}

static void reset_sigpipe_ignore(void) {
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = SIG_IGN;
    sigemptyset(&sa.sa_mask);
    sigaction(SIGPIPE, &sa, NULL);
}

const char* tky_guest_pty_serve(const char* req_json) {
    const int ready_fd = 3;
    (void)setsid();
    reset_sigpipe_ignore();

    if (!req_json) {
        fail_ready_pipe(ready_fd, "missing serve request JSON");
        return tls_return_err("missing serve request JSON");
    }

    StartReq req;
    char err[256];
    if (!parse_start_req_json(req_json, true, &req, err, sizeof(err))) {
        fail_ready_pipe(ready_fd, err);
        return tls_return_err(err);
    }
    if (!validate_owned_private_dir(req.dir, err, sizeof(err))) {
        fail_ready_pipe(ready_fd, err);
        start_req_free(&req);
        return tls_return_err(err);
    }

    char sock_path[PATH_MAX];
    int sn = snprintf(sock_path, sizeof(sock_path), "%s/socket", req.dir);
    struct sockaddr_un addr;
    if (sn <= 0 || (size_t)sn >= sizeof(sock_path) || (size_t)sn >= sizeof(addr.sun_path)) {
        fail_ready_pipe(ready_fd, "socket path exceeds sun_path limit");
        cleanup_private_dir(req.dir);
        start_req_free(&req);
        return tls_return_err("socket path exceeds sun_path limit");
    }

    int resolve_err = 0;
    char* resolved_exe = resolve_executable(req.argv[0], &resolve_err);
    if (!resolved_exe) {
        snprintf(err, sizeof(err), "resolve executable %s: %s", req.argv[0], strerror(resolve_err));
        fail_ready_pipe(ready_fd, err);
        cleanup_private_dir(req.dir);
        start_req_free(&req);
        return tls_return_err(err);
    }

    int master_fd = open("/dev/ptmx", O_RDWR | O_NOCTTY | O_CLOEXEC);
    if (master_fd < 0) {
        snprintf(err, sizeof(err), "open /dev/ptmx: %s", strerror(errno));
        free(resolved_exe);
        fail_ready_pipe(ready_fd, err);
        cleanup_private_dir(req.dir);
        start_req_free(&req);
        return tls_return_err(err);
    }
    if (grantpt(master_fd) != 0 || unlockpt(master_fd) != 0) {
        snprintf(err, sizeof(err), "grantpt/unlockpt: %s", strerror(errno));
        close(master_fd);
        free(resolved_exe);
        fail_ready_pipe(ready_fd, err);
        cleanup_private_dir(req.dir);
        start_req_free(&req);
        return tls_return_err(err);
    }
    char slave_name[128];
    if (!get_pts_slave_name(master_fd, slave_name, sizeof(slave_name))) {
        snprintf(err, sizeof(err), "ptsname: %s", strerror(errno));
        close(master_fd);
        free(resolved_exe);
        fail_ready_pipe(ready_fd, err);
        cleanup_private_dir(req.dir);
        start_req_free(&req);
        return tls_return_err(err);
    }
    int slave_fd = open(slave_name, O_RDWR | O_NOCTTY | O_CLOEXEC);
    if (slave_fd < 0) {
        snprintf(err, sizeof(err), "open slave PTY %s: %s", slave_name, strerror(errno));
        close(master_fd);
        free(resolved_exe);
        fail_ready_pipe(ready_fd, err);
        cleanup_private_dir(req.dir);
        start_req_free(&req);
        return tls_return_err(err);
    }

    struct winsize ws;
    memset(&ws, 0, sizeof(ws));
    ws.ws_row = (unsigned short)req.rows;
    ws.ws_col = (unsigned short)req.cols;
    if (ioctl(slave_fd, TIOCSWINSZ, &ws) != 0) {
        snprintf(err, sizeof(err), "TIOCSWINSZ: %s", strerror(errno));
        close(slave_fd);
        close(master_fd);
        free(resolved_exe);
        fail_ready_pipe(ready_fd, err);
        cleanup_private_dir(req.dir);
        start_req_free(&req);
        return tls_return_err(err);
    }

    ServeState st;
    memset(&st, 0, sizeof(st));
    st.master_fd = master_fd;
    st.stdout_fd = -1;
    st.stdin_fd = -1;
    st.listen_fd = -1;
    st.client_fd = -1;
    st.has_input = req.has_input;
    st.input_bytes = req.input;
    st.input_len = req.input_len;
    req.input = NULL;
    req.input_len = 0;

    if (!capture_termios(slave_fd, &st.initial_termios)) {
        snprintf(err, sizeof(err), "capture initial termios: %s", strerror(errno));
        close(slave_fd);
        close(master_fd);
        free(resolved_exe);
        free(st.input_bytes);
        fail_ready_pipe(ready_fd, err);
        cleanup_private_dir(req.dir);
        start_req_free(&req);
        return tls_return_err(err);
    }
    st.current_termios = st.initial_termios;

    int stdout_pipe[2] = { -1, -1 };
    int stdin_pipe[2] = { -1, -1 };
    int exec_err_pipe[2] = { -1, -1 };
    if (!make_pipe_cloexec(stdout_pipe) ||
        (st.has_input && !make_pipe_cloexec(stdin_pipe)) ||
        !make_pipe_cloexec(exec_err_pipe)) {
        snprintf(err, sizeof(err), "pipe: %s", strerror(errno));
        if (stdout_pipe[0] >= 0) { close(stdout_pipe[0]); close(stdout_pipe[1]); }
        if (stdin_pipe[0] >= 0) { close(stdin_pipe[0]); close(stdin_pipe[1]); }
        if (exec_err_pipe[0] >= 0) { close(exec_err_pipe[0]); close(exec_err_pipe[1]); }
        close(slave_fd);
        close(master_fd);
        free(resolved_exe);
        free(st.input_bytes);
        fail_ready_pipe(ready_fd, err);
        cleanup_private_dir(req.dir);
        start_req_free(&req);
        return tls_return_err(err);
    }

    st.watchdog_ns = now_mono_ns() + sec_to_ns_clamped(req.timeout_sec);
    pid_t child_pid = fork();
    if (child_pid < 0) {
        snprintf(err, sizeof(err), "fork: %s", strerror(errno));
        close(stdout_pipe[0]); close(stdout_pipe[1]);
        if (stdin_pipe[0] >= 0) { close(stdin_pipe[0]); close(stdin_pipe[1]); }
        close(exec_err_pipe[0]); close(exec_err_pipe[1]);
        close(slave_fd);
        close(master_fd);
        free(resolved_exe);
        free(st.input_bytes);
        fail_ready_pipe(ready_fd, err);
        cleanup_private_dir(req.dir);
        start_req_free(&req);
        return tls_return_err(err);
    }

    if (child_pid == 0) {
        /* Async-signal-safe path only (runtime may hold worker threads). */
        struct sigaction dfl;
        memset(&dfl, 0, sizeof(dfl));
        dfl.sa_handler = SIG_DFL;
        sigemptyset(&dfl.sa_mask);
        sigaction(SIGPIPE, &dfl, NULL);

        close(master_fd);
        close(ready_fd);
        close(stdout_pipe[0]);
        if (stdin_pipe[1] >= 0) close(stdin_pipe[1]);
        close(exec_err_pipe[0]);

        if (setsid() < 0 || ioctl(slave_fd, TIOCSCTTY, 0) != 0) {
            int ce = errno ? errno : EIO;
            (void)write(exec_err_pipe[1], &ce, sizeof(ce));
            _exit(127);
        }
        (void)tcsetpgrp(slave_fd, getpid());

        int in_fd = st.has_input ? stdin_pipe[0] : slave_fd;
        if (dup2(in_fd, STDIN_FILENO) < 0 ||
            dup2(stdout_pipe[1], STDOUT_FILENO) < 0 ||
            dup2(slave_fd, STDERR_FILENO) < 0) {
            int ce = errno ? errno : EIO;
            (void)write(exec_err_pipe[1], &ce, sizeof(ce));
            _exit(127);
        }
        if (slave_fd > 2) close(slave_fd);
        if (stdout_pipe[1] > 2) close(stdout_pipe[1]);
        if (stdin_pipe[0] > 2) close(stdin_pipe[0]);

        execve(resolved_exe, req.argv, environ);
        int ce = errno ? errno : ENOEXEC;
        (void)write(exec_err_pipe[1], &ce, sizeof(ce));
        _exit(127);
    }

    close(slave_fd);
    close(stdout_pipe[1]);
    if (stdin_pipe[0] >= 0) close(stdin_pipe[0]);
    close(exec_err_pipe[1]);
    free(resolved_exe);

    int exec_err = 0;
    size_t got = 0;
    while (got < sizeof(exec_err)) {
        ssize_t n = read(exec_err_pipe[0], ((char*)&exec_err) + got, sizeof(exec_err) - got);
        if (n < 0) {
            if (errno == EINTR) continue;
            break;
        }
        if (n == 0) break;
        got += (size_t)n;
    }
    close(exec_err_pipe[0]);

    if (got == sizeof(exec_err) && exec_err != 0) {
        int wst = 0;
        while (waitpid(child_pid, &wst, 0) < 0 && errno == EINTR) {}
        close(stdout_pipe[0]);
        if (stdin_pipe[1] >= 0) close(stdin_pipe[1]);
        close(master_fd);
        free(st.input_bytes);
        snprintf(err, sizeof(err), "exec %s: %s", req.argv[0], strerror(exec_err));
        fail_ready_pipe(ready_fd, err);
        cleanup_private_dir(req.dir);
        start_req_free(&req);
        return tls_return_err(err);
    }

    st.child_pid = child_pid;
    st.stdout_fd = stdout_pipe[0];
    st.stdin_fd = stdin_pipe[1];

    (void)set_nonblock(st.master_fd);
    (void)set_nonblock(st.stdout_fd);
    if (st.stdin_fd >= 0) {
        if (st.input_len == 0) {
            close(st.stdin_fd);
            st.stdin_fd = -1;
        } else {
            (void)set_nonblock(st.stdin_fd);
        }
    }

    st.listen_fd = make_unix_stream_cloexec();
    if (st.listen_fd < 0) {
        snprintf(err, sizeof(err), "socket: %s", strerror(errno));
        terminate_and_reap_child(&st);
        close(st.master_fd);
        close(st.stdout_fd);
        if (st.stdin_fd >= 0) close(st.stdin_fd);
        free(st.input_bytes);
        fail_ready_pipe(ready_fd, err);
        cleanup_private_dir(req.dir);
        start_req_free(&req);
        return tls_return_err(err);
    }
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    memcpy(addr.sun_path, sock_path, (size_t)sn + 1);
    unlink(sock_path);
    if (bind(st.listen_fd, (struct sockaddr*)&addr, sizeof(addr)) != 0 ||
        chmod(sock_path, 0600) != 0 ||
        listen(st.listen_fd, 16) != 0 ||
        !set_nonblock(st.listen_fd)) {
        snprintf(err, sizeof(err), "bind/listen socket: %s", strerror(errno));
        close(st.listen_fd);
        terminate_and_reap_child(&st);
        close(st.master_fd);
        close(st.stdout_fd);
        if (st.stdin_fd >= 0) close(st.stdin_fd);
        free(st.input_bytes);
        fail_ready_pipe(ready_fd, err);
        cleanup_private_dir(req.dir);
        start_req_free(&req);
        return tls_return_err(err);
    }

    buf_init(&st.stdout_buf);
    buf_init(&st.term_buf);
    buf_init(&st.unread_buf);
    buf_init(&st.req_line);
    buf_init(&st.reply_buf);

    ByteBuf ready_ok;
    buf_init(&ready_ok);
    buf_append_cstr(&ready_ok, "{\"ok\":true,\"value\":{\"path\":");
    json_append_cstr(&ready_ok, sock_path);
    buf_append_cstr(&ready_ok, "}}\n");
    write_all_fd(ready_fd, ready_ok.data, ready_ok.len);
    buf_free(&ready_ok);
    close(ready_fd);

    for (;;) {
        reap_child(&st);
        int64_t now = now_mono_ns();

        if (!st.child_exited && !st.watchdog_fired && now >= st.watchdog_ns) {
            st.watchdog_fired = true;
            kill(-st.child_pid, SIGKILL);
        }

        if (st.child_exited && !st.io_drained) {
            if ((st.stdout_fd < 0 && st.master_fd < 0) ||
                (st.drain_timer_set && now >= st.drain_deadline_ns)) {
                refresh_termios(&st);
                st.io_drained = true;
            }
        }

        if (st.active_req == REQ_EXPECT) {
            if (check_expect_match(&st)) {
                clear_active_req(&st);
                queue_reply_ok_obs(&st);
            } else if (st.io_drained) {
                ByteBuf emsg;
                buf_init(&emsg);
                format_expect_error(&emsg, "expect failed: process exited before matching",
                                    st.expect_stdout ? "stdout" : "terminal",
                                    st.expect_bytes, st.expect_len);
                clear_active_req(&st);
                queue_reply_err_obs(&st, emsg.data ? emsg.data : "expect failed");
                buf_free(&emsg);
            } else if (now >= st.req_deadline_ns) {
                ByteBuf emsg;
                buf_init(&emsg);
                format_expect_error(&emsg, "expect timed out",
                                    st.expect_stdout ? "stdout" : "terminal",
                                    st.expect_bytes, st.expect_len);
                clear_active_req(&st);
                queue_reply_err_obs(&st, emsg.data ? emsg.data : "expect timed out");
                buf_free(&emsg);
            }
        } else if (st.active_req == REQ_WAIT) {
            if (st.io_drained) {
                clear_active_req(&st);
                queue_reply_ok_obs(&st);
            } else if (now >= st.req_deadline_ns) {
                clear_active_req(&st);
                queue_reply_err_obs(&st, "wait timed out");
            }
        } else if (st.active_req == REQ_SEND) {
            if (st.master_fd < 0) {
                clear_active_req(&st);
                queue_reply_err_obs(&st, "send failed: PTY master is closed");
            } else if (now >= st.req_deadline_ns) {
                clear_active_req(&st);
                queue_reply_err_obs(&st, "send timed out");
            }
        }

        if (st.has_reply && st.client_fd >= 0) {
            while (st.reply_off < st.reply_buf.len) {
                ssize_t n = write(st.client_fd, st.reply_buf.data + st.reply_off, st.reply_buf.len - st.reply_off);
                if (n > 0) {
                    st.reply_off += (size_t)n;
                    continue;
                }
                if (n < 0 && errno == EINTR) continue;
                if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) break;
                st.reply_off = st.reply_buf.len;
                break;
            }
            if (st.reply_off >= st.reply_buf.len) {
                close(st.client_fd);
                st.client_fd = -1;
                st.has_reply = false;
                st.reply_off = 0;
                buf_clear(&st.reply_buf);
                buf_clear(&st.req_line);
                if (st.closing_after_reply) break;
            }
        } else if (st.has_reply && st.closing_after_reply) {
            break;
        }

        struct pollfd pfds[5];
        int pfd_tags[5];
        nfds_t nfds = 0;

        if (!st.closing_after_reply && st.listen_fd >= 0 && st.client_fd < 0) {
            pfds[nfds].fd = st.listen_fd;
            pfds[nfds].events = POLLIN;
            pfds[nfds].revents = 0;
            pfd_tags[nfds++] = 0;
        }
        if (st.stdout_fd >= 0 && !st.io_drained) {
            pfds[nfds].fd = st.stdout_fd;
            pfds[nfds].events = POLLIN;
            pfds[nfds].revents = 0;
            pfd_tags[nfds++] = 1;
        }
        if (st.master_fd >= 0 && (!st.io_drained || st.active_req == REQ_SEND)) {
            pfds[nfds].fd = st.master_fd;
            pfds[nfds].events = (short)((!st.io_drained ? POLLIN : 0) | (st.active_req == REQ_SEND ? POLLOUT : 0));
            pfds[nfds].revents = 0;
            pfd_tags[nfds++] = 2;
        }
        if (st.stdin_fd >= 0 && st.has_input && st.input_off < st.input_len) {
            pfds[nfds].fd = st.stdin_fd;
            pfds[nfds].events = POLLOUT;
            pfds[nfds].revents = 0;
            pfd_tags[nfds++] = 3;
        }
        if (st.client_fd >= 0 && (st.has_reply || st.active_req == REQ_NONE)) {
            pfds[nfds].fd = st.client_fd;
            pfds[nfds].events = st.has_reply ? POLLOUT : POLLIN;
            pfds[nfds].revents = 0;
            pfd_tags[nfds++] = 4;
        }

        int64_t next_ns = INT64_MAX;
        if (!st.child_exited && !st.watchdog_fired && st.watchdog_ns < next_ns) next_ns = st.watchdog_ns;
        if (!st.child_exited && st.watchdog_fired) {
            int64_t tick = now + 10000000LL;
            if (tick < next_ns) next_ns = tick;
        }
        if (st.child_exited && !st.io_drained && st.drain_timer_set && st.drain_deadline_ns < next_ns) {
            next_ns = st.drain_deadline_ns;
        }
        if (st.active_req != REQ_NONE && st.req_deadline_ns < next_ns) next_ns = st.req_deadline_ns;
        if (!st.child_exited) {
            int64_t reap_tick = now + 20000000LL;
            if (reap_tick < next_ns) next_ns = reap_tick;
        }

        int timeout_ms = -1;
        if (next_ns != INT64_MAX) {
            int64_t delta = next_ns - now;
            if (delta <= 0) timeout_ms = 0;
            else {
                int64_t ms = (delta + 999999LL) / 1000000LL;
                timeout_ms = ms > 5000 ? 5000 : (int)ms;
            }
        }

        int prc = poll(pfds, nfds, timeout_ms);
        if (prc < 0) {
            if (errno == EINTR) continue;
            break;
        }

        for (nfds_t i = 0; i < nfds; i++) {
            short re = pfds[i].revents;
            if (re == 0) continue;
            switch (pfd_tags[i]) {
                case 0: /* listen_fd */
                    if (re & POLLIN) {
                        int cfd = accept(st.listen_fd, NULL, NULL);
                        if (cfd >= 0) {
                            (void)set_cloexec(cfd);
                            (void)set_nonblock(cfd);
                            st.client_fd = cfd;
                            buf_clear(&st.req_line);
                        }
                    }
                    break;
                case 1: /* stdout_fd */
                    if (re & (POLLIN | POLLHUP | POLLERR)) {
                        drain_fd_into_buf(&st.stdout_fd, &st.stdout_buf);
                    }
                    break;
                case 2: /* master_fd */
                    if (re & (POLLIN | POLLHUP | POLLERR)) {
                        drain_fd_into_buf(&st.master_fd, &st.term_buf);
                    }
                    if ((re & POLLOUT) && st.active_req == REQ_SEND) {
                        pump_pty_send(&st);
                    }
                    break;
                case 3: /* stdin_fd */
                    if (re & (POLLOUT | POLLHUP | POLLERR)) {
                        pump_stdin_pipe(&st);
                    }
                    break;
                case 4: /* client_fd */
                    if (!st.has_reply && st.active_req == REQ_NONE && (re & (POLLIN | POLLHUP | POLLERR))) {
                        char chunk[8192];
                        for (;;) {
                            ssize_t n = read(st.client_fd, chunk, sizeof(chunk));
                            if (n > 0) {
                                char* nl = (char*)memchr(chunk, '\n', (size_t)n);
                                size_t take = nl ? (size_t)(nl - chunk) : (size_t)n;
                                if (st.req_line.len + take > GUEST_MAX_LINE_BYTES) {
                                    queue_reply_err_null(&st, "request line too large");
                                    break;
                                }
                                buf_append(&st.req_line, chunk, take);
                                if (nl) {
                                    handle_client_request(&st);
                                    break;
                                }
                                continue;
                            }
                            if (n == 0) {
                                close(st.client_fd);
                                st.client_fd = -1;
                                buf_clear(&st.req_line);
                                break;
                            }
                            if (errno == EINTR) continue;
                            if (errno == EAGAIN || errno == EWOULDBLOCK) break;
                            close(st.client_fd);
                            st.client_fd = -1;
                            buf_clear(&st.req_line);
                            break;
                        }
                    }
                    break;
                default:
                    break;
            }
        }
    }

    if (st.client_fd >= 0) close(st.client_fd);
    if (st.listen_fd >= 0) close(st.listen_fd);
    if (st.master_fd >= 0) close(st.master_fd);
    if (st.stdout_fd >= 0) close(st.stdout_fd);
    if (st.stdin_fd >= 0) close(st.stdin_fd);
    cleanup_private_dir(req.dir);

    clear_active_req(&st);
    buf_free(&st.stdout_buf);
    buf_free(&st.term_buf);
    buf_free(&st.unread_buf);
    buf_free(&st.req_line);
    buf_free(&st.reply_buf);
    free(st.input_bytes);
    start_req_free(&req);

    return tls_return_cstr("{\"ok\":true,\"value\":null}");
}

/* ============================================================================
 * 9. PTY Session Request Client
 * ========================================================================== */

const char* tky_guest_pty_request(const char* req_json) {
    reset_sigpipe_ignore();
    if (!req_json) return tls_return_err("missing request JSON");
    char err[256];
    JsonVal* root = json_parse(req_json, strlen(req_json), err, sizeof(err));
    if (!root) {
        return tls_return_err(err);
    }
    if (root->kind != JV_OBJ) {
        json_free(root);
        return tls_return_err("request must be a JSON object");
    }

    const JsonVal* pv = json_obj_get(root, "path");
    const JsonVal* opv = json_obj_get(root, "operation");
    if (!pv || pv->kind != JV_STR || pv->u.str.len == 0 || json_has_nul(pv)) {
        json_free(root);
        return tls_return_err("request path must be a nonempty NUL-free string");
    }
    if (!opv || opv->kind != JV_STR || opv->u.str.len == 0 || json_has_nul(opv)) {
        json_free(root);
        return tls_return_err("request operation must be a nonempty string");
    }
    bool is_close = (strcmp(opv->u.str.s, "close") == 0);

    struct sockaddr_un addr;
    if (pv->u.str.len >= sizeof(addr.sun_path)) {
        json_free(root);
        return tls_return_err("socket path exceeds sun_path limit");
    }
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    memcpy(addr.sun_path, pv->u.str.s, pv->u.str.len + 1);

    ByteBuf wire;
    buf_init(&wire);
    bool ser_ok = json_write_val(&wire, root) && buf_append_ch(&wire, '\n');
    json_free(root);
    if (!ser_ok) {
        buf_free(&wire);
        return tls_return_err("out of memory serializing request");
    }

    int fd = make_unix_stream_cloexec();
    if (fd < 0) {
        int e = errno;
        buf_free(&wire);
        snprintf(err, sizeof(err), "socket: %s", strerror(e));
        return tls_return_err(err);
    }
    if (connect(fd, (struct sockaddr*)&addr, sizeof(addr)) != 0) {
        int e = errno;
        close(fd);
        buf_free(&wire);
        if (is_close && (e == ENOENT || e == ECONNREFUSED)) {
            return tls_return_cstr("{\"ok\":true,\"value\":null}");
        }
        snprintf(err, sizeof(err), "connect %s: %s", addr.sun_path, strerror(e));
        return tls_return_err(err);
    }

    if (!write_all_fd(fd, wire.data, wire.len)) {
        int e = errno;
        close(fd);
        buf_free(&wire);
        snprintf(err, sizeof(err), "write request: %s", strerror(e));
        return tls_return_err(err);
    }
    buf_free(&wire);
    (void)shutdown(fd, SHUT_WR);

    ByteBuf reply;
    buf_init(&reply);
    char chunk[16384];
    for (;;) {
        ssize_t n = read(fd, chunk, sizeof(chunk));
        if (n < 0) {
            if (errno == EINTR) continue;
            int e = errno;
            close(fd);
            buf_free(&reply);
            snprintf(err, sizeof(err), "read reply: %s", strerror(e));
            return tls_return_err(err);
        }
        if (n == 0) break;
        char* nl = (char*)memchr(chunk, '\n', (size_t)n);
        size_t take = nl ? (size_t)(nl - chunk) : (size_t)n;
        if (reply.len + take > GUEST_MAX_LINE_BYTES) {
            close(fd);
            buf_free(&reply);
            return tls_return_err("reply line exceeds maximum size");
        }
        if (!buf_append(&reply, chunk, take)) {
            close(fd);
            buf_free(&reply);
            return tls_return_err("out of memory reading reply");
        }
        if (nl) break;
    }
    close(fd);

    while (reply.len > 0 && (reply.data[reply.len - 1] == '\r' || reply.data[reply.len - 1] == '\n')) {
        reply.data[--reply.len] = '\0';
    }
    if (reply.len == 0) {
        buf_free(&reply);
        return tls_return_err("empty reply from session server");
    }

    JsonVal* check = json_parse(reply.data, reply.len, err, sizeof(err));
    if (!check || check->kind != JV_OBJ) {
        json_free(check);
        buf_free(&reply);
        return tls_return_err("malformed reply from session server");
    }
    json_free(check);

    const char* res = tls_return_buf(&reply);
    buf_free(&reply);
    return res;
}

/* ============================================================================
 * 10. Process Exit Helper (for nonzero status on failed response)
 * ========================================================================== */

void tky_guest_exit(int64_t code) {
    fflush(stdout);
    fflush(stderr);
    exit((int)code);
}
