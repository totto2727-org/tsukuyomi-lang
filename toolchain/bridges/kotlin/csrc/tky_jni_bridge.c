#if !defined(_POSIX_C_SOURCE)
#define _POSIX_C_SOURCE 200809L
#endif

#include "tky_jni_bridge.h"

#include <limits.h>
#include "tky_foreign.h"
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

/* ---- Global JavaVM and Cached Callback Method IDs ---- */

static _Atomic uintptr_t g_java_vm_addr = 0;
static pthread_mutex_t g_cb_cache_mu = PTHREAD_MUTEX_INITIALIZER;
static bool g_cb_cache_ready = false;
static jclass g_cb_class = NULL;
static jmethodID g_cb_on_ok_int = NULL;
static jmethodID g_cb_on_ok_string = NULL;
static jmethodID g_cb_on_ok_slab = NULL;
static jmethodID g_cb_on_error = NULL;
static jmethodID g_cb_on_cancel = NULL;

static void tky_jni_throw(JNIEnv* env, const char* class_name, const char* message) {
    if (env == NULL) {
        return;
    }
    if ((*env)->ExceptionCheck(env)) {
        return;
    }
    jclass ex_cls = (*env)->FindClass(env, class_name);
    if (ex_cls != NULL) {
        (*env)->ThrowNew(env, ex_cls, message);
        (*env)->DeleteLocalRef(env, ex_cls);
    }
}

static void tky_jni_cache_vm(JNIEnv* env) {
    if (env == NULL) {
        return;
    }
    if (atomic_load_explicit(&g_java_vm_addr, memory_order_acquire) != 0) {
        return;
    }
    JavaVM* vm = NULL;
    if ((*env)->GetJavaVM(env, &vm) == JNI_OK && vm != NULL) {
        atomic_store_explicit(&g_java_vm_addr, (uintptr_t)vm, memory_order_release);
    }
}

static bool tky_jni_ensure_callback_ids(JNIEnv* env) {
    if (env == NULL) {
        return false;
    }
    pthread_mutex_lock(&g_cb_cache_mu);
    if (g_cb_cache_ready) {
        pthread_mutex_unlock(&g_cb_cache_mu);
        return true;
    }

    jclass local_cls = (*env)->FindClass(env, "dev/tsukuyomi/bridge/TkyJniCallback");
    if (local_cls == NULL) {
        (*env)->ExceptionClear(env);
        pthread_mutex_unlock(&g_cb_cache_mu);
        return false;
    }

    jmethodID on_ok_int = (*env)->GetMethodID(env, local_cls, "onOkInt", "(J)V");
    jmethodID on_ok_string = (*env)->GetMethodID(env, local_cls, "onOkString", "(Ljava/lang/String;)V");
    jmethodID on_ok_slab = (*env)->GetMethodID(env, local_cls, "onOkSlab", "(J)V");
    jmethodID on_error = (*env)->GetMethodID(env, local_cls, "onError", "(ILjava/lang/String;)V");
    jmethodID on_cancel = (*env)->GetMethodID(env, local_cls, "onCancel", "()V");

    if (on_ok_int == NULL || on_ok_string == NULL || on_ok_slab == NULL ||
        on_error == NULL || on_cancel == NULL) {
        (*env)->ExceptionClear(env);
        (*env)->DeleteLocalRef(env, local_cls);
        pthread_mutex_unlock(&g_cb_cache_mu);
        return false;
    }

    jclass global_cls = (jclass)(*env)->NewGlobalRef(env, local_cls);
    (*env)->DeleteLocalRef(env, local_cls);
    if (global_cls == NULL) {
        (*env)->ExceptionClear(env);
        pthread_mutex_unlock(&g_cb_cache_mu);
        return false;
    }

    g_cb_class = global_cls;
    g_cb_on_ok_int = on_ok_int;
    g_cb_on_ok_string = on_ok_string;
    g_cb_on_ok_slab = on_ok_slab;
    g_cb_on_error = on_error;
    g_cb_on_cancel = on_cancel;
    g_cb_cache_ready = true;
    pthread_mutex_unlock(&g_cb_cache_mu);
    return true;
}

JavaVM* tky_jni_get_java_vm(void) {
    return (JavaVM*)atomic_load_explicit(&g_java_vm_addr, memory_order_acquire);
}

