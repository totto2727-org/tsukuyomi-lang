#if !defined(_POSIX_C_SOURCE)
#define _POSIX_C_SOURCE 200809L
#endif

#include "tky_jni_bridge.h"

#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

static void e2e_sleep_ms(int64_t ms) {
    if (ms <= 0) {
        return;
    }
    struct timespec ts;
    ts.tv_sec = ms / 1000;
    ts.tv_nsec = (long)((ms % 1000) * 1000000L);
    (void)nanosleep(&ts, NULL);
}

/* ---- Kotlin suspend -> C async pthread test ops ---- */

typedef struct {
    TkyJniContinuation cont;
    int kind; /* 0=add, 1=slab, 2=fail, 3=cancellable */
    int64_t a;
    int64_t b;
    uint32_t error_tag;
    char* error_msg;
    int64_t sleep_ms;
} E2EAsyncJob;

static void* e2e_async_worker(void* arg) {
    E2EAsyncJob* job = (E2EAsyncJob*)arg;
    if (job->kind == 0) {
        e2e_sleep_ms(10);
        if (tky_jni_cancel_token_is_cancelled(job->cont.cancel_token)) {
            job->cont.on_cancel(job->cont.user_data);
        } else {
            job->cont.on_ok(job->cont.user_data, tky_int(job->a + job->b));
        }
    } else if (job->kind == 1) {
        e2e_sleep_ms(10);
        if (tky_jni_cancel_token_is_cancelled(job->cont.cancel_token)) {
            job->cont.on_cancel(job->cont.user_data);
        } else {
            uint64_t count = job->b > 0 ? (uint64_t)job->b : 0;
            TkyVal slab_val = tky_slab_from_i64_slice(NULL, count);
            TkySlab* slab = (TkySlab*)slab_val.obj;
            for (uint64_t i = 0; i < count; i++) {
                slab->data[i] = job->a + (int64_t)(i * 10);
            }
            job->cont.on_ok(job->cont.user_data, slab_val);
        }
    } else if (job->kind == 2) {
        e2e_sleep_ms(10);
        TkyVal msg = tky_str_from_cstr(job->error_msg != NULL ? job->error_msg : "e2e error");
        job->cont.on_err(job->cont.user_data, job->error_tag, msg);
    } else if (job->kind == 3) {
        int64_t elapsed = 0;
        bool cancelled = false;
        while (elapsed < job->sleep_ms) {
            if (tky_jni_cancel_token_is_cancelled(job->cont.cancel_token)) {
                cancelled = true;
                break;
            }
            e2e_sleep_ms(5);
            elapsed += 5;
        }
        if (cancelled || tky_jni_cancel_token_is_cancelled(job->cont.cancel_token)) {
            job->cont.on_cancel(job->cont.user_data);
        } else {
            job->cont.on_ok(job->cont.user_data, tky_int(1));
        }
    }
    free(job->error_msg);
    free(job);
    return NULL;
}

static void e2e_spawn_job(JNIEnv* env, E2EAsyncJob* job) {
    pthread_t tid;
    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
    int rc = pthread_create(&tid, &attr, e2e_async_worker, job);
    pthread_attr_destroy(&attr);
    if (rc != 0) {
        TkyVal msg = tky_str_from_cstr("pthread_create failed in E2E async op");
        if (job->cont.on_err != NULL) {
            job->cont.on_err(job->cont.user_data, TKY_BUILTIN_KOTLIN_BRIDGE_ERROR_TAG, msg);
        } else {
            tky_release(msg);
        }
        free(job->error_msg);
        free(job);
        (void)env;
    }
}

static char* e2e_dup_jstring(JNIEnv* env, jstring jstr) {
    const char* src = "";
    const char* utf = NULL;
    if (jstr != NULL) {
        utf = (*env)->GetStringUTFChars(env, jstr, NULL);
        if (utf != NULL) {
            src = utf;
        }
    }
    size_t len = strlen(src);
    char* copy = (char*)malloc(len + 1);
    if (copy != NULL) {
        memcpy(copy, src, len + 1);
    }
    if (utf != NULL) {
        (*env)->ReleaseStringUTFChars(env, jstr, utf);
    }
    return copy;
}

