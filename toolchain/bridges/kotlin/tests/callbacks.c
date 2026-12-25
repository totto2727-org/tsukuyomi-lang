#include "tky_jni_bridge.h"
#include <assert.h>

int main(int argc, char **argv) {
    assert(argc == 2);
    JavaVM *vm;
    JNIEnv *env;
    JavaVMOption opt = {.optionString = argv[1]};
    JavaVMInitArgs args = {.version = JNI_VERSION_1_8, .nOptions = 1, .options = &opt};
    assert(JNI_CreateJavaVM(&vm, (void**)&env, &args) == JNI_OK);
    jclass cls = (*env)->FindClass(env, "CallbackProbe");
    assert(cls);
    jobject probe = (*env)->NewObject(env, cls, (*env)->GetMethodID(env, cls, "<init>", "()V"));
    jfieldID calls = (*env)->GetFieldID(env, cls, "calls", "I");
    jfieldID handle = (*env)->GetFieldID(env, cls, "slab", "J");
    TkyJniCancelToken *token = tky_jni_cancel_token_from_fiber(NULL);
    int64_t before = tky_live_allocations();
    for (int i = 0; i < 12; ++i) {
        TkyJniContinuation c = tky_jni_attach_callback(env, probe, token);
        assert(c.user_data);
        TkyVal v = tky_unit();
        switch (i) {
        case 0: break;
        case 1: v = tky_bool(true); break;
        case 2: v = tky_bool(false); break;
        case 3: v = tky_str_from_cstr("text"); break;
        case 4: v = tky_f32(1); break;
        case 5: v = tky_slab_from_i64_slice(NULL, 1); break;
        case 6:
            v = tky_slab_from_i64_slice(NULL, 1);
            ((TkySlab *)v.obj)->version++;
            break;
        case 7: v = tky_box_new(TKY_OBJ_ERROR, 123, 0, NULL); break;
        case 8: c.on_err(c.user_data, 123, tky_str_from_cstr("error")); break;
        case 9:
            v = tky_str_from_cstr("wrapped");
            c.on_err(c.user_data, 123, tky_box_new(TKY_OBJ_ERROR, 123, 1, &v));
            tky_release(v);
            break;
        case 10: c.on_err(c.user_data, 123, tky_unit()); break;
        case 11: c.on_cancel(c.user_data); break;
        }
        if (i < 8) c.on_ok(c.user_data, v);
        if (i == 5) {
            assert((*env)->GetLongField(env, probe, handle) == (jlong)(uintptr_t)v.obj);
            tky_release(v);
        }
        assert((*env)->GetIntField(env, probe, calls) == i + 1);
        assert(tky_live_allocations() == before);
    }
    (*env)->SetBooleanField(env, probe, (*env)->GetFieldID(env, cls, "fail", "Z"), JNI_TRUE);
    for (int i = 0; i < 3; ++i) {
        TkyJniContinuation c = tky_jni_attach_callback(env, probe, NULL);
        if (!i) c.on_ok(c.user_data, tky_int(42));
        if (i == 1) c.on_err(c.user_data, 42, tky_unit());
        if (i == 2) c.on_cancel(c.user_data);
        assert(!(*env)->ExceptionCheck(env));
    }
    assert((*env)->GetIntField(env, probe, calls) == 15);
    tky_jni_cancel_token_free(token);
    assert((*vm)->DestroyJavaVM(vm) == JNI_OK);
}