JNIEnv* tky_jni_attach_current_thread(JavaVM* vm, bool* did_attach) {
    if (did_attach != NULL) {
        *did_attach = false;
    }
    if (vm == NULL) {
        return NULL;
    }
    JNIEnv* env = NULL;
    jint status = (*vm)->GetEnv(vm, (void**)&env, JNI_VERSION_1_6);
    if (status == JNI_OK && env != NULL) {
        return env;
    }
    if (status == JNI_EDETACHED) {
#ifdef __ANDROID__
        jint rc = (*vm)->AttachCurrentThread(vm, &env, NULL);
#else
        jint rc = (*vm)->AttachCurrentThread(vm, (void**)&env, NULL);
#endif
        if (rc == JNI_OK && env != NULL) {
            if (did_attach != NULL) {
                *did_attach = true;
            }
            return env;
        }
    }
    return NULL;
}

void tky_jni_detach_current_thread(JavaVM* vm, bool did_attach) {
    if (did_attach && vm != NULL) {
        (*vm)->DetachCurrentThread(vm);
    }
}

JNIEXPORT jint JNICALL JNI_OnLoad(JavaVM* vm, void* reserved) {
    (void)reserved;
    atomic_store_explicit(&g_java_vm_addr, (uintptr_t)vm, memory_order_release);
    JNIEnv* env = NULL;
    if (vm != NULL && (*vm)->GetEnv(vm, (void**)&env, JNI_VERSION_1_6) == JNI_OK && env != NULL) {
        (void)tky_jni_ensure_callback_ids(env);
    }
    return JNI_VERSION_1_6;
}

/* ---- IBSL v1 Slab Validation ---- */

TkySlab* tky_jni_validate_slab_handle(jlong handle) {
    return tky_foreign_slab((void*)(uintptr_t)handle);
}

static TkyVal tky_jni_string_to_val(JNIEnv* env, jstring jstr) {
    if (env == NULL || jstr == NULL) {
        return tky_str_new("", 0);
    }
    // Java's explicit UTF-8 codec preserves embedded NUL and supplementary characters.
    if ((*env)->PushLocalFrame(env, 4) < 0) {
        (*env)->ExceptionClear(env);
        return tky_str_new("", 0);
    }
    jclass cls = (*env)->GetObjectClass(env, jstr);
    jmethodID encode = cls ? (*env)->GetMethodID(env, cls, "getBytes", "(Ljava/lang/String;)[B") : NULL;
    jstring charset = encode ? (*env)->NewStringUTF(env, "UTF-8") : NULL;
    jbyteArray bytes = charset ? (*env)->CallObjectMethod(env, jstr, encode, charset) : NULL;
    if ((*env)->ExceptionCheck(env)) {
        (*env)->ExceptionClear(env);
        bytes = NULL;
    }
    jsize len = bytes ? (*env)->GetArrayLength(env, bytes) : 0;
    jbyte* data = len ? (*env)->GetByteArrayElements(env, bytes, NULL) : NULL;
    TkyVal val = data ? tky_str_new((const char*)data, (size_t)len) : tky_str_new("", 0);
    if (data) {
        (*env)->ReleaseByteArrayElements(env, bytes, data, JNI_ABORT);
    } else if (len) {
        (*env)->ExceptionClear(env);
    }
    (*env)->PopLocalFrame(env, NULL);
    return val;
}

static jstring tky_jni_utf8_string(JNIEnv* env, const char* data, size_t len) {
    if (len > INT_MAX) {
        tky_jni_throw(env, "java/lang/IllegalArgumentException", "string exceeds JNI array limit");
        return NULL;
    }
    if ((*env)->PushLocalFrame(env, 4) < 0) return NULL;
    jclass cls = (*env)->FindClass(env, "java/lang/String");
    jmethodID init = cls ? (*env)->GetMethodID(env, cls, "<init>", "([BLjava/lang/String;)V") : NULL;
    jstring charset = init ? (*env)->NewStringUTF(env, "UTF-8") : NULL;
    jbyteArray bytes = charset ? (*env)->NewByteArray(env, (jsize)len) : NULL;
    if (bytes && len) {
        (*env)->SetByteArrayRegion(env, bytes, 0, (jsize)len, (const jbyte*)data);
    }
    jstring result = bytes && !(*env)->ExceptionCheck(env)
        ? (*env)->NewObject(env, cls, init, bytes, charset) : NULL;
    return (*env)->PopLocalFrame(env, result);
}

static TkyVal tky_jni_wrap_error_val(uint32_t error_tag, TkyVal error_val) {
    if (error_val.tag == TKY_TAG_OBJ && error_val.obj != NULL && error_val.obj->kind == TKY_OBJ_ERROR) {
        return error_val;
    }
    TkyVal err_box = tky_box_new(TKY_OBJ_ERROR, error_tag, 1, &error_val);
    tky_release(error_val);
    return err_box;
}

