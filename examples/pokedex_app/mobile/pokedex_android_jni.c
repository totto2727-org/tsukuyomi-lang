#include "tky_jni_bridge.h"
#include "pokedex_app_abi.h"

#include <stdint.h>
#include <string.h>

static const char* g_android_mode = "live";
static bool g_android_ok = false;
static TkyVal g_android_json;
static TkyVal g_android_slab;

static TkyStatus android_fiber_main(TkyFiberCtx* ctx, const TkyEnv* env, TkyOutcome* out) {
    TkyVal mode_val = tky_str_from_cstr(g_android_mode);
    TkyOutcome tup_out = { .value = tky_unit() };
    TkyStatus st = tky_export_buildAndroidSnapshot(ctx, env, mode_val, &tup_out);
    tky_release(mode_val);

    if (st != TKY_DONE_OK || tup_out.value.tag != TKY_TAG_OBJ || tky_box_len(tup_out.value) < 2) {
        tky_release(tup_out.value);
        out->value = tky_unit();
        g_android_ok = false;
        return st != TKY_DONE_OK ? st : TKY_DONE_ERR;
    }

    g_android_json = tky_box_get(tup_out.value, 0);
    g_android_slab = tky_box_get(tup_out.value, 1);
    tky_release(tup_out.value);
    g_android_ok = true;
    out->value = tky_unit();
    return TKY_DONE_OK;
}

JNIEXPORT jobjectArray JNICALL
Java_dev_tsukuyomi_pokedex_PokedexAndroidNative_nativeRunPokedex(
    JNIEnv* env,
    jclass cls,
    jstring mode_str
) {
    (void)cls;
    const char* mode_utf = NULL;
    if (mode_str != NULL) {
        mode_utf = (*env)->GetStringUTFChars(env, mode_str, NULL);
    }
    g_android_mode = (mode_utf != NULL && mode_utf[0] != '\0') ? mode_utf : "live";
    g_android_ok = false;
    g_android_json = tky_unit();
    g_android_slab = tky_unit();

    int rc = tky_runtime_run(android_fiber_main);

    if (mode_str != NULL && mode_utf != NULL) {
        (*env)->ReleaseStringUTFChars(env, mode_str, mode_utf);
    }
    g_android_mode = "live";

    if (rc != 0 || !g_android_ok || g_android_json.tag != TKY_TAG_OBJ || g_android_slab.tag != TKY_TAG_OBJ) {
        tky_release(g_android_json);
        tky_release(g_android_slab);
        g_android_json = tky_unit();
        g_android_slab = tky_unit();
        return NULL;
    }

    jclass obj_cls = (*env)->FindClass(env, "java/lang/Object");
    jclass long_cls = (*env)->FindClass(env, "java/lang/Long");
    if (obj_cls == NULL || long_cls == NULL) {
        if (obj_cls != NULL) (*env)->DeleteLocalRef(env, obj_cls);
        if (long_cls != NULL) (*env)->DeleteLocalRef(env, long_cls);
        tky_release(g_android_json);
        tky_release(g_android_slab);
        return NULL;
    }

    jmethodID long_value_of = (*env)->GetStaticMethodID(env, long_cls, "valueOf", "(J)Ljava/lang/Long;");
    jobjectArray result = (*env)->NewObjectArray(env, 2, obj_cls, NULL);
    const char* json_cstr = tky_str_cstr(g_android_json);
    jstring json_jstr = (*env)->NewStringUTF(env, json_cstr != NULL ? json_cstr : "{}");
    tky_release(g_android_json);
    g_android_json = tky_unit();

    jlong slab_handle = (jlong)(uintptr_t)g_android_slab.obj;
    g_android_slab = tky_unit();
    jobject slab_box = (*env)->CallStaticObjectMethod(env, long_cls, long_value_of, slab_handle);

    (*env)->SetObjectArrayElement(env, result, 0, json_jstr);
    (*env)->SetObjectArrayElement(env, result, 1, slab_box);

    (*env)->DeleteLocalRef(env, json_jstr);
    (*env)->DeleteLocalRef(env, slab_box);
    (*env)->DeleteLocalRef(env, obj_cls);
    (*env)->DeleteLocalRef(env, long_cls);
    return result;
}