JNIEXPORT void JNICALL Java_dev_tsukuyomi_e2e_E2ENative_nativeE2EAsyncAdd(
    JNIEnv* env,
    jclass cls,
    jlong a,
    jlong b,
    jobject callback,
    jlong cancel_token_handle
) {
    (void)cls;
    TkyJniCancelToken* tok = (TkyJniCancelToken*)(uintptr_t)(uint64_t)cancel_token_handle;
    TkyJniContinuation cont = tky_jni_attach_callback(env, callback, tok);
    if (cont.user_data == NULL) {
        return;
    }
    E2EAsyncJob* job = (E2EAsyncJob*)calloc(1, sizeof(E2EAsyncJob));
    if (job == NULL) {
        TkyVal msg = tky_str_from_cstr("oom");
        cont.on_err(cont.user_data, TKY_BUILTIN_KOTLIN_BRIDGE_ERROR_TAG, msg);
        return;
    }
    job->cont = cont;
    job->kind = 0;
    job->a = (int64_t)a;
    job->b = (int64_t)b;
    e2e_spawn_job(env, job);
}

JNIEXPORT void JNICALL Java_dev_tsukuyomi_e2e_E2ENative_nativeE2EAsyncMakeSlab(
    JNIEnv* env,
    jclass cls,
    jlong base,
    jlong count,
    jobject callback,
    jlong cancel_token_handle
) {
    (void)cls;
    TkyJniCancelToken* tok = (TkyJniCancelToken*)(uintptr_t)(uint64_t)cancel_token_handle;
    TkyJniContinuation cont = tky_jni_attach_callback(env, callback, tok);
    if (cont.user_data == NULL) {
        return;
    }
    E2EAsyncJob* job = (E2EAsyncJob*)calloc(1, sizeof(E2EAsyncJob));
    if (job == NULL) {
        TkyVal msg = tky_str_from_cstr("oom");
        cont.on_err(cont.user_data, TKY_BUILTIN_KOTLIN_BRIDGE_ERROR_TAG, msg);
        return;
    }
    job->cont = cont;
    job->kind = 1;
    job->a = (int64_t)base;
    job->b = (int64_t)count;
    e2e_spawn_job(env, job);
}

JNIEXPORT void JNICALL Java_dev_tsukuyomi_e2e_E2ENative_nativeE2EAsyncFail(
    JNIEnv* env,
    jclass cls,
    jint error_tag,
    jstring message,
    jobject callback,
    jlong cancel_token_handle
) {
    (void)cls;
    TkyJniCancelToken* tok = (TkyJniCancelToken*)(uintptr_t)(uint64_t)cancel_token_handle;
    TkyJniContinuation cont = tky_jni_attach_callback(env, callback, tok);
    if (cont.user_data == NULL) {
        return;
    }
    E2EAsyncJob* job = (E2EAsyncJob*)calloc(1, sizeof(E2EAsyncJob));
    if (job == NULL) {
        TkyVal msg = tky_str_from_cstr("oom");
        cont.on_err(cont.user_data, TKY_BUILTIN_KOTLIN_BRIDGE_ERROR_TAG, msg);
        return;
    }
    job->cont = cont;
    job->kind = 2;
    job->error_tag = (uint32_t)error_tag;
    job->error_msg = e2e_dup_jstring(env, message);
    e2e_spawn_job(env, job);
}

JNIEXPORT void JNICALL Java_dev_tsukuyomi_e2e_E2ENative_nativeE2EAsyncCancellable(
    JNIEnv* env,
    jclass cls,
    jlong sleep_ms,
    jobject callback,
    jlong cancel_token_handle
) {
    (void)cls;
    TkyJniCancelToken* tok = (TkyJniCancelToken*)(uintptr_t)(uint64_t)cancel_token_handle;
    TkyJniContinuation cont = tky_jni_attach_callback(env, callback, tok);
    if (cont.user_data == NULL) {
        return;
    }
    E2EAsyncJob* job = (E2EAsyncJob*)calloc(1, sizeof(E2EAsyncJob));
    if (job == NULL) {
        TkyVal msg = tky_str_from_cstr("oom");
        cont.on_err(cont.user_data, TKY_BUILTIN_KOTLIN_BRIDGE_ERROR_TAG, msg);
        return;
    }
    job->cont = cont;
    job->kind = 3;
    job->sleep_ms = (int64_t)sleep_ms;
    e2e_spawn_job(env, job);
}