static void tky_jni_awaiter_on_err(void* data, uint32_t tag, TkyVal value) {
    tky_foreign_awaiter_on_err(data, tag, tky_jni_wrap_error_val(tag, value));
}

/* ---- Boxed Continuation Handle ---- */

struct TkyJniContHandle {
    TkyJniContinuation cont;
    _Atomic bool completed;
};

TkyJniContHandle* tky_jni_cont_handle_new(TkyJniContinuation cont) {
    TkyJniContHandle* h = (TkyJniContHandle*)malloc(sizeof(TkyJniContHandle));
    if (h == NULL) {
        return NULL;
    }
    h->cont = cont;
    if (h->cont.cancel_token != NULL) {
        tky_jni_cancel_token_retain(h->cont.cancel_token);
    }
    atomic_init(&h->completed, false);
    return h;
}

void tky_jni_cont_handle_free(TkyJniContHandle* handle) {
    if (handle == NULL) {
        return;
    }
    if (handle->cont.cancel_token != NULL) {
        tky_jni_cancel_token_free(handle->cont.cancel_token);
        handle->cont.cancel_token = NULL;
    }
    free(handle);
}

static TkyJniContHandle* tky_jni_claim_cont_handle(jlong cont_handle) {
    if (cont_handle == 0) {
        return NULL;
    }
    TkyJniContHandle* h = (TkyJniContHandle*)(uintptr_t)(uint64_t)cont_handle;
    bool expected = false;
    if (!atomic_compare_exchange_strong_explicit(
            &h->completed, &expected, true, memory_order_acq_rel, memory_order_acquire)) {
        return NULL;
    }
    return h;
}

void tky_jni_cancel_token_retain(TkyJniCancelToken* token) {
    if (token) atomic_fetch_add(&token->refs, 1);
}

void tky_jni_cancel_token_detach_fiber(TkyJniCancelToken* token) {
    tky_foreign_cancel_token_detach_fiber(token, false);
}

TkyJniCancelToken* tky_jni_cancel_token_new(void) {
    return tky_foreign_cancel_token_new();
}

TkyJniCancelToken* tky_jni_cancel_token_from_fiber(TkyFiberCtx* ctx) {
    return tky_foreign_cancel_token_from_fiber(ctx);
}

void tky_jni_cancel_token_cancel(TkyJniCancelToken* token) {
    tky_foreign_cancel_token_cancel(token);
}

bool tky_jni_cancel_token_is_cancelled(const TkyJniCancelToken* token) {
    return tky_foreign_cancel_token_is_cancelled(token);
}

void tky_jni_cancel_token_free(TkyJniCancelToken* token) {
    tky_foreign_cancel_token_free(token);
}

TkyJniAwaiter* tky_jni_awaiter_new(TkyFiberCtx* ctx) {
    return tky_foreign_awaiter_new(ctx);
}

TkyStatus tky_jni_awaiter_wait(TkyJniAwaiter* awaiter, TkyOutcome* out) {
    return tky_foreign_awaiter_wait(awaiter, out);
}

void tky_jni_awaiter_cancel(TkyJniAwaiter* awaiter) {
    tky_foreign_awaiter_cancel(awaiter);
}

void tky_jni_awaiter_free(TkyJniAwaiter* awaiter) {
    tky_foreign_awaiter_free(awaiter);
}

TkyJniContinuation tky_jni_awaiter_continuation(TkyJniAwaiter* awaiter) {
    TkyJniContinuation cont = {0};
    if (!awaiter) return cont;
    if (awaiter != NULL && !atomic_exchange(&awaiter->callback_pending, true)) {
        atomic_fetch_add_explicit(&awaiter->refs, 1, memory_order_relaxed);
    }
    cont.user_data = awaiter;
    cont.on_ok = tky_foreign_awaiter_on_ok;
    cont.on_err = tky_jni_awaiter_on_err;
    cont.on_cancel = tky_foreign_awaiter_on_cancel;
    cont.cancel_token = (awaiter != NULL) ? awaiter->cancel_token : NULL;
    return cont;
}

/* ---- C -> Kotlin Callback Adapter ---- */

typedef struct {
    JavaVM* vm;
    jobject callback_global;
    TkyJniCancelToken* cancel_token;
    _Atomic bool completed;
} TkyJniCbBox;

static void tky_jni_cb_box_dispose(TkyJniCbBox* box, JNIEnv* env) {
    if (box == NULL) {
        return;
    }
    if (env != NULL && box->callback_global != NULL) {
        (*env)->DeleteGlobalRef(env, box->callback_global);
        box->callback_global = NULL;
    }
    if (box->cancel_token != NULL) {
        tky_jni_cancel_token_free(box->cancel_token);
        box->cancel_token = NULL;
    }
    free(box);
}

