#ifndef TKY_JNI_BRIDGE_H
#define TKY_JNI_BRIDGE_H

#include "tky_rt.h"
#include <jni.h>
#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define TKY_BUILTIN_KOTLIN_BRIDGE_ERROR_TAG 900006U

/* ---- Cancellation Token ---- */

typedef struct TkyForeignCancelToken TkyJniCancelToken;

TkyJniCancelToken* tky_jni_cancel_token_new(void);
TkyJniCancelToken* tky_jni_cancel_token_from_fiber(TkyFiberCtx* ctx);
void tky_jni_cancel_token_retain(TkyJniCancelToken* token);
void tky_jni_cancel_token_free(TkyJniCancelToken* token);
void tky_jni_cancel_token_cancel(TkyJniCancelToken* token);
void tky_jni_cancel_token_detach_fiber(TkyJniCancelToken* token);
bool tky_jni_cancel_token_is_cancelled(const TkyJniCancelToken* token);

/* ---- Bidirectional Continuation ABI ---- */

typedef void (*TkyJniOnOkFn)(void* user_data, TkyVal value);
typedef void (*TkyJniOnErrFn)(void* user_data, uint32_t error_tag, TkyVal error_val);
typedef void (*TkyJniOnCancelFn)(void* user_data);

typedef struct {
    void* user_data;
    TkyJniOnOkFn on_ok;
    TkyJniOnErrFn on_err;
    TkyJniOnCancelFn on_cancel;
    TkyJniCancelToken* cancel_token;
} TkyJniContinuation;

/* Heap-boxed one-shot handle passed to Kotlin/JVM as jlong. */
typedef struct TkyJniContHandle TkyJniContHandle;

TkyJniContHandle* tky_jni_cont_handle_new(TkyJniContinuation cont);
void tky_jni_cont_handle_free(TkyJniContHandle* handle);

/* ---- Fiber / Thread Awaiter (C calling Kotlin suspend) ---- */

typedef struct TkyForeignAwaiter TkyJniAwaiter;

TkyJniAwaiter* tky_jni_awaiter_new(TkyFiberCtx* ctx);
TkyJniContinuation tky_jni_awaiter_continuation(TkyJniAwaiter* awaiter);
TkyStatus tky_jni_awaiter_wait(TkyJniAwaiter* awaiter, TkyOutcome* out);
void tky_jni_awaiter_cancel(TkyJniAwaiter* awaiter);
void tky_jni_awaiter_free(TkyJniAwaiter* awaiter);

/* ---- C -> Kotlin Callback Adapter (Kotlin suspend calling C async) ---- */

TkyJniContinuation tky_jni_attach_callback(
    JNIEnv* env,
    jobject callback_obj,
    TkyJniCancelToken* cancel_token
);

/* ---- Cached JavaVM Helper ---- */

JavaVM* tky_jni_get_java_vm(void);
JNIEnv* tky_jni_attach_current_thread(JavaVM* vm, bool* did_attach);
void tky_jni_detach_current_thread(JavaVM* vm, bool did_attach);

/* ---- Slab Validation Helper ---- */

TkySlab* tky_jni_validate_slab_handle(jlong handle);

/* ---- JVM Native Entry Points (dev.tsukuyomi.bridge.TkyNative) ---- */

JNIEXPORT jint JNICALL JNI_OnLoad(JavaVM* vm, void* reserved);

