/* Include private helpers so these checks need no additional runtime ABI. */
#include "../csrc/tky_rt.c"
#include <assert.h>

int main(void) {
    TkyVal slab = tky_slab_from_i64_slice(NULL, 1);
    assert(tky_obj_meta(slab.obj)->shared == TKY_SHARED_ATOMIC);
    assert(tky_is_unique_obj(slab.obj));
    TkyVal retained = tky_retain(slab);
    assert(!tky_is_unique_obj(slab.obj));
    tky_release(retained);
    tky_release(slab);

    struct stat root = {.st_dev = 1, .st_ino = 2};
    struct stat alias = root;
    assert(tky_fs_is_root(&alias, &root));
    alias.st_dev++;
    assert(!tky_fs_is_root(&alias, &root));
    alias = root;
    alias.st_ino++;
    assert(!tky_fs_is_root(&alias, &root));

    size_t len = 16777217;
    uint8_t* bytes = calloc(len, 1);
    assert(bytes);
    bytes[len - 1] = 42;
    TkyVal buf = tky_mut_buf_from_raw(bytes, len);
    TkyBuf* b = (TkyBuf*)buf.obj;
    assert(b->len == len && memcmp(b->data, bytes, len) == 0);
    tky_release(buf);
    free(bytes);

    TkyVal s = tky_str_from_cstr("a::b::c::d::e::f::g::h::i::j");
    TkyVal sep = tky_str_from_cstr("::");
    TkyVal parts = tky_str_split(s, sep);
    assert(tky_list_len(parts) == 10);
    TkyVal last = tky_list_get(parts, 9);
    assert(strcmp(tky_str_cstr(last), "j") == 0);
    tky_release(last);
    tky_release(parts);
    tky_release(sep);
    tky_release(s);

#if defined(__x86_64__)
    TkyFiber* fiber = tky_fiber_create(true, NULL, tky_unit(), NULL);
    assert(fiber->cpu.regs[6] % 16 == 0);
    tky_fiber_unref(fiber); /* caller */
    tky_fiber_unref(fiber); /* scheduler */
#endif
    return 0;
}