static TkyJniCbBox* tky_jni_cb_claim(void* user_data) {
    TkyJniCbBox* box = (TkyJniCbBox*)user_data;
    if (box == NULL) {
        return NULL;
    }
    bool expected = false;
    if (!atomic_compare_exchange_strong_explicit(
            &box->completed, &expected, true, memory_order_acq_rel, memory_order_acquire)) {
        return NULL;
    }
    return box;
}

static void tky_jni_cb_on_ok(void* user_data, TkyVal value) {
    TkyJniCbBox* box = tky_jni_cb_claim(user_data);
    if (box == NULL) {
        tky_release(value);
        return;
    }

    bool did_attach = false;
    JavaVM* vm = box->vm != NULL ? box->vm : tky_jni_get_java_vm();
    JNIEnv* env = tky_jni_attach_current_thread(vm, &did_attach);
    if (env == NULL || !tky_jni_ensure_callback_ids(env)) {
        tky_release(value);
        tky_jni_cb_box_dispose(box, env);
        tky_jni_detach_current_thread(vm, did_attach);
        return;
    }

    switch (value.tag) {
        case TKY_TAG_UNIT:
            (*env)->CallVoidMethod(env, box->callback_global, g_cb_on_ok_int, (jlong)0);
            break;
        case TKY_TAG_INT:
            (*env)->CallVoidMethod(env, box->callback_global, g_cb_on_ok_int, (jlong)value.i64);
            break;
        case TKY_TAG_BOOL:
            (*env)->CallVoidMethod(env, box->callback_global, g_cb_on_ok_int, (jlong)(value.b ? 1 : 0));
            break;
        case TKY_TAG_OBJ:
            if (value.obj != NULL && value.obj->kind == TKY_OBJ_STRING) {
                const char* cstr = tky_str_cstr(value);
                jstring jstr = tky_jni_utf8_string(env, cstr, tky_str_len(value));
                if (jstr != NULL) {
                    (*env)->CallVoidMethod(env, box->callback_global, g_cb_on_ok_string, jstr);
                    (*env)->DeleteLocalRef(env, jstr);
                }
                tky_release(value);
            } else if (value.obj != NULL && value.obj->kind == TKY_OBJ_SLAB) {
                jlong slab_handle = (jlong)(uintptr_t)value.obj;
                if (tky_jni_validate_slab_handle(slab_handle) != NULL) {
                    (*env)->CallVoidMethod(env, box->callback_global, g_cb_on_ok_slab, slab_handle);
                } else {
                    tky_release(value);
                    jstring msg = (*env)->NewStringUTF(env, "invalid IBSL v1 slab handle");
                    if (msg != NULL) {
                        (*env)->CallVoidMethod(
                            env,
                            box->callback_global,
                            g_cb_on_error,
                            (jint)TKY_BUILTIN_KOTLIN_BRIDGE_ERROR_TAG,
                            msg
                        );
                        (*env)->DeleteLocalRef(env, msg);
                    }
                }
            } else {
                tky_release(value);
                jstring msg = (*env)->NewStringUTF(env, "unsupported TkyVal object kind in callback");
                if (msg != NULL) {
                    (*env)->CallVoidMethod(
                        env,
                        box->callback_global,
                        g_cb_on_error,
                        (jint)TKY_BUILTIN_KOTLIN_BRIDGE_ERROR_TAG,
                        msg
                    );
                    (*env)->DeleteLocalRef(env, msg);
                }
            }
            break;
        default: {
            jstring msg = (*env)->NewStringUTF(env, "unknown TkyVal tag in callback");
            if (msg != NULL) {
                (*env)->CallVoidMethod(
                    env,
                    box->callback_global,
                    g_cb_on_error,
                    (jint)TKY_BUILTIN_KOTLIN_BRIDGE_ERROR_TAG,
                    msg
                );
                (*env)->DeleteLocalRef(env, msg);
            }
            break;
        }
    }

    if ((*env)->ExceptionCheck(env)) {
        (*env)->ExceptionClear(env);
    }
    tky_jni_cb_box_dispose(box, env);
    tky_jni_detach_current_thread(vm, did_attach);
}

