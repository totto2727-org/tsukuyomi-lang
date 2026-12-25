#include "tky_jni_bridge.h"
#include <stdatomic.h>
#include <assert.h>

static _Atomic int errors;

static void record_error(void *data, uint32_t tag, TkyVal value) {
    (void)data;
    assert(tag == TKY_BUILTIN_KOTLIN_BRIDGE_ERROR_TAG);
    assert(tky_str_len(value) > 0);
    tky_release(value);
    atomic_fetch_add(&errors, 1);
}

JNIEXPORT jlong JNICALL Java_HostReplayKt_errorHandle(JNIEnv *env, jclass cls) {
    (void)env;
    (void)cls;
    TkyJniContinuation cont = {.on_err = record_error};
    return (jlong)(uintptr_t)tky_jni_cont_handle_new(cont);
}

JNIEXPORT jint JNICALL Java_HostReplayKt_errorCount(JNIEnv *env, jclass cls) {
    (void)env;
    (void)cls;
    return atomic_load(&errors);
}