JNIEXPORT jboolean JNICALL Java_dev_tsukuyomi_e2e_E2ENative_nativeE2ECVerifyAndMutateSlab(
    JNIEnv* env,
    jclass cls,
    jlong handle,
    jlong idx,
    jlong expected,
    jlong replacement
) {
    (void)env;
    (void)cls;
    TkySlab* slab = tky_jni_validate_slab_handle(handle);
    if (slab == NULL || idx < 0 || (uint64_t)idx >= slab->len) {
        return JNI_FALSE;
    }
    if (slab->data[idx] != (int64_t)expected) {
        return JNI_FALSE;
    }
    slab->data[idx] = (int64_t)replacement;
    return JNI_TRUE;
}

/* ---- C tky_runtime_run M:N fiber -> Kotlin suspend roundtrip ---- */

typedef struct {
    jobject dispatcher_global;
    jmethodID invoke_suspend_mid;
    int64_t error_code;
} FiberRoundtripCtx;

static FiberRoundtripCtx g_rt_ctx = { NULL, NULL, 0 };

typedef struct {
    TkyJniAwaiter* awaiter;
    int64_t delay_ms;
} CancelWatchArgs;

static void* e2e_cancel_watcher(void* arg) {
    CancelWatchArgs* w = (CancelWatchArgs*)arg;
    e2e_sleep_ms(w->delay_ms);
    tky_jni_awaiter_cancel(w->awaiter);
    free(w);
    return NULL;
}

typedef struct {
    TkyJniContHandle* handle;
    jint mode;
    bool ok;
} JniDispatchArgs;

/*
 * HotSpot and ART reject AttachCurrentThread from an mmap'd M:N fiber stack.
 * Trampoline the JNI enqueue call onto a normal OS pthread while the fiber
 * parks on tky_jni_awaiter_wait (tky_deferred_await).
 */
static void* e2e_jni_dispatch_thread(void* arg) {
    JniDispatchArgs* d = (JniDispatchArgs*)arg;
    bool did_attach = false;
    JavaVM* vm = tky_jni_get_java_vm();
    JNIEnv* env = tky_jni_attach_current_thread(vm, &did_attach);
    if (env == NULL) {
        fprintf(stderr, "kotlin_e2e: attach_current_thread failed on dispatch pthread\n");
        d->ok = false;
        return NULL;
    }

    (*env)->CallVoidMethod(
        env,
        g_rt_ctx.dispatcher_global,
        g_rt_ctx.invoke_suspend_mid,
        (jlong)(uintptr_t)d->handle,
        d->mode
    );
    bool had_ex = (*env)->ExceptionCheck(env);
    if (had_ex) {
        fprintf(stderr, "kotlin_e2e: invokeSuspend threw JNI exception\n");
        (*env)->ExceptionDescribe(env);
        (*env)->ExceptionClear(env);
    }
    tky_jni_detach_current_thread(vm, did_attach);
    d->ok = !had_ex;
    return NULL;
}