static void tky_jni_cb_on_err(void* user_data, uint32_t error_tag, TkyVal error_val) {
    TkyJniCbBox* box = tky_jni_cb_claim(user_data);
    if (box == NULL) {
        tky_release(error_val);
        return;
    }

    bool did_attach = false;
    JavaVM* vm = box->vm != NULL ? box->vm : tky_jni_get_java_vm();
    JNIEnv* env = tky_jni_attach_current_thread(vm, &did_attach);
    if (env == NULL || !tky_jni_ensure_callback_ids(env)) {
        tky_release(error_val);
        tky_jni_cb_box_dispose(box, env);
        tky_jni_detach_current_thread(vm, did_attach);
        return;
    }

    const char* msg_cstr = "";
    size_t msg_len = 0;
    TkyVal extracted = tky_unit();
    if (error_val.tag == TKY_TAG_OBJ && error_val.obj != NULL) {
        if (error_val.obj->kind == TKY_OBJ_STRING) {
            const char* s = tky_str_cstr(error_val);
            if (s != NULL) {
                msg_cstr = s;
                msg_len = tky_str_len(error_val);
            }
        } else if (error_val.obj->kind == TKY_OBJ_ERROR && tky_box_len(error_val) > 0) {
            extracted = tky_box_get(error_val, 0);
            if (extracted.tag == TKY_TAG_OBJ && extracted.obj != NULL &&
                extracted.obj->kind == TKY_OBJ_STRING) {
                const char* s = tky_str_cstr(extracted);
                if (s != NULL) {
                    msg_cstr = s;
                    msg_len = tky_str_len(extracted);
                }
            }
        }
    }

    jstring jmsg = tky_jni_utf8_string(env, msg_cstr, msg_len);
    if (jmsg != NULL) {
        (*env)->CallVoidMethod(env, box->callback_global, g_cb_on_error, (jint)error_tag, jmsg);
        (*env)->DeleteLocalRef(env, jmsg);
    }
    if ((*env)->ExceptionCheck(env)) {
        (*env)->ExceptionClear(env);
    }

    tky_release(extracted);
    tky_release(error_val);
    tky_jni_cb_box_dispose(box, env);
    tky_jni_detach_current_thread(vm, did_attach);
}

static void tky_jni_cb_on_cancel(void* user_data) {
    TkyJniCbBox* box = tky_jni_cb_claim(user_data);
    if (box == NULL) {
        return;
    }

    bool did_attach = false;
    JavaVM* vm = box->vm != NULL ? box->vm : tky_jni_get_java_vm();
    JNIEnv* env = tky_jni_attach_current_thread(vm, &did_attach);
    if (env == NULL || !tky_jni_ensure_callback_ids(env)) {
        tky_jni_cb_box_dispose(box, env);
        tky_jni_detach_current_thread(vm, did_attach);
        return;
    }

    (*env)->CallVoidMethod(env, box->callback_global, g_cb_on_cancel);
    if ((*env)->ExceptionCheck(env)) {
        (*env)->ExceptionClear(env);
    }
    tky_jni_cb_box_dispose(box, env);
    tky_jni_detach_current_thread(vm, did_attach);
}

TkyJniContinuation tky_jni_attach_callback(
    JNIEnv* env,
    jobject callback_obj,
    TkyJniCancelToken* cancel_token
) {
    TkyJniContinuation cont;
    memset(&cont, 0, sizeof(cont));
    if (env == NULL || callback_obj == NULL) {
        return cont;
    }
    tky_jni_cache_vm(env);
    if (!tky_jni_ensure_callback_ids(env)) {
        tky_jni_throw(env, "java/lang/IllegalStateException", "failed to resolve TkyJniCallback methods");
        return cont;
    }
    jobject global_ref = (*env)->NewGlobalRef(env, callback_obj);
    if (global_ref == NULL) {
        tky_jni_throw(env, "java/lang/OutOfMemoryError", "failed to allocate global ref for TkyJniCallback");
        return cont;
    }
    TkyJniCbBox* box = (TkyJniCbBox*)malloc(sizeof(TkyJniCbBox));
    if (box == NULL) {
        (*env)->DeleteGlobalRef(env, global_ref);
        tky_jni_throw(env, "java/lang/OutOfMemoryError", "failed to allocate TkyJniCbBox");
        return cont;
    }
    box->vm = tky_jni_get_java_vm();
    box->callback_global = global_ref;
    box->cancel_token = cancel_token;
    if (cancel_token != NULL) {
        tky_jni_cancel_token_retain(cancel_token);
    }
    atomic_init(&box->completed, false);

    cont.user_data = box;
    cont.on_ok = tky_jni_cb_on_ok;
    cont.on_err = tky_jni_cb_on_err;
    cont.on_cancel = tky_jni_cb_on_cancel;
    cont.cancel_token = cancel_token;
    return cont;
}

/* ---- JNI Slab Functions ---- */

