// Inject JNI failures without exhausting a real VM or touching its dispatch table.
#include "tky_jni_bridge.h"
#include <assert.h>
#include <stdlib.h>

static void *deny(size_t size) { (void)size; return NULL; }
static void *deny_zero(size_t n, size_t size) { (void)n; (void)size; return NULL; }
#define calloc deny_zero
#define malloc deny
#include "../csrc/tky_jni_bridge.c"

static int mode;
static jboolean pending(JNIEnv *env) { (void)env; return mode == 4 ? JNI_FALSE : JNI_TRUE; }
static void clear(JNIEnv *env) { (void)env; }
static jint push(JNIEnv *env, jint n) { (void)env; (void)n; return mode >= 3 ? 0 : -1; }
static jclass type_of(JNIEnv *env, jobject value) { (void)value; return (jclass)env; }
static jobject pop(JNIEnv *env, jobject value) { (void)env; return value; }
static jstring string(JNIEnv *env, const char *s) { (void)s; return (jstring)env; }
static jobject call(JNIEnv *env, jobject obj, jmethodID method, ...) {
    (void)obj; (void)method; return (jobject)env;
}
static jbyte *elements(JNIEnv *env, jbyteArray bytes, jboolean *copy) {
    (void)env; (void)bytes; (void)copy; return NULL;
}
static jsize length(JNIEnv *env, jarray values) { (void)env; (void)values; return mode; }
static void region(JNIEnv *env, jlongArray a, jsize start, jsize n, jlong *dst) {
    (void)env; (void)a; (void)start; (void)n; (void)dst;
}
static jclass find(JNIEnv *env, const char *name) { (void)name; return (jclass)env; }
static jmethodID lookup(JNIEnv *env, jclass cls, const char *name, const char *sig) {
    (void)cls; (void)name; (void)sig;
    return mode ? (jmethodID)env : NULL;
}
static jobject global(JNIEnv *env, jobject obj) { (void)env; return mode == 2 ? obj : NULL; }
static void drop(JNIEnv *env, jobject obj) { (void)env; (void)obj; }
static jint get_env(JavaVM *vm, void **out, jint version) {
    (void)vm; (void)out; (void)version; return JNI_EVERSION;
}

int main(void) {
    const struct JNINativeInterface_ table = {
        .GetObjectClass = type_of, .PopLocalFrame = pop, .NewStringUTF = string,
        .CallObjectMethod = call, .GetByteArrayElements = elements,
        .ExceptionCheck = pending, .ExceptionClear = clear, .PushLocalFrame = push,
        .GetArrayLength = length, .GetLongArrayRegion = region, .FindClass = find,
        .GetMethodID = lookup, .NewGlobalRef = global, .DeleteGlobalRef = drop,
        .DeleteLocalRef = drop,
    };
    JNIEnv env = &table;
    const struct JNIInvokeInterface_ invokes = {.GetEnv = get_env};
    JavaVM vm = &invokes;
    JNI_OnLoad(&vm, NULL);
    assert(!tky_jni_attach_current_thread(&vm, NULL));
    assert(!tky_jni_cont_handle_new((TkyJniContinuation){0}));
    assert(!tky_jni_ensure_callback_ids(&env));
    mode = 1;
    assert(!tky_jni_ensure_callback_ids(&env));
    assert(!tky_jni_utf8_string(&env, "", 0));
    TkyVal v = tky_jni_string_to_val(&env, (jstring)&table);
    assert(!tky_str_len(v));
    tky_release(v);
    int64_t live = tky_live_allocations();
    for (mode = -1; mode <= 1; mode += 2) {
        assert(!Java_dev_tsukuyomi_bridge_TkyNative_nativeSlabFromLongArray(
            &env, NULL, (jlongArray)&table));
    }
    assert(tky_live_allocations() == live);
    assert(!Java_dev_tsukuyomi_bridge_TkyNative_nativeCancelTokenNew(&env, NULL));
    for (mode = 3; mode <= 4; ++mode) {
        TkyVal empty = tky_jni_string_to_val(&env, (jstring)&table);
        assert(!tky_str_len(empty));
        tky_release(empty);
    }
    mode = 2;
    assert(!tky_jni_attach_callback(&env, (jobject)&table, NULL).user_data);
    mode = 1;
    assert(!tky_jni_attach_callback(&env, (jobject)&table, NULL).user_data);
}
