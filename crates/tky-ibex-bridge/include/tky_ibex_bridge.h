#ifndef TKY_IBEX_BRIDGE_H
#define TKY_IBEX_BRIDGE_H

#include "tky_rt.h"
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef enum {
    TKY_IBEX_TY_INT      = 0,
    TKY_IBEX_TY_BOOL     = 1,
    TKY_IBEX_TY_STRING   = 2,
    TKY_IBEX_TY_UNIT     = 3,
    TKY_IBEX_TY_SLAB_INT = 4,
    TKY_IBEX_TY_VAL      = 5
} TkyIbexTy;

typedef enum {
    TKY_IBEX_CAP_USER  = 0,
    TKY_IBEX_CAP_CLOCK = 1,
    TKY_IBEX_CAP_IO    = 2
} TkyIbexCapKind;

typedef struct {
    const char* name;
    uint32_t op_idx;
    uint32_t param_count;
    const uint32_t* param_tys;
    uint32_t ret_ty;
} TkyIbexCapOpDesc;

typedef struct {
    const char* name;
    uint32_t kind;
    uint32_t cap_slot;
    uint32_t op_count;
    const TkyIbexCapOpDesc* ops;
} TkyIbexCapDesc;

/**
 * Execute an exported TypeScript function inside an embedded, capability-sandboxed
 * expo/ibex VM realm with zero-copy IBSL v1 Slab Int transfer.
 *
 * Returns TKY_DONE_OK with the converted result in `out->value`, or TKY_DONE_ERR
 * with a Perceus-tracked TsEvalError (tag = `ts_eval_error_tag`) in `out->value`.
 */
TkyStatus tky_ibex_call(
    TkyFiberCtx* ctx,
    const TkyEnv* env,
    const char* filename,
    const char* ts_source,
    const char* export_name,
    uint32_t argc,
    const TkyVal* argv,
    const uint32_t* arg_tys,
    uint32_t ret_ty,
    uint32_t cap_count,
    const TkyIbexCapDesc* caps,
    uint32_t ts_eval_error_tag,
    TkyOutcome* out
);

#ifdef __cplusplus
}
#endif

#endif /* TKY_IBEX_BRIDGE_H */