static bool e2e_call_kotlin_suspend(
    TkyFiberCtx* ctx,
    jint mode,
    bool cancel_after_delay,
    TkyStatus* out_status,
    TkyOutcome* out_outcome
) {
    TkyJniAwaiter* awaiter = tky_jni_awaiter_new(ctx);
    if (awaiter == NULL) {
        fprintf(stderr, "kotlin_e2e: awaiter_new failed\n");
        return false;
    }
    TkyJniContinuation cont = tky_jni_awaiter_continuation(awaiter);
    TkyJniContHandle* handle = tky_jni_cont_handle_new(cont);
    if (handle == NULL) {
        fprintf(stderr, "kotlin_e2e: cont_handle_new failed\n");
        cont.on_cancel(cont.user_data);
        tky_jni_awaiter_free(awaiter);
        return false;
    }

    pthread_t watcher_tid;
    bool watcher_started = false;
    if (cancel_after_delay) {
        CancelWatchArgs* w = (CancelWatchArgs*)malloc(sizeof(CancelWatchArgs));
        if (w != NULL) {
            w->awaiter = awaiter;
            w->delay_ms = 25;
            if (pthread_create(&watcher_tid, NULL, e2e_cancel_watcher, w) == 0) {
                watcher_started = true;
            } else {
                free(w);
            }
        }
    }

    JniDispatchArgs dispatch_args = { handle, mode, false };
    pthread_t dispatch_tid;
    if (pthread_create(&dispatch_tid, NULL, e2e_jni_dispatch_thread, &dispatch_args) != 0) {
        fprintf(stderr, "kotlin_e2e: failed to spawn JNI dispatch pthread\n");
        if (watcher_started) {
            pthread_join(watcher_tid, NULL);
        }
        cont.on_cancel(cont.user_data);
        tky_jni_cont_handle_free(handle);
        tky_jni_awaiter_free(awaiter);
        return false;
    }
    pthread_join(dispatch_tid, NULL);

    if (!dispatch_args.ok) {
        if (watcher_started) {
            pthread_join(watcher_tid, NULL);
        }
        tky_jni_awaiter_cancel(awaiter);
        tky_jni_awaiter_free(awaiter);
        return false;
    }

    TkyStatus st = tky_jni_awaiter_wait(awaiter, out_outcome);
    if (watcher_started) {
        pthread_join(watcher_tid, NULL);
    }
    tky_jni_awaiter_free(awaiter);
    *out_status = st;
    return true;
}