JNIEXPORT jlong JNICALL Java_dev_tsukuyomi_bridge_TkyNative_nativeSlabAlloc(
    JNIEnv* env, jclass cls, jlong len
) {
    (void)cls;
    tky_jni_cache_vm(env);
    if (len < 0 || (uint64_t)len > TKY_IBSL_MAX_LEN) {
        tky_jni_throw(env, "java/lang/IllegalArgumentException", "invalid IBSL v1 slab length");
        return 0;
    }
    TkyVal sv = tky_slab_from_i64_slice(NULL, (uint64_t)len);
    return (jlong)(uintptr_t)sv.obj;
}

JNIEXPORT jlong JNICALL Java_dev_tsukuyomi_bridge_TkyNative_nativeSlabFromLongArray(
    JNIEnv* env, jclass cls, jlongArray values
) {
    (void)cls;
    tky_jni_cache_vm(env);
    if (values == NULL) {
        tky_jni_throw(env, "java/lang/IllegalArgumentException", "values array must not be null");
        return 0;
    }
    jsize len = (*env)->GetArrayLength(env, values);
    if (len < 0 || (uint64_t)len > TKY_IBSL_MAX_LEN) {
        tky_jni_throw(env, "java/lang/IllegalArgumentException", "invalid IBSL v1 slab length");
        return 0;
    }
    TkyVal sv = tky_slab_from_i64_slice(NULL, (uint64_t)len);
    if (len > 0) {
        TkySlab* slab = (TkySlab*)sv.obj;
        (*env)->GetLongArrayRegion(env, values, 0, len, (jlong*)slab->data);
        if ((*env)->ExceptionCheck(env)) {
            tky_release(sv);
            return 0;
        }
    }
    return (jlong)(uintptr_t)sv.obj;
}

JNIEXPORT void JNICALL Java_dev_tsukuyomi_bridge_TkyNative_nativeSlabRetain(
    JNIEnv* env, jclass cls, jlong handle
) {
    (void)cls;
    TkySlab* slab = tky_jni_validate_slab_handle(handle);
    if (slab == NULL) {
        tky_jni_throw(env, "java/lang/IllegalArgumentException", "invalid IBSL v1 slab handle");
        return;
    }
    (void)tky_retain(tky_obj(&slab->hdr));
}

JNIEXPORT void JNICALL Java_dev_tsukuyomi_bridge_TkyNative_nativeSlabRelease(
    JNIEnv* env, jclass cls, jlong handle
) {
    (void)cls;
    TkySlab* slab = tky_jni_validate_slab_handle(handle);
    if (slab == NULL) {
        tky_jni_throw(env, "java/lang/IllegalArgumentException", "invalid IBSL v1 slab handle");
        return;
    }
    tky_release(tky_obj(&slab->hdr));
}

JNIEXPORT jlong JNICALL Java_dev_tsukuyomi_bridge_TkyNative_nativeSlabRc(
    JNIEnv* env, jclass cls, jlong handle
) {
    (void)cls;
    TkySlab* slab = tky_jni_validate_slab_handle(handle);
    if (slab == NULL) {
        tky_jni_throw(env, "java/lang/IllegalArgumentException", "invalid IBSL v1 slab handle");
        return 0;
    }
    return (jlong)atomic_load_explicit(&slab->hdr.rc, memory_order_acquire);
}

JNIEXPORT jlong JNICALL Java_dev_tsukuyomi_bridge_TkyNative_nativeSlabLength(
    JNIEnv* env, jclass cls, jlong handle
) {
    (void)cls;
    TkySlab* slab = tky_jni_validate_slab_handle(handle);
    if (slab == NULL) {
        tky_jni_throw(env, "java/lang/IllegalArgumentException", "invalid IBSL v1 slab handle");
        return 0;
    }
    return (jlong)slab->len;
}

JNIEXPORT jlong JNICALL Java_dev_tsukuyomi_bridge_TkyNative_nativeSlabDataAddress(
    JNIEnv* env, jclass cls, jlong handle
) {
    (void)cls;
    TkySlab* slab = tky_jni_validate_slab_handle(handle);
    if (slab == NULL) {
        tky_jni_throw(env, "java/lang/IllegalArgumentException", "invalid IBSL v1 slab handle");
        return 0;
    }
    return (jlong)(uintptr_t)slab->data;
}

JNIEXPORT jobject JNICALL Java_dev_tsukuyomi_bridge_TkyNative_nativeSlabDirectBuffer(
    JNIEnv* env, jclass cls, jlong handle
) {
    (void)cls;
    TkySlab* slab = tky_jni_validate_slab_handle(handle);
    if (slab == NULL) {
        tky_jni_throw(env, "java/lang/IllegalArgumentException", "invalid IBSL v1 slab handle");
        return NULL;
    }
    jlong payload_bytes = (jlong)(slab->len * sizeof(int64_t));
    return (*env)->NewDirectByteBuffer(env, slab->data, payload_bytes);
}

