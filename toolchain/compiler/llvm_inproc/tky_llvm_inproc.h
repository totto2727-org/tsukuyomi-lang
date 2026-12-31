/* Logic-free C ABI declarations for the in-process libLLVM-23 bridge. */
#ifndef TKY_LLVM_INPROC_H
#define TKY_LLVM_INPROC_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

int64_t tky_llvm_inproc_available(void);
int64_t tky_llvm_inproc_has_thinlto(void);

const char *tky_llvm_inproc_compile_ir(
    const char *ir_text,
    int64_t ir_len,
    const char *unit_name,
    const char *out_path,
    const char *triple,
    const char *mcpu,
    const char *mattr,
    const char *passes,
    int64_t cg_opt_level,
    int64_t reloc_pic,
    int64_t emit_mode,
    int64_t sanitize_mode,
    int64_t inline_threshold,
    int64_t disable_outliner
);

const char *tky_llvm_inproc_compile_bc_file(
    const char *in_bc_path,
    const char *out_path,
    const char *triple,
    const char *mcpu,
    const char *mattr,
    const char *passes,
    int64_t cg_opt_level,
    int64_t reloc_pic,
    int64_t emit_mode,
    int64_t sanitize_mode,
    int64_t disable_outliner
);

#ifdef __cplusplus
}
#endif

#endif /* TKY_LLVM_INPROC_H */
