#include "../csrc/tky_jni_bridge.c"
#include <assert.h>

static void* complete(void* data) {
    TkyJniContinuation* cont = data;
    cont->on_ok(cont->user_data, tky_int(42));
    return NULL;
}

int main(void) {
    int64_t baseline = tky_live_allocations();
    int64_t element = 1;
    TkyVal slab = tky_slab_from_i64_slice(&element, 1);
    jlong handle = (jlong)(uintptr_t)slab.obj;
    Java_dev_tsukuyomi_bridge_TkyNative_nativeSlabRetain(NULL, NULL, handle);
    assert(tky_obj_meta(slab.obj)->shared == TKY_SHARED_ATOMIC);
    Java_dev_tsukuyomi_bridge_TkyNative_nativeSlabRelease(NULL, NULL, handle);
    tky_release(slab);

    for (int i = 0; i < 256; ++i) {
        TkyJniAwaiter* waiter = tky_jni_awaiter_new(NULL);
        TkyJniContinuation cont = tky_jni_awaiter_continuation(waiter);
        pthread_t thread;
        assert(pthread_create(&thread, NULL, complete, &cont) == 0);
        TkyOutcome out;
        assert(tky_jni_awaiter_wait(waiter, &out) == TKY_DONE_OK);
        assert(out.value.tag == TKY_TAG_INT && out.value.i64 == 42);
        tky_jni_awaiter_free(waiter);
        assert(pthread_join(thread, NULL) == 0);
    }

    assert(!tky_jni_ensure_callback_ids(NULL));
    assert(!tky_jni_attach_current_thread(NULL, NULL));
    tky_jni_cb_box_dispose(NULL, NULL);
    tky_jni_cb_on_ok(NULL, tky_str_from_cstr("ignored"));
    tky_jni_cb_on_err(NULL, 1, tky_str_from_cstr("ignored"));
    tky_jni_cb_on_cancel(NULL);
    TkyJniCbBox claimed = {.completed = true};
    assert(!tky_jni_cb_claim(&claimed));
    TkyJniContHandle *h = tky_jni_cont_handle_new((TkyJniContinuation){0});
    jlong id = (jlong)(uintptr_t)h;
    assert(tky_jni_claim_cont_handle(id) == h);
    assert(!tky_jni_claim_cont_handle(id));
    assert(Java_dev_tsukuyomi_bridge_TkyNative_nativeIsContinuationCancelled(NULL, NULL, id));
    tky_jni_cont_handle_free(h);
    TkyVal boxed = tky_box_new(TKY_OBJ_ERROR, 1, 0, NULL);
    assert(tky_jni_wrap_error_val(2, boxed).obj == boxed.obj);
    tky_release(boxed);
    for (int i = 0; i < 3; ++i) {
        TkyJniCbBox *box = calloc(1, sizeof(*box));
        assert(box);
        atomic_init(&box->completed, false);
        if (i == 0) tky_jni_cb_on_ok(box, tky_unit());
        if (i == 1) tky_jni_cb_on_err(box, 42, tky_unit());
        if (i == 2) tky_jni_cb_on_cancel(box);
    }
    JavaVM* vm;
    JNIEnv* env;
    JavaVMInitArgs args = {.version = JNI_VERSION_1_8};
    assert(JNI_CreateJavaVM(&vm, (void**)&env, &args) == JNI_OK);
    assert(!tky_jni_utf8_string(env, "", (size_t)INT_MAX + 1));
    assert((*env)->ExceptionCheck(env));
    tky_jni_throw(env, "java/lang/IllegalArgumentException", "pending");
    (*env)->ExceptionClear(env);
    assert(!tky_jni_ensure_callback_ids(env));
    assert(!tky_jni_attach_callback(env, (*env)->FindClass(env, "java/lang/String"), NULL).user_data);
    assert((*env)->ExceptionCheck(env));
    (*env)->ExceptionClear(env);
    const char raw[] = "A\0\xf0\x9f\x98\x80";
    jstring str = tky_jni_utf8_string(env, raw, sizeof(raw) - 1);
    assert(str && (*env)->GetStringLength(env, str) == 4);
    TkyVal val = tky_jni_string_to_val(env, str);
    assert(tky_str_len(val) == sizeof(raw) - 1);
    assert(memcmp(tky_str_cstr(val), raw, sizeof(raw) - 1) == 0);
    tky_release(val);
    (*env)->DeleteLocalRef(env, str);
    assert((*vm)->DestroyJavaVM(vm) == JNI_OK);
    assert(tky_live_allocations() == baseline);
}