static TkyStatus e2e_fiber_main(TkyFiberCtx* ctx, const TkyEnv* env, TkyOutcome* out) {
    (void)env;
    TkyStatus st = TKY_DONE_ERR;
    TkyOutcome res;

    /* Mode 0: IntVal(1234) */
    res.value = tky_unit();
    if (!e2e_call_kotlin_suspend(ctx, 0, false, &st, &res) || st != TKY_DONE_OK ||
        res.value.tag != TKY_TAG_INT || res.value.i64 != 1234) {
        fprintf(stderr, "kotlin_e2e: fiber mode 0 failed (st=%d, tag=%u, val=%lld)\n",
                (int)st, res.value.tag, (long long)res.value.i64);
        tky_release(res.value);
        g_rt_ctx.error_code = 1;
        out->value = tky_int(1);
        return TKY_DONE_ERR;
    }
    tky_release(res.value);

    /* Mode 1: StringVal("hello-from-kotlin-suspend") */
    res.value = tky_unit();
    if (!e2e_call_kotlin_suspend(ctx, 1, false, &st, &res) || st != TKY_DONE_OK ||
        res.value.tag != TKY_TAG_OBJ || res.value.obj == NULL ||
        res.value.obj->kind != TKY_OBJ_STRING ||
        strcmp(tky_str_cstr(res.value), "hello-from-kotlin-suspend") != 0) {
        fprintf(stderr, "kotlin_e2e: fiber mode 1 failed (st=%d)\n", (int)st);
        tky_release(res.value);
        g_rt_ctx.error_code = 2;
        out->value = tky_int(2);
        return TKY_DONE_ERR;
    }
    tky_release(res.value);

    /* Mode 2: SlabVal([100, 200, 300]) */
    res.value = tky_unit();
    if (!e2e_call_kotlin_suspend(ctx, 2, false, &st, &res) || st != TKY_DONE_OK ||
        res.value.tag != TKY_TAG_OBJ || res.value.obj == NULL ||
        res.value.obj->kind != TKY_OBJ_SLAB) {
        fprintf(stderr, "kotlin_e2e: fiber mode 2 failed (st=%d)\n", (int)st);
        tky_release(res.value);
        g_rt_ctx.error_code = 3;
        out->value = tky_int(3);
        return TKY_DONE_ERR;
    }
    TkySlab* slab = tky_jni_validate_slab_handle((jlong)(uintptr_t)res.value.obj);
    int64_t sum = 0;
    if (slab != NULL && slab->len == 3) {
        sum = slab->data[0] + slab->data[1] + slab->data[2];
    }
    tky_release(res.value);
    if (sum != 600) {
        fprintf(stderr, "kotlin_e2e: fiber mode 2 slab sum mismatch (%lld)\n", (long long)sum);
        g_rt_ctx.error_code = 4;
        out->value = tky_int(4);
        return TKY_DONE_ERR;
    }

    /* Mode 3: TkyTypedException(IO_ERROR, "disk-offline") */
    res.value = tky_unit();
    if (!e2e_call_kotlin_suspend(ctx, 3, false, &st, &res) || st != TKY_DONE_ERR ||
        res.value.tag != TKY_TAG_OBJ || res.value.obj == NULL ||
        res.value.obj->kind != TKY_OBJ_ERROR ||
        tky_box_tag(res.value) != TKY_BUILTIN_IO_ERROR_TAG) {
        fprintf(stderr, "kotlin_e2e: fiber mode 3 failed (st=%d, tag=%u)\n",
                (int)st, tky_box_tag(res.value));
        tky_release(res.value);
        g_rt_ctx.error_code = 5;
        out->value = tky_int(5);
        return TKY_DONE_ERR;
    }
    TkyVal err_msg = tky_box_get(res.value, 0);
    bool msg_ok = (err_msg.tag == TKY_TAG_OBJ && err_msg.obj != NULL &&
                   err_msg.obj->kind == TKY_OBJ_STRING &&
                   strcmp(tky_str_cstr(err_msg), "disk-offline") == 0);
    tky_release(err_msg);
    tky_release(res.value);
    if (!msg_ok) {
        fprintf(stderr, "kotlin_e2e: fiber mode 3 error message mismatch\n");
        g_rt_ctx.error_code = 6;
        out->value = tky_int(6);
        return TKY_DONE_ERR;
    }

    /* Mode 4: Cancellation from C watcher while fiber is parked */
    res.value = tky_unit();
    if (!e2e_call_kotlin_suspend(ctx, 4, true, &st, &res) || st != TKY_DONE_CANCELLED) {
        fprintf(stderr, "kotlin_e2e: fiber mode 4 failed (st=%d)\n", (int)st);
        tky_release(res.value);
        g_rt_ctx.error_code = 7;
        out->value = tky_int(7);
        return TKY_DONE_ERR;
    }
    tky_release(res.value);

    g_rt_ctx.error_code = 0;
    out->value = tky_int(sum);
    return TKY_DONE_OK;
}

JNIEXPORT jlong JNICALL Java_dev_tsukuyomi_e2e_E2ENative_nativeE2ERunFiberRoundtrip(
    JNIEnv* env,
    jclass cls,
    jobject dispatcher
) {
    (void)cls;
    if (dispatcher == NULL) {
        return -1;
    }
    jclass d_cls = (*env)->GetObjectClass(env, dispatcher);
    if (d_cls == NULL) {
        return -2;
    }
    jmethodID mid = (*env)->GetMethodID(env, d_cls, "invokeSuspend", "(JI)V");
    (*env)->DeleteLocalRef(env, d_cls);
    if (mid == NULL) {
        return -3;
    }
    jobject g_disp = (*env)->NewGlobalRef(env, dispatcher);
    if (g_disp == NULL) {
        return -4;
    }

    g_rt_ctx.dispatcher_global = g_disp;
    g_rt_ctx.invoke_suspend_mid = mid;
    g_rt_ctx.error_code = -5;

    int rc = tky_runtime_run(e2e_fiber_main);

    (*env)->DeleteGlobalRef(env, g_disp);
    g_rt_ctx.dispatcher_global = NULL;
    g_rt_ctx.invoke_suspend_mid = NULL;

    if (rc != 0 || g_rt_ctx.error_code != 0) {
        return g_rt_ctx.error_code != 0 ? -g_rt_ctx.error_code : -100;
    }
    return 0;
}