JNIEXPORT jobject JNICALL Java_dev_tsukuyomi_bridge_TkyNative_nativeSlabHeaderDirectBuffer(
    JNIEnv* env, jclass cls, jlong handle
) {
    (void)cls;
    TkySlab* slab = tky_jni_validate_slab_handle(handle);
    if (slab == NULL) {
        tky_jni_throw(env, "java/lang/IllegalArgumentException", "invalid IBSL v1 slab handle");
        return NULL;
    }
    jlong total_bytes = (jlong)(TKY_IBSL_HEADER_BYTES + slab->len * sizeof(int64_t));
    return (*env)->NewDirectByteBuffer(env, slab, total_bytes);
}

JNIEXPORT jlong JNICALL Java_dev_tsukuyomi_bridge_TkyNative_nativeSlabGetElement(
    JNIEnv* env, jclass cls, jlong handle, jlong idx
) {
    (void)cls;
    TkySlab* slab = tky_jni_validate_slab_handle(handle);
    if (slab == NULL) {
        tky_jni_throw(env, "java/lang/IllegalArgumentException", "invalid IBSL v1 slab handle");
        return 0;
    }
    if (idx < 0 || (uint64_t)idx >= slab->len) {
        tky_jni_throw(env, "java/lang/IndexOutOfBoundsException", "IBSL v1 slab index out of bounds");
        return 0;
    }
    return (jlong)slab->data[idx];
}

JNIEXPORT void JNICALL Java_dev_tsukuyomi_bridge_TkyNative_nativeSlabSetElement(
    JNIEnv* env, jclass cls, jlong handle, jlong idx, jlong val
) {
    (void)cls;
    TkySlab* slab = tky_jni_validate_slab_handle(handle);
    if (slab == NULL) {
        tky_jni_throw(env, "java/lang/IllegalArgumentException", "invalid IBSL v1 slab handle");
        return;
    }
    if (idx < 0 || (uint64_t)idx >= slab->len) {
        tky_jni_throw(env, "java/lang/IndexOutOfBoundsException", "IBSL v1 slab index out of bounds");
        return;
    }
    slab->data[idx] = (int64_t)val;
}

JNIEXPORT jlong JNICALL Java_dev_tsukuyomi_bridge_TkyNative_nativeLiveAllocations(
    JNIEnv* env, jclass cls
) {
    (void)env;
    (void)cls;
    return (jlong)tky_live_allocations();
}

/* ---- JNI Cancel Token Functions ---- */

JNIEXPORT jlong JNICALL Java_dev_tsukuyomi_bridge_TkyNative_nativeCancelTokenNew(
    JNIEnv* env, jclass cls
) {
    (void)cls;
    tky_jni_cache_vm(env);
    TkyJniCancelToken* tok = tky_jni_cancel_token_new();
    if (tok == NULL) {
        tky_jni_throw(env, "java/lang/OutOfMemoryError", "failed to allocate TkyJniCancelToken");
        return 0;
    }
    return (jlong)(uintptr_t)tok;
}

JNIEXPORT void JNICALL Java_dev_tsukuyomi_bridge_TkyNative_nativeCancelTokenCancel(
    JNIEnv* env, jclass cls, jlong handle
) {
    (void)env;
    (void)cls;
    if (handle == 0) {
        return;
    }
    TkyJniCancelToken* tok = (TkyJniCancelToken*)(uintptr_t)(uint64_t)handle;
    tky_jni_cancel_token_cancel(tok);
}

JNIEXPORT jboolean JNICALL Java_dev_tsukuyomi_bridge_TkyNative_nativeCancelTokenIsCancelled(
    JNIEnv* env, jclass cls, jlong handle
) {
    (void)env;
    (void)cls;
    if (handle == 0) {
        return JNI_FALSE;
    }
    const TkyJniCancelToken* tok = (const TkyJniCancelToken*)(uintptr_t)(uint64_t)handle;
    return tky_jni_cancel_token_is_cancelled(tok) ? JNI_TRUE : JNI_FALSE;
}

JNIEXPORT void JNICALL Java_dev_tsukuyomi_bridge_TkyNative_nativeCancelTokenFree(
    JNIEnv* env, jclass cls, jlong handle
) {
    (void)env;
    (void)cls;
    if (handle == 0) {
        return;
    }
    TkyJniCancelToken* tok = (TkyJniCancelToken*)(uintptr_t)(uint64_t)handle;
    tky_jni_cancel_token_free(tok);
}