JNIEXPORT jlong JNICALL Java_dev_tsukuyomi_bridge_TkyNative_nativeSlabAlloc(
    JNIEnv* env, jclass cls, jlong len
);
JNIEXPORT jlong JNICALL Java_dev_tsukuyomi_bridge_TkyNative_nativeSlabFromLongArray(
    JNIEnv* env, jclass cls, jlongArray values
);
JNIEXPORT void JNICALL Java_dev_tsukuyomi_bridge_TkyNative_nativeSlabRetain(
    JNIEnv* env, jclass cls, jlong handle
);
JNIEXPORT void JNICALL Java_dev_tsukuyomi_bridge_TkyNative_nativeSlabRelease(
    JNIEnv* env, jclass cls, jlong handle
);
JNIEXPORT jlong JNICALL Java_dev_tsukuyomi_bridge_TkyNative_nativeSlabRc(
    JNIEnv* env, jclass cls, jlong handle
);
JNIEXPORT jlong JNICALL Java_dev_tsukuyomi_bridge_TkyNative_nativeSlabLength(
    JNIEnv* env, jclass cls, jlong handle
);
JNIEXPORT jlong JNICALL Java_dev_tsukuyomi_bridge_TkyNative_nativeSlabDataAddress(
    JNIEnv* env, jclass cls, jlong handle
);
JNIEXPORT jobject JNICALL Java_dev_tsukuyomi_bridge_TkyNative_nativeSlabDirectBuffer(
    JNIEnv* env, jclass cls, jlong handle
);
JNIEXPORT jobject JNICALL Java_dev_tsukuyomi_bridge_TkyNative_nativeSlabHeaderDirectBuffer(
    JNIEnv* env, jclass cls, jlong handle
);
JNIEXPORT jlong JNICALL Java_dev_tsukuyomi_bridge_TkyNative_nativeSlabGetElement(
    JNIEnv* env, jclass cls, jlong handle, jlong idx
);
JNIEXPORT void JNICALL Java_dev_tsukuyomi_bridge_TkyNative_nativeSlabSetElement(
    JNIEnv* env, jclass cls, jlong handle, jlong idx, jlong val
);
JNIEXPORT jlong JNICALL Java_dev_tsukuyomi_bridge_TkyNative_nativeLiveAllocations(
    JNIEnv* env, jclass cls
);

JNIEXPORT jlong JNICALL Java_dev_tsukuyomi_bridge_TkyNative_nativeCancelTokenNew(
    JNIEnv* env, jclass cls
);
JNIEXPORT void JNICALL Java_dev_tsukuyomi_bridge_TkyNative_nativeCancelTokenCancel(
    JNIEnv* env, jclass cls, jlong handle
);
JNIEXPORT jboolean JNICALL Java_dev_tsukuyomi_bridge_TkyNative_nativeCancelTokenIsCancelled(
    JNIEnv* env, jclass cls, jlong handle
);
JNIEXPORT void JNICALL Java_dev_tsukuyomi_bridge_TkyNative_nativeCancelTokenFree(
    JNIEnv* env, jclass cls, jlong handle
);

JNIEXPORT void JNICALL Java_dev_tsukuyomi_bridge_TkyNative_nativeCompleteContinuationOkInt(
    JNIEnv* env, jclass cls, jlong cont_handle, jlong value
);
JNIEXPORT void JNICALL Java_dev_tsukuyomi_bridge_TkyNative_nativeCompleteContinuationOkString(
    JNIEnv* env, jclass cls, jlong cont_handle, jstring value
);
JNIEXPORT void JNICALL Java_dev_tsukuyomi_bridge_TkyNative_nativeCompleteContinuationOkSlab(
    JNIEnv* env, jclass cls, jlong cont_handle, jlong slab_handle
);
JNIEXPORT void JNICALL Java_dev_tsukuyomi_bridge_TkyNative_nativeCompleteContinuationErr(
    JNIEnv* env, jclass cls, jlong cont_handle, jint error_tag, jstring message
);
JNIEXPORT void JNICALL Java_dev_tsukuyomi_bridge_TkyNative_nativeCompleteContinuationCancel(
    JNIEnv* env, jclass cls, jlong cont_handle
);
JNIEXPORT jboolean JNICALL Java_dev_tsukuyomi_bridge_TkyNative_nativeIsContinuationCancelled(
    JNIEnv* env, jclass cls, jlong cont_handle
);

#ifdef __cplusplus
}
#endif

#endif /* TKY_JNI_BRIDGE_H */