/* ---- JNI Continuation Completion Functions ---- */

JNIEXPORT void JNICALL Java_dev_tsukuyomi_bridge_TkyNative_nativeCompleteContinuationOkInt(
    JNIEnv* env, jclass cls, jlong cont_handle, jlong value
) {
    (void)env;
    (void)cls;
    TkyJniContHandle* h = tky_jni_claim_cont_handle(cont_handle);
    if (h == NULL) {
        return;
    }
    if (h->cont.on_ok != NULL) {
        h->cont.on_ok(h->cont.user_data, tky_int((int64_t)value));
    }
    tky_jni_cont_handle_free(h);
}

JNIEXPORT void JNICALL Java_dev_tsukuyomi_bridge_TkyNative_nativeCompleteContinuationOkString(
    JNIEnv* env, jclass cls, jlong cont_handle, jstring value
) {
    (void)cls;
    TkyJniContHandle* h = tky_jni_claim_cont_handle(cont_handle);
    if (h == NULL) {
        return;
    }
    TkyVal str_val = tky_jni_string_to_val(env, value);
    if (h->cont.on_ok != NULL) {
        h->cont.on_ok(h->cont.user_data, str_val);
    } else {
        tky_release(str_val);
    }
    tky_jni_cont_handle_free(h);
}

JNIEXPORT void JNICALL Java_dev_tsukuyomi_bridge_TkyNative_nativeCompleteContinuationOkSlab(
    JNIEnv* env, jclass cls, jlong cont_handle, jlong slab_handle
) {
    (void)cls;
    TkySlab* slab = tky_jni_validate_slab_handle(slab_handle);
    TkyJniContHandle* h = tky_jni_claim_cont_handle(cont_handle);
    if (h == NULL) {
        return;
    }
    if (slab == NULL) {
        tky_jni_throw(env, "java/lang/IllegalArgumentException", "invalid IBSL v1 slab handle");
        if (h->cont.on_err != NULL) {
            TkyVal msg = tky_str_from_cstr("invalid IBSL v1 slab handle");
            h->cont.on_err(h->cont.user_data, TKY_BUILTIN_KOTLIN_BRIDGE_ERROR_TAG, msg);
        }
        tky_jni_cont_handle_free(h);
        return;
    }
    TkyVal retained = tky_retain(tky_obj(&slab->hdr));
    if (h->cont.on_ok != NULL) {
        h->cont.on_ok(h->cont.user_data, retained);
    } else {
        tky_release(retained);
    }
    tky_jni_cont_handle_free(h);
}

JNIEXPORT void JNICALL Java_dev_tsukuyomi_bridge_TkyNative_nativeCompleteContinuationErr(
    JNIEnv* env, jclass cls, jlong cont_handle, jint error_tag, jstring message
) {
    (void)cls;
    TkyJniContHandle* h = tky_jni_claim_cont_handle(cont_handle);
    if (h == NULL) {
        return;
    }
    TkyVal msg_val = tky_jni_string_to_val(env, message);
    if (h->cont.on_err != NULL) {
        h->cont.on_err(h->cont.user_data, (uint32_t)error_tag, msg_val);
    } else {
        tky_release(msg_val);
    }
    tky_jni_cont_handle_free(h);
}

JNIEXPORT void JNICALL Java_dev_tsukuyomi_bridge_TkyNative_nativeCompleteContinuationCancel(
    JNIEnv* env, jclass cls, jlong cont_handle
) {
    (void)env;
    (void)cls;
    TkyJniContHandle* h = tky_jni_claim_cont_handle(cont_handle);
    if (h == NULL) {
        return;
    }
    if (h->cont.on_cancel != NULL) {
        h->cont.on_cancel(h->cont.user_data);
    }
    tky_jni_cont_handle_free(h);
}

JNIEXPORT jboolean JNICALL Java_dev_tsukuyomi_bridge_TkyNative_nativeIsContinuationCancelled(
    JNIEnv* env, jclass cls, jlong cont_handle
) {
    (void)env;
    (void)cls;
    if (cont_handle == 0) {
        return JNI_FALSE;
    }
    const TkyJniContHandle* h = (const TkyJniContHandle*)(uintptr_t)(uint64_t)cont_handle;
    if (atomic_load_explicit(&h->completed, memory_order_acquire)) {
        return JNI_TRUE;
    }
    return tky_jni_cancel_token_is_cancelled(h->cont.cancel_token) ? JNI_TRUE : JNI_FALSE;
}
